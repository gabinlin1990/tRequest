import Foundation

// MARK: - 输入：要运行的请求

/// 批量运行器里的一个「运行项」：一条请求 + 报告里显示的名字。
///
/// `id` 直接用 `APIRequest.id`（同一个请求在规则里只出现一次）；集合树展平时把
/// 分组路径拼进 `name`（`分组 / 子分组 / 请求名`），方便报告里一眼看出出处。
public struct RunnerRequest: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let name: String
    public let request: APIRequest

    public init(_ request: APIRequest, name: String? = nil) {
        self.request = request
        self.id = request.id
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = trimmed.isEmpty ? request.name : trimmed
    }

    /// 把集合树（深度优先）展平成运行项列表；分组路径并入名字。
    public static func flatten(_ group: CollectionGroup) -> [RunnerRequest] {
        group.flattenedRequests().map { entry in
            let path = entry.path.joined(separator: " / ")
            let name = path.isEmpty ? entry.request.name : "\(path) / \(entry.request.name)"
            return RunnerRequest(entry.request, name: name)
        }
    }
}

// MARK: - 表格单元格阈值配色

/// 报告表格单元格的严重级别（绿 / 黄 / 红）。
public enum RunnerCellSeverity: String, Codable, CaseIterable, Sendable {
    case normal
    case warning
    case critical

    public var rank: Int {
        switch self {
        case .normal: return 0
        case .warning: return 1
        case .critical: return 2
        }
    }

    /// 取两个级别里更严重的那个。
    public static func worst(_ lhs: RunnerCellSeverity, _ rhs: RunnerCellSeverity) -> RunnerCellSeverity {
        lhs.rank >= rhs.rank ? lhs : rhs
    }
}

/// 阈值配色规则（PRD §6：响应时间超过阈值标红/黄、状态码 >= 400 红）。
///
/// - 耗时：`>= durationCriticalMs` 红；`>= durationWarningMs` 黄；否则绿。
///   （正好等于阈值算更严重的那一档。）
/// - 状态码：`>= statusCriticalAt`（默认 400）红；`>= statusWarningAt`（默认 300）或 `< 200` 黄；2xx 绿。
/// - 非法输入归一：`durationWarningMs > durationCriticalMs` 时交换；`statusCriticalAt < statusWarningAt` 时拉平到 warning。
public struct RunnerThresholds: Codable, Equatable, Sendable {
    public static let `default` = RunnerThresholds()

    public var durationWarningMs: Double
    public var durationCriticalMs: Double
    public var statusWarningAt: Int
    public var statusCriticalAt: Int

    public init(
        durationWarningMs: Double = 1000,
        durationCriticalMs: Double = 3000,
        statusWarningAt: Int = 300,
        statusCriticalAt: Int = 400
    ) {
        let warningDuration = durationWarningMs.isFinite ? max(0, durationWarningMs) : 0
        let criticalDuration = durationCriticalMs.isFinite ? max(0, durationCriticalMs) : 0
        if warningDuration > criticalDuration {
            self.durationWarningMs = criticalDuration
            self.durationCriticalMs = warningDuration
        } else {
            self.durationWarningMs = warningDuration
            self.durationCriticalMs = criticalDuration
        }
        let warningStatus = max(0, statusWarningAt)
        self.statusWarningAt = warningStatus
        self.statusCriticalAt = max(warningStatus, statusCriticalAt)
    }

    enum CodingKeys: String, CodingKey {
        case durationWarningMs, durationCriticalMs, statusWarningAt, statusCriticalAt
    }

