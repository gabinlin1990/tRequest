import SwiftUI
import AppKit
import TRequestCore

/// 凭证管理窗口（菜单「环境 → 凭证管理…」⇧⌘K / 认证 tab「管理凭证…」「新建凭证…」）。
///
/// 左边本机凭证仓库里的凭证列表（名字 + 类型），右边编辑区：名称、类型（Basic / Bearer / API Key）、
/// 对应字段（secret 用 SecureField，默认遮罩，可切「显示明文」）、保存 / 删除。
/// 保存 = 写用户级加密仓库 + 更新本项目 `credentials/refs.json` 元数据（无明文）；
/// 删除 = 删仓库密文 + 移除 refs.json 引用（引用它的请求会显示「凭证已删除」）。删除前有确认弹窗。
@MainActor
enum CredentialManagerWindow {
    /// 窗口标识：`AppModel` 用它判断前台是不是凭证管理窗（⌘Z 不要误撤主窗口的集合操作）。
    static let windowIdentifier = "tRequest.credentialManager"
    private static var host: AuxiliaryWindowHost?

    static func show(model: AppModel) {
        if let window = host?.window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let hosting = NSHostingController(rootView: CredentialManagerView().environmentObject(model))
        let candidate = NSWindow(contentViewController: hosting)
        candidate.title = "凭证"
        candidate.identifier = NSUserInterfaceItemIdentifier(windowIdentifier)
        candidate.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        candidate.setContentSize(NSSize(width: 760, height: 460))
        candidate.minSize = NSSize(width: 620, height: 360)
        candidate.isReleasedWhenClosed = false
        candidate.center()
        // 关窗即释放（W1 / Q5）：窗口连同 SwiftUI 状态（含凭证明文草稿）一起释放。
        host = AuxiliaryWindowHost(window: candidate, onClose: { host = nil })
        candidate.makeKeyAndOrderFront(nil)
    }

    /// 关掉凭证窗口（关窗即释放；把解出的明文草稿一起丢掉）。
    static func close() {
        host?.window.close()
    }
}

/// 凭证界面上的时间格式（`yyyy-MM-dd HH:mm`）。
enum CredentialFormatting {
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    static func timestamp(_ date: Date) -> String {
        formatter.string(from: date)
    }
}

struct CredentialManagerView: View {
    @EnvironmentObject private var model: AppModel
    /// 左侧选中的凭证 id（nil = 正在编辑新建草稿）。
    @State private var selectedID: String?
    @State private var draft = CredentialDraft.newDraft()
    @State private var revealSecret = false
    @State private var pendingDelete: CredentialSummary?
    @State private var statusText: String?
    @State private var errorText: String?
    @State private var credentialActionInFlight = false

    var body: some View {
        HSplitView {
            sidebar
                .frame(minWidth: 200, idealWidth: 230, maxWidth: 320, maxHeight: .infinity)
            detail
                .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 620, minHeight: 360)
        .onAppear {
            model.refreshCredentialState()
            syncInitialSelection()
        }
        // 关窗（窗口随之释放）时把解出来的明文草稿清掉：不留明文留在 @State 里（W1 / Q5，N3）。
        .onDisappear {
            draft = CredentialDraft.newDraft()
            revealSecret = false
            statusText = nil
            errorText = nil
        }
        .onChange(of: model.credentialSummaries) { _, _ in
            syncSelectionAfterListChange()
        }
        .onChange(of: model.newCredentialRequestToken) { _, _ in
            startNewDraft()
        }
        .alert("删除凭证？", isPresented: deleteAlertShown, presenting: pendingDelete) { summary in
            Button("取消", role: .cancel) { pendingDelete = nil }
            Button("删除", role: .destructive) {
                let name = summary.name.isEmpty ? summary.id : summary.name
                pendingDelete = nil
                if model.deleteCredential(id: summary.id) {
                    statusText = "已删除凭证「\(name)」"
                    errorText = nil
                    startNewDraft(keepingStatus: true)
                } else {
                    errorText = model.message ?? "删除凭证失败"
                    statusText = nil
                }
            }
        } message: { summary in
            Text("将删除凭证「\(summary.name.isEmpty ? summary.id : summary.name)」的密文，并从本项目 credentials/refs.json 移除引用；引用它的请求会显示「凭证已删除」。不能撤销。")
        }
    }

    // MARK: - 左侧列表

