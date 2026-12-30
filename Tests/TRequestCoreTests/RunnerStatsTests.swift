import XCTest
@testable import TRequestCore

/// Runner 统计口径 / 阈值配色 / 配置模型。
final class RunnerStatsTests: XCTestCase {

    private func makeItem(
        index: Int,
        status: RunnerItemStatus,
        statusCode: Int? = nil,
        durationMs: Double? = nil,
        errorCategory: RunnerErrorCategory? = nil,
        iterationIndex: Int = 0,
        requestName: String = "req"
    ) -> RunnerItemResult {
        RunnerItemResult(
            index: index,
            iterationIndex: iterationIndex,
            requestID: UUID(),
            requestName: requestName,
            method: .get,
            url: "http://127.0.0.1:1/x",
            statusCode: statusCode,
            durationMs: durationMs,
            responseByteCount: statusCode != nil ? 10 : nil,
            status: status,
            errorCategory: errorCategory
        )
    }

    // MARK: - 统计

    func testStatsKnownDurationsAverageP70P95AndSlowest() {
        // 10 个样本（乱序输入）：升序 = 15,22,37,41,58,63,77,89,91,98；平均 59.1；p70 = 第 7 个 = 77；p95 = 第 10 个 = 98。
        let durations: [Double] = [63, 15, 98, 41, 77, 22, 91, 58, 37, 89]
        let items = durations.enumerated().map { offset, duration in
            makeItem(index: offset, status: .passed, statusCode: 200, durationMs: duration, requestName: "r\(offset)")
        }
        let stats = RunnerStats.compute(items: items, slowestLimit: 3)

        XCTAssertEqual(stats.total, 10)
        XCTAssertEqual(stats.passed, 10)
        XCTAssertEqual(stats.failed, 0)
        XCTAssertEqual(stats.executed, 10)
        XCTAssertEqual(stats.successRate, 1.0, accuracy: 1e-12)
        XCTAssertEqual(stats.statusDistribution, [200: 10])
        XCTAssertEqual(stats.durationSampleCount, 10)
        XCTAssertEqual(stats.averageDurationMs ?? -1, 59.1, accuracy: 1e-9)
        XCTAssertEqual(stats.p70DurationMs, 77)
        XCTAssertEqual(stats.p95DurationMs, 98)
        XCTAssertEqual(stats.slowest.map(\.index), [2, 6, 9], "最慢 3 项：98（index 2）、91（index 6）、89（index 9）")
        XCTAssertEqual(stats.slowest.map(\.durationMs), [98, 91, 89])
    }

    func testPercentileNearestRankBoundaries() {
        let sorted = (1...10).map { Double($0 * 10) } // 10,20,...,100
        XCTAssertEqual(RunnerStats.percentile(sorted, 0), 10)
        XCTAssertEqual(RunnerStats.percentile(sorted, 10), 10, "ceil(1.0) = 1 → 第 1 个")
        XCTAssertEqual(RunnerStats.percentile(sorted, 11), 20, "ceil(1.1) = 2 → 第 2 个")
        XCTAssertEqual(RunnerStats.percentile(sorted, 50), 50)
        XCTAssertEqual(RunnerStats.percentile(sorted, 70), 70)
        XCTAssertEqual(RunnerStats.percentile(sorted, 71), 80, "ceil(7.1) = 8 → 第 8 个")
        XCTAssertEqual(RunnerStats.percentile(sorted, 95), 100)
        XCTAssertEqual(RunnerStats.percentile(sorted, 100), 100)
        XCTAssertNil(RunnerStats.percentile([], 70))

        XCTAssertEqual(RunnerStats.percentile([42], 50), 42)
        XCTAssertEqual(RunnerStats.percentile([42], 70), 42)
        XCTAssertEqual(RunnerStats.percentile([42], 95), 42)
        XCTAssertEqual(RunnerStats.percentile([1, 2], 70), 2, "ceil(1.4) = 2")
        XCTAssertEqual(RunnerStats.percentile([1, 2, 3], 70), 3, "ceil(2.1) = 3")
        XCTAssertEqual(RunnerStats.percentile([1, 2, 3], 60), 2, "ceil(1.8) = 2")
    }