    /// 容忍解码：缺字段 / 类型不对回退默认值。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = RunnerThresholds()
        let warning = (try? container.decodeIfPresent(Double.self, forKey: .durationWarningMs)) ?? defaults.durationWarningMs
        let critical = (try? container.decodeIfPresent(Double.self, forKey: .durationCriticalMs)) ?? defaults.durationCriticalMs
        let statusWarning = (try? container.decodeIfPresent(Int.self, forKey: .statusWarningAt)) ?? defaults.statusWarningAt
        let statusCritical = (try? container.decodeIfPresent(Int.self, forKey: .statusCriticalAt)) ?? defaults.statusCriticalAt
        self.init(durationWarningMs: warning, durationCriticalMs: critical, statusWarningAt: statusWarning, statusCriticalAt: statusCritical)
    }

    public func severity(forDurationMs durationMs: Double) -> RunnerCellSeverity {
        if durationMs >= durationCriticalMs { return .critical }
        if durationMs >= durationWarningMs { return .warning }
        return .normal
    }

    public func severity(forStatusCode statusCode: Int) -> RunnerCellSeverity {
        if statusCode >= statusCriticalAt { return .critical }
        if statusCode >= statusWarningAt || statusCode < 200 { return .warning }
        return .normal
    }

    /// 行级汇总级别：失败（任何原因，含超时 / 网络 / 脚本 / 断言）→ 红；跳过 / 取消 → 绿；
    /// 成功 → 取状态码与耗时两个单元格里更严重的那个（2xx 且不慢为绿，3xx 或慢为黄 / 红）。
    /// 单元格级的判定用 `severity(forStatusCode:)` / `severity(forDurationMs:)`。
    public func severity(forItem item: RunnerItemResult) -> RunnerCellSeverity {
        switch item.status {
        case .skipped, .cancelled:
            return .normal
        case .failed:
            return .critical
        case .passed:
            var level = RunnerCellSeverity.normal
            if let statusCode = item.statusCode {
                level = RunnerCellSeverity.worst(level, severity(forStatusCode: statusCode))
            }
            if let durationMs = item.durationMs {
                level = RunnerCellSeverity.worst(level, severity(forDurationMs: durationMs))
            }
            return level
        }
    }
}

// MARK: - 配置

/// 批量运行配置。
///
/// 默认：并发 4（上限 32）、单请求超时 60s、执行脚本与断言、不因首个失败停下、
/// 无断言时 2xx/3xx 算成功、断言消息截断 500 字符、最慢榜 5 条。
public struct RunnerConfiguration: Codable, Equatable, Sendable {
    public static let defaultConcurrency = 4
    public static let maximumConcurrency = 32
    public static let minimumMessageLimit = 16

    /// 并发数（同时在途的请求数上限）。实际生效值见 `effectiveConcurrency`（夹在 1...32）。
    public var concurrency: Int
    /// 单请求超时（秒），交给 `HTTPClient.send(_:timeout:)`。请求自己的 `timeoutOverride`（>0 且有限）优先。
    public var perRequestTimeout: TimeInterval
    /// 是否执行前置 / 后置脚本（false = 运行前把请求副本里的脚本清空）。
    public var executeScripts: Bool
    /// 是否执行声明式断言（false = 运行前把请求副本里的断言规则清空）。
    public var executeAssertions: Bool
    /// 某一项失败后不再开始新的项（在途的照常跑完；没开始的记为 skipped）。
    public var stopOnFirstFailure: Bool
    /// 运行级 override 变量（优先级高于环境变量与初始 context；数据行同名覆盖它）。
    public var overrides: [String: String]
    /// 脚本限额（超时 / 响应体前缀上限等）；响应体只按前缀读取，不整块进内存。
    public var scriptLimits: ScriptLimits
    /// 没有断言时，状态码在 `successStatusMin...successStatusMax` 内算成功（默认 200...399）。
    public var successStatusMin: Int
    public var successStatusMax: Int
    /// 断言结果里每条消息 / actual / expected 的字符上限（超出截断并以「…」结尾）。
    public var maxAssertionMessageLength: Int
    /// 失败说明文本的字符上限。
    public var maxErrorMessageLength: Int
    /// 统计里「最慢 N 项」的 N。
    public var slowestItemLimit: Int
    /// 表格单元格阈值配色规则。
    public var thresholds: RunnerThresholds

