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
        candidate.title = L10n.t("凭证", "Credentials")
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
        .alert(L10n.t("删除凭证？", "Delete Credential?"), isPresented: deleteAlertShown, presenting: pendingDelete) { summary in
            Button(L10n.t("取消", "Cancel"), role: .cancel) { pendingDelete = nil }
            Button(L10n.t("删除", "Delete"), role: .destructive) {
                let name = summary.name.isEmpty ? summary.id : summary.name
                pendingDelete = nil
                if model.deleteCredential(id: summary.id) {
                    statusText = L10n.t("已删除凭证「\(name)」", "Deleted credential “\(name)”")
                    errorText = nil
                    startNewDraft(keepingStatus: true)
                } else {
                    errorText = model.message ?? L10n.t("删除凭证失败", "Couldn't delete the credential")
                    statusText = nil
                }
            }
        } message: { summary in
            Text(L10n.t("将删除凭证「\(summary.name.isEmpty ? summary.id : summary.name)」的密文，并从本项目 credentials/refs.json 移除引用；引用它的请求会显示「凭证已删除」。不能撤销。", "Deletes the encrypted secret for credential “\(summary.name.isEmpty ? summary.id : summary.name)” and removes the reference from this project's credentials/refs.json. Requests that use it will show “Credential Deleted”. This can't be undone."))
        }
    }

    // MARK: - 左侧列表

    private var sidebar: some View {
        VStack(spacing: 0) {
            if model.credentialSummaries.isEmpty {
                VStack(spacing: 6) {
                    Text(L10n.t("还没有凭证", "No Credentials Yet"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text(L10n.t("在右边填好名称、类型和内容后点「保存」。", "Fill in the name, type, and details on the right, then click Save."))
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
                            Button(L10n.t("删除…", "Delete…"), role: .destructive) { pendingDelete = summary }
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
                    Label(L10n.t("新建凭证", "New Credential"), systemImage: "plus")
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
                TextField(L10n.t("名称", "Name"), text: $draft.name, prompt: Text(L10n.t("例如：生产环境 Token", "For example: Production Token")))
                Picker(L10n.t("类型", "Type"), selection: $draft.kind) {
                    Text("Basic Auth").tag(CredentialKind.basic)
                    Text("Bearer Token").tag(CredentialKind.bearer)
                    Text("API Key").tag(CredentialKind.apiKey)
                    Text("OAuth2").tag(CredentialKind.oauth2)
                    Text(L10n.t("自定义 HTTP", "Custom HTTP")).tag(CredentialKind.customHTTP)
                }
            } header: {
                Text(draft.isNew ? L10n.t("新建凭证", "New Credential") : L10n.t("凭证", "Credential"))
            }
            Section(L10n.t("内容", "Details")) {
                switch draft.kind {
                case .basic:
                    TextField(L10n.t("用户名", "Username"), text: $draft.username)
                    secretField(L10n.t("密码", "Password"), text: $draft.password)
                case .bearer:
                    secretField("Token", text: $draft.token)
                case .apiKey:
                    TextField(L10n.t("名称（请求头名或 query 参数名）", "Name (header name or query parameter name)"), text: $draft.apiKeyName)
                    Picker(L10n.t("注入位置", "Inject Into"), selection: $draft.apiKeyLocation) {
                        ForEach(CredentialAPIKeyLocation.allCases, id: \.self) { location in
                            Text(location.displayName).tag(location)
                        }
                    }
                    .pickerStyle(.segmented)
                    secretField(L10n.t("值", "Value"), text: $draft.apiKeyValue)
                case .oauth2:
                    oauth2Fields
                case .customHTTP:
                    customHTTPFields
                }
                Toggle(L10n.t("显示明文", "Show Secret"), isOn: $revealSecret)
                Text(L10n.t("明文只写进本机加密仓库（~/Library/Application Support/tRequest/vault/，AES-256-GCM，主密钥在系统钥匙串）；项目里的 credentials/refs.json 只记 ID、名称、类型和注入位置。", "Secrets are written only to the local encrypted vault (~/Library/Application Support/tRequest/vault/, AES-256-GCM, with the master key in the system Keychain); the project's credentials/refs.json stores just the ID, name, type, and injection location."))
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
                    Button(L10n.t("保存", "Save")) { save() }
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(draft.validationMessage != nil)
                    if !draft.isNew {
                        Button(L10n.t("删除…", "Delete…"), role: .destructive) { requestDelete() }
                    }
                    Spacer()
                    if draft.isNew {
                        Text(L10n.t("尚未保存", "Not Saved Yet"))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    } else if let updatedAt = draft.updatedAt {
                        Text(L10n.t("上次更新：\(CredentialFormatting.timestamp(updatedAt))", "Last updated: \(CredentialFormatting.timestamp(updatedAt))"))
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
        TextField(L10n.t("授权端点", "Authorization Endpoint"), text: $draft.oauth2.configuration.authorizationEndpoint, prompt: Text("https://example.com/oauth/authorize"))
        TextField(L10n.t("Token 端点", "Token Endpoint"), text: $draft.oauth2.configuration.tokenEndpoint, prompt: Text("https://example.com/oauth/token"))
        TextField("Client ID", text: $draft.oauth2.configuration.clientID)
        secretField(L10n.t("Client Secret（可选）", "Client Secret (optional)"), text: optionalStringBinding($draft.oauth2.configuration.clientSecret))
        TextField("Scopes", text: oauth2ScopesBinding, prompt: Text(L10n.t("空格分隔，例如 openid profile offline_access", "Space-separated, for example openid profile offline_access")))
        TextField("Redirect URI", text: $draft.oauth2.configuration.redirectURI)
        Picker(L10n.t("客户端认证", "Client Authentication"), selection: $draft.oauth2.configuration.clientAuthentication) {
            ForEach(OAuth2ClientAuthentication.allCases, id: \.self) { option in
                Text(option.displayName).tag(option)
            }
        }
        if !draft.isNew {
            if let status = model.credentialTokenStatus(id: draft.id) {
                tokenStatusLine(status)
                HStack(spacing: 10) {
                    Button(credentialActionInFlight
                        ? L10n.t("授权中…", "Authorizing…")
                        : L10n.t("授权登录…", "Sign In to Authorize…")) {
                        runCredentialAction { await model.authorizeOAuth2Credential(id: draft.id) }
                    }
                    .disabled(credentialActionInFlight || draft.validationMessage != nil)
                    Button(L10n.t("刷新令牌", "Refresh Token")) {
                        runCredentialAction { await model.refreshOAuth2Credential(id: draft.id) }
                    }
                    .disabled(credentialActionInFlight)
                    Button(L10n.t("清除令牌", "Clear Token"), role: .destructive) {
                        let name = draft.name
                        if model.clearCredentialToken(id: draft.id) {
                            draft.oauth2.token = nil
                            statusText = L10n.t("已清除凭证「\(name)」的令牌", "Cleared the token for credential “\(name)”")
                            errorText = nil
                        } else {
                            errorText = model.message ?? L10n.t("清除令牌失败", "Couldn't clear the token")
                        }
                    }
                    .disabled(credentialActionInFlight || !status.hasToken)
                    Spacer()
                }
            }
        }
        Text(L10n.t("授权码 + PKCE（S256），用系统登录窗口（ASWebAuthenticationSession）打开；回调走 Redirect URI 的自定义 scheme（默认 trequest://oauth/callback）。保存后才能授权；Client Secret 与令牌都加密存在本机凭证仓库。", "Authorization code + PKCE (S256), opened in the system sign-in window (ASWebAuthenticationSession); the callback uses the custom scheme of the Redirect URI (trequest://oauth/callback by default). Save first to authorize; the Client Secret and tokens are stored encrypted in the local credential vault."))
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - 自定义 HTTP 表单

    @ViewBuilder
    private var customHTTPFields: some View {
        TextField(L10n.t("端点", "Endpoint"), text: $draft.customHTTP.configuration.endpoint, prompt: Text("http://127.0.0.1:8080/token"))
        Picker(L10n.t("方法", "Method"), selection: $draft.customHTTP.configuration.method) {
            ForEach(CustomHTTPMethod.allCases, id: \.self) { method in
                Text(method.displayName).tag(method)
            }
        }
        .pickerStyle(.segmented)
        keyValueRows(title: L10n.t("请求头", "Headers"), items: $draft.customHTTP.configuration.headers)
        TextField(L10n.t("请求体（可含 {{变量}}）", "Request Body (may contain {{variables}})"), text: optionalStringBinding($draft.customHTTP.configuration.body), prompt: Text(L10n.t("可选，例如 {\"user\":\"{{username}}\"}", "Optional, for example {\"user\":\"{{username}}\"}")))
        keyValueRows(title: L10n.t("模板变量（填进 {{变量}}）", "Template Variables (filled into {{variables}})"), items: $draft.customHTTP.configuration.variables)
        TextField("Token JSONPath", text: $draft.customHTTP.configuration.tokenJSONPath, prompt: Text("$.data.token"))
        TextField(L10n.t("过期时间 JSONPath（可选）", "Expires At JSONPath (optional)"), text: optionalStringBinding($draft.customHTTP.configuration.expiresAtJSONPath), prompt: Text(L10n.t("$.data.expires_at（Unix 秒/毫秒或 ISO8601）", "$.data.expires_at (Unix seconds/milliseconds or ISO8601)")))
        TextField(L10n.t("有效秒数 JSONPath（可选）", "Expires In JSONPath (optional)"), text: optionalStringBinding($draft.customHTTP.configuration.expiresInJSONPath), prompt: Text("$.data.expires_in"))
        TextField(L10n.t("Token 前缀", "Token Prefix"), text: $draft.customHTTP.configuration.tokenType, prompt: Text("Bearer"))
        TextField(L10n.t("注入请求头", "Inject Header"), text: optionalStringBinding($draft.customHTTP.configuration.headerName), prompt: Text("Authorization"))
        if !draft.isNew {
            if let status = model.credentialTokenStatus(id: draft.id) {
                tokenStatusLine(status)
                HStack(spacing: 10) {
                    Button(credentialActionInFlight
                        ? L10n.t("获取中…", "Fetching…")
                        : L10n.t("测试获取", "Test Fetch")) {
                        runCredentialAction { await model.testFetchCustomHTTPCredential(id: draft.id) }
                    }
                    .disabled(credentialActionInFlight || draft.validationMessage != nil)
                    Button(L10n.t("刷新令牌", "Refresh Token")) {
                        runCredentialAction { await model.refreshOAuth2Credential(id: draft.id) }
                    }
                    .disabled(credentialActionInFlight)
                    Button(L10n.t("清除令牌", "Clear Token"), role: .destructive) {
                        let name = draft.name
                        if model.clearCredentialToken(id: draft.id) {
                            draft.customHTTP.cachedToken = nil
                            statusText = L10n.t("已清除凭证「\(name)」的令牌", "Cleared the token for credential “\(name)”")
                            errorText = nil
                        } else {
                            errorText = model.message ?? L10n.t("清除令牌失败", "Couldn't clear the token")
                        }
                    }
                    .disabled(credentialActionInFlight || !status.hasToken)
                    Spacer()
                }
            }
        }
        Text(L10n.t("用于对接本机自研 / RPA 本地服务：端点只允许 127.0.0.1 / localhost / [::1]；响应按 JSONPath 提取 token 与过期时间（过期时间优先，其次有效秒数），token 与配置加密存在本机凭证仓库。", "For local in-house / RPA services: the endpoint must be 127.0.0.1 / localhost / [::1]; the token and expiry are read from the response with JSONPath (expires-at wins over expires-in), and the token and configuration are stored encrypted in the local credential vault."))
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func tokenStatusLine(_ status: AppModel.CredentialTokenStatus) -> some View {
        if status.hasToken {
            let expiry = status.expiresAt.map {
                L10n.t("，过期时间：\(CredentialFormatting.timestamp($0))", ", expires \(CredentialFormatting.timestamp($0))")
            } ?? L10n.t("（无过期时间）", " (no expiry)")
            let suffix = status.isExpired ? L10n.t("（已过期，发送前会自动刷新）", " (expired — it refreshes automatically before sending)") : ""
            Label(L10n.t("已获取令牌\(expiry)\(suffix)", "Token acquired\(expiry)\(suffix)"), systemImage: status.isExpired ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(status.isExpired ? .orange : .secondary)
        } else {
            Label(L10n.t("尚未获取令牌", "No Token Yet"), systemImage: "circle.dashed")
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
                    Label(L10n.t("添加", "Add"), systemImage: "plus")
                }
                .buttonStyle(.borderless)
            }
            if !items.wrappedValue.isEmpty {
                ForEach(items.indices, id: \.self) { index in
                    HStack(spacing: 6) {
                        TextField(L10n.t("名称", "Name"), text: items[index].name)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.caption, design: .monospaced))
                            .frame(width: 150)
                        TextField(L10n.t("值", "Value"), text: items[index].value)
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
                errorText = model.message ?? L10n.t("操作失败", "The action failed")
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
            errorText = L10n.t("无法读取这条凭证的密文（主密钥不匹配或文件损坏）。可以重新填写后保存，或删除它。", "Couldn't read the encrypted secret for this credential (master key mismatch or damaged file). You can fill it in again and save, or delete it.")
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
            errorText = draft.validationMessage ?? L10n.t("填写不完整", "Some fields are incomplete")
            return
        }
        if model.saveCredential(credential) {
            draft = CredentialDraft(credential: credential)
            selectedID = credential.id
            revealSecret = false
            errorText = nil
            statusText = L10n.t("已保存凭证「\(credential.name)」", "Saved credential “\(credential.name)”")
        } else {
            errorText = model.message ?? L10n.t("保存凭证失败", "Couldn't save the credential")
            statusText = nil
        }
    }

    private func requestDelete() {
        if let summary = model.credentialSummary(id: draft.id) {
            pendingDelete = summary
        } else {
            let name = draft.name
            if model.deleteCredential(id: draft.id) {
                statusText = L10n.t("已删除凭证「\(name)」", "Deleted credential “\(name)”")
                errorText = nil
                startNewDraft(keepingStatus: true)
            } else {
                errorText = model.message ?? L10n.t("删除凭证失败", "Couldn't delete the credential")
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