    func testStatsEmptyList() {
        let stats = RunnerStats.compute(items: [])
        XCTAssertEqual(stats.total, 0)
        XCTAssertEqual(stats.passed, 0)
        XCTAssertEqual(stats.failed, 0)
        XCTAssertEqual(stats.skipped, 0)
        XCTAssertEqual(stats.cancelled, 0)
        XCTAssertEqual(stats.executed, 0)
        XCTAssertEqual(stats.successRate, 0)
        XCTAssertTrue(stats.statusDistribution.isEmpty)
        XCTAssertNil(stats.averageDurationMs)
        XCTAssertNil(stats.p70DurationMs)
        XCTAssertNil(stats.p95DurationMs)
        XCTAssertTrue(stats.slowest.isEmpty)
        XCTAssertEqual(stats.timeoutCount, 0)
        XCTAssertTrue(stats.errorCategoryCounts.isEmpty)
        XCTAssertEqual(stats.durationSampleCount, 0)
    }

    func testStatsSingleItem() {
        let passed = RunnerStats.compute(items: [makeItem(index: 0, status: .passed, statusCode: 201, durationMs: 123.5)])
        XCTAssertEqual(passed.total, 1)
        XCTAssertEqual(passed.successRate, 1.0)
        XCTAssertEqual(passed.averageDurationMs, 123.5)
        XCTAssertEqual(passed.p70DurationMs, 123.5)
        XCTAssertEqual(passed.p95DurationMs, 123.5)
        XCTAssertEqual(passed.statusDistribution, [201: 1])
        XCTAssertEqual(passed.slowest.count, 1)

        let failed = RunnerStats.compute(items: [makeItem(index: 0, status: .failed, statusCode: 500, durationMs: 50, errorCategory: .status)])
        XCTAssertEqual(failed.passed, 0)
        XCTAssertEqual(failed.failed, 1)
        XCTAssertEqual(failed.executed, 1)
        XCTAssertEqual(failed.successRate, 0)
        XCTAssertEqual(failed.errorCount(for: .status), 1)
        XCTAssertEqual(failed.statusDistribution, [500: 1])
    }

    func testStatsCountsSuccessRateAndStatusDistribution() {
        let items: [RunnerItemResult] = [
            makeItem(index: 0, status: .passed, statusCode: 200, durationMs: 10),
            makeItem(index: 1, status: .passed, statusCode: 200, durationMs: 20),
            makeItem(index: 2, status: .failed, statusCode: 200, durationMs: 30, errorCategory: .assertion),
            makeItem(index: 3, status: .failed, statusCode: 500, durationMs: 40, errorCategory: .status),
            makeItem(index: 4, status: .skipped),
            makeItem(index: 5, status: .cancelled)
        ]
        let stats = RunnerStats.compute(items: items)
        XCTAssertEqual(stats.total, 6)
        XCTAssertEqual(stats.passed, 2)
        XCTAssertEqual(stats.failed, 2)
        XCTAssertEqual(stats.skipped, 1)
        XCTAssertEqual(stats.cancelled, 1)
        XCTAssertEqual(stats.executed, 4, "executed = passed + failed，跳过 / 取消不算")
        XCTAssertEqual(stats.successRate, 2.0 / 4.0, accuracy: 1e-12, "成功率分母是 executed")
        XCTAssertEqual(stats.statusDistribution, [200: 3, 500: 1], "有状态码的项都进分布（含断言失败）")
        XCTAssertEqual(stats.durationSampleCount, 4)
        XCTAssertEqual(stats.averageDurationMs ?? -1, 25, accuracy: 1e-9)
        XCTAssertEqual(stats.slowest.map(\.index), [3, 2, 1, 0])
    }

    func testStatsAllFailedHasZeroSuccessRate() {
        let items = [
            makeItem(index: 0, status: .failed, statusCode: 500, durationMs: 10, errorCategory: .status),
            makeItem(index: 1, status: .failed, errorCategory: .timeout)
        ]
        let stats = RunnerStats.compute(items: items)
        XCTAssertEqual(stats.executed, 2)
        XCTAssertEqual(stats.successRate, 0)
        XCTAssertEqual(stats.durationSampleCount, 1, "超时没有耗时样本")
        XCTAssertEqual(stats.averageDurationMs, 10)
    }

    func testStatsSkippedOnlyHasZeroSuccessRate() {
        let items = [
            makeItem(index: 0, status: .skipped),
            makeItem(index: 1, status: .cancelled)
        ]
        let stats = RunnerStats.compute(items: items)
        XCTAssertEqual(stats.total, 2)
        XCTAssertEqual(stats.executed, 0)
        XCTAssertEqual(stats.successRate, 0)
        XCTAssertNil(stats.averageDurationMs)
        XCTAssertTrue(stats.statusDistribution.isEmpty)
    }

