import SwiftUI
import AppKit
import TRequestCore

/// 请求历史窗口（菜单「显示 → 显示历史…」/ ⇧⌘H 打开）。
///
/// 左侧：历史列表（时间倒序）——方法标签 + URL（等宽截断）+ 状态码胶囊 + 耗时 + 时间，顶部搜索框（⌘F 聚焦）过滤；
/// 右侧：详情——请求快照（参数 / 请求头 / 请求体）+ 响应摘要（状态 / 耗时 / 大小 / 预览），
///       按钮「重新发送」「载入到编辑器」；右键菜单：重新发送 / 载入到编辑器 / 删除此条 / 清空历史（先确认）。
/// 窗口写法参考 `EnvironmentManagerWindow`（独立 NSWindow；关窗即释放，重开重建，见 `AuxiliaryWindowHost`）。
@MainActor
enum HistoryWindow {
    static let windowIdentifier = "tRequest.history"
    private static var host: AuxiliaryWindowHost?

    static func show(model: AppModel) {
        if let window = host?.window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let hosting = NSHostingController(rootView: HistoryView().environmentObject(model))
        let candidate = NSWindow(contentViewController: hosting)
        candidate.title = L10n.t("请求历史", "Request History")
        candidate.identifier = NSUserInterfaceItemIdentifier(windowIdentifier)
        candidate.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        candidate.setContentSize(NSSize(width: 900, height: 560))
        candidate.minSize = NSSize(width: 700, height: 400)
        candidate.isReleasedWhenClosed = false
        candidate.center()
        host = AuxiliaryWindowHost(window: candidate, onClose: {
            // 关窗即释放：把 hosting controller（SwiftUI 视图树 + @State）从窗口上摘掉、清 delegate，
            // 再放开静态引用，不等 AppKit / SwiftUI 缓存的释放时机（Q5）。
            candidate.delegate = nil
            candidate.contentViewController = nil
            candidate.contentView = nil
            host = nil
        })
        candidate.makeKeyAndOrderFront(nil)
    }

    /// 关掉历史窗口（关窗即释放；测试 / 关停用）。
    static func close() {
        host?.window.close()
    }
}

