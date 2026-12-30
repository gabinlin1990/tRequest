import XCTest
@testable import TRequestCore

final class HTTPClientTests: XCTestCase {

    override func setUp() {
        super.setUp()
        MockURLProtocol.reset()
    }

    private func makeClient() -> HTTPClient {
        HTTPClient(configuration: MockURLProtocol.makeConfiguration())
    }

    // MARK: - GET

    func testGETAppliesVariablesHeadersAndQueryItems() async throws {
        let payload = Data("{\"ok\":true}".utf8)
        MockURLProtocol.reset(stub: .init(
            statusCode: 201,
            headers: ["Content-Type": "application/json", "X-Server": "tRequest-tests"],
            body: payload
        ))

        let request = APIRequest(
            name: "列用户",
            method: .get,
            url: "{{baseUrl}}/users",
            queryItems: [
                KeyValueItem(key: "limit", value: "10"),
                KeyValueItem(key: "q", value: "{{term}}"),
                KeyValueItem(key: "disabled", value: "x", enabled: false),
                KeyValueItem(key: "", value: "no-key")
            ],
            headers: [
                KeyValueItem(key: "X-Trace", value: "{{trace}}"),
                KeyValueItem(key: "X-Off", value: "no", enabled: false)
            ]
        )

        let response = try await makeClient().send(
            request,
            variables: ["baseUrl": "https://api.test", "term": "张三", "trace": "trace-1"],
            timeout: 10
        )

        // 发出的请求
        let sent = try XCTUnwrap(MockURLProtocol.requests.first)
        XCTAssertEqual(sent.httpMethod, "GET")
        let sentURL = try XCTUnwrap(sent.url?.absoluteString)
        XCTAssertTrue(sentURL.hasPrefix("https://api.test/users?"), "URL 应插值：\(sentURL)")
        let components = try XCTUnwrap(URLComponents(string: sentURL))
        let query = components.queryItems ?? []
        XCTAssertEqual(query.first(where: { $0.name == "limit" })?.value, "10")
        XCTAssertEqual(query.first(where: { $0.name == "q" })?.value, "张三")
        XCTAssertNil(query.first(where: { $0.name == "disabled" }), "未启用的 query 参数不应发送")
        XCTAssertNil(query.first(where: { $0.name == "" }), "空 key 的 query 参数不应发送")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Trace"), "trace-1")
        XCTAssertNil(sent.value(forHTTPHeaderField: "X-Off"))
        XCTAssertTrue((MockURLProtocol.bodies.first ?? nil) == nil, "GET 不应带请求体")

        // 响应
        XCTAssertEqual(response.statusCode, 201)
        XCTAssertEqual(try response.body.readAll(), payload, "响应体落盘文件内容应与响应一致")
        XCTAssertEqual(response.byteCount, payload.count)
        XCTAssertEqual(response.headers["X-Server"], "tRequest-tests")
        XCTAssertEqual(response.headers["Content-Type"], "application/json")
        XCTAssertEqual(response.finalURL?.absoluteString, sent.url?.absoluteString)
        XCTAssertGreaterThan(response.durationMs, 0, "耗时应大于 0")
        XCTAssertEqual(response.bodyText(), "{\"ok\":true}")
    }

    // MARK: - POST + 请求体

    func testPOSTJSONBodyIsInterpolatedAndSent() async throws {
        MockURLProtocol.reset(stub: .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data("{}".utf8)))

        let request = APIRequest(
            name: "创建用户",
            method: .post,
            url: "https://api.test/users",
            headers: [KeyValueItem(key: "X-Custom", value: "1")],
            body: .rawJSON("{\"name\": \"{{name}}\", \"age\": 3}")
        )

        let response = try await makeClient().send(request, variables: ["name": "张三"], timeout: 10)
        XCTAssertEqual(response.statusCode, 200)