    func testStatsErrorCategoriesAndTimeoutCount() {
        let items = [
            makeItem(index: 0, status: .failed, durationMs: nil, errorCategory: .timeout),
            makeItem(index: 1, status: .failed, durationMs: nil, errorCategory: .timeout),
            makeItem(index: 2, status: .failed, errorCategory: .network),
            makeItem(index: 3, status: .failed, errorCategory: .script),
            makeItem(index: 4, status: .failed, errorCategory: .preparation),
            makeItem(index: 5, status: .failed, statusCode: 500, durationMs: 5, errorCategory: .status),
            makeItem(index: 6, status: .failed, statusCode: 200, durationMs: 5, errorCategory: .assertion),
            makeItem(index: 7, status: .passed, statusCode: 200, durationMs: 5),
            makeItem(index: 8, status: .failed, statusCode: 200, durationMs: 5) // 没有分类的失败不进分类计数
        ]
        let stats = RunnerStats.compute(items: items)
        XCTAssertEqual(stats.failed, 8)
        XCTAssertEqual(stats.timeoutCount, 2)
        XCTAssertEqual(stats.errorCount(for: .timeout), 2)
        XCTAssertEqual(stats.errorCount(for: .network), 1)
        XCTAssertEqual(stats.errorCount(for: .script), 1)
        XCTAssertEqual(stats.errorCount(for: .preparation), 1)
        XCTAssertEqual(stats.errorCount(for: .status), 1)
        XCTAssertEqual(stats.errorCount(for: .assertion), 1)
        XCTAssertEqual(stats.errorCategoryCounts.values.reduce(0, +), 7)
    }

    func testStatsSlowestTiesBreakByLowerIndexAndRespectLimit() {
        let items = [
            makeItem(index: 0, status: .passed, statusCode: 200, durationMs: 50, requestName: "a"),
            makeItem(index: 1, status: .passed, statusCode: 200, durationMs: 50, requestName: "b"),
            makeItem(index: 2, status: .passed, statusCode: 200, durationMs: 80, requestName: "c"),
            makeItem(index: 3, status: .passed, statusCode: 200, durationMs: 80, requestName: "d"),
            makeItem(index: 4, status: .passed, statusCode: 200, durationMs: 20, requestName: "e")
        ]
        let limited = RunnerStats.compute(items: items, slowestLimit: 3)
        XCTAssertEqual(limited.slowest.map(\.index), [2, 3, 0], "并列按 index 小的在前")
        XCTAssertEqual(limited.slowest.map(\.requestName), ["c", "d", "a"])

        let zeroLimit = RunnerStats.compute(items: items, slowestLimit: 0)
        XCTAssertTrue(zeroLimit.slowest.isEmpty)

        let all = RunnerStats.compute(items: items, slowestLimit: 10)
        XCTAssertEqual(all.slowest.map(\.index), [2, 3, 0, 1, 4])
    }

    // MARK: - 阈值配色

    func testThresholdDurationSeverityBoundaries() {
        let thresholds = RunnerThresholds.default
        XCTAssertEqual(thresholds.durationWarningMs, 1000)
        XCTAssertEqual(thresholds.durationCriticalMs, 3000)
        XCTAssertEqual(thresholds.severity(forDurationMs: 0), .normal)
        XCTAssertEqual(thresholds.severity(forDurationMs: 999.9), .normal)
        XCTAssertEqual(thresholds.severity(forDurationMs: 1000), .warning, "正好等于阈值算更严重的那一档")
        XCTAssertEqual(thresholds.severity(forDurationMs: 2999.9), .warning)
        XCTAssertEqual(thresholds.severity(forDurationMs: 3000), .critical)
        XCTAssertEqual(thresholds.severity(forDurationMs: 5000), .critical)
    }

    func testThresholdStatusSeverityBoundaries() {
        let thresholds = RunnerThresholds.default
        XCTAssertEqual(thresholds.severity(forStatusCode: 200), .normal)
        XCTAssertEqual(thresholds.severity(forStatusCode: 299), .normal)
        XCTAssertEqual(thresholds.severity(forStatusCode: 300), .warning)
        XCTAssertEqual(thresholds.severity(forStatusCode: 304), .warning)
        XCTAssertEqual(thresholds.severity(forStatusCode: 399), .warning)
        XCTAssertEqual(thresholds.severity(forStatusCode: 400), .critical, "状态码 >= 400 红")
        XCTAssertEqual(thresholds.severity(forStatusCode: 404), .critical)
        XCTAssertEqual(thresholds.severity(forStatusCode: 500), .critical)
        XCTAssertEqual(thresholds.severity(forStatusCode: 101), .warning)
        XCTAssertEqual(thresholds.severity(forStatusCode: 0), .warning)
    }

