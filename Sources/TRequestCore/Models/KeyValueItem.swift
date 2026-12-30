import Foundation

/// 键值条目：用于 query 参数、请求头、环境变量、集合 / 分组 / 请求级变量。
public struct KeyValueItem: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var key: String
    public var value: String
    public var enabled: Bool
    /// 是否为 secret 变量（默认 false）。
    ///
    /// 只有变量条目（环境变量 / 集合、分组、请求级 `variables`）用到 `isSecret`：
    /// - 值为 true 时，它的**真值不进仓库文件**——项目 JSON 里 value 写空串，真值放在本机
    ///   `.trequest/secrets.json`（0600，不进 Git；读写在 `ProjectStore` / `ProjectSecrets`），
    ///   载入时按条目 `id` 合并回内存（运行期 `{{key}}` 解析到真值）；
    /// - 为 false 时**编码不写这个键**，旧项目 JSON 字节不变。
    public var isSecret: Bool

    public init(id: UUID = UUID(), key: String = "", value: String = "", enabled: Bool = true, isSecret: Bool = false) {
        self.id = id
        self.key = key
        self.value = value
        self.enabled = enabled
        self.isSecret = isSecret
    }

    enum CodingKeys: String, CodingKey {
        case id, key, value, enabled, isSecret
    }

    /// 容忍解码：缺字段用默认值，未知字段忽略（`isSecret` 缺字段回退 false）。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.key = (try? container.decodeIfPresent(String.self, forKey: .key)) ?? ""
        self.value = (try? container.decodeIfPresent(String.self, forKey: .value)) ?? ""
        self.enabled = (try? container.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        self.isSecret = (try? container.decodeIfPresent(Bool.self, forKey: .isSecret)) ?? false
    }

    /// 只有 `isSecret == true` 才写这个键：普通条目（绝大多数）与旧版 JSON 字节保持一致。
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(key, forKey: .key)
        try container.encode(value, forKey: .value)
        try container.encode(enabled, forKey: .enabled)
        if isSecret {
            try container.encode(true, forKey: .isSecret)
        }
    }

    /// 已启用且**原始** key 非空才参与发送。
    ///
    /// 只看请求里写的 key 本身（不去解析 `{{变量}}`）：key 全是占位符（如 `{{headerName}}`）时这里算可用，
    /// 但解析后变成空串的条目由 `RequestPreparer` 在解析之后再丢掉——不发空名请求头 / 空名 query 参数，
    /// `BodyEncoder.formURLEncodedString` 也跳过解析后 key 为空的行（不报错、不产生 `=value`）。
    public var isUsable: Bool {
        enabled && !key.trimmingCharacters(in: .whitespaces).isEmpty
    }
}
