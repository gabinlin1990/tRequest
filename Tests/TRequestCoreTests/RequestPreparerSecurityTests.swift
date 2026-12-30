import XCTest
@testable import TRequestCore

/// 安全审计 M1（请求头校验进主路径）、L2（scheme 白名单）、M3（multipart 外部文件 / 路径错误）
/// 在 `RequestPreparer`（含 `RequestExecution.prepare` 接线）里的行为。
final class RequestPreparerSecurityTests: XCTestCase {

    private func makeTemporaryDirectory(_ label: String = "prep-sec") -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-tests-\(label)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func headerNames(_ preparation: RequestPreparation) -> [String] {
        preparation.headers.map(\.name)
    }

    // MARK: - M1：环境变量 / 手写头里的 CRLF

    func testEnvInjectedCRLFHeaderValueIsSkippedWithWarning() throws {
        let environment = APIEnvironment(
            name: "E",
            variables: [
                KeyValueItem(key: "baseUrl", value: "https://api.test"),
                KeyValueItem(key: "x", value: "1\r\nX-Evil: 1")
            ]
        )
        let request = APIRequest(
            method: .get,
            url: "{{baseUrl}}/x",
            headers: [
                KeyValueItem(key: "X-Test", value: "{{x}}"),
                KeyValueItem(key: "X-Ok", value: "fine")
            ]
        )
        let preparation = try RequestPreparer.prepare(request, environment: environment)

        XCTAssertNil(preparation.headerValue(for: "X-Test"), "展开出 CRLF 的头不能发出去")
        XCTAssertNil(preparation.headerValue(for: "X-Evil"), "不能夹带出第二个头")
        XCTAssertEqual(preparation.headerValue(for: "X-Ok"), "fine", "其它合法头照常发送")
        XCTAssertEqual(headerNames(preparation), ["X-Ok"])
        XCTAssertEqual(preparation.warnings.count, 1, "\(preparation.warnings)")
        XCTAssertTrue(preparation.warnings[0].contains("已跳过非法请求头"), preparation.warnings[0])
        XCTAssertTrue(preparation.warnings[0].contains("X-Test"), preparation.warnings[0])
        XCTAssertTrue(preparation.warnings[0].contains("不能包含换行"), preparation.warnings[0])
        // 告警文案里不能出现原始 CR/LF（否则日志 / 界面会被注入）
        XCTAssertFalse(preparation.warnings[0].contains("\r"))
        XCTAssertFalse(preparation.warnings[0].contains("\n"))
    }

    func testHeaderNameWithSpaceOrColonIsSkipped() throws {
        let request = APIRequest(
            method: .get,
            url: "https://api.test/x",
            headers: [
                KeyValueItem(key: "X Bad", value: "1"),
                KeyValueItem(key: "X:Bad", value: "2"),
                KeyValueItem(key: "X-Good", value: "3")
            ]
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil)
        XCTAssertEqual(headerNames(preparation), ["X-Good"])
        XCTAssertEqual(preparation.warnings.count, 2, "\(preparation.warnings)")
        XCTAssertTrue(preparation.warnings.allSatisfy { $0.contains("已跳过非法请求头") })
    }

    func testHeaderValueWithControlCharacterIsSkipped() throws {
        let request = APIRequest(
            method: .get,
            url: "https://api.test/x",
            headers: [
                KeyValueItem(key: "X-Ctl", value: "a\u{1}b"),
                KeyValueItem(key: "X-Tab", value: "a\tb")
            ]
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil)
        XCTAssertNil(preparation.headerValue(for: "X-Ctl"))
        XCTAssertEqual(preparation.headerValue(for: "X-Tab"), "a\tb", "HTAB 是合法头值字符")
        XCTAssertEqual(preparation.warnings.count, 1)
        XCTAssertTrue(preparation.warnings[0].contains("非法控制字符"), preparation.warnings[0])
    }

    func testScriptEnvInjectedCRLFIsSkippedAfterPreparation() throws {
        let request = APIRequest(
            method: .get,
            url: "https://api.test/x",
            headers: [KeyValueItem(key: "X-Script", value: "{{h}}")],
            preRequestScript: "env.set('h', '1' + String.fromCharCode(13) + String.fromCharCode(10) + 'X-Evil: 1');"
        )
        let execution = try RequestExecution.prepare(request, environment: APIEnvironment(name: "E"))
        let preparation = try XCTUnwrap(execution.preparation)
        XCTAssertNil(preparation.headerValue(for: "X-Script"), "脚本 env.set 注入的 CRLF 值同样要拦")
        XCTAssertNil(preparation.headerValue(for: "X-Evil"))
        XCTAssertTrue(preparation.warnings.contains { $0.contains("X-Script") && $0.contains("不能包含换行") }, "\(preparation.warnings)")
    }

