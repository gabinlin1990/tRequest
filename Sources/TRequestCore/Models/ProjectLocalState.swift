import Foundation

/// 项目本地状态：存在 `.trequest/state.json`，**不进 Git**（`.trequest/` 已在自动生成的 `.gitignore` 里）。
///
/// 只放「这台机器上/这次工作里」的界面状态，不放任何配置性内容（那些该进项目文件、随 Git 同步）。
public struct ProjectLocalState: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    /// 上次选中的环境 id；nil 表示「无环境」。
    public var selectedEnvironmentID: UUID?

    public init(schemaVersion: Int = 1, selectedEnvironmentID: UUID? = nil) {
        self.schemaVersion = schemaVersion
        self.selectedEnvironmentID = selectedEnvironmentID
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, selectedEnvironmentID
    }

    /// 容忍解码：缺字段、未知字段、字段类型不对（比如手改成了非法 UUID）一律回退默认值，不崩。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        self.selectedEnvironmentID = (try? container.decodeIfPresent(UUID.self, forKey: .selectedEnvironmentID)) ?? nil
    }
}
