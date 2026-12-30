import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// 批量运行（Collection Runner）App 接线测试：AppModel 状态机、预选 / 配置草稿、数据源、
/// 取消 / 防重复、进度、环境 / 上下文 / 凭证、报告导出、纯逻辑格式化。
/// 全部在临时目录里跑；HTTP 走 `RunnerStubURLProtocol`（不连真实网络），不弹窗口 / 面板、不启 GUI。
@MainActor
final class RunnerAppModelTests: XCTestCase {

    override func setUp() {
        L10n.setLanguageOverride(.simplifiedChinese)
        super.setUp()
        RunnerStubURLProtocol.reset()
    }

    // MARK: - 夹具

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-app-runner-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func writeCollections(_ collections: [CollectionGroup], environments: [APIEnvironment] = [], to root: URL) throws {
        let store = try ProjectStore.createProject(at: root, name: "runner-tests", initGit: false)
        for collection in collections {
            try store.save(collection: collection)
        }
        for environment in environments {
            try store.save(environment: environment)
        }
    }

    private func openModel(_ root: URL, configure: ((AppModel) -> Void)? = nil) -> AppModel {
        let model = AppModel()
        model.urlSessionConfiguration = RunnerStubURLProtocol.makeConfiguration()
        model.networkSettingsProvider = { NetworkSettings() }
        configure?(model)
        model.openOrCreateProject(at: root)
        return model
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    /// 选集合（可选）+ 按候选显示名（`分组 / 请求名`）勾选请求。
    private func configureSelection(
        _ model: AppModel,
        collectionID: UUID? = nil,
        requestNames: Set<String>? = nil
    ) {
        if let collectionID {
            model.selectRunnerCollection(collectionID)
        }
        if let requestNames {
            let ids = model.runnerCandidateRequests.filter { requestNames.contains($0.name) }.map(\.id)
            model.runnerSelectedRequestIDs = Set(ids)
        }
    }

    private func writeTextFile(_ text: String, name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    /// 项目目录里的常规文件快照（跳过 .git）：用来验证运行不写项目文件。
    private func projectFileSnapshot(_ root: URL) -> [String: Data] {
        var result: [String: Data] = [:]
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return result }
        for case let url as URL in enumerator {
            if url.pathComponents.contains(".git") { continue }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let relative = String(url.path.dropFirst(root.path.count + 1))
            result[relative] = try? Data(contentsOf: url)
        }
        return result
    }

    private func makeTreeCollection() -> (collection: CollectionGroup, a: APIRequest, b: APIRequest, c: APIRequest) {
        let a = APIRequest(name: "列表A", method: .get, url: "https://api.test/a")
        let b = APIRequest(name: "新建B", method: .post, url: "https://api.test/b")
        let c = APIRequest(name: "删除C", method: .delete, url: "https://api.test/c")
        let collection = CollectionGroup(name: "订单", items: [
            .request(a),
            .group(CollectionGroup(name: "分组", items: [
                .request(b),
                .group(CollectionGroup(name: "子", items: [.request(c)]))
            ]))
        ])
        return (collection, a, b, c)
    }

    // MARK: - 1. 基本运行：子集 / 树顺序 / 报告 / 不写项目文件

    func testStartRunnerRunsSelectedRequestsInTreeOrderAndFinishesWithReport() async throws {
        let root = makeTemporaryDirectory()
        let (collection, a, _, c) = makeTreeCollection()
        try writeCollections([collection], to: root)
        let model = openModel(root)
        RunnerStubURLProtocol.reset { _ in .init(status: 200, body: Data("ok".utf8)) }

        // 请求清单：树顺序 + 分组路径名（与 RunnerRequest.flatten 一致）
        configureSelection(model, collectionID: collection.id, requestNames: ["列表A", "分组 / 子 / 删除C"])
        XCTAssertEqual(model.runnerCandidateRequests.map(\.name), ["列表A", "分组 / 新建B", "分组 / 子 / 删除C"])
        model.runnerConcurrency = 1
        XCTAssertEqual(model.runnerSelectedRequestCount, 2)
        XCTAssertTrue(model.canStartRunner)

        let before = projectFileSnapshot(root)
        XCTAssertEqual(model.runnerState, .idle)

        XCTAssertTrue(model.startRunner())
        // 启动后同步进入 running（总项数 = 请求数 × 1）
        if case .running(let progress) = model.runnerState {
            XCTAssertEqual(progress.done, 0)
            XCTAssertEqual(progress.total, 2)
        } else {
            XCTFail("startRunner 后应立即进入 running，当前：\(model.runnerState)")
        }

        let finished = await waitUntil { !model.isRunnerRunning && model.runnerReport != nil }
        XCTAssertTrue(finished, "批量运行应结束")
        let report = try XCTUnwrap(model.runnerReport)
        XCTAssertEqual(model.runnerState, .finished(report))
        XCTAssertFalse(report.cancelled)
        XCTAssertEqual(report.items.count, 2)
        // 树顺序（不是勾选集合的顺序）
        XCTAssertEqual(report.items.map(\.requestID), [a.id, c.id])
        XCTAssertEqual(report.items.map(\.requestName), ["列表A", "分组 / 子 / 删除C"])
        XCTAssertEqual(report.items.map(\.method), [.get, .delete])
        XCTAssertEqual(report.items.map(\.statusCode), [200, 200])
        XCTAssertEqual(report.items.map(\.status), [.passed, .passed])
        XCTAssertEqual(report.items.map(\.index), [0, 1])
        XCTAssertEqual(report.stats.total, 2)
        XCTAssertEqual(report.stats.passed, 2)
        XCTAssertEqual(report.stats.successRate, 1.0)
        XCTAssertEqual(RunnerStubURLProtocol.requests.compactMap { $0.url?.path }, ["/a", "/c"], "并发 1 时按树顺序发出")
        XCTAssertNil(model.runnerProgress, "结束后清掉运行进度")
        XCTAssertFalse(model.runnerCancelRequested)
        XCTAssertEqual(model.runnerSelectedItemID, 0, "没失败项时默认选中第一条")
        XCTAssertTrue(model.runnerStatusMessage?.contains("运行完成") ?? false, model.runnerStatusMessage ?? "nil")

        // 不写项目文件（报告只在内存；缓存文件已清）
        XCTAssertEqual(projectFileSnapshot(root), before, "批量运行不得改 / 新增项目文件")
    }

    // MARK: - 2. SSE 请求跳过

    func testRunnerSkipsSSERequestsAndRecordsSkipReason() async throws {
        let root = makeTemporaryDirectory()
        let sse = APIRequest(name: "事件流", method: .get, url: "https://api.test/events", requestMode: .sse)
        let normal = APIRequest(name: "普通", method: .get, url: "https://api.test/plain")
        let collection = CollectionGroup(name: "混合", items: [.request(sse), .request(normal)])
        try writeCollections([collection], to: root)
        let model = openModel(root)
        RunnerStubURLProtocol.reset { _ in .init(status: 200, body: Data("ok".utf8)) }
        configureSelection(model, collectionID: collection.id)
        XCTAssertEqual(model.runnerCandidateRequests.filter(\.isSSE).map(\.name), ["事件流"])

        XCTAssertTrue(model.startRunner())
        let finished = await waitUntil { !model.isRunnerRunning && model.runnerReport != nil }
        XCTAssertTrue(finished)
        let report = try XCTUnwrap(model.runnerReport)
        XCTAssertEqual(report.items.count, 2)
        XCTAssertEqual(report.items[0].status, .skipped)
        XCTAssertEqual(report.items[0].skipReason, Runner.sseSkipReason)
        XCTAssertNil(report.items[0].statusCode)
        XCTAssertEqual(report.items[1].status, .passed)
        XCTAssertEqual(report.items[1].statusCode, 200)
        XCTAssertEqual(RunnerStubURLProtocol.requests.compactMap { $0.url?.path }, ["/plain"], "SSE 不发送")
        XCTAssertEqual(report.stats.skipped, 1)
        XCTAssertEqual(report.stats.passed, 1)
        XCTAssertEqual(report.stats.executed, 1)
        XCTAssertEqual(report.stats.successRate, 1.0, "跳过不进成功率分母")
    }

    // MARK: - 3. 首错即停

    func testRunnerStopOnFirstFailureMarksLaterItemsSkippedAndSendsOnlyOne() async throws {
        let root = makeTemporaryDirectory()
        let fail = APIRequest(name: "会失败", method: .get, url: "https://api.test/fail")
        let ok = APIRequest(name: "会通过", method: .get, url: "https://api.test/ok")
        let collection = CollectionGroup(name: "串行", items: [.request(fail), .request(ok)])
        try writeCollections([collection], to: root)
        let model = openModel(root)
        RunnerStubURLProtocol.reset { request in
            request.url?.path == "/fail"
                ? .init(status: 500, body: Data("boom".utf8))
                : .init(status: 200, body: Data("ok".utf8))
        }
        configureSelection(model, collectionID: collection.id)
        model.runnerConcurrency = 1
        model.runnerStopOnFirstFailure = true

        XCTAssertTrue(model.startRunner())
        let finished = await waitUntil { !model.isRunnerRunning && model.runnerReport != nil }
        XCTAssertTrue(finished)
        let report = try XCTUnwrap(model.runnerReport)
        XCTAssertFalse(report.cancelled)
        XCTAssertTrue(report.configuration.stopOnFirstFailure)
        XCTAssertEqual(report.items.map(\.status), [.failed, .skipped])
        XCTAssertEqual(report.items[0].statusCode, 500)
        XCTAssertEqual(report.items[0].errorCategory, .status)
        XCTAssertTrue(report.items[0].errorMessage?.contains("500") ?? false, report.items[0].errorMessage ?? "nil")
        XCTAssertEqual(report.items[1].skipReason, Runner.stoppedByFailureSkipReason)
        XCTAssertEqual(RunnerStubURLProtocol.requests.compactMap { $0.url?.path }, ["/fail"])
        XCTAssertEqual(report.stats.failed, 1)
        XCTAssertEqual(report.stats.skipped, 1)
        XCTAssertEqual(report.stats.successRate, 0)
        XCTAssertEqual(model.runnerSelectedItemID, 0, "自动选中第一条失败项")
    }

    // MARK: - 4. 并发数夹取 + 并发上限

    func testRunnerClampsConcurrencyAndHonoursLimit() async throws {
        let root = makeTemporaryDirectory()
        let requests = (0..<4).map { APIRequest(name: "R\($0)", method: .get, url: "https://api.test/r\($0)") }
        let collection = CollectionGroup(name: "并发", items: requests.map { .request($0) })
        try writeCollections([collection], to: root)
        let model = openModel(root)
        configureSelection(model, collectionID: collection.id)

        // 上限夹取：99 → 32
        RunnerStubURLProtocol.reset { _ in .init(status: 200, body: Data("ok".utf8)) }
        model.runnerConcurrency = 99
        XCTAssertTrue(model.startRunner())
        var finished = await waitUntil { !model.isRunnerRunning && model.runnerReport != nil }
        XCTAssertTrue(finished)
        var report = try XCTUnwrap(model.runnerReport)
        XCTAssertEqual(report.configuration.concurrency, 32)
        XCTAssertEqual(report.configuration.effectiveConcurrency, 32)

        // 下限夹取：0 → 1
        model.runnerConcurrency = 0
        XCTAssertTrue(model.startRunner())
        finished = await waitUntil { !model.isRunnerRunning && model.runnerReport != nil && model.runnerState != .finished(report) }
        XCTAssertTrue(finished)
        report = try XCTUnwrap(model.runnerReport)
        XCTAssertEqual(report.configuration.concurrency, 1)
        XCTAssertEqual(report.configuration.effectiveConcurrency, 1)

        // 并发 2 + 4 个慢请求：在途峰值 ≤ 2，全部跑完
        RunnerStubURLProtocol.reset { _ in .init(status: 200, body: Data("ok".utf8), delay: 0.12) }
        model.runnerConcurrency = 2
        XCTAssertTrue(model.startRunner())
        finished = await waitUntil(timeout: 6) { !model.isRunnerRunning && model.runnerReport != nil && model.runnerReport?.items.first?.durationMs != nil && model.runnerReport?.configuration.concurrency == 2 }
        XCTAssertTrue(finished)
        report = try XCTUnwrap(model.runnerReport)
        XCTAssertEqual(report.items.count, 4)
        XCTAssertTrue(report.items.allSatisfy { $0.status == .passed })
        XCTAssertLessThanOrEqual(RunnerStubURLProtocol.peakConcurrent, 2, "同时在途不应超过并发数")
        XCTAssertGreaterThanOrEqual(RunnerStubURLProtocol.peakConcurrent, 2, "并发 2 应真的并行")
    }

    // MARK: - 5. CSV 数据源驱动

    func testRunnerCSVDataSourceDrivesIterationsInFixedOrder() async throws {
        let root = makeTemporaryDirectory()
        let dataDir = makeTemporaryDirectory()
        let csv = try writeTextFile("id,name\n1,甲\n2,乙\n", name: "users.csv", in: dataDir)
        let list = APIRequest(name: "列表", method: .get, url: "https://api.test/items/{{id}}")
        let detail = APIRequest(name: "详情", method: .get, url: "https://api.test/detail/{{id}}")
        let collection = CollectionGroup(name: "数据", items: [.request(list), .request(detail)])
        try writeCollections([collection], to: root)
        let model = openModel(root)
        configureSelection(model, collectionID: collection.id)
        model.runnerConcurrency = 1

        XCTAssertTrue(model.loadRunnerDataSource(from: csv, kind: .csv))
        XCTAssertEqual(model.runnerDataSource?.rowCount, 2)
        XCTAssertEqual(model.runnerDataSource?.columns, ["id", "name"])
        XCTAssertEqual(model.runnerDataSource?.rows[0]["name"], "甲")
        XCTAssertEqual(model.runnerDataSourceFileName, "users.csv")
        XCTAssertEqual(model.runnerDataSourceKind, .csv)
        XCTAssertNil(model.runnerDataSourceError)
        XCTAssertTrue(model.runnerStatusMessage?.contains("2 行") ?? false, model.runnerStatusMessage ?? "nil")

        RunnerStubURLProtocol.reset { _ in .init(status: 200, body: Data("ok".utf8)) }
        XCTAssertTrue(model.startRunner())
        if case .running(let progress) = model.runnerState {
            XCTAssertEqual(progress.total, 4, "总项数 = 数据行 2 × 请求 2")
        } else {
            XCTFail("应处于 running")
        }
        let finished = await waitUntil { !model.isRunnerRunning && model.runnerReport != nil }
        XCTAssertTrue(finished)
        let report = try XCTUnwrap(model.runnerReport)
        XCTAssertEqual(report.items.count, 4)
        // 固定顺序：数据行优先，再请求顺序（index = iterationIndex * requests.count + requestIndex）
        XCTAssertEqual(report.items.map(\.index), [0, 1, 2, 3])
        XCTAssertEqual(report.items.map(\.iterationIndex), [0, 0, 1, 1])
        XCTAssertEqual(report.items.map(\.requestName), ["列表", "详情", "列表", "详情"])
        XCTAssertEqual(
            RunnerStubURLProtocol.requests.compactMap { $0.url?.path },
            ["/items/1", "/detail/1", "/items/2", "/detail/2"]
        )
        XCTAssertEqual(report.stats.total, 4)
        XCTAssertEqual(report.stats.passed, 4)
        XCTAssertNotNil(report.configuration)
    }

    // MARK: - 6. JSON 数据源 + 解析错误 + 上限 + 清除

    func testRunnerJSONDataSourceParsesAndErrorsInline() async throws {
        let root = makeTemporaryDirectory()
        let dataDir = makeTemporaryDirectory()
        let collection = CollectionGroup(name: "数据", items: [
            .request(APIRequest(name: "R", method: .get, url: "https://api.test/{{name}}"))
        ])
        try writeCollections([collection], to: root)
        let model = openModel(root)

        let good = try writeTextFile("[{\"id\":1,\"name\":\"a\"},{\"id\":2}]", name: "rows.json", in: dataDir)
        XCTAssertTrue(model.loadRunnerDataSource(from: good, kind: .json))
        XCTAssertEqual(model.runnerDataSource?.rowCount, 2)
        XCTAssertEqual(model.runnerDataSource?.columns, ["id", "name"])
        XCTAssertEqual(model.runnerDataSource?.rows[0]["id"], "1")
        XCTAssertEqual(model.runnerDataSource?.rows[0]["name"], "a")
        XCTAssertEqual(model.runnerDataSource?.rows[1]["name"], "", "缺列补空串")
        XCTAssertEqual(model.runnerDataSourceKind, .json)

        // 坏 JSON：错误内联、数据源清空、文件名保留
        let bad = try writeTextFile("{\"not\":\"an array\"}", name: "bad.json", in: dataDir)
        XCTAssertFalse(model.loadRunnerDataSource(from: bad, kind: .json))
        XCTAssertNil(model.runnerDataSource)
        XCTAssertEqual(model.runnerDataSourceFileName, "bad.json")
        XCTAssertEqual(model.runnerDataSourceKind, .json)
        XCTAssertTrue(model.runnerDataSourceError?.contains("顶层必须是对象数组") ?? false, model.runnerDataSourceError ?? "nil")
        XCTAssertFalse(model.canStartRunner, "带错误数据源不允许运行")

        // 坏 CSV 表头（重复列名）
        let badCSV = try writeTextFile("a,a\n1,2\n", name: "bad.csv", in: dataDir)
        XCTAssertFalse(model.loadRunnerDataSource(from: badCSV, kind: .csv))
        XCTAssertTrue(model.runnerDataSourceError?.contains("列名重复") ?? false, model.runnerDataSourceError ?? "nil")

        // 超过 4 MB 的文件：加载前按文件大小拦下
        let hugeURL = dataDir.appendingPathComponent("huge.csv")
        let huge = Data(repeating: 0x41, count: RunnerDataSource.maxBytes + 1)
        try huge.write(to: hugeURL)
        XCTAssertFalse(model.loadRunnerDataSource(from: hugeURL, kind: .csv))
        XCTAssertTrue(model.runnerDataSourceError?.contains("数据源太大") ?? false, model.runnerDataSourceError ?? "nil")
        XCTAssertNil(model.runnerDataSource)

        // 重新载入好的能恢复
        XCTAssertTrue(model.loadRunnerDataSource(from: good, kind: .json))
        XCTAssertNil(model.runnerDataSourceError)
        XCTAssertNotNil(model.runnerDataSource)
        XCTAssertEqual(model.runnerDataSourceFileName, "rows.json")

        // 清除
        model.clearRunnerDataSource()
        XCTAssertNil(model.runnerDataSource)
        XCTAssertNil(model.runnerDataSourceFileName)
        XCTAssertNil(model.runnerDataSourceKind)
        XCTAssertNil(model.runnerDataSourceError)
    }

    // MARK: - 7. 数据源错误阻止启动 / 预检失败

    func testRunnerPreflightFailuresEnterFailedState() async throws {
        // 没打开项目
        let bare = AppModel()
        bare.urlSessionConfiguration = RunnerStubURLProtocol.makeConfiguration()
        bare.networkSettingsProvider = { NetworkSettings() }
        XCTAssertFalse(bare.startRunner())
        XCTAssertEqual(bare.runnerState, .failed("请先新建或打开一个项目"))

        // 打开项目但没勾选任何请求
        let root = makeTemporaryDirectory()
        let collection = CollectionGroup(name: "空选", items: [
            .request(APIRequest(name: "A", method: .get, url: "https://api.test/a"))
        ])
        try writeCollections([collection], to: root)
        let model = openModel(root)
        configureSelection(model, collectionID: collection.id)
        model.deselectAllRunnerRequests()
        XCTAssertFalse(model.canStartRunner)
        XCTAssertEqual(model.runnerSelectedRequestCount, 0)
        XCTAssertFalse(model.startRunner())
        XCTAssertEqual(model.runnerState, .failed("没有勾选任何请求"))
        XCTAssertNil(model.runnerReport)
        XCTAssertTrue(RunnerStubURLProtocol.requests.isEmpty)

        // 数据源错误阻止启动
        let dataDir = makeTemporaryDirectory()
        let badCSV = try writeTextFile("a,a\n1,2\n", name: "bad.csv", in: dataDir)
        model.selectAllRunnerRequests()
        XCTAssertFalse(model.loadRunnerDataSource(from: badCSV, kind: .csv))
        XCTAssertFalse(model.canStartRunner)
        XCTAssertFalse(model.startRunner())
        if case .failed(let message) = model.runnerState {
            XCTAssertTrue(message.contains("数据源错误"), message)
        } else {
            XCTFail("应以数据源错误失败：\(model.runnerState)")
        }
        model.clearRunnerDataSource()
        XCTAssertTrue(model.canStartRunner)
    }

    // MARK: - 8. 取消

    func testCancelRunnerProducesCancelledReportAndAllowsRerun() async throws {
        let root = makeTemporaryDirectory()
        let requests = (0..<4).map { APIRequest(name: "Slow\($0)", method: .get, url: "https://api.test/slow\($0)") }
        let collection = CollectionGroup(name: "慢", items: requests.map { .request($0) })
        try writeCollections([collection], to: root)
        let model = openModel(root)
        configureSelection(model, collectionID: collection.id)
        model.runnerConcurrency = 1
        RunnerStubURLProtocol.reset { _ in .init(status: 200, body: Data("ok".utf8), delay: 1.0) }

        XCTAssertTrue(model.startRunner())
        let started = await waitUntil { RunnerStubURLProtocol.requests.count >= 1 }
        XCTAssertTrue(started, "应已发出第一项")
        XCTAssertTrue(model.isRunnerRunning)

        model.cancelRunner()
        XCTAssertTrue(model.runnerCancelRequested, "取消立即标记")
        model.cancelRunner() // 重复取消无事发生

        let finished = await waitUntil(timeout: 4) { !model.isRunnerRunning && model.runnerReport != nil }
        XCTAssertTrue(finished, "取消后应尽快以取消报告收尾")
        let report = try XCTUnwrap(model.runnerReport)
        XCTAssertTrue(report.cancelled)
        XCTAssertEqual(model.runnerState, .cancelled(report))
        XCTAssertEqual(report.items.count, 4)
        XCTAssertEqual(report.stats.cancelled, 4, "并发 1 时在途 1 项 + 未开始 3 项都记取消")
        XCTAssertEqual(report.stats.failed, 0)
        XCTAssertEqual(report.stats.passed, 0)
        XCTAssertEqual(report.stats.executed, 0)
        XCTAssertEqual(report.stats.successRate, 0)
        XCTAssertLessThanOrEqual(RunnerStubURLProtocol.requests.count, 1, "取消后不再开始新项")
        XCTAssertFalse(model.runnerCancelRequested)
        XCTAssertNil(model.runnerProgress)
        XCTAssertTrue(model.runnerStatusMessage?.contains("取消") ?? false, model.runnerStatusMessage ?? "nil")

        // 取消后能再跑一次（新报告覆盖旧报告）
        RunnerStubURLProtocol.reset { _ in .init(status: 200, body: Data("ok".utf8)) }
        XCTAssertTrue(model.canStartRunner)
        XCTAssertTrue(model.startRunner())
        let rerun = await waitUntil(timeout: 4) { !model.isRunnerRunning && model.runnerReport != nil && model.runnerReport?.cancelled == false }
        XCTAssertTrue(rerun, "取消后应能再跑")
        let second = try XCTUnwrap(model.runnerReport)
        XCTAssertFalse(second.cancelled)
        XCTAssertEqual(second.stats.passed, 4)
        XCTAssertEqual(model.runnerState, .finished(second))
    }

    // MARK: - 9. 运行中禁止重复启动

    func testStartWhileRunningIsIgnored() async throws {
        let root = makeTemporaryDirectory()
        let collection = CollectionGroup(name: "慢", items: [
            .request(APIRequest(name: "A", method: .get, url: "https://api.test/a")),
            .request(APIRequest(name: "B", method: .get, url: "https://api.test/b"))
        ])
        try writeCollections([collection], to: root)
        let model = openModel(root)
        configureSelection(model, collectionID: collection.id)
        model.runnerConcurrency = 1
        RunnerStubURLProtocol.reset { _ in .init(status: 200, body: Data("ok".utf8), delay: 0.35) }

        XCTAssertTrue(model.startRunner())
        XCTAssertFalse(model.startRunner(), "运行中重复启动应被忽略")
        if case .running(let progress) = model.runnerState {
            XCTAssertEqual(progress.total, 2)
        } else {
            XCTFail("应仍在运行")
        }

        let finished = await waitUntil(timeout: 5) { !model.isRunnerRunning && model.runnerReport != nil }
        XCTAssertTrue(finished)
        let report = try XCTUnwrap(model.runnerReport)
        XCTAssertEqual(report.items.count, 2)
        XCTAssertEqual(RunnerStubURLProtocol.requests.count, 2, "重复启动不得多发请求")
    }

    // MARK: - 10. 进度单调递增 + 当前项名字

    func testRunnerProgressIsMonotonicAndClearedAfterFinish() async throws {
        let root = makeTemporaryDirectory()
        let collection = CollectionGroup(name: "进度", items: (0..<3).map { index in
            .request(APIRequest(name: "步骤\(index)", method: .get, url: "https://api.test/p\(index)"))
        })
        try writeCollections([collection], to: root)
        let model = openModel(root)
        configureSelection(model, collectionID: collection.id)
        model.runnerConcurrency = 1
        RunnerStubURLProtocol.reset { _ in .init(status: 200, body: Data("ok".utf8), delay: 0.12) }

        XCTAssertTrue(model.startRunner())
        if case .running(let initial) = model.runnerState {
            XCTAssertEqual(initial.total, 3)
            XCTAssertEqual(initial.done, 0)
        } else {
            XCTFail("应立即进入 running")
        }

        var observed: [RunnerProgressSnapshot] = []
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, model.isRunnerRunning || model.runnerReport == nil {
            if let snapshot = model.runnerProgress, observed.last != snapshot {
                observed.append(snapshot)
            }
            if model.runnerReport != nil { break }
            try? await Task.sleep(nanoseconds: 8_000_000)
        }
        let finished = await waitUntil { !model.isRunnerRunning && model.runnerReport != nil }
        XCTAssertTrue(finished)
        XCTAssertFalse(observed.isEmpty, "运行中应观察到进度")
        XCTAssertEqual(observed.map(\.total), Array(repeating: 3, count: observed.count))
        let dones = observed.map(\.done)
        XCTAssertEqual(dones, dones.sorted(), "done 单调递增")
        XCTAssertTrue(observed.contains { $0.done > 0 && !$0.currentName.isEmpty }, "进度应带刚完成项名字：\(observed)")
        XCTAssertTrue(observed.contains { $0.done == 1 && $0.currentName == "步骤0" }, "并发 1 时第一项应是步骤0：\(observed)")
        XCTAssertNil(model.runnerProgress, "结束后进度清空")
        XCTAssertEqual(model.runnerReport?.stats.passed, 3)
    }

    // MARK: - 11. 报告不含响应体、项目里不落盘

    func testReportKeepsOnlySummaryAndDoesNotPersistBody() async throws {
        let root = makeTemporaryDirectory()
        let collection = CollectionGroup(name: "大响应", items: [
            .request(APIRequest(name: "大", method: .get, url: "https://api.test/big"))
        ])
        try writeCollections([collection], to: root)
        let model = openModel(root)
        configureSelection(model, collectionID: collection.id)
        let body: Data = {
            var data = Data("SECRET-BODY-MARKER".utf8)
            data.append(Data(repeating: 0x5A, count: 120_000))
            return data
        }()
        RunnerStubURLProtocol.reset { _ in .init(status: 200, body: body) }
        let before = projectFileSnapshot(root)

        XCTAssertTrue(model.startRunner())
        let finished = await waitUntil { !model.isRunnerRunning && model.runnerReport != nil }
        XCTAssertTrue(finished)
        let report = try XCTUnwrap(model.runnerReport)
        let item = try XCTUnwrap(report.items.first)
        XCTAssertEqual(item.status, .passed)
        XCTAssertEqual(item.responseByteCount, body.count, "只记字节数")
        XCTAssertEqual(item.statusCode, 200)
        XCTAssertNil(item.errorMessage)

        // JSON / JUnit 导出内容里都没有响应体
        let json = try RunnerJSONExporter.exportString(report)
        XCTAssertLessThan(json.utf8.count, 12_000, "报告 JSON 应只有摘要")
        XCTAssertFalse(json.contains("SECRET-BODY-MARKER"))
        XCTAssertFalse(json.contains("ZZZZZZ"))
        let junit = JUnitReportExporter.export(report)
        XCTAssertFalse(junit.contains("SECRET-BODY-MARKER"))
        XCTAssertLessThan(junit.utf8.count, 4_000)

        // 项目目录没多出报告文件（只在会话内存）
        XCTAssertEqual(projectFileSnapshot(root), before, "报告不写进项目目录")
    }

    // MARK: - 12. 环境 + 上下文变量 + 每项独立快照（不写回项目上下文）

    func testRunnerUsesEnvironmentAndContextAndDoesNotWriteContextBack() async throws {
        let root = makeTemporaryDirectory()
        let target = APIRequest(
            name: "目标",
            method: .get,
            url: "{{base}}/hello/{{who}}",
            postResponseScript: "context.set('who', 'runner'); context.set('extra', '1')"
        )
        let collection = CollectionGroup(name: "环境", items: [.request(target)])
        try writeCollections([collection], to: root)
        let model = openModel(root)
        let envID = try XCTUnwrap(model.addEnvironment(named: "测试环境"))
        model.setEnvironmentVariables(id: envID, [
            KeyValueItem(key: "base", value: "https://api.test"),
            KeyValueItem(key: "who", value: "env-user")
        ])
        model.selectEnvironment(envID)
        model.flushEnvironmentSaves()

        // 先用普通请求把运行时上下文里写上 who=ctx-user（项目 .trequest/state.json）
        RunnerStubURLProtocol.reset { _ in .init(status: 200, headers: ["Content-Type": "application/json"], body: Data("{}".utf8)) }
        model.newRequest()
        model.draftName = "种子"
        model.draftURL = "{{base}}/seed"
        model.draftPostResponseScript = "context.set('who', 'ctx-user')"
        model.send()
        let contextReady = await waitUntil(timeout: 4) {
            !model.isSending && model.contextVariables["who"] == "ctx-user"
        }
        XCTAssertTrue(contextReady, "种子请求应把上下文写上：\(model.contextVariables)")

        // 只跑「目标」
        configureSelection(model, collectionID: collection.id, requestNames: ["目标"])
        model.runnerEnvironmentID = envID
        RunnerStubURLProtocol.reset { _ in .init(status: 200, headers: ["Content-Type": "application/json"], body: Data("{}".utf8)) }
        let contextBefore = model.contextVariables

        XCTAssertTrue(model.startRunner())
        let finished = await waitUntil(timeout: 4) { !model.isRunnerRunning && model.runnerReport != nil }
        XCTAssertTrue(finished)
        let report = try XCTUnwrap(model.runnerReport)
        let item = try XCTUnwrap(report.items.first)
        XCTAssertEqual(item.status, .passed, item.errorMessage ?? "")
        // 环境（base）+ 上下文（who=ctx-user，高于环境）都生效
        let sentPath = try XCTUnwrap(RunnerStubURLProtocol.requests.first?.url?.path)
        XCTAssertEqual(sentPath, "/hello/ctx-user")
        XCTAssertEqual(RunnerStubURLProtocol.requests.first?.url?.host, "api.test")
        // 脚本对 context 的变更只记在报告里，不写回项目上下文
        XCTAssertEqual(item.contextMutations.map(\.key), ["who", "extra"])
        XCTAssertEqual(report.contextMutations.map(\.key), ["who", "extra"])
        XCTAssertEqual(model.contextVariables, contextBefore, "批量运行不得改项目运行时上下文")
        XCTAssertFalse(model.contextVariables.keys.contains("extra"))
    }

    // MARK: - 13. 凭证：vault 解密注入，不写明文

    func testRunnerInjectsVaultCredential() async throws {
        let root = makeTemporaryDirectory()
        let vaultDirectory = makeTemporaryDirectory()
        let key = Data((0..<32).map { UInt8($0) })
        let credential = StoredCredential(
            id: "cred-runner",
            name: "Runner Bearer",
            kind: .bearer,
            secret: .bearer(token: "tok-runner-secret"),
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let collection = CollectionGroup(name: "凭证", items: [
            .request(APIRequest(name: "要令牌", method: .get, url: "https://api.test/me", auth: .credentialRef("cred-runner")))
        ])
        try writeCollections([collection], to: root)
        let model = openModel(root) { model in
            model.configureCredentialVault(
                directory: vaultDirectory,
                masterKeyProvider: InMemoryMasterKeyProvider(key: key)
            )
        }
        XCTAssertTrue(model.saveCredential(credential))
        configureSelection(model, collectionID: collection.id)
        RunnerStubURLProtocol.reset { _ in .init(status: 200, body: Data("ok".utf8)) }
        let before = projectFileSnapshot(root)

        XCTAssertTrue(model.startRunner())
        let finished = await waitUntil { !model.isRunnerRunning && model.runnerReport != nil }
        XCTAssertTrue(finished)
        let report = try XCTUnwrap(model.runnerReport)
        XCTAssertEqual(report.items.first?.status, .passed, report.items.first?.errorMessage ?? "nil")
        let authorization = RunnerStubURLProtocol.requests.first?.value(forHTTPHeaderField: "Authorization")
        XCTAssertEqual(authorization, "Bearer tok-runner-secret")
        // 项目文件里没有明文令牌
        XCTAssertEqual(projectFileSnapshot(root), before)
        let allText = projectFileSnapshot(root).values.compactMap { String(data: $0, encoding: .utf8) }.joined()
        XCTAssertFalse(allText.contains("tok-runner-secret"), "明文凭证不得进项目目录")
    }

    // MARK: - 14. 导出 JUnit / JSON

    func testExportRunnerReportJUnitAndJSONWriteUTF8Files() async throws {
        let root = makeTemporaryDirectory()
        let exportDir = makeTemporaryDirectory()
        let ok = APIRequest(name: "好<请求>&\"'", method: .get, url: "https://api.test/ok")
        let bad = APIRequest(name: "坏", method: .get, url: "https://api.test/bad")
        let collection = CollectionGroup(name: "导出", items: [.request(ok), .request(bad)])
        try writeCollections([collection], to: root)
        let model = openModel(root)
        configureSelection(model, collectionID: collection.id)
        RunnerStubURLProtocol.reset { request in
            request.url?.path == "/bad"
                ? .init(status: 500, body: Data("boom".utf8))
                : .init(status: 200, body: Data("ok".utf8))
        }
        XCTAssertTrue(model.startRunner())
        let finished = await waitUntil { !model.isRunnerRunning && model.runnerReport != nil }
        XCTAssertTrue(finished)
        let report = try XCTUnwrap(model.runnerReport)

        // JUnit XML
        let junitURL = exportDir.appendingPathComponent("report.xml")
        let junitOK = await model.exportRunnerReportJUnit(to: junitURL)
        XCTAssertTrue(junitOK)
        let junitData = try Data(contentsOf: junitURL)
        let junitText = try XCTUnwrap(String(data: junitData, encoding: .utf8), "JUnit 应是合法 UTF-8")
        XCTAssertTrue(junitText.hasPrefix("<?xml version=\"1.0\" encoding=\"UTF-8\"?>"), junitText.prefix(60).description)
        XCTAssertTrue(junitText.contains("<testsuite name=\"tRequest Runner\" tests=\"2\""), junitText)
        XCTAssertTrue(junitText.contains("<testcase name=\"坏\""), junitText)
        XCTAssertTrue(junitText.contains("<testcase name=\"好&lt;请求&gt;&amp;&quot;&apos;\""), junitText)
        XCTAssertTrue(junitText.contains("<failure"), junitText)
        XCTAssertEqual(junitData, Data(JUnitReportExporter.export(report).utf8))
        XCTAssertEqual(model.runnerStatusMessage, "已导出 JUnit XML 报告：report.xml（\(junitData.count) 字节）")

        // JSON
        let jsonURL = exportDir.appendingPathComponent("report.json")
        let jsonOK = await model.exportRunnerReportJSON(to: jsonURL)
        XCTAssertTrue(jsonOK)
        let jsonData = try Data(contentsOf: jsonURL)
        let decoded = try RunnerJSONExporter.importReport(jsonData)
        XCTAssertEqual(decoded.items, report.items)
        XCTAssertEqual(decoded.stats, report.stats)
        XCTAssertEqual(decoded.configuration, report.configuration)
        XCTAssertEqual(decoded.cancelled, report.cancelled)
        XCTAssertEqual(model.runnerStatusMessage, "已导出 JSON 报告：report.json（\(jsonData.count) 字节）")
        // runnerJSONData / runnerJUnitData 与文件一致
        XCTAssertEqual(model.runnerJSONData(), jsonData)
        XCTAssertEqual(model.runnerJUnitData(), junitData)

        // 写不进（父目录不存在）→ false + 状态条错误，不崩
        let badURL = exportDir.appendingPathComponent("no-such-dir/report.json")
        let badOK = await model.exportRunnerReportJSON(to: badURL)
        XCTAssertFalse(badOK)
        XCTAssertTrue(model.runnerStatusMessage?.contains("导出 JSON 报告失败") ?? false, model.runnerStatusMessage ?? "nil")
    }

    func testExportWithoutReportFailsAndWritesNothing() async throws {
        let root = makeTemporaryDirectory()
        let exportDir = makeTemporaryDirectory()
        let collection = CollectionGroup(name: "空", items: [
            .request(APIRequest(name: "A", method: .get, url: "https://api.test/a"))
        ])
        try writeCollections([collection], to: root)
        let model = openModel(root)
        XCTAssertNil(model.runnerReport)
        XCTAssertNil(model.runnerJUnitData())
        XCTAssertNil(model.runnerJSONData())

        let url = exportDir.appendingPathComponent("none.xml")
        let ok = await model.exportRunnerReportJUnit(to: url)
        XCTAssertFalse(ok)
        XCTAssertEqual(model.runnerStatusMessage, "还没有可导出的报告")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        let jsonURL = exportDir.appendingPathComponent("none.json")
        let jsonExportOK = await model.exportRunnerReportJSON(to: jsonURL)
        XCTAssertFalse(jsonExportOK)
        XCTAssertFalse(FileManager.default.fileExists(atPath: jsonURL.path))
    }

    // MARK: - 15. 清空结果 / 预选 / 集合切换 / 环境默认

    func testPrepareRunnerDraftAndSelectionManagement() throws {
        let root = makeTemporaryDirectory()
        let a1 = APIRequest(name: "A1", method: .get, url: "https://api.test/a1")
        let a2 = APIRequest(name: "A2", method: .get, url: "https://api.test/a2")
        let b1 = APIRequest(name: "B1", method: .get, url: "https://api.test/b1")
        let alpha = CollectionGroup(name: "Alpha", items: [.request(a1), .request(a2)])
        let beta = CollectionGroup(name: "Beta", items: [.request(b1)])
        let environment = APIEnvironment(name: "prod", variables: [KeyValueItem(key: "host", value: "https://api.test")])
        try writeCollections([alpha, beta], environments: [environment], to: root)

        let model = openModel(root)
        let alphaID = try XCTUnwrap(model.collections.first { $0.name == "Alpha" }?.id)
        let betaID = try XCTUnwrap(model.collections.first { $0.name == "Beta" }?.id)
        let envID = try XCTUnwrap(model.environments.first?.id)

        // 首次打开：容器环境默认沿用当前选中环境；菜单入口用当前主选中请求所在集合
        model.selectEnvironment(envID)
        model.selectOnly(a1.id)
        model.prepareRunnerDraft()
        XCTAssertEqual(model.runnerEnvironmentID, envID)
        XCTAssertEqual(model.runnerSelectedCollectionID, alphaID)
        XCTAssertEqual(model.runnerSelectedRequestIDs, Set([a1.id]), "菜单入口预选当前选中的请求")

        // 用户改成「无环境」后，再打开面板不再被覆盖
        model.runnerEnvironmentID = nil
        model.selectOnly(a2.id)
        model.prepareRunnerDraft()
        XCTAssertNil(model.runnerEnvironmentID, "已初始化过的草稿保留用户选的无环境")
        XCTAssertEqual(model.runnerSelectedRequestIDs, Set([a2.id]))

        // 侧栏集合右键：显式集合 = 选整个集合
        model.prepareRunnerDraft(collectionID: betaID)
        XCTAssertEqual(model.runnerSelectedCollectionID, betaID)
        XCTAssertEqual(model.runnerSelectedRequestIDs, Set([b1.id]))
        // 同一集合再打开、之前有部分勾选时保留勾选
        model.setRunnerRequestSelected(b1.id, false)
        XCTAssertEqual(model.runnerSelectedRequestCount, 0)
        model.setRunnerRequestSelected(b1.id, true)
        model.prepareRunnerDraft(collectionID: betaID)
        XCTAssertEqual(model.runnerSelectedRequestIDs, Set([b1.id]))

        // 切换集合 → 重置成新集合全部请求；单条勾选 / 全选 / 全不选
        model.selectRunnerCollection(alphaID)
        XCTAssertEqual(model.runnerSelectedCollectionID, alphaID)
        XCTAssertEqual(model.runnerSelectedRequestIDs, Set([a1.id, a2.id]))
        model.setRunnerRequestSelected(a1.id, false)
        XCTAssertEqual(model.runnerSelectedRequestIDs, Set([a2.id]))
        XCTAssertEqual(model.runnerSelectedRequestCount, 1)
        model.selectAllRunnerRequests()
        XCTAssertEqual(model.runnerSelectedRequestIDs, Set([a1.id, a2.id]))
        model.deselectAllRunnerRequests()
        XCTAssertTrue(model.runnerSelectedRequestIDs.isEmpty)
        XCTAssertFalse(model.canStartRunner, "选 0 个请求时不能运行")

        // 集合选择为 nil：清空勾选
        model.selectRunnerCollection(nil)
        XCTAssertNil(model.runnerSelectedCollectionID)
        XCTAssertTrue(model.runnerSelectedRequestIDs.isEmpty)
    }

    func testClearRunnerReportResetsToIdleAndKeepsSelection() async throws {
        let root = makeTemporaryDirectory()
        let collection = CollectionGroup(name: "清空", items: [
            .request(APIRequest(name: "A", method: .get, url: "https://api.test/a"))
        ])
        try writeCollections([collection], to: root)
        let model = openModel(root)
        configureSelection(model, collectionID: collection.id)
        RunnerStubURLProtocol.reset { _ in .init(status: 200, body: Data("ok".utf8)) }

        XCTAssertTrue(model.startRunner())
        let finished = await waitUntil { !model.isRunnerRunning && model.runnerReport != nil }
        XCTAssertTrue(finished)
        XCTAssertNotNil(model.runnerReport)
        XCTAssertNotNil(model.runnerSelectedItemID)

        model.clearRunnerReport()
        XCTAssertEqual(model.runnerState, .idle)
        XCTAssertNil(model.runnerReport)
        XCTAssertNil(model.runnerSelectedItemID)
        XCTAssertNil(model.runnerStatusMessage)
        XCTAssertNil(model.runnerProgress)
        // 勾选 / 配置保留
        XCTAssertEqual(model.runnerSelectedRequestCount, 1)
        XCTAssertTrue(model.canStartRunner)
    }

    // MARK: - 16. 换项目清空批量运行状态

    func testOpeningAnotherProjectClearsRunnerState() async throws {
        let rootA = makeTemporaryDirectory()
        let rootB = makeTemporaryDirectory()
        let collection = CollectionGroup(name: "A", items: [
            .request(APIRequest(name: "A", method: .get, url: "https://api.test/a"))
        ])
        try writeCollections([collection], to: rootA)
        try writeCollections([CollectionGroup(name: "B", items: [])], to: rootB)
        let model = openModel(rootA)
        configureSelection(model, collectionID: collection.id)
        RunnerStubURLProtocol.reset { _ in .init(status: 200, body: Data("ok".utf8)) }
        XCTAssertTrue(model.startRunner())
        let finished = await waitUntil { !model.isRunnerRunning && model.runnerReport != nil }
        XCTAssertTrue(finished)
        XCTAssertNotNil(model.runnerReport)

        model.openOrCreateProject(at: rootB)
        XCTAssertEqual(model.runnerState, .idle)
        XCTAssertNil(model.runnerReport)
        XCTAssertNil(model.runnerSelectedItemID)
        XCTAssertNil(model.runnerSelectedCollectionID)
        XCTAssertTrue(model.runnerSelectedRequestIDs.isEmpty)
        XCTAssertEqual(model.runnerConcurrency, RunnerConfiguration.defaultConcurrency)
        XCTAssertNil(model.runnerDataSource)
        XCTAssertNil(model.runnerEnvironmentID)
        XCTAssertFalse(model.canStartRunner, "新项目还没选集合")
    }

    // MARK: - 17. 纯逻辑：RunnerSupport

    func testRunnerSupportCandidatesRequestsAndFormatting() throws {
        let (collection, a, b, c) = makeTreeCollection()
        let candidates = RunnerSupport.candidates(in: collection)
        XCTAssertEqual(candidates.map(\.id), [a.id, b.id, c.id])
        XCTAssertEqual(candidates.map(\.name), ["列表A", "分组 / 新建B", "分组 / 子 / 删除C"])
        XCTAssertEqual(candidates.map(\.method), [.get, .post, .delete])
        XCTAssertTrue(candidates.allSatisfy { !$0.isSSE })
        XCTAssertTrue(RunnerSupport.candidates(in: nil).isEmpty)

        // 子集按树顺序展开（与传入集合顺序无关）
        let chosen = RunnerSupport.runnerRequests(in: collection, selectedIDs: [c.id, a.id])
        XCTAssertEqual(chosen.map(\.id), [a.id, c.id])
        XCTAssertEqual(chosen.map(\.name), ["列表A", "分组 / 子 / 删除C"])
        XCTAssertTrue(RunnerSupport.runnerRequests(in: collection, selectedIDs: []).isEmpty)
        XCTAssertTrue(RunnerSupport.runnerRequests(in: nil, selectedIDs: [a.id]).isEmpty)

        XCTAssertEqual(RunnerSupport.clampConcurrency(-5), 1)
        XCTAssertEqual(RunnerSupport.clampConcurrency(0), 1)
        XCTAssertEqual(RunnerSupport.clampConcurrency(4), 4)
        XCTAssertEqual(RunnerSupport.clampConcurrency(32), 32)
        XCTAssertEqual(RunnerSupport.clampConcurrency(999), 32)

        XCTAssertEqual(RunnerSupport.formatDuration(nil), "—")
        XCTAssertEqual(RunnerSupport.formatDuration(0), "0 ms")
        XCTAssertEqual(RunnerSupport.formatDuration(499.6), "500 ms")
        XCTAssertEqual(RunnerSupport.formatDuration(1500), "1.50 s")
        XCTAssertEqual(RunnerSupport.formatDuration(.nan), "—")
        XCTAssertEqual(RunnerSupport.formatByteCount(nil), "—")
        XCTAssertEqual(RunnerSupport.formatByteCount(512), "512 B")
        XCTAssertEqual(RunnerSupport.formatByteCount(2048), "2.0 KB")
        XCTAssertEqual(RunnerSupport.formatPercent(0), "0.0%")
        XCTAssertEqual(RunnerSupport.formatPercent(0.875), "87.5%")
        XCTAssertEqual(RunnerSupport.formatPercent(1), "100.0%")

        let passed = RunnerItemResult(
            index: 0, iterationIndex: 0, requestID: a.id, requestName: a.name, method: .get,
            url: "https://api.test/a", statusCode: 200, durationMs: 12, responseByteCount: 100,
            status: .passed,
            assertions: [
                AssertionOutcome(name: "状态码", kind: .statusEquals, passed: true, message: "通过"),
                AssertionOutcome(name: "字段", kind: .jsonPathEquals, passed: false, message: "不等", actual: "1", expected: "2")
            ]
        )
        XCTAssertEqual(RunnerSupport.assertionSummary(passed), "1/2")
        XCTAssertEqual(RunnerSupport.errorSummary(passed), "")
        XCTAssertEqual(RunnerSupport.statusLabel(.passed), "通过")
        XCTAssertEqual(RunnerSupport.statusLabel(.cancelled), "取消")
        let failed = RunnerItemResult(
            index: 1, iterationIndex: 0, requestID: b.id, requestName: b.name, method: .post,
            url: "https://api.test/b", status: .failed, errorCategory: .network, errorMessage: "网络错误：x"
        )
        XCTAssertEqual(RunnerSupport.assertionSummary(failed), "—")
        XCTAssertEqual(RunnerSupport.errorSummary(failed), "网络错误：x")
        XCTAssertEqual(RunnerSupport.statusLabel(.skipped), "跳过")

        // 状态码分布排序
        let stats = RunnerStats.compute(items: [
            RunnerItemResult(index: 0, iterationIndex: 0, requestID: a.id, requestName: "a", method: .get, url: "u", statusCode: 404, durationMs: 5, status: .failed, errorCategory: .status),
            RunnerItemResult(index: 1, iterationIndex: 0, requestID: b.id, requestName: "b", method: .get, url: "u", statusCode: 200, durationMs: 3, status: .passed),
            RunnerItemResult(index: 2, iterationIndex: 0, requestID: c.id, requestName: "c", method: .get, url: "u", statusCode: 200, durationMs: 4, status: .passed)
        ])
        XCTAssertEqual(RunnerSupport.sortedStatusDistribution(stats).map(\.code), [200, 404])
        XCTAssertEqual(RunnerSupport.sortedStatusDistribution(stats).map(\.count), [2, 1])

        // 数据源解析（CSV / JSON）+ 大小上限
        let csv = try RunnerSupport.parseDataSource(Data("id,name\n1,甲\n".utf8), kind: .csv)
        XCTAssertEqual(csv.columns, ["id", "name"])
        XCTAssertEqual(csv.rowCount, 1)
        let json = try RunnerSupport.parseDataSource(Data("[{\"a\":1}]".utf8), kind: .json)
        XCTAssertEqual(json.columns, ["a"])
        XCTAssertEqual(json.rows.first?["a"], "1")
        XCTAssertThrowsError(try RunnerSupport.parseDataSource(Data(repeating: 0x41, count: RunnerDataSource.maxBytes + 1), kind: .json)) { error in
            XCTAssertEqual(
                error as? RunnerDataError,
                .tooLarge(bytes: RunnerDataSource.maxBytes + 1, limit: RunnerDataSource.maxBytes)
            )
        }

        // 列名摘要
        XCTAssertEqual(RunnerSupport.columnsSummary([]), "")
        XCTAssertEqual(RunnerSupport.columnsSummary(["a", "b"]), "{{a}} · {{b}}")
        XCTAssertEqual(
            RunnerSupport.columnsSummary(["a", "b", "c", "d", "e", "f", "g"]),
            "{{a}} · {{b}} · {{c}} · {{d}} · {{e}} · {{f}} …（共 7 列）"
        )
    }

    func testRunnerStateSummaryText() throws {
        let root = makeTemporaryDirectory()
        let collection = CollectionGroup(name: "状态", items: [
            .request(APIRequest(name: "A", method: .get, url: "https://api.test/a"))
        ])
        try writeCollections([collection], to: root)
        let report = RunnerReport(
            startedAt: Date(timeIntervalSince1970: 100),
            finishedAt: Date(timeIntervalSince1970: 101),
            cancelled: false,
            configuration: RunnerConfiguration(),
            items: [
                RunnerItemResult(index: 0, iterationIndex: 0, requestID: UUID(), requestName: "A", method: .get, url: "u", statusCode: 200, status: .passed)
            ]
        )
        XCTAssertEqual(RunnerRunState.idle.summaryText, "尚未运行")
        XCTAssertFalse(RunnerRunState.idle.isRunning)
        let running = RunnerRunState.running(RunnerProgressSnapshot(done: 1, total: 3, currentName: "A"))
        XCTAssertTrue(running.isRunning)
        XCTAssertEqual(running.summaryText, "运行中 1/3")
        XCTAssertEqual(RunnerRunState.finished(report).summaryText, "已完成：通过 1 / 失败 0 / 跳过 0")
        let cancelledReport = RunnerReport(
            startedAt: report.startedAt,
            finishedAt: report.finishedAt,
            cancelled: true,
            configuration: report.configuration,
            items: [
                RunnerItemResult(index: 0, iterationIndex: 0, requestID: UUID(), requestName: "A", method: .get, url: "u", status: .cancelled)
            ]
        )
        let cancelled = RunnerRunState.cancelled(cancelledReport)
        XCTAssertFalse(cancelled.isRunning)
        XCTAssertEqual(cancelled.summaryText, "已取消：完成 0 / 取消 1")
        XCTAssertEqual(RunnerRunState.failed("没项目").summaryText, "未运行：没项目")
    }

    func testSuggestedExportFilenameIsStableForFixedDate() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let junit = RunnerSupport.suggestedExportFilename(kind: .junit, date: date, calendar: calendar)
        let json = RunnerSupport.suggestedExportFilename(kind: .json, date: date, calendar: calendar)
        XCTAssertTrue(junit.hasPrefix("tRequest-Runner-"), junit)
        XCTAssertTrue(junit.hasSuffix(".xml"), junit)
        XCTAssertTrue(json.hasSuffix(".json"), json)
        XCTAssertEqual(junit.count, "tRequest-Runner-20270115-080000.xml".count)
        XCTAssertEqual(junit.dropFirst("tRequest-Runner-".count).dropLast(".xml".count).count, 15)
    }

    // MARK: - 配置草稿持久化（`.trequest/state.json` 的 runnerDraft）

    private func stateFile(_ root: URL) -> URL {
        root.appendingPathComponent(".trequest/state.json")
    }

    private func savedLocalState(_ root: URL) -> ProjectLocalState? {
        guard let data = try? Data(contentsOf: stateFile(root)) else { return nil }
        return try? JSONCoding.decode(ProjectLocalState.self, from: data)
    }

    func testRunnerDraftPersistsToStateAndRestoresOnReopen() throws {
        let root = makeTemporaryDirectory()
        let (collection, a, _, _) = makeTreeCollection()
        let environment = APIEnvironment(name: "生产", variables: [KeyValueItem(key: "host", value: "prod.test")])
        try writeCollections([collection], environments: [environment], to: root)

        let model = openModel(root)
        model.prepareRunnerDraft()
        model.selectRunnerCollection(collection.id)
        model.runnerSelectedRequestIDs = [a.id]
        model.runnerEnvironmentID = environment.id
        model.runnerConcurrency = 7
        model.runnerStopOnFirstFailure = true

        let saved = try XCTUnwrap(savedLocalState(root)?.runnerDraft, "state.json 应有 runnerDraft")
        XCTAssertEqual(saved.collectionID, collection.id)
        XCTAssertEqual(saved.requestIDs, [a.id])
        XCTAssertEqual(saved.environmentID, environment.id)
        XCTAssertEqual(saved.concurrency, 7)
        XCTAssertTrue(saved.stopOnFirstFailure)

        // 重新打开项目：草稿恢复，且视为已初始化（首次打开面板不再用当前选区覆盖它）。
        let reopened = openModel(root)
        XCTAssertTrue(reopened.runnerDraftInitialized)
        XCTAssertEqual(reopened.runnerSelectedCollectionID, collection.id)
        XCTAssertEqual(reopened.runnerSelectedRequestIDs, [a.id])
        XCTAssertEqual(reopened.runnerEnvironmentID, environment.id)
        XCTAssertEqual(reopened.runnerConcurrency, 7)
        XCTAssertTrue(reopened.runnerStopOnFirstFailure)
    }

    func testRunnerDraftRestoreDropsStaleIDsAndMissingReferences() throws {
        let root = makeTemporaryDirectory()
        let (collection, a, _, _) = makeTreeCollection()
        try writeCollections([collection], to: root)

        // 手写一份「引用了已删除集合 / 请求 / 环境 + 越界并发」的草稿。
        let store = try ProjectStore.loadProject(at: root)
        try store.saveLocalState(ProjectLocalState(
            contextVariables: ["keep": "1"],
            runnerDraft: RunnerDraftState(
                collectionID: UUID(),
                requestIDs: [a.id, UUID()],
                environmentID: UUID(),
                concurrency: 99,
                stopOnFirstFailure: true
            )
        ))

        let model = openModel(root)
        XCTAssertTrue(model.runnerDraftInitialized, "有草稿就视为已初始化")
        XCTAssertNil(model.runnerSelectedCollectionID, "不存在的集合 → nil")
        XCTAssertEqual(model.runnerSelectedRequestIDs, [a.id], "已删掉的请求 id 被过滤，仍存在的保留")
        XCTAssertNil(model.runnerEnvironmentID, "不存在的环境 → nil")
        XCTAssertEqual(model.runnerConcurrency, RunnerConfiguration.defaultConcurrency, "越界并发回退默认")
        XCTAssertTrue(model.runnerStopOnFirstFailure)
        XCTAssertEqual(model.contextVariables, ["keep": "1"], "同一份 state.json 里的上下文不受影响")
    }

    func testRunnerDraftNotWrittenBeforePanelOpened() throws {
        let root = makeTemporaryDirectory()
        let (collection, _, _, _) = makeTreeCollection()
        try writeCollections([collection], to: root)

        let model = openModel(root)
        XCTAssertFalse(model.runnerDraftInitialized)
        // 没打开过面板时改草稿字段不写盘（避免给没配置过的项目塞一份默认草稿）。
        model.runnerConcurrency = 9
        XCTAssertNil(savedLocalState(root)?.runnerDraft, "草稿未初始化时不写盘")

        // 首次打开面板（prepareRunnerDraft）后：草稿初始化 → 之后改字段就落盘。
        model.prepareRunnerDraft()
        XCTAssertTrue(model.runnerDraftInitialized)
        model.runnerConcurrency = 11
        let saved = try XCTUnwrap(savedLocalState(root)?.runnerDraft)
        XCTAssertEqual(saved.concurrency, 11)
        XCTAssertEqual(saved.collectionID, collection.id)
    }

    func testMissingRunnerDraftInStateLeavesDraftUninitializedOnOpen() throws {
        let root = makeTemporaryDirectory()
        let (collection, _, _, _) = makeTreeCollection()
        try writeCollections([collection], to: root)
        let store = try ProjectStore.loadProject(at: root)
        try store.saveLocalState(ProjectLocalState(selectedEnvironmentID: nil, contextVariables: [:]))

        let model = openModel(root)
        XCTAssertFalse(model.runnerDraftInitialized, "旧 state.json 没有草稿 → 首次打开面板再预填")
        XCTAssertEqual(model.runnerConcurrency, RunnerConfiguration.defaultConcurrency)
        XCTAssertNil(model.runnerSelectedCollectionID)
        XCTAssertFalse(model.runnerStopOnFirstFailure)
    }
}
