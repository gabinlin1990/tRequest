import SwiftUI
import AppKit
import UniformTypeIdentifiers
import TRequestCore

/// 响应体查看器的显示方式。
/// - `.pretty`：JSON 专用——格式化（2 空格、保序）+ 语法高亮 + 行号；
/// - `.raw`：原始文本（等宽、不格式化、不折行、带行号）；
/// - `.text`：纯文本阅读（等宽、自动折行、无行号、无高亮）。
enum ResponseBodyMode: String, CaseIterable, Identifiable {
    case pretty = "Pretty"
    case raw = "Raw"
    case text = "Text"

    var id: String { rawValue }
}

/// 响应区：顶部状态行 + 分段 tab（响应体 / 响应头 / 耗时 / 测试）。
struct ResponsePanelView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("editorFontSize") private var editorFontSize: Double = 12
    @AppStorage("showLineNumbers") private var showLineNumbers: Bool = true
    @State private var tab: ResponseTab = .body
    /// 默认不解析 JSON：JSON 响应默认 Raw，其它默认 Text；Pretty 由用户主动切换后才解析。
    @State private var bodyMode: ResponseBodyMode = .raw

    enum ResponseTab: String, CaseIterable, Identifiable {
        case body = "响应体"
        case headers = "响应头"
        case timing = "耗时"
        case tests = "测试"

        var id: String { rawValue }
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
        .onChange(of: model.response, initial: true) { _, _ in
            model.ensureResponseDisplayLoaded()
            bodyMode = (model.responseDisplay?.isJSON ?? false) ? .raw : .text
        }
    }

    // MARK: - 状态行

    private var statusRow: some View {
        HStack(spacing: 16) {
            Text("响应")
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
                metric("耗时", String(format: "%.0f ms", response.durationMs))
                metric("大小", byteText(response.byteCount))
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
                    Text("等待响应…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("还没有响应")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                // 前置脚本出错中止发送时没有响应，但结果里有脚本错误，状态行也给一个小提示。
                executionSummaryBadge
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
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
                    .help(result.hasFailedAssertions ? "有断言失败，切到「测试」看详情" : "全部断言通过")
            }
            if let error = result.scriptError {
                Label("脚本出错", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
                    .help(error.message)
            }
        }
    }

    // MARK: - tab 条

    private var tabBar: some View {
        HStack(spacing: 10) {
            Picker("响应内容", selection: $tab) {
                ForEach(ResponseTab.allCases) { item in
                    Text(tabTitle(item)).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 360)

            Spacer()

            if tab == .body && model.response != nil && bodyMode != .text && !(model.responseDisplay?.isImage ?? false) {
                Toggle("显示行号", isOn: $showLineNumbers)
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
        guard item == .tests else { return item.rawValue }
        guard let result = model.executionResult else { return item.rawValue }
        if result.failedCount > 0 {
            return "测试 \(result.failedCount)✗"
        }
        if result.scriptError != nil || result.aborted {
            return "测试 ⚠"
        }
        if !result.assertions.isEmpty {
            return "测试 ✓"
        }
        return item.rawValue
    }

    // MARK: - 内容

    @ViewBuilder
    private var content: some View {
        if tab == .tests {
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
            Text("填好 URL 后按 ⌘↩ 发送。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - 测试（断言结果 / 脚本错误 / 脚本日志）

    private var testsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let result = model.executionResult {
                    executionContent(result)
                } else if model.isSending {
                    testsPlaceholder("发送完成后显示断言结果与脚本日志")
                } else if let error = model.responseError {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("请求未完成，脚本与断言未执行", systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                } else if model.response != nil {
                    testsPlaceholder("这次请求没有配置断言或脚本。可以在「断言」里添加规则，或在「脚本」里写 assert.*。")
                } else {
                    testsPlaceholder("还没有测试结果。发送请求后在这里看断言结果、脚本错误和日志。")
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
            Label("前置脚本出错，请求未发送", systemImage: "xmark.octagon.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(.red)
        }
        if let error = result.preRequestError {
            scriptErrorBox(title: "前置脚本错误", error: error)
        }
        if let error = result.postResponseError {
            scriptErrorBox(title: "后置脚本错误", error: error)
        }
        if !result.assertions.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("断言")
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
            testsPlaceholder("没有执行任何断言")
        }
        if !result.scriptLogs.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("脚本日志")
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
                Text("第 \(line) 行\(error.column.map { "第 \($0) 列" } ?? "") · \(error.kind.rawValue)")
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
        return display.isJSON ? [.pretty, .raw] : [.text, .raw]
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
                // 显示模式变化（切 Pretty / Raw / Text）或换响应时按需读文本；
                // Pretty 才解析 JSON，Raw / Text 只读文件前缀。
                .task(id: ResponseTextLoadKey(fileURL: response.body.fileURL, mode: mode)) {
                    // GraphQL 响应：进入响应体 tab（或换响应）时按需解析一次结果条（缓存，不在 body 里重算）。
                    if model.responseIsGraphQL { model.ensureGraphQLResponseParsed() }
                    guard !display.isBinary, !display.isImage else { return }
                    model.loadResponseText(pretty: mode == .pretty)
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
            // 图片响应只有「预览」一种展示方式，不显示 Pretty / Raw / Text 分段
            if !display.isImage {
                Picker("显示方式", selection: Binding(
                    get: { mode },
                    set: { bodyMode = $0 }
                )) {
                    ForEach(availableModes(display)) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 140)
                .help("Raw：原始文本（不解析）；Text：纯文本折行；Pretty：按需格式化 + 高亮（JSON）")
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
                .help(display.contentType ?? "响应没有 Content-Type 头")

            Spacer(minLength: 0)

            if display.isImage {
                Button {
                    copyImage()
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                }
                .controlSize(.small)
                .disabled(!isImageCopyable(display, response: model.response))
                .help("复制图片到剪贴板")

                Button {
                    saveResponseBody()
                } label: {
                    Label("另存为…", systemImage: "square.and.arrow.down")
                }
                .controlSize(.small)
                .help("把图片原始字节另存为文件…")
            } else {
                Button {
                    copyDisplayedText(text)
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                }
                .controlSize(.small)
                .disabled(text.isEmpty)
                .help("复制当前显示的文本")

                Button {
                    saveResponseBody()
                } label: {
                    Label("另存为…", systemImage: "square.and.arrow.down")
                }
                .controlSize(.small)
                .help("把响应原始字节另存为文件…")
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
                Text("二进制响应，\(byteText(response.body.byteCount))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let contentType = display.contentType {
                    Text(contentType)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let state {
            if state.text.isEmpty {
                Text("响应体为空")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                switch mode {
                case .pretty:
                    CodeTextEditor(
                        text: .constant(state.text),
                        fontSize: editorFontSize,
                        isEditable: false,
                        highlight: state.isPretty ? .json : .none,
                        showLineNumbers: showLineNumbers,
                        wrapsLines: false
                    )
                case .raw:
                    CodeTextEditor(
                        text: .constant(state.text),
                        fontSize: editorFontSize,
                        isEditable: false,
                        highlight: .none,
                        showLineNumbers: showLineNumbers,
                        wrapsLines: false
                    )
                case .text:
                    CodeTextEditor(
                        text: .constant(state.text),
                        fontSize: editorFontSize,
                        isEditable: false,
                        highlight: .none,
                        showLineNumbers: false,
                        wrapsLines: true
                    )
                }
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func bodyFooterNote(_ display: ResponseBodyDisplay, mode: ResponseBodyMode, state: ResponseTextViewState?) -> String? {
        if let state, state.isTruncated {
            let limitText = NumberFormatter.localizedString(from: NSNumber(value: AppModel.bodyPreviewLimit), number: .decimal)
            let total = byteText(state.totalByteCount)
            var note = "响应体过大：仅显示前 \(limitText) 个字符（约 200 KB，总大小 \(total)），完整响应可点「另存为…」保存"
            if display.isJSON {
                note += "；被截断的内容不做格式化"
            }
            return note
        }
        if mode == .pretty, display.isJSON, let state, state.prettyFailed {
            return "响应声明为 JSON，但内容不是合法 JSON，按原文显示"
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
                model.message = "已复制图片到剪贴板"
                return
            }
        }
        if let preview = ResponseImageView.makePreview(from: response.body, display: display) {
            pasteboard.clearContents()
            pasteboard.writeObjects([preview.image])
            model.message = "已复制图片到剪贴板"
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
                    model.message = "已另存为 \(url.lastPathComponent)"
                } catch {
                    model.message = "另存失败：\(error.localizedDescription)"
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
                Text("没有响应头")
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
                        Text("没有其它响应头")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Table(rows) {
                            TableColumn("名称", value: \.name)
                                .width(min: 140, ideal: 200)
                            TableColumn("值", value: \.value)
                        }
                        .alternatingRowBackgrounds()
                    }
                }
            }
        }
    }

    private func timingTab(_ response: HTTPResponse) -> some View {
        Form {
            Section("本次请求") {
                LabeledContent("状态码", value: "\(response.statusCode)")
                LabeledContent("总耗时", value: String(format: "%.0f ms", response.durationMs))
                LabeledContent("响应体大小", value: byteText(response.byteCount))
                if let url = response.finalURL {
                    LabeledContent("最终 URL") {
                        Text(url.absoluteString)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            Section {
                Text("分阶段耗时（DNS / 连接 / TLS / 首字节）后续版本接入。")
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
            return "下载中 \(formattedByteCount(Int(received))) / \(formattedByteCount(Int(expected)))"
        }
        return "下载中 \(formattedByteCount(Int(progress.bytesReceived)))"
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
                            Text("实际：\(actual)")
                                .lineLimit(2)
                        }
                        if let expected = outcome.expected {
                            Text("期望：\(expected)")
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
