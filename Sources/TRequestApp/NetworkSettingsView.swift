import SwiftUI
import AppKit
import UniformTypeIdentifiers
import TRequestCore

/// 设置窗「网络」区的状态模型：读写 `NetworkSettingsStore`。
///
/// - 非敏感字段（代理模式 / 主机 / 端口 / 用户名、证书路径、不安全 TLS 开关、指纹白名单）→ UserDefaults；
/// - 密码（代理密码 / 客户端证书密码）→ Keychain（`KeychainNetworkSecretStore`），**不落明文 UserDefaults**；
/// - 单测注入 `NetworkSettingsStore(defaults: UserDefaults(suiteName:…), secrets: InMemoryNetworkSecretStore())`，
///   绝不碰真实 Keychain。
@MainActor
final class NetworkSettingsModel: ObservableObject {
    @Published var proxyMode: NetworkProxyMode
    @Published var proxyKind: NetworkProxyKind
    @Published var proxyHost: String
    @Published var proxyPortText: String
    @Published var proxyUsername: String
    @Published var proxyPassword: String
    @Published var certificatePath: String
    @Published var certificatePassword: String
    @Published var allowInsecureTLS: Bool
    @Published var pinnedFingerprintsText: String
    /// 最近一次保存 / 校验的提示（界面小字）。
    @Published var statusMessage: String?
    /// 校验失败时的红色提示（nil = 没问题）。
    @Published var validationMessage: String?

    let store: NetworkSettingsStore

    init(store: NetworkSettingsStore = NetworkSettingsStore()) {
        self.store = store
        self.proxyMode = .system
        self.proxyKind = .http
        self.proxyHost = ""
        self.proxyPortText = "8080"
        self.proxyUsername = ""
        self.proxyPassword = ""
        self.certificatePath = ""
        self.certificatePassword = ""
        self.allowInsecureTLS = false
        self.pinnedFingerprintsText = ""
        apply(store.load())
    }

    /// 把 settings 填进表单字段（init / reload 共用）。
    private func apply(_ settings: NetworkSettings) {
        switch settings.proxy {
        case .system, .direct:
            proxyMode = settings.proxy.mode
            proxyKind = .http
            proxyHost = ""
            proxyPortText = "8080"
            proxyUsername = ""
            proxyPassword = ""
        case .manual(let manual):
            proxyMode = .manual
            proxyKind = manual.kind
            proxyHost = manual.host
            proxyPortText = String(manual.port)
            proxyUsername = manual.username
            proxyPassword = manual.password ?? ""
        }
        certificatePath = settings.clientCertificate?.p12Path ?? ""
        certificatePassword = settings.clientCertificate?.password ?? ""
        allowInsecureTLS = settings.allowInsecureTLS
        pinnedFingerprintsText = settings.pinnedCertificateSHA256.joined(separator: "\n")
    }

    /// 当前表单 → 设置对象（含密码，只存在内存里准备写进 store）。
    func makeSettings() -> NetworkSettings {
        let proxy: NetworkProxyConfiguration
        switch proxyMode {
        case .system:
            proxy = .system
        case .direct:
            proxy = .direct
        case .manual:
            let port = Int(proxyPortText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            let password = proxyPassword.isEmpty ? nil : proxyPassword
            proxy = .manual(ManualProxySettings(
                kind: proxyKind,
                host: proxyHost.trimmingCharacters(in: .whitespacesAndNewlines),
                port: port,
                username: proxyUsername.trimmingCharacters(in: .whitespacesAndNewlines),
                password: password
            ))
        }
        let trimmedPath = certificatePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let cert: ClientCertificateSettings? = trimmedPath.isEmpty
            ? nil
            : ClientCertificateSettings(
                p12Path: trimmedPath,
                password: certificatePassword.isEmpty ? nil : certificatePassword
            )
        let pins = pinnedFingerprintsText
            .split(whereSeparator: { $0 == "\n" || $0 == "," || $0 == " " })
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return NetworkSettings(
            proxy: proxy,
            clientCertificate: cert,
            allowInsecureTLS: allowInsecureTLS,
            pinnedCertificateSHA256: pins
        )
    }

    /// 表单校验：手动代理的主机 / 端口、证书指纹长度。
    func validate(_ settings: NetworkSettings) -> String? {
        if case .manual(let manual) = settings.proxy {
            if manual.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return L10n.t("请填写代理主机", "Enter a proxy host.")
            }
            if !(1...65535).contains(manual.port) {
                return L10n.t("代理端口需为 1–65535 的整数", "The proxy port must be a whole number from 1 to 65535.")
            }
        }
        if settings.hasInvalidFingerprints {
            return L10n.t(
                "证书指纹应为 64 位 SHA-256 十六进制（每行一个）",
                "Certificate fingerprints must be 64-character SHA-256 hex strings, one per line."
            )
        }
        return nil
    }

    /// 校验并保存；不合法的设置不写盘，给红色提示。
    @discardableResult
    func save(announce: Bool = true) -> Bool {
        let settings = makeSettings()
        if let error = validate(settings) {
            validationMessage = error
            statusMessage = nil
            return false
        }
        validationMessage = nil
        store.save(settings)
        if announce {
            statusMessage = L10n.t(
                "已保存到本机设置（密码存系统钥匙串，不写进项目文件）",
                "Saved to local settings (passwords go to the system Keychain, never into project files)."
            )
        }
        return true
    }

