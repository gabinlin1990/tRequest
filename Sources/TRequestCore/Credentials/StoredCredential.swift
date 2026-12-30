import Foundation

/// API Key 注入位置：请求头（默认）或 URL query 参数。
public enum CredentialAPIKeyLocation: String, Codable, Hashable, Sendable, CaseIterable {
    case header
    case query

    public var displayName: String {
        switch self {
        case .header: return "请求头"
        case .query: return "Query 参数"
        }
    }
}

/// 凭证的敏感部分（明文只存在内存里；落盘前由 `CredentialVault` 用 AES-256-GCM 加密）。
public enum CredentialSecret: Equatable, Hashable, Sendable {
    /// Basic Auth：用户名 + 密码。
    case basic(username: String, password: String)
    /// Bearer Token。
    case bearer(token: String)
    /// API Key（注入位置由 `StoredCredential.headerName` / `queryParamName` 决定）。
    case apiKey(key: String)

    /// 错误文案用的类型标签。
    public var kindLabel: String {
        switch self {
        case .basic: return "basic"
        case .bearer: return "bearer"
        case .apiKey: return "apiKey"
        }
    }
}

extension CredentialSecret: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, username, password, token, key
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = ((try? container.decodeIfPresent(String.self, forKey: .kind)) ?? "bearer").lowercased()
        switch kind {
        case "basic":
            self = .basic(
                username: (try? container.decodeIfPresent(String.self, forKey: .username)) ?? "",
                password: (try? container.decodeIfPresent(String.self, forKey: .password)) ?? ""
            )
        case "apikey", "api_key", "api-key":
            self = .apiKey(key: (try? container.decodeIfPresent(String.self, forKey: .key)) ?? "")
        default:
            self = .bearer(token: (try? container.decodeIfPresent(String.self, forKey: .token)) ?? "")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .basic(let username, let password):
            try container.encode("basic", forKey: .kind)
            try container.encode(username, forKey: .username)
            try container.encode(password, forKey: .password)
        case .bearer(let token):
            try container.encode("bearer", forKey: .kind)
            try container.encode(token, forKey: .token)
        case .apiKey(let key):
            try container.encode("apiKey", forKey: .kind)
            try container.encode(key, forKey: .key)
        }
    }
}

/// 一条完整凭证（含明文 secret，只在内存里用）。
///
/// 落盘分两处：
/// - 真值（`secret`）加密后进用户级 vault（`~/Library/Application Support/tRequest/vault/credentials.json`）；
/// - 元数据（`ref`）写进项目 `credentials/refs.json`（无明文，随 Git 走）。
/// 两边的 ID 是同一个字符串（`id`）。
public struct StoredCredential: Codable, Identifiable, Hashable, Sendable {
    /// 凭证 ID（= 项目里 `CredentialRef.id` = `APIAuthRef.credentialRef(id)` = `{{cred:<id>}}`）。
    public var id: String
    public var name: String
    public var kind: CredentialKind
    public var secret: CredentialSecret
    /// API Key：注入到哪个请求头（与 `queryParamName` 二选一；都为空用默认 `X-API-Key`）。
    public var headerName: String?
    /// API Key：注入到哪个 query 参数（非空时优先于 `headerName`）。
    public var queryParamName: String?
    /// 上次保存时间（界面显示「上次更新」用）。
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String = "",
        kind: CredentialKind = .bearer,
        secret: CredentialSecret = .bearer(token: ""),
        headerName: String? = nil,
        queryParamName: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.secret = secret
        self.headerName = headerName
        self.queryParamName = queryParamName
        self.updatedAt = updatedAt
    }

    /// 只含元数据的摘要（列表 / 引用展示用；绝不含 secret）。
    public var summary: CredentialSummary {
        CredentialSummary(
            id: id,
            name: name,
            kind: kind,
            headerName: headerName,
            queryParamName: queryParamName,
            updatedAt: updatedAt
        )
    }

    /// 写进项目 `credentials/refs.json` 的引用：只有 ID / 类型 / 名字 / 注入位置，**绝不含明文**。
    public var ref: CredentialRef {
        CredentialRef(
            id: id,
            name: name,
            kind: kind,
            headerName: headerName,
            queryParamName: queryParamName
        )
    }

    /// `{{cred:<id>}}` 占位符解析出来的文本值：
    /// - Bearer → token；
    /// - API Key → key；
    /// - Basic → `base64(username:password)`（所以写 `Authorization: Basic {{cred:<id>}}` 正好可用）。
    public var secretValue: String {
        switch secret {
        case .basic(let username, let password):
            return Data("\(username):\(password)".utf8).base64EncodedString()
        case .bearer(let token):
            return token
        case .apiKey(let key):
            return key
        }
    }

    /// secret 的内容是否与 `kind` 一致（basic 配 basic、bearer 配 bearer、apiKey 配 apiKey）。
    public var secretMatchesKind: Bool {
        switch (kind, secret) {
        case (.basic, .basic), (.bearer, .bearer), (.apiKey, .apiKey):
            return true
        default:
            return false
        }
    }

    /// API Key 的注入位置：`queryParamName` 非空 → query，否则 header。
    public var apiKeyLocation: CredentialAPIKeyLocation {
        Self.trimmedNonEmpty(queryParamName) != nil ? .query : .header
    }

    /// API Key 注入到的请求头名（空 / 没填用默认 `X-API-Key`）。
    public var resolvedAPIKeyHeaderName: String {
        Self.trimmedNonEmpty(headerName) ?? AuthInjector.defaultAPIKeyHeaderName
    }

    /// API Key 注入到的 query 参数名（不是 query 位置时为 nil）。
    public var resolvedAPIKeyQueryName: String? {
        Self.trimmedNonEmpty(queryParamName)
    }

    static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// 凭证元数据摘要（不含 secret；列表 / 界面上用）。
public struct CredentialSummary: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var kind: CredentialKind
    public var headerName: String?
    public var queryParamName: String?
    public var updatedAt: Date?

    public init(
        id: String,
        name: String = "",
        kind: CredentialKind = .bearer,
        headerName: String? = nil,
        queryParamName: String? = nil,
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.headerName = headerName
        self.queryParamName = queryParamName
        self.updatedAt = updatedAt
    }
}

/// 按 id 取凭证真值的只读来源（`CredentialVault` 实现；单测用 `CredentialTable`）。
public protocol CredentialProviding: Sendable {
    /// 按 id 取凭证；不存在 / 解不开返回 nil（不抛错、不崩）。
    func credential(id: String) -> StoredCredential?
}

/// 固定凭证表（测试 / 内存注入用）。
public struct CredentialTable: CredentialProviding, Sendable {
    private let storage: [String: StoredCredential]

    public init(_ credentials: [StoredCredential] = []) {
        var table: [String: StoredCredential] = [:]
        for credential in credentials {
            table[credential.id] = credential
        }
        self.storage = table
    }

    public func credential(id: String) -> StoredCredential? {
        storage[id]
    }
}
