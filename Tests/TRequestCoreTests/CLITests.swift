import XCTest
@testable import TRequestCore

/// CLI 批量运行器（`trequest run`）单测：参数解析、帮助 / 版本文本、真实 127.0.0.1 本地服务器上的
/// 运行（成功 / 失败 / 断言 / 超时 / 并发 / 数据驱动 / 过滤 / 环境 / 继承 / 导出 / 退出码）。
///
/// 不碰真实 Keychain：凭证来源一律注入临时目录 + `InMemoryMasterKeyProvider` 的空 vault。
final class CLITests: XCTestCase {

    private var servers: [RunnerTestServer] = []
    private var temporaryDirectories: [URL] = []

    override func tearDown() {
        for server in servers {
            server.stop()
        }
        servers = []
        for directory in temporaryDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        temporaryDirectories = []
        super.tearDown()
    }

    // MARK: - 夹具

    /// 线程安全的 stdout / stderr 收集器（运行器进度回调在后台线程打印）。
    private final class OutputCapture: @unchecked Sendable {
        private let lock = NSLock()
        private var outLines: [String] = []
        private var errLines: [String] = []

        func appendOut(_ line: String) {
            lock.lock()
            outLines.append(line)
            lock.unlock()
        }

        func appendErr(_ line: String) {
            lock.lock()
            errLines.append(line)
            lock.unlock()
        }

        var stdout: String {
            lock.lock()
            defer { lock.unlock() }
            return outLines.joined(separator: "\n")
        }

        var stderr: String {
            lock.lock()
            defer { lock.unlock() }
            return errLines.joined(separator: "\n")
        }
    }

    private func makeTemporaryDirectory(_ label: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-cli-\(label)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        temporaryDirectories.append(url)
        return url
    }

    private func startServer(
        delay: @escaping @Sendable (RunnerTestServer.Request) -> TimeInterval = { _ in 0 },
        handler: @escaping @Sendable (RunnerTestServer.Request) -> RunnerTestServer.Response = CLITests.defaultHandler
    ) throws -> RunnerTestServer {
        let server = try RunnerTestServer(delay: delay, handler: handler)
        server.start()
        servers.append(server)
        return server
    }

    private static let defaultHandler: @Sendable (RunnerTestServer.Request) -> RunnerTestServer.Response = { request in
        switch request.path {
        case "/ok":
            return RunnerTestServer.Response(status: 200, headers: ["Content-Type": "application/json"], body: Data("{\"ok\":true}".utf8))
        case "/error":
            return RunnerTestServer.Response(status: 500, body: Data("boom".utf8))
        default:
            if request.path.hasPrefix("/status/"), let code = Int(request.path.dropFirst("/status/".count)) {
                return RunnerTestServer.Response(status: code, body: Data("{\"status\":\(code)}".utf8))
            }
            return RunnerTestServer.Response(status: 200, body: Data("ok".utf8))
        }
    }

    private func request(
        _ name: String,
        _ url: String,
        id: UUID = UUID(),
        headers: [KeyValueItem] = [],
        assertions: [AssertionRule] = [],
        requestMode: RequestMode = .http
    ) -> APIRequest {
        APIRequest(
            id: id,
            name: name,
            method: .get,
            url: url,
            headers: headers,
            assertions: assertions,
            requestMode: requestMode
        )
    }

    /// 建一个临时项目（`project.json` + 可选集合 / 环境 / 本地状态），返回项目根目录。
    private func makeProject(
        name: String = "CLI 测试项目",
        collections: [CollectionGroup] = [],
        environments: [APIEnvironment] = [],
        state: ProjectLocalState? = nil
    ) throws -> URL {
        let root = makeTemporaryDirectory("project").appendingPathComponent("demo", isDirectory: true)
        let store = try ProjectStore.createProject(at: root, name: name, initGit: false)
        for collection in collections {
            try store.save(collection: collection)
        }
        for environment in environments {
            try store.save(environment: environment)
        }
        if let state {
            try store.saveLocalState(state)
        }
        return root
    }

    /// 注入内存 vault 的上下文（不碰真实 Keychain）。
    private func makeContext(
        capture: OutputCapture,
        isTTY: Bool = false,
        credentialProvider: (@Sendable () -> CredentialProviding)? = nil
    ) -> CLIContext {
        let vaultDirectory = makeTemporaryDirectory("vault")
        let vault = CredentialVault(directoryURL: vaultDirectory, keyProvider: InMemoryMasterKeyProvider())
        return CLIContext(
            emitStdout: { capture.appendOut($0) },
            emitStderr: { capture.appendErr($0) },
            isTTY: isTTY,
            installSignalHandlers: false,
            credentialProvider: credentialProvider ?? { vault }
        )
    }

    @discardableResult
    private func runCLI(_ arguments: [String], context: CLIContext) async -> Int32 {
        await CLIRunner.run(arguments: arguments, context: context)
    }

    private func readReport(_ url: URL) throws -> RunnerReport {
        try RunnerJSONExporter.importReport(Data(contentsOf: url))
    }

    private func parse(_ arguments: [String]) throws -> CLIParsedCommand {
        try CLIArgumentParser.parse(arguments: arguments)
    }

    private func runOptions(_ arguments: [String]) throws -> CLIRunOptions {
        let command = try parse(arguments)
        guard case .run(let options) = command else {
            throw CLIUsageError("不是 run 命令：\(command)")
        }
        return options
    }