    func testCredentialInjectedHeaderWithInvalidNameIsSkipped() throws {
        let credential = StoredCredential(
            id: "cred-bad-header",
            name: "坏头名",
            kind: .apiKey,
            secret: .apiKey(key: "key-1"),
            headerName: "X-Api-Key\r\nX-Evil"
        )
        let request = APIRequest(method: .get, url: "https://api.test/x", auth: .credentialRef("cred-bad-header"))
        let preparation = try RequestPreparer.prepare(
            request,
            environment: nil,
            credentials: CredentialTable([credential])
        )
        XCTAssertTrue(preparation.headers.isEmpty, "认证注入的头名非法时不发：\(preparation.headers)")
        XCTAssertTrue(preparation.warnings.contains { $0.contains("已跳过非法请求头") }, "\(preparation.warnings)")
    }

    func testCredentialInjectedValidHeaderStillWorks() throws {
        let credential = StoredCredential(
            id: "cred-ok",
            name: "正常",
            kind: .bearer,
            secret: .bearer(token: "tok-123")
        )
        let request = APIRequest(method: .get, url: "https://api.test/x", auth: .credentialRef("cred-ok"))
        let preparation = try RequestPreparer.prepare(
            request,
            environment: nil,
            credentials: CredentialTable([credential])
        )
        XCTAssertEqual(preparation.headerValue(for: "Authorization"), "Bearer tok-123")
        XCTAssertTrue(preparation.warnings.isEmpty, "\(preparation.warnings)")
    }

    func testEncoderContentTypeWithCRLFIsSkipped() throws {
        let request = APIRequest(
            method: .post,
            url: "https://api.test/x",
            body: .raw(text: "hi", contentType: "text/plain\r\nX-Evil: 1")
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil)
        XCTAssertNil(preparation.headerValue(for: "Content-Type"), "带 CRLF 的显式 Content-Type 被跳过")
        XCTAssertNil(preparation.headerValue(for: "X-Evil"))
        XCTAssertTrue(preparation.warnings.contains { $0.contains("Content-Type") }, "\(preparation.warnings)")
    }

    func testNormalHeadersPassWithoutWarnings() throws {
        let request = APIRequest(
            method: .get,
            url: "https://api.test/x",
            headers: [
                KeyValueItem(key: "Authorization", value: "Bearer abc"),
                KeyValueItem(key: "X-Trace", value: "trace-1"),
                KeyValueItem(key: "Accept", value: "application/json")
            ]
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil)
        XCTAssertEqual(preparation.headerValue(for: "Authorization"), "Bearer abc")
        XCTAssertEqual(preparation.headerValue(for: "X-Trace"), "trace-1")
        XCTAssertTrue(preparation.warnings.isEmpty, "\(preparation.warnings)")
    }

    // MARK: - M2：历史脱敏占位符不会发出去