    public init(
        concurrency: Int = RunnerConfiguration.defaultConcurrency,
        perRequestTimeout: TimeInterval = 60,
        executeScripts: Bool = true,
        executeAssertions: Bool = true,
        stopOnFirstFailure: Bool = false,
        overrides: [String: String] = [:],
        scriptLimits: ScriptLimits = .default,
        successStatusMin: Int = 200,
        successStatusMax: Int = 399,
        maxAssertionMessageLength: Int = 500,
        maxErrorMessageLength: Int = 500,
        slowestItemLimit: Int = 5,
        thresholds: RunnerThresholds = .default
    ) {
        self.concurrency = concurrency
        self.perRequestTimeout = perRequestTimeout
        self.executeScripts = executeScripts
        self.executeAssertions = executeAssertions
        self.stopOnFirstFailure = stopOnFirstFailure
        self.overrides = overrides
        self.scriptLimits = scriptLimits
        let minStatus = min(successStatusMin, successStatusMax)
        let maxStatus = max(successStatusMin, successStatusMax)
        self.successStatusMin = minStatus
        self.successStatusMax = maxStatus
        self.maxAssertionMessageLength = max(RunnerConfiguration.minimumMessageLimit, maxAssertionMessageLength)
        self.maxErrorMessageLength = max(RunnerConfiguration.minimumMessageLimit, maxErrorMessageLength)
        self.slowestItemLimit = max(0, slowestItemLimit)
        self.thresholds = thresholds
    }

    /// 实际生效的并发数（1...32）。
    public var effectiveConcurrency: Int {
        min(max(concurrency, 1), RunnerConfiguration.maximumConcurrency)
    }

    enum CodingKeys: String, CodingKey {
        case concurrency, perRequestTimeout, executeScripts, executeAssertions, stopOnFirstFailure
        case overrides, scriptLimits, successStatusMin, successStatusMax
        case maxAssertionMessageLength, maxErrorMessageLength, slowestItemLimit, thresholds
    }

    /// 容忍解码：缺字段 / 类型不对回退默认值。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = RunnerConfiguration()
        let concurrency = (try? container.decodeIfPresent(Int.self, forKey: .concurrency)) ?? defaults.concurrency
        let timeout = (try? container.decodeIfPresent(TimeInterval.self, forKey: .perRequestTimeout)) ?? defaults.perRequestTimeout
        let executeScripts = (try? container.decodeIfPresent(Bool.self, forKey: .executeScripts)) ?? defaults.executeScripts
        let executeAssertions = (try? container.decodeIfPresent(Bool.self, forKey: .executeAssertions)) ?? defaults.executeAssertions
        let stopOnFirstFailure = (try? container.decodeIfPresent(Bool.self, forKey: .stopOnFirstFailure)) ?? defaults.stopOnFirstFailure
        let overrides = (try? container.decodeIfPresent([String: String].self, forKey: .overrides)) ?? defaults.overrides
        let scriptLimits = (try? container.decodeIfPresent(ScriptLimits.self, forKey: .scriptLimits)) ?? defaults.scriptLimits
        let successMin = (try? container.decodeIfPresent(Int.self, forKey: .successStatusMin)) ?? defaults.successStatusMin
        let successMax = (try? container.decodeIfPresent(Int.self, forKey: .successStatusMax)) ?? defaults.successStatusMax
        let assertionLimit = (try? container.decodeIfPresent(Int.self, forKey: .maxAssertionMessageLength)) ?? defaults.maxAssertionMessageLength
        let errorLimit = (try? container.decodeIfPresent(Int.self, forKey: .maxErrorMessageLength)) ?? defaults.maxErrorMessageLength
        let slowestLimit = (try? container.decodeIfPresent(Int.self, forKey: .slowestItemLimit)) ?? defaults.slowestItemLimit
        let thresholds = (try? container.decodeIfPresent(RunnerThresholds.self, forKey: .thresholds)) ?? defaults.thresholds
        self.init(
            concurrency: concurrency,
            perRequestTimeout: timeout,
            executeScripts: executeScripts,
            executeAssertions: executeAssertions,
            stopOnFirstFailure: stopOnFirstFailure,
            overrides: overrides,
            scriptLimits: scriptLimits,
            successStatusMin: successMin,
            successStatusMax: successMax,
            maxAssertionMessageLength: assertionLimit,
            maxErrorMessageLength: errorLimit,
            slowestItemLimit: slowestLimit,
            thresholds: thresholds
        )
    }
}