    func testThresholdNormalizesInvalidInput() {
        let swappedDuration = RunnerThresholds(durationWarningMs: 5000, durationCriticalMs: 1000)
        XCTAssertEqual(swappedDuration.durationWarningMs, 1000)
        XCTAssertEqual(swappedDuration.durationCriticalMs, 5000)

        let negativeDuration = RunnerThresholds(durationWarningMs: -10, durationCriticalMs: -5)
        XCTAssertEqual(negativeDuration.durationWarningMs, 0)
        XCTAssertEqual(negativeDuration.durationCriticalMs, 0)

        let flattenedStatus = RunnerThresholds(statusWarningAt: 500, statusCriticalAt: 400)
        XCTAssertEqual(flattenedStatus.statusWarningAt, 500)
        XCTAssertEqual(flattenedStatus.statusCriticalAt, 500)
    }

    func testThresholdSeverityForItem() {
        let thresholds = RunnerThresholds.default
        XCTAssertEqual(
            thresholds.severity(forItem: makeItem(index: 0, status: .passed, statusCode: 200, durationMs: 500)),
            .normal
        )
        XCTAssertEqual(
            thresholds.severity(forItem: makeItem(index: 0, status: .passed, statusCode: 201, durationMs: 1500)),
            .warning,
            "成功但耗时在黄区"
        )
        XCTAssertEqual(
            thresholds.severity(forItem: makeItem(index: 0, status: .passed, statusCode: 200, durationMs: 4000)),
            .critical,
            "成功但耗时在红区"
        )
        XCTAssertEqual(
            thresholds.severity(forItem: makeItem(index: 0, status: .passed, statusCode: 302, durationMs: 100)),
            .warning,
            "成功定义含 3xx，但状态码单元格黄"
        )
        XCTAssertEqual(
            thresholds.severity(forItem: makeItem(index: 0, status: .failed, statusCode: 200, durationMs: 10, errorCategory: .assertion)),
            .critical,
            "失败的项行级汇总为红"
        )
        XCTAssertEqual(
            thresholds.severity(forItem: makeItem(index: 0, status: .failed, errorCategory: .timeout)),
            .critical
        )
        XCTAssertEqual(thresholds.severity(forItem: makeItem(index: 0, status: .skipped)), .normal)
        XCTAssertEqual(thresholds.severity(forItem: makeItem(index: 0, status: .cancelled)), .normal)
        XCTAssertEqual(RunnerCellSeverity.worst(.normal, .warning), .warning)
        XCTAssertEqual(RunnerCellSeverity.worst(.critical, .warning), .critical)
        XCTAssertEqual(RunnerCellSeverity.worst(.normal, .normal), .normal)
    }

    func testThresholdsTolerantCodable() throws {
        let defaults = try JSONDecoder().decode(RunnerThresholds.self, from: Data("{}".utf8))
        XCTAssertEqual(defaults, .default)

        let partial = try JSONDecoder().decode(RunnerThresholds.self, from: Data("{\"durationWarningMs\": 200}".utf8))
        XCTAssertEqual(partial.durationWarningMs, 200)
        XCTAssertEqual(partial.durationCriticalMs, 3000, "缺字段回退默认")
        XCTAssertEqual(partial.statusCriticalAt, 400)

        let encoded = try JSONEncoder().encode(RunnerThresholds(durationWarningMs: 100, durationCriticalMs: 500, statusWarningAt: 301, statusCriticalAt: 401))
        let decoded = try JSONDecoder().decode(RunnerThresholds.self, from: encoded)
        XCTAssertEqual(decoded, RunnerThresholds(durationWarningMs: 100, durationCriticalMs: 500, statusWarningAt: 301, statusCriticalAt: 401))
    }

    // MARK: - 配置

