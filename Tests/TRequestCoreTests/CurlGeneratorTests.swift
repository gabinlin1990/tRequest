import XCTest
@testable import TRequestCore

final class CurlGeneratorTests: XCTestCase {

    // MARK: - 辅助

    private func environment(_ pairs: [(String, String)]) -> APIEnvironment {
        APIEnvironment(
            name: "Test",
            variables: pairs.map { KeyValueItem(key: $0.0, value: $0.1) }
        )
    }

    private func command(_ request: APIRequest, environment: APIEnvironment? = nil) -> String {
        CurlGenerator.generate(request, environment: environment)
    }

    private func prepared(_ request: APIRequest, environment: APIEnvironment? = nil) throws -> RequestPreparation {
        try RequestPreparer.prepare(request, environment: environment)
    }

    /// 生成 → 再解析后的请求应和原请求「发出去的东西一样」：方法、URL、最终请求头、最终请求体字节。
    private func assertSamePreparedRequest(
        _ original: APIRequest,
        _ reparsed: APIRequest,
        environment: APIEnvironment? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let a = try prepared(original, environment: environment)
        let b = try prepared(reparsed, environment: nil)
        XCTAssertEqual(a.method, b.method, "方法不一致", file: file, line: line)
        XCTAssertEqual(a.url, b.url, "URL 不一致", file: file, line: line)
        XCTAssertEqual(a.headers, b.headers, "请求头不一致", file: file, line: line)
        XCTAssertEqual(a.body, b.body, "请求体字节不一致", file: file, line: line)
    }

    private func reparse(_ request: APIRequest, environment: APIEnvironment? = nil, file: StaticString = #filePath, line: UInt = #line) -> APIRequest {
        let text = CurlGenerator.generate(request, environment: environment)
        let result = CurlParser.parse(text)
        XCTAssertTrue(result.errors.isEmpty, "生成出来的命令解析失败：\(result.errors)\n命令：\n\(text)", file: file, line: line)
        guard let reparsed = result.request else {
            XCTFail("生成出来的命令没解析出请求：\n\(text)", file: file, line: line)
            return APIRequest()
        }
        return reparsed
    }

    // MARK: - 基本格式

    func testSimpleGETIsSingleLine() {
        let request = APIRequest(name: "GET", method: .get, url: "https://example.com/users")
        XCTAssertEqual(command(request), "curl 'https://example.com/users'")
        XCTAssertTrue(CurlGenerator.generateDetailed(request).warnings.isEmpty)
    }