// MARK: - 单条结果

/// 一项的最终状态。
public enum RunnerItemStatus: String, Codable, Equatable, Sendable {
    /// 成功：没有网络 / 脚本错误，断言全过；没断言时状态码在成功范围内。
    case passed
    /// 失败：见 `errorCategory`。
    case failed
    /// 跳过：SSE 请求 / stopOnFirstFailure 后没开始的项（不发请求）。
    case skipped
    /// 取消：运行被取消时在途中止的、以及还没开始的项。
    case cancelled
}

/// 失败原因分类（只给 `failed` 的项用）。
public enum RunnerErrorCategory: String, Codable, Equatable, CaseIterable, Sendable {
    /// 请求准备失败（URL 非法、请求体编码失败等）。
    case preparation
    /// 前置脚本中止 / 后置脚本出错。
    case script
    /// 断言未通过（声明式断言或脚本 `assert.*`）。
    case assertion
    /// 没有断言时状态码不在成功范围。
    case status
    /// 请求超时。
    case timeout
    /// 其它网络 / 传输错误。
    case network
}

/// 一项（一条请求 × 一次数据行）的结果。
///
/// **不存响应体**：只记状态码、字节数、耗时、断言摘要、错误摘要。响应落盘文件随
/// `HTTPResponse` / `ResponseBody` 释放（必要时 `execute` 结束前就已删除）。
public struct RunnerItemResult: Codable, Equatable, Sendable {
    /// 报告里的固定位置（数据行优先，再请求顺序）：`iterationIndex * requests.count + requestIndex`。
    public let index: Int
    /// 第几次迭代（无数据源时恒为 0；数据驱动时是数据行下标，0-based）。
    public let iterationIndex: Int
    public let requestID: UUID
    public let requestName: String
    public let method: HTTPMethod
    /// 最终 URL（解析变量 / 合并 query 后；敏感参数按 `HistoryRedaction.maskURL` 脱敏）；
    /// 准备失败 / 跳过 / 取消时是模板 URL。
    public let url: String
    public let statusCode: Int?
    /// HTTP 耗时（毫秒，来自 `HTTPResponse.durationMs`）；没有响应时为 nil。
    public let durationMs: Double?
    /// 响应体字节数（不存内容）。
    public let responseByteCount: Int?
    public let status: RunnerItemStatus
    public let errorCategory: RunnerErrorCategory?
    public let errorMessage: String?
    public let skipReason: String?
    /// 断言结果（消息等已按配置截断）。
    public let assertions: [AssertionOutcome]
    /// 这一步里脚本对 context 的变更（按发生顺序；每项独立，不共享 context）。
    public let contextMutations: [ScriptVariableMutation]

