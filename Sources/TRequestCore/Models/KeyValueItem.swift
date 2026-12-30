import Foundation

/// 键值条目：用于 query 参数、请求头、环境变量。
public struct KeyValueItem: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var key: String
    public var value: String
    public var enabled: Bool

    public init(id: UUID = UUID(), key: String = "", value: String = "", enabled: Bool = true) {
        self.id = id
        self.key = key
        self.value = value
        self.enabled = enabled
    }

    enum CodingKeys: String, CodingKey {
        case id, key, value, enabled
    }

    /// 容忍解码：缺字段用默认值，未知字段忽略。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.key = (try? container.decodeIfPresent(String.self, forKey: .key)) ?? ""
        self.value = (try? container.decodeIfPresent(String.self, forKey: .value)) ?? ""
        self.enabled = (try? container.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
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
