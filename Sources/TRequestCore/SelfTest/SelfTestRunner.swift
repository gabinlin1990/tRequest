import Foundation

/// 自检结果汇总。
public struct SelfTestSummary: Sendable, Equatable {
    public let total: Int
    public let passed: Int
    public let lines: [String]

    public init(total: Int, passed: Int, lines: [String]) {
        self.total = total
        self.passed = passed
        self.lines = lines
    }

    public var succeeded: Bool { total > 0 && passed == total }

    /// 末行汇总文案（例如 `self-test: 9/9 passed`）。
    public var summaryLine: String {
        "self-test: \(passed)/\(total) passed"
    }
}

/// 无界面自检 runner：不依赖 AppKit / SwiftUI，可在单测、CLI、或 App 的 `--self-test` 入口里跑。
///
/// 覆盖范围：项目创建（project.json / .gitignore / 目录结构）、保存集合与请求、
/// 进程内 127.0.0.1 本地 HTTP 服务、HTTPClient 发送 GET 200 / GET 404 / POST 带 body 回显。
/// 全程不联网（只连 127.0.0.1）。
public enum SelfTestRunner {
    /// 同步执行自检。每步输出一行 `PASS/FAIL <步骤> - <细节>`，最后输出汇总 `self-test: N/N passed`。
    ///
    /// - Parameters:
    ///   - workDirectory: 自检工作目录（不存在会创建）；项目会建在其下的 `SelfTestProject` 子目录。
    ///   - echo: 每行输出的回调（默认打到 stdout）。
    /// - Returns: 全部通过返回 0，否则 1。
    @discardableResult
    public static func run(
        workDirectory: URL,
        echo: @escaping (String) -> Void = { Swift.print($0) }
    ) -> Int {
        let summary = runAndSummarize(workDirectory: workDirectory, echo: echo)
        echo(summary.summaryLine)
        return summary.succeeded ? 0 : 1
    }

    /// 与 `run` 相同，但把逐行输出也留在返回值里（便于单测断言）。
    public static func runAndSummarize(
        workDirectory: URL,
        echo: ((String) -> Void)? = nil
    ) -> SelfTestSummary {
        let box = ResultBox()
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached {
            box.value = await execute(workDirectory: workDirectory, echo: echo)
            semaphore.signal()
        }
        semaphore.wait()
        return box.value
    }

    // MARK: - 内部

    private final class ResultBox: @unchecked Sendable {
        var value = SelfTestSummary(total: 0, passed: 0, lines: [])
    }

    private final class Recorder: @unchecked Sendable {
        var lines: [String] = []
        var total = 0
        var passed = 0
        private let echo: ((String) -> Void)?

        init(echo: ((String) -> Void)?) {
            self.echo = echo
        }

        func check(_ name: String, _ condition: Bool, detail: String) {
            total += 1
            if condition { passed += 1 }
            let line = "\(condition ? "PASS" : "FAIL") \(name) - \(detail)"
            lines.append(line)
            echo?(line)
        }

        func note(_ text: String) {
            lines.append(text)
            echo?(text)
        }

        var summary: SelfTestSummary {
            SelfTestSummary(total: total, passed: passed, lines: lines)
        }
    }

    private static func execute(
        workDirectory: URL,
        echo: ((String) -> Void)?
    ) async -> SelfTestSummary {
        let recorder = Recorder(echo: echo)
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        } catch {
            recorder.check("工作目录", false, detail: "无法创建 \(workDirectory.path)：\(error.localizedDescription)")
            return recorder.summary
        }

        let projectURL = workDirectory.appendingPathComponent("SelfTestProject", isDirectory: true)
        try? fileManager.removeItem(at: projectURL)
        recorder.note("self-test 项目目录: \(projectURL.path)")

        // 1) 建项目
        do {
            _ = try ProjectStore.createProject(at: projectURL, name: "self-test", initGit: false)
            recorder.check("创建项目", true, detail: "ProjectStore.createProject 成功")
        } catch {
            recorder.check("创建项目", false, detail: "\(error)")
            return recorder.summary
        }

        let projectFile = projectURL.appendingPathComponent(ProjectTemplates.projectFileName)
        let hasProjectFile = fileManager.fileExists(atPath: projectFile.path)
        var metaName = ""
        if let data = try? Data(contentsOf: projectFile),
           let meta = try? JSONCoding.decode(ProjectMeta.self, from: data) {
            metaName = meta.name
        }
        recorder.check("project.json", hasProjectFile && metaName == "self-test",
                      detail: "存在=\(hasProjectFile) name=\(metaName)")

