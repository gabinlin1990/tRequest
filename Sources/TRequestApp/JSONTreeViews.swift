import SwiftUI
import AppKit
import TRequestCore

/// 响应体 JSON 树视图：工具条（全部展开 / 全部折叠 / 搜索）+ 扁平化的懒渲染行 + 节点统计页脚。
///
/// 选型说明：视图层用 SwiftUI 的 `ScrollView + LazyVStack` 渲染「扁平化后的可见行」——
/// 展开状态 / 搜索 / 数组分页 / 节点上限 / 路径 / 复制全部在 `JSONTreeViewModel`（纯逻辑可单测），
/// 视图只负责画一行和转发点击；不引第三方库（零依赖硬约束）。
/// 每个新响应 / 新文档用 `.id(fileURL)` 重建一个视图模型（换响应即清空展开与搜索状态）。
struct JSONTreeView: View {
    @EnvironmentObject private var model: AppModel
    let fontSize: Double
    @StateObject private var viewModel: JSONTreeViewModel
    @State private var searchText: String = ""
    @FocusState private var treeFocused: Bool

    init(document: JSONTreeDocument, fontSize: Double) {
        self.fontSize = fontSize
        _viewModel = StateObject(wrappedValue: JSONTreeViewModel(document: document))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if viewModel.document.isLenient {
                lenientBanner
                Hairline()
            }
            toolbar
            Hairline()
            GeometryReader { geo in
                ScrollViewReader { proxy in
                    ScrollView([.vertical, .horizontal]) {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(viewModel.rows) { row in
                                JSONTreeRowView(
                                    row: row,
                                    fontSize: fontSize,
                                    minWidth: geo.size.width,
                                    isSelected: row.id == viewModel.selectedRowID,
                                    onSelect: {
                                        viewModel.selectRow(id: row.id)
                                        treeFocused = true
                                    },
                                    onToggle: { viewModel.toggle(row.id) },
                                    onRevealAll: { viewModel.revealAll(moreRowID: row.id) },
                                    onCopyPath: { copyPath(row) },
                                    onCopyValue: { copyValue(row) }
                                )
                                .id(row.id)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    // 键盘导航：↑↓ 选择行、←→ 折叠 / 展开（或跳父 / 首个子行）、回车 / 空格切换、⌘C 复制选中值。
                    .focusable()
                    .focused($treeFocused)
                    .focusEffectDisabled()
                    .onKeyPress(.upArrow) {
                        scrollToSelectionIfMoved(viewModel.moveSelection(by: -1), proxy: proxy)
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        scrollToSelectionIfMoved(viewModel.moveSelection(by: 1), proxy: proxy)
                        return .handled
                    }
                    .onKeyPress(.leftArrow) {
                        scrollToSelectionIfMoved(viewModel.collapseOrGoToParent(), proxy: proxy)
                        return .handled
                    }
                    .onKeyPress(.rightArrow) {
                        scrollToSelectionIfMoved(viewModel.expandOrGoToFirstChild(), proxy: proxy)
                        return .handled
                    }
                    .onKeyPress(.return) {
                        scrollToSelectionIfMoved(viewModel.toggleSelectedRow(), proxy: proxy)
                        return .handled
                    }
                    .onKeyPress(.space) {
                        scrollToSelectionIfMoved(viewModel.toggleSelectedRow(), proxy: proxy)
                        return .handled
                    }
                    .onKeyPress(keys: [KeyEquivalent("c")], phases: .down) { press in
                        guard press.modifiers.contains(.command) else { return .ignored }
                        guard let text = viewModel.copySelectedValue() else { return .ignored }
                        writeToPasteboard(text)
                        model.message = L10n.t("已复制值", "Copied value")
                        return .handled
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Hairline()
            statusBar
        }
        .onChange(of: model.appLanguage) { _, _ in
            // 语言切换：摘要 / 伪行 / 页脚文案走 L10n，重算一次行文字。
            viewModel.refreshLocalizedRows()
        }
    }

    private func scrollToSelectionIfMoved(_ changed: Bool, proxy: ScrollViewProxy) {
        guard changed, let id = viewModel.selectedRowID else { return }
        proxy.scrollTo(id)
    }

    // MARK: - 非标准 JSON 提示条

    private var lenientBanner: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
            Text(L10n.t(
                "非标准 JSON（已按宽松模式解析：忽略 // 与 /* */ 注释、尾随逗号）",
                "Non-standard JSON (parsed in lenient mode: // and /* */ comments and trailing commas ignored)"
            ))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    // MARK: - 工具条

    private var toolbar: some View {
        HStack(spacing: 8) {
            Button(L10n.t("全部展开", "Expand All")) { viewModel.expandAll() }
                .controlSize(.small)
                .help(L10n.t("展开整棵树（受节点上限约束）", "Expand the whole tree (limited by the node cap)"))
            Button(L10n.t("全部折叠", "Collapse All")) { viewModel.collapseAll() }
                .controlSize(.small)
                .help(L10n.t("折叠到只剩根节点", "Collapse back to the root row"))

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(L10n.t("搜索键名或值", "Search keys or values"), text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .frame(width: 170)
                    .onChange(of: searchText) { _, newValue in
                        viewModel.setSearchQuery(newValue)
                    }
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                        viewModel.setSearchQuery("")
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.t("清空搜索", "Clear search"))
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    // MARK: - 页脚状态行

    private var statusBar: some View {
        HStack(spacing: 6) {
            Text(viewModel.statusText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let searchStatus = viewModel.searchStatusText {
                Text("·")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Text(searchStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(L10n.t(
                "↑↓ 选择 · ←→ 折叠 / 展开 · 回车切换 · 右键复制路径 / 值 · 双击叶子复制值",
                "↑↓ select · ←→ collapse / expand · Return toggles · right-click to copy path / value · double-click a leaf to copy its value"
            ))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    // MARK: - 复制

    private func copyPath(_ row: JSONTreeRow) {
        writeToPasteboard(row.path)
        model.message = L10n.t("已复制路径 \(row.path)", "Copied path \(row.path)")
    }

    private func copyValue(_ row: JSONTreeRow) {
        guard let text = viewModel.copyValue(forID: row.id) else { return }
        writeToPasteboard(text)
        model.message = L10n.t("已复制值", "Copied value")
    }

    private func writeToPasteboard(_ string: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }
}

// MARK: - 单行

private struct JSONTreeRowView: View {
    let row: JSONTreeRow
    let fontSize: Double
    /// 视口宽度：行高亮底色至少铺满可见区域（内容更宽时按内容宽度）。
    let minWidth: CGFloat
    let isSelected: Bool
    let onSelect: () -> Void
    let onToggle: () -> Void
    let onRevealAll: () -> Void
    let onCopyPath: () -> Void
    let onCopyValue: () -> Void

    @State private var hovering = false

    private var monoFont: Font {
        .system(size: fontSize, design: .monospaced)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            switch row.role {
            case .node:
                nodeRowContent
            case .loadMore, .truncated:
                pseudoRowContent
            }
            Spacer(minLength: 0)
        }
        // 两轴 ScrollView 里不给宽度提案：按内容取自然宽度，否则每个 Text 会被压到 ~30pt 截断成「tot… / ite…」。
        .fixedSize(horizontal: true, vertical: false)
        .padding(.leading, 12 + CGFloat(row.depth) * 16)
        .padding(.trailing, 12)
        .padding(.vertical, 1.5)
        .frame(minWidth: minWidth, alignment: .leading)
        .background(rowBackground)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help(row.role == .node ? row.path : (row.valueText ?? ""))
        // 双击在前：叶子复制值；「还有 N 项」展开全部。
        .onTapGesture(count: 2) {
            onSelect()
            switch row.role {
            case .node:
                if row.kind?.isContainer == false { onCopyValue() }
            case .loadMore:
                onRevealAll()
            case .truncated:
                break
            }
        }
        .onTapGesture(count: 1) {
            onSelect()
            switch row.role {
            case .node:
                if row.isExpandable { onToggle() }
            case .loadMore:
                onRevealAll()
            case .truncated:
                break
            }
        }
        .contextMenu {
            if row.role == .node {
                Button(L10n.t("复制路径", "Copy Path")) { onCopyPath() }
                Button(L10n.t("复制值", "Copy Value")) { onCopyValue() }
            }
        }
    }

    // MARK: 节点行

    @ViewBuilder
    private var nodeRowContent: some View {
        Group {
            if row.isExpandable {
                Image(systemName: "chevron.right")
                    .font(.system(size: max(fontSize - 5, 8), weight: .semibold))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .rotationEffect(.degrees(row.isExpanded ? 90 : 0))
                    .frame(width: 12, alignment: .center)
            } else {
                Color.clear
                    .frame(width: 12, height: 1)
            }
        }
        Text(row.keyLabel)
            .font(monoFont)
            .foregroundStyle(keyColor)
            .lineLimit(1)
        Text(":")
            .font(monoFont)
            .foregroundStyle(Color(nsColor: CodePalette.punctuation))
        if let valueText = row.valueText {
            Text(valueText)
                .font(monoFont)
                .foregroundStyle(valueColor)
                .lineLimit(1)
        }
    }

    // MARK: 伪行（「…还有 N 项」/ 节点上限截断）

    @ViewBuilder
    private var pseudoRowContent: some View {
        if case .loadMore = row.role {
            Text(row.valueText ?? "")
                .font(.system(size: max(fontSize - 1, 9), design: .monospaced))
                .foregroundStyle(Color.accentColor)
                .lineLimit(1)
        } else {
            Image(systemName: "scissors")
                .font(.caption2)
                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
            Text(row.valueText ?? "")
                .font(.system(size: max(fontSize - 1, 9), design: .monospaced))
                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                .lineLimit(1)
        }
    }

    // MARK: 颜色（与 CodePalette 的 JSON 高亮同色，系统语义色自动适配明暗）

    private var keyColor: Color {
        if row.depth == 0 || row.isArrayIndex {
            return Color(nsColor: CodePalette.punctuation)
        }
        return Color(nsColor: CodePalette.key)
    }

    private var valueColor: Color {
        switch row.kind {
        case .object, .array:
            return Color(nsColor: CodePalette.punctuation)
        case .string:
            return Color(nsColor: CodePalette.string)
        case .number:
            return Color(nsColor: CodePalette.number)
        case .bool:
            return Color(nsColor: CodePalette.bool)
        case .null:
            return Color(nsColor: CodePalette.null)
        case nil:
            return Color(nsColor: .secondaryLabelColor)
        }
    }

    private var rowBackground: Color {
        if isSelected {
            return Color.accentColor.opacity(0.24)
        }
        if row.isSearchMatch {
            return Color.yellow.opacity(0.22)
        }
        if case .loadMore = row.role, hovering {
            return Color.accentColor.opacity(0.10)
        }
        if hovering {
            return Color.primary.opacity(0.05)
        }
        return Color.clear
    }
}
