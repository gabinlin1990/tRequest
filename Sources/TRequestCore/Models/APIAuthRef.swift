import Foundation

/// 请求鉴权引用。项目文件里只出现凭证引用 ID，永远不出现明文凭证。
public enum APIAuthRef: Codable, Hashable, Sendable {
    case none
    /// 引用用户级 vault 里的凭证（ID 形如 `cred-xxx`）。
    case credentialRef(String)

    public var credentialID: String? {
        switch self {
        case .none: return nil
        case .credentialRef(let id): return id
        }
    }

    public var isNone: Bool { credentialID == nil }

    enum CodingKeys: String, CodingKey {
        case type, id
    }

    public init(from decoder: Decoder) throws {
        // 容忍：`"auth": "cred-x"` / `"auth": null` / 缺字段。
        if let single = try? decoder.singleValueContainer(), let raw = try? single.decode(String.self) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            self = trimmed.isEmpty ? .none : .credentialRef(trimmed)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = ((try? container.decodeIfPresent(String.self, forKey: .type)) ?? "none").lowercased()
        switch type {
        case "credentialref", "credential", "cred":
            let id = (try? container.decodeIfPresent(String.self, forKey: .id)) ?? ""
            self = id.isEmpty ? .none : .credentialRef(id)
        default:
            self = .none
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .none:
            try container.encode("none", forKey: .type)
        case .credentialRef(let id):
            try container.encode("credentialRef", forKey: .type)
            try container.encode(id, forKey: .id)
        }
    }
}
