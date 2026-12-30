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
            let process = Process()
            process.executableURL = URL(fileURLWithPath: openssl)
            process.arguments = args
            let out = Pipe()
            let err = Pipe()
            process.standardOutput = out
            process.standardError = err
            try process.run()
            let outData = out.fileHandleForReading.readDataToEndOfFile()
            let errData = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let message = String(decoding: errData, as: UTF8.self)
                throw NSError(domain: "NetworkTLSTests.openssl", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: message])
            }
            return outData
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

    // MARK: - Python HTTPS 服务进程

    private final class TLSServer {
        let process: Process
        let port: Int

        init(fixture: Fixture, mode: String) throws {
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
            guard semaphore.wait(timeout: .now() + 10) == .success,
                  let text = portLine,
                  let port = Int(text) else {
                process.terminate()
                throw NSError(domain: "NetworkTLSTests.python", code: 1, userInfo: [NSLocalizedDescriptionKey: "TLS 服务没起来：\(portLine ?? "超时")"])
            }
            self.process = process
            self.port = port
        }

        var baseURL: String { "https://127.0.0.1:\(port)" }

        func stop() {
            process.terminate()
            process.waitUntilExit()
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