    public init(
        index: Int,
        iterationIndex: Int,
        requestID: UUID,
        requestName: String,
        method: HTTPMethod,
        url: String,
        statusCode: Int? = nil,
        durationMs: Double? = nil,
        responseByteCount: Int? = nil,
        status: RunnerItemStatus,
        errorCategory: RunnerErrorCategory? = nil,
        errorMessage: String? = nil,
        skipReason: String? = nil,
        assertions: [AssertionOutcome] = [],
        contextMutations: [ScriptVariableMutation] = []
    ) {
        self.index = index
        self.iterationIndex = iterationIndex
        self.requestID = requestID
        self.requestName = requestName
        self.method = method
        self.url = url
        self.statusCode = statusCode
        self.durationMs = durationMs
        self.responseByteCount = responseByteCount
        self.status = status
        self.errorCategory = errorCategory
        self.errorMessage = errorMessage
        self.skipReason = skipReason
        self.assertions = assertions
        self.contextMutations = contextMutations
    }

    /// 是否成功（`status == .passed`）。
    public var success: Bool { status == .passed }
    /// 是否被跳过。
    public var skipped: Bool { status == .skipped }
    /// 断言通过 / 总数（便捷统计）。
    public var passedAssertionCount: Int { assertions.filter(\.passed).count }
    public var failedAssertionCount: Int { assertions.filter { !$0.passed }.count }
}

// MARK: - 统计

/// 统计里「最慢 N 项」的一条。
public struct RunnerSlowItem: Codable, Equatable, Sendable {
    public let index: Int
    public let iterationIndex: Int
    public let requestName: String
    public let statusCode: Int?
    public let durationMs: Double
    public let status: RunnerItemStatus

    public init(index: Int, iterationIndex: Int, requestName: String, statusCode: Int?, durationMs: Double, status: RunnerItemStatus) {
        self.index = index
        self.iterationIndex = iterationIndex
        self.requestName = requestName
        self.statusCode = statusCode
        self.durationMs = durationMs
        self.status = status
    }
}

/// 批量运行统计（纯计算）。
///
/// 口径（写死，测试按这个验）：
/// - `total = passed + failed + skipped + cancelled`；
/// - `executed = passed + failed`（真正执行了且没被跳过 / 取消）；
/// - `successRate = executed == 0 ? 0 : passed / executed`（跳过 / 取消不算进分母）；
/// - 耗时样本 = 有 `durationMs` 的项（收到响应的项；超时 / 网络错误 / 跳过 / 取消没有耗时样本）；
/// - 百分位用 **nearest-rank**（不做插值）：升序排序后 `rank = ceil(p/100 × n)`，取第 `rank` 个（1-based，夹在 1...n）；
///   样本为空时 `averageDurationMs` / `p70DurationMs` / `p95DurationMs` 为 nil；
/// - `statusDistribution` 只统计有状态码的项（含断言失败的响应）；
/// - `errorCategoryCounts` 只统计 `failed` 且带分类的项（key 是 `RunnerErrorCategory.rawValue`）；
/// - `timeoutCount` = 分类为 `.timeout` 的失败项数；
/// - `slowest` 按耗时降序（并列时 index 小的在前），最多 `slowestLimit` 条。
public struct RunnerStats: Codable, Equatable, Sendable {
    public let total: Int
    public let passed: Int
    public let failed: Int
    public let skipped: Int
    public let cancelled: Int
    public let executed: Int
    public let successRate: Double
    public let statusDistribution: [Int: Int]
    public let averageDurationMs: Double?
    public let p70DurationMs: Double?
    public let p95DurationMs: Double?
    public let slowest: [RunnerSlowItem]
    public let timeoutCount: Int
    public let errorCategoryCounts: [String: Int]
    public let durationSampleCount: Int

    public init(
        total: Int,
        passed: Int,
        failed: Int,
        skipped: Int,
        cancelled: Int,
        executed: Int,
        successRate: Double,
        statusDistribution: [Int: Int],
        averageDurationMs: Double?,
        p70DurationMs: Double?,
        p95DurationMs: Double?,
        slowest: [RunnerSlowItem],
        timeoutCount: Int,
        errorCategoryCounts: [String: Int],
        durationSampleCount: Int
    ) {
        self.total = total
        self.passed = passed
        self.failed = failed
        self.skipped = skipped
        self.cancelled = cancelled
        self.executed = executed
        self.successRate = successRate
        self.statusDistribution = statusDistribution
        self.averageDurationMs = averageDurationMs
        self.p70DurationMs = p70DurationMs
        self.p95DurationMs = p95DurationMs
        self.slowest = slowest
        self.timeoutCount = timeoutCount
        self.errorCategoryCounts = errorCategoryCounts
        self.durationSampleCount = durationSampleCount
    }

