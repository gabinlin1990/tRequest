import SwiftUI
import AppKit
import TRequestCore

/// 大响应文本区（Raw / Pretty / Text）的**按行虚拟化**视图：`NSTableView` 固定行高，只创建可见的几十行。
///
/// 数据不来自内存里的大字符串，而是 `VirtualTextDocument`（显示文本落盘文件 + 行/列字节索引）：
/// - 每条显示行 ≤ `VirtualTextLimits.maxColumns` 列（按等宽列宽折行，CJK 按 2 列）；
/// - 可见行由 `NSTableView` 自己按需调用 `viewFor`，每次只 `pread` 那一行的几十个字节；
/// - 行号栏画在每行 cell 里（续行留空），不再是单独的 `NSRulerView`；
/// - 高亮按行算（JSON 才上色）；选中行 / ⌘C / 右键菜单复制选中行或复制全部，从显示文件读内容；
/// - 换文件（Raw↔Pretty）时 coordinator 原地换 `document`（旧索引 / fd 立刻释放），不会新旧两个视图并存。
struct VirtualResponseTextView: NSViewRepresentable {
    let fileURL: URL
    let fontSize: Double
    let highlight: CodeHighlightMode
    let showLineNumbers: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = VirtualTextScrollView()
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay

        let tableView = VirtualTextTableView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("virtual-response-text"))
        column.isEditable = false
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.intercellSpacing = .zero
        tableView.gridStyleMask = []
        tableView.backgroundColor = .textBackgroundColor
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.selectionHighlightStyle = .regular
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.rowSizeStyle = .custom
        tableView.usesAutomaticRowHeights = false
        tableView.focusRingType = .none
        scrollView.documentView = tableView

        context.coordinator.attach(scrollView: scrollView, tableView: tableView)
        context.coordinator.update(parent: self, viewportWidth: scrollView.contentSize.width)
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.update(parent: self, viewportWidth: nsView.contentSize.width)
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private weak var scrollView: NSScrollView?
        private weak var tableView: VirtualTextTableView?
        private var document: VirtualTextDocument?
        private var appliedFileURL: URL?
        private var appliedFontSize: CGFloat = 0
        private var appliedHighlight: CodeHighlightMode = .none
        private var appliedShowLineNumbers = true

        private var font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        private var numberFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        private var rowHeight: CGFloat = 16
        private var charWidth: CGFloat = 7
        private var digitWidth: CGFloat = 6
        private var gutterWidth: CGFloat = 0
        private var fixedColumnWidth: CGFloat = 80
        private var lastViewportWidth: CGFloat = -1

        func attach(scrollView: NSScrollView, tableView: VirtualTextTableView) {
            self.scrollView = scrollView
            self.tableView = tableView
            tableView.dataSource = self
            tableView.delegate = self
            tableView.onCopySelection = { [weak self] in self?.copySelectedOrAll() }
            tableView.onCopyAll = { [weak self] in self?.copyAll() }
            tableView.onSelectAll = { [weak self] in self?.selectAllRows() }
            if let virtualScroll = scrollView as? VirtualTextScrollView {
                virtualScroll.onViewportWidthChange = { [weak self] width in
                    self?.updateColumnWidth(viewportWidth: width)
                }
            }
        }

        func teardown() {
            tableView?.dataSource = nil
            tableView?.delegate = nil
            tableView?.onCopySelection = nil
            tableView?.onCopyAll = nil
            tableView?.onSelectAll = nil
            if let virtualScroll = scrollView as? VirtualTextScrollView {
                virtualScroll.onViewportWidthChange = nil
            }
            document = nil
            appliedFileURL = nil
            tableView?.accessibilitySignature = ""
        }

        func update(parent: VirtualResponseTextView, viewportWidth: CGFloat) {
            let fontSize = CGFloat(parent.fontSize)
            let fileChanged = appliedFileURL != parent.fileURL || document == nil
            if fileChanged {
                reloadDocument(
                    fileURL: parent.fileURL,
                    fontSize: fontSize,
                    highlight: parent.highlight,
                    showLineNumbers: parent.showLineNumbers
                )
                lastViewportWidth = -1
                updateColumnWidth(viewportWidth: viewportWidth)
                return
            }
            if appliedFontSize != fontSize {
                reloadDocument(
                    fileURL: parent.fileURL,
                    fontSize: fontSize,
                    highlight: parent.highlight,
                    showLineNumbers: parent.showLineNumbers
                )
                lastViewportWidth = -1
                updateColumnWidth(viewportWidth: viewportWidth)
                return
            }
            if appliedHighlight != parent.highlight || appliedShowLineNumbers != parent.showLineNumbers {
                appliedHighlight = parent.highlight
                appliedShowLineNumbers = parent.showLineNumbers
                applyMetrics()
                tableView?.reloadData()
                updateAccessibilitySignature()
                updateColumnWidth(viewportWidth: viewportWidth)
                return
            }
            if abs(viewportWidth - lastViewportWidth) >= 0.5 {
                updateColumnWidth(viewportWidth: viewportWidth)
            }
        }

        /// 换文件 / 换字号：先换掉（释放）旧 document，再按新参数重建指标、重载表格并回到顶部。
        private func reloadDocument(fileURL: URL, fontSize: CGFloat, highlight: CodeHighlightMode, showLineNumbers: Bool) {
            document = nil
            appliedFileURL = fileURL
            appliedFontSize = fontSize
            appliedHighlight = highlight
            appliedShowLineNumbers = showLineNumbers
            let newDocument = try? VirtualTextDocument(fileURL: fileURL)
            document = newDocument
            font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            rowHeight = max(8, ceil(NSLayoutManager().defaultLineHeight(for: font)))
            charWidth = ("0" as NSString).size(withAttributes: [.font: font]).width
            numberFont = NSFont.monospacedDigitSystemFont(ofSize: max(9, fontSize - 1), weight: .regular)
            digitWidth = ("0" as NSString).size(withAttributes: [.font: numberFont]).width
            applyMetrics()
            guard let tableView else { return }
            tableView.rowHeight = rowHeight
            tableView.deselectAll(nil)
            tableView.reloadData()
            if let scrollView {
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
            updateAccessibilitySignature()
        }

        /// 给辅助功能 / bench 用的轻量签名（AXValue）：行数 / 逻辑行数 / 内容指纹。
        /// 只在文档装载 / 重载后算一次（读首尾两行各 ≤120 列，不碰正文整段）。
        private func updateAccessibilitySignature() {
            let signature: String
            if let document, document.rowCount > 0 {
                let rows = document.rowCount
                let lines = document.lineCount
                var hash: UInt64 = 0xcbf29ce484222325
                func mix(_ text: String) {
                    for byte in text.utf8 {
                        hash = (hash ^ UInt64(byte)) &* 0x100000001b3
                    }
                }
                mix(document.fileURL.lastPathComponent)
                mix("|\(rows)|\(lines)|")
                mix(String(document.row(at: 0).prefix(48)))
                mix(String(document.row(at: rows - 1).suffix(48)))
                signature = "rows=\(rows);lines=\(lines);hash=\(hash)"
            } else {
                signature = "rows=0;lines=0;hash=0"
            }
            tableView?.accessibilitySignature = signature
        }

        /// 行高 / 行号栏宽 / 最小列宽（最大行宽）都从 document 的行索引算，不读正文。
        private func applyMetrics() {
            let lineCount = max(1, document?.layout.lineCount ?? 1)
            let digits = max(1, String(lineCount).count)
            gutterWidth = appliedShowLineNumbers ? max(34, ceil(CGFloat(digits) * digitWidth + 6 + 8 + 2)) : 0
            let maxColumns = max(1, document?.layout.maxRowColumns ?? 1)
            let textWidth = ceil(CGFloat(maxColumns) * charWidth) + 6 + 9
            fixedColumnWidth = max(40, gutterWidth + textWidth + 1)
        }

        private func updateColumnWidth(viewportWidth: CGFloat) {
            guard let tableView, let column = tableView.tableColumns.first else { return }
            lastViewportWidth = viewportWidth
            let target = max(ceil(max(viewportWidth, fixedColumnWidth)), 40)
            if abs(column.width - target) > 0.5 {
                column.width = target
                let current = tableView.frame
                tableView.frame = NSRect(x: 0, y: 0, width: target, height: max(current.height, rowHeight))
            }
        }

        // MARK: 数据源 / 委托

        func numberOfRows(in tableView: NSTableView) -> Int {
            document?.rowCount ?? 0
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            rowHeight
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            VirtualTextRowView()
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let identifier = NSUserInterfaceItemIdentifier("VirtualTextLineCell")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? VirtualTextLineCellView)
                ?? VirtualTextLineCellView()
            cell.identifier = identifier
            guard let document, row >= 0, row < document.rowCount else {
                cell.configure(lineNumber: nil, gutterWidth: gutterWidth, text: "", font: font, numberFont: numberFont, highlight: .none)
                return cell
            }
            let layoutRow = document.layout.rows[row]
            let lineNumber: Int? = (appliedShowLineNumbers && layoutRow.isLineStart) ? layoutRow.lineNumber : nil
            cell.configure(
                lineNumber: lineNumber,
                gutterWidth: gutterWidth,
                text: document.row(at: row),
                font: font,
                numberFont: numberFont,
                highlight: appliedHighlight
            )
            return cell
        }

        // MARK: 复制 / 全选

        func selectAllRows() {
            guard let tableView else { return }
            let count = tableView.numberOfRows
            guard count > 0 else { return }
            tableView.selectRowIndexes(IndexSet(integersIn: 0..<count), byExtendingSelection: false)
            tableView.scrollRowToVisible(0)
        }

        func copySelectedOrAll() {
            guard let document, let tableView else { return }
            let selection = tableView.selectedRowIndexes
            let text = selection.isEmpty ? document.allText() : document.text(forSelectedRows: selection)
            writeToPasteboard(text)
        }

        func copyAll() {
            guard let document else { return }
            writeToPasteboard(document.allText())
        }

        private func writeToPasteboard(_ text: String) {
            guard !text.isEmpty else { return }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }
    }
}

