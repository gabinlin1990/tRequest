import Foundation
import Security
import CryptoKit

// MARK: - 代理配置

/// 代理模式（持久化用字符串：`system` / `direct` / `manual`）。
public enum NetworkProxyMode: String, Codable, Sendable {
    /// 跟随系统代理设置（**默认**：不设置 `connectionProxyDictionary`，与没有这项功能之前完全一致）。
    case system
    /// 直连：显式关掉系统代理（`connectionProxyDictionary` 里各开关置 0）。
    case direct
    /// 手动代理（`ManualProxySettings`）。
    case manual
}

/// 手动代理类型。
public enum NetworkProxyKind: String, Codable, Sendable {
    /// HTTP 代理（同时用于 HTTP 与 HTTPS 请求：HTTPS 走 `CONNECT`）。
    case http
    /// SOCKS 代理（`SOCKSEnable` / `SOCKSProxy` / `SOCKSPort`）。
    case socks
}

/// 手动代理配置。`password` **不参与 Codable 编码**（只在本机 Keychain / 内存里，见 `NetworkSettingsStore`）。
public struct ManualProxySettings: Equatable, Sendable {
    public var kind: NetworkProxyKind
    public var host: String
    public var port: Int
    public var username: String
    public var password: String?

    public init(
        kind: NetworkProxyKind = .http,
        host: String = "",
        port: Int = 8080,
        username: String = "",
        password: String? = nil
    ) {
        self.kind = kind
        self.host = host
        self.port = port
        self.username = username
        self.password = password
    }

    /// 合法的手动代理：主机非空、端口 1...65535。
    public var isValid: Bool {
        !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (1...65535).contains(port)
    }

    /// 去掉密码的副本（写盘 / 日志 / 展示用）。
    public var withoutSecrets: ManualProxySettings {
        var copy = self
        copy.password = nil
        return copy
    }
}

/// 代理配置（三种模式之一）。
public enum NetworkProxyConfiguration: Equatable, Sendable {
    case system
    case direct
    case manual(ManualProxySettings)

    public var mode: NetworkProxyMode {
        switch self {
        case .system: return .system
        case .direct: return .direct
        case .manual: return .manual
        }
    }

    public var manual: ManualProxySettings? {
        if case .manual(let settings) = self { return settings }
        return nil
    }

    public var withoutSecrets: NetworkProxyConfiguration {
        if case .manual(let settings) = self { return .manual(settings.withoutSecrets) }
        return self
    }
}

// MARK: - 客户端证书

/// 客户端证书（PKCS#12）。`password` **不参与 Codable 编码**。
public struct ClientCertificateSettings: Equatable, Sendable {
    /// `.p12` / `.pfx` 文件路径（绝对路径或 `~` 开头；可以指向项目目录之外）。
    public var p12Path: String
    /// PKCS#12 密码（本机 Keychain / 内存；不落盘到 UserDefaults、不进项目文件）。
    public var password: String?

    public init(p12Path: String = "", password: String? = nil) {
        self.p12Path = p12Path
        self.password = password
    }

