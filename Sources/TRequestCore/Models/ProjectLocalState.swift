import Foundation

/// 项目本地状态：存在 `.trequest/state.json`，**不进 Git**（`.trequest/` 已在自动生成的 `.gitignore` 里）。
///
/// 只放「这台机器上/这次工作里」的界面与运行时状态，不放任何配置性内容（那些该进项目文件、随 Git 同步）：
/// - `selectedEnvironmentID`：上次选中的环境 id（nil 表示「无环境」）；
/// - `contextVariables`：运行时上下文变量（后置脚本 `context.set` 写入，供下一个请求的脚本 / `{{变量}}` 使用；重启恢复）。
public struct ProjectLocalState: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    /// 上次选中的环境 id；nil 表示「无环境」。
    public var selectedEnvironmentID: UUID?
    /// 运行时上下文变量（跨请求传递；只存本机 `.trequest/state.json`，不进 Git）。
    public var contextVariables: [String: String]

    public init(
        schemaVersion: Int = 1,
        selectedEnvironmentID: UUID? = nil,
        contextVariables: [String: String] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.selectedEnvironmentID = selectedEnvironmentID
        self.contextVariables = contextVariables
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, selectedEnvironmentID, contextVariables
    }

    /// 容忍解码：缺字段、未知字段、字段类型不对（比如手改成了非法 UUID / 非字符串值）一律回退默认值，不崩。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        self.selectedEnvironmentID = (try? container.decodeIfPresent(UUID.self, forKey: .selectedEnvironmentID)) ?? nil
        if let context = try? container.decodeIfPresent([String: String].self, forKey: .contextVariables) {
            self.contextVariables = context
        } else {
            self.contextVariables = [:]
        }
    }
}
