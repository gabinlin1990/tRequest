import XCTest
import Foundation
import CryptoKit
@testable import TRequestCore

/// 真实 TLS 集成测试：系统 `/usr/bin/openssl`（LibreSSL）在临时目录生成自签 CA +
/// 服务端证书（SAN 127.0.0.1）+ 客户端证书（.p12），`/usr/bin/python3` 起本地 HTTPS / mTLS 服务。
/// 没有 openssl / python3 时 XCTSkip（本机都有：LibreSSL 3.3.6、Python 3.9.6）。
final class NetworkTLSTests: XCTestCase {

    // MARK: - 夹具（整个测试类共用一份证书）

    private struct Fixture {
        let directory: URL
        let scriptPath: String
        let serverCertPath: String
        let serverKeyPath: String
        let caCertPath: String
        let clientP12Path: String
        let clientPassword: String
        let serverLeafSHA256: String
    }

    private static var fixture: Fixture?
    private static var fixtureError: String?

    override class func setUp() {
        super.setUp()
        do {
            fixture = try makeFixture()
        } catch {
            fixtureError = "\(error)"
        }
    }

    override class func tearDown() {
        if let fixture {
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        fixture = nil
        super.tearDown()
    }

    private static func makeFixture() throws -> Fixture {
        let openssl = "/usr/bin/openssl"
        let python = "/usr/bin/python3"
        guard FileManager.default.isExecutableFile(atPath: openssl) else {
            throw XCTSkip("没有 /usr/bin/openssl，跳过 TLS 集成测试")
        }
        guard FileManager.default.isExecutableFile(atPath: python) else {
            throw XCTSkip("没有 /usr/bin/python3，跳过 TLS 集成测试")
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-tls-fixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        func path(_ name: String) -> String { dir.appendingPathComponent(name).path }

        func run(_ args: [String]) throws -> Data {
            let result = try runSubprocess(executable: openssl, arguments: args)
            guard result.status == 0 else {
                let message = String(decoding: result.error, as: UTF8.self)
                throw NSError(domain: "NetworkTLSTests.openssl", code: Int(result.status), userInfo: [NSLocalizedDescriptionKey: message])
            }
            return result.output
        }

        // CA
        _ = try run(["req", "-x509", "-newkey", "rsa:2048", "-nodes",
                 "-keyout", path("ca.key"), "-out", path("ca.crt"),
                 "-days", "2", "-subj", "/CN=tRequest Test CA"])
        // 服务端证书（SAN 127.0.0.1）
        _ = try run(["req", "-newkey", "rsa:2048", "-nodes",
                 "-keyout", path("server.key"), "-out", path("server.csr"),
                 "-subj", "/CN=127.0.0.1"])
        let serverExt = """
        subjectAltName=IP:127.0.0.1,DNS:localhost
        basicConstraints=CA:FALSE
        keyUsage=digitalSignature,keyEncipherment
        extendedKeyUsage=serverAuth
        """
        try serverExt.write(toFile: path("server.ext"), atomically: true, encoding: .utf8)
        _ = try run(["x509", "-req", "-in", path("server.csr"),
                 "-CA", path("ca.crt"), "-CAkey", path("ca.key"), "-CAcreateserial",
                 "-out", path("server.crt"), "-days", "2", "-extfile", path("server.ext")])
        // 客户端证书
        _ = try run(["req", "-newkey", "rsa:2048", "-nodes",
                 "-keyout", path("client.key"), "-out", path("client.csr"),
                 "-subj", "/CN=tRequest Test Client"])
        let clientExt = """
        basicConstraints=CA:FALSE
        keyUsage=digitalSignature
        extendedKeyUsage=clientAuth
        """
        try clientExt.write(toFile: path("client.ext"), atomically: true, encoding: .utf8)
        _ = try run(["x509", "-req", "-in", path("client.csr"),
                 "-CA", path("ca.crt"), "-CAkey", path("ca.key"), "-CAcreateserial",
                 "-out", path("client.crt"), "-days", "2", "-extfile", path("client.ext")])
        // 客户端 p12
        let password = "trequest-test-pass"
        _ = try run(["pkcs12", "-export", "-in", path("client.crt"), "-inkey", path("client.key"),
                 "-certfile", path("ca.crt"), "-out", path("client.p12"),
                 "-passout", "pass:\(password)"])
        // 服务端叶子证书 DER → SHA-256 指纹
        let der = try run(["x509", "-in", path("server.crt"), "-outform", "der"])
        let fingerprint = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()

        // Python HTTPS / mTLS 服务脚本
        let script = """
        import http.server, ssl, sys

        cert = sys.argv[1]
        key = sys.argv[2]
        mode = sys.argv[3] if len(sys.argv) > 3 else "server"
        ca = sys.argv[4] if len(sys.argv) > 4 else ""

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.0"
            def do_GET(self):
                body = b"tls-ok"
                self.send_response(200)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            def log_message(self, *args):
                pass

        httpd = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(certfile=cert, keyfile=key)
        if mode == "mtls":
            ctx.verify_mode = ssl.CERT_REQUIRED
            ctx.load_verify_locations(cafile=ca)
        httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
        print(httpd.server_address[1], flush=True)
        httpd.serve_forever()
        """
        let scriptPath = path("tls_server.py")
        try script.write(toFile: scriptPath, atomically: true, encoding: .utf8)

        return Fixture(
            directory: dir,
            scriptPath: scriptPath,
            serverCertPath: path("server.crt"),
            serverKeyPath: path("server.key"),
            caCertPath: path("ca.crt"),
            clientP12Path: path("client.p12"),
            clientPassword: password,
            serverLeafSHA256: fingerprint
        )
    }

    private func requireFixture() throws -> Fixture {
        if let fixture = Self.fixture { return fixture }
        throw XCTSkip("TLS 夹具不可用：\(Self.fixtureError ?? "未知")")
    }

    // MARK: - 子进程（带超时，避免 CI 挂死）

    /// 子进程默认超时（秒）。openssl 建 2048 位 RSA 证书本机 / runner 都是几秒内完；给 60 秒很宽。
    private static let subprocessTimeout: TimeInterval = 60

    /// 跑子进程（openssl 建证书、python 起 TLS 服务都走它）：stdout / stderr **并发读完**（不会因为子进程写满管道缓冲
    /// 和父进程互相等），并且**带超时**——到点还没退就 SIGTERM → 5 秒后 SIGKILL，然后抛错。
    ///
    /// 为什么要超时：2026-12-31 GitHub CI（macos-15-intel）上 `NetworkTLSTests` 建证书夹具时挂住过一次
    /// （`Test Suite 'NetworkTLSTests' started` 之后 40 分钟没动静，直到 job 的 45 分钟 timeout 被取消）；本机也两次
    /// 卡在 `TLSServer.stop()` 的 `waitUntilExit()` 留下孤儿 xctest。有超时后夹具失败 → `requireFixture()` 抛 `XCTSkip`，
    /// 整组 TLS 测试跳过，不会把 CI 挂死。
    private static func runSubprocess(
        executable: String,
        arguments: [String],
        timeout: TimeInterval = NetworkTLSTests.subprocessTimeout
    ) throws -> (output: Data, error: Data, status: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()

        let capture = ProcessOutputCapture()
        let readers = DispatchGroup()
        readers.enter()
        DispatchQueue.global().async {
            capture.output = outPipe.fileHandleForReading.readDataToEndOfFile()
            readers.leave()
        }
        readers.enter()
        DispatchQueue.global().async {
            capture.error = errPipe.fileHandleForReading.readDataToEndOfFile()
            readers.leave()
        }

        guard waitForExit(process, timeout: timeout) else {
            terminate(process)
            _ = readers.wait(timeout: .now() + 2)
            throw NSError(
                domain: "NetworkTLSTests.subprocess",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "\(executable) \(arguments.joined(separator: " ")) 超过 \(Int(timeout)) 秒没退出，已终止"]
            )
        }
        _ = readers.wait(timeout: .now() + 5)
        return (capture.output, capture.error, process.terminationStatus)
    }

    /// 等进程退出，最多等 `timeout` 秒（`waitUntilExit()` 没有超时，不能直接拿来等未知进程）。
    @discardableResult
    private static func waitForExit(_ process: Process, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            usleep(20_000) // 20ms
        }
        return !process.isRunning
    }

