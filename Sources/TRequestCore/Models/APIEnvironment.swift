import Foundation

/// 环境：一组变量的命名集合。变量值可以是 `{{cred:xxx}}` 引用（不落明文）。
public struct APIEnvironment: Codable, Identifiable, Hashable, Sendable {
    public var schemaVersion: Int
    public var id: UUID
    public var name: String
    public var variables: [KeyValueItem]

    public init(
        schemaVersion: Int = 1,
        id: UUID = UUID(),
        name: String = "New Environment",
        variables: [KeyValueItem] = []
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
        self.variables = variables
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, id, name, variables
    }

    /// 容忍解码：缺字段给默认值，未知字段忽略。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        self.id = (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? "New Environment"
        self.variables = (try? container.decodeIfPresent([KeyValueItem].self, forKey: .variables)) ?? []
    }

    /// 解析变量上下文：只看启用的、key 非空的条目。
    public var variableContext: [String: String] {
        var context: [String: String] = [:]
        for item in variables where item.isUsable {
            context[item.key.trimmingCharacters(in: .whitespaces)] = item.value
        }
        return context
    }
}