// MARK: - NSScrollView / NSTableView 子类

/// 视口宽度变化时通知 coordinator 更新列宽（列宽至少铺满视口，选中高亮整行；只有特别宽的行才横向滚动）。
final class VirtualTextScrollView: NSScrollView {
    var onViewportWidthChange: ((CGFloat) -> Void)?
    private var reportedWidth: CGFloat = -1

    override func layout() {
        super.layout()
        let width = contentSize.width
        if abs(width - reportedWidth) >= 0.5 {
            reportedWidth = width
            onViewportWidthChange?(width)
        }
    }
}

/// 响应文本虚拟化表格：⌘C 复制选中行（没选中就复制全部）、⌘A 全选、右键菜单复制。
final class VirtualTextTableView: NSTableView {
    var onCopySelection: (() -> Void)?
    var onCopyAll: (() -> Void)?
    var onSelectAll: (() -> Void)?
    /// 辅助功能 / bench 看的渲染签名（`rows=…;lines=…;hash=…`；见 `Coordinator.updateAccessibilitySignature`）。
    var accessibilitySignature: String = ""

    override var acceptsFirstResponder: Bool { true }

    override func accessibilityIdentifier() -> String { "virtual-response-text" }
    override func accessibilityValue() -> Any? { accessibilitySignature }
    override func accessibilityLabel() -> String? { accessibilitySignature }