    public var isValid: Bool {
        !p12Path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 展开 `~` 后的路径。
    public var resolvedPath: String {
        (p12Path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
    }

    public var withoutSecrets: ClientCertificateSettings {
        var copy = self
        copy.password = nil
        return copy
    }
}

// MARK: - 网络设置

/// 本机网络设置：代理 / 客户端证书 / TLS 选项。**只存本机设置，不写进项目文件（不随 Git 走）**。
///
/// - 非敏感字段（代理模式 / 主机 / 端口 / 用户名、p12 路径、`allowInsecureTLS`、证书指纹白名单）
///   可以序列化成 JSON（设置存储的 `networkSettings.v1` 键）；
/// - 敏感字段（代理密码、p12 密码）**不在 CodingKeys 里**：编码时永远不写、解码后恒为 nil，
///   由 `NetworkSettingsStore` 单独存进 Keychain（账号 `proxy-password` / `p12-password`），
///   读取时再注入回内存对象；
/// - 默认值 = 与没有这项功能之前完全一致（跟随系统代理、无客户端证书、不跳过 TLS 校验、无指纹白名单）。
///
/// 解码容忍：缺字段给默认值；类型不对 / 未知枚举值 / 非法代理（空主机、端口越界）回退到安全的默认值，
/// 不崩；未知版本照常尽量解析。
public struct NetworkSettings: Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var proxy: NetworkProxyConfiguration
    public var clientCertificate: ClientCertificateSettings?
    /// `true` 时接受任意服务端证书（自签 / 无效 / 过期）——**仅用于调试**，设置界面有红色警示。
    /// 有指纹白名单时以白名单为准（更安全，见 `pinnedCertificateSHA256`）。
    public var allowInsecureTLS: Bool
    /// 服务端证书（叶子证书 DER）的 SHA-256 指纹白名单（十六进制，大小写 / 冒号 / 空格不敏感）。
    /// 非空时：证书指纹命中白名单才接受（不要求系统信任链），不命中直接拒绝；优先于 `allowInsecureTLS`。
    public var pinnedCertificateSHA256: [String]

    public init(
        schemaVersion: Int = NetworkSettings.currentSchemaVersion,
        proxy: NetworkProxyConfiguration = .system,
        clientCertificate: ClientCertificateSettings? = nil,
        allowInsecureTLS: Bool = false,
        pinnedCertificateSHA256: [String] = []
    ) {
        self.schemaVersion = schemaVersion
        self.proxy = proxy
        self.clientCertificate = clientCertificate
        self.allowInsecureTLS = allowInsecureTLS
        self.pinnedCertificateSHA256 = pinnedCertificateSHA256
    }

    /// 默认设置（不设置代理 / 不跳过 TLS / 无客户端证书）。
    public static let `default` = NetworkSettings()

    /// 已经规范化的指纹白名单（小写十六进制、去冒号 / 空格，去掉空项与重复项）。
    public var normalizedPinnedFingerprints: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in pinnedCertificateSHA256 {
            let normalized = NetworkSettings.normalizeFingerprint(raw)
            guard !normalized.isEmpty, seen.insert(normalized).inserted else { continue }
            result.append(normalized)
        }
        return result
    }

    /// 把用户输入的指纹规范成小写十六进制（去掉空格 / 冒号 / `0x` 前缀）。
    public static func normalizeFingerprint(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("0x") { text.removeFirst(2) }
        text = text.filter { $0.isHexDigit }
        return text
    }

    /// 去掉密码的副本（写盘 / 日志 / 展示用）。
    public var withoutSecrets: NetworkSettings {
        var copy = self
        copy.proxy = proxy.withoutSecrets
        copy.clientCertificate = clientCertificate?.withoutSecrets
        return copy
    }

    /// 指纹白名单是否有效（每一项都必须是 64 位十六进制 SHA-256）。
    public var hasInvalidFingerprints: Bool {
        normalizedPinnedFingerprints.contains { $0.count != 64 }
    }
}

// MARK: - Codable（密码字段永不编码）

