import XCTest
@testable import TRequestCore

final class SelfTestTests: XCTestCase {

    private func makeWorkDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-selftest-test-\(UUID().uuidString)", isDirectory: true)
    }

    // MARK: - runner 全流程

    func testRunnerAllPassInTemporaryDirectory() throws {
        let dir = makeWorkDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let summary = SelfTestRunner.runAndSummarize(workDirectory: dir)

        XCTAssertTrue(summary.succeeded, "自检应全通过：\n\(summary.lines.joined(separator: "\n"))")
        XCTAssertEqual(summary.total, summary.passed)
        XCTAssertGreaterThanOrEqual(summary.total, 10, "应覆盖项目/集合/HTTP 多个步骤")
        XCTAssertFalse(summary.lines.contains { $0.hasPrefix("FAIL") })
        XCTAssertEqual(summary.summaryLine, "self-test: \(summary.total)/\(summary.total) passed")

        // 项目产物确实落盘
        let projectDir = dir.appendingPathComponent("SelfTestProject", isDirectory: true)
        let projectFile = projectDir.appendingPathComponent("project.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: projectFile.path))
        let meta = try JSONCoding.decode(ProjectMeta.self, from: Data(contentsOf: projectFile))
        XCTAssertEqual(meta.name, "self-test")

        let gitignore = try String(contentsOf: projectDir.appendingPathComponent(".gitignore"), encoding: .utf8)
        XCTAssertTrue(gitignore.contains(".trequest/"), ".gitignore 应排除 .trequest/")

        for relative in ProjectTemplates.requiredDirectories {
            var isDirectory: ObjCBool = false
            let path = projectDir.appendingPathComponent(relative).path
            XCTAssertTrue(FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue,
                          "缺少目录 \(relative)")
        }

        // 集合文件与请求落盘
        var store = try ProjectStore.loadProject(at: projectDir)
        let collections = store.listCollections()
        XCTAssertEqual(collections.count, 1)
        XCTAssertEqual(collections.first?.name, "自检集合")
        let request = collections.first?.flattenedRequests().first?.request
        XCTAssertEqual(request?.method, .get)
        XCTAssertTrue(request?.url.hasPrefix("http://127.0.0.1:") ?? false, "请求应指向本地 127.0.0.1 服务")
        XCTAssertTrue(request?.url.hasSuffix("/hello") ?? false)
    }

    func testRunPrintsStepLinesSummaryAndReturnsZero() {
        let dir = makeWorkDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        var lines: [String] = []
        let code = SelfTestRunner.run(workDirectory: dir) { lines.append($0) }

        XCTAssertEqual(code, 0)
        XCTAssertGreaterThanOrEqual(lines.count, 11, "每步一行 + 汇总行")
        XCTAssertTrue(lines.contains { $0.hasPrefix("PASS 创建项目") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("PASS project.json") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("PASS .gitignore 含 .trequest/") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("PASS 启动本地 HTTP 服务") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("PASS GET /hello 状态码") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("PASS GET /hello 响应体") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("PASS GET /hello 耗时") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("PASS GET /missing 状态码") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("PASS POST /echo 回显") })
        let passCount = lines.filter { $0.hasPrefix("PASS ") }.count
        XCTAssertEqual(lines.last, "self-test: \(passCount)/\(passCount) passed")
    }

    func testRunnerReplacesStaleProjectDirectory() throws {
        let dir = makeWorkDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 预先在 SelfTestProject 放一个旧 project.json：再次运行应重建，不报 projectAlreadyExists。
        let staleDir = dir.appendingPathComponent("SelfTestProject", isDirectory: true)
        try FileManager.default.createDirectory(at: staleDir, withIntermediateDirectories: true)
        try Data("{\"stale\":true}".utf8).write(to: staleDir.appendingPathComponent("project.json"))

        let summary = SelfTestRunner.runAndSummarize(workDirectory: dir)
        XCTAssertTrue(summary.succeeded, summary.lines.joined(separator: "\n"))
    }

    // MARK: - 本地服务

    func testHTTPServerBindsLoopbackRandomPort() throws {
        let server = try SelfTestHTTPServer()
        defer { server.stop() }
        XCTAssertGreaterThan(server.port, 0)
        XCTAssertNotEqual(server.port, 80)

        let second = try SelfTestHTTPServer()
        defer { second.stop() }
        XCTAssertGreaterThan(second.port, 0)
        XCTAssertNotEqual(server.port, second.port, "随机端口不应相同")
    }

    func testServerStopIsIdempotent() throws {
        let server = try SelfTestHTTPServer()
        server.start()
        server.stop()
        server.stop()
        // 停掉后不再能连上
        let url = URL(string: "http://127.0.0.1:\(server.port)/hello")!
        let session = URLSession(configuration: .ephemeral)
        let expectation = expectation(description: "connection refused after stop")
        let task = session.dataTask(with: url) { _, response, error in
            XCTAssertNil(response, "服务停止后不应再有响应")
            XCTAssertNotNil(error)
            expectation.fulfill()
        }
        task.resume()
        wait(for: [expectation], timeout: 4)
        session.invalidateAndCancel()
    }
}