    func testPOSTJSONMultiLineLayout() {
        let request = APIRequest(
            name: "新建用户",
            method: .post,
            url: "https://api.example.com/users",
            headers: [KeyValueItem(key: "Content-Type", value: "application/json")],
            body: .rawJSON(#"{"a":1}"#)
        )
        let expected = """
        curl -X POST 'https://api.example.com/users' \\
          -H 'Content-Type: application/json' \\
          -d '{"a":1}'
        """
        XCTAssertEqual(command(request), expected)
    }

    func testInferredContentTypeHeaderIsEmitted() {
        let request = APIRequest(method: .post, url: "https://x.example", body: .rawJSON(#"{"a":1}"#))
        let text = command(request)
        XCTAssertTrue(text.contains("-H 'Content-Type: application/json'"), text)
    }

    func testExplicitContentTypeIsNotDuplicated() {
        let request = APIRequest(
            method: .post,
            url: "https://x.example",
            headers: [KeyValueItem(key: "Content-Type", value: "application/vnd.api+json")],
            body: .rawJSON(#"{"a":1}"#)
        )
        let text = command(request)
        XCTAssertEqual(text.components(separatedBy: "Content-Type").count - 1, 1, "Content-Type 只出现一次：\n\(text)")
        XCTAssertTrue(text.contains("-H 'Content-Type: application/vnd.api+json'"), text)
    }

    func testShellQuoteEscapesSingleQuotes() {
        let request = APIRequest(
            method: .get,
            url: "https://x.example/a'b",
            headers: [KeyValueItem(key: "X-Note", value: "it's")]
        )
        let text = command(request)
        XCTAssertTrue(text.contains(#"'https://x.example/a'\''b'"#), text)
        XCTAssertTrue(text.contains(#"-H 'X-Note: it'\''s'"#), text)
    }

    func testShellQuoteAlwaysWrapsInSingleQuotes() {
        XCTAssertEqual(CurlGenerator.shellQuote("plain"), "'plain'")
        XCTAssertEqual(CurlGenerator.shellQuote("it's"), #"'it'\''s'"#)
        XCTAssertEqual(CurlGenerator.shellQuote(""), "''")
    }

    func testQueryItemsAreAppendedToURL() {
        let request = APIRequest(
            method: .get,
            url: "https://x.example/items",
            queryItems: [
                KeyValueItem(key: "page", value: "2"),
                KeyValueItem(key: "off", value: "x", enabled: false),
                KeyValueItem(key: "", value: "no-key")
            ]
        )
        XCTAssertEqual(command(request), "curl 'https://x.example/items?page=2'")
    }

    func testEmptyHeaderValueUsesSemicolonForm() {
        let request = APIRequest(method: .get, url: "https://x.example", headers: [KeyValueItem(key: "X-Empty", value: "")])
        let text = command(request)
        XCTAssertTrue(text.contains("-H 'X-Empty;'"), text)
        XCTAssertEqual(CurlParser.parse(text).request?.headers.map(\.key), ["X-Empty"])
    }

    func testHEADUsesDashI() {
        let request = APIRequest(method: .head, url: "https://x.example/ping", headers: [KeyValueItem(key: "Accept", value: "text/plain")])
        let text = command(request)
        XCTAssertTrue(text.hasPrefix("curl -I 'https://x.example/ping' \\\n"), text)
    }

    func testGETWithBodyAddsExplicitMethod() {
        let request = APIRequest(method: .get, url: "https://x.example", body: .rawText("abc"))
        let text = command(request)
        XCTAssertTrue(text.hasPrefix("curl -X GET 'https://x.example' \\\n"), text)
    }

    func testGETWithHeadersOmitsMethod() {
        let request = APIRequest(method: .get, url: "https://x.example", headers: [KeyValueItem(key: "X-A", value: "1")])
        let expected = """
        curl 'https://x.example' \\
          -H 'X-A: 1'
        """
        XCTAssertEqual(command(request), expected)
    }

    func testDataStartingWithAtUsesDataRaw() {
        let request = APIRequest(method: .post, url: "https://x.example", body: .rawText("@literal"))
        let text = command(request)
        XCTAssertTrue(text.contains("--data-raw '@literal'"), text)
        XCTAssertFalse(text.contains("-d '@literal'"), text)
    }

    // MARK: - 环境解析

    func testEnvironmentResolvesPlaceholders() {
        let env = environment([
            ("baseUrl", "https://staging.example.com"),
            ("token", "tok-123"),
            ("who", "alice")
        ])
        let request = APIRequest(
            name: "更新",
            method: .put,
            url: "{{baseUrl}}/users/1",
            headers: [
                KeyValueItem(key: "Authorization", value: "Bearer {{token}}"),
                KeyValueItem(key: "X-Who", value: "{{ who }}")
            ],
            body: .rawJSON(#"{"name":"{{who}}"}"#)
        )
        let generation = CurlGenerator.generateDetailed(request, environment: env)
        XCTAssertTrue(generation.command.contains("'https://staging.example.com/users/1'"), generation.command)
        XCTAssertTrue(generation.command.contains("-H 'Authorization: Bearer tok-123'"), generation.command)
        XCTAssertTrue(generation.command.contains("-H 'X-Who: alice'"), generation.command)
        XCTAssertTrue(generation.command.contains(#"-d '{"name":"alice"}'"#), generation.command)
        XCTAssertFalse(generation.command.contains("{{"), "环境里都定义了，不该留占位符")
        XCTAssertEqual(generation.warnings.count, 1, "只有 Authorization 明文提醒：\(generation.warnings)")
        XCTAssertTrue(generation.warnings[0].contains("Authorization"), generation.warnings[0])
    }

    func testWithoutEnvironmentPlaceholdersStayAndWarn() {
        let request = APIRequest(method: .get, url: "{{baseUrl}}/users")
        let generation = CurlGenerator.generateDetailed(request)
        XCTAssertTrue(generation.command.contains("'{{baseUrl}}/users'"), generation.command)
        XCTAssertTrue(generation.warnings.contains { $0.contains("未定义变量") && $0.contains("baseUrl") }, "\(generation.warnings)")
    }

    func testPartiallyResolvedEnvironmentReportsRemaining() {
        let env = environment([("baseUrl", "https://dev.example.com")])
        let request = APIRequest(method: .get, url: "{{baseUrl}}/{{missing}}")
        let generation = CurlGenerator.generateDetailed(request, environment: env)
        XCTAssertTrue(generation.command.contains("'https://dev.example.com/{{missing}}'"), generation.command)
        XCTAssertTrue(generation.warnings.contains { $0.contains("missing") }, "\(generation.warnings)")
    }

    // MARK: - multipart / form / binary

    func testMultipartGeneration() {
        let request = APIRequest(
            method: .post,
            url: "https://up.example/upload",
            body: .multipart([
                .text(name: "name", value: "alice"),
                .file(name: "avatar", path: "/tmp/a.png", contentType: "image/png"),
                .file(name: "doc", path: "/tmp/a.pdf", contentType: nil)
            ])
        )
        let text = command(request)
        XCTAssertTrue(text.contains("-F 'name=alice'"), text)
        XCTAssertTrue(text.contains("-F 'avatar=@/tmp/a.png;type=image/png'"), text)
        XCTAssertTrue(text.contains("-F 'doc=@/tmp/a.pdf'"), text)
        XCTAssertFalse(text.contains("Content-Type"), "multipart 的 boundary 由 curl 生成，不补 Content-Type：\n\(text)")
    }

    func testMultipartTextStartingWithAtIsQuoted() {
        let request = APIRequest(method: .post, url: "https://up.example", body: .multipart([.text(name: "at", value: "@literal")]))
        let text = command(request)
        XCTAssertTrue(text.contains(#"-F 'at="@literal"'"#), text)
        XCTAssertEqual(reparse(request).body, .multipart([.text(name: "at", value: "@literal")]))
    }

    func testFormURLEncodedGeneration() {
        let request = APIRequest(
            method: .post,
            url: "https://x.example/form",
            body: .formUrlEncoded([
                KeyValueItem(key: "q", value: "hello world"),
                KeyValueItem(key: "page", value: "2"),
                KeyValueItem(key: "off", value: "x", enabled: false)
            ])
        )
        let text = command(request)
        XCTAssertTrue(text.contains("-H 'Content-Type: application/x-www-form-urlencoded; charset=utf-8'"), text)
        XCTAssertTrue(text.contains("-d 'q=hello%20world&page=2'"), text)
    }

    func testBinaryBodyUsesPlaceholderAndWarns() {
        let request = APIRequest(method: .post, url: "https://x.example/bin", body: .binary(data: Data([1, 2, 3, 4])))
        let generation = CurlGenerator.generateDetailed(request)
        XCTAssertTrue(generation.command.contains("--data-binary '<二进制请求体 4 字节（未包含）>'"), generation.command)
        XCTAssertTrue(generation.command.contains("-H 'Content-Type: application/octet-stream'"), generation.command)
        XCTAssertTrue(generation.warnings.contains { $0.contains("二进制请求体") }, "\(generation.warnings)")
    }

    func testAuthorizationHeaderProducesWarning() {
        let request = APIRequest(method: .get, url: "https://x.example", headers: [KeyValueItem(key: "Authorization", value: "Bearer secret")])
        let generation = CurlGenerator.generateDetailed(request)
        XCTAssertTrue(generation.command.contains("-H 'Authorization: Bearer secret'"), generation.command)
        XCTAssertTrue(generation.warnings.contains { $0.contains("Authorization") && $0.contains("明文") }, "\(generation.warnings)")

        let proxy = APIRequest(method: .get, url: "https://x.example", headers: [KeyValueItem(key: "proxy-authorization", value: "Basic x")])
        XCTAssertTrue(CurlGenerator.generateDetailed(proxy).warnings.contains { $0.contains("Authorization") })
    }

    // MARK: - 用 RequestPreparation 生成

    func testPreparationOverloadMatchesEnvironmentGeneration() throws {
        let env = environment([("baseUrl", "https://staging.example.com"), ("token", "tok-123"), ("who", "alice")])
        let request = APIRequest(
            method: .post,
            url: "{{baseUrl}}/users",
            queryItems: [KeyValueItem(key: "dry", value: "1")],
            headers: [
                KeyValueItem(key: "Content-Type", value: "application/json"),
                KeyValueItem(key: "Authorization", value: "Bearer {{token}}")
            ],
            body: .rawJSON(#"{"name":"{{who}}"}"#)
        )
        let viaEnvironment = CurlGenerator.generateDetailed(request, environment: env)
        let viaPreparation = CurlGenerator.generateDetailed(request, preparation: try prepared(request, environment: env))
        XCTAssertEqual(viaPreparation.command, viaEnvironment.command)
        XCTAssertEqual(viaPreparation.warnings, viaEnvironment.warnings)
    }

    // MARK: - 生成 → 再解析往返

    func testRoundTripPOSTJSON() throws {
        let request = APIRequest(
            name: "新建用户",
            method: .post,
            url: "https://api.example.com/users",
            headers: [
                KeyValueItem(key: "Content-Type", value: "application/json"),
                KeyValueItem(key: "X-Trace", value: "trace-1")
            ],
            body: .rawJSON(#"{"name":"alice","tags":["a","b"]}"#)
        )
        let reparsed = reparse(request)
        XCTAssertEqual(reparsed.method, .post)
        XCTAssertEqual(reparsed.url, "https://api.example.com/users")
        try assertSamePreparedRequest(request, reparsed)
    }

    func testRoundTripGETWithHeadersAndQuery() throws {
        let request = APIRequest(
            name: "列表",
            method: .get,
            url: "https://api.example.com/items",
            queryItems: [KeyValueItem(key: "page", value: "2"), KeyValueItem(key: "q", value: "hello world")],
            headers: [KeyValueItem(key: "Accept", value: "application/json"), KeyValueItem(key: "X-Empty", value: "")]
        )
        try assertSamePreparedRequest(request, reparse(request))
    }

    func testRoundTripMultipart() {
        let parts: [MultipartPart] = [
            .text(name: "name", value: "alice"),
            .text(name: "note", value: "it's a note"),
            .file(name: "avatar", path: "/tmp/a.png", contentType: "image/png"),
            .file(name: "doc", path: "/tmp/a.pdf", contentType: nil)
        ]
        let request = APIRequest(method: .post, url: "https://up.example/upload", body: .multipart(parts))
        let reparsed = reparse(request)
        XCTAssertEqual(reparsed.method, .post)
        XCTAssertEqual(reparsed.url, "https://up.example/upload")
        XCTAssertEqual(reparsed.headers, [])
        XCTAssertEqual(reparsed.body, .multipart(parts))
    }

    func testRoundTripFormURLEncoded() throws {
        let request = APIRequest(
            method: .post,
            url: "https://x.example/form",
            body: .formUrlEncoded([
                KeyValueItem(key: "q", value: "hello world"),
                KeyValueItem(key: "a", value: "x&y=z")
            ])
        )
        try assertSamePreparedRequest(request, reparse(request))
    }

    func testRoundTripWithEnvironmentValues() throws {
        let env = environment([
            ("baseUrl", "https://staging.example.com"),
            ("token", "tok-123"),
            ("who", "alice")
        ])
        let request = APIRequest(
            method: .put,
            url: "{{baseUrl}}/users/1",
            headers: [
                KeyValueItem(key: "Content-Type", value: "application/json"),
                KeyValueItem(key: "Authorization", value: "Bearer {{token}}")
            ],
            body: .rawJSON(#"{"name":"{{who}}"}"#)
        )
        let reparsed = reparse(request, environment: env)
        XCTAssertFalse(CurlGenerator.generate(request, environment: env).contains("{{"))
        // 解析出来的请求是「解析后」的确定值；再和用环境 prepare 的最终请求比
        let expected = try prepared(request, environment: env)
        let actual = try prepared(reparsed)
        XCTAssertEqual(expected.method, actual.method)
        XCTAssertEqual(expected.url, actual.url)
        XCTAssertEqual(expected.headers, actual.headers)
        XCTAssertEqual(expected.body, actual.body)
    }

    func testRoundTripRawBodyWithQuotesAndNewlines() throws {
        let body = "line1'\nline2 \"quoted\"\nline3 \\ end"
        let request = APIRequest(method: .post, url: "https://x.example/raw", body: .raw(text: body, contentType: "text/plain"))
        let reparsed = reparse(request)
        XCTAssertEqual(reparsed.body, .raw(text: body, contentType: "text/plain"))
        try assertSamePreparedRequest(request, reparsed)
    }

    func testRoundTripAllMethods() {
        for method in HTTPMethod.allCases {
            let request = APIRequest(method: method, url: "https://x.example/m/\(method.rawValue.lowercased())")
            let reparsed = reparse(request)
            XCTAssertEqual(reparsed.method, method, "\(method) 往返后方法不变")
            XCTAssertEqual(reparsed.url, request.url, "\(method) 往返后 URL 不变")
        }
    }
}
