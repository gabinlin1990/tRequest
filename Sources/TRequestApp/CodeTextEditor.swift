import SwiftUI
import AppKit
import TRequestCore

// MARK: - 高亮配置

/// 代码文本的高亮方式。
enum CodeHighlightMode: Equatable {
    /// 不高亮（纯等宽文本）。
    case none
    /// JSON 语法高亮（key / 字符串 / 数字 / 布尔 / null 各一色，标点次要色）。
    case json
}

/// JSON 语法高亮配色：全部用系统语义色，浅色 / 深色外观自动适配。
enum CodePalette {
    static let key = NSColor.systemBlue
    static let string = NSColor.systemRed
    static let number = NSColor.systemPurple
    static let bool = NSColor.systemOrange
    static let null = NSColor.systemTeal
    static let punctuation = NSColor.secondaryLabelColor
    /// 非法片段借和字符串一样的红（"这里不对"），在含 `{{变量}}` 占位符的编辑器里退回普通色不误报。
    static let invalid = NSColor.systemRed
    static let plain = NSColor.labelColor

    /// token 类型 → 颜色；返回 nil 表示不改（保留普通前景色）。
    static func color(for kind: JSONTokenKind, placeholderMode: Bool) -> NSColor? {
        switch kind {
        case .key: return key
        case .string: return string
        case .number: return number
        case .bool: return bool
        case .null: return null
        case .punctuation: return punctuation
        case .whitespace: return nil
        case .invalid: return placeholderMode ? plain : invalid
        }
    }
}

/// 代码编辑器的阈值。
enum CodeTextLimits {
    /// 超过这么多 UTF-16 码元就不做语法高亮（只留等宽纯文本），避免大文本卡输入。
    /// 响应体展示上限（`ResponseBodyDisplay.defaultCharacterLimit`）也是 200,000 字符，
    /// 所以正常显示出来的响应体都在高亮范围内；超过阈值的只在编辑器里退化为纯文本。
    static let highlightCharacterLimit = 200_000
    /// 高亮只染「可见区 ± 这么多码元」（上下各留一屏余量，滚动时再补染），不每次重设整段 attributes（Q8）。
    static let visibleHighlightPadding = 4_000
    /// 撤销栈上限（和集合级撤销一致，W5 / Q6）。
    static let undoLevels = WorkspaceUndoHistory.maxUndoLevels
}

// MARK: - 可复用的代码编辑器 / 只读代码查看器

/// 统一代码组件：`NSTextView`（TextKit 1）包在 `NSScrollView` 里，等宽字体 + 行号尺（`LineNumberRuler`）。
///
/// - 关掉智能引号 / 智能破折号 / 文本替换 / 自动纠错 / 拼写检查 / 自动补全 / smart insert-delete
///   （JSON 的 `"` 不能被换成弯引号）；
/// - Tab 插入 2 个空格（`CodeTextView.insertTab`）；
/// - `usesFindBar = true`：⌘F 弹出系统查找条（`CodeTextView.performKeyEquivalent` 兜底，聚焦时直接弹）；
/// - 可编辑或只读（`isEditable`）；不折行横向滚动（默认）或自动折行（`wrapsLines`）；
/// - 绑定同步：只在 `textDidChange` 里把用户输入回写 SwiftUI 绑定；`updateNSView` 里只有 `textView.string != text`
///   （格式化 / 压缩 / 换请求 / 换响应）才重设 `string` 并清掉旧撤销栈，不会每敲一个字重置光标或撤销栈；
/// - 高亮：编辑时 0.12 秒防抖，只改 `textStorage` 的 attributes（不替换字符），不动选区、不进撤销栈。
struct CodeTextEditor: NSViewRepresentable {
    @Binding var text: String
    var fontSize: Double = 12
    var isEditable: Bool = true
    var highlight: CodeHighlightMode = .none
    var showLineNumbers: Bool = true
    var wrapsLines: Bool = false
    /// 编辑器聚焦时按 ⌘⇧F 触发（nil = 不拦截这个快捷键）。
    var onFormat: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        coordinator.parent = self