    public func errorCount(for category: RunnerErrorCategory) -> Int {
        errorCategoryCounts[category.rawValue] ?? 0
    }

    /// 空列表 / 单元素边界都有确定结果。
    public static func compute(items: [RunnerItemResult], slowestLimit: Int = 5) -> RunnerStats {
        var passed = 0
        var failed = 0
        var skipped = 0
        var cancelled = 0
        var statusDistribution: [Int: Int] = [:]
        var durations: [Double] = []
        var slowCandidates: [RunnerSlowItem] = []
        var timeoutCount = 0
        var errorCategoryCounts: [String: Int] = [:]

        for item in items {
            switch item.status {
            case .passed: passed += 1
            case .failed: failed += 1
            case .skipped: skipped += 1
            case .cancelled: cancelled += 1
            }
            if let statusCode = item.statusCode {
                statusDistribution[statusCode, default: 0] += 1
            }
            if let durationMs = item.durationMs {
                durations.append(durationMs)
                slowCandidates.append(
                    RunnerSlowItem(
                        index: item.index,
                        iterationIndex: item.iterationIndex,
                        requestName: item.requestName,
                        statusCode: item.statusCode,
                        durationMs: durationMs,
                        status: item.status
                    )
                )
            }
            if item.status == .failed, let category = item.errorCategory {
                errorCategoryCounts[category.rawValue, default: 0] += 1
                if category == .timeout { timeoutCount += 1 }
            }
        }

        let sorted = durations.sorted()
        let executed = passed + failed
        let successRate = executed == 0 ? 0 : Double(passed) / Double(executed)
        let average = sorted.isEmpty ? nil : sorted.reduce(0, +) / Double(sorted.count)
        let slowest = slowCandidates.sorted { lhs, rhs in
            if lhs.durationMs != rhs.durationMs { return lhs.durationMs > rhs.durationMs }
            return lhs.index < rhs.index
        }
        let limitedSlowest = Array(slowest.prefix(max(0, slowestLimit)))

        return RunnerStats(
            total: items.count,
            passed: passed,
            failed: failed,
            skipped: skipped,
            cancelled: cancelled,
            executed: executed,
            successRate: successRate,
            statusDistribution: statusDistribution,
            averageDurationMs: average,
            p70DurationMs: percentile(sorted, 70),
            p95DurationMs: percentile(sorted, 95),
            slowest: limitedSlowest,
            timeoutCount: timeoutCount,
            errorCategoryCounts: errorCategoryCounts,
            durationSampleCount: sorted.count
        )
    }

    /// nearest-rank 百分位：`rank = ceil(p/100 × n)`，取升序数组第 `rank` 个（1-based）。
    public static func percentile(_ sortedAscending: [Double], _ percentile: Double) -> Double? {
        guard !sortedAscending.isEmpty else { return nil }
        let clamped = min(max(percentile, 0), 100)
        if clamped == 0 { return sortedAscending.first }
        let n = sortedAscending.count
        let rank = Int((clamped / 100.0 * Double(n)).rounded(.up))
        let clampedRank = min(max(rank, 1), n)
        return sortedAscending[clampedRank - 1]
    }
}

// MARK: - 报告