extension NetworkSettings: Codable {
    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case proxy
        case clientCertificate
        case allowInsecureTLS
        case pinnedCertificateSHA256
    }

    enum ProxyCodingKeys: String, CodingKey {
        case mode, kind, host, port, username
    }

    enum CertificateCodingKeys: String, CodingKey {
        case p12Path
    }

    /// 容忍解码：缺字段 / 类型不对 / 未知值都给默认值，不崩。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? nil
        self.schemaVersion = version ?? NetworkSettings.currentSchemaVersion

        self.proxy = Self.decodeProxy(from: container)
        self.clientCertificate = Self.decodeClientCertificate(from: container)
        self.allowInsecureTLS = ((try? container.decodeIfPresent(Bool.self, forKey: .allowInsecureTLS)) ?? nil) ?? false
        let pins = (try? container.decodeIfPresent([String].self, forKey: .pinnedCertificateSHA256)) ?? nil
        self.pinnedCertificateSHA256 = pins ?? []
    }

    private static func decodeProxy(from container: KeyedDecodingContainer<CodingKeys>) -> NetworkProxyConfiguration {
        guard let proxyContainer = try? container.nestedContainer(keyedBy: ProxyCodingKeys.self, forKey: .proxy) else {
            return .system
        }
        let rawMode = ((try? proxyContainer.decodeIfPresent(String.self, forKey: .mode)) ?? nil) ?? "system"
        switch NetworkProxyMode(rawValue: rawMode) {
        case .system, .none:
            return .system
        case .direct:
            return .direct
        case .manual:
            let rawKind = ((try? proxyContainer.decodeIfPresent(String.self, forKey: .kind)) ?? nil) ?? "http"
            let kind = NetworkProxyKind(rawValue: rawKind) ?? .http
            let host = ((try? proxyContainer.decodeIfPresent(String.self, forKey: .host)) ?? nil) ?? ""
            let port = ((try? proxyContainer.decodeIfPresent(Int.self, forKey: .port)) ?? nil) ?? 0
            let username = ((try? proxyContainer.decodeIfPresent(String.self, forKey: .username)) ?? nil) ?? ""
            let manual = ManualProxySettings(kind: kind, host: host, port: port, username: username, password: nil)
            // 非法手动代理（空主机 / 端口越界）回退到 system，不带着坏配置发请求。
            return manual.isValid ? .manual(manual) : .system
        }
    }

    private static func decodeClientCertificate(from container: KeyedDecodingContainer<CodingKeys>) -> ClientCertificateSettings? {
        guard let certContainer = try? container.nestedContainer(keyedBy: CertificateCodingKeys.self, forKey: .clientCertificate) else {
            return nil
        }
        guard let path = ((try? certContainer.decodeIfPresent(String.self, forKey: .p12Path)) ?? nil), !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return ClientCertificateSettings(p12Path: path, password: nil)
    }

    /// 编码：只写非敏感字段（密码永远不出现在 JSON 里）。
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        var proxyContainer = container.nestedContainer(keyedBy: ProxyCodingKeys.self, forKey: .proxy)
        try proxyContainer.encode(proxy.mode.rawValue, forKey: .mode)
        if case .manual(let manual) = proxy {
            try proxyContainer.encode(manual.kind.rawValue, forKey: .kind)
            try proxyContainer.encode(manual.host, forKey: .host)
            try proxyContainer.encode(manual.port, forKey: .port)
            try proxyContainer.encode(manual.username, forKey: .username)
        }
        if let cert = clientCertificate, cert.isValid {
            var certContainer = container.nestedContainer(keyedBy: CertificateCodingKeys.self, forKey: .clientCertificate)
            try certContainer.encode(cert.p12Path, forKey: .p12Path)
        }
        try container.encode(allowInsecureTLS, forKey: .allowInsecureTLS)
        if !pinnedCertificateSHA256.isEmpty {
            try container.encode(pinnedCertificateSHA256, forKey: .pinnedCertificateSHA256)
        }
    }
}

// MARK: - 代理字典（URLSessionConfiguration.connectionProxyDictionary）

/// 把 `NetworkProxyConfiguration` 变成 `URLSessionConfiguration.connectionProxyDictionary`。
///
/// 键用 CFNetwork 文档里的字符串常量（`HTTPEnable` / `HTTPProxy` / `HTTPPort` /
/// `HTTPSEnable` / `HTTPSProxy` / `HTTPSPort` / `SOCKSEnable` / `SOCKSProxy` / `SOCKSPort` /
/// `ProxyAutoConfigEnable`）。
public enum NetworkProxyDictionary {
    /// `system` → nil（不设置字典 = 跟随系统，行为与以前一致）；
    /// `direct` → 各开关显式置 0（不走系统代理）；
    /// `manual` → 按类型写 HTTP + HTTPS（HTTP 代理同时用于 https 的 CONNECT）或 SOCKS；非法配置 → nil。
    public static func make(for proxy: NetworkProxyConfiguration) -> [String: Any]? {
        switch proxy {
        case .system:
            return nil
        case .direct:
            return [
                "HTTPEnable": 0,
                "HTTPSEnable": 0,
                "SOCKSEnable": 0,
                "ProxyAutoConfigEnable": 0
            ]
        case .manual(let manual):
            guard manual.isValid else { return nil }
            let host = manual.host.trimmingCharacters(in: .whitespacesAndNewlines)
            switch manual.kind {
            case .http:
                return [
                    "HTTPEnable": 1,
                    "HTTPProxy": host,
                    "HTTPPort": manual.port,
                    "HTTPSEnable": 1,
                    "HTTPSProxy": host,
                    "HTTPSPort": manual.port,
                    "SOCKSEnable": 0
                ]
            case .socks:
                return [
                    "SOCKSEnable": 1,
                    "SOCKSProxy": host,
                    "SOCKSPort": manual.port,
                    "HTTPEnable": 0,
                    "HTTPSEnable": 0
                ]
            }
        }
    }
}