    @objc func copy(_ sender: Any?) {
        onCopySelection?()
    }

    override func selectAll(_ sender: Any?) {
        onSelectAll?()
    }

    @objc private func contextCopySelectionAction() {
        onCopySelection?()
    }

    @objc private func contextCopyAllAction() {
        onCopyAll?()
    }

    @objc private func contextSelectAllAction() {
        onSelectAll?()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let copySelection = NSMenuItem(
            title: L10n.t("复制选中行", "Copy Selected Lines"),
            action: #selector(contextCopySelectionAction),
            keyEquivalent: ""
        )
        copySelection.target = self
        copySelection.isEnabled = selectedRowIndexes.isEmpty == false
        menu.addItem(copySelection)

        let copyAllItem = NSMenuItem(
            title: L10n.t("复制全部", "Copy All"),
            action: #selector(contextCopyAllAction),
            keyEquivalent: ""
        )
        copyAllItem.target = self
        menu.addItem(copyAllItem)

        menu.addItem(.separator())
        let selectAllItem = NSMenuItem(
            title: L10n.t("全选", "Select All"),
            action: #selector(contextSelectAllAction),
            keyEquivalent: ""
        )
        selectAllItem.target = self
        selectAllItem.isEnabled = numberOfRows > 0
        menu.addItem(selectAllItem)
        return menu
    }
}

