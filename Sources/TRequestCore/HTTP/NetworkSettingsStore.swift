import Foundation
import Security

/// 本机敏感设置存储（代理密码 / p12 密码）。
///
/// 只放本机，**不写进项目文件（不随 Git 走）、不写进 UserDefaults 明文**：
/// - 真实实现 `KeychainNetworkSecretStore`：系统钥匙串通用密码项，
///   service `io.github.gabinlin1990.trequest.settings`，account `proxy-password` / `p12-password`；
/// - 单测用 `InMemoryNetworkSecretStore`（全程不碰真实 Keychain）。
public protocol NetworkSecretStore: AnyObject {
    func secret(for account: String) -> String?
    /// 传 nil 或空串 = 删除。
    func setSecret(_ value: String?, for account: String)
}

/// 内存实现（单测 / 注入用）。
public final class InMemoryNetworkSecretStore: NetworkSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String]

    public init(secrets: [String: String] = [:]) {
        self.values = secrets
    }

    public func secret(for account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[account]
    }

    public func setSecret(_ value: String?, for account: String) {
        lock.lock()
        defer { lock.unlock() }
        if let value, !value.isEmpty {
            values[account] = value
        } else {
            values.removeValue(forKey: account)
        }
    }

    /// 测试 / 诊断：当前所有条目快照。
    public var snapshot: [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

/// 系统钥匙串实现（`kSecClassGenericPassword`）。
///
/// 与凭证 vault 主密钥同一套 Keychain 用法（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`）。
/// 只在保存 / 读取密码时访问 Keychain；没有配置手动代理或客户端证书时不会碰 Keychain。
public final class KeychainNetworkSecretStore: NetworkSecretStore, @unchecked Sendable {
    public static let defaultService = "io.github.gabinlin1990.trequest.settings"
    public let service: String

    public init(service: String = KeychainNetworkSecretStore.defaultService) {
        self.service = service
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    public func secret(for account: String) -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func setSecret(_ value: String?, for account: String) {
        let query = baseQuery(account: account)
        guard let value, !value.isEmpty else {
            SecItemDelete(query as CFDictionary)
            return
        }
        let data = Data(value.utf8)
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(add as CFDictionary, nil)
        }
    }
}

/// `NetworkSettings` 的本机持久化：
/// - 非敏感字段 → `UserDefaults`（键 `networkSettings.v1`，JSON，**不含密码**）；
/// - 密码 → `NetworkSecretStore`（默认系统 Keychain）。
public final class NetworkSettingsStore: @unchecked Sendable {
    public static let defaultsKey = "networkSettings.v1"
    public static let proxyPasswordAccount = "proxy-password"
    public static let p12PasswordAccount = "p12-password"

    public let defaults: UserDefaults
    public let secrets: NetworkSecretStore

    public init(
        defaults: UserDefaults = .standard,
        secrets: NetworkSecretStore = KeychainNetworkSecretStore()
    ) {
        self.defaults = defaults
        self.secrets = secrets
    }

    /// 读取设置：坏 JSON / 缺键 → 默认设置；密码从 secret store 注入内存对象。
    public func load() -> NetworkSettings {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let decoded = try? JSONDecoder().decode(NetworkSettings.self, from: data) else {
            return NetworkSettings()
        }
        var settings = decoded
        if case .manual(var manual) = settings.proxy {
            let password = secrets.secret(for: Self.proxyPasswordAccount)
            manual.password = (password?.isEmpty ?? true) ? nil : password
            settings.proxy = .manual(manual)
        }
        if var cert = settings.clientCertificate {
            let password = secrets.secret(for: Self.p12PasswordAccount)
            cert.password = (password?.isEmpty ?? true) ? nil : password
            settings.clientCertificate = cert
        }
        return settings
    }

    /// 保存设置：非敏感字段编码进 UserDefaults（模型本身不编码密码），密码写进 secret store；
    /// 不再适用的密码（不再用手动代理 / 清掉证书）顺手删掉。
    public func save(_ settings: NetworkSettings) {
        let redacted = settings.withoutSecrets
        if let data = try? JSONEncoder().encode(redacted) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
        if case .manual(let manual) = settings.proxy, manual.isValid {
            let password = manual.password.flatMap { $0.isEmpty ? nil : $0 }
            if password == nil {
                secrets.setSecret(nil, for: Self.proxyPasswordAccount)
            } else {
                secrets.setSecret(password, for: Self.proxyPasswordAccount)
            }
        } else {
            secrets.setSecret(nil, for: Self.proxyPasswordAccount)
        }
        if let cert = settings.clientCertificate, cert.isValid {
            let password = cert.password.flatMap { $0.isEmpty ? nil : $0 }
            if password == nil {
                secrets.setSecret(nil, for: Self.p12PasswordAccount)
            } else {
                secrets.setSecret(password, for: Self.p12PasswordAccount)
            }
        } else {
            secrets.setSecret(nil, for: Self.p12PasswordAccount)
        }
    }

    /// 清空网络设置（恢复默认 + 删掉密码）。
    public func clear() {
        defaults.removeObject(forKey: Self.defaultsKey)
        secrets.setSecret(nil, for: Self.proxyPasswordAccount)
        secrets.setSecret(nil, for: Self.p12PasswordAccount)
    }
}