    func testConfigurationDefaultsAndClamping() {
        let defaults = RunnerConfiguration()
        XCTAssertEqual(defaults.concurrency, 4)
        XCTAssertEqual(defaults.effectiveConcurrency, 4)
        XCTAssertEqual(defaults.perRequestTimeout, 60)
        XCTAssertTrue(defaults.executeScripts)
        XCTAssertTrue(defaults.executeAssertions)
        XCTAssertFalse(defaults.stopOnFirstFailure)
        XCTAssertEqual(defaults.successStatusMin, 200)
        XCTAssertEqual(defaults.successStatusMax, 399)
        XCTAssertEqual(defaults.maxAssertionMessageLength, 500)
        XCTAssertEqual(defaults.maxErrorMessageLength, 500)
        XCTAssertEqual(defaults.slowestItemLimit, 5)

        XCTAssertEqual(RunnerConfiguration(concurrency: 0).effectiveConcurrency, 1)
        XCTAssertEqual(RunnerConfiguration(concurrency: -3).effectiveConcurrency, 1)
        XCTAssertEqual(RunnerConfiguration(concurrency: 32).effectiveConcurrency, 32)
        XCTAssertEqual(RunnerConfiguration(concurrency: 100).effectiveConcurrency, RunnerConfiguration.maximumConcurrency)
        XCTAssertEqual(RunnerConfiguration(concurrency: 100).concurrency, 100, "原始值保留，生效值夹住")

        let swappedStatus = RunnerConfiguration(successStatusMin: 399, successStatusMax: 200)
        XCTAssertEqual(swappedStatus.successStatusMin, 200)
        XCTAssertEqual(swappedStatus.successStatusMax, 399)

        XCTAssertEqual(RunnerConfiguration(maxAssertionMessageLength: 1).maxAssertionMessageLength, RunnerConfiguration.minimumMessageLimit)
        XCTAssertEqual(RunnerConfiguration(maxErrorMessageLength: -5).maxErrorMessageLength, RunnerConfiguration.minimumMessageLimit)
        XCTAssertEqual(RunnerConfiguration(slowestItemLimit: -2).slowestItemLimit, 0)
    }

    func testConfigurationTolerantDecode() throws {
        let defaults = try JSONDecoder().decode(RunnerConfiguration.self, from: Data("{}".utf8))
        XCTAssertEqual(defaults, RunnerConfiguration())

        let partial = try JSONDecoder().decode(RunnerConfiguration.self, from: Data("{\"concurrency\": 2, \"stopOnFirstFailure\": true}".utf8))
        XCTAssertEqual(partial.concurrency, 2)
        XCTAssertTrue(partial.stopOnFirstFailure)
        XCTAssertEqual(partial.perRequestTimeout, 60)
        XCTAssertEqual(partial.thresholds, .default)

        let original = RunnerConfiguration(
            concurrency: 8,
            perRequestTimeout: 12.5,
            executeScripts: false,
            executeAssertions: false,
            stopOnFirstFailure: true,
            overrides: ["a": "b"],
            successStatusMin: 200,
            successStatusMax: 299,
            maxAssertionMessageLength: 100,
            maxErrorMessageLength: 120,
            slowestItemLimit: 7,
            thresholds: RunnerThresholds(durationWarningMs: 50, durationCriticalMs: 100, statusWarningAt: 300, statusCriticalAt: 400)
        )
        let roundTrip = try JSONDecoder().decode(RunnerConfiguration.self, from: try JSONEncoder().encode(original))
        XCTAssertEqual(roundTrip, original)
    }

    // MARK: - RunnerRequest

    func testRunnerRequestFlattenCollectionGroupWithPaths() {
        let leaf1 = APIRequest(name: "Login", method: .post, url: "http://x/login")
        let leaf2 = APIRequest(name: "List", method: .get, url: "http://x/list")
        let leaf3 = APIRequest(name: "Ping", method: .get, url: "http://x/ping")
        let sub = CollectionGroup(name: "Users", items: [.request(leaf2)])
        let group = CollectionGroup(
            name: "API",
            items: [.request(leaf1), .group(sub), .request(leaf3)]
        )
        let flattened = RunnerRequest.flatten(group)
        XCTAssertEqual(flattened.map(\.name), ["Login", "Users / List", "Ping"], "深度优先；分组路径并入名字")
        XCTAssertEqual(flattened.map(\.id), [leaf1.id, leaf2.id, leaf3.id])
        XCTAssertEqual(flattened.map(\.request), [leaf1, leaf2, leaf3])
    }

    func testRunnerRequestNameSanitization() {
        let request = APIRequest(name: "原名字", url: "http://x")
        XCTAssertEqual(RunnerRequest(request).name, "原名字")
        XCTAssertEqual(RunnerRequest(request, name: "  ").name, "原名字", "空白名回退请求名")
        XCTAssertEqual(RunnerRequest(request, name: "  自定义  ").name, "自定义")
    }
}
