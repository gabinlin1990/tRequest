import XCTest
@testable import TRequestCore

/// `SSEClient`：真实本地 socket（`SSETestServer`）验证分块慢发、跨 chunk 事件、非 2xx、取消、超时。
final class SSEClientTests: XCTestCase {

    private func preparation(
        url: String,
        method: HTTPMethod = .get,
        headers: [HeaderField] = [],
        body: RequestBody = .none
    ) throws -> RequestPreparation {
        let request = APIRequest(
            name: "sse",
            method: method,
            url: url,
            headers: headers.map { KeyValueItem(key: $0.name, value: $0.value) },
            body: body
        )
        return try RequestPreparer.prepare(request, variables: [:])
    }

    /// 消费整个流，返回所有元素（出错时把错误抛出来）。
    private func collect(_ stream: AsyncThrowingStream<SSEStreamEvent, Error>) async throws -> [SSEStreamEvent] {
        var result: [SSEStreamEvent] = []
        for try await element in stream {
            result.append(element)
        }
        return result
    }

    private func waitUntil(timeout: TimeInterval = 3, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    // MARK: - 正常事件流

    func testReceivesThreeEventsWithFieldsAndOpenInfo() async throws {
        let script = SSETestServer.Script.text([
            "id: 1\nevent: greeting\ndata: hello\n\n",
            "data: 你好\n\n",
            "retry: 2000\nevent: end\ndata: bye\nid: last\n\n"
        ])
        let server = try SSETestServer(script: script)
        server.start()
        defer { server.stop() }

        let client = SSEClient()
        let elements = try await collect(client.stream(try preparation(url: server.baseURL + "/events"), timeout: 10))

        // 第一个元素是 .opened（2xx 响应头）
        guard case .opened(let info) = try XCTUnwrap(elements.first) else {
            return XCTFail("第一个元素应是 .opened，实际：\(elements)")
        }
        XCTAssertEqual(info.statusCode, 200)
        XCTAssertEqual(info.headerValue(for: "Content-Type"), "text/event-stream")
        XCTAssertEqual(info.finalURL?.absoluteString, server.baseURL + "/events")

        let events = elements.compactMap { element -> SSEEvent? in
            if case .event(let event) = element { return event }
            return nil
        }
        XCTAssertEqual(events.map(\.data), ["hello", "你好", "bye"])
        XCTAssertEqual(events.map(\.event), ["greeting", "message", "end"])
        XCTAssertEqual(events.map(\.id), ["1", "1", "last"], "last event ID 保留到被新的 id 覆盖")
        XCTAssertEqual(events[2].retryMilliseconds, 2000)
        XCTAssertNil(events[0].retryMilliseconds)

        // 请求头：默认补了 Accept: text/event-stream
        let sent = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(sent.method, "GET")
        XCTAssertEqual(sent.path, "/events")
        XCTAssertEqual(sent.headers["accept"], "text/event-stream")
    }

    func testSlowChunksArriveIncrementallyInOrder() async throws {
        let script = SSETestServer.Script(
            chunks: [
                Data("event: a\ndata: chunk-1\n\n".utf8),
                Data("event: b\ndata: chunk-2-".utf8) + Data("中文\n\n".utf8),
                Data("event: c\ndata: chunk-3\n\n".utf8)
            ],
            chunkDelays: [0, 0.12, 0.12]
        )
        let server = try SSETestServer(script: script)
        server.start()
        defer { server.stop() }

        let client = SSEClient()
        let started = Date()
        let elements = try await collect(client.stream(try preparation(url: server.baseURL + "/slow"), timeout: 10))
        let elapsed = Date().timeIntervalSince(started)

        let events = elements.compactMap { element -> SSEEvent? in
            if case .event(let event) = element { return event }
            return nil
        }
        XCTAssertEqual(events.map(\.event), ["a", "b", "c"])
        XCTAssertEqual(events.map(\.data), ["chunk-1", "chunk-2-中文", "chunk-3"])
        XCTAssertGreaterThanOrEqual(elapsed, 0.2, "分块按节奏到达（两段 0.12s 延迟）")
    }

    func testExplicitAcceptHeaderIsPreserved() async throws {
        let server = try SSETestServer(script: .text(["data: x\n\n"]))
        server.start()
        defer { server.stop() }

        let prep = try preparation(
            url: server.baseURL + "/events",
            headers: [HeaderField(name: "accept", value: "application/x-custom-sse")]
        )
        let client = SSEClient()
        _ = try await collect(client.stream(prep, timeout: 10))
        let sent = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(sent.headers["accept"], "application/x-custom-sse", "用户手写的 Accept 不覆盖")
    }

    func testAddingDefaultAcceptPureFunction() throws {
        let base = try preparation(url: "https://example.com/events")
        let added = SSEClient.addingDefaultAccept(to: base)
        XCTAssertEqual(added.headerValue(for: "Accept"), "text/event-stream")
        XCTAssertEqual(added.headers.filter { $0.name.caseInsensitiveCompare("Accept") == .orderedSame }.count, 1)

        let explicit = try preparation(
            url: "https://example.com/events",
            headers: [HeaderField(name: "Accept", value: "text/event-stream, application/json")]
        )
        let kept = SSEClient.addingDefaultAccept(to: explicit)
        XCTAssertEqual(kept.headerValue(for: "Accept"), "text/event-stream, application/json")
        XCTAssertEqual(kept.headers.filter { $0.name.caseInsensitiveCompare("Accept") == .orderedSame }.count, 1)

        let empty = try preparation(url: "https://example.com/events", headers: [HeaderField(name: "Accept", value: "  ")])
        let replaced = SSEClient.addingDefaultAccept(to: empty)
        XCTAssertEqual(replaced.headerValue(for: "Accept"), "text/event-stream")
    }

    func testPostMethodAndBodyAreSentFromPreparation() async throws {
        let server = try SSETestServer(script: .text(["data: ok\n\n"]))
        server.start()
        defer { server.stop() }

        let prep = try preparation(
            url: server.baseURL + "/events",
            method: .post,
            headers: [HeaderField(name: "Content-Type", value: "application/json")],
            body: .raw(text: "{\"query\":\"subscribe\"}", contentType: "application/json")
        )
        let client = SSEClient()
        _ = try await collect(client.stream(prep, timeout: 10))
        let sent = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(sent.method, "POST")
        XCTAssertEqual(String(decoding: sent.body, as: UTF8.self), "{\"query\":\"subscribe\"}")
    }

    // MARK: - 非 2xx

    func testNon2xxThrowsUnexpectedStatusWithBodyPreview() async throws {
        let script = SSETestServer.Script(
            status: 503,
            headers: ["Content-Type": "application/json"],
            chunks: [Data("{\"error\":\"service   down\"}".utf8)]
        )
        let server = try SSETestServer(script: script)
        server.start()
        defer { server.stop() }

        let client = SSEClient()
        var sawOpened = false
        do {
            for try await element in client.stream(try preparation(url: server.baseURL + "/events"), timeout: 10) {
                if case .opened = element { sawOpened = true }
            }
            XCTFail("非 2xx 应抛错")
        } catch let error as SSEClientError {
            guard case .unexpectedStatus(let statusCode, let contentType, let bodyPreview) = error else {
                return XCTFail("错误类型不对：\(error)")
            }
            XCTAssertEqual(statusCode, 503)
            XCTAssertEqual(contentType, "application/json")
            XCTAssertTrue(bodyPreview.contains("service down"), "错误体预览压掉多余空白：\(bodyPreview)")
            XCTAssertTrue(error.description.contains("503"), error.description)
        }
        XCTAssertFalse(sawOpened, "非 2xx 不产 .opened")
    }

    func testNon2xxLargeBodyPreviewTruncatedAndConnectionClosed() async throws {
        let big = String(repeating: "E", count: 20_000)
        let script = SSETestServer.Script(
            status: 500,
            headers: ["Content-Type": "text/plain"],
            chunks: [Data(big.utf8)]
        )
        let server = try SSETestServer(script: script)
        server.start()
        defer { server.stop() }

        let client = SSEClient()
        do {
            for try await _ in client.stream(try preparation(url: server.baseURL + "/events"), timeout: 10) {}
            XCTFail("应抛错")
        } catch let error as SSEClientError {
            guard case .unexpectedStatus(let statusCode, _, let preview) = error else {
                return XCTFail("错误类型不对：\(error)")
            }
            XCTAssertEqual(statusCode, 500)
            XCTAssertLessThanOrEqual(preview.count, 301, "错误体预览截到 300 字符（+ 省略号），不把整段错误体读进内存")
            XCTAssertGreaterThan(SSEClient.errorBodyByteLimit, 1)
        }
    }

    func testRedirectPolicyNoneReports3xxAsUnexpectedStatus() async throws {
        let script = SSETestServer.Script(
            status: 302,
            headers: ["Location": "http://127.0.0.1:1/elsewhere", "Content-Type": "text/plain"],
            chunks: [Data("moved".utf8)]
        )
        let server = try SSETestServer(script: script)
        server.start()
        defer { server.stop() }

        let client = SSEClient(redirectPolicy: HTTPRedirectPolicy.none)
        do {
            for try await _ in client.stream(try preparation(url: server.baseURL + "/events"), timeout: 10) {}
            XCTFail("应抛错")
        } catch let error as SSEClientError {
            guard case .unexpectedStatus(let statusCode, _, _) = error else {
                return XCTFail("错误类型不对：\(error)")
            }
            XCTAssertEqual(statusCode, 302)
        }
    }

    // MARK: - 解析上限（经网络）

    func testOversizedEventSkippedSurfacesSkippedEventElement() async throws {
        let script = SSETestServer.Script.text([
            "data: \(String(repeating: "x", count: 100))\n\n",
            "event: small\ndata: ok\n\n"
        ])
        let server = try SSETestServer(script: script)
        server.start()
        defer { server.stop() }

        let client = SSEClient(limits: SSEParser.Limits(maxEventDataBytes: 64, maxLineBytes: 4096))
        let elements = try await collect(client.stream(try preparation(url: server.baseURL + "/events"), timeout: 10))
        let events = elements.compactMap { element -> SSEEvent? in
            if case .event(let event) = element { return event }
            return nil
        }
        XCTAssertEqual(events.map(\.data), ["ok"])
        XCTAssertTrue(elements.contains(.skippedEvent(totalSkipped: 1)), "跳过一个超限事件块要通知消费方：\(elements)")
    }

    // MARK: - 取消 / 超时

    /// 消费流直到第一条 `.event` 就 `break`（流随函数返回被释放）。
    private func consumeFirstEventAndBreak(_ stream: AsyncThrowingStream<SSEStreamEvent, Error>) async throws -> [SSEEvent] {
        var events: [SSEEvent] = []
        for try await element in stream {
            if case .event(let event) = element {
                events.append(event)
                break
            }
        }
        return events
    }

    func testBreakingOutOfLoopAndReleasingStreamClosesConnection() async throws {
        let server = try SSETestServer(script: .text(["event: one\ndata: 1\n\n"], holdOpen: true))
        server.start()
        defer { server.stop() }

        let client = SSEClient()
        let started = Date()
        let events = try await consumeFirstEventAndBreak(
            client.stream(try preparation(url: server.baseURL + "/events"), timeout: 30)
        )
        XCTAssertEqual(events.map(\.data), ["1"])
        let disconnected = await waitUntil(timeout: 2.5) { server.clientDisconnectCount >= 1 }
        XCTAssertTrue(disconnected, "流释放后 onTermination 应取消 URLSession 任务、断开连接")
        XCTAssertLessThan(Date().timeIntervalSince(started), 3, "不应等服务器慢慢关")
    }

    func testCancellingConsumerTaskStopsStream() async throws {
        let server = try SSETestServer(script: .text(["data: first\n\n"], holdOpen: true))
        server.start()
        defer { server.stop() }

        let client = SSEClient()
        let stream = client.stream(try preparation(url: server.baseURL + "/events"), timeout: 30)
        let collector = SSEElementCollector()
        let consumer = Task {
            do {
                for try await element in stream {
                    collector.append(element)
                }
                return "finished"
            } catch is CancellationError {
                return "cancelled"
            } catch {
                return "error:\(error)"
            }
        }
        let gotFirst = await waitUntil(timeout: 3) { !collector.events.isEmpty }
        XCTAssertTrue(gotFirst, "先收到第一条事件")

        let cancelStarted = Date()
        consumer.cancel()
        _ = await consumer.value
        let exitTook = Date().timeIntervalSince(cancelStarted)
        XCTAssertLessThan(exitTook, 2, "取消后消费任务应很快退出（不拖到服务器关连接）")
        let disconnected = await waitUntil(timeout: 2.5) { server.clientDisconnectCount >= 1 }
        XCTAssertTrue(disconnected, "取消后连接应断开")
        XCTAssertEqual(collector.events.map(\.data), ["first"])
    }

    func testTimeoutBeforeResponseHeaders() async throws {
        let server = try SSETestServer(script: SSETestServer.Script(silent: true))
        server.start()
        defer { server.stop() }

        let client = SSEClient()
        let started = Date()
        do {
            for try await _ in client.stream(try preparation(url: server.baseURL + "/silent"), timeout: 0.6) {}
            XCTFail("静默服务器应超时")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut, "超时应是 URLError.timedOut，实际：\(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 4, "超时应按请求的 timeout 生效，不等服务器")
    }

    func testIdleTimeoutAfterOpenDeliversReceivedEventsThenThrows() async throws {
        let server = try SSETestServer(script: .text(["data: first\n\n"], holdOpen: true))
        server.start()
        defer { server.stop() }

        let client = SSEClient()
        let collector = SSEElementCollector()
        do {
            for try await element in client.stream(try preparation(url: server.baseURL + "/idle"), timeout: 0.6) {
                collector.append(element)
            }
            XCTFail("连接建立后长时间无数据应触发空闲超时")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut, "空闲超时应是 URLError.timedOut，实际：\(error)")
        }
        XCTAssertEqual(collector.events.map(\.data), ["first"], "超时前收到的事件已经交付")
    }

    // MARK: - 落盘请求体不支持

    func testStreamingBodyFileIsRejectedWithoutNetwork() async throws {
        let server = try SSETestServer(script: .text(["data: never\n\n"]))
        server.start()
        defer { server.stop() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-sse-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("body.bin")
        try Data("payload".utf8).write(to: fileURL)
        let bodyFile = RequestBodyFile(fileURL: fileURL, byteCount: 7)

        let prep = RequestPreparation(
            method: .post,
            url: try XCTUnwrap(URL(string: server.baseURL + "/events")),
            bodyFile: bodyFile
        )
        let client = SSEClient()
        do {
            for try await _ in client.stream(prep, timeout: 5) {}
            XCTFail("落盘请求体应直接报错")
        } catch let error as SSEClientError {
            guard case .streamingBodyUnsupported = error else {
                return XCTFail("错误类型不对：\(error)")
            }
        }
        XCTAssertTrue(server.requests.isEmpty, "不支持时不应发请求")
    }
}