    private var sidebar: some View {
        VStack(spacing: 0) {
            if model.credentialSummaries.isEmpty {
                VStack(spacing: 6) {
                    Text("还没有凭证")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text("在右边填好名称、类型和内容后点「保存」。")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(12)
            } else {
                List(selection: $selectedID) {
                    ForEach(model.credentialSummaries) { summary in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(summary.name.isEmpty ? summary.id : summary.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(summary.kind.displayName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .tag(summary.id)
                        .contextMenu {
                            Button("删除…", role: .destructive) { pendingDelete = summary }
                        }
                    }
                }
                .onChange(of: selectedID) { _, newValue in
                    if let newValue { selectCredential(newValue) }
                }
            }
            Divider()
            HStack(spacing: 8) {
                Button {
                    startNewDraft()
                } label: {
                    Label("新建凭证", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }

    // MARK: - 右侧编辑区

    private var detail: some View {
        Form {
            Section {
                TextField("名称", text: $draft.name, prompt: Text("例如：生产环境 Token"))
                Picker("类型", selection: $draft.kind) {
                    Text("Basic Auth").tag(CredentialKind.basic)
                    Text("Bearer Token").tag(CredentialKind.bearer)
                    Text("API Key").tag(CredentialKind.apiKey)
                    Text("OAuth2").tag(CredentialKind.oauth2)
                    Text("自定义 HTTP").tag(CredentialKind.customHTTP)
                }
            } header: {
                Text(draft.isNew ? "新建凭证" : "凭证")
            }
            Section("内容") {
                switch draft.kind {
                case .basic:
                    TextField("用户名", text: $draft.username)
                    secretField("密码", text: $draft.password)
                case .bearer:
                    secretField("Token", text: $draft.token)
                case .apiKey:
                    TextField("名称（请求头名或 query 参数名）", text: $draft.apiKeyName)
                    Picker("注入位置", selection: $draft.apiKeyLocation) {
                        ForEach(CredentialAPIKeyLocation.allCases, id: \.self) { location in
                            Text(location.displayName).tag(location)
                        }
                    }
                    .pickerStyle(.segmented)
                    secretField("值", text: $draft.apiKeyValue)
                case .oauth2:
                    oauth2Fields
                case .customHTTP:
                    customHTTPFields
                }
                Toggle("显示明文", isOn: $revealSecret)
                Text("明文只写进本机加密仓库（~/Library/Application Support/tRequest/vault/，AES-256-GCM，主密钥在系统钥匙串）；项目里的 credentials/refs.json 只记 ID、名称、类型和注入位置。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                if let validation = draft.validationMessage {
                    Label(validation, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if let errorText {
                    Label(errorText, systemImage: "xmark.octagon.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                if let statusText {
                    Label(statusText, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    Button("保存") { save() }
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(draft.validationMessage != nil)
                    if !draft.isNew {
                        Button("删除…", role: .destructive) { requestDelete() }
                    }
                    Spacer()
                    if draft.isNew {
                        Text("尚未保存")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    } else if let updatedAt = draft.updatedAt {
                        Text("上次更新：\(CredentialFormatting.timestamp(updatedAt))")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - OAuth2 表单

    @ViewBuilder
    private var oauth2Fields: some View {
        TextField("授权端点", text: $draft.oauth2.configuration.authorizationEndpoint, prompt: Text("https://example.com/oauth/authorize"))
        TextField("Token 端点", text: $draft.oauth2.configuration.tokenEndpoint, prompt: Text("https://example.com/oauth/token"))
        TextField("Client ID", text: $draft.oauth2.configuration.clientID)
        secretField("Client Secret（可选）", text: optionalStringBinding($draft.oauth2.configuration.clientSecret))
        TextField("Scopes", text: oauth2ScopesBinding, prompt: Text("空格分隔，例如 openid profile offline_access"))
        TextField("Redirect URI", text: $draft.oauth2.configuration.redirectURI)
        Picker("客户端认证", selection: $draft.oauth2.configuration.clientAuthentication) {
            ForEach(OAuth2ClientAuthentication.allCases, id: \.self) { option in
                Text(option.displayName).tag(option)
            }
        }
        if !draft.isNew {
            if let status = model.credentialTokenStatus(id: draft.id) {
                tokenStatusLine(status)
                HStack(spacing: 10) {
                    Button(credentialActionInFlight ? "授权中…" : "授权登录…") {
                        runCredentialAction { await model.authorizeOAuth2Credential(id: draft.id) }
                    }
                    .disabled(credentialActionInFlight || draft.validationMessage != nil)
                    Button("刷新令牌") {
                        runCredentialAction { await model.refreshOAuth2Credential(id: draft.id) }
                    }
                    .disabled(credentialActionInFlight)
                    Button("清除令牌", role: .destructive) {
                        let name = draft.name
                        if model.clearCredentialToken(id: draft.id) {
                            draft.oauth2.token = nil
                            statusText = "已清除凭证「\(name)」的令牌"
                            errorText = nil
                        } else {
                            errorText = model.message ?? "清除令牌失败"
                        }
                    }
                    .disabled(credentialActionInFlight || !status.hasToken)
                    Spacer()
                }
            }
        }
        Text("授权码 + PKCE（S256），用系统登录窗口（ASWebAuthenticationSession）打开；回调走 Redirect URI 的自定义 scheme（默认 trequest://oauth/callback）。保存后才能授权；Client Secret 与令牌都加密存在本机凭证仓库。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - 自定义 HTTP 表单

    @ViewBuilder
    private var customHTTPFields: some View {
        TextField("端点", text: $draft.customHTTP.configuration.endpoint, prompt: Text("http://127.0.0.1:8080/token"))
        Picker("方法", selection: $draft.customHTTP.configuration.method) {
            ForEach(CustomHTTPMethod.allCases, id: \.self) { method in
                Text(method.displayName).tag(method)
            }
        }
        .pickerStyle(.segmented)
        keyValueRows(title: "请求头", items: $draft.customHTTP.configuration.headers)
        TextField("请求体（可含 {{变量}}）", text: optionalStringBinding($draft.customHTTP.configuration.body), prompt: Text("可选，例如 {\"user\":\"{{username}}\"}"))
        keyValueRows(title: "模板变量（填进 {{变量}}）", items: $draft.customHTTP.configuration.variables)
        TextField("Token JSONPath", text: $draft.customHTTP.configuration.tokenJSONPath, prompt: Text("$.data.token"))
        TextField("过期时间 JSONPath（可选）", text: optionalStringBinding($draft.customHTTP.configuration.expiresAtJSONPath), prompt: Text("$.data.expires_at（Unix 秒/毫秒或 ISO8601）"))
        TextField("有效秒数 JSONPath（可选）", text: optionalStringBinding($draft.customHTTP.configuration.expiresInJSONPath), prompt: Text("$.data.expires_in"))
        TextField("Token 前缀", text: $draft.customHTTP.configuration.tokenType, prompt: Text("Bearer"))
        TextField("注入请求头", text: optionalStringBinding($draft.customHTTP.configuration.headerName), prompt: Text("Authorization"))
        if !draft.isNew {
            if let status = model.credentialTokenStatus(id: draft.id) {
                tokenStatusLine(status)
                HStack(spacing: 10) {
                    Button(credentialActionInFlight ? "获取中…" : "测试获取") {
                        runCredentialAction { await model.testFetchCustomHTTPCredential(id: draft.id) }
                    }
                    .disabled(credentialActionInFlight || draft.validationMessage != nil)
                    Button("刷新令牌") {
                        runCredentialAction { await model.refreshOAuth2Credential(id: draft.id) }
                    }
                    .disabled(credentialActionInFlight)
                    Button("清除令牌", role: .destructive) {
                        let name = draft.name
                        if model.clearCredentialToken(id: draft.id) {
                            draft.customHTTP.cachedToken = nil
                            statusText = "已清除凭证「\(name)」的令牌"
                            errorText = nil
                        } else {
                            errorText = model.message ?? "清除令牌失败"
                        }
                    }
                    .disabled(credentialActionInFlight || !status.hasToken)
                    Spacer()
                }
            }
        }
        Text("用于对接本机自研 / RPA 本地服务：端点只允许 127.0.0.1 / localhost / [::1]；响应按 JSONPath 提取 token 与过期时间（过期时间优先，其次有效秒数），token 与配置加密存在本机凭证仓库。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func tokenStatusLine(_ status: AppModel.CredentialTokenStatus) -> some View {
        if status.hasToken {
            let expiry = status.expiresAt.map { "，过期时间：\(CredentialFormatting.timestamp($0))" } ?? "（无过期时间）"
            let suffix = status.isExpired ? "（已过期，发送前会自动刷新）" : ""
            Label("已获取令牌\(expiry)\(suffix)", systemImage: status.isExpired ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(status.isExpired ? .orange : .secondary)
        } else {
            Label("尚未获取令牌", systemImage: "circle.dashed")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func keyValueRows(title: String, items: Binding<[CustomHTTPKeyValue]>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button {
                    items.wrappedValue.append(CustomHTTPKeyValue())
                } label: {
                    Label("添加", systemImage: "plus")
                }
                .buttonStyle(.borderless)
            }
            if !items.wrappedValue.isEmpty {
                ForEach(items.indices, id: \.self) { index in
                    HStack(spacing: 6) {
                        TextField("名称", text: items[index].name)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.caption, design: .monospaced))
                            .frame(width: 150)
                        TextField("值", text: items[index].value)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.caption, design: .monospaced))
                        Button {
                            items.wrappedValue.remove(at: index)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    private var oauth2ScopesBinding: Binding<String> {
        Binding(
            get: { draft.oauth2.configuration.scopes.joined(separator: " ") },
            set: { text in
                draft.oauth2.configuration.scopes = text
                    .split(whereSeparator: { $0 == " " || $0 == "," || $0 == "\n" || $0 == "\t" })
                    .map(String.init)
            }
        )
    }

    private func optionalStringBinding(_ source: Binding<String?>) -> Binding<String> {
        Binding(
            get: { source.wrappedValue ?? "" },
            set: { source.wrappedValue = $0.isEmpty ? nil : $0 }
        )
    }

    private func runCredentialAction(_ action: @escaping () async -> Bool) {
        guard !credentialActionInFlight else { return }
        credentialActionInFlight = true
        errorText = nil
        statusText = nil
        Task {
            let ok = await action()
            credentialActionInFlight = false
            if ok {
                statusText = model.message
                errorText = nil
            } else {
                errorText = model.message ?? "操作失败"
                statusText = nil
            }
        }
    }

    @ViewBuilder
    private func secretField(_ title: String, text: Binding<String>) -> some View {
        if revealSecret {
            TextField(title, text: text)
                .font(.system(.body, design: .monospaced))
        } else {
            SecureField(title, text: text)
        }
    }

    // MARK: - 行为

    private func selectCredential(_ id: String) {
        guard model.credentialSummaries.contains(where: { $0.id == id }) else { return }
        revealSecret = false
        statusText = nil
        errorText = nil
        if let credential = model.credentialForEditing(id: id) {
            draft = CredentialDraft(credential: credential)
        } else if let summary = model.credentialSummary(id: id) {
            // 密文读不出来（主密钥不匹配 / 文件损坏）：先给元数据，让用户重填或删除。
            draft = CredentialDraft(summary: summary)
            errorText = "无法读取这条凭证的密文（主密钥不匹配或文件损坏）。可以重新填写后保存，或删除它。"
        }
    }

    private func startNewDraft(keepingStatus: Bool = false) {
        selectedID = nil
        draft = CredentialDraft.newDraft()
        revealSecret = false
        errorText = nil
        if !keepingStatus { statusText = nil }
    }

    private func syncInitialSelection() {
        if let selectedID, model.credentialSummaries.contains(where: { $0.id == selectedID }) { return }
        if let first = model.credentialSummaries.first {
            selectedID = first.id
            selectCredential(first.id)
        } else if !draft.isNew {
            draft = CredentialDraft.newDraft()
        }
    }

    private func syncSelectionAfterListChange() {
        if draft.isNew { return }
        if let selectedID, model.credentialSummaries.contains(where: { $0.id == selectedID }) { return }
        if let first = model.credentialSummaries.first {
            selectedID = first.id
            selectCredential(first.id)
        } else {
            selectedID = nil
            draft = CredentialDraft.newDraft()
        }
    }

    private func save() {
        guard let credential = draft.makeCredential() else {
            errorText = draft.validationMessage ?? "填写不完整"
            return
        }
        if model.saveCredential(credential) {
            draft = CredentialDraft(credential: credential)
            selectedID = credential.id
            revealSecret = false
            errorText = nil
            statusText = "已保存凭证「\(credential.name)」"
        } else {
            errorText = model.message ?? "保存凭证失败"
            statusText = nil
        }
    }

    private func requestDelete() {
        if let summary = model.credentialSummary(id: draft.id) {
            pendingDelete = summary
        } else {
            let name = draft.name
            if model.deleteCredential(id: draft.id) {
                statusText = "已删除凭证「\(name)」"
                errorText = nil
                startNewDraft(keepingStatus: true)
            } else {
                errorText = model.message ?? "删除凭证失败"
            }
        }
    }

    private var deleteAlertShown: Binding<Bool> {
        Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )
    }
}