        let scrollView = NSScrollView()
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true

        // TextKit 1：行号尺直接读 layoutManager 的行片段
        let textView = CodeTextView(usingTextLayoutManager: false)
        textView.frame = NSRect(x: 0, y: 0, width: max(scrollView.contentSize.width, 1), height: max(scrollView.contentSize.height, 1))
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.textContainer?.lineFragmentPadding = 4
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isSelectable = true
        textView.isEditable = isEditable
        textView.allowsUndo = isEditable
        // 系统查找条（⌘F），不自己造搜索框
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        // 关掉所有「智能」替换：JSON 里的直引号 / 双连字符必须原样保留
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.delegate = coordinator
        textView.string = text
        scrollView.documentView = textView

        coordinator.textView = textView
        coordinator.scrollView = scrollView
        coordinator.applyWrapsLines()
        coordinator.applyRulerVisibility()
        coordinator.observeScrollView()
        coordinator.applyEditableState()
        coordinator.highlightNow()
        coordinator.ruler?.refreshLineCount()
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.applyEditableState()
        coordinator.applyWrapsLines()
        coordinator.applyRulerVisibility()

        guard let textView = coordinator.textView else { return }
        let styleChanged = coordinator.appliedFontSize != CGFloat(fontSize)
            || coordinator.appliedHighlight != highlight

        if textView.string != text {
            // 外部改字（格式化 / 压缩 / 换请求 / 换响应）：重设 string，并尽量保留光标位置
            let oldSelection = textView.selectedRange()
            textView.string = text
            // 旧文本的撤销栈不能带到新文本上（换请求后 ⌘Z 不能把上一条请求的内容撤回来）
            textView.undoManager?.removeAllActions()
            let length = (text as NSString).length
            let location = min(oldSelection.location, length)
            let selectionLength = min(oldSelection.length, length - location)
            textView.setSelectedRange(NSRange(location: location, length: selectionLength))
            if textView.isHorizontallyResizable {
                textView.sizeToFit()
            }
            coordinator.highlightNow()
            coordinator.ruler?.refreshLineCount()
        } else if styleChanged {
            coordinator.highlightNow()
        }
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeTextEditor
        weak var textView: CodeTextView?
        weak var scrollView: NSScrollView?
        weak var ruler: LineNumberRuler?

        private var highlightWorkItem: DispatchWorkItem?
        /// 最近一次用户编辑（`textView(_:shouldChangeTextIn:replacementString:)` 记下，`textDidChange` 时用）。
        private var pendingEdit: LineStartIndex.Edit?
        private(set) var appliedFontSize: CGFloat = 0
        private(set) var appliedHighlight: CodeHighlightMode?
        private var isEditableApplied: Bool?
        private var onFormatApplied: Bool?
        private var isRulerApplied: Bool?
        private var wrapsApplied: Bool?

        init(_ parent: CodeTextEditor) {
            self.parent = parent
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
            highlightWorkItem?.cancel()
        }

        /// 行号尺开 / 关（响应体「显示行号」开关会在同一个 NSTextView 上切换）。
        func applyRulerVisibility() {
            let show = parent.showLineNumbers
            guard isRulerApplied != show else { return }
            isRulerApplied = show
            guard let scrollView, let textView else { return }
            if show {
                let ruler = LineNumberRuler(scrollView: scrollView, textView: textView)
                scrollView.verticalRulerView = ruler
                scrollView.hasVerticalRuler = true
                scrollView.rulersVisible = true
                self.ruler = ruler
            } else {
                scrollView.rulersVisible = false
                scrollView.hasVerticalRuler = false
                scrollView.verticalRulerView = nil
                self.ruler = nil
            }
        }

