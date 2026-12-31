import SwiftUI
import AppKit
import UniformTypeIdentifiers
import TRequestCore

/// 响应体查看器的显示方式。
/// - `.tree`：JSON 专用——树状视图（可展开 / 折叠 / 搜索 / 复制路径与值；用户切过来才懒解析）；
/// - `.pretty`：JSON 专用——格式化（2 空格、保序）+ 语法高亮 + 行号；
/// - `.raw`：原始文本（等宽、不格式化、不折行、带行号）；
/// - `.text`：纯文本阅读（等宽、自动折行、无行号、无高亮）。
enum ResponseBodyMode: String, CaseIterable, Identifiable {
    case tree = "Tree"
    case pretty = "Pretty"
    case raw = "Raw"
    case text = "Text"

    var id: String { rawValue }

    /// 分段按钮显示名（`rawValue` 是稳定标识，不随界面语言变）。
    var title: String {
        switch self {
        case .tree: return L10n.t("树状", "Tree")
        case .pretty, .raw, .text: return rawValue
        }
    }
}

/// 响应区：顶部状态行 + 分段 tab（响应体 / 响应头 / 耗时 / 测试）。
struct ResponsePanelView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("editorFontSize") private var editorFontSize: Double = 12
    @AppStorage("showLineNumbers") private var showLineNumbers: Bool = true
    @State private var tab: ResponseTab = .body
    /// 默认不解析 JSON：JSON 响应默认 Raw，其它默认 Text；Pretty 由用户主动切换后才解析。
    @State private var bodyMode: ResponseBodyMode = .raw
    /// 「重命名示例」弹窗的目标（nil = 没在重命名）。
    @State private var renameExampleTarget: ResponseExample?
    @State private var renameExampleText: String = ""

    enum ResponseTab: String, CaseIterable, Identifiable {
        case body = "响应体"
        case headers = "响应头"
        case timing = "耗时"
        case tests = "测试"
        case examples = "示例"

        var id: String { rawValue }

        /// 分段标题（rawValue 是稳定标识，不随界面语言变）。
        var title: String {
            switch self {
            case .body: return L10n.t("响应体", "Body")
            case .headers: return L10n.t("响应头", "Headers")
            case .timing: return L10n.t("耗时", "Timing")
            case .tests: return L10n.t("测试", "Tests")
            case .examples: return L10n.t("示例", "Examples")
            }
        }
    }

    var body: some View {
        Group {
            if let ws = model.wsStream {
                // WebSocket 连接后：响应区直接显示消息时间线 + 发送框（替代 SSE / 响应体 / 响应头 / 耗时 / 测试分段）。
                WebSocketStreamView(state: ws)
            } else if let sse = model.sseStream {
                // SSE 请求发送后：响应区直接显示事件流视图（替代响应体 / 响应头 / 耗时 / 测试分段）。
                SSEStreamView(state: sse)
            } else {
                VStack(spacing: 0) {
                    statusRow
                    Hairline()
                    tabBar
                    Hairline()
                    content
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        // 新响应到达：按需分类（只读头 4 KB，不解析 JSON），默认不解析——JSON 选 Raw，其它选 Text。
        .onChange(of: model.response, initial: true) { _, newResponse in
            model.ensureResponseDisplayLoaded()
            bodyMode = (model.responseDisplay?.isJSON ?? false) ? .raw : .text
            // 新响应到了就切回「响应体」看实时响应（哪怕之前正在看已保存的示例）。
            if newResponse != nil { tab = .body }
        }
        // 换请求：没有实时响应、但这条请求存了示例 → 直接落在「示例」tab（离线看示例）；否则看响应体。
        .onChange(of: model.draftID, initial: true) { _, _ in
            tab = (model.response == nil && !model.draftExamples.isEmpty) ? .examples : .body
        }
    }

    // MARK: - 状态行

    private var statusRow: some View {
        HStack(spacing: 16) {
            Text(L10n.t("响应", "Response"))
                .font(.system(size: 13, weight: .semibold))
            if let response = model.response {
                Text("\(response.statusCode)")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(statusTint(response.statusCode))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(statusTint(response.statusCode).opacity(0.15))
                    )
                metric(L10n.t("耗时", "Time"), String(format: "%.0f ms", response.durationMs))
                metric(L10n.t("大小", "Size"), byteText(response.byteCount))
                executionSummaryBadge
                if let url = response.finalURL {
                    Text(url.absoluteString)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(url.absoluteString)
                }
            } else if model.isSending {
                ProgressView()
                    .controlSize(.small)
                if let progress = model.downloadProgress {
                    if let fraction = progress.fraction {
                        ProgressView(value: fraction)
                            .frame(width: 110)
                    }
                    Text(Self.downloadProgressText(progress))
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                } else {
                    Text(L10n.t("等待响应…", "Waiting for response…"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(L10n.t("还没有响应", "No response yet"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                // 前置脚本出错中止发送时没有响应，但结果里有脚本错误，状态行也给一个小提示。
                executionSummaryBadge
            }
            Spacer(minLength: 0)
            saveExampleButton
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    /// 顶部「保存为示例」：有可保存的 HTTP 响应时可用；SSE / WebSocket / 发送中 / 失败 / 还没发时禁用，
    /// 悬停提示写明原因（`AppModel.responseExampleBlockReason`）。
    private var saveExampleButton: some View {
        let blocked = model.responseExampleBlockReason
        return Button {
            model.saveDraftResponseExample()
        } label: {
            Label(L10n.t("保存为示例", "Save as Example"), systemImage: "square.and.arrow.down.on.square")
                .font(.caption)
        }
        .controlSize(.small)
        .disabled(blocked != nil)
        .help(blocked ?? L10n.t(
            "把当前响应保存为示例，离线也能查看（正文最多存 16 KB，敏感响应头不保存）",
            "Save the current response as an example for offline viewing (up to 16 KB of body; sensitive response headers are not saved)"
        ))
    }

    private func metric(_ title: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
        }
    }

    /// 状态行旁的断言 / 脚本结果小字（醒目但克制：通过绿色、失败红色、脚本出错橙色；没有结果就不显示）。
    @ViewBuilder
    private var executionSummaryBadge: some View {
        if let result = model.executionResult {
            if let summary = result.assertionSummary {
                Label(summary, systemImage: result.hasFailedAssertions ? "xmark.circle.fill" : "checkmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(result.hasFailedAssertions ? Color.red : Color.green)
                    .help(result.hasFailedAssertions
                          ? L10n.t("有断言失败，切到「测试」看详情", "Some assertions failed — open the Tests tab for details")
                          : L10n.t("全部断言通过", "All assertions passed"))
            }
            if let error = result.scriptError {
                Label(L10n.t("脚本出错", "Script error"), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
                    .help(error.message)
            }
        }
    }

    // MARK: - tab 条

    private var tabBar: some View {
        HStack(spacing: 10) {
            Picker(L10n.t("响应内容", "Response Content"), selection: $tab) {
                ForEach(ResponseTab.allCases) { item in
                    Text(tabTitle(item)).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 460)

            Spacer()

            if tab == .body && model.response != nil && bodyMode != .text && bodyMode != .tree && !(model.responseDisplay?.isImage ?? false) {
                Toggle(L10n.t("显示行号", "Line Numbers"), isOn: $showLineNumbers)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
    }

    /// tab 标题：「测试」带上结果摘要（有失败 → 「测试 2✗」；有断言全通过 → 「测试 ✓」；脚本出错 → 「测试 ⚠」）。
    private func tabTitle(_ item: ResponseTab) -> String {
        guard item == .tests else { return item.title }
        guard let result = model.executionResult else { return item.title }
        if result.failedCount > 0 {
            return L10n.t("测试 \(result.failedCount)✗", "Tests \(result.failedCount)✗")
        }
        if result.scriptError != nil || result.aborted {
            return L10n.t("测试 ⚠", "Tests ⚠")
        }
        if !result.assertions.isEmpty {
            return L10n.t("测试 ✓", "Tests ✓")
        }
        return item.title
    }

    // MARK: - 内容

    @ViewBuilder
    private var content: some View {
        if tab == .examples {
            examplesTab
        } else if tab == .tests {
            testsTab
        } else if let error = model.responseError {
            VStack(alignment: .leading, spacing: 8) {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(16)
        } else if let response = model.response {
            switch tab {
            case .body:
                bodyTab(response)
            case .headers:
                headersTab(response)
            case .timing:
                timingTab(response)
            case .tests:
                testsTab
            case .examples:
                examplesTab
            }
        } else if model.isSending {
            VStack(spacing: 8) {
                Spacer()
                if let progress = model.downloadProgress, let fraction = progress.fraction {
                    ProgressView(value: fraction)
                        .frame(width: 180)
                } else {
                    ProgressView()
                }
                if let progress = model.downloadProgress {
                    Text(Self.downloadProgressText(progress))
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        } else {
            VStack(spacing: 6) {
                Text(L10n.t("填好 URL 后按 ⌘↩ 发送。", "Fill in the URL, then press ⌘↩ to send."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text(L10n.t("收到响应后可点「保存为示例」留一份，离线也能查看。", "Once a response arrives, click Save as Example to keep a copy for offline viewing."))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - 示例（保存的响应示例）

    @ViewBuilder
    private var examplesTab: some View {
        Group {
            if model.draftExamples.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.system(size: 26))
                        .foregroundStyle(.tertiary)
                    Text(L10n.t("还没有保存的示例", "No saved examples yet"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text(L10n.t("收到响应后点顶部「保存为示例」，就能在这里离线查看、复制正文。", "Once you get a response, click Save as Example at the top to view and copy it offline here."))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    exampleList
                        .frame(width: 230)
                    Divider()
                    exampleDetail
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .alert(
            L10n.t("重命名示例", "Rename Example"),
            isPresented: Binding(
                get: { renameExampleTarget != nil },
                set: { if !$0 { renameExampleTarget = nil } }
            )
        ) {
            TextField(L10n.t("示例名", "Example Name"), text: $renameExampleText)
            Button(L10n.t("取消", "Cancel"), role: .cancel) { renameExampleTarget = nil }
            Button(L10n.t("重命名", "Rename")) {
                if let target = renameExampleTarget {
                    model.renameResponseExample(id: target.id, name: renameExampleText)
                }
                renameExampleTarget = nil
            }
        } message: {
            Text(L10n.t("给这个示例起个名字（可重复）", "Give this example a name (duplicates are allowed)"))
        }
    }

    /// 左侧示例列表：状态码 + 名称，第二行大小 · 保存时间；右键可复制正文 / 重命名 / 删除。
    private var exampleList: some View {
        List(selection: Binding<UUID?>(
            get: { model.selectedResponseExampleID ?? model.draftExamples.first?.id },
            set: { model.selectResponseExample(id: $0) }
        )) {
            ForEach(model.draftExamples) { example in
                let info = ResponseExampleSupport.present(example)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("\(example.statusCode)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(statusTint(example.statusCode))
                        Text(example.name)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                    }
                    Text("\(info.sizeText) · \(info.savedAtText)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.vertical, 2)
                .tag(example.id)
                .contextMenu {
                    Button(L10n.t("复制正文", "Copy Body")) { copyExampleBody(example) }
                        .disabled(example.bodyText.isEmpty)
                    Button(L10n.t("重命名…", "Rename…")) { beginRenameExample(example) }
                    Divider()
                    Button(L10n.t("删除", "Delete"), role: .destructive) { model.deleteResponseExample(id: example.id) }
                }
            }
        }
        .listStyle(.sidebar)
    }

    /// 右侧示例详情：名称 / 状态 / 大小 / 时间 / 请求行 + 操作按钮 + 提示条 + 只读正文 + 响应头。
    @ViewBuilder
    private var exampleDetail: some View {
        if let info = model.responseExamplePresentation {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(info.name)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                        Text(info.statusText)
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(statusTint(info.statusCode))
                        if let contentType = info.contentTypeText {
                            Text(ResponsePanelView.mimeEssence(contentType) ?? contentType)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                                )
                                .help(contentType)
                        }
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 10) {
                        Text(info.sizeText)
                        Text(info.savedAtText)
                        if let requestLine = info.requestLine {
                            Text(requestLine)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                                .help(requestLine)
                        }
                        Spacer(minLength: 0)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Button {
                            copyExampleBody(model.draftExamples.first(where: { $0.id == info.id }))
                        } label: {
                            Label(L10n.t("复制正文", "Copy Body"), systemImage: "doc.on.doc")
                        }
                        .controlSize(.small)
                        .disabled(!info.canCopyBody)
                        .help(L10n.t("复制示例正文到剪贴板", "Copy the example body to the clipboard"))
                        Button {
                            if let example = model.draftExamples.first(where: { $0.id == info.id }) {
                                beginRenameExample(example)
                            }
                        } label: {
                            Label(L10n.t("重命名…", "Rename…"), systemImage: "pencil")
                        }
                        .controlSize(.small)
                        Button(role: .destructive) {
                            model.deleteResponseExample(id: info.id)
                        } label: {
                            Label(L10n.t("删除", "Delete"), systemImage: "trash")
                        }
                        .controlSize(.small)
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                Hairline()
                if let note = info.truncationNote {
                    exampleNoteRow(icon: "scissors", text: note)
                    Hairline()
                }
                if let note = info.omittedHeaderNote {
                    exampleNoteRow(icon: "lock", text: note)
                    Hairline()
                }
                if let placeholder = info.bodyPlaceholder {
                    VStack(spacing: 6) {
                        Image(systemName: info.bodyText.isEmpty ? "doc" : "text.alignleft")
                            .font(.system(size: 24))
                            .foregroundStyle(.tertiary)
                        Text(placeholder)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView([.vertical, .horizontal]) {
                        Text(info.bodyText)
                            .font(.system(size: editorFontSize, design: .monospaced))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                if !info.headers.isEmpty {
                    Hairline()
                    DisclosureGroup(L10n.t("响应头（\(info.headers.count)）", "Headers (\(info.headers.count))")) {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(info.headers.enumerated()), id: \.offset) { _, header in
                                Text("\(header.name): \(header.value)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(.top, 4)
                    }
                    .font(.caption)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                }
            }
        } else {
            Text(L10n.t("在左侧选择一个示例查看正文", "Select an example on the left to view it"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func exampleNoteRow(icon: String, text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private func beginRenameExample(_ example: ResponseExample) {
        renameExampleText = example.name
        renameExampleTarget = example
    }

    private func copyExampleBody(_ example: ResponseExample?) {
        guard let example, !example.bodyText.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(example.bodyText, forType: .string)
        model.message = L10n.t("已复制示例正文", "Example body copied")
    }

    // MARK: - 测试（断言结果 / 脚本错误 / 脚本日志）

    private var testsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let result = model.executionResult {
                    executionContent(result)
                } else if model.isSending {
                    testsPlaceholder(L10n.t("发送完成后显示断言结果与脚本日志", "Assertion results and script logs appear once the request finishes"))
                } else if let error = model.responseError {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(L10n.t("请求未完成，脚本与断言未执行", "The request did not complete, so scripts and assertions did not run"), systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                } else if model.response != nil {
                    testsPlaceholder(L10n.t("这次请求没有配置断言或脚本。可以在「断言」里添加规则，或在「脚本」里写 assert.*。", "This request has no assertions or scripts. Add rules in the Assertions tab, or write assert.* in a script."))
                } else {
                    testsPlaceholder(L10n.t("还没有测试结果。发送请求后在这里看断言结果、脚本错误和日志。", "No test results yet. Send the request to see assertion results, script errors and logs here."))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
    }

    private func testsPlaceholder(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func executionContent(_ result: ExecutionResult) -> some View {
        if result.aborted {
            Label(L10n.t("前置脚本出错，请求未发送", "The pre-request script failed, so the request was not sent"), systemImage: "xmark.octagon.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(.red)
        }
        if let error = result.preRequestError {
            scriptErrorBox(title: L10n.t("前置脚本错误", "Pre-request script error"), error: error)
        }
        if let error = result.postResponseError {
            scriptErrorBox(title: L10n.t("后置脚本错误", "Post-request script error"), error: error)
        }
        if !result.assertions.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(L10n.t("断言", "Assertions"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if let summary = result.assertionSummary {
                        Text(summary)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(result.hasFailedAssertions ? Color.red : Color.green)
                    }
                }
                ForEach(Array(result.assertions.enumerated()), id: \.offset) { _, outcome in
                    AssertionOutcomeRow(outcome: outcome)
                }
            }
        } else if !result.aborted && result.scriptError == nil {
            testsPlaceholder(L10n.t("没有执行任何断言", "No assertions were run"))
        }
        if !result.scriptLogs.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.t("脚本日志", "Script Logs"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(ScriptEditorSupport.formattedLogs(result.scriptLogs))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color(nsColor: .textBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                    )
            }
        }
    }

    private func scriptErrorBox(title: String, error: ScriptErrorInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(.orange)
            Text(error.message)
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let line = error.line {
                Text(L10n.t(
                    "第 \(line) 行\(error.column.map { "第 \($0) 列" } ?? "") · \(error.kind.rawValue)",
                    "Line \(line)\(error.column.map { ", column \($0)" } ?? "") · \(error.kind.rawValue)"
                ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let detail = error.detail, detail != error.message {
                Text(detail)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                    .lineLimit(4)
            }
        }
    }

    // MARK: - 响应体

    private func availableModes(_ display: ResponseBodyDisplay) -> [ResponseBodyMode] {
        if display.isImage { return [] }
        return display.isJSON ? [.tree, .pretty, .raw] : [.text, .raw]
    }

    private func effectiveMode(_ display: ResponseBodyDisplay) -> ResponseBodyMode {
        let modes = availableModes(display)
        return modes.contains(bodyMode) ? bodyMode : (modes.first ?? .raw)
    }

    private func bodyTab(_ response: HTTPResponse) -> some View {
        Group {
            if let display = model.responseDisplay {
                let mode = effectiveMode(display)
                let state = model.responseTextView
                VStack(alignment: .leading, spacing: 0) {
                    // GraphQL 响应：结果条（data 正常 / errors 列表 / 解析失败）在响应体上方；
                    // 结果由 `ensureGraphQLResponseParsed()` 按需解析一次（下面的 task 触发），视图只读缓存。
                    if model.responseIsGraphQL, let graphQL = model.graphQLResponsePresentation {
                        GraphQLResultBar(presentation: graphQL)
                        Hairline()
                    }
                    bodyToolbar(display, mode: mode, text: state?.text ?? "")
                    Hairline()
                    bodyContent(response, display: display, mode: mode, state: state)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    if let note = bodyFooterNote(display, mode: mode, state: state) {
                        Hairline()
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "info.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                    }
                }
                .background(Color(nsColor: .textBackgroundColor))
                // 显示模式变化（切树状 / Pretty / Raw / Text）或换响应时按需加载：
                // 树状才构建 JSON 树（后台解析），Pretty 才格式化，Raw / Text 只读文件前缀。
                .task(id: ResponseTextLoadKey(fileURL: response.body.fileURL, mode: mode)) {
                    // GraphQL 响应：进入响应体 tab（或换响应）时按需解析一次结果条（缓存，不在 body 里重算）。
                    if model.responseIsGraphQL { model.ensureGraphQLResponseParsed() }
                    guard !display.isBinary, !display.isImage else { return }
                    if mode == .tree {
                        model.loadResponseTree()
                    } else {
                        model.loadResponseText(pretty: mode == .pretty)
                    }
                }
            } else {
                // 首次进入 / 新响应：先按需分类（只读头 4 KB），不解析 JSON。
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task(id: response.body.fileURL) {
                        model.ensureResponseDisplayLoaded()
                    }
            }
        }
    }

    private func bodyToolbar(_ display: ResponseBodyDisplay, mode: ResponseBodyMode, text: String) -> some View {
        HStack(spacing: 10) {
            // 图片响应只有「预览」一种展示方式，不显示树状 / Pretty / Raw / Text 分段
            if !display.isImage {
                let modes = availableModes(display)
                Picker(L10n.t("显示方式", "Display Mode"), selection: Binding(
                    get: { mode },
                    set: { bodyMode = $0 }
                )) {
                    ForEach(modes) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: modes.count >= 3 ? 200 : 140)
                .help(L10n.t(
                    "树状：可展开 / 折叠的 JSON 树（按需解析）；Raw：原始文本（不解析）；Text：纯文本折行；Pretty：按需格式化 + 高亮（JSON）",
                    "Tree: an expandable JSON tree, parsed on demand; Raw: the original text, unparsed; Text: plain text with wrapping; Pretty: formatted and highlighted JSON, parsed on demand"
                ))
            }

            // Content-Type 小标签（短标签 + 悬停看完整头）
            Text(display.label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                )
                .help(display.contentType ?? L10n.t("响应没有 Content-Type 头", "The response has no Content-Type header"))

            Spacer(minLength: 0)

            if display.isImage {
                Button {
                    copyImage()
                } label: {
                    Label(L10n.t("复制", "Copy"), systemImage: "doc.on.doc")
                }
                .controlSize(.small)
                .disabled(!isImageCopyable(display, response: model.response))
                .help(L10n.t("复制图片到剪贴板", "Copy the image to the clipboard"))

                Button {
                    saveResponseBody()
                } label: {
                    Label(L10n.t("另存为…", "Save As…"), systemImage: "square.and.arrow.down")
                }
                .controlSize(.small)
                .help(L10n.t("把图片原始字节另存为文件…", "Save the image's raw bytes as a file…"))
            } else {
                Button {
                    copyDisplayedText(text)
                } label: {
                    Label(L10n.t("复制", "Copy"), systemImage: "doc.on.doc")
                }
                .controlSize(.small)
                .disabled(text.isEmpty || mode == .tree)
                .help(mode == .tree
                      ? L10n.t("树状视图下请用右键菜单复制路径 / 值，或双击叶子复制值", "In tree view, right-click to copy a path or value, or double-click a leaf to copy its value")
                      : L10n.t("复制当前显示方式的完整文本（Raw / Pretty / Text，最多 200,000 字符）", "Copy the full text for the current display mode (Raw / Pretty / Text, up to 200,000 characters)"))

                Button {
                    saveResponseBody()
                } label: {
                    Label(L10n.t("另存为…", "Save As…"), systemImage: "square.and.arrow.down")
                }
                .controlSize(.small)
                .help(L10n.t("把响应原始字节另存为文件…", "Save the response's raw bytes as a file…"))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func bodyContent(
        _ response: HTTPResponse,
        display: ResponseBodyDisplay,
        mode: ResponseBodyMode,
        state: ResponseTextViewState?
    ) -> some View {
        if display.isImage {
            ResponseImageView(body: response.body, display: display)
        } else if display.isBinary {
            VStack(spacing: 6) {
                Image(systemName: "doc")
                    .font(.system(size: 28))
                    .foregroundStyle(.tertiary)
                Text(L10n.t("二进制响应，\(byteText(response.body.byteCount))", "Binary response, \(byteText(response.body.byteCount))"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let contentType = display.contentType {
                    Text(contentType)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if mode == .tree {
            responseTreeContent()
        } else if let state {
            if state.text.isEmpty {
                Text(L10n.t("响应体为空", "The response body is empty"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // 大响应默认只渲染前 32,000 个字符 + 「显示全部」（见 ResponseTextRenderPolicy）：
                // 换响应 / 换显示方式时用 `.id` 重建，展开状态回到默认上限。
                let renderIdentity = "\(response.body.fileURL.path)|\(mode.rawValue)|\(state.isPretty)"
                switch mode {
                case .pretty:
                    RenderedResponseText(
                        text: state.text,
                        fontSize: editorFontSize,
                        highlight: state.isPretty ? .json : .none,
                        showLineNumbers: showLineNumbers,
                        wrapsLines: false
                    )
                    .id(renderIdentity)
                case .raw:
                    RenderedResponseText(
                        text: state.text,
                        fontSize: editorFontSize,
                        highlight: .none,
                        showLineNumbers: showLineNumbers,
                        wrapsLines: false
                    )
                    .id(renderIdentity)
                case .text:
                    RenderedResponseText(
                        text: state.text,
                        fontSize: editorFontSize,
                        highlight: .none,
                        showLineNumbers: false,
                        wrapsLines: true
                    )
                    .id(renderIdentity)
                case .tree:
                    EmptyView()
                }
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - 响应体 JSON 树（「树状」模式）

    @ViewBuilder
    private func responseTreeContent() -> some View {
        switch model.responseTreeState {
        case .ready(let document):
            JSONTreeView(document: document, fontSize: editorFontSize)
                .id(model.response?.body.fileURL)
        case .idle, .loading:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .tooLarge(let byteCount):
            treePlaceholder(
                icon: "exclamationmark.triangle",
                text: L10n.t(
                    "响应过大，树状视图仅支持小于 \(Self.formattedByteCount(JSONTreeLimits.maxSourceBytes)) 且不超过 \(Self.formattedCharacterCount(JSONTreeLimits.maxSourceCharacters)) 字符的 JSON（当前 \(byteText(byteCount))）。可改用 Pretty / Raw 查看。",
                    "The response is too large for the tree view: it supports JSON under \(Self.formattedByteCount(JSONTreeLimits.maxSourceBytes)) and \(Self.formattedCharacterCount(JSONTreeLimits.maxSourceCharacters)) characters (current: \(byteText(byteCount))). Use Pretty or Raw instead."
                )
            )
        case .invalid(let line, let column, let message):
            treePlaceholder(
                icon: "exclamationmark.triangle",
                text: L10n.t(
                    "响应声明为 JSON，但不是合法 JSON（第 \(line) 行第 \(column) 列：\(message)），无法显示树状视图。可改用 Raw 查看原文。",
                    "The response claims to be JSON but is not valid JSON (line \(line), column \(column)), so the tree view is unavailable. Switch to Raw to see the text."
                )
            )
        }
    }

    private func treePlaceholder(icon: String, text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 24))
                .foregroundStyle(.orange)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 字符上限的千分位写法（200,000）。
    private static func formattedCharacterCount(_ count: Int) -> String {
        NumberFormatter.localizedString(from: NSNumber(value: count), number: .decimal)
    }

    private func bodyFooterNote(_ display: ResponseBodyDisplay, mode: ResponseBodyMode, state: ResponseTextViewState?) -> String? {
        if let state, state.isTruncated {
            let limitText = NumberFormatter.localizedString(from: NSNumber(value: AppModel.bodyPreviewLimit), number: .decimal)
            let total = byteText(state.totalByteCount)
            var note = L10n.t("响应体过大：仅显示前 \(limitText) 个字符（约 200 KB，总大小 \(total)），完整响应可点「另存为…」保存", "The response body is too large: only the first \(limitText) characters (about 200 KB of \(total)) are shown. Use Save As… to save the full response.")
            if display.isJSON {
                note += L10n.t("；被截断的内容不做格式化", "; the truncated part is not formatted")
            }
            return note
        }
        if mode == .pretty, display.isJSON, let state, state.prettyFailed {
            return L10n.t("响应声明为 JSON，但内容不是合法 JSON，按原文显示", "The response claims to be JSON but is not valid JSON, so it is shown as raw text")
        }
        return nil
    }

    private func copyDisplayedText(_ text: String) {
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    private func isImageCopyable(_ display: ResponseBodyDisplay, response: HTTPResponse?) -> Bool {
        guard let response else { return false }
        let byteCount = response.body.byteCount
        return display.isImagePreviewable && byteCount > 0 && byteCount <= ResponseImageView.previewByteLimit
    }

    /// 图片响应的「复制」：优先把原始图片字节按对应 UTI 写进剪贴板（不重编码、不掉分辨率）；
    /// 系统认不出该 MIME 时退回写下采样后的缩略图 NSImage。
    private func copyImage() {
        guard let response = model.response,
              let display = model.responseDisplay,
              display.isImagePreviewable,
              response.body.byteCount > 0 else { return }
        let pasteboard = NSPasteboard.general
        if let mime = display.imageFormat?.mimeType ?? display.imageMIMEType,
           let utType = UTType(mimeType: mime),
           let data = try? response.body.readAll() {
            pasteboard.clearContents()
            if pasteboard.setData(data, forType: NSPasteboard.PasteboardType(utType.identifier)) {
                model.message = L10n.t("已复制图片到剪贴板", "Image copied to the clipboard")
                return
            }
        }
        if let preview = ResponseImageView.makePreview(from: response.body, display: display) {
            pasteboard.clearContents()
            pasteboard.writeObjects([preview.image])
            model.message = L10n.t("已复制图片到剪贴板", "Image copied to the clipboard")
        }
    }

    /// 另存为：把落盘的响应体原始文件整份拷到目标位置（不整块读进内存）。
    private func saveResponseBody() {
        guard let response = model.response else { return }
        let body = response.body
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        let detectedImageFormat = model.responseDisplay?.imageFormat
        panel.nameFieldStringValue = Self.suggestedSaveName(
            for: response.contentType,
            detectedImageFormat: detectedImageFormat
        )
        if let essence = Self.mimeEssence(response.contentType), let type = UTType(mimeType: essence) {
            panel.allowedContentTypes = [type]
        } else if let ext = detectedImageFormat?.fileExtension, let type = UTType(filenameExtension: ext) {
            panel.allowedContentTypes = [type]
        }
        let completion: (NSApplication.ModalResponse) -> Void = { [model] result in
            guard result == .OK, let url = panel.url else { return }
            let sourceFileURL = body.fileURL
            Task { @MainActor in
                do {
                    try await Task.detached(priority: .userInitiated) {
                        let fm = FileManager.default
                        if fm.fileExists(atPath: url.path) {
                            try fm.removeItem(at: url)
                        }
                        try fm.copyItem(at: sourceFileURL, to: url)
                    }.value
                    model.message = L10n.t("已另存为 \(url.lastPathComponent)", "Saved as \(url.lastPathComponent)")
                } catch {
                    model.message = L10n.t("另存失败：\(error.localizedDescription)", "Save failed: \(error.localizedDescription)")
                }
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }

    /// MIME 主类型（去掉 `; charset=…` 之类的参数），小写。
    static func mimeEssence(_ contentType: String?) -> String? {
        guard let contentType else { return nil }
        let essence = contentType.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let trimmed = essence.trimmingCharacters(in: .whitespaces).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 「另存为…」默认文件名：按 Content-Type 给个像样的扩展名；
    /// `detectedImageFormat` 是 Core 按魔数识别出的图片格式（没有 image Content-Type 时兜底扩展名）。
    static func suggestedSaveName(for contentType: String?, detectedImageFormat: ResponseImageFormat? = nil) -> String {
        let essence = mimeEssence(contentType) ?? ""
        let ext: String
        if essence.hasPrefix("image/"), let subtype = essence.split(separator: "/").last, !subtype.isEmpty {
            if essence.contains("svg") {
                ext = "svg"
            } else if let format = ResponseImageFormat(mimeSubtype: String(subtype)) {
                ext = format.fileExtension
            } else {
                ext = String(subtype)
            }
        } else {
            switch essence {
            case "application/json", "text/json": ext = "json"
            case "text/html", "application/xhtml+xml": ext = "html"
            case "application/xml", "text/xml": ext = "xml"
            case "text/plain": ext = "txt"
            case "text/csv": ext = "csv"
            case "text/javascript", "application/javascript": ext = "js"
            default:
                if essence.contains("json") {
                    ext = "json"
                } else if essence.contains("html") {
                    ext = "html"
                } else if essence.contains("xml") {
                    ext = "xml"
                } else if let detectedImageFormat {
                    ext = detectedImageFormat.fileExtension
                } else {
                    ext = "bin"
                }
            }
        }
        return "response.\(ext)"
    }

    // MARK: - 响应头 / 耗时

    private func headersTab(_ response: HTTPResponse) -> some View {
        let rows = response.headers.keys.sorted().map {
            HeaderRow(id: $0, name: $0, value: response.headers[$0] ?? "")
        }
        // 响应带 Set-Cookie 时在响应头 tab 顶部显示「Set-Cookie（N 条）」小节（可折叠）；没有就不显示。
        // 解析用响应最终 URL（`finalURL`）还原 domain / 默认 path；解析失败的条目原样显示。
        let cookieRows = ResponseCookieSupport.rows(
            setCookieHeaders: response.setCookieHeaders,
            requestURL: response.finalURL
        )
        return Group {
            if rows.isEmpty && cookieRows.isEmpty {
                Text(L10n.t("没有响应头", "No response headers"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    if !cookieRows.isEmpty {
                        ResponseCookieSection(rows: cookieRows)
                        Hairline()
                    }
                    if rows.isEmpty {
                        Text(L10n.t("没有其它响应头", "No other response headers"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Table(rows) {
                            TableColumn(L10n.t("名称", "Name"), value: \.name)
                                .width(min: 140, ideal: 200)
                            TableColumn(L10n.t("值", "Value"), value: \.value)
                        }
                        .alternatingRowBackgrounds()
                    }
                }
            }
        }
    }

    private func timingTab(_ response: HTTPResponse) -> some View {
        Form {
            Section(L10n.t("本次请求", "This Request")) {
                LabeledContent(L10n.t("状态码", "Status Code"), value: "\(response.statusCode)")
                LabeledContent(L10n.t("总耗时", "Total Time"), value: String(format: "%.0f ms", response.durationMs))
                LabeledContent(L10n.t("响应体大小", "Response Body Size"), value: byteText(response.byteCount))
                if let url = response.finalURL {
                    LabeledContent(L10n.t("最终 URL", "Final URL")) {
                        Text(url.absoluteString)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            Section {
                Text(L10n.t("分阶段耗时（DNS / 连接 / TLS / 首字节）后续版本接入。", "Per-phase timings (DNS / connect / TLS / time to first byte) are coming in a later version."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func statusTint(_ code: Int) -> Color {
        switch code {
        case 200..<300: return .green
        case 300..<400: return .blue
        case 400..<500: return .orange
        default: return .red
        }
    }

    private func byteText(_ bytes: Int) -> String {
        Self.formattedByteCount(bytes)
    }

    static func formattedByteCount(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
        return String(format: "%.2f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    /// 下载进度文案：「下载中 1.2 MB / 3.4 MB」；总大小未知时只显示已下载字节数。
    static func downloadProgressText(_ progress: HTTPDownloadProgress) -> String {
        if let expected = progress.expectedBytes, expected > 0 {
            let received = min(progress.bytesReceived, expected)
            return L10n.t("下载中 \(formattedByteCount(Int(received))) / \(formattedByteCount(Int(expected)))", "Downloading \(formattedByteCount(Int(received))) / \(formattedByteCount(Int(expected)))")
        }
        return L10n.t("下载中 \(formattedByteCount(Int(progress.bytesReceived)))", "Downloading \(formattedByteCount(Int(progress.bytesReceived)))")
    }
}

/// 响应体文本按需加载的 key（响应体文件或显示模式变了就重新加载）。
private struct ResponseTextLoadKey: Hashable {
    let fileURL: URL
    let mode: ResponseBodyMode
}

/// 响应头表格的一行。
struct HeaderRow: Identifiable {
    let id: String
    let name: String
    let value: String
}

/// 断言结果的一行：✓/✗ + 名称 + 消息 + 实际 / 期望。
private struct AssertionOutcomeRow: View {
    let outcome: AssertionOutcome

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: outcome.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(outcome.passed ? Color.green : Color.red)
                .font(.callout)
            VStack(alignment: .leading, spacing: 2) {
                Text(outcome.name)
                    .font(.callout.weight(.medium))
                    .textSelection(.enabled)
                Text(outcome.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if outcome.actual != nil || outcome.expected != nil {
                    HStack(alignment: .firstTextBaseline, spacing: 14) {
                        if let actual = outcome.actual {
                            Text(L10n.t("实际：\(actual)", "Actual: \(actual)"))
                                .lineLimit(2)
                        }
                        if let expected = outcome.expected {
                            Text(L10n.t("期望：\(expected)", "Expected: \(expected)"))
                                .lineLimit(2)
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                }
            }
            Spacer(minLength: 0)
        }
    }
}
