import XCTest
@testable import TRequestCore

final class RequestPreparerTests: XCTestCase {

    // MARK: - 完整替换

    func testPrepareResolvesURLQueryHeadersAndBody() throws {
        let environment = APIEnvironment(
            name: "Staging",
            variables: [
                KeyValueItem(key: "baseUrl", value: "https://staging.example.com"),
                KeyValueItem(key: "userId", value: "42"),
                KeyValueItem(key: "query", value: "张三"),
                KeyValueItem(key: "trace", value: "trace-1"),
                KeyValueItem(key: "name", value: "alice")
            ]
        )
        let request = APIRequest(
            name: "更新用户",
            method: .post,
            url: "{{ baseUrl }}/users/{{userId}}",
            queryItems: [
                KeyValueItem(key: "q", value: "{{query}}"),
                KeyValueItem(key: "limit", value: "10"),
                KeyValueItem(key: "off", value: "{{never}}", enabled: false),
                KeyValueItem(key: "", value: "no-key")
            ],
            headers: [
                KeyValueItem(key: "X-Trace", value: "{{trace}}"),
                KeyValueItem(key: "X-Off", value: "{{alsoNever}}", enabled: false)
            ],
            body: .rawJSON("{\"name\": \"{{name}}\"}")
        )

        let preparation = try RequestPreparer.prepare(request, environment: environment)

        XCTAssertEqual(preparation.method, .post)
        let components = try XCTUnwrap(URLComponents(url: preparation.url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.host, "staging.example.com")
        XCTAssertEqual(components.path, "/users/42")
        let query = components.queryItems ?? []
        XCTAssertEqual(query.first(where: { $0.name == "q" })?.value, "张三")
        XCTAssertEqual(query.first(where: { $0.name == "limit" })?.value, "10")
        XCTAssertNil(query.first(where: { $0.name == "off" }), "未启用的 query 不发送")
        XCTAssertNil(query.first(where: { $0.name == "" }), "空 key 的 query 不发送")

        XCTAssertEqual(preparation.headerValue(for: "X-Trace"), "trace-1")
        XCTAssertNil(preparation.headerValue(for: "X-Off"), "未启用的请求头不发送")
        XCTAssertEqual(preparation.headerValue(for: "Content-Type"), "application/json", "编码器补的 Content-Type")
        XCTAssertEqual(preparation.body.map { String(decoding: $0, as: UTF8.self) }, "{\"name\": \"alice\"}")
        XCTAssertTrue(preparation.unresolved.isEmpty, "禁用的条目里的变量不算未定义：\(preparation.unresolved)")
        XCTAssertNil(preparation.unresolvedHint)
    }

    func testPrepareUsesEnvironmentContextOnlyForEnabledEntries() throws {
        let environment = APIEnvironment(
            name: "E",
            variables: [
                KeyValueItem(key: "host", value: "on.example.com"),
                KeyValueItem(key: "off", value: "nope", enabled: false)
            ]
        )
        let request = APIRequest(method: .get, url: "https://{{host}}/{{off}}")
        let preparation = try RequestPreparer.prepare(request, environment: environment)
        // `{{off}}` 因为环境变量被禁用，属于未定义：原样保留在 URL 里并上报。
        XCTAssertTrue(preparation.url.absoluteString.hasPrefix("https://on.example.com/"))
        XCTAssertEqual(preparation.unresolvedVariables, ["off"])
    }

    func testPrepareWithNoEnvironmentLeavesPlaceholdersLiteral() throws {
        let request = APIRequest(method: .get, url: "https://api.test/{{path}}")
        let preparation = try RequestPreparer.prepare(request, environment: nil)
        XCTAssertEqual(preparation.unresolvedVariables, ["path"])
        // 没定义就原样保留在 URL 里（URLComponents 会把花括号百分号编码成 %7B%7B…%7D%7D，这是 URL 规范化）。
        XCTAssertEqual(preparation.url.absoluteString, "https://api.test/%7B%7Bpath%7D%7D")
        XCTAssertEqual(preparation.url.path, "/{{path}}")
    }

    func testOverridesWinOverEnvironmentVariables() throws {
        let environment = APIEnvironment(
            name: "E",
            variables: [
                KeyValueItem(key: "baseUrl", value: "https://env.example.com"),
                KeyValueItem(key: "team", value: "core")
            ]
        )
        let request = APIRequest(
            method: .get,
            url: "{{baseUrl}}/{{team}}",
            headers: [KeyValueItem(key: "X-Team", value: "{{team}}")]
        )
        let preparation = try RequestPreparer.prepare(
            request,
            environment: environment,
            overrides: ["baseUrl": "https://override.example.com"]
        )
        XCTAssertEqual(preparation.url.absoluteString, "https://override.example.com/core")
        XCTAssertEqual(preparation.headerValue(for: "X-Team"), "core", "没被覆盖的环境变量仍然可用")
        XCTAssertTrue(preparation.unresolved.isEmpty)
    }

    func testPrepareWithVariablesDictionary() throws {
        let request = APIRequest(
            method: .get,
            url: "{{baseUrl}}/x",
            headers: [KeyValueItem(key: "X-V", value: "{{v}}")]
        )
        let preparation = try RequestPreparer.prepare(request, variables: ["baseUrl": "https://api.test", "v": "1"])
        XCTAssertEqual(preparation.url.absoluteString, "https://api.test/x")
        XCTAssertEqual(preparation.headerValue(for: "X-V"), "1")
    }

    // MARK: - 未定义变量收集

    func testUnresolvedPlaceholdersCollectedAcrossAllFields() throws {
        let environment = APIEnvironment(
            name: "E",
            variables: [KeyValueItem(key: "baseUrl", value: "https://api.test")]
        )
        let request = APIRequest(
            method: .post,
            url: "{{baseUrl}}/users/{{userId}}",
            queryItems: [KeyValueItem(key: "q", value: "{{query}}"), KeyValueItem(key: "fixed", value: "1")],
            headers: [
                KeyValueItem(key: "X-Trace", value: "{{trace}}"),
                KeyValueItem(key: "X-Token", value: "{{token}}"),
                KeyValueItem(key: "Authorization", value: "Bearer {{cred:sso}}")
            ],
            body: .rawJSON("{\"name\": \"{{name}}\", \"again\": \"{{userId}}\"}")
        )

        let preparation = try RequestPreparer.prepare(request, environment: environment)

        XCTAssertEqual(
            preparation.unresolvedVariables,
            ["userId", "query", "trace", "token", "name"],
            "按 URL → query → headers → body 出现顺序去重收集"
        )
        XCTAssertEqual(preparation.unresolvedCredentials, ["sso"])
        XCTAssertEqual(preparation.unresolvedHint, "未定义变量：userId、query、trace、token、name；未解析凭证：sso")
        // 没静默丢掉：占位符原样留在最终请求里（URL 里被百分号编码为 %7B%7BuserId%7D%7D）
        XCTAssertEqual(preparation.url.path, "/users/{{userId}}")
        XCTAssertEqual(preparation.headerValue(for: "X-Trace"), "{{trace}}")
        XCTAssertEqual(preparation.headerValue(for: "Authorization"), "Bearer {{cred:sso}}")
        let body = String(decoding: try XCTUnwrap(preparation.body), as: UTF8.self)
        XCTAssertEqual(body, "{\"name\": \"{{name}}\", \"again\": \"{{userId}}\"}")
    }

    func testCredentialNamespaceIsNotTreatedAsPlainVariableEvenIfEnvDefinesIt() throws {
        let environment = APIEnvironment(
            name: "E",
            variables: [KeyValueItem(key: "cred:sso", value: "leaked")]
        )
        let request = APIRequest(
            method: .get,
            url: "https://api.test",
            headers: [KeyValueItem(key: "Authorization", value: "Bearer {{cred:sso}}")]
        )
        let preparation = try RequestPreparer.prepare(request, environment: environment)
        XCTAssertEqual(preparation.headerValue(for: "Authorization"), "Bearer {{cred:sso}}")
        XCTAssertEqual(preparation.unresolvedVariables, [])
        XCTAssertEqual(preparation.unresolvedCredentials, ["sso"])
    }

    func testCredentialProviderResolvesCredentialPlaceholders() throws {
        let request = APIRequest(
            method: .get,
            url: "https://api.test",
            headers: [KeyValueItem(key: "Authorization", value: "Bearer {{cred:sso}}")]
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil) { key in
            key == "cred:sso" ? "real-token" : nil
        }
        XCTAssertEqual(preparation.headerValue(for: "Authorization"), "Bearer real-token")
        XCTAssertTrue(preparation.unresolved.isEmpty)
    }

    // MARK: - 请求头 / 请求体

    func testExplicitContentTypeWinsOverBodyEncoder() throws {
        let request = APIRequest(
            method: .post,
            url: "https://api.test/raw",
            headers: [KeyValueItem(key: "Content-Type", value: "application/vnd.api+json")],
            body: .rawJSON("{}")
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil)
        XCTAssertEqual(preparation.headerValue(for: "Content-Type"), "application/vnd.api+json")
        XCTAssertEqual(
            preparation.headers.filter { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }.count,
            1,
            "不应再追加编码器默认的 Content-Type"
        )
    }

    func testHeaderNamesAndValuesAreResolvedAndLaterDuplicatesWin() throws {
        let environment = APIEnvironment(
            name: "E",
            variables: [
                KeyValueItem(key: "headerName", value: "X-Dynamic"),
                KeyValueItem(key: "v1", value: "one"),
                KeyValueItem(key: "v2", value: "two")
            ]
        )
        let request = APIRequest(
            method: .get,
            url: "https://api.test",
            headers: [
                KeyValueItem(key: "{{headerName}}", value: "{{v1}}"),
                KeyValueItem(key: "x-dynamic", value: "{{v2}}"),
                KeyValueItem(key: "x-dynamic", value: "{{v2}}")  // 同值重复
            ]
        )
        let preparation = try RequestPreparer.prepare(request, environment: environment)
        XCTAssertEqual(preparation.headerValue(for: "X-Dynamic"), "two", "同名头不区分大小写，后者覆盖")
        XCTAssertEqual(
            preparation.headers.filter { $0.name.caseInsensitiveCompare("X-Dynamic") == .orderedSame }.count,
            1
        )
        XCTAssertTrue(preparation.unresolved.isEmpty)
    }

    func testFormURLEncodedBodyResolvedAndMissingCollected() throws {
        let environment = APIEnvironment(name: "E", variables: [KeyValueItem(key: "a", value: "1 2")])
        let request = APIRequest(
            method: .post,
            url: "https://api.test/form",
            body: .formUrlEncoded([
                KeyValueItem(key: "field", value: "{{a}}"),
                KeyValueItem(key: "other", value: "{{missingOne}}"),
                KeyValueItem(key: "off", value: "{{never}}", enabled: false)
            ])
        )
        let preparation = try RequestPreparer.prepare(request, environment: environment)
        let body = String(decoding: try XCTUnwrap(preparation.body), as: UTF8.self)
        XCTAssertEqual(body, "field=1%202&other=%7B%7BmissingOne%7D%7D", "未定义变量的占位符按表单规则百分号编码")
        XCTAssertEqual(preparation.unresolvedVariables, ["missingOne"])
        XCTAssertEqual(preparation.headerValue(for: "Content-Type"), "application/x-www-form-urlencoded; charset=utf-8")
    }

    func testMultipartTextFieldVariablesResolvedAndBoundaryKept() throws {
        let environment = APIEnvironment(name: "E", variables: [KeyValueItem(key: "val", value: "hello")])
        let request = APIRequest(
            method: .post,
            url: "https://api.test/upload",
            body: .multipart([
                .text(name: "field", value: "{{val}}"),
                .text(name: "second", value: "{{orphan}}")
            ])
        )
        let preparation = try RequestPreparer.prepare(request, environment: environment)
        let contentType = try XCTUnwrap(preparation.headerValue(for: "Content-Type"))
        XCTAssertTrue(contentType.hasPrefix("multipart/form-data; boundary="))
        let boundary = String(contentType.dropFirst("multipart/form-data; boundary=".count))
        let text = String(decoding: try XCTUnwrap(preparation.body), as: UTF8.self)
        XCTAssertTrue(text.contains("--\(boundary)\r\nContent-Disposition: form-data; name=\"field\"\r\n\r\nhello\r\n"))
        XCTAssertTrue(text.contains("Content-Disposition: form-data; name=\"second\"\r\n\r\n{{orphan}}\r\n"))
        XCTAssertEqual(preparation.unresolvedVariables, ["orphan"])
    }

    func testNoBodyHasNoContentType() throws {
        let request = APIRequest(method: .delete, url: "https://api.test/users/1")
        let preparation = try RequestPreparer.prepare(request, environment: nil)
        XCTAssertNil(preparation.body)
        XCTAssertNil(preparation.headerValue(for: "Content-Type"))
    }

    func testInvalidURLThrowsHTTPClientError() {
        let request = APIRequest(method: .get, url: "http://[::1/nope")
        XCTAssertThrowsError(try RequestPreparer.prepare(request, environment: nil)) { error in
            guard case HTTPClientError.invalidURL = error else {
                return XCTFail("应为 HTTPClientError.invalidURL，实际 \(error)")
            }
        }
    }

    // MARK: - URLRequest 组装

    func testMakeURLRequestCarriesMethodHeadersBodyAndTimeout() throws {
        let request = APIRequest(
            method: .put,
            url: "https://api.test/x?existing=1",
            queryItems: [KeyValueItem(key: "added", value: "2")],
            headers: [KeyValueItem(key: "X-A", value: "a")],
            body: .rawText("hi")
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil)
        let urlRequest = preparation.makeURLRequest(timeout: 12)
        XCTAssertEqual(urlRequest.httpMethod, "PUT")
        let components = try XCTUnwrap(urlRequest.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
        let query = components.queryItems ?? []
        XCTAssertEqual(query.count, 2, "URL 里原有的 query 要保留")
        XCTAssertEqual(query.first(where: { $0.name == "existing" })?.value, "1")
        XCTAssertEqual(query.first(where: { $0.name == "added" })?.value, "2")
        XCTAssertEqual(urlRequest.value(forHTTPHeaderField: "X-A"), "a")
        XCTAssertEqual(urlRequest.value(forHTTPHeaderField: "Content-Type"), "text/plain")
        XCTAssertEqual(urlRequest.httpBody.map { String(decoding: $0, as: UTF8.self) }, "hi")
        XCTAssertEqual(urlRequest.timeoutInterval, 12)
    }

    // MARK: - 仅诊断（不编码 / 不读文件）

    func testDiagnoseMatchesPrepareWithoutEncodingBody() throws {
        let environment = APIEnvironment(name: "E", variables: [KeyValueItem(key: "baseUrl", value: "https://api.test")])
        let request = APIRequest(
            method: .post,
            url: "{{baseUrl}}/{{userId}}",
            queryItems: [KeyValueItem(key: "q", value: "{{query}}")],
            headers: [KeyValueItem(key: "X-Trace", value: "{{trace}}"), KeyValueItem(key: "Auth", value: "{{cred:token}}")],
            body: .multipart([
                .text(name: "f", value: "{{val}}"),
                .file(name: "upload", path: "/definitely/not/here/{{fileName}}.txt", contentType: nil)
            ])
        )
        // prepare 会因为 multipart 文件不存在抛错；diagnose 不读文件，只扫占位符。
        XCTAssertThrowsError(try RequestPreparer.prepare(request, environment: environment))
        let diagnosed = RequestPreparer.diagnose(request, environment: environment)
        XCTAssertEqual(diagnosed.variables, ["userId", "query", "trace", "val", "fileName"])
        XCTAssertEqual(diagnosed.credentials, ["token"])
        XCTAssertEqual(diagnosed.hint, "未定义变量：userId、query、trace、val、fileName；未解析凭证：token")
    }

    func testDiagnoseCleanRequestHasNilHint() {
        let environment = APIEnvironment(name: "E", variables: [KeyValueItem(key: "baseUrl", value: "https://api.test")])
        let request = APIRequest(method: .get, url: "{{baseUrl}}/ok")
        let diagnosed = RequestPreparer.diagnose(request, environment: environment)
        XCTAssertTrue(diagnosed.isEmpty)
        XCTAssertNil(diagnosed.hint)
    }

    func testDiagnoseIgnoresDisabledItems() {
        let request = APIRequest(
            method: .get,
            url: "https://api.test",
            queryItems: [KeyValueItem(key: "q", value: "{{offQuery}}", enabled: false)],
            headers: [KeyValueItem(key: "X-Off", value: "{{offHeader}}", enabled: false)]
        )
        let diagnosed = RequestPreparer.diagnose(request, variables: [:])
        XCTAssertTrue(diagnosed.isEmpty, "未启用的条目不会发送，也不该报未定义：\(diagnosed)")
    }

    // MARK: - 解析后 key 为空的条目

    func testResolvedEmptyHeaderKeyIsSkipped() throws {
        let environment = APIEnvironment(name: "E", variables: [
            KeyValueItem(key: "empty", value: ""),
            KeyValueItem(key: "ok", value: "1")
        ])
        let request = APIRequest(
            method: .get,
            url: "https://api.test/x",
            headers: [
                // 原始 key 非空（isUsable 为 true），但解析后变成空串 → 不发空名请求头
                KeyValueItem(key: "{{empty}}", value: "ghost"),
                KeyValueItem(key: "  {{empty}}  ", value: "ghost2"),
                KeyValueItem(key: "X-Ok", value: "{{ok}}")
            ]
        )
        let preparation = try RequestPreparer.prepare(request, environment: environment)
        XCTAssertEqual(preparation.headers, [HeaderField(name: "X-Ok", value: "1")], "解析后 key 为空的请求头应跳过，不报错")
        XCTAssertTrue(preparation.unresolved.isEmpty)
        XCTAssertNil(preparation.headerValue(for: ""))
        // KeyValueItem.isUsable 只看原始 key（语义不变，解析后为空由 RequestPreparer 丢掉）
        XCTAssertTrue(request.headers[0].isUsable)
        XCTAssertTrue(request.headers[1].isUsable)
    }

    func testResolvedEmptyQueryKeyIsSkipped() throws {
        let environment = APIEnvironment(name: "E", variables: [KeyValueItem(key: "empty", value: "")])
        let request = APIRequest(
            method: .get,
            url: "https://api.test/x",
            queryItems: [
                KeyValueItem(key: "{{empty}}", value: "ghost"),
                KeyValueItem(key: "q", value: "1")
            ]
        )
        let preparation = try RequestPreparer.prepare(request, environment: environment)
        let components = try XCTUnwrap(URLComponents(url: preparation.url, resolvingAgainstBaseURL: false))
        let query = components.queryItems ?? []
        XCTAssertEqual(query.map(\.name), ["q"], "解析后 key 为空的 query 参数应跳过")
        XCTAssertEqual(query.first?.value, "1")
    }

    // MARK: - 提示文案

    func testHintTextVariants() {
        XCTAssertNil(UnresolvedPlaceholders().hint)
        XCTAssertEqual(UnresolvedPlaceholders(variables: ["a"]).hint, "未定义变量：a")
        XCTAssertEqual(UnresolvedPlaceholders(variables: ["a", "b"]).hint, "未定义变量：a、b")
        XCTAssertEqual(UnresolvedPlaceholders(credentials: ["sso"]).hint, "未解析凭证：sso")
        XCTAssertEqual(
            UnresolvedPlaceholders(variables: ["a"], credentials: ["sso", "key"]).hint,
            "未定义变量：a；未解析凭证：sso、key"
        )
    }
}