// MARK: - 行视图 / 行 cell

/// 行选中背景：浅一点的强调色（不盖掉 labelColor 文字的对比度，深浅色都好看）。
final class VirtualTextRowView: NSTableRowView {
    override var isOpaque: Bool { false }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        NSColor.controlAccentColor.withAlphaComponent(isEmphasized ? 0.28 : 0.16).setFill()
        bounds.fill()
    }
}

/// 一条显示行：行号（可选，右对齐次要色）+ 等宽正文（JSON 模式按行上色）。垂直居中，单行裁切。
final class VirtualTextLineCellView: NSTableCellView {
    private let numberLabel = NSTextField(labelWithString: "")
    private let contentLabel = NSTextField(labelWithString: "")
    private var gutterWidth: CGFloat = 0
    private var appliedTextHeight: CGFloat = 14

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        for label in [numberLabel, contentLabel] {
            label.isEditable = false
            label.isSelectable = false
            label.isBordered = false
            label.drawsBackground = false
            label.maximumNumberOfLines = 1
            label.lineBreakMode = .byClipping
            label.cell?.usesSingleLineMode = true
            label.cell?.wraps = false
            label.cell?.isScrollable = false
            addSubview(label)
        }
        numberLabel.alignment = .right
        numberLabel.textColor = .secondaryLabelColor
        contentLabel.textColor = .labelColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        lineNumber: Int?,
        gutterWidth: CGFloat,
        text: String,
        font: NSFont,
        numberFont: NSFont,
        highlight: CodeHighlightMode
    ) {
        self.gutterWidth = gutterWidth
        appliedTextHeight = ceil(font.ascender - font.descender + font.leading)
        numberLabel.font = numberFont
        if let lineNumber, gutterWidth > 0 {
            numberLabel.stringValue = "\(lineNumber)"
            numberLabel.isHidden = false
        } else {
            numberLabel.stringValue = ""
            numberLabel.isHidden = true
        }
        if highlight == .json, !text.isEmpty {
            contentLabel.attributedStringValue = VirtualTextLineCellView.highlighted(text, font: font)
        } else {
            contentLabel.stringValue = text
            contentLabel.font = font
            contentLabel.textColor = .labelColor
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let height = bounds.height
        let textTop = max(0, ((height - appliedTextHeight) / 2).rounded(.down))
        if gutterWidth > 0 {
            if numberLabel.isHidden == false {
                numberLabel.frame = NSRect(x: 0, y: textTop, width: max(0, gutterWidth - 9), height: appliedTextHeight)
            }
        } else {
            numberLabel.frame = .zero
        }
        let x = gutterWidth > 0 ? gutterWidth + 6 : 6
        contentLabel.frame = NSRect(
            x: x,
            y: textTop,
            width: max(0, bounds.width - x - 8),
            height: appliedTextHeight
        )
    }

    /// 一行文字的 JSON 高亮（按行 tokenize；单行 ≤ `VirtualTextLimits.maxColumns` 列，很便宜）。
    static func highlighted(_ text: String, font: NSFont) -> NSAttributedString {
        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [.font: font, .foregroundColor: NSColor.labelColor]
        )
        let length = attributed.length
        guard length > 0 else { return attributed }
        let fullRange = NSRange(location: 0, length: length)
        for token in JSONTools.tokenizeRanges(text) {
            guard let color = CodePalette.color(for: token.kind, placeholderMode: false) else { continue }
            let clipped = NSIntersectionRange(token.range, fullRange)
            guard clipped.length > 0 else { continue }
            attributed.addAttribute(.foregroundColor, value: color, range: clipped)
        }
        return attributed
    }
}