/// 一次批量运行的完整报告。
public struct RunnerReport: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let startedAt: Date
    public let finishedAt: Date
    /// 运行是否被取消（Task 取消）。
    public let cancelled: Bool
    /// 本次运行的配置摘要。
    public let configuration: RunnerConfiguration
    /// 结果按固定顺序排列（数据行优先、再请求顺序），与完成先后无关。
    public let items: [RunnerItemResult]
    public let stats: RunnerStats

    public init(
        schemaVersion: Int = RunnerReport.currentSchemaVersion,
        startedAt: Date,
        finishedAt: Date,
        cancelled: Bool,
        configuration: RunnerConfiguration,
        items: [RunnerItemResult],
        stats: RunnerStats? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.cancelled = cancelled
        self.configuration = configuration
        self.items = items
        self.stats = stats ?? RunnerStats.compute(items: items, slowestLimit: configuration.slowestItemLimit)
    }

    /// 整次运行耗时（毫秒）。
    public var durationMs: Double {
        max(0, finishedAt.timeIntervalSince(startedAt) * 1000)
    }

    /// 所有项里脚本对 context 的变更合集（按项固定顺序拼接；每项本身互不共享 context）。
    public var contextMutations: [ScriptVariableMutation] {
        items.flatMap(\.contextMutations)
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, startedAt, finishedAt, cancelled, configuration, items, stats
    }

    /// 容忍解码：缺字段回退默认；日期接受带 / 不带小数秒的 ISO8601。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? Self.currentSchemaVersion
        let startedRaw = (try? container.decodeIfPresent(String.self, forKey: .startedAt)) ?? nil
        let finishedRaw = (try? container.decodeIfPresent(String.self, forKey: .finishedAt)) ?? nil
        let started = startedRaw.flatMap(RunnerDateCoding.date(from:)) ?? Date(timeIntervalSince1970: 0)
        let finished = finishedRaw.flatMap(RunnerDateCoding.date(from:)) ?? started
        startedAt = started
        finishedAt = finished
        cancelled = (try? container.decodeIfPresent(Bool.self, forKey: .cancelled)) ?? false
        let decodedConfiguration = (try? container.decodeIfPresent(RunnerConfiguration.self, forKey: .configuration)) ?? nil
        configuration = decodedConfiguration ?? RunnerConfiguration()
        items = (try? container.decodeIfPresent([RunnerItemResult].self, forKey: .items)) ?? []
        let decodedStats = (try? container.decodeIfPresent(RunnerStats.self, forKey: .stats)) ?? nil
        stats = decodedStats ?? RunnerStats.compute(items: items, slowestLimit: configuration.slowestItemLimit)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(RunnerDateCoding.string(from: startedAt), forKey: .startedAt)
        try container.encode(RunnerDateCoding.string(from: finishedAt), forKey: .finishedAt)
        try container.encode(cancelled, forKey: .cancelled)
        try container.encode(configuration, forKey: .configuration)
        try container.encode(items, forKey: .items)
        try container.encode(stats, forKey: .stats)
    }
}

/// 报告里的日期：ISO8601 UTC，带毫秒小数（`2026-12-30T15:00:00.123Z`），与 `JSONCoding` 的纯 `.iso8601` 互认（解码兼容两种）。
enum RunnerDateCoding {
    static func string(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    static func date(from string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }
}

// MARK: - 进度

/// 进度回调载荷：每完成一项（成功 / 失败 / 跳过 / 取消）回调一次。
///
/// 回调在运行器内部锁内同步调用（保证 `completed` 单调递增、与回调顺序一致）：
/// 回调里不要做耗时操作，也不要重入同一个运行。
public struct RunnerProgress: Equatable, Sendable {
    /// 已完成的项数（1-based，单调递增到 `total`）。
    public let completed: Int
    /// 总项数（`requests.count × 迭代次数`）。
    public let total: Int
    /// 刚完成的那一项的结果。
    public let item: RunnerItemResult

    public init(completed: Int, total: Int, item: RunnerItemResult) {
        self.completed = completed
        self.total = total
        self.item = item
    }
}
