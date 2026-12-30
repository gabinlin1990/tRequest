import Foundation

/// 批量运行（Collection Runner）面板上次的配置草稿：存在 `.trequest/state.json`（**不进 Git**）。
///
/// 只管「这台机器上上次怎么配的」：集合 / 勾选的请求 / 环境 / 并发 / 首错即停。
/// 报告与数据源不存（报告只在会话内存；数据源文件每次重新选）。
public struct RunnerDraftState: Codable, Equatable, Sendable {
    /// 上次选中的集合 id（nil = 未选）。
    public var collectionID: UUID?
    /// 上次勾选的请求 id（按 id 排序后存，读回时过滤掉已不存在的请求）。
    public var requestIDs: [UUID]
    /// 上次运行用的环境 id（nil = 无环境）。
    public var environmentID: UUID?
    /// 并发数（1...32，越界回退 / 夹紧）。
    public var concurrency: Int
    /// 某一项失败后不再开始新项。
    public var stopOnFirstFailure: Bool

    public init(
        collectionID: UUID? = nil,
        requestIDs: [UUID] = [],
        environmentID: UUID? = nil,
        concurrency: Int = RunnerConfiguration.defaultConcurrency,
        stopOnFirstFailure: Bool = false
    ) {
        self.collectionID = collectionID
        self.requestIDs = requestIDs
        self.environmentID = environmentID
        self.concurrency = Self.clampedConcurrency(concurrency)
        self.stopOnFirstFailure = stopOnFirstFailure
    }

    /// 并发数夹在 `1...RunnerConfiguration.maximumConcurrency`（坏值回退默认并发）。
    public static func clampedConcurrency(_ raw: Int) -> Int {
        guard raw >= 1, raw <= RunnerConfiguration.maximumConcurrency else {
            return RunnerConfiguration.defaultConcurrency
        }
        return raw
    }

    enum CodingKeys: String, CodingKey {
        case collectionID, requestIDs, environmentID, concurrency, stopOnFirstFailure
    }

    /// 容忍解码：缺字段 / 类型不对逐项回退默认值（不崩、不抛错）。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.collectionID = (try? container.decodeIfPresent(UUID.self, forKey: .collectionID)) ?? nil
        self.requestIDs = (try? container.decodeIfPresent([UUID].self, forKey: .requestIDs)) ?? []
        self.environmentID = (try? container.decodeIfPresent(UUID.self, forKey: .environmentID)) ?? nil
        let rawConcurrency = (try? container.decodeIfPresent(Int.self, forKey: .concurrency)) ?? RunnerConfiguration.defaultConcurrency
        self.concurrency = Self.clampedConcurrency(rawConcurrency)
        self.stopOnFirstFailure = (try? container.decodeIfPresent(Bool.self, forKey: .stopOnFirstFailure)) ?? false
    }
}

/// 项目本地状态：存在 `.trequest/state.json`，**不进 Git**（`.trequest/` 已在自动生成的 `.gitignore` 里）。
///
/// 只放「这台机器上/这次工作里」的界面与运行时状态，不放任何配置性内容（那些该进项目文件、随 Git 同步）：
/// - `selectedEnvironmentID`：上次选中的环境 id（nil 表示「无环境」）；
/// - `contextVariables`：运行时上下文变量（后置脚本 `context.set` 写入，供下一个请求的脚本 / `{{变量}}` 使用；重启恢复）；
/// - `runnerDraft`：批量运行面板上次的配置草稿（没打开过面板就没有这个键）。
public struct ProjectLocalState: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    /// 上次选中的环境 id；nil 表示「无环境」。
    public var selectedEnvironmentID: UUID?
    /// 运行时上下文变量（跨请求传递；只存本机 `.trequest/state.json`，不进 Git）。
    public var contextVariables: [String: String]
    /// 批量运行面板配置草稿（nil = 没保存过；旧版本 state.json 没这个键 → nil）。
    public var runnerDraft: RunnerDraftState?

    public init(
        schemaVersion: Int = 1,
        selectedEnvironmentID: UUID? = nil,
        contextVariables: [String: String] = [:],
        runnerDraft: RunnerDraftState? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.selectedEnvironmentID = selectedEnvironmentID
        self.contextVariables = contextVariables
        self.runnerDraft = runnerDraft
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, selectedEnvironmentID, contextVariables, runnerDraft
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
        self.runnerDraft = (try? container.decodeIfPresent(RunnerDraftState.self, forKey: .runnerDraft)) ?? nil
    }
}