    /// 终止进程：先 SIGTERM，5 秒还没退就 SIGKILL，然后轮询到它从进程表消失。
    ///
    /// **不调用 `waitUntilExit()`**：子进程明明已经退了（`ps` 里查不到 python3 子进程），它偶尔也会永远不返回——
    /// 本机 sample 卡住的 xctest 就停在 `TLSServer.stop() → waitUntilExit()`；CI 上 `NetworkTLSTests` 建证书夹具
    /// 卡 40 分钟也是卡在同一个调用（旧 `makeFixture.run()` 的 `process.waitUntilExit()`）。`isRunning` 轮询由
    /// Foundation 的进程退出派发源更新，不依赖 run loop，是更可靠的「等它退」方式。
    static func terminate(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        if !waitForExit(process, timeout: 5) {
            kill(process.processIdentifier, SIGKILL)
            _ = waitForExit(process, timeout: 5)
        }
    }

    // MARK: - Python HTTPS 服务进程

    private final class TLSServer {
        let process: Process
        let port: Int

        /// python3 起本地 TLS 服务的启动超时（秒）。
        /// x86 runner 上第一次起 python3 实测就要 3.7 s（本机 <0.3 s），三个 job 并发、机器忙时可超过 10 秒
        /// —— 2026-12-31 run 52968224793 的 `testMTLSFailsWithoutClientCertificate` 就是 10 s 没等到端口
        /// 超时红的（同一 run 其余 11 个 TLS 用例都过）。放宽到 30 s，起不来再重试一次。
        private static let startupTimeout: TimeInterval = 30

