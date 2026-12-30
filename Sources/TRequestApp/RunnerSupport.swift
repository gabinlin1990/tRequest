import SwiftUI
import Foundation
import TRequestCore

/// 批量运行数据源类型（CSV / JSON）。
enum RunnerDataSourceKind: String, Equatable, Sendable {
    case csv
    case json

    var displayName: String {
        switch self {
        case .csv: return "CSV"
        case .json: return "JSON"
        }
    }

    var fileExtension: String {
        switch self {
        case .csv: return "csv"
        case .json: return "json"
        }
    }
}

/// 报告导出类型。
enum RunnerExportKind: Equatable, Sendable {
    case junit
    case json

    var displayName: String {
        switch self {
        case .junit: return "JUnit XML"
        case .json: return "JSON"
        }
    }

    var fileExtension: String {
        switch self {
        case .junit: return "xml"
        case .json: return "json"
        }
    }
}

/// 运行中的进度快照（界面显示用）：已完成 / 总数 / 刚完成的那一项名字。
struct RunnerProgressSnapshot: Equatable, Sendable {
    let done: Int
    let total: Int
    let currentName: String
}

/// 批量运行状态机。
enum RunnerRunState: Equatable {
    /// 还没跑过（或清空了结果）。
    case idle
    /// 正在跑（带当前进度）。
    case running(RunnerProgressSnapshot)
    /// 跑完了（报告可能含失败项）。
    case finished(RunnerReport)
    /// 被用户取消（报告里没开始 / 在途的项记为取消）。
    case cancelled(RunnerReport)
    /// 没跑起来（预检失败：没项目 / 没集合 / 没勾请求 / 数据源错误等）。
    case failed(String)

    /// 是否运行中。
    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    /// 状态的一行说明（界面 / 测试用）。
    var summaryText: String {
        switch self {
        case .idle:
            return L10n.t("尚未运行", "Not run yet")
        case .running(let progress):
            return L10n.t("运行中 \(progress.done)/\(progress.total)", "Running \(progress.done)/\(progress.total)")
        case .finished(let report):
            return L10n.t("已完成：通过 \(report.stats.passed) / 失败 \(report.stats.failed) / 跳过 \(report.stats.skipped)", "Finished: \(report.stats.passed) passed / \(report.stats.failed) failed / \(report.stats.skipped) skipped")
        case .cancelled(let report):
            return L10n.t("已取消：完成 \(report.stats.passed + report.stats.failed) / 取消 \(report.stats.cancelled)", "Cancelled: \(report.stats.passed + report.stats.failed) finished / \(report.stats.cancelled) cancelled")
        case .failed(let message):
            return L10n.t("未运行：\(message)", "Not started: \(message)")
        }
    }
}

/// 请求勾选清单里的一行（集合树展平、树顺序、名字带分组路径）。
struct RunnerCandidateRequest: Identifiable, Equatable, Hashable {
    let id: UUID
    let name: String
    let method: HTTPMethod
    let isSSE: Bool
    /// WebSocket 请求同样不参与批量运行（Core `Runner.webSocketSkipReason` 记 `skipped`）；列表里加个 WS 角标。
    var isWebSocket: Bool = false
}

/// 批量运行面板的纯逻辑（无状态、不碰磁盘 / 网络，App 单测覆盖）。
enum RunnerSupport {

    // MARK: - 请求清单

    /// 集合里的全部请求（按树深度优先顺序，名字与 `RunnerRequest.flatten` 一致：分组路径 + 请求名）。
    static func candidates(in collection: CollectionGroup?) -> [RunnerCandidateRequest] {
        guard let collection else { return [] }
        return RunnerRequest.flatten(collection).map { item in
            RunnerCandidateRequest(
                id: item.id,
                name: item.name,
                method: item.request.method,
                isSSE: item.request.requestMode == .sse,
                isWebSocket: item.request.requestMode == .websocket
            )
        }
    }

    /// 按树顺序挑出勾选的请求，转成 `RunnerRequest`。
    /// SSE 请求不在这里剔除：交给 Core 记 `skipped`（规则在 Core 一处）。
    static func runnerRequests(in collection: CollectionGroup?, selectedIDs: Set<UUID>) -> [RunnerRequest] {
        guard let collection, !selectedIDs.isEmpty else { return [] }
        return RunnerRequest.flatten(collection).filter { selectedIDs.contains($0.id) }
    }

    /// 并发数夹到 1...32（与 `RunnerConfiguration.effectiveConcurrency` 一致）。
    static func clampConcurrency(_ value: Int) -> Int {
        min(max(value, 1), RunnerConfiguration.maximumConcurrency)
    }