extension NetworkSettings {
    /// 按这套网络设置产出一个用于建 `URLSession` 的配置。
    ///
    /// - `proxy == .system`：直接返回传入的 `base`（不改、不复制——行为与以前完全一致）；
    /// - 其它模式：复制一份 `base` 再写 `connectionProxyDictionary`（不改调用方传进来的对象）。
    ///
    /// 会话生命周期：`HTTPClient` / `SSEClient` 每次请求新建 ephemeral session、用完 `invalidateAndCancel()`，
    /// 不做跨请求 session 复用/缓存（代理凭据 / 客户端证书都用 `.forSession` 持久度，不落盘、不跨请求共享）。
    public func makeSessionConfiguration(from base: URLSessionConfiguration) -> URLSessionConfiguration {
        guard let dictionary = NetworkProxyDictionary.make(for: proxy) else { return base }
        guard let copy = base.copy() as? URLSessionConfiguration else { return base }
        copy.connectionProxyDictionary = dictionary
        return copy
    }

    /// 普通 HTTP 请求经手动 HTTP 代理时，预先带上 `Proxy-Authorization: Basic …` 头的值。
    ///
    /// 实测（macOS 26 / URLSession）：HTTPS（`CONNECT`）的 407 会走 `didReceive challenge`，
    /// 由 `NetworkChallengeHandler` 用代理用户名 / 密码应答；但**明文 HTTP** 经
    /// `connectionProxyDictionary` 代理时 URLSession 不把 407 交成认证挑战，直接把 407 当普通响应返回。
    /// 所以 HTTP 目标在有用户名时预置这个头（已经手写了 `Proxy-Authorization` 的不覆盖）。
    /// - HTTPS 目标返回 nil（`Proxy-Authorization` 在隧道请求上，不能写进内层请求——那会发给目标站点）。
    /// - 非手动代理 / 没填用户名 / SOCKS → nil。
    /// - 明文 `ws://`（WebSocket 握手，`WebSocketClient` 用）与 `http://` 同理：走手动 HTTP 代理时同样预置。
    public func preemptiveProxyAuthorizationHeader(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "ws" else { return nil }
        guard case .manual(let proxy) = proxy, proxy.isValid, proxy.kind == .http else { return nil }
        let username = proxy.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !username.isEmpty else { return nil }
        let raw = "\(username):\(proxy.password ?? "")"
        return "Basic " + Data(raw.utf8).base64EncodedString()
    }
}

// MARK: - 认证挑战决策（纯逻辑，可单测）

/// 一次认证挑战里和决策有关的描述（从 `URLAuthenticationChallenge` 抽出来，方便单测）。
public struct NetworkChallengeDescription: Equatable, Sendable {
    /// `NSURLAuthenticationMethodServerTrust` / `NSURLAuthenticationMethodClientCertificate` /
    /// `NSURLAuthenticationMethodHTTPBasic` 等。
    public var authenticationMethod: String
    /// 是否代理认证（`protectionSpace.isProxy`）。
    public var isProxy: Bool
    public var host: String
    /// 叶子证书（DER）的 SHA-256 小写十六进制（拿不到时为 nil）。
    public var leafCertificateSHA256: String?
    /// 系统信任评估是否通过（只在 serverTrust 挑战时有值）。
    public var serverTrustIsValid: Bool?

    public init(
        authenticationMethod: String,
        isProxy: Bool = false,
        host: String = "",
        leafCertificateSHA256: String? = nil,
        serverTrustIsValid: Bool? = nil
    ) {
        self.authenticationMethod = authenticationMethod
        self.isProxy = isProxy
        self.host = host
        self.leafCertificateSHA256 = leafCertificateSHA256
        self.serverTrustIsValid = serverTrustIsValid
    }
}

