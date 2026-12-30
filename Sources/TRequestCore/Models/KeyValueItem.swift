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

    /// 已启用且 key 非空才参与发送。
    public var isUsable: Bool {
        enabled && !key.trimmingCharacters(in: .whitespaces).isEmpty
    }
}