    /// 重新从 store 读一遍（恢复默认 / 外部修改后）。
    func reload() {
        apply(store.load())
        validationMessage = nil
        statusMessage = nil
    }

    /// 选客户端证书文件（`.p12` / `.pfx`）。用户选完只更新表单路径（点「保存网络设置」才写盘）。
    func chooseCertificate() {
        let panel = NSOpenPanel()
        panel.title = L10n.t("选择客户端证书", "Select Client Certificate")
        panel.message = L10n.t("选择 PKCS#12 客户端证书（.p12 / .pfx）", "Choose a PKCS#12 client certificate (.p12 / .pfx).")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.t("选择", "Select")
        if let p12Type = UTType(filenameExtension: "p12") {
            panel.allowedContentTypes = [p12Type]
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        certificatePath = url.path
        statusMessage = L10n.t("已选择证书文件（点「保存网络设置」生效）", "Certificate file selected (click “Save Network Settings” to apply).")
    }

    func clearCertificate() {
        certificatePath = ""
        certificatePassword = ""
        statusMessage = L10n.t("已清除客户端证书（点「保存网络设置」生效）", "Client certificate cleared (click “Save Network Settings” to apply).")
    }
}

/// 设置窗里的「网络」区：代理 / 客户端证书 / TLS 安全选项。
struct NetworkSettingsSection: View {
    @ObservedObject var model: NetworkSettingsModel
    /// 保存成功后回调（设置窗据此报 `settingsChanged(["networkSettings.v1"])` 给主进程；可空）。
    var onSaved: (() -> Void)? = nil

    var body: some View {
        Section(L10n.t("网络", "Network")) {
            Picker(L10n.t("代理", "Proxy"), selection: $model.proxyMode) {
                Text(L10n.t("跟随系统", "Follow System")).tag(NetworkProxyMode.system)
                Text(L10n.t("直连（不使用代理）", "Direct (no proxy)")).tag(NetworkProxyMode.direct)
                Text(L10n.t("手动", "Manual")).tag(NetworkProxyMode.manual)
            }
            if model.proxyMode == .manual {
                Picker(L10n.t("代理类型", "Proxy Type"), selection: $model.proxyKind) {
                    Text("HTTP / HTTPS").tag(NetworkProxyKind.http)
                    Text("SOCKS").tag(NetworkProxyKind.socks)
                }
                LabeledContent(L10n.t("主机", "Host")) {
                    TextField(L10n.t("代理主机", "Proxy host"), text: $model.proxyHost)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                }
                LabeledContent(L10n.t("端口", "Port")) {
                    TextField(L10n.t("端口", "Port"), text: $model.proxyPortText)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 72)
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent(L10n.t("用户名", "Username")) {
                    TextField(L10n.t("代理用户名（可选）", "Proxy username (optional)"), text: $model.proxyUsername)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                }
                LabeledContent(L10n.t("密码", "Password")) {
                    SecureField(L10n.t("代理密码（可选）", "Proxy password (optional)"), text: $model.proxyPassword)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                }
                Text(L10n.t("代理密码只存在系统钥匙串里，不写进项目文件。", "The proxy password is kept only in the system Keychain, never in project files."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Text(L10n.t("客户端证书", "Client Certificate"))
                Spacer()
                Button(L10n.t("选择 .p12…", "Choose .p12…")) { model.chooseCertificate() }
                if !model.certificatePath.isEmpty {
                    Button(L10n.t("清除", "Clear")) { model.clearCertificate() }
                }
            }
            if !model.certificatePath.isEmpty {
                Text(model.certificatePath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                LabeledContent(L10n.t("证书密码", "Certificate Password")) {
                    SecureField(L10n.t("客户端证书密码", "Client certificate password"), text: $model.certificatePassword)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                }
                Text(L10n.t("证书密码只存在系统钥匙串里；证书文件只在收到服务端要求客户端证书时才读取。", "The certificate password is kept only in the system Keychain; the certificate file is read only when a server asks for a client certificate."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Toggle(L10n.t("允许不安全 TLS（接受任意服务端证书）", "Allow Insecure TLS (accept any server certificate)"), isOn: $model.allowInsecureTLS)
            if model.allowInsecureTLS {
                Label(L10n.t("仅用于调试自签证书：会跳过证书校验，明显降低安全性；能填指纹白名单时优先用白名单。", "For debugging self-signed certificates only: certificate validation is skipped, which is a significant security risk. Prefer the fingerprint allowlist when you can."), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            LabeledContent(L10n.t("证书指纹白名单", "Certificate Fingerprint Allowlist")) {
                TextField(L10n.t("可选：每行一个 SHA-256 指纹", "Optional: one SHA-256 fingerprint per line"), text: $model.pinnedFingerprintsText, axis: .vertical)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...4)
            }
            Text(L10n.t("白名单非空时只信任指纹命中的服务端证书（优先于「允许不安全 TLS」）。", "When the allowlist isn't empty, only server certificates whose fingerprint matches are trusted (this takes precedence over Allow Insecure TLS)."))
                .font(.caption)
                .foregroundStyle(.secondary)

            if let error = model.validationMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            HStack {
                if let status = model.statusMessage, model.validationMessage == nil {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.t("保存网络设置", "Save Network Settings")) {
                    if model.save() { onSaved?() }
                }
            }
        }
        .onDisappear {
            // 关设置窗时把合法改动顺手落盘（不弹提示）。
            if model.save(announce: false) { onSaved?() }
        }
    }
}
