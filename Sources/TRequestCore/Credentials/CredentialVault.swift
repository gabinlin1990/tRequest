import Foundation
import CryptoKit

/// 凭证仓库错误（文案里绝不出现明文凭证）。
public enum CredentialVaultError: Error, LocalizedError, Equatable, Sendable {
    /// 仓库文件整体解析失败，或某条记录缺字段。
    case corruptFile(String)
    /// 凭证 ID 为空。
    case invalidCredentialID
    /// 暂不支持的类型（OAuth2 / 自定义 HTTP 留到后续）。
    case unsupportedKind(String)
    /// `kind` 与 `secret` 对不上（比如 kind=basic 却给了 bearer 的 secret）。
    case secretKindMismatch(kind: String, secret: String)
    /// 主密钥拿不到 / 长度不对。
    case masterKeyUnavailable(String)
    /// 解不开（主密钥变了、密文被改、nonce/tag 坏）。
    case decryptionFailed(id: String)
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .corruptFile(let detail):
            return "凭证仓库文件已损坏：\(detail)"
        case .invalidCredentialID:
            return "凭证 ID 不能为空"
        case .unsupportedKind(let kind):
            return "暂不支持保存这种凭证类型：\(kind)（目前只支持 Basic / Bearer / API Key）"
        case .secretKindMismatch(let kind, let secret):
            return "凭证内容和类型对不上：类型 \(kind) 配了 \(secret) 的内容"
        case .masterKeyUnavailable(let detail):
            return "无法读取凭证仓库主密钥：\(detail)"
        case .decryptionFailed(let id):
            return "无法解密凭证 \(id)（主密钥变了或数据损坏）"
        case .writeFailed(let detail):
            return "写入凭证仓库失败：\(detail)"
        }
    }
}

/// 读凭证仓库元数据的结果：条数 + 容错告警（坏文件 / 缺字段 / 不支持的类型）。
public struct CredentialVaultSnapshot: Equatable, Sendable {
    public var credentials: [CredentialSummary]
    public var warnings: [String]

    public init(credentials: [CredentialSummary] = [], warnings: [String] = []) {
        self.credentials = credentials
        self.warnings = warnings
    }
}

/// `credentials.json` 里的一条：元数据明文 + secret 密文（AES-256-GCM）。
///
/// 字段缺失容忍（缺的按空串 / nil），缺 id / nonce / ciphertext / tag 的记录读取时跳过。
struct VaultCredentialEntry: Codable, Equatable, Sendable {
    var id: String
    var name: String
    /// 原始类型字符串（未知类型原样保留，不认识的读取时跳过、写回时不丢）。
    var kind: String
    var headerName: String?
    var queryParamName: String?
    var updatedAt: Date?
    /// AES-GCM nonce（12 字节，每次加密随机，base64）。
    var nonce: String
    /// 密文（base64）。
    var ciphertext: String
    /// GCM 认证标签（16 字节，base64）。
    var tag: String

    init(
        id: String,
        name: String,
        kind: String,
        headerName: String? = nil,
        queryParamName: String? = nil,
        updatedAt: Date? = nil,
        nonce: String,
        ciphertext: String,
        tag: String
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.headerName = headerName
        self.queryParamName = queryParamName
        self.updatedAt = updatedAt
        self.nonce = nonce
        self.ciphertext = ciphertext
        self.tag = tag
    }

    enum CodingKeys: String, CodingKey {
        case id, name, kind, headerName, queryParamName, updatedAt, nonce, ciphertext, tag
    }