/// 对认证挑战的处理决定。
public enum NetworkChallengeAction: Equatable, Sendable {
    /// 交给系统默认处理（系统信任校验 / 系统凭据）。
    case performDefaultHandling
    /// 接受服务端证书（`allowInsecureTLS`：用 `URLCredential(trust:)`）。
    case useServerTrustCredential
    /// 指纹白名单命中：接受这个服务端证书。
    case acceptPinnedCertificate
    /// 用配置的客户端证书（p12）应答。
    case useClientCertificate
    /// 用配置的代理用户名 / 密码应答代理认证。
    case useProxyCredential
    /// 直接拒绝（证书指纹不在白名单里）。
    case cancelAuthenticationChallenge
}

/// 认证挑战决策（纯函数）。
public enum NetworkChallengePolicy {
    /// - serverTrust：指纹白名单非空 → 命中则接受、不命中拒绝（严格 pin，优先于 `allowInsecureTLS`）；
    ///   否则 `allowInsecureTLS` → 接受任意证书；否则默认处理（系统校验）。
    /// - clientCertificate：配置了有效的 p12 路径 → 用客户端证书；否则默认处理。
    /// - 代理认证：手动代理 + 非空用户名 → 用代理凭据；否则默认处理。
    /// - 其它（普通 401 HTTP Basic 等）：默认处理（请求自己的 `Authorization` 头管）。
    public static func action(
        for challenge: NetworkChallengeDescription,
        settings: NetworkSettings
    ) -> NetworkChallengeAction {
        if challenge.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            let pins = settings.normalizedPinnedFingerprints
            if !pins.isEmpty {
                if let leaf = challenge.leafCertificateSHA256.map(NetworkSettings.normalizeFingerprint),
                   pins.contains(leaf) {
                    return .acceptPinnedCertificate
                }
                return .cancelAuthenticationChallenge
            }
            if settings.allowInsecureTLS {
                return .useServerTrustCredential
            }
            return .performDefaultHandling
        }
        if challenge.authenticationMethod == NSURLAuthenticationMethodClientCertificate {
            if let cert = settings.clientCertificate, cert.isValid {
                return .useClientCertificate
            }
            return .performDefaultHandling
        }
        if challenge.isProxy,
           case .manual(let proxy) = settings.proxy,
           proxy.isValid,
           !proxy.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .useProxyCredential
        }
        return .performDefaultHandling
    }
}

// MARK: - 客户端证书（PKCS#12）加载

public enum ClientIdentityLoadingError: Error, LocalizedError, Equatable, CustomStringConvertible {
    case emptyPath
    case fileNotFound(String)
    case readFailed(String)
    /// `SecPKCS12Import` 失败（`errSecAuthFailed` = -25293 通常是密码错）。
    case importFailed(status: Int32)
    /// 导入成功但里面没有 identity（私钥 + 证书）。
    case identityMissing

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .emptyPath:
            return "未配置客户端证书路径"
        case .fileNotFound(let path):
            return "找不到客户端证书文件：\(path)"
        case .readFailed(let path):
            return "读不了客户端证书文件：\(path)"
        case .importFailed(let status):
            if status == errSecAuthFailed {
                return "导入客户端证书失败：密码错误或文件不是有效的 PKCS#12（\(status)）"
            }
            return "导入客户端证书失败（\(status)）"
        case .identityMissing:
            return "客户端证书文件里没有可用的身份（私钥 + 证书）"
        }
    }
}

/// 用 `SecPKCS12Import` 从 `.p12` 读出客户端身份（`SecIdentity` + 证书链）。
/// 只在真正收到 `NSURLAuthenticationMethodClientCertificate` 挑战时才读盘（不提前加载 / 不缓存）。
public enum ClientIdentityLoader {
    public struct LoadedIdentity {
        public let identity: SecIdentity
        public let certificates: [SecCertificate]
    }