    func testRedactedPlaceholderHeadersAndQueryAreSkipped() throws {
        let request = APIRequest(
            method: .get,
            url: "https://api.test/x",
            queryItems: [
                KeyValueItem(key: "token", value: "••••"),
                KeyValueItem(key: "page", value: "2")
            ],
            headers: [
                KeyValueItem(key: "Authorization", value: "••••"),
                KeyValueItem(key: "X-Trace", value: "t-1")
            ]
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil)
        XCTAssertNil(preparation.headerValue(for: "Authorization"), "脱敏占位符不能当请求头发出去")
        XCTAssertEqual(preparation.headerValue(for: "X-Trace"), "t-1")
        let query = URLComponents(url: preparation.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(query.map(\.name), ["page"], "脱敏占位符的 query 参数跳过")
        XCTAssertTrue(preparation.warnings.contains { $0.contains("Authorization") && $0.contains("脱敏占位符") }, "\(preparation.warnings)")
        XCTAssertTrue(preparation.warnings.contains { $0.contains("token") && $0.contains("脱敏占位符") }, "\(preparation.warnings)")
    }

    func testRedactedPlaceholderInURLApiKeyWarns() throws {
        let request = APIRequest(method: .get, url: "https://api.test/x?api_key=••••")
        let preparation = try RequestPreparer.prepare(request, environment: nil)
        XCTAssertTrue(preparation.warnings.contains { $0.contains("api_key") && $0.contains("脱敏占位符") }, "\(preparation.warnings)")
    }

    // MARK: - L2：URL 协议白名单

    func testUnsupportedSchemesAreRejected() {
        for url in ["file:///etc/passwd", "ftp://h/x", "gopher://h/x", "data:text/plain,hi"] {
            let request = APIRequest(method: .get, url: url)
            XCTAssertThrowsError(try RequestPreparer.prepare(request, environment: nil), url) { error in
                guard case HTTPClientError.unsupportedScheme(let scheme) = error else {
                    return XCTFail("应为 unsupportedScheme，实际 \(error)")
                }
                XCTAssertFalse(scheme.isEmpty)
                XCTAssertTrue(error.localizedDescription.contains("只允许 http / https"), error.localizedDescription)
            }
        }
    }

    func testHttpAndHttpsSchemesAreAllowedCaseInsensitively() throws {
        let https = try RequestPreparer.prepare(APIRequest(method: .get, url: "HTTPS://API.TEST/x"), environment: nil)
        XCTAssertEqual(https.url.host, "API.TEST")
        let http = try RequestPreparer.prepare(APIRequest(method: .get, url: "http://api.test/x"), environment: nil)
        XCTAssertEqual(http.url.scheme, "http")
    }

    func testSchemeCanComeFromEnvironmentVariable() throws {
        let environment = APIEnvironment(name: "E", variables: [
            KeyValueItem(key: "base", value: "file:///etc")
        ])
        let request = APIRequest(method: .get, url: "{{base}}/passwd")
        XCTAssertThrowsError(try RequestPreparer.prepare(request, environment: environment)) { error in
            guard case HTTPClientError.unsupportedScheme(let scheme) = error else {
                return XCTFail("应为 unsupportedScheme，实际 \(error)")
            }
            XCTAssertEqual(scheme, "file")
        }
    }

    // MARK: - M3：multipart 外部文件

    private func makeProjectLayout() throws -> (base: URL, project: URL, insideFile: URL, outsideFile: URL) {
        let base = makeTemporaryDirectory("m3")
        let project = base.appendingPathComponent("project", isDirectory: true)
        let filesDir = project.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)
        let insideFile = filesDir.appendingPathComponent("in.txt")
        let outsideFile = base.appendingPathComponent("outside.txt")
        try Data("hello".utf8).write(to: insideFile)
        try Data("secret-outside".utf8).write(to: outsideFile)
        return (base, project, insideFile, outsideFile)
    }

    func testMultipartInsideProjectIsNotExternal() throws {
        let layout = try makeProjectLayout()
        let request = APIRequest(
            method: .post,
            url: "https://up.test/upload",
            body: .multipart([.file(name: "f", path: layout.insideFile.path, contentType: nil)])
        )
        let preparation = try RequestPreparer.prepare(
            request,
            environment: nil,
            bodyStorageDirectory: layout.base.appendingPathComponent("body-cache"),
            projectDirectory: layout.project
        )
        XCTAssertTrue(preparation.externalFilePaths.isEmpty, "项目内的文件不算外部：\(preparation.externalFilePaths)")
    }

    func testMultipartOutsideProjectIsListedWithSizeAndFieldName() throws {
        let layout = try makeProjectLayout()
        let request = APIRequest(
            method: .post,
            url: "https://up.test/upload",
            body: .multipart([.file(name: "upload", path: layout.outsideFile.path, contentType: nil)])
        )
        let preparation = try RequestPreparer.prepare(
            request,
            environment: nil,
            bodyStorageDirectory: layout.base.appendingPathComponent("body-cache"),
            projectDirectory: layout.project
        )
        XCTAssertEqual(preparation.externalFilePaths.count, 1)
        let reference = preparation.externalFilePaths[0]
        XCTAssertEqual(reference.path, layout.outsideFile.standardizedFileURL.resolvingSymlinksInPath().path)
        XCTAssertEqual(reference.byteCount, 14)
        XCTAssertEqual(reference.fieldName, "upload")
    }

    func testMultipartParentTraversalIsExternal() throws {
        let layout = try makeProjectLayout()
        let traversalPath = layout.project.path + "/../outside.txt"
        let request = APIRequest(
            method: .post,
            url: "https://up.test/upload",
            body: .multipart([.file(name: "f", path: traversalPath, contentType: nil)])
        )
        let preparation = try RequestPreparer.prepare(
            request,
            environment: nil,
            bodyStorageDirectory: layout.base.appendingPathComponent("body-cache"),
            projectDirectory: layout.project
        )
        XCTAssertEqual(preparation.externalFilePaths.map(\.path), [layout.outsideFile.standardizedFileURL.resolvingSymlinksInPath().path])
    }

