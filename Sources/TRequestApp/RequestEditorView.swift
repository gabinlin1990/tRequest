import SwiftUI
import TRequestCore

/// 请求编辑区的分段：参数 / 请求头 / GraphQL 或请求体 / 认证 / 变量 / 脚本 / 断言。
/// 「GraphQL」只在 GraphQL 模式显示，「请求体」在 SSE / GraphQL 模式隐藏。
enum RequestTab: String, CaseIterable, Identifiable {
    case params = "参数"
    case headers = "请求头"
    case graphql = "GraphQL"
    case body = "请求体"
    case auth = "认证"
    case variables = "变量"
    case scripts = "脚本"
    case assertions = "断言"

    var id: String { rawValue }
}

/// 请求编辑区：请求名 + 分段 tab（铺满宽度）+ 当前 tab 内容。
struct RequestEditorView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("editorFontSize") private var editorFontSize: Double = 12
    @State private var tab: RequestTab = .params
    /// 超时覆盖输入框的文本（nil = 空 = 用全局超时；非法输入不写模型、内联提示）。
    @State private var timeoutText: String = ""
    @State private var timeoutError: String?

    var body: some View {
        VStack(spacing: 0) {
            nameBar
            tabBar
            sseModeHintBar
            variableHintBar
            preparationWarningsBar
            Hairline()
            tabContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // 自动保存 + 变量提示：草稿字段变化后防抖落盘（0.6s）并防抖重算未解析占位符提示（0.3s）。
        // 提示是缓存值（`model.draftVariableHint`）：视图只读，不在 body 里逐键扫描草稿 / 查凭证（审计 Q2）。
        .onChange(of: model.draftName) { _, _ in draftDidChange() }
        .onChange(of: model.draftMethod) { _, _ in draftDidChange() }
        .onChange(of: model.draftRequestMode) { _, newValue in
            // SSE / WebSocket 不发送请求体：切到它们时把停在「请求体」tab 的视图挪到「参数」。
            if newValue != .http, tab == .body { tab = .params }
            draftDidChange()
        }
        .onChange(of: model.draftGraphQLEnabled) { _, enabled in
            // GraphQL 用专用编辑页替代「请求体」：切进 GraphQL 从请求体挪过去，切走时从 GraphQL 挪回请求体（SSE / WS 去参数）。
            if enabled, tab == .body {
                tab = .graphql
            } else if !enabled, tab == .graphql {
                tab = model.draftRequestMode == .http ? .body : .params
            }
            draftDidChange()
        }
        .onChange(of: model.draftGraphQLQuery) { _, _ in draftDidChange() }
        .onChange(of: model.draftGraphQLVariables) { _, _ in draftDidChange() }
        .onChange(of: model.draftGraphQLOperationName) { _, _ in draftDidChange() }
        .onChange(of: model.draftURL) { _, _ in draftDidChange() }
        .onChange(of: model.draftQueryItems) { _, _ in draftDidChange() }
        .onChange(of: model.draftHeaders) { _, _ in draftDidChange() }
        .onChange(of: model.draftVariables) { _, _ in draftDidChange() }
        .onChange(of: model.draftTimeoutOverride) { _, _ in
            syncTimeoutField()
            draftDidChange()
        }
        .onChange(of: model.draftRedirectPolicyOverride) { _, _ in draftDidChange() }
        .onChange(of: model.draftID) { _, _ in syncTimeoutField() }
        .onChange(of: model.draftBodyKind) { _, _ in draftDidChange() }
        .onChange(of: model.draftBodyText) { _, _ in draftDidChange() }
        .onChange(of: model.draftTextContentType) { _, _ in draftDidChange() }
        .onChange(of: model.draftFormItems) { _, _ in draftDidChange() }
        .onChange(of: model.draftMultipartParts) { _, _ in draftDidChange() }
        .onChange(of: model.draftBinaryBase64) { _, _ in draftDidChange() }
        .onChange(of: model.draftAuth) { _, _ in draftDidChange() }
        .onChange(of: model.draftPreRequestScript) { _, _ in draftDidChange() }
        .onChange(of: model.draftPostResponseScript) { _, _ in draftDidChange() }
        .onChange(of: model.draftAssertions) { _, _ in draftDidChange() }
        .onAppear { syncTimeoutField() }
    }

    /// 草稿字段改动：触发自动保存（0.6s 防抖）与变量提示重算（0.3s 防抖）。
    private func draftDidChange() {
        model.scheduleAutosave()
        model.scheduleVariableHintRefresh()
    }

    // MARK: - 名称

    private var nameBar: some View {
        HStack(spacing: 10) {
            TextField("请求名称", text: $model.draftName)
                .textFieldStyle(.plain)
                .font(.system(size: 15, weight: .semibold))
                .frame(maxWidth: 360)
                .help("请求名称，直接改就会保存")
            Picker("请求模式", selection: editorModeBinding) {
                ForEach(RequestEditorMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 270)
            .help("HTTP：普通请求；SSE：Server-Sent Events 事件流（响应逐条显示、可随时停止；不发送请求体，一般用 GET）；GraphQL：query / mutation + variables + operationName，以 JSON 请求体发送、响应按 data / errors 分区展示；WebSocket：ws:// / wss:// 长连接，响应区显示收发消息时间线 + 发送框（不发送请求体）")
            Spacer()
            Menu {
                ForEach(CodeSnippetLanguage.allCases, id: \.self) { language in
                    Button(language.displayName) {
                        model.copyDraftAsCode(language: language)
                    }
                }
            } label: {
                Label("复制为代码", systemImage: "doc.on.doc")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .controlSize(.small)
            .help("把当前请求（按当前环境解析变量）复制成代码：cURL / Swift / Python / JavaScript；编辑菜单的 ⇧⌘C 仍是复制为 cURL")
            .disabled(!model.draftIsPersisted)
            Text("已自动保存")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    // MARK: - 请求模式（HTTP / SSE / GraphQL / WebSocket）

    /// 分段选择器绑定：把四选模式映射到 `draftRequestMode` + `draftGraphQLEnabled`（互斥，切换不动各自的草稿缓冲）。
    private var editorModeBinding: Binding<RequestEditorMode> {
        Binding(
            get: {
                RequestEditorMode.resolve(
                    graphQLEnabled: model.draftGraphQLEnabled,
                    requestMode: model.draftRequestMode
                )
            },
            set: { mode in
                let fields = RequestEditorMode.fields(for: mode)
                model.draftRequestMode = fields.requestMode
                model.draftGraphQLEnabled = fields.graphQLEnabled
            }
        )
    }

    // MARK: - 分段 tab

    /// 当前模式可用的 tab：SSE / WebSocket 请求不发送请求体，隐藏「请求体」；GraphQL 模式用「GraphQL」页替代「请求体」。
    private var visibleTabs: [RequestTab] {
        RequestTab.allCases.filter { item in
            switch item {
            case .body:
                return model.draftRequestMode == .http && !model.draftGraphQLEnabled
            case .graphql:
                return model.draftGraphQLEnabled
            default:
                return true
            }
        }
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            Picker("请求内容", selection: $tab) {
                ForEach(visibleTabs) { item in
                    Text(title(for: item)).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 520)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private func title(for item: RequestTab) -> String {
        switch item {
        case .params:
            let count = model.draftQueryItems.filter(\.isUsable).count
            return count > 0 ? "参数 \(count)" : "参数"
        case .headers:
            let count = model.draftHeaders.filter(\.isUsable).count
            return count > 0 ? "请求头 \(count)" : "请求头"
        case .graphql:
            return "GraphQL"
        case .body:
            return "请求体"
        case .auth:
            return "认证"
        case .variables:
            let count = model.draftVariables.filter(\.isUsable).count
            return count > 0 ? "变量 \(count)" : "变量"
        case .scripts:
            let count = ScriptEditorSupport.nonEmptyScriptCount(
                pre: model.draftPreRequestScript,
                post: model.draftPostResponseScript
            )
            return count > 0 ? "脚本 \(count)" : "脚本"
        case .assertions:
            let count = model.draftAssertions.count
            return count > 0 ? "断言 \(count)" : "断言"
        }
    }

    // MARK: - 模式提示（一条小字：SSE / GraphQL / WebSocket）

    @ViewBuilder
    private var sseModeHintBar: some View {
        if model.draftGraphQLEnabled {
            modeHintRow(
                icon: "point.3.connected.trianglepath.dotted",
                text: "GraphQL 请求：Query / Variables / Operation Name 打成 JSON 请求体发送，Content-Type 为 application/json（手写了同名头就不覆盖）；方法 / URL 照旧（一般用 POST，URL 填 GraphQL endpoint）。切回 HTTP / SSE 后原来的草稿还在。",
                help: "GraphQL over HTTP：请求体 {\"query\":…,\"variables\":{…},\"operationName\":…}；三个字段都支持 {{变量}}，发送前解析。响应按 data / errors 在响应体上方显示结果条。"
            )
        } else if model.draftRequestMode == .websocket {
            modeHintRow(
                icon: "bolt.horizontal.circle",
                text: "WebSocket 请求：URL 填 ws:// 或 wss://（http/https 会按 ws/wss 处理）；连接后在响应区发送文本消息、查看收发时间线。握手会带上参数 / 请求头 / 认证 / Cookie；不发送请求体，不执行后置脚本 / 断言，消息不落盘。",
                help: "WebSocket：连接固定 GET 握手（无请求体）；地址只能是 ws / wss（http / https 自动映射）。发送文本上限 256 KB，入站单条上限 1 MB；时间线只留最近 500 条 / 2 MB 文本。"
            )
        } else if model.draftRequestMode == .sse {
            modeHintRow(
                icon: "dot.radiowaves.left.and.right",
                text: "SSE 请求：响应按事件流逐条显示，可随时停止；不发送请求体（一般用 GET），也不落盘、不执行后置脚本 / 断言。切回 HTTP 后原来的请求体还在。",
                help: "SSE（Server-Sent Events）：服务端推送的事件流。请求头自动补 Accept: text/event-stream（手写了就不覆盖）。"
            )
        }
    }

    private func modeHintRow(icon: String, text: String, help: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .help(help)
    }

    // MARK: - 未解析占位符提示（一条小字，不打扰、不弹窗）

    @ViewBuilder
    private var variableHintBar: some View {
        if let hint = model.draftVariableHint {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .help("在环境里补上这些变量，或检查拼写。没解析的占位符会原样保留并发出去。")
        }
    }

    // MARK: - 发送前准备阶段的告警（小字，不弹窗）

    /// 非法请求头被跳过、历史脱敏占位符被跳过等（`RequestPreparation.warnings`）：发送后在请求区顶部提示一行。
    @ViewBuilder
    private var preparationWarningsBar: some View {
        if !model.preparationWarnings.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text(model.preparationWarnings.joined(separator: "；"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .help("发送前准备请求时发现的问题（不拦发送）：被跳过的请求头不会被发出去。")
        }
    }

    // MARK: - 内容

    @ViewBuilder
    private var tabContent: some View {
        switch tab {
        case .params:
            KeyValueEditor(
                items: $model.draftQueryItems,
                keyTitle: "参数",
                keyPlaceholder: "参数名",
                valuePlaceholder: "值"
            )
        case .headers:
            KeyValueEditor(
                items: $model.draftHeaders,
                keyTitle: "请求头",
                keyPlaceholder: "Header 名",
                valuePlaceholder: "值"
            )
        case .graphql:
            GraphQLEditorTab()
        case .body:
            bodyEditor
        case .auth:
            authEditor
        case .variables:
            variablesEditor
        case .scripts:
            ScriptEditorTab()
        case .assertions:
            AssertionEditorTab()
        }
    }

    @ViewBuilder
    private var bodyEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("请求体类型", selection: $model.draftBodyKind) {
                ForEach(DraftBodyKind.allCases) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 420)
            .help("切换请求体类型。各类型已经填好的内容会各自保留，切回来还在；没有填内容的新类型按「无请求体」发送。")
            .padding(.horizontal, 16)
            .padding(.top, 16)
            switch model.draftBodyKind {
            case .none:
                Text(model.draftBodyKind.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(16)
            case .json, .text:
                rawBodyEditor
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
            case .form:
                formBodyEditor
            case .multipart:
                MultipartBodyEditor(parts: $model.draftMultipartParts, fontSize: editorFontSize)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .binary:
                BinaryBodyEditor()
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// JSON / 文本：共用一个等宽编辑器 + Content-Type 行（JSON 固定、文本可改）。
    private var rawBodyEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Content-Type")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if isJSONBody {
                    Text(RequestBody.jsonContentType)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text("固定")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                } else {
                    TextField(RequestBody.defaultTextContentType, text: $model.draftTextContentType)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                        .frame(width: 260)
                        .help("文本请求体的 Content-Type，留空按 text/plain 发送")
                }
                Spacer(minLength: 0)
            }
            if isJSONBody {
                jsonToolbar
            }
            CodeEditor(
                text: $model.draftBodyText,
                fontSize: editorFontSize,
                placeholder: isJSONBody ? "{\n  \"key\": \"value\"\n}" : "请求体文本",
                highlight: isJSONBody ? .json : .none,
                onFormat: isJSONBody ? { formatDraftBody() } : nil
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// 表单（application/x-www-form-urlencoded）：复用键值对行编辑。
    private var formBodyEditor: some View {
        VStack(alignment: .leading, spacing: 0) {
            KeyValueEditor(
                items: $model.draftFormItems,
                keyTitle: "字段",
                keyPlaceholder: "字段名",
                valuePlaceholder: "值"
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Text("Content-Type 自动为 \(RequestBody.formContentType)；只发送启用且字段名非空的行，值会做 URL 百分号编码。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
        }
    }

    // MARK: - JSON 请求体的小工具条（格式化 / 压缩 / 校验状态）

    private var isJSONBody: Bool { model.draftBodyKind == .json }

    private var draftBodyJSONStatus: DraftBodyJSONStatus {
        DraftBodyJSONStatus.evaluate(model.draftBodyText)
    }

    private var jsonToolbar: some View {
        let status = draftBodyJSONStatus
        return HStack(spacing: 8) {
            Button("格式化") { formatDraftBody() }
                .controlSize(.small)
                .disabled(status != .valid)
                .help("按 2 空格缩进格式化（⌘⇧F）")
            Text("⌘⇧F")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .help("编辑器聚焦时按 ⌘⇧F 格式化")
            Button("压缩") { minifyDraftBody() }
                .controlSize(.small)
                .disabled(status != .valid)
                .help("去掉空白压缩成单行")
            Spacer(minLength: 8)
            jsonStatusLabel(status)
        }
    }

    @ViewBuilder
    private func jsonStatusLabel(_ status: DraftBodyJSONStatus) -> some View {
        switch status {
        case .empty:
            EmptyView()
        case .valid:
            Label("JSON 有效", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case .containsVariables:
            Label("含变量占位符，暂不校验", systemImage: "curlybraces")
                .font(.caption)
                .foregroundStyle(.secondary)
                .help("请求体里有 {{变量}} 占位符，发出去前才会替换；占位符不是合法 JSON，所以这里不校验、不格式化。")
        case .invalid(let message, let line, let column):
            Label("第 \(line) 行：\(message)", systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .lineLimit(2)
                .truncationMode(.tail)
                .help("第 \(line) 行第 \(column) 列：\(message)")
        }
    }

    /// 格式化当前 JSON 草稿（只有校验通过才动手）。直接改 `draftBodyText`，走现有自动保存草稿路径。
    private func formatDraftBody() {
        guard isJSONBody, draftBodyJSONStatus == .valid,
              let formatted = JSONTools.prettyJSON(model.draftBodyText),
              formatted != model.draftBodyText else { return }
        model.draftBodyText = formatted
    }

    /// 压缩成单行。
    private func minifyDraftBody() {
        guard isJSONBody, draftBodyJSONStatus == .valid,
              let minified = JSONTools.minifyJSON(model.draftBodyText),
              minified != model.draftBodyText else { return }
        model.draftBodyText = minified
    }

    // MARK: - 变量 tab：请求级变量 + 请求级覆盖（超时 / 重定向）

    private var variablesEditor: some View {
        VStack(alignment: .leading, spacing: 0) {
            requestOverridesBar
            Hairline()
            KeyValueEditor(
                items: $model.draftVariables,
                keyTitle: "变量",
                keyPlaceholder: "变量名",
                valuePlaceholder: "值",
                supportsSecret: true
            )
            Text("请求级变量优先级最高（覆盖 context / 集合 / 分组 / 环境变量）。勾选「私密」的值只存本机 .trequest/secrets.json，不进 Git（项目文件里该条目值为空）。请求头与认证默认继承所在集合和分组，可在侧栏集合 / 分组右键的「设置…」里配置。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
    }

    private var requestOverridesBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("请求级覆盖")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Text("超时（秒）")
                    .font(.caption)
                    .frame(width: 70, alignment: .leading)
                TextField("跟随全局", text: timeoutBinding)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                    .frame(width: 90)
                    .help(">0 的秒数优先于设置里的全局超时；留空 = 使用全局超时")
                if let timeoutError {
                    Text(timeoutError)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 10) {
                Text("重定向")
                    .font(.caption)
                    .frame(width: 70, alignment: .leading)
                Picker("重定向策略", selection: redirectPolicyBinding) {
                    Text("跟随全局").tag("")
                    Text("跟随").tag(RedirectPolicyOverride.follow.rawValue)
                    Text("不跟随").tag(RedirectPolicyOverride.none.rawValue)
                }
                .labelsHidden()
                .frame(width: 150)
                .help("跟随全局 = 用默认策略（跟随）；不跟随 = 3xx 原样返回，不自动跳转")
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var redirectPolicyBinding: Binding<String> {
        Binding(
            get: { model.draftRedirectPolicyOverride?.rawValue ?? "" },
            set: { raw in
                model.draftRedirectPolicyOverride = raw.isEmpty ? nil : RedirectPolicyOverride(rawValue: raw)
            }
        )
    }

    private var timeoutBinding: Binding<String> {
        Binding(
            get: { timeoutText },
            set: { newValue in
                timeoutText = newValue
                let trimmed = newValue.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    timeoutError = nil
                    if model.draftTimeoutOverride != nil { model.draftTimeoutOverride = nil }
                    return
                }
                if let value = Self.parseTimeoutText(trimmed) {
                    timeoutError = nil
                    if model.draftTimeoutOverride != value { model.draftTimeoutOverride = value }
                } else {
                    timeoutError = "请输入大于 0 的秒数（留空 = 使用全局超时）"
                }
            }
        )
    }

    /// 输入框文本 → 有效的超时秒数（>0 且有限）；非法 / 空返回 nil。
    static func parseTimeoutText(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite, value > 0 else { return nil }
        return value
    }

    /// 超时秒数 → 输入框文本（整数不带 .0）。
    static func timeoutText(for value: Double?) -> String {
        guard let value else { return "" }
        if value == value.rounded(), abs(value) < 1_000_000_000 {
            return String(Int(value))
        }
        return String(value)
    }

    /// 从模型同步超时输入框（载入请求 / 撤销 / 切换选中后调；输入过程中不打断用户）。
    private func syncTimeoutField() {
        let parsed = Self.parseTimeoutText(timeoutText)
        if parsed != model.draftTimeoutOverride {
            timeoutText = Self.timeoutText(for: model.draftTimeoutOverride)
        }
        timeoutError = nil
    }

    private var authCredentialOptions: [AuthCredentialOption] {
        model.authCredentialOptions(including: model.draftAuth.credentialID)
    }

    /// 请求自身没有认证时，显示继承自集合 / 分组的认证（一行小字）。
    @ViewBuilder
    private var inheritedAuthRow: some View {
        if model.draftAuth.isNone {
            if let inherited = model.inheritedAuthSummary(for: model.draftID) {
                Label(
                    "继承自\(inherited.isGroup ? "分组" : "集合")「\(inherited.sourceName)」：当前生效 \(inheritedAuthDescription(inherited.auth))",
                    systemImage: "arrow.down.right.circle"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                Text("没有继承到认证：当前集合 / 分组未设置默认认证。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func inheritedAuthDescription(_ auth: APIAuthRef) -> String {
        guard let id = auth.credentialID, !id.isEmpty else { return "无" }
        if let summary = model.credentialSummary(id: id) {
            let name = summary.name.isEmpty ? id : summary.name
            return "\(summary.kind.displayName) 凭证「\(name)」"
        }
        let refName = model.credentialRef(id: id)?.name ?? id
        return "凭证「\(refName)」（已删除）"
    }

    private var authEditor: some View {
        Form {
            Section("认证") {
                if model.draftAuth.isNone {
                    inheritedAuthRow
                }
                Picker("使用凭证", selection: authSelectionBinding) {
                    Text("不使用认证").tag("")
                    ForEach(authCredentialOptions) { option in
                        Text(option.title).tag(option.id)
                    }
                }
                if let id = model.draftAuth.credentialID, !id.isEmpty {
                    if let summary = model.credentialSummary(id: id) {
                        LabeledContent("名称", value: summary.name.isEmpty ? "—" : summary.name)
                        LabeledContent("类型", value: summary.kind.displayName)
                        LabeledContent("上次更新", value: summary.updatedAt.map { CredentialFormatting.timestamp($0) } ?? "—")
                        Text(injectionHint(for: summary))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Label(
                            "凭证已删除，或本机凭证仓库里没有这个凭证（ID：\(id)）。请重新选择，或到「管理凭证…」里新建一条。",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }
                }
                HStack(spacing: 10) {
                    Button("新建凭证…") {
                        model.requestNewCredential()
                    }
                    Button("管理凭证…") {
                        CredentialManagerWindow.show(model: model)
                    }
                    Spacer()
                }
            }
            Section {
                Text("认证由本机凭证仓库注入：Basic → Authorization: Basic …；Bearer → Authorization: Bearer …；API Key → 自定义请求头或 query 参数；OAuth2 / 自定义 HTTP → Bearer <access_token>（过期自动刷新）。凭证真值加密存在本机（~/Library/Application Support/tRequest/vault/），项目里只记引用 ID；请求里手写了同名请求头 / 参数时以手写的为准。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func injectionHint(for summary: CredentialSummary) -> String {
        switch summary.kind {
        case .basic:
            return "发送时自动加请求头：Authorization: Basic <base64(用户名:密码)>"
        case .bearer:
            return "发送时自动加请求头：Authorization: Bearer <token>"
        case .apiKey:
            if let query = summary.queryParamName?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty {
                return "发送时自动加 query 参数：\(query)=<key>"
            }
            let header = (summary.headerName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return "发送时自动加请求头：\(header.isEmpty ? AuthInjector.defaultAPIKeyHeaderName : header): <key>"
        case .oauth2:
            return "发送时自动加请求头：Authorization: Bearer <access_token>（过期前用 refresh_token 自动刷新）"
        case .customHTTP:
            return "发送时自动加请求头：<Token 前缀> <token>（可加映射的额外请求头；过期自动重新获取）"
        }
    }

    private var authSelectionBinding: Binding<String> {
        Binding(
            get: { model.draftAuth.credentialID ?? "" },
            set: { id in
                model.draftAuth = id.isEmpty ? .none : .credentialRef(id)
            }
        )
    }
}

/// 请求体 JSON 编辑器的校验状态（小工具条上的那行提示）。
enum DraftBodyJSONStatus: Equatable {
    /// 空 / 纯空白：不提示，格式化 / 压缩不可用。
    case empty
    /// 含 `{{变量}}` 占位符：不校验、不格式化（占位符本来就不是合法 JSON）。
    case containsVariables
    /// 合法 JSON：可格式化 / 压缩。
    case valid
    /// 非法 JSON：带第一处问题的说明 + 1-based 行、列。
    case invalid(message: String, line: Int, column: Int)

    static func evaluate(_ text: String) -> DraftBodyJSONStatus {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .empty }
        if JSONTools.containsVariablePlaceholders(text) { return .containsVariables }
        switch JSONTools.validateJSON(text) {
        case .ok:
            return .valid
        case .error(let message, let line, let column):
            return .invalid(message: message, line: line, column: column)
        }
    }

    /// 工具条文案（nil = 不显示）。
    var message: String? {
        switch self {
        case .empty: return nil
        case .containsVariables: return "含变量占位符，暂不校验"
        case .valid: return "JSON 有效"
        case .invalid(let message, let line, _): return "第 \(line) 行：\(message)"
        }
    }
}
