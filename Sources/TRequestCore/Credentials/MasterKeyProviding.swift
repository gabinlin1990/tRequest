import Foundation
import Security

/// 凭证仓库主密钥来源：返回 32 字节（AES-256）主密钥。
///
/// 真实实现是 `KeychainMasterKeyProvider`（系统钥匙串）；单测用 `InMemoryMasterKeyProvider`，
/// 全程不碰真实 Keychain（避免弹系统钥匙串授权框）。
public protocol MasterKeyProviding: Sendable {
    /// 读取主密钥；不存在时创建并持久化（存在哪由实现决定：Keychain / 内存）。
    func masterKey() throws -> Data
}

/// 主密钥相关错误（文案里不出现任何密钥字节）。
public enum MasterKeyError: Error, LocalizedError, Equatable, Sendable {
    /// 读出来的密钥长度不是 32 字节（文件被改坏 / 手工塞了别的数据）。
    case invalidKeyLength(Int)
    /// `SecRandomCopyBytes` 失败。
    case randomGenerationFailed(status: Int32)
    /// 钥匙串读写失败（`operation` 是「读取主密钥」「创建主密钥」这类人话操作名）。
    case keychainFailure(status: Int32, operation: String)

    public var errorDescription: String? {
        switch self {
        case .invalidKeyLength(let count):
            return "主密钥长度不对（应为 32 字节，实际 \(count) 字节）"
        case .randomGenerationFailed(let status):
            return "生成主密钥随机数失败（OSStatus \(status)）"
        case .keychainFailure(let status, let operation):
            return "钥匙串\(operation)失败：\(Self.describe(status))（OSStatus \(status)）"
        }
    }

    /// 常见 `OSStatus` 的人话说明（其余归为「系统错误」）。
    public static func describe(_ status: Int32) -> String {
        switch status {
        case errSecSuccess: return "成功"
        case errSecItemNotFound: return "找不到条目"
        case errSecDuplicateItem: return "条目已存在"
        case errSecAuthFailed: return "钥匙串授权失败"
        case errSecUserCanceled: return "用户取消了钥匙串访问"
        case errSecInteractionNotAllowed: return "钥匙串当前不可访问（已锁定或交互被禁止）"
        case errSecMissingEntitlement: return "当前 App 缺少钥匙串访问权限"
        case errSecDecode: return "钥匙串数据无法解码"
        case errSecNotAvailable: return "钥匙串服务不可用"
        default: return "系统错误"
        }
    }
}

/// 真实实现：主密钥存在 macOS 系统钥匙串（`kSecClassGenericPassword`）。
///
/// - service：`io.github.gabinlin1990.trequest.vault`（与 `docs/ARCHITECTURE.md` §2 一致）
/// - account：`master-key`
/// - 读不到时生成 32 字节随机密钥并写入（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`：
///   不随 iCloud 钥匙串同步、只留在本机）；两个进程同时首次创建时后写的会拿到
///   `errSecDuplicateItem`，此时重新读一次已有条目。
/// - 主密钥只在首次使用时读出来，之后缓存在进程内存里（减少钥匙串访问次数）。
///
/// 注意：这一实现只做过编译验证；真实钥匙串行为（是否弹授权框、沙箱下能否访问）留给真机验证。
public final class KeychainMasterKeyProvider: MasterKeyProviding, @unchecked Sendable {
    public static let defaultService = "io.github.gabinlin1990.trequest.vault"
    public static let defaultAccount = "master-key"
    /// AES-256 主密钥长度（字节）。
    public static let keyLength = 32

    public let service: String
    public let account: String

    private let lock = NSLock()
    private var cachedKey: Data?

    public init(service: String = KeychainMasterKeyProvider.defaultService,
                account: String = KeychainMasterKeyProvider.defaultAccount) {
        self.service = service
        self.account = account
    }

    public func masterKey() throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        if let cachedKey { return cachedKey }
        if let existing = try copyExistingKey() {
            cachedKey = existing
            return existing
        }
        let created = try createKey()
        cachedKey = created
        return created
    }

    // MARK: - 钥匙串读写

    /// 读已有主密钥；不存在返回 nil，其它失败抛错。
    private func copyExistingKey() throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw MasterKeyError.keychainFailure(status: status, operation: "读取主密钥")
        }
        guard let data = item as? Data else {
            throw MasterKeyError.keychainFailure(status: status, operation: "读取主密钥（条目里不是数据）")
        }
        guard data.count == Self.keyLength else {
            throw MasterKeyError.invalidKeyLength(data.count)
        }
        return data
    }

    /// 生成 32 字节随机密钥并写进钥匙串。
    private func createKey() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: Self.keyLength)
        let randomStatus = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard randomStatus == errSecSuccess else {
            throw MasterKeyError.randomGenerationFailed(status: randomStatus)
        }
        let data = Data(bytes)
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrLabel as String: "tRequest 凭证仓库主密钥",
            kSecAttrDescription as String: "tRequest credential vault master key",
        ]
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        if status == errSecSuccess { return data }
        // 并发首次创建：别人先写进去了，那就读它的。
        if status == errSecDuplicateItem, let existing = try copyExistingKey() {
            return existing
        }
        throw MasterKeyError.keychainFailure(status: status, operation: "创建主密钥")
    }
}

/// 测试 / 内嵌用：主密钥只放在内存里（不碰真实 Keychain）。
public final class InMemoryMasterKeyProvider: MasterKeyProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var key: Data
    private let failure: MasterKeyError?
    private var calls = 0

    /// - Parameters:
    ///   - key: 指定主密钥；nil 时随机生成 32 字节。
    ///   - failure: 设了以后每次 `masterKey()` 都抛这个错（模拟钥匙串不可用）。
    public init(key: Data? = nil, failure: MasterKeyError? = nil) {
        self.key = key ?? Self.generateKey()
        self.failure = failure
    }

    public static func generateKey() -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<KeychainMasterKeyProvider.keyLength).map { _ in
            UInt8.random(in: UInt8.min...UInt8.max, using: &generator)
        })
    }

    /// `masterKey()` 被调用了几次（测试用）。
    public var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    /// 当前内存里的主密钥（测试改密钥 / 断言用）。
    public var currentKey: Data {
        lock.lock()
        defer { lock.unlock() }
        return key
    }

    /// 换一把主密钥（模拟主密钥丢失 / 被换掉）。
    public func replaceKey(_ newKey: Data) {
        lock.lock()
        key = newKey
        lock.unlock()
    }

    public func masterKey() throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        calls += 1
        if let failure { throw failure }
        return key
    }
}