    func testMultipartSymlinkPointingOutsideIsExternal() throws {
        let layout = try makeProjectLayout()
        let link = layout.project.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: layout.outsideFile)
        let request = APIRequest(
            method: .post,
            url: "https://up.test/upload",
            body: .multipart([.file(name: "f", path: link.path, contentType: nil)])
        )
        let preparation = try RequestPreparer.prepare(
            request,
            environment: nil,
            bodyStorageDirectory: layout.base.appendingPathComponent("body-cache"),
            projectDirectory: layout.project
        )
        XCTAssertEqual(
            preparation.externalFilePaths.map(\.path),
            [layout.outsideFile.standardizedFileURL.resolvingSymlinksInPath().path],
            "符号链接解析后指向项目外 → 算外部文件"
        )
    }

    func testWithoutProjectDirectoryAllMultipartFilesAreListedConservatively() throws {
        let layout = try makeProjectLayout()
        let request = APIRequest(
            method: .post,
            url: "https://up.test/upload",
            body: .multipart([.file(name: "f", path: layout.insideFile.path, contentType: nil)])
        )
        let preparation = try RequestPreparer.prepare(
            request,
            environment: nil,
            bodyStorageDirectory: layout.base.appendingPathComponent("body-cache")
        )
        XCTAssertEqual(preparation.externalFilePaths.count, 1, "没传 projectDirectory 时保守地全部列出")
    }

    func testMultipartDirectoryPathThrowsClearError() throws {
        let layout = try makeProjectLayout()
        let request = APIRequest(
            method: .post,
            url: "https://up.test/upload",
            body: .multipart([.file(name: "f", path: layout.project.path, contentType: nil)])
        )
        XCTAssertThrowsError(try RequestPreparer.prepare(request, environment: nil, bodyStorageDirectory: layout.base)) { error in
            guard case BodyEncoderError.invalidFilePath(let path, let reason) = error else {
                return XCTFail("应为 invalidFilePath，实际 \(error)")
            }
            XCTAssertEqual(path, layout.project.path)
            XCTAssertTrue(reason.contains("目录"), reason)
            XCTAssertTrue(error.localizedDescription.contains("multipart 文件路径无效"), error.localizedDescription)
        }
    }

    func testMultipartPathWithNULThrowsClearError() throws {
        let layout = try makeProjectLayout()
        let request = APIRequest(
            method: .post,
            url: "https://up.test/upload",
            body: .multipart([.file(name: "f", path: "/tmp/a\u{0}b.txt", contentType: nil)])
        )
        XCTAssertThrowsError(try RequestPreparer.prepare(request, environment: nil, bodyStorageDirectory: layout.base)) { error in
            guard case BodyEncoderError.invalidFilePath(_, let reason) = error else {
                return XCTFail("应为 invalidFilePath，实际 \(error)")
            }
            XCTAssertTrue(reason.contains("空字节"), reason)
        }
    }

    func testMultipartEmptyResolvedPathThrowsClearError() throws {
        let layout = try makeProjectLayout()
        let environment = APIEnvironment(name: "E", variables: [KeyValueItem(key: "empty", value: "")])
        let request = APIRequest(
            method: .post,
            url: "https://up.test/upload",
            body: .multipart([.file(name: "f", path: "{{empty}}", contentType: nil)])
        )
        XCTAssertThrowsError(try RequestPreparer.prepare(request, environment: environment, bodyStorageDirectory: layout.base)) { error in
            guard case BodyEncoderError.invalidFilePath(_, let reason) = error else {
                return XCTFail("应为 invalidFilePath，实际 \(error)")
            }
            XCTAssertTrue(reason.contains("路径为空"), reason)
        }
    }

    func testMultipartMissingFileStillThrowsFileNotFound() throws {
        let layout = try makeProjectLayout()
        let request = APIRequest(
            method: .post,
            url: "https://up.test/upload",
            body: .multipart([.file(name: "f", path: layout.base.appendingPathComponent("nope.txt").path, contentType: nil)])
        )
        XCTAssertThrowsError(try RequestPreparer.prepare(request, environment: nil, bodyStorageDirectory: layout.base)) { error in
            guard case BodyEncoderError.fileNotFound = error else {
                return XCTFail("应为 fileNotFound，实际 \(error)")
            }
        }
    }
}
