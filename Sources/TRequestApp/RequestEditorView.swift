import SwiftUI
import TRequestCore

/// 请求编辑区的分段：参数 / 请求头 / 请求体 / 认证。
enum RequestTab: String, CaseIterable, Identifiable {
    case params = "参数"
    case headers = "请求头"
    case body = "请求体"
    case auth = "认证"

    var id: String { rawValue }
}

/// 请求编辑区：请求名 + 分段 tab（铺满宽度）+ 当前 tab 内容。
struct RequestEditorView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("editorFontSize") private var editorFontSize: Double = 12
    @State private var tab: RequestTab = .params

    var body: some View {
        VStack(spacing: 0) {
            nameBar
            tabBar
            variableHintBar
            Hairline()
            tabContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // 自动保存：草稿字段变化后防抖落盘（界面不放保存按钮，⌘S 仍在菜单里）。
        .onChange(of: model.draftName) { _, _ in model.scheduleAutosave() }
        .onChange(of: model.draftMethod) { _, _ in model.scheduleAutosave() }
        .onChange(of: model.draftURL) { _, _ in model.scheduleAutosave() }
        .onChange(of: model.draftQueryItems) { _, _ in model.scheduleAutosave() }
        .onChange(of: model.draftHeaders) { _, _ in model.scheduleAutosave() }
        .onChange(of: model.draftBodyKind) { _, _ in model.scheduleAutosave() }
        .onChange(of: model.draftBodyText) { _, _ in model.scheduleAutosave() }
        .onChange(of: model.draftAuth) { _, _ in model.scheduleAutosave() }
    }

    // MARK: - 名称

    private var nameBar: some View {
        HStack(spacing: 10) {
            TextField("请求名称", text: $model.draftName)
                .textFieldStyle(.plain)
                .font(.system(size: 15, weight: .semibold))
                .frame(maxWidth: 360)
                .help("请求名称，直接改就会保存")
            Spacer()
            Button {
                model.copyDraftAsCurl()
            } label: {
                Label("复制为 cURL", systemImage: "doc.on.doc")
            }
            .controlSize(.small)
            .help("把当前请求（按当前环境解析变量）复制成 curl 命令，可直接粘贴到终端（⇧⌘C）")
            .disabled(!model.draftIsPersisted)
            Text("已自动保存")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    // MARK: - 分段 tab

    private var tabBar: some View {
        HStack(spacing: 0) {
            Picker("请求内容", selection: $tab) {
                ForEach(RequestTab.allCases) { item in
                    Text(title(for: item)).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 380)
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
        case .body:
            return "请求体"
        case .auth:
            return "认证"
        }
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
        case .body:
            bodyEditor
        case .auth:
            authEditor
        }
    }

    @ViewBuilder
    private var bodyEditor: some View {
        if let kindName = model.draftUneditableBodyKindName {
            VStack(spacing: 8) {
                Image(systemName: "shippingbox")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text("请求体类型：\(kindName)")
                    .font(.callout.weight(.medium))
                Text("这类请求体（表单 / multipart / 二进制，例如 cURL 导入的 -F）暂不支持在编辑器里修改，会原样保存和发送。想看等价的 shell 命令，点上方「复制为 cURL」。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(16)
        } else {
            editableBodyEditor
        }
    }

    private var editableBodyEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Picker("类型", selection: $model.draftBodyKind) {
                    ForEach(DraftBodyKind.allCases) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 200)
                Spacer()
            }
            if model.draftBodyKind == .none {
                Text("这个请求不带请求体。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if isJSONBody {
                    jsonToolbar
                }
                CodeEditor(
                    text: $model.draftBodyText,
                    fontSize: editorFontSize,
                    placeholder: model.draftBodyKind == .json ? "{\n  \"key\": \"value\"\n}" : "请求体文本",
                    highlight: isJSONBody ? .json : .none,
                    onFormat: isJSONBody ? { formatDraftBody() } : nil
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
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

    private var authEditor: some View {
        Form {
            Section("认证") {
                Picker("类型", selection: authKindBinding) {
                    Text("无").tag(0)
                    Text("凭证引用").tag(1)
                }
                if !model.draftAuth.isNone {
                    TextField("凭证引用 ID", text: credentialIDBinding)
                        .font(.system(.body, design: .monospaced))
                }
            }
            Section {
                Text("凭证真值只存在用户级凭证库里，项目文件里只记引用 ID（如 cred-xxx）。发送请求时附带认证会在 M2 凭证仓库上线后接通。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var authKindBinding: Binding<Int> {
        Binding(
            get: { model.draftAuth.isNone ? 0 : 1 },
            set: { kind in
                if kind == 0 {
                    model.draftAuth = .none
                } else {
                    model.draftAuth = .credentialRef(model.draftAuth.credentialID ?? "")
                }
            }
        )
    }

    private var credentialIDBinding: Binding<String> {
        Binding(
            get: { model.draftAuth.credentialID ?? "" },
            set: { text in
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                model.draftAuth = trimmed.isEmpty ? .none : .credentialRef(trimmed)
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
