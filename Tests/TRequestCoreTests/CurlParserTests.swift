import XCTest
@testable import TRequestCore

final class CurlParserTests: XCTestCase {

    // MARK: - 辅助

    private func parsed(_ text: String, file: StaticString = #filePath, line: UInt = #line) -> APIRequest {
        let result = CurlParser.parse(text)
        XCTAssertTrue(result.errors.isEmpty, "不该有错误：\(result.errors)", file: file, line: line)
        guard let request = result.request else {
            XCTFail("没有解析出请求", file: file, line: line)
            return APIRequest()
        }
        return request
    }

    private func warnings(_ text: String) -> [String] {
        CurlParser.parse(text).warnings
    }

    private func headerValue(_ request: APIRequest, _ name: String) -> String? {
        request.headers.last { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    // MARK: - 基本 / 词法

    func testSimpleGetURL() {
        let request = parsed("curl https://example.com/users")
        XCTAssertEqual(request.method, .get)
        XCTAssertEqual(request.url, "https://example.com/users")
        XCTAssertEqual(request.name, "example.com/users")
        XCTAssertTrue(request.headers.isEmpty)
        XCTAssertEqual(request.body, .none)
        XCTAssertEqual(request.auth, .none)
        let result = CurlParser.parse("curl https://example.com/users")
        XCTAssertTrue(result.warnings.isEmpty)
        XCTAssertTrue(result.isSuccess)
    }

    func testMultilineBackslashContinuation() {
        let text = """
        curl -X POST 'https://api.example.com/users' \\
          -H 'Content-Type: application/json' \\
          -H 'X-Trace: abc' \\
          -d '{"name":"alice"}'
        """
        let request = parsed(text)
        XCTAssertEqual(request.method, .post)
        XCTAssertEqual(request.url, "https://api.example.com/users")
        XCTAssertEqual(request.headers.map(\.key), ["Content-Type", "X-Trace"])
        XCTAssertEqual(headerValue(request, "X-Trace"), "abc")
        XCTAssertEqual(request.body, .raw(text: "{\"name\":\"alice\"}", contentType: "application/json"))
    }

    func testCRLFContinuationIsHandled() {
        let text = "curl -X POST 'https://api.example.com/x' \\\r\n  -H 'X-A: 1'\r\n"
        let request = parsed(text)
        XCTAssertEqual(request.method, .post)
        XCTAssertEqual(headerValue(request, "X-A"), "1")
    }

    func testSingleQuotesAndShellEscapedQuoteIdiom() {
        let request = parsed(#"curl 'https://example.com/it'\''s?a=b' -d 'a b "c"'"#)
        XCTAssertEqual(request.url, "https://example.com/it's?a=b")
        XCTAssertEqual(request.body, .raw(text: "a b \"c\"", contentType: "application/x-www-form-urlencoded"))
    }

    func testDoubleQuotesEscapeRules() {
        let request = parsed(#"curl "https://example.com/a\"b" -H "X-Note: C:\\temp""#)
        XCTAssertEqual(request.url, "https://example.com/a\"b")
        XCTAssertEqual(headerValue(request, "X-Note"), #"C:\temp"#)
    }

    func testANSICQuoting() {
        let request = parsed(#"curl https://example.com -d $'line1\nline2\t\'q\'' -H $'X-Hex: \x41'"#)
        XCTAssertEqual(request.body, .raw(text: "line1\nline2\t'q'", contentType: "application/x-www-form-urlencoded"))
        XCTAssertEqual(headerValue(request, "X-Hex"), "A")
    }

    func testDollarPromptPrefixIsTolerated() {
        let request = parsed("$ curl https://x.example/ok")
        XCTAssertEqual(request.url, "https://x.example/ok")
    }

    func testCommentsAreIgnored() {
        let text = "curl https://x.example/ok\n# 这是注释\n-H 'X-A: 1'"
        let request = parsed(text)
        XCTAssertEqual(headerValue(request, "X-A"), "1")
        XCTAssertEqual(request.url, "https://x.example/ok")
    }

    // MARK: - 数据选项

    func testDataDefaultsToPost() {
        let request = parsed("curl https://x.example -d 'a=1'")
        XCTAssertEqual(request.method, .post)
        XCTAssertEqual(request.body, .raw(text: "a=1", contentType: "application/x-www-form-urlencoded"))
    }

    func testExplicitMethodWinsOverData() {
        let request = parsed("curl -X PUT https://x.example -d 'a=1'")
        XCTAssertEqual(request.method, .put)
    }

    func testMultipleDataOptionsJoinedWithAmpersand() {
        let request = parsed("curl https://x.example -d 'a=1' --data 'b=2' --data-ascii 'c=3'")
        XCTAssertEqual(request.method, .post)
        XCTAssertEqual(request.body, .raw(text: "a=1&b=2&c=3", contentType: "application/x-www-form-urlencoded"))
    }

    func testDataBinaryKeepsStringVerbatim() {
        let request = parsed(#"curl https://x.example --data-binary '{"a":1}'"#)
        XCTAssertEqual(request.body, .raw(text: "{\"a\":1}", contentType: "application/x-www-form-urlencoded"))
    }

    func testDataFromFileIsIgnoredWithWarning() {
        let result = CurlParser.parse("curl https://x.example -d @payload.json")
        XCTAssertEqual(result.request?.body, RequestBody.none, "@file 被忽略")
        XCTAssertEqual(result.request?.method, .get, "没有数据了，按默认 GET")
        XCTAssertTrue(result.warnings.contains { $0.contains("从文件读取不受支持") }, "\(result.warnings)")
        XCTAssertTrue(result.errors.isEmpty)
    }

    func testDataRawTreatsAtAsLiteral() {
        let request = parsed("curl https://x.example --data-raw '@literal'")
        XCTAssertEqual(request.body, .raw(text: "@literal", contentType: "application/x-www-form-urlencoded"))
    }

    func testDataStdinIsIgnoredWithWarning() {
        let result = CurlParser.parse("curl https://x.example -d -")
        XCTAssertEqual(result.request?.body, RequestBody.none)
        XCTAssertTrue(result.warnings.contains { $0.contains("标准输入") }, "\(result.warnings)")
    }

    func testDataURLEncodeForms() {
        let text = """
        curl https://x.example \\
          --data-urlencode 'q=hello world&more' \\
          --data-urlencode 'bare value' \\
          --data-urlencode '=eq=1'
        """
        let request = parsed(text)
        XCTAssertEqual(
            request.body,
            .raw(
                text: "q=hello%20world%26more&bare%20value&eq%3D1",
                contentType: "application/x-www-form-urlencoded"
            )
        )
    }

    func testDataURLEncodeFromFileIsIgnoredWithWarning() {
        let result = CurlParser.parse("curl https://x.example --data-urlencode 'payload@file.txt'")
        XCTAssertEqual(result.request?.body, RequestBody.none)
        XCTAssertTrue(result.warnings.contains { $0.contains("从文件读取不受支持") }, "\(result.warnings)")
    }

    // MARK: - -G / -I / 方法

    func testGetMovesDataIntoQuery() {
        let request = parsed("curl -G 'https://x.example/search' -d 'q=a' -d 'page=2'")
        XCTAssertEqual(request.url, "https://x.example/search?q=a&page=2")
        XCTAssertEqual(request.method, .get)
        XCTAssertEqual(request.body, .none)
    }

    func testGetAppendsToExistingQuery() {
        let request = parsed("curl -G 'https://x.example/search?lang=zh' -d 'q=a'")
        XCTAssertEqual(request.url, "https://x.example/search?lang=zh&q=a")
    }

    func testGetWithExplicitMethodKeepsThatMethod() {
        let request = parsed("curl -G -X POST 'https://x.example' -d 'a=1'")
        XCTAssertEqual(request.method, .post)
        XCTAssertEqual(request.url, "https://x.example?a=1")
        XCTAssertEqual(request.body, .none)
    }

    func testHeadOption() {
        XCTAssertEqual(parsed("curl -I https://x.example").method, .head)
        XCTAssertEqual(parsed("curl --head https://x.example").method, .head)
    }

    func testUnknownHTTPMethodWarnsAndIsIgnored() {
        let result = CurlParser.parse("curl -X TRACE https://x.example")
        XCTAssertEqual(result.request?.method, .get)
        XCTAssertTrue(result.warnings.contains { $0.contains("不支持的 HTTP 方法") }, "\(result.warnings)")
    }

    // MARK: - 请求头

    func testHeaderParsingVariants() {
        let text = """
        curl https://x.example \\
          -H 'Accept: application/json' \\
          -H 'Content-Type:application/json' \\
          -H 'X-Empty;' \\
          -H 'X-Blank:' \\
          -H 'X-Multi: one' \\
          --header 'X-Multi: two'
        """
        let request = parsed(text)
        XCTAssertEqual(request.headers.map(\.key), ["Accept", "Content-Type", "X-Empty", "X-Blank", "X-Multi", "X-Multi"])
        XCTAssertEqual(headerValue(request, "Accept"), "application/json")
        XCTAssertEqual(headerValue(request, "Content-Type"), "application/json")
        XCTAssertEqual(headerValue(request, "X-Empty"), "")
        XCTAssertEqual(headerValue(request, "X-Blank"), "")
        XCTAssertEqual(request.headers.filter { $0.key == "X-Multi" }.map(\.value), ["one", "two"], "同名头按出现顺序都保留")
    }

    func testMalformedHeaderWarnsAndIsSkipped() {
        let result = CurlParser.parse("curl https://x.example -H 'NoColonHere'")
        XCTAssertTrue(result.request?.headers.isEmpty ?? false)
        XCTAssertTrue(result.warnings.contains { $0.contains("请求头缺少冒号") }, "\(result.warnings)")
    }

    func testHeaderFromFileWarns() {
        let result = CurlParser.parse("curl https://x.example -H @headers.txt")
        XCTAssertTrue(result.request?.headers.isEmpty ?? false)
        XCTAssertTrue(result.warnings.contains { $0.contains("-H @文件 不受支持") }, "\(result.warnings)")
    }

    func testLongOptionsWithEqualsSign() {
        let request = parsed("curl --request=PUT --header='X-A: 1' --data='x=1' https://x.example")
        XCTAssertEqual(request.method, .put)
        XCTAssertEqual(headerValue(request, "X-A"), "1")
        XCTAssertEqual(request.body, .raw(text: "x=1", contentType: "application/x-www-form-urlencoded"))
    }

    func testGluedShortOptionValues() {
        let request = parsed("curl -XPOST -H'X-A: 1' -d'a=1' https://x.example")
        XCTAssertEqual(request.method, .post)
        XCTAssertEqual(headerValue(request, "X-A"), "1")
        XCTAssertEqual(request.body, .raw(text: "a=1", contentType: "application/x-www-form-urlencoded"))
    }

    // MARK: - -F multipart

    func testFormTextAndFileParts() {
        let text = """
        curl https://up.example/upload \\
          -F 'name=alice' \\
          -F 'avatar=@/tmp/avatar.png;type=image/png' \\
          -F 'doc=@/tmp/a.pdf'
        """
        let request = parsed(text)
        XCTAssertEqual(request.method, .post)
        XCTAssertEqual(request.headers.count, 0)
        XCTAssertEqual(request.body, .multipart([
            .text(name: "name", value: "alice"),
            .file(name: "avatar", path: "/tmp/avatar.png", contentType: "image/png"),
            .file(name: "doc", path: "/tmp/a.pdf", contentType: nil)
        ]))
        // M3：-F 的绝对路径文件片段会给一条「请确认来源可信」的 warning（其余没有警告）
        let parsedResult = CurlParser.parse(text)
        XCTAssertEqual(parsedResult.warnings.count, 2, "\(parsedResult.warnings)")
        XCTAssertTrue(parsedResult.warnings.allSatisfy { $0.contains("绝对路径") }, "\(parsedResult.warnings)")
    }

    func testFormQuotedValueIsLiteralText() {
        let request = parsed(#"curl https://up.example -F 'at="@not-a-file"'"#)
        XCTAssertEqual(request.body, .multipart([.text(name: "at", value: "@not-a-file")]))
    }

    func testFormReadFileContentIsUnsupported() {
        let result = CurlParser.parse("curl https://up.example -F 'content=<file.txt'")
        XCTAssertEqual(result.request?.body, RequestBody.none)
        XCTAssertTrue(result.warnings.contains { $0.contains("不受支持") }, "\(result.warnings)")
    }

    func testFormFilenameParameterWarns() {
        let result = CurlParser.parse("curl https://up.example -F 'f=@/tmp/a.png;filename=x.png'")
        XCTAssertEqual(result.request?.body, .multipart([.file(name: "f", path: "/tmp/a.png", contentType: nil)]))
        XCTAssertTrue(result.warnings.contains { $0.contains("filename=") }, "\(result.warnings)")
    }

    func testFormAndDataTogetherWarnsAndMultipartWins() {
        let result = CurlParser.parse("curl https://up.example -F 'a=b' -d 'c=d'")
        XCTAssertEqual(result.request?.method, .post)
        XCTAssertEqual(result.request?.body, .multipart([.text(name: "a", value: "b")]))
        XCTAssertTrue(result.warnings.contains { $0.contains("同时出现 -d/--data 和 -F") }, "\(result.warnings)")
    }

    // MARK: - --json / -u / -A / -e

    func testJSONOption() {
        let request = parsed(#"curl https://x.example/items --json '{"a":1}'"#)
        XCTAssertEqual(request.method, .post)
        XCTAssertEqual(request.body, .raw(text: "{\"a\":1}", contentType: "application/json"))
    }

    func testJSONOptionWithExplicitContentTypeHeader() {
        let request = parsed(#"curl https://x.example/items --json '{}' -H 'Content-Type: application/vnd.api+json'"#)
        XCTAssertEqual(request.body, .raw(text: "{}", contentType: "application/vnd.api+json"))
    }

    func testUserOptionBuildsBasicAuthorizationHeaderWithWarning() {
        let result = CurlParser.parse("curl -u alice:secret https://x.example")
        let expected = "Basic " + Data("alice:secret".utf8).base64EncodedString()
        XCTAssertEqual(headerValue(result.request ?? APIRequest(), "Authorization"), expected)
        XCTAssertEqual(result.request?.auth, APIAuthRef.none, "模型里没有存明文凭证的位置，不写凭证引用")
        XCTAssertTrue(result.warnings.contains { $0.contains("-u") && $0.contains("明文") }, "\(result.warnings)")
    }

    func testUserOptionWithoutColonDefaultsToEmptyPassword() {
        let result = CurlParser.parse("curl -u alice https://x.example")
        XCTAssertEqual(headerValue(result.request ?? APIRequest(), "Authorization"), "Basic " + Data("alice:".utf8).base64EncodedString())
        XCTAssertTrue(result.warnings.contains { $0.contains("没有带密码部分") }, "\(result.warnings)")
    }

    func testUserAgentAndRefererOptions() {
        let request = parsed("curl -A 'MyAgent/1.0' -e 'https://ref.example/' --user-agent 'Other' https://x.example")
        XCTAssertEqual(request.headers.filter { $0.key == "User-Agent" }.map(\.value), ["MyAgent/1.0", "Other"])
        XCTAssertEqual(headerValue(request, "Referer"), "https://ref.example/")
    }

    // MARK: - 忽略 / 不支持选项的警告

    func testCompressedInsecureLocationAndMaxTimeWarn() {
        let result = CurlParser.parse("curl --compressed -k -L --max-time 5 https://x.example")
        XCTAssertEqual(result.request?.url, "https://x.example")
        XCTAssertTrue(result.errors.isEmpty)
        XCTAssertTrue(result.warnings.contains { $0.contains("--compressed") }, "\(result.warnings)")
        XCTAssertTrue(result.warnings.contains { $0.contains("-k/--insecure") }, "\(result.warnings)")
        XCTAssertTrue(result.warnings.contains { $0.contains("-L/--location") }, "\(result.warnings)")
        XCTAssertTrue(result.warnings.contains { $0.contains("--max-time 5") }, "\(result.warnings)")
    }

    func testUnsupportedOptionsWarnAndSkipTheirArguments() {
        let text = """
        curl -sS -o out.json --proxy http://127.0.0.1:8080 --cert cert.pem \\
          --cookie 'a=1' -x http://p -H 'X-Ok: 1' 'https://x.example/ok'
        """
        let result = CurlParser.parse(text)
        XCTAssertEqual(result.request?.url, "https://x.example/ok")
        XCTAssertEqual(result.request?.headers.map(\.key), ["X-Ok"])
        let joined = result.warnings.joined(separator: " | ")
        XCTAssertTrue(joined.contains("-o/--output"), joined)
        XCTAssertTrue(joined.contains("--proxy"), joined)
        XCTAssertTrue(joined.contains("--cert"), joined)
        XCTAssertTrue(joined.contains("--cookie"), joined)
        XCTAssertTrue(joined.contains("-x/--proxy"), joined)
        XCTAssertTrue(result.errors.isEmpty)
    }

    func testUnknownOptionWarnsAndSkipsNonURLValue() {
        let result = CurlParser.parse("curl --totally-unknown foo 'https://x.example/ok'")
        XCTAssertEqual(result.request?.url, "https://x.example/ok")
        XCTAssertTrue(result.warnings.contains { $0.contains("--totally-unknown") }, "\(result.warnings)")
    }

    func testUnknownOptionDoesNotSwallowURL() {
        let result = CurlParser.parse("curl --unknown-flag 'https://x.example/ok'")
        XCTAssertEqual(result.request?.url, "https://x.example/ok")
    }

    func testUnsupportedShortFlagWarns() {
        let result = CurlParser.parse("curl -Q 'QUIT' https://x.example")
        XCTAssertEqual(result.request?.url, "https://x.example")
        XCTAssertTrue(result.warnings.contains { $0.contains("-Q") && $0.contains("不受支持") }, "\(result.warnings)")
    }

    // MARK: - URL 处理

    func testSchemeIsAddedWhenMissing() {
        let request = parsed("curl example.com/health")
        XCTAssertEqual(request.url, "http://example.com/health")
        XCTAssertEqual(request.name, "example.com/health")
    }

    func testSuggestedNameStripsTrailingSlashAndDefaults() {
        XCTAssertEqual(parsed("curl https://example.com/").name, "example.com")
        XCTAssertEqual(parsed("curl https://example.com/status").name, "example.com/status")
        XCTAssertEqual(CurlParser.suggestedName(for: "not a url"), "导入的请求")
    }

    func testMultipleURLsKeepFirstAndWarn() {
        let result = CurlParser.parse("curl https://a.example/1 https://b.example/2")
        XCTAssertEqual(result.request?.url, "https://a.example/1")
        XCTAssertTrue(result.warnings.contains { $0.contains("一次只导入一个 URL") }, "\(result.warnings)")
    }

    func testURLAfterDoubleDashIsPositional() {
        let request = parsed("curl -X POST -- 'https://x.example/weird'")
        XCTAssertEqual(request.method, .post)
        XCTAssertEqual(request.url, "https://x.example/weird")
    }

    // MARK: - 错误

    func testNotCurlCommandIsAnError() {
        let result = CurlParser.parse("wget https://x.example")
        XCTAssertNil(result.request)
        XCTAssertTrue(result.isSuccess == false)
        XCTAssertTrue(result.errors.contains { $0.contains("不是 curl 命令") }, "\(result.errors)")
    }

    func testEmptyInputIsAnError() {
        let result = CurlParser.parse("   \n\t ")
        XCTAssertNil(result.request)
        XCTAssertTrue(result.errors.contains { $0.contains("命令是空的") }, "\(result.errors)")
    }

    func testUnterminatedQuotesAreErrors() {
        let single = CurlParser.parse("curl 'https://x.example")
        XCTAssertNil(single.request)
        XCTAssertTrue(single.errors.contains { $0.contains("单引号没有闭合") }, "\(single.errors)")
        let double = CurlParser.parse("curl \"https://x.example")
        XCTAssertNil(double.request)
        XCTAssertTrue(double.errors.contains { $0.contains("双引号没有闭合") }, "\(double.errors)")
    }

    func testMissingURLErrors() {
        let result = CurlParser.parse("curl -X POST -d 'a=1'")
        XCTAssertNil(result.request)
        XCTAssertTrue(result.errors.contains { $0.contains("没有找到 URL") }, "\(result.errors)")
    }

    func testMissingOptionValueErrors() {
        let result = CurlParser.parse("curl https://x.example -H")
        XCTAssertNil(result.request)
        XCTAssertTrue(result.errors.contains { $0.contains("选项 -H 缺少参数") }, "\(result.errors)")
    }
}
