import XCTest
@testable import TRequestCore

/// WebSocket Core 第一版：`RequestMode.websocket` / `RequestPreparer` 接线 / `WebSocketClient` +
/// `WebSocketSession`（基于 `URLSessionWebSocketTask`，本地 `WebSocketTestServer` 实测）。
final class WebSocketTests: XCTestCase {

    // MARK: - 辅助

    private func openSession(
        url: String,
        headers: [KeyValueItem] = [],
        queryItems: [KeyValueItem] = [],
        method: HTTPMethod = .get,
        body: RequestBody = .none,
        graphQL: GraphQLRequest? = nil,
        auth: APIAuthRef = .none,
        environment: APIEnvironment? = nil,
        inheritance: RequestInheritance? = nil,
        credentials: CredentialProviding? = nil,
        client: WebSocketClient = WebSocketClient(),
        timeout: TimeInterval = 5,
        cookieJar: CookieJar? = nil
    ) throws -> (session: WebSocketSession, collector: WebSocketEventCollector) {
        let request = APIRequest(
            name: "ws",
            method: method,
            url: url,
            queryItems: queryItems,
            headers: headers,
            body: body,
            auth: auth,
            requestMode: .websocket,
            graphQL: graphQL
        )
        let preparation = try RequestPreparer.prepare(
            request,
            environment: environment,
            inheritance: inheritance,
            credentials: credentials
        )
        let session = try client.connect(preparation: preparation, timeout: timeout, cookieJar: cookieJar)
        let collector = WebSocketEventCollector.collect(session.events)
        return (session, collector)
    }

    private func assertConnected(
        _ collector: WebSocketEventCollector,
        timeout: TimeInterval = 3,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let ok = await wsWaitUntil(timeout) { collector.events.contains { if case .connected = $0 { return true } else { return false } } }
        XCTAssertTrue(ok, "应收到 .connected 事件，实际 \(collector.events)", file: file, line: line)
    }

    /// 异步断言：等条件成立（最多 `timeout` 秒）。
    private func XCTAssertTrueEventually(
        _ timeout: TimeInterval = 3,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @escaping @Sendable () -> Bool
    ) async {
        let ok = await wsWaitUntil(timeout, condition)
        XCTAssertTrue(ok, "条件在 \(timeout) 秒内未成立", file: file, line: line)
    }

    private func hasConnectedEvent(_ collector: WebSocketEventCollector) -> Bool {
        collector.events.contains { if case .connected = $0 { return true } else { return false } }
    }

    private func failDescription(_ event: WebSocketEvent?) -> String {
        String(describing: event)
    }

    // MARK: - 模型 / 编码

    func testRequestModeWebSocketCodableAndDisplayName() throws {
        XCTAssertEqual(RequestMode(rawValue: "websocket"), .websocket)
        XCTAssertEqual(RequestMode(looseValue: "websocket"), .websocket)
        XCTAssertEqual(RequestMode(looseValue: "unknown-mode"), .http)
        XCTAssertEqual(RequestMode(looseValue: "sse"), .sse)
        XCTAssertEqual(RequestMode.websocket.displayName, "WebSocket")
        XCTAssertTrue(RequestMode.allCases.contains(.websocket))
        let encoded = try JSONCoding.encode(RequestMode.websocket)
        XCTAssertEqual(String(decoding: encoded, as: UTF8.self), "\"websocket\"")
        XCTAssertEqual(try JSONCoding.decode(RequestMode.self, from: encoded), .websocket)
    }