    // MARK: - 显示格式

    /// 耗时文本：`123 ms`；nil → `—`。
    static func formatDuration(_ ms: Double?) -> String {
        guard let ms, ms.isFinite else { return "—" }
        if ms >= 1000 {
            return String(format: "%.2f s", ms / 1000)
        }
        return String(format: "%.0f ms", ms)
    }

    /// 字节数文本（复用历史窗口的格式）；nil → `—`。
    static func formatByteCount(_ bytes: Int?) -> String {
        guard let bytes else { return "—" }
        return HistoryFormatting.byteText(bytes)
    }

    /// 成功率百分比：`87.5%`。
    static func formatPercent(_ rate: Double) -> String {
        let value = rate.isFinite ? max(0, min(1, rate)) : 0
        return String(format: "%.1f%%", value * 100)
    }

    /// 断言列：`通过/总数`；没有断言时 `—`。
    static func assertionSummary(_ item: RunnerItemResult) -> String {
        guard !item.assertions.isEmpty else { return "—" }
        return "\(item.passedAssertionCount)/\(item.assertions.count)"
    }

    /// 错误摘要（表格列的短文本；通过项为空串）。
    static func errorSummary(_ item: RunnerItemResult) -> String {
        switch item.status {
        case .passed:
            return ""
        case .failed:
            return item.errorMessage ?? L10n.t("失败", "Failed")
        case .skipped:
            return item.skipReason ?? L10n.t("跳过", "Skipped")
        case .cancelled:
            return item.errorMessage ?? Runner.cancelledMessage
        }
    }

    /// 项状态的中文标签。
    static func statusLabel(_ status: RunnerItemStatus) -> String {
        switch status {
        case .passed: return L10n.t("通过", "Passed")
        case .failed: return L10n.t("失败", "Failed")
        case .skipped: return L10n.t("跳过", "Skipped")
        case .cancelled: return L10n.t("取消", "Cancelled")
        }
    }

    /// 上下文变更的一行说明（不写回项目；只在详情里展示 key）。
    static func mutationText(_ mutation: ScriptVariableMutation) -> String {
        switch mutation {
        case .set(let key, let value):
            return "\(key) = \(value)"
        case .unset(let key):
            return L10n.t("移除 \(key)", "Remove \(key)")
        }
    }

    // MARK: - 阈值语义色

    /// 严重级别 → 语义色（绿 / 黄 / 红）。
    static func color(for severity: RunnerCellSeverity) -> Color {
        switch severity {
        case .normal: return .green
        case .warning: return .orange
        case .critical: return .red
        }
    }

    /// 状态码的阈值语义色（按报告的 `thresholds`）。
    static func color(forStatusCode code: Int, thresholds: RunnerThresholds) -> Color {
        color(for: thresholds.severity(forStatusCode: code))
    }

    /// 行级汇总的阈值语义色（按报告的 `thresholds`）。
    static func color(forItem item: RunnerItemResult, thresholds: RunnerThresholds) -> Color {
        color(for: thresholds.severity(forItem: item))
    }

    /// 状态码分布按状态码升序排好，给统计条标签用。
    static func sortedStatusDistribution(_ stats: RunnerStats) -> [(code: Int, count: Int)] {
        stats.statusDistribution
            .sorted { $0.key < $1.key }
            .map { (code: $0.key, count: $0.value) }
    }

    // MARK: - 数据源

    /// 解析数据源字节（CSV：首行表头；JSON：顶层对象数组）。错误直接抛 `RunnerDataError` / 解码错误。
    static func parseDataSource(_ data: Data, kind: RunnerDataSourceKind) throws -> RunnerDataSource {
        if data.count > RunnerDataSource.maxBytes {
            throw RunnerDataError.tooLarge(bytes: data.count, limit: RunnerDataSource.maxBytes)
        }
        switch kind {
        case .csv:
            return try RunnerDataSource.parseCSV(data: data)
        case .json:
            return try RunnerDataSource.parseJSON(data)
        }
    }

    // MARK: - 导出文件名

    /// 导出建议文件名：`tRequest-Runner-20261230-235959.xml`。
    static func suggestedExportFilename(kind: RunnerExportKind, date: Date = Date(), calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "tRequest-Runner-\(formatter.string(from: date)).\(kind.fileExtension)"
    }

    // MARK: - 错误说明

    /// 错误的中文说明（`LocalizedError.errorDescription` 优先）。
    static func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription, !description.isEmpty {
            return description
        }
        return error.localizedDescription
    }
}