struct HistoryView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("editorFontSize") private var editorFontSize: Double = 12
    @State private var selectedID: UUID?
    @State private var searchText = ""
    @State private var confirmClear = false
    /// 重放发出后，下一条新历史到达时自动选中它（新条目在列表最上面）。
    @State private var selectTopOnNextHistoryChange = false
    @FocusState private var searchFocused: Bool

    var body: some View {
        Group {
            if model.projectURL == nil {
                ContentUnavailableView {
                    Label(L10n.t("没有打开项目", "No Project Open"), systemImage: "folder")
                } description: {
                    Text(L10n.t("先在主窗口新建或打开一个项目，这里会显示它的请求历史。", "Create or open a project in the main window — its request history is shown here."))
                }
            } else if model.historyEntries.isEmpty {
                emptyState
            } else {
                HSplitView {
                    sidebar
                        .frame(minWidth: 300, idealWidth: 400, maxWidth: 560, maxHeight: .infinity)
                    detail
                        .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(minWidth: 700, minHeight: 400)
        .onAppear { syncSelection() }
        .onChange(of: model.historyEntries) { _, newValue in
            if selectTopOnNextHistoryChange, let first = newValue.first {
                selectedID = first.id
                selectTopOnNextHistoryChange = false
            }
            syncSelection()
        }
        .onChange(of: model.projectURL) { _, _ in
            selectedID = nil
            searchText = ""
            syncSelection()
        }
        .alert(L10n.t("清空历史？", "Clear History?"), isPresented: $confirmClear) {
            Button(L10n.t("取消", "Cancel"), role: .cancel) {}
            Button(L10n.t("清空", "Clear"), role: .destructive) {
                if model.clearHistory() {
                    selectedID = nil
                }
            }
        } message: {
            Text(L10n.t("将删除这个项目的全部 \(model.historyEntries.count) 条请求历史（.trequest/history/history.json），不能撤销。", "This deletes all \(model.historyEntries.count) request history entries for this project (.trequest/history/history.json). It can't be undone."))
        }
    }

    // MARK: - 空状态

    private var emptyState: some View {
        ContentUnavailableView {
            Label(L10n.t("还没有历史记录", "No History Yet"), systemImage: "clock.arrow.circlepath")
        } description: {
            Text(L10n.t("回到主窗口按 ⌘↩ 发送一个请求，成功或失败的记录都会出现在这里（存项目的 .trequest/history/，不进 Git）。", "Send a request from the main window with ⌘↩ — successful and failed attempts both show up here (stored in the project's .trequest/history/, not in Git)."))
        }
    }

    // MARK: - 左侧：搜索框 + 列表 + 底部工具条

    private var sidebar: some View {
        VStack(spacing: 0) {
            searchBar
            Hairline()
            List(selection: $selectedID) {
                ForEach(filteredEntries) { entry in
                    HistoryRow(entry: entry)
                        .tag(entry.id)
                        .contextMenu { rowMenu(for: entry) }
                }
            }
            .listStyle(.sidebar)
            .overlay {
                if filteredEntries.isEmpty {
                    Text(L10n.t("没有匹配「\(searchText)」的历史记录", "No history entries match “\(searchText)”"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(16)
                }
            }
            Hairline()
            bottomBar
        }
        .background(
            // ⌘F 聚焦历史搜索框（窗口内快捷键；隐藏按钮只为挂 key equivalent）
            Button(L10n.t("搜索历史", "Search History")) { searchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        )
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(L10n.t("搜索方法 / URL / 状态码 / 环境（⌘F）", "Search method / URL / status code / environment (⌘F)"), text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($searchFocused)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(L10n.t("清除搜索", "Clear search"))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private var bottomBar: some View {
        HStack(spacing: 4) {
            Button {
                if let selectedID { deleteHistoryEntry(id: selectedID) }
            } label: {
                Image(systemName: "trash")
            }
            .help(L10n.t("删除选中的历史记录", "Delete the selected history entry"))
            .disabled(selectedID == nil)
            Button {
                confirmClear = true
            } label: {
                Image(systemName: "trash.slash")
            }
            .help(L10n.t("清空全部历史…", "Clear all history…"))
            .disabled(model.historyEntries.isEmpty)
            Spacer(minLength: 8)
            Text(L10n.t("\(model.historyEntries.count) 条 · 最多保留 \(model.historyLimit) 条 · .trequest/history/（不进 Git）", "\(model.historyEntries.count) items · up to \(model.historyLimit) kept · .trequest/history/ (not in Git)"))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    // MARK: - 右键菜单

    @ViewBuilder
    private func rowMenu(for entry: RequestHistoryEntry) -> some View {
        Button(L10n.t("重新发送", "Resend")) { replay(entry) }
            .disabled(model.isSending || entry.isRequestBodyTruncated)
        Button(L10n.t("载入到编辑器", "Load in Editor")) { loadIntoEditor(entry) }
        Divider()
        Button(L10n.t("删除此条", "Delete This Entry"), role: .destructive) { deleteHistoryEntry(id: entry.id) }
        Button(L10n.t("清空历史…", "Clear History…"), role: .destructive) { confirmClear = true }
    }

    // MARK: - 右侧：详情

    @ViewBuilder
    private var detail: some View {
        if let entry = selectedEntry {
            VStack(spacing: 0) {
                detailHeader(entry)
                Hairline()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        requestSection(entry)
                        responseSection(entry)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else {
            ContentUnavailableView {
                Label(L10n.t("选择一条历史记录", "Select a History Entry"), systemImage: "clock")
            } description: {
                Text(L10n.t("查看请求快照与响应摘要，或重新发送 / 载入到编辑器。", "See the request snapshot and response summary, or resend it / load it into the editor."))
            }
        }
    }

    private func detailHeader(_ entry: RequestHistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(entry.method.displayName)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(entry.method.uiTint)
                        Text(entry.request.name)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Text(entry.displayURL)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 6) {
                    Button {
                        replay(entry)
                    } label: {
                        Label(L10n.t("重新发送", "Resend"), systemImage: "paperplane")
                    }
                    .disabled(model.isSending || entry.isRequestBodyTruncated)
                    .help(entry.isRequestBodyTruncated
                        ? L10n.t("请求体快照不完整（大请求体只保留预览 / 二进制数据未保存），不能直接重新发送；请载入到编辑器补全", "The body snapshot is incomplete (large bodies keep only a preview / binary data is not stored), so it cannot be resent directly — load it into the editor and complete it")
                        : L10n.t("用当前环境重新发送这条请求快照（不改动当前草稿，结果记一条新历史）", "Resend this request snapshot with the current environment (your draft stays untouched, and the result is recorded as a new history entry)"))

                    Button {
                        loadIntoEditor(entry)
                    } label: {
                        Label(L10n.t("载入到编辑器", "Load in Editor"), systemImage: "square.and.arrow.down")
                    }
                    .help(L10n.t("把请求快照作为新请求加进当前集合，并在主窗口选中它", "Add the request snapshot as a new request in the current collection and select it in the main window"))
                }
                .controlSize(.small)
            }
            HStack(spacing: 10) {
                HistoryStatusBadge(entry: entry)
                if let durationMs = entry.durationMs {
                    Text(String(format: "%.0f ms", durationMs))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                if let bytes = entry.byteCount {
                    Text(HistoryFormatting.byteText(bytes))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let environmentName = entry.environmentName, !environmentName.isEmpty {
                    Label(environmentName, systemImage: "slider.horizontal.3")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(HistoryFormatting.fullTimeText(entry.timestamp))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: 请求快照

    private func requestSection(_ entry: RequestHistoryEntry) -> some View {
        let request = entry.request
        let queryRows = request.queryItems.filter { !($0.key.isEmpty && $0.value.isEmpty) }
        let headerRows = request.headers.filter { !($0.key.isEmpty && $0.value.isEmpty) }
        let bodyInfo = HistoryFormatting.requestBodyInfo(request.body)
        return VStack(alignment: .leading, spacing: 8) {
            sectionTitle(L10n.t("请求快照", "Request Snapshot"))
            keyValue(L10n.t("请求名", "Request"), request.name)
            keyValue(L10n.t("方法", "Method"), request.method.displayName)
            keyValue(L10n.t("URL（原样）", "URL (as sent)"), request.url, monospaced: true)
            if let finalURL = entry.finalURL {
                keyValue(L10n.t("最终 URL", "Final URL"), finalURL, monospaced: true)
            }
            if !queryRows.isEmpty {
                subTitle(L10n.t("参数（\(queryRows.count)）", "Parameters (\(queryRows.count))"))
                ForEach(queryRows) { item in
                    itemRow(item)
                }
            }
            if !headerRows.isEmpty {
                subTitle(L10n.t("请求头（\(headerRows.count)）", "Headers (\(headerRows.count))"))
                ForEach(headerRows) { item in
                    itemRow(item)
                }
            }
            subTitle(L10n.t("请求体 · \(bodyInfo.kindLabel)", "Body · \(bodyInfo.kindLabel)"))
            if let note = HistoryFormatting.truncationNote(for: entry) {
                Label(note, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let text = bodyInfo.text, !text.isEmpty {
                HistoryTextBlock(text: text, fontSize: editorFontSize)
                .frame(height: min(160, max(56, CGFloat(text.split(separator: "\n", omittingEmptySubsequences: false).count) * 17 + 16)))
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                )
            } else {
                Text(bodyInfo.note ?? L10n.t("无请求体", "No Body"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: 响应摘要

    private func responseSection(_ entry: RequestHistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(L10n.t("响应摘要", "Response Summary"))
            if let errorMessage = entry.errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                if let statusCode = entry.statusCode {
                    keyValue(L10n.t("状态码", "Status Code"), "\(statusCode)")
                }
                if let durationMs = entry.durationMs {
                    keyValue(L10n.t("耗时", "Duration"), String(format: "%.0f ms", durationMs))
                }
                if let bytes = entry.byteCount {
                    keyValue(L10n.t("响应体大小", "Body Size"), HistoryFormatting.byteText(bytes))
                }
                if let contentType = entry.responseContentType {
                    keyValue("Content-Type", contentType, monospaced: true)
                }
                subTitle(L10n.t("响应预览", "Response Preview"))
                if let preview = entry.responsePreview, !preview.isEmpty {
                    HistoryTextBlock(text: preview, fontSize: editorFontSize)
                    .frame(minHeight: 80, maxHeight: 260)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                    )
                } else {
                    Text(L10n.t("（没有响应预览：响应体为空或为二进制响应）", "(No response preview: the body is empty or binary.)"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Text(L10n.t("历史只保存发送时的请求快照与最多 \(RequestHistoryEntry.previewCharacterLimit) 个字符的响应预览，不保存完整响应体。重新发送用当前环境重新解析变量。", "History keeps only the request snapshot as it was sent and up to \(RequestHistoryEntry.previewCharacterLimit) characters of response preview — never the full response body. Resending resolves variables with the current environment."))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
    }

    private func subTitle(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.top, 2)
    }

    private func keyValue(_ title: String, _ value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 96, alignment: .leading)
            Text(value)
                .font(monospaced ? .system(size: 12, design: .monospaced) : .callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private func itemRow(_ item: KeyValueItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(item.key.isEmpty ? L10n.t("（空）", "(empty)") : item.key)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(item.enabled ? .secondary : .tertiary)
                .frame(width: 150, alignment: .leading)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(item.value)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(item.enabled ? .primary : .tertiary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if !item.enabled {
                Text(L10n.t("未启用", "Disabled"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: - 过滤与选中

    private var filteredEntries: [RequestHistoryEntry] {
        model.historyEntries.filter { $0.matches(searchText: searchText) }
    }

    private var selectedEntry: RequestHistoryEntry? {
        guard let selectedID else { return nil }
        return model.historyEntries.first { $0.id == selectedID }
    }

    /// 让选中项保持有效：还在历史里就不动；否则选第一项（列表空了就 nil）。
    private func syncSelection() {
        if let selectedID, model.historyEntries.contains(where: { $0.id == selectedID }) { return }
        selectedID = model.historyEntries.first?.id
    }

    // MARK: - 动作

    private func replay(_ entry: RequestHistoryEntry) {
        selectTopOnNextHistoryChange = model.replayHistoryEntry(id: entry.id)
    }

    private func loadIntoEditor(_ entry: RequestHistoryEntry) {
        _ = model.loadHistoryEntryIntoEditor(id: entry.id)
    }

    private func deleteHistoryEntry(id: UUID) {
        if selectedID == id {
            selectedID = nil
        }
        _ = model.deleteHistoryEntry(id: id)
        syncSelection()
    }
}

/// 历史详情里的只读文本块（请求体 / 响应预览）。
///
/// 不用 `CodeTextEditor`：历史窗只需要只读、可选中、折行的纯文本，`NSTextView`（TextKit 1 + 布局）
/// 在第一次打开历史窗时会拉起整套 TextKit 初始化并且关窗后不归还（MEMORY §5.3 历史窗关后 +14 MB）。
/// SwiftUI `Text` 走 CoreText 轻量排版，关窗即释放。
struct HistoryTextBlock: View {
    let text: String
    let fontSize: Double

    var body: some View {
        ScrollView {
            Text(text)
                .font(.system(size: fontSize, design: .monospaced))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }
}

// MARK: - 列表行 / 状态码胶囊

private struct HistoryRow: View {
    let entry: RequestHistoryEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(entry.method.displayName)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(entry.method.uiTint)
                    .frame(width: 46, alignment: .leading)
                Text(entry.displayURL)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(entry.displayURL)
            }
            HStack(spacing: 6) {
                HistoryStatusBadge(entry: entry)
                if let durationMs = entry.durationMs {
                    Text(String(format: "%.0f ms", durationMs))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if let environmentName = entry.environmentName, !environmentName.isEmpty {
                    Text(environmentName)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(HistoryFormatting.timeText(entry.timestamp))
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

/// 状态码胶囊：2xx 绿 / 3xx 蓝 / 4xx·5xx 红；没有状态码的失败记录灰色「失败」。
private struct HistoryStatusBadge: View {
    let entry: RequestHistoryEntry

    var body: some View {
        if let statusCode = entry.statusCode {
            Text("\(statusCode)")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(HistoryFormatting.statusColor(statusCode))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(
                    Capsule().fill(HistoryFormatting.statusColor(statusCode).opacity(0.15))
                )
        } else {
            Text(entry.errorMessage == nil ? L10n.t("取消", "Cancelled") : L10n.t("失败", "Failed"))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(
                    Capsule().fill(Color(nsColor: .quaternaryLabelColor).opacity(0.25))
                )
        }
    }
}

// MARK: - 历史显示用的纯格式化（App 侧单测覆盖）

enum HistoryFormatting {
    /// 列表里的时间：今天 `HH:mm:ss`；昨天 `昨天 HH:mm`；今年 `M月d日 HH:mm`；更早 `yyyy年M月d日 HH:mm`。
    static func timeText(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return format(date, calendar: calendar, format: "HH:mm:ss")
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return L10n.t("昨天 ", "Yesterday ") + format(date, calendar: calendar, format: "HH:mm")
        }
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            return format(date, calendar: calendar, format: L10n.t("M月d日 HH:mm", "MMM d, HH:mm"))
        }
        return format(date, calendar: calendar, format: L10n.t("yyyy年M月d日 HH:mm", "MMM d, yyyy HH:mm"))
    }

    /// 详情里的完整时间：`yyyy年M月d日 HH:mm:ss`。
    static func fullTimeText(_ date: Date, calendar: Calendar = .current) -> String {
        format(date, calendar: calendar, format: L10n.t("yyyy年M月d日 HH:mm:ss", "MMM d, yyyy HH:mm:ss"))
    }

    /// `DateFormatter` 建一次是重量级（加载 locale 数据）：历史列表每行每次重绘都新建一个（审计 Q12）。
    /// 这里按「语言 + 日历 + 时区 + 格式串」缓存复用；`DateFormatter` 本身不是线程安全的，取用与
    /// `string(from:)` 都在同一把锁内完成。
    private static let formatterLock = NSLock()
    private static var formatterCache: [String: DateFormatter] = [:]

    private static func format(_ date: Date, calendar: Calendar, format: String) -> String {
        let localeID = L10n.isChinese ? "zh_CN" : "en_US_POSIX"
        let key = "\(localeID)|\(calendar.identifier)|\(calendar.timeZone.identifier)|\(format)"
        formatterLock.lock()
        defer { formatterLock.unlock() }
        let formatter: DateFormatter
        if let cached = formatterCache[key] {
            formatter = cached
        } else {
            let created = DateFormatter()
            created.calendar = calendar
            created.timeZone = calendar.timeZone
            created.locale = Locale(identifier: localeID)
            created.dateFormat = format
            formatterCache[key] = created
            formatter = created
        }
        return formatter.string(from: date)
    }

    /// 历史条目快照被瘦身时的提示文案（nil = 快照完整）。
    static func truncationNote(for entry: RequestHistoryEntry) -> String? {
        guard let info = entry.requestBodyInfo, info.truncated || info.fieldsTrimmed else { return nil }
        if info.truncated {
            let bytes = info.bodyByteCount.map { byteText($0) }
            if info.binaryStripped {
                return bytes.map {
                    L10n.t("请求体快照不完整：二进制请求体（\($0)）没有存入历史，不能直接重新发送。", "Body snapshot incomplete: the binary body (\($0)) is not stored in history, so it cannot be resent directly.")
                } ?? L10n.t("请求体快照不完整：二进制请求体没有存入历史，不能直接重新发送。", "Body snapshot incomplete: the binary body is not stored in history, so it cannot be resent directly.")
            }
            return bytes.map {
                L10n.t("请求体快照已截断：原始约 \($0)，历史只保留预览，不能直接重新发送。", "Body snapshot truncated: about \($0) originally; only a preview is kept, so it cannot be resent directly.")
            } ?? L10n.t("请求体快照已截断：历史只保留预览，不能直接重新发送。", "Body snapshot truncated: only a preview is kept, so it cannot be resent directly.")
        }
        return L10n.t("这条历史较大，部分字段（响应预览 / 脚本 / 请求头等）在单条 64 KB 上限内被裁剪。", "This entry was large, so some fields (response preview / scripts / headers) were trimmed to fit the 64 KB per-entry limit.")
    }

    static func byteText(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
        return String(format: "%.2f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    /// 状态码色调：2xx 绿 / 3xx 蓝 / 4xx·5xx 红。
    static func statusColor(_ code: Int) -> Color {
        switch code {
        case 200..<300: return .green
        case 300..<400: return .blue
        default: return .red
        }
    }

    /// 请求体在详情里的展示：类型标签 + 可读文本（没有可读文本时给 `note`）。
    static func requestBodyInfo(_ body: RequestBody) -> (kindLabel: String, text: String?, note: String?) {
        switch body {
        case .none:
            return ("none", nil, L10n.t("无请求体", "No Body"))
        case .raw(let text, let contentType):
            return ("raw · \(contentType)", text, nil)
        case .formUrlEncoded(let items):
            let lines = items.filter(\.isUsable).map { "\($0.key) = \($0.value)" }
            return ("form-urlencoded", lines.isEmpty ? nil : lines.joined(separator: "\n"), L10n.t("没有启用的表单字段", "No enabled form fields"))
        case .multipart(let parts):
            let lines = parts.map { part -> String in
                switch part {
                case .text(let name, let value):
                    return "\(name) = \(value)"
                case .file(let name, let path, let contentType):
                    return "\(name) = @\(path)" + (contentType.map { " · \($0)" } ?? "")
                }
            }
            return ("multipart", lines.isEmpty ? nil : lines.joined(separator: "\n"), L10n.t("没有 multipart 分段", "No multipart parts"))
        case .binary(let base64):
            let approximateBytes = base64.count / 4 * 3
            return (L10n.t("binary · 约 \(approximateBytes) 字节（base64，不展开）", "binary · about \(approximateBytes) bytes (base64, not expanded)"), nil, L10n.t("二进制请求体不展开显示", "Binary request bodies aren't displayed"))
        case .binaryFile(let path, let byteCount, _):
            return (L10n.t("binary · \(byteCount) 字节（项目文件引用 .trequest/\(path)，不展开）", "binary · \(byteCount) bytes (project file reference .trequest/\(path), not expanded)"), nil, L10n.t("二进制请求体不展开显示", "Binary request bodies aren't displayed"))
        }
    }
}