    /// 从路径 + 密码加载身份。
    public static func loadIdentity(p12Path: String, password: String) throws -> LoadedIdentity {
        let trimmed = p12Path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ClientIdentityLoadingError.emptyPath }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw ClientIdentityLoadingError.fileNotFound(expanded)
        }
        guard let data = try? Data(contentsOf: url) else {
            throw ClientIdentityLoadingError.readFailed(expanded)
        }
        return try loadIdentity(p12Data: data, password: password)
    }

    public static func loadIdentity(_ settings: ClientCertificateSettings) throws -> LoadedIdentity {
        try loadIdentity(p12Path: settings.p12Path, password: settings.password ?? "")
    }

    /// 从内存里的 PKCS#12 数据加载身份（单测可直接用）。
    public static func loadIdentity(p12Data: Data, password: String) throws -> LoadedIdentity {
        var items: CFArray?
        let options: [String: Any] = [kSecImportExportPassphrase as String: password]
        let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess else {
            throw ClientIdentityLoadingError.importFailed(status: Int32(status))
        }
        guard let list = items as? [[String: Any]], let first = list.first else {
            throw ClientIdentityLoadingError.identityMissing
        }
        guard let identityRef = first[kSecImportItemIdentity as String] else {
            throw ClientIdentityLoadingError.identityMissing
        }
        // CF 类型：先用 typeID 确认，再做指针转换（不做无条件强转）。
        guard CFGetTypeID(identityRef as CFTypeRef) == SecIdentityGetTypeID() else {
            throw ClientIdentityLoadingError.identityMissing
        }
        let identity = unsafeBitCast(identityRef as AnyObject, to: SecIdentity.self)
        var certificates: [SecCertificate] = []
        if let chain = first[kSecImportItemCertChain as String] as? [Any] {
            for item in chain {
                let object = item as AnyObject
                guard CFGetTypeID(object) == SecCertificateGetTypeID() else { continue }
                certificates.append(unsafeBitCast(object, to: SecCertificate.self))
            }
        }
        if certificates.isEmpty {
            var leaf: SecCertificate?
            if SecIdentityCopyCertificate(identity, &leaf) == errSecSuccess, let leaf {
                certificates = [leaf]
            }
        }
        return LoadedIdentity(identity: identity, certificates: certificates)
    }
}

// MARK: - 认证挑战处理（真正建 URLCredential 的地方）

/// 把 `NetworkChallengePolicy` 的决定落成 URLSession 的 disposition + credential。
/// `HTTPClient` 与 `SSEClient` 共用。
public enum NetworkChallengeHandler {
    public static func handle(
        _ challenge: URLAuthenticationChallenge,
        settings: NetworkSettings,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        var leafFingerprint: String?
        var trustIsValid: Bool?
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = space.serverTrust {
            var error: CFError?
            trustIsValid = SecTrustEvaluateWithError(trust, &error)
            leafFingerprint = leafCertificateFingerprint(of: trust)
        }
        let description = NetworkChallengeDescription(
            authenticationMethod: space.authenticationMethod,
            isProxy: space.isProxy(),
            host: space.host,
            leafCertificateSHA256: leafFingerprint,
            serverTrustIsValid: trustIsValid
        )
        switch NetworkChallengePolicy.action(for: description, settings: settings) {
        case .performDefaultHandling:
            completionHandler(.performDefaultHandling, nil)
        case .useServerTrustCredential, .acceptPinnedCertificate:
            if let trust = space.serverTrust {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        case .useClientCertificate:
            guard let cert = settings.clientCertificate,
                  let loaded = try? ClientIdentityLoader.loadIdentity(cert) else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            let credential = URLCredential(
                identity: loaded.identity,
                certificates: loaded.certificates,
                persistence: .forSession
            )
            completionHandler(.useCredential, credential)
        case .useProxyCredential:
            guard case .manual(let proxy) = settings.proxy else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            let credential = URLCredential(
                user: proxy.username,
                password: proxy.password ?? "",
                persistence: .forSession
            )
            completionHandler(.useCredential, credential)
        case .cancelAuthenticationChallenge:
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    /// 叶子证书（DER）的 SHA-256 小写十六进制。
    public static func leafCertificateFingerprint(of trust: SecTrust) -> String? {
        let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate]
        guard let leaf = chain?.first else { return nil }
        return certificateFingerprint(leaf)
    }

    /// 证书（DER）的 SHA-256 小写十六进制。
    public static func certificateFingerprint(_ certificate: SecCertificate) -> String {
        let der = SecCertificateCopyData(certificate) as Data
        let digest = SHA256.hash(data: der)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