        let sent = try XCTUnwrap(MockURLProtocol.requests.first)
        XCTAssertEqual(sent.httpMethod, "POST")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Custom"), "1")

        let body = try XCTUnwrap(MockURLProtocol.bodies.first ?? nil)
        XCTAssertEqual(String(data: body, encoding: .utf8), "{\"name\": \"张三\", \"age\": 3}")
    }

    func testExplicitContentTypeHeaderWinsOverBodyEncoder() async throws {
        MockURLProtocol.reset()
        let request = APIRequest(
            method: .post,
            url: "https://api.test/raw",
            headers: [KeyValueItem(key: "Content-Type", value: "application/vnd.api+json")],
            body: .rawJSON("{}")
        )
        _ = try await makeClient().send(request, timeout: 10)
        let sent = try XCTUnwrap(MockURLProtocol.requests.first)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Content-Type"), "application/vnd.api+json")
    }

    func testFormURLEncodedBodyIsSent() async throws {
        MockURLProtocol.reset()
        let request = APIRequest(
            method: .post,
            url: "https://api.test/form",
            body: .formUrlEncoded([
                KeyValueItem(key: "a", value: "1 2"),
                KeyValueItem(key: "b", value: "x&y")
            ])
        )
        _ = try await makeClient().send(request, timeout: 10)
        let sent = try XCTUnwrap(MockURLProtocol.requests.first)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded; charset=utf-8")
        let body = try XCTUnwrap(MockURLProtocol.bodies.first ?? nil)
        XCTAssertEqual(String(data: body, encoding: .utf8), "a=1%202&b=x%26y")
    }

    func testMultipartBodyIsSentWithBoundary() async throws {
        MockURLProtocol.reset()
        let request = APIRequest(
            method: .post,
            url: "https://api.test/upload",
            body: .multipart([
                .text(name: "field", value: "v"),
                .text(name: "second", value: "w")
            ])
        )
        _ = try await makeClient().send(request, timeout: 10)
        let sent = try XCTUnwrap(MockURLProtocol.requests.first)
        let contentType = try XCTUnwrap(sent.value(forHTTPHeaderField: "Content-Type"))
        XCTAssertTrue(contentType.hasPrefix("multipart/form-data; boundary="), "实际：\(contentType)")
        let boundary = String(contentType.dropFirst("multipart/form-data; boundary=".count))

        let body = try XCTUnwrap(MockURLProtocol.bodies.first ?? nil)
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.contains("--\(boundary)\r\n"))
        XCTAssertTrue(text.contains("Content-Disposition: form-data; name=\"field\"\r\n\r\nv\r\n"))
        XCTAssertTrue(text.hasSuffix("--\(boundary)--\r\n"))
    }

    func testNoBodyRequestHasNoContentType() async throws {
        MockURLProtocol.reset()
        let request = APIRequest(method: .delete, url: "https://api.test/users/1")
        _ = try await makeClient().send(request, timeout: 10)
        let sent = try XCTUnwrap(MockURLProtocol.requests.first)
        XCTAssertEqual(sent.httpMethod, "DELETE")
        XCTAssertNil(sent.value(forHTTPHeaderField: "Content-Type"))
        XCTAssertTrue((MockURLProtocol.bodies.first ?? nil) == nil, "DELETE 无请求体时不应带 body")
    }

    // MARK: - 错误

    func testInvalidURLThrows() async {
        MockURLProtocol.reset()
        let request = APIRequest(method: .get, url: "http://[::1/nope")
        do {
            _ = try await makeClient().send(request, timeout: 10)
            XCTFail("无效 URL 应抛错")
        } catch let error as HTTPClientError {
            guard case .invalidURL = error else {
                return XCTFail("应为 invalidURL，实际 \(error)")
            }
        } catch {
            XCTFail("应为 HTTPClientError，实际 \(error)")
        }
    }

    func testTransportErrorIsPropagated() async {
        MockURLProtocol.reset(stub: .init(error: URLError(.notConnectedToInternet)))
        let request = APIRequest(method: .get, url: "https://api.test/offline")
        do {
            _ = try await makeClient().send(request, timeout: 10)
            XCTFail("网络错误应抛出")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .notConnectedToInternet)
        } catch {
            XCTFail("应为 URLError，实际 \(error)")
        }
    }

    // MARK: - 取消

    func testCancellationStopsInFlightRequest() async throws {
        MockURLProtocol.reset(stub: .init(statusCode: 200, headers: [:], body: Data("late".utf8), delay: 3.0))
        let client = makeClient()
        let request = APIRequest(method: .get, url: "https://api.test/slow")

        let task = Task { try await client.send(request, timeout: 30) }
        try await Task.sleep(nanoseconds: 200_000_000)
        let startedCancelling = DispatchTime.now().uptimeNanoseconds
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("取消后不应正常返回响应")
        } catch {
            // CancellationError 或 URLError.cancelled 都可接受。
        }

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startedCancelling) / 1_000_000
        XCTAssertLessThan(elapsedMs, 2_000, "取消应立即生效（实际 \(elapsedMs) ms），不应等满 stub 的 3 秒")
    }

    func testCancelledTaskThrowsImmediatelyBeforeSending() async {
        MockURLProtocol.reset()
        let client = makeClient()
        let request = APIRequest(method: .get, url: "https://api.test/precancelled")

        let task = Task {
            try Task.checkCancellation()
            return try await client.send(request, timeout: 10)
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("已取消的任务不应发送请求")
        } catch {
            XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled)
        }
        XCTAssertTrue(MockURLProtocol.requests.isEmpty, "取消的请求不应该真的发出去")
    }

    // MARK: - buildURLRequest

    func testBuildURLRequestKeepsQueryAlreadyInURL() throws {
        let client = HTTPClient(configuration: .ephemeral)
        let request = APIRequest(
            method: .get,
            url: "https://api.test/x?existing=1",
            queryItems: [KeyValueItem(key: "added", value: "2")]
        )
        let urlRequest = try client.buildURLRequest(request, resolver: VariableResolver())
        let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(urlRequest.url), resolvingAgainstBaseURL: false))
        let query = components.queryItems ?? []
        XCTAssertEqual(query.count, 2)
        XCTAssertEqual(query.first(where: { $0.name == "existing" })?.value, "1")
        XCTAssertEqual(query.first(where: { $0.name == "added" })?.value, "2")
        XCTAssertEqual(urlRequest.timeoutInterval, 60)
    }

    // MARK: - send(RequestPreparation)

    func testSendPreparedRequestSendsResolvedFields() async throws {
        MockURLProtocol.reset(stub: .init(statusCode: 200, headers: ["Content-Type": "text/plain"], body: Data("ok".utf8)))
        let request = APIRequest(
            method: .post,
            url: "{{baseUrl}}/items",
            headers: [KeyValueItem(key: "X-Trace", value: "{{trace}}")],
            body: .rawText("hello {{name}}")
        )
        let environment = APIEnvironment(
            name: "E",
            variables: [
                KeyValueItem(key: "baseUrl", value: "https://api.test"),
                KeyValueItem(key: "trace", value: "t-1"),
                KeyValueItem(key: "name", value: "张三")
            ]
        )
        let preparation = try RequestPreparer.prepare(request, environment: environment)
        XCTAssertTrue(preparation.unresolved.isEmpty)

        let response = try await makeClient().send(preparation, timeout: 10)
        XCTAssertEqual(response.statusCode, 200)

        let sent = try XCTUnwrap(MockURLProtocol.requests.first)
        XCTAssertEqual(sent.httpMethod, "POST")
        XCTAssertEqual(sent.url?.absoluteString, "https://api.test/items")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Trace"), "t-1")
        let body = try XCTUnwrap(MockURLProtocol.bodies.first ?? nil)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "hello 张三")
    }
}