        init(fixture: Fixture, mode: String) throws {
            var lastError: Error?
            for _ in 0..<2 {
                do {
                    let started = try Self.start(fixture: fixture, mode: mode)
                    self.process = started.process
                    self.port = started.port
                    return
                } catch {
                    lastError = error
                }
            }
            throw lastError ?? NSError(domain: "NetworkTLSTests.python", code: 1,
                                       userInfo: [NSLocalizedDescriptionKey: "TLS 服务没起来"])
        }

        private static func start(fixture: Fixture, mode: String) throws -> (process: Process, port: Int) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [
                fixture.scriptPath,
                fixture.serverCertPath,
                fixture.serverKeyPath,
                mode,
                fixture.caCertPath
            ]
            let outPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = FileHandle.nullDevice
            try process.run()

            var portLine: String?
            let semaphore = DispatchSemaphore(value: 0)
            let handle = outPipe.fileHandleForReading
            DispatchQueue.global().async {
                let data = handle.availableData
                portLine = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                semaphore.signal()
            }
            guard semaphore.wait(timeout: .now() + startupTimeout) == .success,
                  let text = portLine,
                  let port = Int(text) else {
                NetworkTLSTests.terminate(process)
                throw NSError(domain: "NetworkTLSTests.python", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "TLS 服务没起来：\(portLine ?? "超过 \(Int(startupTimeout)) 秒")"])
            }
            return (process, port)
        }

        var baseURL: String { "https://127.0.0.1:\(port)" }

        func stop() {
            NetworkTLSTests.terminate(process)
        }
    }

    private var scratchDirectories: [URL] = []

    override func tearDown() {
        for url in scratchDirectories {
            try? FileManager.default.removeItem(at: url)
        }
        scratchDirectories = []
        super.tearDown()
    }

    private func makeScratchDirectory(_ label: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-tls-\(label)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        scratchDirectories.append(url)
        return url
    }

    private func makeClient(_ settings: NetworkSettings, scratch: URL) -> HTTPClient {
        HTTPClient(configuration: .ephemeral, storageDirectory: scratch, networkSettings: settings)
    }

    // MARK: - 子进程 helper

    /// 带超时的子进程 helper 正常路径：拿到 stdout、退出码 0。
    func testRunSubprocessCapturesOutputAndStatus() throws {
        let result = try Self.runSubprocess(executable: "/bin/echo", arguments: ["tls-fixture-ok"], timeout: 10)
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines), "tls-fixture-ok")
    }

    /// 带超时的子进程 helper 超时路径：睡 30 秒的子进程 0.5 秒超时就被终止、抛错、很快返回（不会像 CI 上那样挂 40 分钟）。
    func testRunSubprocessTimesOutAndTerminatesChild() {
        let start = Date()
        XCTAssertThrowsError(try Self.runSubprocess(executable: "/bin/sleep", arguments: ["30"], timeout: 0.5)) { error in
            XCTAssertTrue((error as NSError).localizedDescription.contains("超过"), "\(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 10, "0.5 秒超时 + 终止应很快返回")
    }

    // MARK: - PKCS#12 读取（错误处理）

    func testClientIdentityLoaderImportsValidP12() throws {
        let fixture = try requireFixture()
        let loaded = try ClientIdentityLoader.loadIdentity(
            p12Path: fixture.clientP12Path,
            password: fixture.clientPassword
        )
        XCTAssertGreaterThanOrEqual(loaded.certificates.count, 1, "p12 里应至少有一张证书")
        var cert: SecCertificate?
        XCTAssertEqual(SecIdentityCopyCertificate(loaded.identity, &cert), errSecSuccess)
    }

    func testClientIdentityLoaderWrongPasswordFailsWithAuthFailed() throws {
        let fixture = try requireFixture()
        XCTAssertThrowsError(try ClientIdentityLoader.loadIdentity(p12Path: fixture.clientP12Path, password: "wrong-password")) { error in
            guard let loadingError = error as? ClientIdentityLoadingError else {
                return XCTFail("应是 ClientIdentityLoadingError，实际 \(error)")
            }
            XCTAssertEqual(loadingError, .importFailed(status: errSecAuthFailed))
            XCTAssertTrue(loadingError.description.contains("密码错误"), "错误文案要说明可能密码错：\(loadingError.description)")
            XCTAssertFalse(loadingError.description.contains("wrong-password"), "错误文案不得回显密码")
        }
    }

    func testClientIdentityLoaderMissingFileAndEmptyPath() throws {
        let missing = "/tmp/trequest-does-not-exist-\(UUID().uuidString).p12"
        XCTAssertThrowsError(try ClientIdentityLoader.loadIdentity(p12Path: missing, password: "x")) { error in
            guard case ClientIdentityLoadingError.fileNotFound = error else {
                return XCTFail("应是 fileNotFound：\(error)")
            }
        }
        XCTAssertThrowsError(try ClientIdentityLoader.loadIdentity(p12Path: "  ", password: "x")) { error in
            XCTAssertEqual(error as? ClientIdentityLoadingError, .emptyPath)
        }
    }

    // MARK: - 自签 HTTPS：默认失败 / allowInsecureTLS / 指纹白名单

    func testSelfSignedHTTPSFailsWithDefaultSettings() async throws {
        let fixture = try requireFixture()
        let server = try TLSServer(fixture: fixture, mode: "server")
        defer { server.stop() }

        let scratch = makeScratchDirectory("tls-default")
        let client = makeClient(NetworkSettings(), scratch: scratch)
        do {
            let response = try await client.send(
                APIRequest(method: .get, url: server.baseURL + "/tls"),
                timeout: 8
            )
            XCTFail("自签证书默认应校验失败，实际 \(response.statusCode)")
        } catch {
            // 期望：系统信任评估失败（URLError.serverCertificateUntrusted / cancelled 等），只要不是成功。
            XCTAssertNotNil(error as? URLError, "应是 URLError 系错误：\(error)")
        }
    }

    func testSelfSignedHTTPSAllowedWithAllowInsecureTLS() async throws {
        let fixture = try requireFixture()
        let server = try TLSServer(fixture: fixture, mode: "server")
        defer { server.stop() }

        var settings = NetworkSettings()
        settings.allowInsecureTLS = true
        let scratch = makeScratchDirectory("tls-insecure")
        let client = makeClient(settings, scratch: scratch)
        let response = try await client.send(
            APIRequest(method: .get, url: server.baseURL + "/tls"),
            timeout: 8
        )
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.bodyText(), "tls-ok")
    }

    func testSelfSignedHTTPSAcceptedByPinnedFingerprint() async throws {
        let fixture = try requireFixture()
        let server = try TLSServer(fixture: fixture, mode: "server")
        defer { server.stop() }

        var settings = NetworkSettings()
        settings.pinnedCertificateSHA256 = [fixture.serverLeafSHA256]
        let scratch = makeScratchDirectory("tls-pin")
        let client = makeClient(settings, scratch: scratch)
        let response = try await client.send(
            APIRequest(method: .get, url: server.baseURL + "/tls"),
            timeout: 8
        )
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.bodyText(), "tls-ok")
    }

    func testPinnedFingerprintMismatchRejectsEvenWithAllowInsecureTLS() async throws {
        let fixture = try requireFixture()
        let server = try TLSServer(fixture: fixture, mode: "server")
        defer { server.stop() }

        var settings = NetworkSettings()
        settings.allowInsecureTLS = true
        settings.pinnedCertificateSHA256 = [String(repeating: "0", count: 64)]
        let scratch = makeScratchDirectory("tls-pin-mismatch")
        let client = makeClient(settings, scratch: scratch)
        do {
            let response = try await client.send(
                APIRequest(method: .get, url: server.baseURL + "/tls"),
                timeout: 8
            )
            XCTFail("指纹不匹配应拒绝连接，实际 \(response.statusCode)")
        } catch {
            // 期望拒绝（取消认证挑战 → URLError.cancelled / serverCertificateUntrusted 等）。
        }
    }

    // MARK: - 双向认证（mTLS）

    func testMTLSFailsWithoutClientCertificate() async throws {
        let fixture = try requireFixture()
        let server = try TLSServer(fixture: fixture, mode: "mtls")
        defer { server.stop() }

        var settings = NetworkSettings()
        settings.allowInsecureTLS = true
        let scratch = makeScratchDirectory("mtls-no-cert")
        let client = makeClient(settings, scratch: scratch)
        do {
            let response = try await client.send(
                APIRequest(method: .get, url: server.baseURL + "/mtls"),
                timeout: 8
            )
            XCTFail("服务端要求客户端证书，不带应失败，实际 \(response.statusCode)")
        } catch {
            // 期望握手失败。
        }
    }

    func testMTLSSucceedsWithClientCertificateFromP12() async throws {
        let fixture = try requireFixture()
        let server = try TLSServer(fixture: fixture, mode: "mtls")
        defer { server.stop() }

        var settings = NetworkSettings()
        // 服务端证书是自签的：用指纹白名单校验服务端，客户端证书用 p12 应答。
        settings.pinnedCertificateSHA256 = [fixture.serverLeafSHA256]
        settings.clientCertificate = ClientCertificateSettings(
            p12Path: fixture.clientP12Path,
            password: fixture.clientPassword
        )
        let scratch = makeScratchDirectory("mtls-with-cert")
        let client = makeClient(settings, scratch: scratch)
        let response = try await client.send(
            APIRequest(method: .get, url: server.baseURL + "/mtls"),
            timeout: 8
        )
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.bodyText(), "tls-ok")
    }

    func testMTLSWithWrongP12PasswordFailsCleanly() async throws {
        let fixture = try requireFixture()
        let server = try TLSServer(fixture: fixture, mode: "mtls")
        defer { server.stop() }

        var settings = NetworkSettings()
        settings.allowInsecureTLS = true
        settings.clientCertificate = ClientCertificateSettings(
            p12Path: fixture.clientP12Path,
            password: "definitely-wrong"
        )
        let scratch = makeScratchDirectory("mtls-wrong-pw")
        let client = makeClient(settings, scratch: scratch)
        do {
            let response = try await client.send(
                APIRequest(method: .get, url: server.baseURL + "/mtls"),
                timeout: 8
            )
            XCTFail("p12 密码错应失败，实际 \(response.statusCode)")
        } catch {
            // 期望失败（不崩、不挂住）。
        }
    }
}

/// 子进程 stdout / stderr 的收集盒：两个后台读线程各写各的槽位，读写都加锁。
private final class ProcessOutputCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var outputValue = Data()
    private var errorValue = Data()

    var output: Data {
        get { lock.lock(); defer { lock.unlock() }; return outputValue }
        set { lock.lock(); outputValue = newValue; lock.unlock() }
    }

    var error: Data {
        get { lock.lock(); defer { lock.unlock() }; return errorValue }
        set { lock.lock(); errorValue = newValue; lock.unlock() }
    }
}