        /// 自动折行 / 横向滚动的切换（首次进入也会走一遍，把 text view 尺寸摆好）。
        func applyWrapsLines() {
            guard wrapsApplied != parent.wrapsLines else { return }
            wrapsApplied = parent.wrapsLines
            guard let scrollView, let textView else { return }
            let wraps = parent.wrapsLines
            scrollView.hasHorizontalScroller = !wraps
            textView.isHorizontallyResizable = !wraps
            guard let container = textView.textContainer else { return }
            container.widthTracksTextView = wraps
            if wraps {
                textView.autoresizingMask = [.width]
                let width = max(scrollView.contentSize.width, 1)
                textView.setFrameSize(NSSize(width: width, height: max(textView.frame.height, 1)))
                container.containerSize = NSSize(
                    width: max(width - textView.textContainerInset.width * 2, 1),
                    height: CGFloat.greatestFiniteMagnitude
                )
            } else {
                textView.autoresizingMask = []
                container.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
                textView.sizeToFit()
            }
            ruler?.refreshLineCount()
        }

        /// 把可编辑性 / ⌘⇧F 回调同步到 NSTextView（都只在值变了的时候写）。
        func applyEditableState() {
            guard let textView else { return }
            if isEditableApplied != parent.isEditable {
                textView.isEditable = parent.isEditable
                textView.allowsUndo = parent.isEditable
                isEditableApplied = parent.isEditable
            }
            let hasFormat = parent.onFormat != nil
            if onFormatApplied != hasFormat {
                onFormatApplied = hasFormat
                textView.onFormatShortcut = hasFormat ? { [weak self] in self?.parent.onFormat?() } : nil
            }
        }