    private func assertUsageError(_ arguments: [String], containing fragment: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try parse(arguments), file: file, line: line) { error in
            guard let usage = error as? CLIUsageError else {
                return XCTFail("应为 CLIUsageError，实际 \(error)", file: file, line: line)
            }
            XCTAssertTrue(usage.message.contains(fragment), "错误信息应包含「\(fragment)」：\(usage.message)", file: file, line: line)
        }
    }

    // MARK: - 参数解析

    func testParseEmptyArgumentsShowsGeneralHelp() throws {
        XCTAssertEqual(try parse([]), .help(.general))
    }

    func testParseMinimalRunUsesDefaults() throws {
        let options = try runOptions(["run", "/tmp/demo"])
        XCTAssertEqual(options.projectPath, "/tmp/demo")
        XCTAssertEqual(options.concurrency, 4)
        XCTAssertNil(options.timeout)
        XCTAssertNil(options.collectionFilter)
        XCTAssertNil(options.environmentName)
        XCTAssertFalse(options.noEnvironment)
        XCTAssertNil(options.dataPath)
        XCTAssertNil(options.junitPath)
        XCTAssertNil(options.jsonPath)
        XCTAssertFalse(options.stopOnFirstFailure)
        XCTAssertFalse(options.quiet)
        XCTAssertFalse(options.verbose)
        XCTAssertFalse(options.noColor)
        XCTAssertTrue(options.requestFilters.isEmpty)
    }

    func testParseAllFlags() throws {
        let options = try runOptions([
            "run",
            "--collection", "集合 A",
            "--request", "登录",
            "--request", "下单, 支付",
            "--env", "预发",
            "--data", "rows.csv",
            "--concurrency", "8",
            "--stop-on-first-failure",
            "--timeout", "12.5",
            "--junit", "out/junit.xml",
            "--json", "out/report.json",
            "--verbose",
            "--no-color",
            "/tmp/project",
        ])
        XCTAssertEqual(options.projectPath, "/tmp/project")
        XCTAssertEqual(options.collectionFilter, "集合 A")
        XCTAssertEqual(options.requestFilters, ["登录", "下单", "支付"])
        XCTAssertEqual(options.environmentName, "预发")
        XCTAssertEqual(options.dataPath, "rows.csv")
        XCTAssertEqual(options.concurrency, 8)
        XCTAssertTrue(options.stopOnFirstFailure)
        XCTAssertEqual(options.timeout, 12.5)
        XCTAssertEqual(options.junitPath, "out/junit.xml")
        XCTAssertEqual(options.jsonPath, "out/report.json")
        XCTAssertTrue(options.verbose)
        XCTAssertTrue(options.noColor)
        XCTAssertFalse(options.quiet)
    }

    func testParseEqualsForm() throws {
        let options = try runOptions([
            "run", "/tmp/p",
            "--env=prod",
            "--timeout=3",
            "--concurrency=2",
            "--request=a,b",
            "--json=out.json",
            "--collection=core",
            "--data=rows.json",
            "--junit=out.xml",
        ])
        XCTAssertEqual(options.projectPath, "/tmp/p")
        XCTAssertEqual(options.environmentName, "prod")
        XCTAssertEqual(options.timeout, 3)
        XCTAssertEqual(options.concurrency, 2)
        XCTAssertEqual(options.requestFilters, ["a", "b"])
        XCTAssertEqual(options.jsonPath, "out.json")
        XCTAssertEqual(options.collectionFilter, "core")
        XCTAssertEqual(options.dataPath, "rows.json")
        XCTAssertEqual(options.junitPath, "out.xml")
    }

    func testParseNoEnvAndBooleanFlags() throws {
        let options = try runOptions(["run", "--no-env", "--quiet", "--stop-on-first-failure", "--no-color", "/p"])
        XCTAssertTrue(options.noEnvironment)
        XCTAssertNil(options.environmentName)
        XCTAssertTrue(options.quiet)
        XCTAssertTrue(options.stopOnFirstFailure)
        XCTAssertTrue(options.noColor)
        XCTAssertEqual(options.projectPath, "/p")
    }

    func testParseUnknownFlagThrows() {
        assertUsageError(["run", "/p", "--bogus"], containing: "--bogus")
        assertUsageError(["run", "--bogus", "/p"], containing: "--bogus")
        assertUsageError(["run", "-x", "/p"], containing: "-x")
        assertUsageError(["run", "/p", "--quiet=1"], containing: "--quiet")
    }

    func testParseMissingValueThrows() {
        assertUsageError(["run", "/p", "--env"], containing: "--env")
        assertUsageError(["run", "/p", "--collection="], containing: "--collection")
        assertUsageError(["run", "/p", "--data"], containing: "--data")
        assertUsageError(["run", "/p", "--concurrency"], containing: "--concurrency")
        assertUsageError(["run", "/p", "--timeout"], containing: "--timeout")
        assertUsageError(["run", "/p", "--request"], containing: "--request")
        assertUsageError(["run", "/p", "--request= , "], containing: "--request")
    }

    func testParseDuplicateSingleValueFlagThrows() {
        assertUsageError(["run", "/p", "--env", "a", "--env", "b"], containing: "重复")
        assertUsageError(["run", "/p", "--collection", "a", "--collection=b"], containing: "重复")
        assertUsageError(["run", "/p", "--timeout", "1", "--timeout", "2"], containing: "重复")
        assertUsageError(["run", "/p", "--json", "a.json", "--json", "b.json"], containing: "重复")
    }

    func testParseConcurrencyValidation() throws {
        XCTAssertEqual(try runOptions(["run", "/p", "--concurrency", "1"]).concurrency, 1)
        XCTAssertEqual(try runOptions(["run", "/p", "--concurrency", "32"]).concurrency, 32)
        assertUsageError(["run", "/p", "--concurrency", "0"], containing: "1–32")
        assertUsageError(["run", "/p", "--concurrency", "33"], containing: "1–32")
        assertUsageError(["run", "/p", "--concurrency", "abc"], containing: "整数")
        assertUsageError(["run", "/p", "--concurrency", "4.5"], containing: "整数")
    }

    func testParseTimeoutValidation() throws {
        XCTAssertEqual(try runOptions(["run", "/p", "--timeout", "0.5"]).timeout, 0.5)
        assertUsageError(["run", "/p", "--timeout", "0"], containing: "正数")
        assertUsageError(["run", "/p", "--timeout", "-1"], containing: "正数")
        assertUsageError(["run", "/p", "--timeout", "abc"], containing: "正数")
    }

    func testParseConflictingFlagsThrow() {
        assertUsageError(["run", "/p", "--env", "prod", "--no-env"], containing: "--no-env")
        assertUsageError(["run", "/p", "--quiet", "--verbose"], containing: "--verbose")
    }

    func testParsePositionalValidation() {
        assertUsageError(["run"], containing: "缺少项目目录")
        assertUsageError(["run", "--env", "prod"], containing: "缺少项目目录")
        assertUsageError(["run", "/a", "/b"], containing: "只能指定一个项目目录")
    }

    func testParseDoubleDashTreatsRestAsPositional() throws {
        let options = try runOptions(["run", "--no-color", "--", "--weird-dir"])
        XCTAssertEqual(options.projectPath, "--weird-dir")
        XCTAssertTrue(options.noColor)
    }

    func testParseOptionsMayFollowPositional() throws {
        let options = try runOptions(["run", "/p", "--env", "prod", "--quiet"])
        XCTAssertEqual(options.projectPath, "/p")
        XCTAssertEqual(options.environmentName, "prod")
        XCTAssertTrue(options.quiet)
    }

    func testParseHelp() throws {
        XCTAssertEqual(try parse(["run", "--help"]), .help(.run))
        XCTAssertEqual(try parse(["run", "-h"]), .help(.run))
        XCTAssertEqual(try parse(["run", "/p", "--help"]), .help(.run))
        XCTAssertEqual(try parse(["run", "--bogus", "--help"]), .help(.run), "--help 优先于其它参数错误")
        XCTAssertEqual(try parse(["--help"]), .help(.general))
        XCTAssertEqual(try parse(["-h"]), .help(.general))
        XCTAssertEqual(try parse(["help"]), .help(.general))
        XCTAssertEqual(try parse(["help", "run"]), .help(.run))
        assertUsageError(["help", "nope"], containing: "未知的帮助主题")
    }

    func testParseVersion() throws {
        XCTAssertEqual(try parse(["--version"]), .version)
        XCTAssertEqual(try parse(["version"]), .version)
    }

    func testParseUnknownSubcommandThrows() {
        assertUsageError(["frobnicate"], containing: "未知子命令")
        assertUsageError(["--bogus"], containing: "未知选项")
    }

    func testHelpTextContainsKeyLines() {
        let general = CLIArgumentParser.helpLines(.general).joined(separator: "\n")
        XCTAssertTrue(general.contains("trequest run <项目目录>"))
        XCTAssertTrue(general.contains("--version"))
        XCTAssertTrue(general.contains("退出码"))
        XCTAssertTrue(general.contains("2  用法或环境错误"))

        let run = CLIArgumentParser.helpLines(.run).joined(separator: "\n")
        XCTAssertTrue(run.contains("用法："))
        for flag in [
            "--collection", "--request", "--env", "--no-env", "--data", "--concurrency",
            "--stop-on-first-failure", "--timeout", "--junit", "--json", "--quiet", "--verbose",
            "--no-color", "--help",
        ] {
            XCTAssertTrue(run.contains(flag), "run 帮助缺少 \(flag)")
        }
        XCTAssertTrue(run.contains("退出码"))
        XCTAssertTrue(run.contains("1–32"))
    }

    func testVersionText() {
        XCTAssertEqual(CLIVersionInfo.text(version: "0.1.0", build: "1"), "tRequest 0.1.0 (build 1)")
        XCTAssertEqual(CLIVersionInfo.text(version: "0.1.0", build: nil), "tRequest 0.1.0")
        XCTAssertEqual(CLIVersionInfo.text(version: nil, build: "7"), "tRequest (build 7)")
        XCTAssertTrue(CLIVersionInfo.text(version: nil, build: nil).contains("开发构建"))
    }

    func testDisplayWidthAndPadding() {
        XCTAssertEqual(CLIText.displayWidth("abc"), 3)
        XCTAssertEqual(CLIText.displayWidth("中文"), 4)
        XCTAssertEqual(CLIText.displayWidth("a中b"), 4)
        XCTAssertEqual(CLIText.padRight("中文", to: 6), "中文  ")
        XCTAssertEqual(CLIText.padRight("abcdef", to: 3), "abcdef")
        XCTAssertEqual(CLIText.formatDuration(123.4), "123 ms")
        XCTAssertEqual(CLIText.formatDuration(1500), "1.50 s")
        XCTAssertEqual(CLIText.formatDuration(nil), "—")
        XCTAssertEqual(CLIText.formatPercent(0.8333), "83.3%")
    }

    // MARK: - 运行：基本结果与退出码

    func testRunSuccessExitZeroAndSummary() async throws {
        let server = try startServer()
        let collection = CollectionGroup(name: "主集合", items: [
            .request(request("ok1", "\(server.baseURL)/ok")),
            .request(request("ok2", "\(server.baseURL)/ok")),
        ])
        let project = try makeProject(collections: [collection])

        let capture = OutputCapture()
        let code = await runCLI(["run", project.path], context: makeContext(capture: capture))

        XCTAssertEqual(code, 0)
        let stdout = capture.stdout
        XCTAssertTrue(stdout.contains("✓ ok1"), stdout)
        XCTAssertTrue(stdout.contains("✓ ok2"), stdout)
        XCTAssertTrue(stdout.contains("[200]"), stdout)
        XCTAssertTrue(stdout.contains("总数 2 · 通过 2 · 失败 0 · 跳过 0 · 取消 0"), stdout)
        XCTAssertTrue(stdout.contains("成功率 100.0%（通过 2 / 执行 2）"), stdout)
        XCTAssertTrue(stdout.contains("p70"), stdout)
        XCTAssertTrue(stdout.contains("p95"), stdout)
        XCTAssertTrue(stdout.contains("状态码分布 200×2"), stdout)
        XCTAssertTrue(stdout.contains("最慢 2 项"), stdout)
        XCTAssertEqual(capture.stderr, "", "成功运行不应有 stderr 输出：\(capture.stderr)")
    }

    func testRunFailureExitOne() async throws {
        let server = try startServer()
        let collection = CollectionGroup(name: "主集合", items: [
            .request(request("ok", "\(server.baseURL)/ok")),
            .request(request("error", "\(server.baseURL)/error")),
        ])
        let project = try makeProject(collections: [collection])

        let capture = OutputCapture()
        let code = await runCLI(["run", project.path], context: makeContext(capture: capture))

        XCTAssertEqual(code, 1)
        let stdout = capture.stdout
        XCTAssertTrue(stdout.contains("✗ error"), stdout)
        XCTAssertTrue(stdout.contains("[500]"), stdout)
        XCTAssertTrue(stdout.contains("总数 2 · 通过 1 · 失败 1 · 跳过 0 · 取消 0"), stdout)
        XCTAssertTrue(stdout.contains("状态码分布 200×1 · 500×1"), stdout)
        XCTAssertTrue(stdout.contains("错误分类 status×1"), stdout)
        XCTAssertEqual(capture.stderr, "", "运行完成（退出码 1）不算错误输出：\(capture.stderr)")
    }

    func testRunAssertionFailureVerbose() async throws {
        let server = try startServer()
        let failing = request("assert-fail", "\(server.baseURL)/ok", assertions: [AssertionRule(type: .statusEquals, status: 201)])
        let passing = request("assert-pass", "\(server.baseURL)/ok", assertions: [AssertionRule(type: .statusEquals, status: 200)])
        let project = try makeProject(collections: [CollectionGroup(name: "断言", items: [.request(failing), .request(passing)])])

        let capture = OutputCapture()
        let code = await runCLI(["run", project.path, "--verbose"], context: makeContext(capture: capture))

        XCTAssertEqual(code, 1)
        let stdout = capture.stdout
        XCTAssertTrue(stdout.contains("✗ assert-fail"), stdout)
        XCTAssertTrue(stdout.contains("✓ assert-pass"), stdout)
        XCTAssertTrue(stdout.contains("断言「"), stdout)
        XCTAssertTrue(stdout.contains("失败"), stdout)
        XCTAssertTrue(stdout.contains("错误：断言未通过"), stdout)
        XCTAssertTrue(stdout.contains("通过"), stdout)
        XCTAssertTrue(stdout.contains("总数 2 · 通过 1 · 失败 1"), stdout)
        XCTAssertTrue(stdout.contains("错误分类 assertion×1"), stdout)
    }

    func testRunTimeoutExitOne() async throws {
        let server = try startServer(delay: { request in request.path == "/slow" ? 1.5 : 0 })
        let project = try makeProject(collections: [CollectionGroup(name: "超时", items: [
            .request(request("slow", "\(server.baseURL)/slow")),
        ])])
        let jsonURL = makeTemporaryDirectory("out").appendingPathComponent("report.json")

        let capture = OutputCapture()
        let code = await runCLI(
            ["run", project.path, "--timeout", "0.3", "--json", jsonURL.path],
            context: makeContext(capture: capture)
        )

        XCTAssertEqual(code, 1)
        XCTAssertTrue(capture.stdout.contains("✗ slow"), capture.stdout)
        let report = try readReport(jsonURL)
        XCTAssertEqual(report.items.map(\.status), [.failed])
        XCTAssertEqual(report.items.first?.errorCategory, .timeout)
        XCTAssertEqual(report.configuration.perRequestTimeout, 0.3, accuracy: 0.0001)
        XCTAssertEqual(report.stats.timeoutCount, 1)
    }

    func testRunStopOnFirstFailureSkipsRemaining() async throws {
        let server = try startServer()
        let project = try makeProject(collections: [CollectionGroup(name: "停", items: [
            .request(request("first-fail", "\(server.baseURL)/error")),
            .request(request("second", "\(server.baseURL)/ok")),
            .request(request("third", "\(server.baseURL)/ok")),
        ])])
        let jsonURL = makeTemporaryDirectory("out").appendingPathComponent("report.json")

        let capture = OutputCapture()
        let code = await runCLI(
            ["run", project.path, "--concurrency", "1", "--stop-on-first-failure", "--json", jsonURL.path],
            context: makeContext(capture: capture)
        )

        XCTAssertEqual(code, 1)
        XCTAssertTrue(capture.stdout.contains("总数 3 · 通过 0 · 失败 1 · 跳过 2 · 取消 0"), capture.stdout)
        let report = try readReport(jsonURL)
        XCTAssertEqual(report.items.map(\.status), [.failed, .skipped, .skipped])
        XCTAssertEqual(report.items[1].skipReason, Runner.stoppedByFailureSkipReason)
    }

    func testRunConcurrencyOptionRespected() async throws {
        let server = try startServer(delay: { _ in 0.25 })
        var items: [CollectionItem] = []
        for index in 0..<4 {
            items.append(.request(request("slow-\(index)", "\(server.baseURL)/ok")))
        }
        let project = try makeProject(collections: [CollectionGroup(name: "并发", items: items)])
        let jsonURL = makeTemporaryDirectory("out").appendingPathComponent("report.json")

        let capture = OutputCapture()
        let code = await runCLI(
            ["run", project.path, "--concurrency", "2", "--json", jsonURL.path],
            context: makeContext(capture: capture)
        )

        XCTAssertEqual(code, 0)
        let report = try readReport(jsonURL)
        XCTAssertEqual(report.configuration.concurrency, 2)
        XCTAssertEqual(report.items.count, 4)
        XCTAssertLessThanOrEqual(server.peakConcurrent, 2, "服务端同时在途请求不应超过 --concurrency 2")
        XCTAssertGreaterThanOrEqual(server.peakConcurrent, 1)
    }

    func testRunSkippedOnlyExitsZero() async throws {
        let server = try startServer()
        let sse = request("stream", "\(server.baseURL)/ok", requestMode: .sse)
        let ok = request("plain", "\(server.baseURL)/ok")
        let project = try makeProject(collections: [CollectionGroup(name: "跳过", items: [.request(sse), .request(ok)])])
        let jsonURL = makeTemporaryDirectory("out").appendingPathComponent("report.json")

        let capture = OutputCapture()
        let code = await runCLI(["run", project.path, "--json", jsonURL.path], context: makeContext(capture: capture))

        XCTAssertEqual(code, 0, "只有跳过项不算失败")
        XCTAssertTrue(capture.stdout.contains("总数 2 · 通过 1 · 失败 0 · 跳过 1 · 取消 0"), capture.stdout)
        XCTAssertTrue(capture.stdout.contains("跳过"), capture.stdout)
        let report = try readReport(jsonURL)
        XCTAssertEqual(report.items.map(\.status), [.skipped, .passed])
        XCTAssertEqual(report.items.first?.skipReason, Runner.sseSkipReason)
    }

    func testRunQuietSuppressesPerItemOutput() async throws {
        let server = try startServer()
        let project = try makeProject(collections: [CollectionGroup(name: "安静", items: [
            .request(request("ok", "\(server.baseURL)/ok")),
            .request(request("error", "\(server.baseURL)/error")),
        ])])

        let capture = OutputCapture()
        let code = await runCLI(["run", project.path, "--quiet"], context: makeContext(capture: capture))

        XCTAssertEqual(code, 1)
        let stdout = capture.stdout
        XCTAssertFalse(stdout.contains("✓ ok"), stdout)
        XCTAssertFalse(stdout.contains("✗ error"), stdout)
        XCTAssertTrue(stdout.contains("汇总"), stdout)
        XCTAssertTrue(stdout.contains("总数 2 · 通过 1 · 失败 1"), stdout)
    }

    func testRunColorOnlyWhenTTYAndNotDisabled() async throws {
        let server = try startServer()
        let project = try makeProject(collections: [CollectionGroup(name: "颜色", items: [
            .request(request("ok", "\(server.baseURL)/ok")),
        ])])

        let plain = OutputCapture()
        let plainCode = await runCLI(["run", project.path], context: makeContext(capture: plain, isTTY: false))
        XCTAssertEqual(plainCode, 0)
        XCTAssertFalse(plain.stdout.contains("\u{1B}["), "非终端输出不应带 ANSI 颜色：\(plain.stdout)")

        let tty = OutputCapture()
        let ttyCode = await runCLI(["run", project.path], context: makeContext(capture: tty, isTTY: true))
        XCTAssertEqual(ttyCode, 0)
        XCTAssertTrue(tty.stdout.contains("\u{1B}[32m✓"), "终端输出应带绿色 ✓：\(tty.stdout)")

        let noColor = OutputCapture()
        let noColorCode = await runCLI(["run", project.path, "--no-color"], context: makeContext(capture: noColor, isTTY: true))
        XCTAssertEqual(noColorCode, 0)
        XCTAssertFalse(noColor.stdout.contains("\u{1B}["), "--no-color 应关闭颜色：\(noColor.stdout)")
    }

    // MARK: - 运行：过滤 / 环境 / 继承

    func testRunCollectionFilterByNameAndID() async throws {
        let server = try startServer()
        let collectionA = CollectionGroup(name: "集合A", items: [.request(request("a-ok", "\(server.baseURL)/ok"))])
        let collectionB = CollectionGroup(name: "集合B", items: [.request(request("b-ok", "\(server.baseURL)/ok"))])
        let project = try makeProject(collections: [collectionA, collectionB])
        let outDir = makeTemporaryDirectory("out")

        // 按名称
        let byNameJSON = outDir.appendingPathComponent("by-name.json")
        let captureName = OutputCapture()
        let nameCode = await runCLI(
            ["run", project.path, "--collection", "集合B", "--json", byNameJSON.path],
            context: makeContext(capture: captureName)
        )
        XCTAssertEqual(nameCode, 0)
        let nameReport = try readReport(byNameJSON)
        XCTAssertEqual(nameReport.items.map(\.requestName), ["b-ok"])
        XCTAssertFalse(captureName.stdout.contains("a-ok"), captureName.stdout)

        // 按 id
        let byIDJSON = outDir.appendingPathComponent("by-id.json")
        let captureID = OutputCapture()
        let idCode = await runCLI(
            ["run", project.path, "--collection", collectionA.id.uuidString, "--json", byIDJSON.path],
            context: makeContext(capture: captureID)
        )
        XCTAssertEqual(idCode, 0)
        let idReport = try readReport(byIDJSON)
        XCTAssertEqual(idReport.items.map(\.requestName), ["a-ok"])

        // 找不到
        let missing = OutputCapture()
        let missingCode = await runCLI(
            ["run", project.path, "--collection", "不存在的集合"],
            context: makeContext(capture: missing)
        )
        XCTAssertEqual(missingCode, 2)
        XCTAssertTrue(missing.stderr.contains("找不到集合：不存在的集合"), missing.stderr)
        XCTAssertEqual(missing.stdout, "")
    }

    func testRunRequestFilterByNameOrID() async throws {
        let server = try startServer()
        let loginID = UUID()
        let collection = CollectionGroup(name: "流程", items: [
            .request(request("登录", "\(server.baseURL)/ok", id: loginID)),
            .request(request("下单", "\(server.baseURL)/ok")),
            .request(request("支付", "\(server.baseURL)/ok")),
        ])
        let project = try makeProject(collections: [collection])
        let outDir = makeTemporaryDirectory("out")

        // 多次 --request，按集合树顺序输出
        let repeatedJSON = outDir.appendingPathComponent("repeated.json")
        let capture = OutputCapture()
        let code = await runCLI(
            ["run", project.path, "--request", "支付", "--request", "下单", "--json", repeatedJSON.path],
            context: makeContext(capture: capture)
        )
        XCTAssertEqual(code, 0)
        XCTAssertEqual(try readReport(repeatedJSON).items.map(\.requestName), ["下单", "支付"])

        // 逗号分隔
        let commaJSON = outDir.appendingPathComponent("comma.json")
        let captureComma = OutputCapture()
        let commaCode = await runCLI(
            ["run", project.path, "--request", "登录,支付", "--json", commaJSON.path],
            context: makeContext(capture: captureComma)
        )
        XCTAssertEqual(commaCode, 0)
        XCTAssertEqual(try readReport(commaJSON).items.map(\.requestName), ["登录", "支付"])

        // 按请求 id
        let idJSON = outDir.appendingPathComponent("id.json")
        let captureID = OutputCapture()
        let idCode = await runCLI(
            ["run", project.path, "--request", loginID.uuidString, "--json", idJSON.path],
            context: makeContext(capture: captureID)
        )
        XCTAssertEqual(idCode, 0)
        XCTAssertEqual(try readReport(idJSON).items.map(\.requestName), ["登录"])

        // 无匹配 → 退出码 2
        let missing = OutputCapture()
        let missingCode = await runCLI(
            ["run", project.path, "--request", "不存在"],
            context: makeContext(capture: missing)
        )
        XCTAssertEqual(missingCode, 2)
        XCTAssertTrue(missing.stderr.contains("没有匹配的请求：不存在"), missing.stderr)
    }

    func testRunEnvironmentResolution() async throws {
        let server = try startServer()
        let environment = APIEnvironment(name: "测试环境", variables: [KeyValueItem(key: "baseUrl", value: server.baseURL)])
        let project = try makeProject(
            collections: [CollectionGroup(name: "环境", items: [
                .request(request("ok", "{{baseUrl}}/ok")),
            ])],
            environments: [environment]
        )

        // 没有选中环境 → {{baseUrl}} 解析不了 → 失败，退出码 1
        let noEnv = OutputCapture()
        let noEnvCode = await runCLI(["run", project.path], context: makeContext(capture: noEnv))
        XCTAssertEqual(noEnvCode, 1)
        XCTAssertTrue(noEnv.stdout.contains("✗ ok"), noEnv.stdout)

        // --env 名称
        let byName = OutputCapture()
        let byNameCode = await runCLI(["run", project.path, "--env", "测试环境"], context: makeContext(capture: byName))
        XCTAssertEqual(byNameCode, 0, byName.stdout)
        XCTAssertTrue(byName.stdout.contains("✓ ok"), byName.stdout)

        // --env id
        let byID = OutputCapture()
        let byIDCode = await runCLI(["run", project.path, "--env", environment.id.uuidString], context: makeContext(capture: byID))
        XCTAssertEqual(byIDCode, 0, byID.stdout)

        // 找不到 → 退出码 2
        let missing = OutputCapture()
        let missingCode = await runCLI(["run", project.path, "--env", "没有这个环境"], context: makeContext(capture: missing))
        XCTAssertEqual(missingCode, 2)
        XCTAssertTrue(missing.stderr.contains("找不到环境：没有这个环境"), missing.stderr)
    }

    func testRunDefaultsToSelectedEnvironmentFromStateAndHonorsNoEnv() async throws {
        let server = try startServer()
        let environment = APIEnvironment(name: "本地", variables: [KeyValueItem(key: "baseUrl", value: server.baseURL)])
        let project = try makeProject(
            collections: [CollectionGroup(name: "环境", items: [.request(request("ok", "{{baseUrl}}/ok"))])],
            environments: [environment],
            state: ProjectLocalState(selectedEnvironmentID: environment.id)
        )

        // state.json 里选中的环境 → 不传 --env 也生效
        let selected = OutputCapture()
        let selectedCode = await runCLI(["run", project.path], context: makeContext(capture: selected))
        XCTAssertEqual(selectedCode, 0, selected.stdout)
        XCTAssertTrue(selected.stdout.contains("✓ ok"), selected.stdout)

        // --no-env 强制无环境 → 变量解析失败 → 退出码 1
        let forced = OutputCapture()
        let forcedCode = await runCLI(["run", project.path, "--no-env"], context: makeContext(capture: forced))
        XCTAssertEqual(forcedCode, 1)
        XCTAssertTrue(forced.stdout.contains("✗ ok"), forced.stdout)
    }

    func testRunAppliesCollectionInheritanceHeaders() async throws {
        let server = try startServer()
        let collection = CollectionGroup(
            name: "继承",
            items: [.request(request("inherited", "\(server.baseURL)/ok"))],
            headers: [KeyValueItem(key: "X-Collection", value: "from-collection")]
        )
        let project = try makeProject(collections: [collection])

        let capture = OutputCapture()
        let code = await runCLI(["run", project.path], context: makeContext(capture: capture))

        XCTAssertEqual(code, 0, capture.stdout)
        let received = try XCTUnwrap(server.requests.first { $0.path == "/ok" })
        XCTAssertEqual(received.headers["x-collection"], "from-collection", "集合级默认请求头应通过继承生效")
    }

    func testRunUsesContextVariablesFromLocalState() async throws {
        let server = try startServer()
        let project = try makeProject(
            collections: [CollectionGroup(name: "上下文", items: [
                .request(request("ctx", "\(server.baseURL)/ok", headers: [KeyValueItem(key: "X-Token", value: "{{token}}")])),
            ])],
            state: ProjectLocalState(contextVariables: ["token": "abc123"])
        )

        let capture = OutputCapture()
        let code = await runCLI(["run", project.path], context: makeContext(capture: capture))

        XCTAssertEqual(code, 0, capture.stdout)
        let received = try XCTUnwrap(server.requests.first { $0.path == "/ok" })
        XCTAssertEqual(received.headers["x-token"], "abc123")
    }

    func testRunDoesNotUseOrWriteProjectCookieJar() async throws {
        let server = try startServer()
        let project = try makeProject(collections: [CollectionGroup(name: "Cookie", items: [
            .request(request("ok", "\(server.baseURL)/ok")),
        ])])
        let store = try ProjectStore.loadProject(at: project)
        let jar = CookieJar()
        jar.store(setCookieHeaders: ["sid=from-project; Path=/"], for: URL(string: "\(server.baseURL)/")!)
        try jar.save(to: store.cookieJarFileURL)
        let before = try Data(contentsOf: store.cookieJarFileURL)

        let capture = OutputCapture()
        let code = await runCLI(["run", project.path], context: makeContext(capture: capture))

        XCTAssertEqual(code, 0, capture.stdout)
        let received = try XCTUnwrap(server.requests.first { $0.path == "/ok" })
        XCTAssertNil(received.headers["cookie"], "命令行默认不带 Cookie Jar，不应发送项目 cookies.json 里的 cookie")
        XCTAssertEqual(try Data(contentsOf: store.cookieJarFileURL), before, "命令行不应改写项目 cookies.json")
    }

    // MARK: - 运行：数据驱动

    func testRunDataSourceCSV() async throws {
        let server = try startServer()
        let project = try makeProject(collections: [CollectionGroup(name: "数据", items: [
            .request(request("by-code", "\(server.baseURL)/status/{{code}}")),
        ])])
        let csvURL = makeTemporaryDirectory("data").appendingPathComponent("rows.csv")
        try Data("code\n200\n404\n".utf8).write(to: csvURL)
        let jsonURL = makeTemporaryDirectory("out").appendingPathComponent("report.json")

        let capture = OutputCapture()
        let code = await runCLI(
            ["run", project.path, "--data", csvURL.path, "--concurrency", "1", "--json", jsonURL.path],
            context: makeContext(capture: capture)
        )

        XCTAssertEqual(code, 1, "第 2 行 404 不在成功范围")
        let report = try readReport(jsonURL)
        XCTAssertEqual(report.items.count, 2, "2 行数据 × 1 条请求")
        XCTAssertEqual(report.items.map(\.iterationIndex), [0, 1])
        XCTAssertEqual(report.items.map(\.statusCode), [200, 404])
        XCTAssertEqual(report.items.map(\.status), [.passed, .failed])
        XCTAssertTrue(capture.stdout.contains("[行 2]"), capture.stdout)
        XCTAssertTrue(capture.stdout.contains("总数 2 · 通过 1 · 失败 1"), capture.stdout)
    }

    func testRunDataSourceJSON() async throws {
        let server = try startServer()
        let project = try makeProject(collections: [CollectionGroup(name: "数据", items: [
            .request(request("by-code", "\(server.baseURL)/status/{{code}}")),
        ])])
        let jsonDataURL = makeTemporaryDirectory("data").appendingPathComponent("rows.json")
        try Data("[{\"code\":200},{\"code\":201}]".utf8).write(to: jsonDataURL)

        let capture = OutputCapture()
        let code = await runCLI(
            ["run", project.path, "--data", jsonDataURL.path, "--concurrency", "1"],
            context: makeContext(capture: capture)
        )

        XCTAssertEqual(code, 0, capture.stdout)
        XCTAssertTrue(capture.stdout.contains("总数 2 · 通过 2 · 失败 0"), capture.stdout)
    }

    func testRunBadDataSourceExitsTwo() async throws {
        let server = try startServer()
        let project = try makeProject(collections: [CollectionGroup(name: "数据", items: [
            .request(request("ok", "\(server.baseURL)/ok")),
        ])])
        let dataDirectory = makeTemporaryDirectory("data")

        // 重复表头 → 解析失败
        let duplicate = dataDirectory.appendingPathComponent("duplicate.csv")
        try Data("code,code\n1,2\n".utf8).write(to: duplicate)
        let captureDuplicate = OutputCapture()
        let duplicateCode = await runCLI(
            ["run", project.path, "--data", duplicate.path],
            context: makeContext(capture: captureDuplicate)
        )
        XCTAssertEqual(duplicateCode, 2)
        XCTAssertTrue(captureDuplicate.stderr.contains("数据源解析失败"), captureDuplicate.stderr)

        // 文件不存在
        let captureMissing = OutputCapture()
        let missingCode = await runCLI(
            ["run", project.path, "--data", dataDirectory.appendingPathComponent("nope.csv").path],
            context: makeContext(capture: captureMissing)
        )
        XCTAssertEqual(missingCode, 2)
        XCTAssertTrue(captureMissing.stderr.contains("数据源文件不存在"), captureMissing.stderr)

        // 只有表头没有数据行
        let headerOnly = dataDirectory.appendingPathComponent("header.csv")
        try Data("code\n".utf8).write(to: headerOnly)
        let captureHeaderOnly = OutputCapture()
        let headerOnlyCode = await runCLI(
            ["run", project.path, "--data", headerOnly.path],
            context: makeContext(capture: captureHeaderOnly)
        )
        XCTAssertEqual(headerOnlyCode, 2)
        XCTAssertTrue(captureHeaderOnly.stderr.contains("没有数据行"), captureHeaderOnly.stderr)
    }

    // MARK: - 报告导出

    func testRunWritesJUnitAndJSONReports() async throws {
        let server = try startServer()
        let project = try makeProject(collections: [CollectionGroup(name: "导出", items: [
            .request(request("ok", "\(server.baseURL)/ok")),
            .request(request("error", "\(server.baseURL)/error")),
        ])])
        let outDirectory = makeTemporaryDirectory("out").appendingPathComponent("nested/reports")
        let junitURL = outDirectory.appendingPathComponent("junit.xml")
        let jsonURL = outDirectory.appendingPathComponent("report.json")

        let capture = OutputCapture()
        let code = await runCLI(
            ["run", project.path, "--concurrency", "1", "--junit", junitURL.path, "--json", jsonURL.path],
            context: makeContext(capture: capture)
        )

        XCTAssertEqual(code, 1)
        XCTAssertTrue(capture.stdout.contains("JUnit 报告已写入："), capture.stdout)
        XCTAssertTrue(capture.stdout.contains("JSON 报告已写入："), capture.stdout)

        // JUnit：文件存在、XML 合法、含 testsuite / testcase
        let junitData = try Data(contentsOf: junitURL)
        let junitText = String(decoding: junitData, as: UTF8.self)
        XCTAssertTrue(junitText.contains("<testsuites"))
        XCTAssertTrue(junitText.contains("<testsuite "))
        XCTAssertTrue(junitText.contains("tests=\"2\""))
        XCTAssertTrue(junitText.contains("<testcase name=\"ok\""), junitText)
        XCTAssertTrue(junitText.contains("<testcase name=\"error\""), junitText)
        XCTAssertTrue(XMLParser(data: junitData).parse(), "JUnit XML 应能解析")

        // JSON：回环成 RunnerReport
        let report = try readReport(jsonURL)
        XCTAssertEqual(report.items.map(\.requestName), ["ok", "error"])
        XCTAssertEqual(report.items.map(\.status), [.passed, .failed])
        XCTAssertEqual(report.configuration.concurrency, 1)
        XCTAssertEqual(report.stats.total, 2)
        XCTAssertEqual(report.stats.failed, 1)
    }

    func testRunExportWriteFailureExitsThree() async throws {
        let server = try startServer()
        let project = try makeProject(collections: [CollectionGroup(name: "导出", items: [
            .request(request("ok", "\(server.baseURL)/ok")),
        ])])
        // 父路径是一个普通文件 → 建目录失败 → 写报告中失败
        let blocker = makeTemporaryDirectory("out").appendingPathComponent("plain-file")
        try Data("x".utf8).write(to: blocker)
        let junitURL = blocker.appendingPathComponent("junit.xml")

        let capture = OutputCapture()
        let code = await runCLI(
            ["run", project.path, "--junit", junitURL.path],
            context: makeContext(capture: capture)
        )

        XCTAssertEqual(code, 3)
        XCTAssertTrue(capture.stderr.contains("写入 JUnit 报告失败"), capture.stderr)
        XCTAssertTrue(capture.stderr.contains(junitURL.path), capture.stderr)
    }

    // MARK: - 项目 / 用法错误

    func testRunBadProjectPathExitsTwo() async throws {
        let captureMissing = OutputCapture()
        let missing = await runCLI(
            ["run", makeTemporaryDirectory("nowhere").appendingPathComponent("missing-project").path],
            context: makeContext(capture: captureMissing)
        )
        XCTAssertEqual(missing, 2)
        XCTAssertTrue(captureMissing.stderr.contains("项目目录不存在"), captureMissing.stderr)

        let notAProject = makeTemporaryDirectory("not-a-project")
        try FileManager.default.createDirectory(at: notAProject, withIntermediateDirectories: true)
        let capturePlain = OutputCapture()
        let plain = await runCLI(["run", notAProject.path], context: makeContext(capture: capturePlain))
        XCTAssertEqual(plain, 2)
        XCTAssertTrue(capturePlain.stderr.contains("不是 tRequest 项目"), capturePlain.stderr)

        let fileURL = notAProject.appendingPathComponent("plain.txt")
        try Data("x".utf8).write(to: fileURL)
        let captureFile = OutputCapture()
        let fileCode = await runCLI(["run", fileURL.path], context: makeContext(capture: captureFile))
        XCTAssertEqual(fileCode, 2)
        XCTAssertTrue(captureFile.stderr.contains("不是目录"), captureFile.stderr)
    }

    func testRunCorruptProjectJSONExitsThree() async throws {
        let root = makeTemporaryDirectory("corrupt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("not valid json".utf8).write(to: root.appendingPathComponent("project.json"))

        let capture = OutputCapture()
        let code = await runCLI(["run", root.path], context: makeContext(capture: capture))

        XCTAssertEqual(code, 3)
        XCTAssertTrue(capture.stderr.contains("打开项目失败"), capture.stderr)
    }

    func testRunUsageErrorInRunnerExitsTwo() async throws {
        let server = try startServer()
        let project = try makeProject(collections: [CollectionGroup(name: "用法", items: [
            .request(request("ok", "\(server.baseURL)/ok")),
        ])])

        let capture = OutputCapture()
        let code = await runCLI(["run", project.path, "--bogus"], context: makeContext(capture: capture))

        XCTAssertEqual(code, 2)
        XCTAssertTrue(capture.stderr.contains("未知选项：--bogus"), capture.stderr)
        XCTAssertEqual(capture.stdout, "", "用法错误不应往 stdout 打结果")
        XCTAssertEqual(server.requests.count, 0, "用法错误不应发出任何请求")
    }

    func testRunEmptyCollectionExitsTwo() async throws {
        let project = try makeProject(collections: [CollectionGroup(name: "空集合", items: [])])

        let capture = OutputCapture()
        let code = await runCLI(["run", project.path], context: makeContext(capture: capture))

        XCTAssertEqual(code, 2)
        XCTAssertTrue(capture.stderr.contains("没有可运行的请求"), capture.stderr)
    }

    // MARK: - 版本 / 帮助经 CLIRunner

    func testVersionAndHelpThroughRunner() async throws {
        let versionCapture = OutputCapture()
        let versionCode = await runCLI(["--version"], context: makeContext(capture: versionCapture))
        XCTAssertEqual(versionCode, 0)
        XCTAssertTrue(versionCapture.stdout.contains("tRequest"), versionCapture.stdout)

        let runHelpCapture = OutputCapture()
        let runHelpCode = await runCLI(["run", "--help"], context: makeContext(capture: runHelpCapture))
        XCTAssertEqual(runHelpCode, 0)
        XCTAssertTrue(runHelpCapture.stdout.contains("用法："), runHelpCapture.stdout)
        XCTAssertTrue(runHelpCapture.stdout.contains("--concurrency"), runHelpCapture.stdout)

        let generalHelpCapture = OutputCapture()
        let generalHelpCode = await runCLI(["--help"], context: makeContext(capture: generalHelpCapture))
        XCTAssertEqual(generalHelpCode, 0)
        XCTAssertTrue(generalHelpCapture.stdout.contains("trequest run <项目目录>"), generalHelpCapture.stdout)
    }

    // MARK: - CLIEntry 拦截词

    func testEntryCommandWordsMatchParser() {
        // CLIEntry 在 App 层拦截 `run` / `--version` / `--help` / `-h` / `help` / `version`；
        // 这里保证这些词都能被解析器接住（不抛错）。
        for word in ["--version", "--help", "-h", "help", "version"] {
            XCTAssertNoThrow(try CLIArgumentParser.parse(arguments: [word]), "入口拦截词 \(word) 应能被解析")
        }
        XCTAssertEqual(try CLIArgumentParser.parse(arguments: ["run", "--help"]), .help(.run))
        // 正常 GUI 启动的常见参数不该被当成 CLI 命令。
        for word in ["-psn_0_123456", "-NSDocumentRevisionsDebugMode", "--self-test"] {
            XCTAssertFalse(["run", "--version", "--help", "-h", "help", "version"].contains(word))
        }
    }
}
