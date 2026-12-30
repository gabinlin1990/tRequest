import XCTest
@testable import TRequestCore

/// 响应体流式落盘（`ResponseBody` + `HTTPClient` delegate 写文件 + 进度 + 取消清理）。
final class ResponseStreamingTests: XCTestCase {

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-stream-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeClient(storageDirectory: URL, progressInterval: TimeInterval = 0.1) -> HTTPClient {
        HTTPClient(
            configuration: MockURLProtocol.makeConfiguration(),
            storageDirectory: storageDirectory,
            progressInterval: progressInterval
        )
    }

    private func listDirectory(_ url: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
    }

    // MARK: - ResponseBody

    func testResponseBodyReadsPrefixRangeAndCountsBytes() throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let body = try ResponseBody(data: Data("0123456789".utf8), directory: directory)
        XCTAssertTrue(body.fileExists)
        XCTAssertEqual(body.byteCount, 10)

        XCTAssertEqual(try body.readPrefix(maxBytes: 4), Data("0123".utf8))
        XCTAssertEqual(try body.read(range: 3..<6), Data("345".utf8))
        XCTAssertEqual(try body.readRange(offset: 8, length: 100), Data("89".utf8))
        XCTAssertEqual(try body.readPrefix(maxBytes: 100), Data("0123456789".utf8))
        XCTAssertEqual(try body.readAll(), Data("0123456789".utf8))
        // 越界 / 0 长度安全
        XCTAssertEqual(try body.readPrefix(maxBytes: 0), Data())
        XCTAssertEqual(try body.readPrefix(maxBytes: -1), Data())
        XCTAssertEqual(try body.read(range: 100..<200), Data())
        XCTAssertEqual(body.totalBytesRead, 4 + 3 + 2 + 10 + 10)
    }

    func testResponseBodyDeinitDeletesTemporaryFile() throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var body: ResponseBody? = try ResponseBody(data: Data("bye".utf8), directory: directory)
        let fileURL = try XCTUnwrap(body?.fileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        body = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path), "ResponseBody 释放时删除临时文件")
    }

    func testResponseBodyDoesNotDeleteExternalFileWhenNotOwning() throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("external.bin")
        try Data("keep".utf8).write(to: fileURL)
        do {
            let body = ResponseBody(fileURL: fileURL, byteCount: 4, ownsFile: false)
            XCTAssertEqual(body.byteCount, 4)
            XCTAssertEqual(try body.readAll(), Data("keep".utf8))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testResponseBodyDeleteFileIsIdempotent() throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let body = try ResponseBody(data: Data("x".utf8), directory: directory)
        let url = body.fileURL
        body.deleteFile()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        body.deleteFile()
        XCTAssertNoThrow(body.deleteFile())
    }

    func testSweepStaleFilesRemovesOnlyExpiredFiles() throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldURL = directory.appendingPathComponent("old.body")
        let freshURL = directory.appendingPathComponent("fresh.body")
        try Data("old".utf8).write(to: oldURL)
        try Data("new".utf8).write(to: freshURL)
        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-25 * 3600)], ofItemAtPath: oldURL.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-60)], ofItemAtPath: freshURL.path)

        ResponseBody.sweepStaleFiles(in: directory, now: now)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldURL.path), "超过 24 小时的遗留文件应被清掉")
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshURL.path), "新鲜文件保留")
    }

    // MARK: - HTTPClient 落盘

    func testSendStreamsBodyToStorageDirectoryAndReplacesOldFile() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        MockURLProtocol.reset(stub: .init(statusCode: 200, headers: ["Content-Type": "text/plain"], body: Data("hello".utf8)))
        let client = makeClient(storageDirectory: directory, progressInterval: 0)

        var first: HTTPResponse? = try await client.send(
            APIRequest(method: .get, url: "https://api.test/hello"),
            timeout: 10
        )
        let firstURL = try XCTUnwrap(first?.bodyFileURL)
        XCTAssertEqual(firstURL.deletingLastPathComponent().standardizedFileURL.path, directory.standardizedFileURL.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstURL.path))
        XCTAssertEqual(try first?.body.readAll(), Data("hello".utf8))
        XCTAssertEqual(first?.byteCount, 5)
        XCTAssertEqual(first?.body.byteCount, 5)
        XCTAssertEqual(first?.bodyText(), "hello")

        // 再发一次：新响应用新文件；旧响应释放后删除旧文件
        let second = try await client.send(APIRequest(method: .get, url: "https://api.test/hello2"), timeout: 10)
        XCTAssertNotEqual(second.bodyFileURL, firstURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.bodyFileURL.path))
        first = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstURL.path), "替换后的旧响应体文件应被删掉")
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.bodyFileURL.path))
    }

    func testEmptyResponseBodyCreatesEmptyFile() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        MockURLProtocol.reset(stub: .init(statusCode: 204, headers: [:], body: Data()))
        let response = try await makeClient(storageDirectory: directory).send(
            APIRequest(method: .get, url: "https://api.test/empty"),
            timeout: 10
        )
        XCTAssertEqual(response.statusCode, 204)
        XCTAssertEqual(response.byteCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: response.bodyFileURL.path))
        XCTAssertEqual(try response.body.readAll(), Data())
    }

    func testProgressCallbackReportsReceivedAndExpectedBytes() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = try StreamingTestServer(chunkSize: 1024, chunkCount: 6, chunkInterval: 30_000)
        server.start()
        defer { server.stop() }
        let total = 1024 * 6

        let updates = ProgressCollector()
        let client = HTTPClient(configuration: .ephemeral, storageDirectory: directory, progressInterval: 0)
        let response = try await client.send(
            APIRequest(method: .get, url: server.baseURL + "/progress"),
            timeout: 10,
            progress: { received, expected in
                updates.append(received: received, expected: expected)
            }
        )
        let collected = updates.snapshot()

        XCTAssertEqual(response.byteCount, total)
        XCTAssertEqual(try response.body.readAll(), Data(repeating: 0x61, count: total))
        XCTAssertGreaterThanOrEqual(collected.count, 2, "真实流式响应应多次回调进度")
        XCTAssertEqual(collected.last?.0, Int64(total), "最后一次回调的已收字节数 = 完整响应体长度")
        XCTAssertEqual(collected.last?.1, Int64(total), "有 Content-Length 时应带上预期总字节数")
        let receivedValues = collected.map(\.0)
        XCTAssertEqual(receivedValues, receivedValues.sorted(), "进度单调不减")
        XCTAssertTrue(receivedValues.allSatisfy { $0 > 0 && $0 <= Int64(total) }, "每次回调的已收字节数在合理范围")
    }

    func testProgressCallbackIsThrottledByProgressInterval() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let chunks = (0..<5).map { Data("chunk\($0)".utf8) }
        MockURLProtocol.reset(stub: .init(
            statusCode: 200,
            headers: ["Content-Type": "text/plain"],
            chunks: chunks,
            chunkInterval: 0.01
        ))
        let updates = ProgressCollector()
        let client = makeClient(storageDirectory: directory, progressInterval: 10)
        _ = try await client.send(APISendHelper.request("https://api.test/throttle"), timeout: 10, progress: { received, expected in
            updates.append(received: received, expected: expected)
        })
        let emitted = updates.snapshot().count
        XCTAssertEqual(emitted, 1, "间隔 10 秒时限流为只回调首次，不会每块都打")
    }

    func testCancellationDeletesPartialTempFileAndFailsFast() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = try StreamingTestServer(chunkSize: 4096, chunkCount: 100, chunkInterval: 30_000)
        server.start()
        defer { server.stop() }
        let client = HTTPClient(configuration: .ephemeral, storageDirectory: directory, progressInterval: 0)
        let request = APIRequest(method: .get, url: server.baseURL + "/slow-download")

        let task = Task { try await client.send(request, timeout: 30) }
        // 等到首批数据已经落盘（文件里已有写了一半的字节）
        var partialBytes = 0
        for _ in 0..<200 {
            if let file = listDirectory(directory).first {
                let path = directory.appendingPathComponent(file).path
                let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
                if size > 0 {
                    partialBytes = size
                    break
                }
            }
            usleep(10_000)
        }
        XCTAssertGreaterThan(partialBytes, 0, "取消前应有写了一半的临时文件")

        let started = DispatchTime.now().uptimeNanoseconds
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("取消后应抛错")
        } catch {
            // CancellationError 或其他取消错误均可
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        XCTAssertLessThan(elapsedMs, 2_000, "取消应立即生效，不等服务器慢慢发完")
        XCTAssertEqual(listDirectory(directory), [], "取消后写了一半的临时文件应被删掉")
    }

    func testFailureLeavesNoTemporaryFile() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        MockURLProtocol.reset(stub: .init(error: URLError(.timedOut)))
        do {
            _ = try await makeClient(storageDirectory: directory).send(
                APIRequest(method: .get, url: "https://api.test/timeout"),
                timeout: 10
            )
            XCTFail("应抛错")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        XCTAssertEqual(listDirectory(directory), [], "超时 / 网络错误不留下半截文件")
    }

    func testLargeResponseIsWrittenToDiskAndOnlyPrefixIsRead() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let size = 5 * 1024 * 1024
        let payload = Data(repeating: 0x61, count: size) // 5 MB 'a'
        MockURLProtocol.reset(stub: .init(statusCode: 200, headers: ["Content-Type": "text/plain"], body: payload))

        let response = try await makeClient(storageDirectory: directory).send(
            APIRequest(method: .get, url: "https://api.test/big"),
            timeout: 30
        )
        XCTAssertEqual(response.byteCount, size)
        let fileSize = try FileManager.default.attributesOfItem(atPath: response.bodyFileURL.path)[.size] as? Int
        XCTAssertEqual(fileSize, size, "5 MB 响应体完整落盘")

        // 分类只读头 4 KB
        let display = ResponseBodyDisplay.classify(contentType: response.contentType, body: response.body)
        XCTAssertEqual(display.kind, .text)
        XCTAssertLessThanOrEqual(response.body.totalBytesRead, ResponseBodyDisplay.sniffByteLimit)

        // 文本片段按 limit×4 读前缀，不读 5 MB 全文
        let before = response.body.totalBytesRead
        let slice = ResponseTextSlice.read(from: response.body, characterLimit: 1000)
        XCTAssertEqual(slice.text.count, 1000)
        XCTAssertTrue(slice.isTruncated)
        XCTAssertEqual(slice.totalByteCount, size)
        XCTAssertEqual(response.body.totalBytesRead - before, 4000)
        XCTAssertLessThan(response.body.totalBytesRead, size / 10, "只读了很小一段前缀")

        // 历史预览只读 4 KB
        let previewBefore = response.body.totalBytesRead
        let preview = RequestHistoryPreview.make(contentType: response.contentType, body: response.body)
        XCTAssertEqual(preview?.count, 4096)
        XCTAssertEqual(preview?.count, RequestHistoryEntry.previewCharacterLimit)
        XCTAssertEqual(response.body.totalBytesRead - previewBefore, 4096)
    }

    func testHistoryPreviewReadsAtMost4KBFromBodyFile() throws {
        let body = try ResponseBody(data: Data(String(repeating: "z", count: 1024 * 1024).utf8))
        let preview = RequestHistoryPreview.make(contentType: "text/plain", body: body)
        XCTAssertEqual(preview?.count, 4096)
        XCTAssertEqual(body.totalBytesRead, 4096, "历史预览只读前 4 KB")
    }

    func testRedirectPolicyNoneReturns3xxWithoutFollowing() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        MockURLProtocol.reset(stub: .init(statusCode: 302, headers: ["Location": "https://api.test/elsewhere", "Content-Type": "text/plain"], body: Data("moved".utf8)))
        let response = try await makeClient(storageDirectory: directory).send(
            APIRequest(method: .get, url: "https://api.test/redirect"),
            timeout: 10,
            redirectPolicy: HTTPRedirectPolicy.none
        )
        XCTAssertEqual(response.statusCode, 302)
        XCTAssertEqual(try response.body.readAll(), Data("moved".utf8))
    }
}

/// 线程安全的进度回调收集器（回调在 URLSession delegate 队列上）。
private final class ProgressCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var updates: [(Int64, Int64?)] = []

    func append(received: Int64, expected: Int64?) {
        lock.lock()
        updates.append((received, expected))
        lock.unlock()
    }

    func snapshot() -> [(Int64, Int64?)] {
        lock.lock()
        defer { lock.unlock() }
        return updates
    }
}

private enum APISendHelper {
    static func request(_ url: String) -> APIRequest {
        APIRequest(method: .get, url: url)
    }
}