        func observeScrollView() {
            guard let clipView = scrollView?.contentView else { return }
            clipView.postsBoundsChangedNotifications = true
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(clipViewDidScroll(_:)), name: NSView.boundsDidChangeNotification, object: clipView)
        }

        func teardown() {
            highlightWorkItem?.cancel()
            highlightWorkItem = nil
            textView?.delegate = nil
            // 视图拆除时立刻丢掉文本存储（响应清空 / 换响应时高亮属性和整段文本不再被 NSTextView 牵着）。
            textView?.string = ""
            NotificationCenter.default.removeObserver(self)
        }

        @objc private func clipViewDidScroll(_ notification: Notification) {
            ruler?.needsDisplay = true
            // 高亮只染可见区：滚动后新露出来的那段要补染（同样走 0.12s 防抖，快速滚动不会每帧算）。
            scheduleHighlight()
        }

        // MARK: NSTextViewDelegate

        /// 用户编辑前记下「哪一段旧文本被换成多长」——行号尺据此增量更新行首（不扫全文，Q7）。
        /// 格式化 / 换请求这类程序化改字不走这里（`textView.string = …` 不触发），走全量重建。
        func textView(
            _ textView: NSTextView,
            shouldChangeTextIn affectedCharRange: NSRange,
            replacementString: String?
        ) -> Bool {
            pendingEdit = LineStartIndex.Edit(
                location: affectedCharRange.location,
                oldLength: affectedCharRange.length,
                newLength: (replacementString ?? "").utf16.count
            )
            return true
        }

        func textDidChange(_ notification: Notification) {
            guard let textView, (notification.object as? NSTextView) === textView else { return }
            // 只在用户真的改了字时回写绑定（避免 updateNSView 再设一遍 string → 光标跳 / 撤销栈断）
            if parent.text != textView.string {
                parent.text = textView.string
            }
            // 不折行模式的 `sizeToFit()`（输入把行拉长后让 text view 变宽）也挪进了 0.12s 防抖的工作项（Q7）：
            // 每次按键全文布局太贵。
            // 行号尺：有编辑描述就增量更新（O(编辑处 + 行数)），否则全量重建。
            if let edit = pendingEdit {
                ruler?.applyEdit(edit, newText: textView.string)
            } else {
                ruler?.refreshLineCount()
            }
            pendingEdit = nil
            scheduleHighlight()
        }

        // MARK: 高亮

        func scheduleHighlight(delay: TimeInterval = 0.12) {
            highlightWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if let textView = self.textView, textView.isHorizontallyResizable {
                    textView.sizeToFit()
                }
                self.highlightNow()
            }
            highlightWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }

        /// 立刻按当前文本重算属性（只改 attributes，不替换字符）。
        ///
        /// Q8：只处理**可见区 ± `visibleHighlightPadding`**（`setAttributes` 与 token 上色都只在这个窗口里），
        /// token 用 `JSONTools.tokenizeRanges`（不造 String）。窗口外的旧颜色留在 textStorage 里，
        /// 滚动到可见时这一段会被重新「重置 + 上色」，所以不会残留错色。
        func highlightNow() {
            highlightWorkItem?.cancel()
            highlightWorkItem = nil
            guard let textView, let storage = textView.textStorage else { return }
            // 中文输入法组字期间不动 textStorage，等提交（提交会再触发 textDidChange）
            if textView.hasMarkedText() { return }

            let fontSize = CGFloat(parent.fontSize)
            let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            let mode = parent.highlight
            let window = visibleWindow(for: textView, length: storage.length)
            let text = storage.string

            storage.beginEditing()
            storage.setAttributes([.font: font, .foregroundColor: CodePalette.plain], range: window)
            if mode == .json, storage.length <= CodeTextLimits.highlightCharacterLimit {
                // 文本里有 {{变量}} 时非法 token 不染红（编辑器里占位符不是语法错误）
                let placeholderMode = text.contains("{{")
                let windowEnd = NSMaxRange(window)
                for token in JSONTools.tokenizeRanges(text) {
                    // token 与窗口有交集才上色（token 已按位置升序，过了窗口尾部就可以停）。
                    let tokenEnd = NSMaxRange(token.range)
                    if tokenEnd <= window.location { continue }
                    if token.range.location >= windowEnd { break }
                    guard let color = CodePalette.color(for: token.kind, placeholderMode: placeholderMode) else { continue }
                    let clipped = NSIntersectionRange(token.range, window)
                    guard clipped.length > 0 else { continue }
                    storage.addAttribute(.foregroundColor, value: color, range: clipped)
                }
            }
            storage.endEditing()
            textView.typingAttributes = [.font: font, .foregroundColor: CodePalette.plain]

            appliedFontSize = fontSize
            appliedHighlight = mode
        }

        /// 当前可见的字符区间 ± 余量（拿不到布局信息时退回全文）。
        private func visibleWindow(for textView: NSTextView, length: Int) -> NSRange {
            let full = NSRange(location: 0, length: length)
            guard length > 0 else { return full }
            guard let layoutManager = textView.layoutManager, let container = textView.textContainer else {
                return full
            }
            let origin = textView.textContainerOrigin
            let visible = textView.visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
            guard visible.width > 0, visible.height > 0 else { return full }
            let glyphRange = layoutManager.glyphRange(forBoundingRect: visible, in: container)
            let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
            let padding = CodeTextLimits.visibleHighlightPadding
            let start = max(0, charRange.location - padding)
            let end = min(length, NSMaxRange(charRange) + padding)
            guard end > start else { return full }
            return NSRange(location: start, length: end - start)
        }
    }
}

// MARK: - NSTextView 子类

/// 覆写几个键行为的 `NSTextView`：
/// - Tab 插入 2 个空格（走 `insertText(_:replacementRange:)`，撤销 / 选区都正常）；
/// - 聚焦时 ⌘F 弹系统查找条、⌘⇧F 触发「格式化」（`onFormatShortcut`）；
/// - 自带 `UndoManager`（不依赖窗口的，⌘Z / ⇧⌘Z 稳定可用）。
final class CodeTextView: NSTextView {
    var onFormatShortcut: (() -> Void)?

    private let ownUndoManager: UndoManager = {
        let manager = UndoManager()
        // W5 / Q6：撤销栈要有上限，200k 文本里反复编辑不会无限攒快照。
        manager.levelsOfUndo = CodeTextLimits.undoLevels
        return manager
    }()
    override var undoManager: UndoManager? { ownUndoManager }