    func testWebSocketModeRoundtripEncoding() throws {
        let request = APIRequest(
            name: "聊天",
            method: .get,
            url: "wss://example.com/chat",
            requestMode: .websocket
        )
        let data = try JSONCoding.encode(request)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"requestMode\""), text)
        XCTAssertTrue(text.contains("\"websocket\""), text)
        let decoded = try JSONCoding.decode(APIRequest.self, from: data)
        XCTAssertEqual(decoded.requestMode, .websocket)
        XCTAssertEqual(decoded, request)
    }

    func testOldJSONWithoutRequestModeUnchangedAndWebsocketValueDecodes() throws {
        let oldJSON = """
        {
          "id" : "\(UUID().uuidString)",
          "name" : "旧请求",
          "method" : "GET",
          "url" : "https://example.com/old",
          "queryItems" : [],
          "headers" : [],
          "body" : { "type" : "none" },
          "auth" : { "type" : "none" }
        }
        """
        let old = try JSONCoding.decode(APIRequest.self, from: Data(oldJSON.utf8))
        XCTAssertEqual(old.requestMode, .http)
        let reencoded = String(decoding: try JSONCoding.encode(old), as: UTF8.self)
        XCTAssertFalse(reencoded.contains("requestMode"), "缺字段的旧请求重新编码也不多出 requestMode")

        let ws = """
        { "name": "ws", "method": "GET", "url": "ws://127.0.0.1:1/chat", "requestMode": "websocket" }
        """
        XCTAssertEqual(try JSONCoding.decode(APIRequest.self, from: Data(ws.utf8)).requestMode, .websocket)

        let unknown = """
        { "name": "未知", "method": "GET", "url": "https://example.com", "requestMode": "grpc" }
        """
        XCTAssertEqual(try JSONCoding.decode(APIRequest.self, from: Data(unknown.utf8)).requestMode, .http)
    }

    // MARK: - RequestPreparer 接线

    func testWebSocketPreparerAllowsWSAndWSSAndForcesGET() throws {
        for (url, scheme) in [("ws://127.0.0.1:8080/chat", "ws"), ("wss://api.test/ws?room=1", "wss")] {
            let request = APIRequest(
                name: "ws",
                method: .post,
                url: url,
                body: .rawJSON("{\"ignored\":true}"),
                requestMode: .websocket
            )
            let preparation = try RequestPreparer.prepare(request, environment: nil)
            XCTAssertEqual(preparation.url.scheme, scheme, url)
            XCTAssertEqual(preparation.method, .get, "WebSocket 握手固定 GET（\(url)）")
            XCTAssertNil(preparation.body, "WebSocket 模式忽略请求体")
            XCTAssertNil(preparation.bodyFile)
            XCTAssertNil(preparation.headerValue(for: "Content-Type"), "不补 Content-Type")
        }
    }

    func testWebSocketPreparerHTTPAndHTTPSMapToWSAndWSS() throws {
        let http = try RequestPreparer.prepare(
            APIRequest(url: "http://127.0.0.1:8080/chat?a=1", requestMode: .websocket),
            environment: nil
        )
        XCTAssertEqual(WebSocketClient.webSocketURL(from: http.url)?.absoluteString, "ws://127.0.0.1:8080/chat?a=1")
        let https = try RequestPreparer.prepare(
            APIRequest(url: "https://api.test/ws", requestMode: .websocket),
            environment: nil
        )
        XCTAssertEqual(WebSocketClient.webSocketURL(from: https.url)?.absoluteString, "wss://api.test/ws")
    }

    func testWebSocketPreparerSchemeFromEnvironmentVariable() throws {
        let environment = APIEnvironment(name: "E", variables: [
            KeyValueItem(key: "wsBase", value: "ws://127.0.0.1:9000")
        ])
        let preparation = try RequestPreparer.prepare(
            APIRequest(url: "{{wsBase}}/chat", requestMode: .websocket),
            environment: environment
        )
        XCTAssertEqual(preparation.url.absoluteString, "ws://127.0.0.1:9000/chat")
    }

    func testNonWebSocketModesStillRejectWSAndWSS() {
        for mode in [RequestMode.http, .sse] {
            for url in ["ws://127.0.0.1:8080/chat", "wss://api.test/ws"] {
                XCTAssertThrowsError(
                    try RequestPreparer.prepare(APIRequest(url: url, requestMode: mode), environment: nil),
                    "\(mode) / \(url)"
                ) { error in
                    guard case HTTPClientError.unsupportedScheme(let scheme) = error else {
                        return XCTFail("\(mode) / \(url)：应为 unsupportedScheme，实际 \(error)")
                    }
                    XCTAssertTrue(["ws", "wss"].contains(scheme), scheme)
                    XCTAssertTrue(error.localizedDescription.contains("只允许 http / https"), error.localizedDescription)
                }
            }
        }
    }

    func testWebSocketModeRejectsOtherSchemes() {
        for url in ["file:///etc/passwd", "ftp://h/x", "data:text/plain,hi"] {
            XCTAssertThrowsError(
                try RequestPreparer.prepare(APIRequest(url: url, requestMode: .websocket), environment: nil),
                url
            ) { error in
                guard case WebSocketPreparationError.unsupportedScheme = error else {
                    return XCTFail("\(url)：应为 WebSocketPreparationError.unsupportedScheme，实际 \(error)")
                }
                XCTAssertTrue(error.localizedDescription.contains("ws / wss"), error.localizedDescription)
            }
        }
    }

    func testWebSocketModeIgnoresBodyAndDoesNotDiagnoseBodyVars() throws {
        // 请求体 + GraphQL 里的占位符都不该被收集（请求体被忽略、不编码）。
        let request = APIRequest(
            name: "ws",
            method: .post,
            url: "ws://127.0.0.1:1/chat",
            headers: [KeyValueItem(key: "X-Keep", value: "1")],
            body: .rawJSON("{\"x\":\"{{bodyVar}}\"}"),
            requestMode: .websocket,
            graphQL: GraphQLRequest(query: "query { {{gqlVar}} }", variables: "{\"v\":\"{{gqlVar}}\"}", operationName: "")
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil)
        XCTAssertNil(preparation.body)
        XCTAssertNil(preparation.bodyFile)
        XCTAssertEqual(preparation.headerValue(for: "X-Keep"), "1")
        XCTAssertNil(preparation.headerValue(for: "Content-Type"))
        XCTAssertTrue(preparation.unresolved.variables.isEmpty, "\(preparation.unresolved.variables)")

        let missing = RequestPreparer.diagnose(request, environment: nil)
        XCTAssertTrue(missing.variables.isEmpty, "diagnose 也不扫 body / graphQL：\(missing.variables)")
    }

    func testWebSocketModeIgnoresMultipartExternalFiles() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-ws-tests-\(UUID().uuidString)", isDirectory: true)
        let project = base.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let outside = base.appendingPathComponent("outside.txt")
        try Data("hello".utf8).write(to: outside)

        let request = APIRequest(
            name: "ws",
            method: .get,
            url: "ws://127.0.0.1:1/chat",
            body: .multipart([
                .text(name: "a", value: "b"),
                .file(name: "f", path: outside.path, contentType: "text/plain")
            ]),
            requestMode: .websocket
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil, projectDirectory: project)
        XCTAssertNil(preparation.body)
        XCTAssertNil(preparation.bodyFile)
        XCTAssertTrue(preparation.externalFilePaths.isEmpty, "忽略请求体 → 不列外部文件：\(preparation.externalFilePaths)")
    }

    func testWebSocketModeResolvesVariablesHeadersAuthCredentialsAndInheritance() throws {
        let environment = APIEnvironment(name: "E", variables: [
            KeyValueItem(key: "host", value: "127.0.0.1:9200"),
            KeyValueItem(key: "colVar", value: "c1")
        ])
        let table = CredentialTable([
            StoredCredential(id: "cred-1", name: "sso", kind: .bearer, secret: .bearer(token: "vault-token"))
        ])
        let header = KeyValueItem(key: "X-Vault", value: "{{cred:cred-1}}")
        var request = APIRequest(
            name: "ws",
            method: .get,
            url: "ws://{{host}}/chat",
            headers: [header, KeyValueItem(key: "X-Bad", value: "a\r\nb")],
            auth: .credentialRef("cred-1"),
            requestMode: .websocket
        )
        let collection = CollectionGroup(
            name: "集合",
            items: [.request(request)],
            variables: [],
            headers: [KeyValueItem(key: "X-Col", value: "{{colVar}}")],
            auth: nil
        )
        let inheritance = try XCTUnwrap(collection.inheritance(forRequestID: request.id))
        request = APIRequest(
            id: request.id,
            name: "ws",
            method: .get,
            url: "ws://{{host}}/chat",
            headers: [header, KeyValueItem(key: "X-Bad", value: "a\r\nb")],
            auth: .credentialRef("cred-1"),
            requestMode: .websocket
        )

        let preparation = try RequestPreparer.prepare(
            request,
            environment: environment,
            inheritance: inheritance,
            credentials: table
        )
        XCTAssertEqual(preparation.url.absoluteString, "ws://127.0.0.1:9200/chat")
        XCTAssertEqual(preparation.headerValue(for: "Authorization"), "Bearer vault-token")
        XCTAssertEqual(preparation.headerValue(for: "X-Vault"), "vault-token")
        XCTAssertEqual(preparation.headerValue(for: "X-Col"), "c1")
        XCTAssertNil(preparation.headerValue(for: "X-Bad"), "非法头被跳过")
        XCTAssertTrue(preparation.warnings.contains { $0.contains("X-Bad") }, "\(preparation.warnings)")
    }

    func testWebSocketDiagnoseSkipsBodyButScansURLAndHeaders() {
        let request = APIRequest(
            name: "ws",
            method: .get,
            url: "ws://{{missingHost}}/chat",
            headers: [KeyValueItem(key: "X-Token", value: "{{missingHeader}}")],
            body: .rawJSON("{\"x\":\"{{bodyOnly}}\"}"),
            requestMode: .websocket
        )
        let missing = RequestPreparer.diagnose(request, environment: nil)
        XCTAssertEqual(Set(missing.variables), ["missingHost", "missingHeader"])
        XCTAssertFalse(missing.variables.contains("bodyOnly"))
    }

    // MARK: - 客户端：连接 / 握手

    func testConnectSucceedsEmitsConnectedAndRecordsHandshake() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat?room=1")
        await assertConnected(collector)
        if case .connected(let protocolName)? = collector.events.first {
            XCTAssertNil(protocolName, "没协商子协议时为 nil")
        } else {
            XCTFail("第一个事件应为 .connected，实际 \(failDescription(collector.events.first))")
        }
        XCTAssertEqual(session.handshakeStatusCode, 101)
        XCTAssertTrue(session.isConnected)
        XCTAssertNil(session.negotiatedProtocolName)
        XCTAssertEqual(session.handshakeHeaders["Upgrade"]?.lowercased(), "websocket")

        XCTAssertTrue(server.waitUntil { !server.recordedHandshakes.isEmpty })
        let handshake = try XCTUnwrap(server.recordedHandshakes.first)
        XCTAssertEqual(handshake.method, "GET")
        XCTAssertEqual(handshake.target, "/chat?room=1")
        XCTAssertEqual(handshake.headers["upgrade"]?.lowercased(), "websocket")
        XCTAssertNotNil(handshake.headers["sec-websocket-key"])
        XCTAssertFalse(server.receivedTexts.contains { !$0.isEmpty })

        session.close()
        await XCTAssertTrueEventually(3) { collector.isFinished }
    }

    func testNegotiatedSubprotocolReported() async throws {
        let server = try WebSocketTestServer(handshake: WebSocketTestServer.Handshake(
            extraHeaders: ["Sec-WebSocket-Protocol": "chat"]
        ))
        defer { server.stop() }
        let (session, collector) = try openSession(
            url: "\(server.baseURL)/chat",
            headers: [KeyValueItem(key: "Sec-WebSocket-Protocol", value: "chat")]
        )
        await XCTAssertTrueEventually(3) {
            collector.events.contains(.connected(protocolName: "chat"))
        }
        if case .connected(let protocolName)? = collector.events.first {
            XCTAssertEqual(protocolName, "chat")
        } else {
            XCTFail("第一个事件应为 .connected(chat)，实际 \(failDescription(collector.events.first))")
        }
        XCTAssertEqual(session.negotiatedProtocolName, "chat")
        session.cancel()
    }

    func testConnectUsingHTTPURLMapsToWSAndHandshakes() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.httpBaseURL)/chat")
        await assertConnected(collector)
        XCTAssertEqual(server.recordedHandshakes.first?.target, "/chat")
        XCTAssertTrue(session.isConnected)
        session.cancel()
    }

    func testConnectThrowsOnUnsupportedScheme() {
        let preparation = RequestPreparation(method: .get, url: URL(string: "ftp://example.com/x")!)
        let client = WebSocketClient()
        XCTAssertThrowsError(try client.connect(preparation: preparation)) { error in
            XCTAssertEqual(error as? WebSocketPreparationError, .unsupportedScheme("ftp"))
        }
    }

    func testWebSocketURLMappingHelper() {
        XCTAssertEqual(
            WebSocketClient.webSocketURL(from: URL(string: "http://127.0.0.1:8080/chat?a=1")!)?.absoluteString,
            "ws://127.0.0.1:8080/chat?a=1"
        )
        XCTAssertEqual(
            WebSocketClient.webSocketURL(from: URL(string: "https://api.test/ws")!)?.absoluteString,
            "wss://api.test/ws"
        )
        XCTAssertEqual(
            WebSocketClient.webSocketURL(from: URL(string: "ws://h/x")!)?.absoluteString,
            "ws://h/x"
        )
        XCTAssertEqual(
            WebSocketClient.webSocketURL(from: URL(string: "wss://h/x")!)?.absoluteString,
            "wss://h/x"
        )
        XCTAssertNil(WebSocketClient.webSocketURL(from: URL(string: "ftp://h/x")!))
    }

    // MARK: - 客户端：收发

    func testReceivesTextMessagesInOrder() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat")
        await assertConnected(collector)
        server.sendText("one")
        server.sendText("two")
        server.sendText("你好 🌍")
        await XCTAssertTrueEventually(3) { collector.texts.count >= 3 }
        XCTAssertEqual(collector.texts, ["one", "two", "你好 🌍"])
        XCTAssertEqual(collector.events.first, .connected(protocolName: nil), "connected 一定在第一条消息之前")
        session.close()
        await XCTAssertTrueEventually(3) { collector.isFinished }
    }

    func testConnectedArrivesBeforeMessagesSentImmediatelyAfterUpgrade() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat")
        XCTAssertTrue(server.waitForHandshakeCompleted())
        server.sendText("first")
        server.sendText("second")
        await XCTAssertTrueEventually(3) { collector.texts.count >= 2 }
        XCTAssertEqual(collector.events.first, .connected(protocolName: nil))
        XCTAssertEqual(Array(collector.events.dropFirst().prefix(2)), [.text("first"), .text("second")])
        session.close()
        await XCTAssertTrueEventually(3) { collector.isFinished }
    }

    func testReceivesBinaryWithSizeAndLimitedPreview() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let client = WebSocketClient(limits: WebSocketLimits(binaryPreviewBytes: 16))
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat", client: client)
        await assertConnected(collector)
        let payload = Data((0..<1000).map { UInt8($0 % 251) })
        server.sendBinary(payload)
        await XCTAssertTrueEventually(3) {
            collector.events.contains { if case .binary = $0 { return true } else { return false } }
        }
        let binaryEvents = collector.events.compactMap { event -> (Int, Data)? in
            if case .binary(let byteCount, let preview) = event { return (byteCount, preview) }
            return nil
        }
        XCTAssertEqual(binaryEvents.count, 1)
        XCTAssertEqual(binaryEvents.first?.0, 1000)
        XCTAssertEqual(binaryEvents.first?.1, Data(payload.prefix(16)), "只留前 16 字节预览")
        XCTAssertEqual(session.deliveredMessageCount, 1)
        session.close()
        await XCTAssertTrueEventually(3) { collector.isFinished }
    }

    func testSendsTextAndServerReceivesIt() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat")
        await assertConnected(collector)
        try await session.send(text: "hello 世界")
        let longText = String(repeating: "x", count: 300)
        try await session.send(text: longText)
        await XCTAssertTrueEventually(3) { server.receivedTexts.count >= 2 }
        XCTAssertEqual(server.receivedTexts, ["hello 世界", longText])
        session.close()
        await XCTAssertTrueEventually(3) { collector.isFinished }
    }

    func testSendsBinaryAndServerReceivesIt() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat")
        await assertConnected(collector)
        let payload = Data([0x00, 0x01, 0xFE, 0xFF]) + Data(repeating: 0xAB, count: 300)
        try await session.send(binary: payload)
        await XCTAssertTrueEventually(3) { server.receivedBinaries == [payload] }
        session.close()
        await XCTAssertTrueEventually(3) { collector.isFinished }
    }

    func testTextAtSendLimitIsAccepted() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat")
        await assertConnected(collector)
        let limit = WebSocketLimits.default.maxOutgoingTextBytes
        try await session.send(text: String(repeating: "c", count: limit))
        await XCTAssertTrueEventually(5) { server.receivedTexts.first?.utf8.count == limit }
        session.close()
        await XCTAssertTrueEventually(3) { collector.isFinished }
    }

    func testSendOversizedTextThrowsAndIsNotSent() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat")
        await assertConnected(collector)
        let big = String(repeating: "b", count: 262_145)
        do {
            try await session.send(text: big)
            XCTFail("超过 256 KB 应抛错")
        } catch let error as WebSocketClientError {
            XCTAssertEqual(error, .outgoingMessageTooLarge(kind: .text, byteCount: 262_145, limit: 262_144))
            XCTAssertTrue(error.localizedDescription.contains("未发送"), error.localizedDescription)
        } catch {
            XCTFail("错误类型不对：\(error)")
        }
        try await session.send(text: "ok")
        await XCTAssertTrueEventually(3) { server.receivedTexts == ["ok"] }
        XCTAssertEqual(server.receivedTexts, ["ok"], "超大文本没发出去")
        session.close()
        await XCTAssertTrueEventually(3) { collector.isFinished }
    }

    func testSendOversizedBinaryThrowsAndIsNotSent() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat")
        await assertConnected(collector)
        let big = Data(repeating: 0x7F, count: 262_145)
        do {
            try await session.send(binary: big)
            XCTFail("超过 256 KB 应抛错")
        } catch let error as WebSocketClientError {
            XCTAssertEqual(error, .outgoingMessageTooLarge(kind: .binary, byteCount: 262_145, limit: 262_144))
        } catch {
            XCTFail("错误类型不对：\(error)")
        }
        let small = Data([1, 2, 3])
        try await session.send(binary: small)
        await XCTAssertTrueEventually(3) { server.receivedBinaries == [small] }
        XCTAssertEqual(server.receivedBinaries, [small])
        session.close()
        await XCTAssertTrueEventually(3) { collector.isFinished }
    }

    // MARK: - ping / pong

    func testPingYieldsPongAndServerReceivesPing() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat")
        await assertConnected(collector)
        try await session.ping(timeout: 2)
        await XCTAssertTrueEventually(3) { collector.events.contains(.pong) }
        await XCTAssertTrueEventually(3) { server.receivedPings.count == 1 }
        session.close()
        await XCTAssertTrueEventually(3) { collector.isFinished }
    }

    func testPingTimesOutWithoutPong() async throws {
        let server = try WebSocketTestServer(autoPong: false)
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat")
        await assertConnected(collector)
        do {
            try await session.ping(timeout: 0.3)
            XCTFail("没有 pong 应超时")
        } catch let error as WebSocketClientError {
            XCTAssertEqual(error, .pingTimeout(seconds: 0.3))
        } catch {
            XCTFail("错误类型不对：\(error)")
        }
        XCTAssertFalse(collector.events.contains(.pong))
        session.close()
        await XCTAssertTrueEventually(3) { collector.isFinished }
    }

    // MARK: - 关闭

    func testServerCloseEmitsClosedWithCodeReasonAndCleanFlag() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat")
        await assertConnected(collector)
        server.sendClose(code: 1001, reason: "bye bye")
        await XCTAssertTrueEventually(3) { collector.isFinished }
        if case .closed(let info)? = collector.last {
            XCTAssertEqual(info.code, .goingAway)
            XCTAssertEqual(info.code.rawValue, 1001)
            XCTAssertEqual(info.reason, "bye bye")
            XCTAssertTrue(info.wasClean)
        } else {
            XCTFail("最后一个事件应为 .closed，实际 \(failDescription(collector.last))")
        }
        XCTAssertFalse(session.isConnected)
    }

    func testClientCloseEmitsClosedAndServerSeesDisconnect() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat")
        await assertConnected(collector)
        session.close(code: .normalClosure, reason: "done")
        await XCTAssertTrueEventually(3) { collector.isFinished }
        if case .closed(let info)? = collector.last {
            XCTAssertEqual(info.code, .normalClosure)
            XCTAssertEqual(info.code.rawValue, 1000)
            XCTAssertEqual(info.reason, "done")
            XCTAssertTrue(info.wasClean)
        } else {
            XCTFail("最后一个事件应为 .closed，实际 \(failDescription(collector.last))")
        }
        await XCTAssertTrueEventually(3) { server.isClientDisconnected }
        // 实测（macOS 27 / Foundation）：URLSessionWebSocketTask.cancel(with:reason:) 本地回调 didClose(code, reason)
        // 并关掉 TCP，但服务器侧只看到 EOF、收不到 close 帧。
        XCTAssertTrue(server.receivedCloses.isEmpty, "实测 Foundation 的 cancel(with:) 不发 close 帧：\(server.receivedCloses)")
    }

    func testCancelEndsStreamWithoutTerminalEventAndDisconnects() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat")
        await assertConnected(collector)
        session.cancel()
        await XCTAssertTrueEventually(3) { collector.isFinished }
        XCTAssertEqual(collector.events, [.connected(protocolName: nil)], "cancel 不追加 .closed / .failed")
        await XCTAssertTrueEventually(3) { server.isClientDisconnected }
        do {
            try await session.send(text: "after cancel")
            XCTFail("取消后发送应抛 closed")
        } catch let error as WebSocketClientError {
            XCTAssertEqual(error, .closed)
        }
    }

    func testAbruptServerDisconnectEmitsFailed() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat")
        await assertConnected(collector)
        server.closeConnection()
        await XCTAssertTrueEventually(3) { collector.isFinished }
        if case .failed(let failure)? = collector.last {
            XCTAssertEqual(failure.kind, .transport)
            XCTAssertNil(failure.statusCode)
            XCTAssertFalse(failure.isTimeout)
            XCTAssertTrue(failure.message.contains("断开"), failure.message)
        } else {
            XCTFail("最后一个事件应为 .failed，实际 \(failDescription(collector.last))")
        }
        XCTAssertFalse(session.isConnected)
        session.cancel()
    }

    // MARK: - 失败路径

    func testHandshake401FailsWithStatus() async throws {
        let server = try WebSocketTestServer(handshake: .reject(401))
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat")
        await XCTAssertTrueEventually(3) { collector.isFinished }
        XCTAssertEqual(collector.events.count, 1, "\(collector.events)")
        XCTAssertFalse(hasConnectedEvent(collector))
        if case .failed(let failure)? = collector.last {
            XCTAssertEqual(failure.kind, .handshakeStatus(401))
            XCTAssertEqual(failure.statusCode, 401)
            XCTAssertFalse(failure.isTimeout)
            XCTAssertTrue(failure.message.contains("401"), failure.message)
        } else {
            XCTFail("最后一个事件应为 .failed，实际 \(failDescription(collector.last))")
        }
        XCTAssertEqual(session.handshakeStatusCode, 401)
        XCTAssertNil(session.negotiatedProtocolName)
        session.cancel()
    }

    func testHandshake403And500FailWithStatus() async throws {
        for status in [403, 500] {
            let server = try WebSocketTestServer(handshake: .reject(status))
            defer { server.stop() }
            let (session, collector) = try openSession(url: "\(server.baseURL)/chat")
            let finished = await wsWaitUntil(3) { collector.isFinished }
            XCTAssertTrue(finished, "\(status)")
            if case .failed(let failure)? = collector.last {
                XCTAssertEqual(failure.kind, .handshakeStatus(status), "\(status)")
                XCTAssertEqual(failure.statusCode, status, "\(status)")
                XCTAssertTrue(failure.message.contains("\(status)"), failure.message)
            } else {
                XCTFail("\(status)：最后一个事件应为 .failed，实际 \(failDescription(collector.last))")
            }
            session.cancel()
        }
    }

    func testConnectionRefusedEmitsFailed() async throws {
        let server = try WebSocketTestServer()
        let url = "\(server.baseURL)/chat"
        server.stop()
        usleep(150_000)
        let (session, collector) = try openSession(url: url)
        await XCTAssertTrueEventually(4) { collector.isFinished }
        XCTAssertFalse(hasConnectedEvent(collector))
        if case .failed(let failure)? = collector.last {
            XCTAssertEqual(failure.kind, .transport)
            XCTAssertNil(failure.statusCode)
            XCTAssertFalse(failure.isTimeout)
            XCTAssertFalse(failure.message.isEmpty)
        } else {
            XCTFail("最后一个事件应为 .failed，实际 \(failDescription(collector.last))")
        }
        session.cancel()
    }

    func testConnectTimeoutFailsWithTimeout() async throws {
        let server = try WebSocketTestServer(handshake: .silent)
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat", timeout: 0.4)
        await XCTAssertTrueEventually(4) { collector.isFinished }
        XCTAssertEqual(collector.events.count, 1, "\(collector.events)")
        if case .failed(let failure)? = collector.last {
            XCTAssertEqual(failure.kind, .timeout)
            XCTAssertTrue(failure.isTimeout)
            XCTAssertNil(failure.statusCode)
            XCTAssertTrue(failure.message.contains("连接超时"), failure.message)
        } else {
            XCTFail("最后一个事件应为 .failed(timeout)，实际 \(failDescription(collector.last))")
        }
        session.cancel()
    }

    // MARK: - 接收上限 / 丢弃计数

    /// Core 自己的上限（调小到 1024 字节）：超限消息 Foundation 照常交来、Core 丢弃并计数，连接不断。
    func testOversizedIncomingTextDroppedAndCounted() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let client = WebSocketClient(limits: WebSocketLimits(maxIncomingMessageBytes: 1024))
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat", client: client)
        await assertConnected(collector)
        server.sendText(String(repeating: "a", count: 1025))
        server.sendText("small")
        await XCTAssertTrueEventually(3) { collector.texts == ["small"] }
        XCTAssertEqual(session.droppedMessageCount, 1)
        XCTAssertEqual(session.deliveredMessageCount, 1)
        XCTAssertTrue(session.isConnected, "Core 上限丢弃不断连接")
        session.close()
        await XCTAssertTrueEventually(3) { collector.isFinished }
    }

    func testOversizedIncomingBinaryDroppedAndCounted() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let client = WebSocketClient(limits: WebSocketLimits(maxIncomingMessageBytes: 1024, binaryPreviewBytes: 16))
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat", client: client)
        await assertConnected(collector)
        server.sendBinary(Data(repeating: 0x42, count: 1025))
        let small = Data([1, 2, 3])
        server.sendBinary(small)
        await XCTAssertTrueEventually(3) { collector.events.contains(.binary(byteCount: 3, preview: small)) }
        XCTAssertEqual(session.droppedMessageCount, 1)
        XCTAssertEqual(session.deliveredMessageCount, 1)
        let binaries = collector.events.compactMap { event -> Int? in
            if case .binary(let byteCount, _) = event { return byteCount }
            return nil
        }
        XCTAssertEqual(binaries, [3], "超上限的二进制被丢弃")
        session.close()
        await XCTAssertTrueEventually(3) { collector.isFinished }
    }

    /// 实测：Foundation `URLSessionWebSocketTask` 自己拒绝 > 1 MB 的入站消息（`NSPOSIXErrorDomain 40 "Message too long"`），
    /// 连接随之断开——Core 记为丢弃（`droppedMessageCount`）并产出 `.failed(.messageTooLarge)`。
    func testIncomingTextOverFoundationOneMBLimitFailsWithMessageTooLarge() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat")
        await assertConnected(collector)
        server.sendText(String(repeating: "a", count: 1_048_577))
        await XCTAssertTrueEventually(5) { collector.isFinished }
        if case .failed(let failure)? = collector.last {
            XCTAssertEqual(failure.kind, .messageTooLarge)
            XCTAssertNil(failure.statusCode)
            XCTAssertTrue(failure.message.contains("上限"), failure.message)
        } else {
            XCTFail("最后一个事件应为 .failed(.messageTooLarge)，实际 \(failDescription(collector.last))")
        }
        XCTAssertEqual(session.droppedMessageCount, 1)
        XCTAssertEqual(session.deliveredMessageCount, 0)
    }

    func testIncomingBinaryOverFoundationOneMBLimitFailsWithMessageTooLarge() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat")
        await assertConnected(collector)
        server.sendBinary(Data(repeating: 0x42, count: 1_048_601))
        await XCTAssertTrueEventually(5) { collector.isFinished }
        if case .failed(let failure)? = collector.last {
            XCTAssertEqual(failure.kind, .messageTooLarge)
            XCTAssertTrue(failure.message.contains("上限"), failure.message)
        } else {
            XCTFail("最后一个事件应为 .failed(.messageTooLarge)，实际 \(failDescription(collector.last))")
        }
        XCTAssertEqual(session.droppedMessageCount, 1)
        XCTAssertEqual(session.deliveredMessageCount, 0)
    }

    /// 正好 1 MB（1,048,576 字节）的消息 Foundation 会收下，Core 默认上限也是 1 MB → 正常交付。
    func testIncomingMessageExactlyOneMBAccepted() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let (session, collector) = try openSession(url: "\(server.baseURL)/chat")
        await assertConnected(collector)
        let payload = Data(repeating: 0x43, count: 1_048_576)
        server.sendBinary(payload)
        await XCTAssertTrueEventually(5) {
            collector.events.contains { if case .binary(let byteCount, _) = $0 { return byteCount == 1_048_576 } else { return false } }
        }
        XCTAssertEqual(session.droppedMessageCount, 0)
        XCTAssertEqual(session.deliveredMessageCount, 1)
        session.close()
        await XCTAssertTrueEventually(3) { collector.isFinished }
    }

    func testQueuedEventBufferIsBoundedAndCountsOverflow() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let client = WebSocketClient(limits: WebSocketLimits(queuedEventLimit: 3))
        let request = APIRequest(name: "ws", method: .get, url: "\(server.baseURL)/chat", requestMode: .websocket)
        let preparation = try RequestPreparer.prepare(request, environment: nil)
        let session = try client.connect(preparation: preparation, timeout: 5)
        // 先不消费事件流：连上后让服务器发 10 条，Core 只留最近 3 条。
        XCTAssertTrue(server.waitForHandshakeCompleted())
        await XCTAssertTrueEventually(3) { session.isConnected }
        for index in 0..<10 {
            server.sendText("m\(index)")
        }
        await XCTAssertTrueEventually(5) { session.deliveredMessageCount == 10 }
        let collector = WebSocketEventCollector.collect(session.events)
        await XCTAssertTrueEventually(3) { collector.texts.count >= 1 }
        XCTAssertGreaterThanOrEqual(session.bufferOverflowDropCount, 7)
        XCTAssertFalse(collector.texts.contains("m0"), "最旧的被挤掉")
        XCTAssertTrue(collector.texts.contains("m9"), "最新的保留：\(collector.texts)")
        XCTAssertLessThanOrEqual(collector.texts.count, 3)
        session.cancel()
        await XCTAssertTrueEventually(3) { collector.isFinished }
    }

    // MARK: - 握手头 / 凭证 / Cookie

    func testAuthCustomHeadersAndCookiesReachServerHandshake() async throws {
        let server = try WebSocketTestServer(handshake: WebSocketTestServer.Handshake(
            extraHeaders: ["Set-Cookie": "fresh=1; Path=/"]
        ))
        defer { server.stop() }
        let jar = CookieJar()
        let jarURL = URL(string: "\(server.httpBaseURL)/")!
        jar.store(setCookieHeaders: ["sid=xyz; Path=/"], for: jarURL)
        let environment = APIEnvironment(name: "E", variables: [
            KeyValueItem(key: "token", value: "abc123")
        ])
        let (session, collector) = try openSession(
            url: "\(server.baseURL)/chat",
            headers: [
                KeyValueItem(key: "Authorization", value: "Bearer {{token}}"),
                KeyValueItem(key: "X-Custom", value: "yes")
            ],
            environment: environment,
            cookieJar: jar
        )
        await assertConnected(collector)
        let headers = server.handshakeHeaders
        XCTAssertEqual(headers["authorization"], "Bearer abc123")
        XCTAssertEqual(headers["x-custom"], "yes")
        XCTAssertEqual(headers["cookie"], "sid=xyz", "Cookie 在握手头带上")
        // 101 响应里的 Set-Cookie 存进 jar。
        XCTAssertEqual(jar.count, 2)
        let header = jar.cookieHeader(for: URL(string: "\(server.httpBaseURL)/chat")!)
        XCTAssertTrue(header?.contains("fresh=1") == true, "\(header ?? "nil")")
        session.close()
        await XCTAssertTrueEventually(3) { collector.isFinished }
    }

    func testManualCookieHeaderWinsOverJar() async throws {
        let server = try WebSocketTestServer()
        defer { server.stop() }
        let jar = CookieJar()
        jar.store(setCookieHeaders: ["sid=xyz; Path=/"], for: URL(string: "\(server.httpBaseURL)/")!)
        let (session, collector) = try openSession(
            url: "\(server.baseURL)/chat",
            headers: [KeyValueItem(key: "Cookie", value: "manual=1")],
            cookieJar: jar
        )
        await assertConnected(collector)
        XCTAssertEqual(server.handshakeHeaders["cookie"], "manual=1", "手写 Cookie 头优先")
        session.close()
        await XCTAssertTrueEventually(3) { collector.isFinished }
    }

    // MARK: - Runner 跳过

    func testRunnerSkipsWebSocketRequests() async throws {
        let request = APIRequest(
            name: "ws",
            method: .get,
            url: "ws://127.0.0.1:1/chat",
            requestMode: .websocket
        )
        let report = await Runner.execute(requests: [RunnerRequest(request)])
        XCTAssertEqual(report.items.map(\.status), [.skipped])
        XCTAssertEqual(report.items.first?.skipReason, Runner.webSocketSkipReason)
        XCTAssertNil(report.items.first?.statusCode)
        XCTAssertEqual(report.stats.skipped, 1)
    }
}