    /// 容忍解码：缺字段按空 / nil；不是对象的元素由外层 `LossyEntry` 丢掉。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? container.decodeIfPresent(String.self, forKey: .id)) ?? ""
        self.name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? ""
        self.kind = (try? container.decodeIfPresent(String.self, forKey: .kind)) ?? ""
        self.headerName = try? container.decodeIfPresent(String.self, forKey: .headerName)
        self.queryParamName = try? container.decodeIfPresent(String.self, forKey: .queryParamName)
        self.updatedAt = try? container.decodeIfPresent(Date.self, forKey: .updatedAt)
        self.nonce = (try? container.decodeIfPresent(String.self, forKey: .nonce)) ?? ""
        self.ciphertext = (try? container.decodeIfPresent(String.self, forKey: .ciphertext)) ?? ""
        self.tag = (try? container.decodeIfPresent(String.self, forKey: .tag)) ?? ""
    }

    /// id / nonce / ciphertext / tag 都在才算结构完整。
    var isStructurallyComplete: Bool {
        !id.isEmpty && !nonce.isEmpty && !ciphertext.isEmpty && !tag.isEmpty
    }

    /// 认识的凭证类型；其它返回 nil（读取时跳过，写回时原样保留）。
    var supportedKind: CredentialKind? {
        switch kind.lowercased() {
        case "basic": return .basic
        case "bearer": return .bearer
        case "apikey", "api_key", "api-key": return .apiKey
        case "oauth2", "oauth": return .oauth2
        case "customhttp", "custom_http", "custom-http", "custom": return .customHTTP
        default: return nil
        }
    }
}

/// 数组里容忍单个坏元素的包装：解不出来就是 nil，不影响其它元素。
private struct LossyVaultEntry: Decodable {
    let value: VaultCredentialEntry?

    init(from decoder: Decoder) throws {
        value = try? VaultCredentialEntry(from: decoder)
    }
}

/// `credentials.json` 顶层结构：`{ "schemaVersion": 1, "credentials": [ … ] }`。
/// 缺失 / 类型不对的字段容忍回退（空数组）。
struct CredentialVaultFile: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var credentials: [VaultCredentialEntry]

    init(schemaVersion: Int = 1, credentials: [VaultCredentialEntry] = []) {
        self.schemaVersion = schemaVersion
        self.credentials = credentials
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, credentials
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        let lossy = (try? container.decodeIfPresent([LossyVaultEntry].self, forKey: .credentials)) ?? []
        self.credentials = lossy.compactMap(\.value)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(credentials, forKey: .credentials)
    }
}

/// 被加密的 secret 载荷（JSON 明文，只在加密前存在于内存）。
struct VaultSecretPayload: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var kind: String
    var username: String?
    var password: String?
    var token: String?
    var key: String?
    var oauth2: OAuth2StoredState?
    var customHTTP: CustomHTTPStoredState?

    init(credential: StoredCredential) {
        self.schemaVersion = 1
        self.kind = credential.kind.rawValue
        switch credential.secret {
        case .basic(let username, let password):
            self.username = username
            self.password = password
        case .bearer(let token):
            self.token = token
        case .apiKey(let key):
            self.key = key
        case .oauth2(let state):
            self.oauth2 = state
        case .customHTTP(let state):
            self.customHTTP = state
        }
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, kind, username, password, token, key, oauth2, customHTTP
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        self.kind = (try? container.decodeIfPresent(String.self, forKey: .kind)) ?? ""
        self.username = try? container.decodeIfPresent(String.self, forKey: .username)
        self.password = try? container.decodeIfPresent(String.self, forKey: .password)
        self.token = try? container.decodeIfPresent(String.self, forKey: .token)
        self.key = try? container.decodeIfPresent(String.self, forKey: .key)
        self.oauth2 = try? container.decodeIfPresent(OAuth2StoredState.self, forKey: .oauth2)
        self.customHTTP = try? container.decodeIfPresent(CustomHTTPStoredState.self, forKey: .customHTTP)
    }

    /// 还原成 `CredentialSecret`；类型不认识 / 缺字段时返回 nil。
    func secret() -> CredentialSecret? {
        switch kind.lowercased() {
        case "basic": return .basic(username: username ?? "", password: password ?? "")
        case "bearer": return .bearer(token: token ?? "")
        case "apikey", "api_key", "api-key": return .apiKey(key: key ?? "")
        case "oauth2", "oauth": return .oauth2(oauth2 ?? OAuth2StoredState())
        case "customhttp", "custom_http", "custom-http", "custom":
            return .customHTTP(customHTTP ?? CustomHTTPStoredState())
        default: return nil
        }
    }
}