        let gitignoreURL = projectURL.appendingPathComponent(".gitignore")
        let gitignoreText = (try? String(contentsOf: gitignoreURL, encoding: .utf8)) ?? ""
        recorder.check(".gitignore 含 .trequest/", gitignoreText.contains(".trequest/"),
                      detail: "内容=\(gitignoreText.replacingOccurrences(of: "\n", with: "\\n"))")

        let missingDirs = ProjectTemplates.requiredDirectories.filter { relative in
            var isDirectory: ObjCBool = false
            let exists = fileManager.fileExists(
                atPath: projectURL.appendingPathComponent(relative).path,
                isDirectory: &isDirectory
            )
            return !(exists && isDirectory.boolValue)
        }
        recorder.check("目录结构", missingDirs.isEmpty,
                      detail: missingDirs.isEmpty
                          ? "\(ProjectTemplates.requiredDirectories.count) 个必需目录齐全"
                          : "缺少 \(missingDirs.joined(separator: ", "))")

        // 2) 本地 HTTP 服务
        let server: SelfTestHTTPServer
        do {
            let created = try SelfTestHTTPServer()
            created.start()
            server = created
            recorder.check("启动本地 HTTP 服务", created.port > 0, detail: "127.0.0.1:\(created.port)")
        } catch {
            recorder.check("启动本地 HTTP 服务", false, detail: "\(error)")
            return recorder.summary
        }
        defer { server.stop() }

        let baseURL = "http://127.0.0.1:\(server.port)"

        // 3) 保存集合 + 请求
        let request = APIRequest(name: "自检 GET hello", method: .get, url: "\(baseURL)/hello")
        let collection = CollectionGroup(name: "自检集合", items: [.request(request)])
        do {
            let store = try ProjectStore.loadProject(at: projectURL)
            try store.save(collection: collection)
            recorder.check("保存集合与请求", true, detail: "collection=\(collection.id.uuidString)")
        } catch {
            recorder.check("保存集合与请求", false, detail: "\(error)")
            return recorder.summary
        }

        // 重新从磁盘加载，确认落盘可读。
        do {
            var reloaded = try ProjectStore.loadProject(at: projectURL)
            let collections = reloaded.listCollections()
            let found = collections.first(where: { $0.id == collection.id })?
                .flattenedRequests().first?.request
            let matched = found?.url == "\(baseURL)/hello" && found?.method == .get
            recorder.check("重读项目请求", matched,
                          detail: "collections=\(collections.count) request=\(found?.name ?? "nil") url=\(found?.url ?? "nil")")
        } catch {
            recorder.check("重读项目请求", false, detail: "\(error)")
        }

        let client = HTTPClient(configuration: .ephemeral)

        // 4) GET /hello → 200
        do {
            let response = try await client.send(request, timeout: 15)
            let text = response.bodyText()
            let bodyOK = text == "{\"message\":\"hello\",\"ok\":true}"
            let durationOK = response.durationMs.isFinite && response.durationMs > 0
            recorder.check("GET /hello 状态码", response.statusCode == 200, detail: "status=\(response.statusCode)")
            recorder.check("GET /hello 响应体", bodyOK, detail: "body=\(text)")
            recorder.check("GET /hello 耗时", durationOK,
                          detail: String(format: "%.2fms bytes=%d", response.durationMs, response.byteCount))
        } catch {
            recorder.check("GET /hello 请求", false, detail: "\(error)")
        }

        // 5) GET /missing → 404
        do {
            let missing = APIRequest(name: "自检 GET 404", method: .get, url: "\(baseURL)/missing")
            let response = try await client.send(missing, timeout: 15)
            recorder.check("GET /missing 状态码", response.statusCode == 404, detail: "status=\(response.statusCode)")
        } catch {
            recorder.check("GET /missing 请求", false, detail: "\(error)")
        }

        // 6) POST 带 JSON body → 回显
        do {
            let payload = "{\"ping\":\"trequest\"}"
            let postRequest = APIRequest(
                name: "自检 POST echo",
                method: .post,
                url: "\(baseURL)/echo",
                headers: [KeyValueItem(key: "Content-Type", value: "application/json")],
                body: .raw(text: payload, contentType: "application/json")
            )
            let response = try await client.send(postRequest, timeout: 15)
            let echoed = response.bodyText() == payload
            recorder.check("POST /echo 回显", response.statusCode == 200 && echoed,
                          detail: "status=\(response.statusCode) body=\(response.bodyText())")
        } catch {
            recorder.check("POST /echo 请求", false, detail: "\(error)")
        }

        return recorder.summary
    }
}
