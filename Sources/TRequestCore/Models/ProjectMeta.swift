import Foundation

/// `project.json` 的内容。
public struct ProjectMeta: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var id: UUID
    public var name: String

    public init(schemaVersion: Int = ProjectMeta.currentSchemaVersion, id: UUID = UUID(), name: String = "") {
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, id, name
    }

    /// 容忍解码：缺字段给默认值，未知字段忽略。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? ProjectMeta.currentSchemaVersion
        self.id = (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? ""
    }
}