    override func insertTab(_ sender: Any?) {
        insertText("  ", replacementRange: selectedRange())
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // 只在自己是第一响应者时接管，别抢别的输入框的快捷键
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if key == "f", flags == [.command, .shift], let onFormatShortcut {
            onFormatShortcut()
            return true
        }
        if key == "f", flags == [.command] {
            let item = NSMenuItem()
            item.tag = NSTextFinder.Action.showFindInterface.rawValue
            performTextFinderAction(item)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - 行号尺

/// 行号尺：每条逻辑行一个行号（不折行模式下 = 视觉行），只画可见区域里的行，大文本不卡。
/// 等宽数字、`secondaryLabelColor` 字色、`textBackgroundColor` 底、右缘一条 hairline 分隔。
final class LineNumberRuler: NSRulerView {
    private weak var textView: NSTextView?
    private let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    /// 每条逻辑行的起始 UTF-16 偏移（支持按编辑范围增量更新，见 `LineStartIndex` / Q7）。
    private var index = LineStartIndex()
    private let leftPadding: CGFloat = 6
    private let rightPadding: CGFloat = 8

    init(scrollView: NSScrollView, textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = textView
        clipsToBounds = true
        ruleThickness = 36
        refreshLineCount()
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    /// 每行起点（只读视图；测试 / 调试用）。
    var lineStarts: [Int] { index.starts }

    /// 全量重算每行起点 + 按最大行号位数调整尺宽（换文本 / 换字号 / 换折行设置时调用）。
    func refreshLineCount() {
        index.rebuild((textView?.string ?? "") as NSString)
        applyThickness()
    }

    /// 增量更新（每次按键走这条）：只重扫改动所在的那一段，不扫全文（Q7）。
    func applyEdit(_ edit: LineStartIndex.Edit, newText: String) {
        let text = newText as NSString
        // 索引和这次编辑对不上（比如文本被外部整段换过）→ 退化成全量重建。
        guard index.textLength + (edit.newLength - edit.oldLength) == text.length else {
            index.rebuild(text)
            applyThickness()
            return
        }
        index.apply(edit, to: text)
        applyThickness()
    }

    /// 尺宽按最大行号位数调整。
    private func applyThickness() {
        let digitWidth = ("0" as NSString).size(withAttributes: [.font: numberFont]).width
        let digits = CGFloat(String(index.lineCount).count)
        let thickness = max(34, ceil(digits * digitWidth + leftPadding + rightPadding + 2))
        if abs(thickness - ruleThickness) > 0.5 {
            ruleThickness = thickness
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        // macOS 14 起视图默认不按 bounds 裁剪，dirtyRect 可能超出尺子范围
        let dirty = dirtyRect.intersection(bounds)
        NSColor.textBackgroundColor.setFill()
        dirty.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.maxX - 1, y: dirty.minY, width: 1, height: dirty.height).fill()

        guard let textView, let layoutManager = textView.layoutManager, let container = textView.textContainer else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: numberFont,
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let origin = textView.textContainerOrigin

        func drawNumber(_ number: Int, atTextY textY: CGFloat, lineHeight: CGFloat) {
            let label = "\(number)" as NSString
            let size = label.size(withAttributes: attributes)
            let point = convert(NSPoint(x: 0, y: textY + origin.y), from: textView)
            label.draw(
                at: NSPoint(x: ruleThickness - 1 - rightPadding - size.width, y: point.y + max(0, (lineHeight - size.height) / 2)),
                withAttributes: attributes
            )
        }

        let string = textView.string as NSString
        guard string.length > 0 else {
            drawNumber(1, atTextY: 0, lineHeight: 16)
            return
        }

        let visible = textView.visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphRange = layoutManager.glyphRange(forBoundingRect: visible, in: container)
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)

        // 第一个可见字符所在的行（二分找「起点 <= 该字符偏移」的最后一行）
        let lineStarts = index.starts
        var line = index.lineIndex(at: charRange.location)
        while line < lineStarts.count, lineStarts[line] <= NSMaxRange(charRange), lineStarts[line] < string.length {
            let glyph = layoutManager.glyphIndexForCharacter(at: lineStarts[line])
            let fragment = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil, withoutAdditionalLayout: true)
            drawNumber(line + 1, atTextY: fragment.minY, lineHeight: fragment.height)
            line += 1
        }
    }
}
