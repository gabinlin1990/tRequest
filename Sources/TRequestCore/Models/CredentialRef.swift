import Foundation

/// 凭证类型。
public enum CredentialKind: String, Codable, Hashable, Sendable, CaseIterable {
    case basic
    case apiKey
    case bearer
    case oauth2
    case customHTTP

    public var displayName: String {
        switch self {
        case .basic: return "Basic Auth"
        case .apiKey: return "API Key"
        case .bearer: return "Bearer Token"
        case .oauth2: return "OAuth2"
        case .customHTTP: return "自定义 HTTP"
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = ((try? container.decode(String.self)) ?? "bearer").lowercased()
        switch raw {
        case "basic": self = .basic
        case "apikey", "api_key", "api-key": self = .apiKey
        case "bearer": self = .bearer
        case "oauth2", "oauth": self = .oauth2
        case "customhttp", "custom_http", "custom-http", "custom": self = .customHTTP
        default: self = .bearer
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// 凭证引用：只描述「怎么取」凭证，**绝不含明文**。
/// 明文永远存在用户级加密 vault（M2 实现），项目目录里只有这个引用结构。
public struct CredentialRef: Codable, Identifiable, Hashable, Sendable {
    /// 引用 ID，请求/环境里用 `{{cred:<id>}}` 或 `APIAuthRef.credentialRef(id)` 引用。
    public var id: String
    public var name: String
    public var kind: CredentialKind
    /// API Key / Bearer 注入到哪个请求头（不填用各类型的默认头）。
    public var headerName: String?
    /// API Key 注入到哪个 query 参数（与 headerName 二选一）。
    public var queryParamName: String?
    /// 自定义 HTTP 凭证提供者 / OAuth2 token 端点。
    public var endpoint: String?
    /// 从提供者响应里取 token 的 JSONPath。
    public var jsonPath: String?
    /// 从提供者响应里取过期时间的 JSONPath。
    public var expiryJSONPath: String?
    /// 给用户看的备注。
    public var note: String?

    public init(
        id: String = UUID().uuidString,
        name: String = "",
        kind: CredentialKind = .bearer,
        headerName: String? = nil,
        queryParamName: String? = nil,
        endpoint: String? = nil,
        jsonPath: String? = nil,
        expiryJSONPath: String? = nil,
        note: String? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.headerName = headerName
        self.queryParamName = queryParamName
        self.endpoint = endpoint
        self.jsonPath = jsonPath
        self.expiryJSONPath = expiryJSONPath
        self.note = note
    }

    enum CodingKeys: String, CodingKey {
        case id, name, kind, headerName, queryParamName, endpoint, jsonPath, expiryJSONPath, note
    }

    /// 容忍解码：缺字段给默认值，未知字段忽略。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? container.decodeIfPresent(String.self, forKey: .id)) ?? UUID().uuidString
        self.name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? ""
        self.kind = (try? container.decodeIfPresent(CredentialKind.self, forKey: .kind)) ?? .bearer
        self.headerName = try? container.decodeIfPresent(String.self, forKey: .headerName)
        self.queryParamName = try? container.decodeIfPresent(String.self, forKey: .queryParamName)
        self.endpoint = try? container.decodeIfPresent(String.self, forKey: .endpoint)
        self.jsonPath = try? container.decodeIfPresent(String.self, forKey: .jsonPath)
        self.expiryJSONPath = try? container.decodeIfPresent(String.self, forKey: .expiryJSONPath)
        self.note = try? container.decodeIfPresent(String.self, forKey: .note)
    }
}

/// `credentials/refs.json` 的文件结构。
public struct CredentialRefsFile: Codable, Hashable, Sendable {
    public var schemaVersion: Int
    public var refs: [CredentialRef]

    public init(schemaVersion: Int = 1, refs: [CredentialRef] = []) {
        self.schemaVersion = schemaVersion
        self.refs = refs
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, refs
    }

    /// 容忍解码：`refs` 缺失当空数组；也接受文件本身是数组的写法。
    public init(from decoder: Decoder) throws {
        if let array = try? decoder.singleValueContainer().decode([CredentialRef].self) {
            self.schemaVersion = 1
            self.refs = array
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        self.refs = (try? container.decodeIfPresent([CredentialRef].self, forKey: .refs)) ?? []
    }
}