/// 用户级凭证仓库：密文存 JSON 文件，主密钥由 `MasterKeyProviding` 提供。
///
/// - 文件：`~/Library/Application Support/tRequest/vault/credentials.json`（目录可注入，单测用临时目录）；
/// - 每条凭证的 secret 用 CryptoKit `AES.GCM`（AES-256-GCM）单独加密，nonce 每次随机 12 字节；
///   `id` 作为附加认证数据（AAD）——密文在条目之间挪动会解密失败；
/// - 文件里只有元数据（id / 名字 / 类型 / 注入位置 / 更新时间）和 `nonce` / `ciphertext` / `tag`（base64）；
/// - 明文只在内存里，不写日志、不进错误文案；
/// - 读取容忍：文件缺失 → 空仓库；文件坏 / 缺字段 / 未知类型 / 解密失败 → 跳过并给可读告警，不崩。
public final class CredentialVault: CredentialProviding, @unchecked Sendable {
    /// 仓库文件名。
    public static let fileName = "credentials.json"
    /// 当前文件格式版本。
    public static let schemaVersion = 1

    /// 默认目录：`~/Library/Application Support/tRequest/vault/`。
    /// （说明：App 开沙箱时 `Application Support` 会落到容器里，届时路径随容器——发布前再确认。）
    public static let defaultDirectoryURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("tRequest/vault", isDirectory: true)
    }()

    public let directoryURL: URL
    private let keyProvider: MasterKeyProviding
    private let lock = NSLock()

    public init(directoryURL: URL = CredentialVault.defaultDirectoryURL, keyProvider: MasterKeyProviding) {
        self.directoryURL = directoryURL
        self.keyProvider = keyProvider
    }

    public var fileURL: URL {
        directoryURL.appendingPathComponent(Self.fileName, isDirectory: false)
    }

    // MARK: - 读（只读元数据，不碰主密钥）

    /// 读元数据摘要（名字 / 类型 / 上次更新）。不需要主密钥，解密失败不影响列表。
    public func snapshot() -> CredentialVaultSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let raw = readFile()
        var warnings = raw.warnings
        var summaries: [CredentialSummary] = []
        var seen = Set<String>()
        for entry in raw.file.credentials {
            guard entry.isStructurallyComplete else { continue }
            guard let kind = entry.supportedKind else { continue }
            guard seen.insert(entry.id).inserted else { continue }
            summaries.append(CredentialSummary(
                id: entry.id,
                name: entry.name,
                kind: kind,
                headerName: entry.headerName,
                queryParamName: entry.queryParamName,
                updatedAt: entry.updatedAt
            ))
        }
        if raw.corrupt == nil {
            let incomplete = raw.file.credentials.filter { !$0.isStructurallyComplete }.count
            if incomplete > 0 {
                warnings.append("凭证仓库里有 \(incomplete) 条记录缺少字段，已跳过")
            }
            let unsupported = raw.file.credentials.filter { $0.isStructurallyComplete && $0.supportedKind == nil }.count
            if unsupported > 0 {
                warnings.append("凭证仓库里有 \(unsupported) 条暂不支持的类型（留给后续版本），已跳过")
            }
        }
        return CredentialVaultSnapshot(credentials: summaries, warnings: warnings)
    }

    // MARK: - 读（单条 / 全部，解密）

    /// `CredentialProviding` 实现：按 id 取凭证；不存在 / 解不开返回 nil。
    public func credential(id: String) -> StoredCredential? {
        try? loadCredential(id: id)
    }

    /// 按 id 解密取凭证。
    /// - 返回 nil：仓库里没有这个 id。
    /// - 抛错：文件坏 / 缺字段 / 不支持的类型 / 主密钥不可用 / 解密失败（文案可读，不含明文）。
    public func loadCredential(id: String) throws -> StoredCredential? {
        lock.lock()
        defer { lock.unlock() }
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let raw = readFile()
        if let corrupt = raw.corrupt {
            throw CredentialVaultError.corruptFile(corrupt)
        }
        guard let entry = raw.file.credentials.last(where: { $0.id == trimmed }) else {
            return nil
        }
        guard entry.isStructurallyComplete else {
            throw CredentialVaultError.corruptFile("凭证 \(trimmed) 缺少 nonce / ciphertext / tag")
        }
        guard let kind = entry.supportedKind else {
            throw CredentialVaultError.unsupportedKind(entry.kind)
        }
        let keyData = try masterKey()
        guard let secret = decrypt(entry: entry, keyData: keyData) else {
            throw CredentialVaultError.decryptionFailed(id: trimmed)
        }
        return StoredCredential(
            id: entry.id,
            name: entry.name,
            kind: kind,
            secret: secret,
            headerName: entry.headerName,
            queryParamName: entry.queryParamName,
            updatedAt: entry.updatedAt ?? Date(timeIntervalSince1970: 0)
        )
    }

    /// 解出所有能解开的凭证（解不开 / 缺字段 / 不支持类型 / 主密钥不可用 → 跳过，不抛错）。
    public func allCredentials() -> [StoredCredential] {
        lock.lock()
        defer { lock.unlock() }
        let raw = readFile()
        guard raw.corrupt == nil, let keyData = try? masterKey() else { return [] }
        var result: [StoredCredential] = []
        for entry in raw.file.credentials where entry.isStructurallyComplete {
            guard let kind = entry.supportedKind,
                  let secret = decrypt(entry: entry, keyData: keyData) else { continue }
            result.append(StoredCredential(
                id: entry.id,
                name: entry.name,
                kind: kind,
                secret: secret,
                headerName: entry.headerName,
                queryParamName: entry.queryParamName,
                updatedAt: entry.updatedAt ?? Date(timeIntervalSince1970: 0)
            ))
        }
        return result
    }

    // MARK: - 写

    /// 新增 / 更新一条凭证（按 id 覆盖）：加密 secret + 原子写盘。
    /// 支持 Basic / Bearer / API Key / OAuth2 / 自定义 HTTP；`kind` 与 `secret` 必须匹配。
    public func save(_ credential: StoredCredential) throws {
        let trimmedID = credential.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { throw CredentialVaultError.invalidCredentialID }
        var normalized = credential
        normalized.id = trimmedID
        guard normalized.secretMatchesKind else {
            throw CredentialVaultError.secretKindMismatch(kind: normalized.kind.rawValue, secret: normalized.secret.kindLabel)
        }

        lock.lock()
        defer { lock.unlock() }
        let keyData = try masterKey()
        let sealed = try encrypt(credential: normalized, keyData: keyData)
        let raw = readFile()
        let corruptData: Data? = raw.corrupt == nil ? nil : (try? Data(contentsOf: fileURL))
        var file = raw.file
        file.schemaVersion = Self.schemaVersion
        let entry = VaultCredentialEntry(
            id: normalized.id,
            name: normalized.name,
            kind: normalized.kind.rawValue,
            headerName: normalized.headerName,
            queryParamName: normalized.queryParamName,
            updatedAt: normalized.updatedAt,
            nonce: sealed.nonce,
            ciphertext: sealed.ciphertext,
            tag: sealed.tag
        )
        // 按 id 覆盖（在原位置替换；同一 id 有多条重复时只留第一条位置上的新条目，其它条目顺序不动）。
        var updated: [VaultCredentialEntry] = []
        var replaced = false
        for item in file.credentials {
            if item.id == normalized.id {
                if !replaced {
                    updated.append(entry)
                    replaced = true
                }
            } else {
                updated.append(item)
            }
        }
        if !replaced { updated.append(entry) }
        file.credentials = updated
        try write(file: file, corruptBackup: corruptData)
    }

    /// 删除一条凭证；返回是否真的删掉了（本来就没有 → false）。
    @discardableResult
    public func delete(id: String) throws -> Bool {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        let raw = readFile()
        if let corrupt = raw.corrupt {
            throw CredentialVaultError.corruptFile(corrupt)
        }
        guard raw.file.credentials.contains(where: { $0.id == trimmed }) else { return false }
        var file = raw.file
        file.credentials.removeAll { $0.id == trimmed }
        try write(file: file, corruptBackup: nil)
        return true
    }

    // MARK: - 加密 / 解密

    private func masterKey() throws -> Data {
        let key: Data
        do {
            key = try keyProvider.masterKey()
        } catch let error as CredentialVaultError {
            throw error
        } catch {
            throw CredentialVaultError.masterKeyUnavailable(describe(error))
        }
        guard key.count == KeychainMasterKeyProvider.keyLength else {
            throw CredentialVaultError.masterKeyUnavailable("主密钥长度不对（应为 32 字节，实际 \(key.count) 字节）")
        }
        return key
    }

    private func encrypt(credential: StoredCredential, keyData: Data) throws -> (nonce: String, ciphertext: String, tag: String) {
        let plaintext: Data
        do {
            plaintext = try JSONCoding.encode(VaultSecretPayload(credential: credential))
        } catch {
            throw CredentialVaultError.writeFailed("加密前编码失败：\(describe(error))")
        }
        let symmetricKey = SymmetricKey(data: keyData)
        let nonce = AES.GCM.Nonce()
        do {
            // id 作为附加认证数据：密文从一条凭证挪到另一条会解不开。
            let box = try AES.GCM.seal(plaintext, using: symmetricKey, nonce: nonce, authenticating: Data(credential.id.utf8))
            return (
                nonce: Data(nonce).base64EncodedString(),
                ciphertext: box.ciphertext.base64EncodedString(),
                tag: box.tag.base64EncodedString()
            )
        } catch {
            throw CredentialVaultError.writeFailed("加密失败：\(describe(error))")
        }
    }

    private func decrypt(entry: VaultCredentialEntry, keyData: Data) -> CredentialSecret? {
        guard keyData.count == KeychainMasterKeyProvider.keyLength,
              let nonceData = Data(base64Encoded: entry.nonce), nonceData.count == 12,
              let ciphertext = Data(base64Encoded: entry.ciphertext),
              let tag = Data(base64Encoded: entry.tag), tag.count == 16,
              let nonce = try? AES.GCM.Nonce(data: nonceData),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag),
              let plaintext = try? AES.GCM.open(box, using: SymmetricKey(data: keyData), authenticating: Data(entry.id.utf8)),
              let payload = try? JSONCoding.decode(VaultSecretPayload.self, from: plaintext) else {
            return nil
        }
        return payload.secret()
    }

    // MARK: - 文件读写

    private struct RawRead {
        var file: CredentialVaultFile
        var warnings: [String]
        var corrupt: String?
        var fileExists: Bool
    }

    /// 读文件（不加密解密）。调用方负责持锁。
    private func readFile() -> RawRead {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return RawRead(file: CredentialVaultFile(), warnings: [], corrupt: nil, fileExists: false)
        }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            let detail = "读不了文件（\(describe(error))）"
            return RawRead(
                file: CredentialVaultFile(),
                warnings: ["凭证仓库文件读不了，已按空仓库处理（\(fileURL.path)）：\(detail)"],
                corrupt: detail,
                fileExists: true
            )
        }
        if data.isEmpty {
            let detail = "文件是空的"
            return RawRead(
                file: CredentialVaultFile(),
                warnings: ["凭证仓库文件无法解析，已按空仓库处理（\(fileURL.path)）：\(detail)"],
                corrupt: detail,
                fileExists: true
            )
        }
        do {
            let file = try JSONCoding.decode(CredentialVaultFile.self, from: data)
            return RawRead(file: file, warnings: [], corrupt: nil, fileExists: true)
        } catch {
            let detail = "不是合法的凭证仓库 JSON（\(describe(error))）"
            return RawRead(
                file: CredentialVaultFile(),
                warnings: ["凭证仓库文件无法解析，已按空仓库处理（\(fileURL.path)）：\(detail)"],
                corrupt: detail,
                fileExists: true
            )
        }
    }

    /// 原子写盘（目录 0700、文件 0600）。文件原本损坏时先把原文件备份成 `credentials.json.bak`。
    private func write(file: CredentialVaultFile, corruptBackup: Data?) throws {
        let fileManager = FileManager.default
        do {
            if !fileManager.fileExists(atPath: directoryURL.path) {
                try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directoryURL.path)
            if let corruptBackup {
                let backupURL = directoryURL.appendingPathComponent("\(Self.fileName).bak")
                if !fileManager.fileExists(atPath: backupURL.path) {
                    try? corruptBackup.write(to: backupURL, options: .atomic)
                    try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
                }
            }
            let data = try JSONCoding.encode(file)
            let tempURL = directoryURL.appendingPathComponent("\(Self.fileName).tmp-\(UUID().uuidString)")
            try data.write(to: tempURL, options: .atomic)
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
            if fileManager.fileExists(atPath: fileURL.path) {
                _ = try fileManager.replaceItemAt(fileURL, withItemAt: tempURL)
            } else {
                try fileManager.moveItem(at: tempURL, to: fileURL)
            }
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            throw CredentialVaultError.writeFailed(describe(error))
        }
    }

    private func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }
}
