import XCTest
import Darwin
@testable import TRequestCore

/// 上传流式（P0-E 发送侧）：大请求体 / 含文件 multipart / 大 base64 流式落盘 + `uploadTask(with:fromFile:)` + 上传进度 + 临时文件清理。
final class UploadStreamingTests: XCTestCase {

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
            .appendingPathComponent("trequest-upload-\(label)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        scratchDirectories.append(url)
        return url
    }

    /// 写一个确定内容的测试文件（`pattern` 按索引变化，便于发现字节错位）。
    private func makePayloadFile(in directory: URL, name: String, size: Int) throws -> URL {
        var data = Data(count: size)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for index in 0..<size {
                base[index] = UInt8((index &* 31 &+ 17) & 0xFF)
            }
        }
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func boundary(from preparation: RequestPreparation) throws -> String {
        let contentType = try XCTUnwrap(preparation.headerValue(for: "Content-Type"), "应自动补 multipart Content-Type")
        let prefix = "multipart/form-data; boundary="
        XCTAssertTrue(contentType.hasPrefix(prefix), "Content-Type 应为 multipart：\(contentType)")
        return String(contentType.dropFirst(prefix.count))
    }

    private func listDirectory(_ url: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
    }

    private func physFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPointer in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPointer, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
    }

    // MARK: - multipart 流式落盘

    func testMultipartWithFileStreamsToDiskAndMatchesLegacyBytes() throws {
        let scratch = makeScratchDirectory("multipart")
        let cacheDir = scratch.appendingPathComponent("cache", isDirectory: true)
        let fileSize = 2 * 1024 * 1024 + 123
        let payloadURL = try makePayloadFile(in: scratch, name: "payload.bin", size: fileSize)

        let parts: [MultipartPart] = [
            .text(name: "field", value: "值 value"),
            .file(name: "upload", path: payloadURL.path, contentType: nil)
        ]
        let preparation = try RequestPreparer.prepare(
            APIRequest(method: .post, url: "https://api.test/upload", body: .multipart(parts)),
            environment: nil,
            bodyStorageDirectory: cacheDir
        )

        XCTAssertNil(preparation.body, "含文件分片的 multipart 不再整块进内存")
        let bodyFile = try XCTUnwrap(preparation.bodyFile, "应落盘成请求体文件")
        XCTAssertTrue(preparation.isBodyFileBacked)
        XCTAssertEqual(bodyFile.fileURL.deletingLastPathComponent().standardizedFileURL.path, cacheDir.standardizedFileURL.path)

        // 与旧的内存实现（同 boundary）逐字节一致。
        let legacy = try BodyEncoder.multipartData(
            parts: parts,
            boundary: try boundary(from: preparation),
            resolver: VariableResolver()
        )
        XCTAssertEqual(bodyFile.byteCount, legacy.count)
        XCTAssertEqual(preparation.bodyByteCount, legacy.count)
        XCTAssertEqual(try bodyFile.readAll(), legacy, "流式落盘字节应与旧编码器一致")
        let fileSizeOnDisk = try FileManager.default.attributesOfItem(atPath: bodyFile.fileURL.path)[.size] as? Int
        XCTAssertEqual(fileSizeOnDisk, legacy.count)
    }

    func testSmallTextOnlyMultipartStaysInMemory() throws {
        let scratch = makeScratchDirectory("multipart-small")
        let preparation = try RequestPreparer.prepare(
            APIRequest(method: .post, url: "https://api.test/upload", body: .multipart([
                .text(name: "a", value: "1"),
                .text(name: "b", value: "2")
            ])),
            environment: nil,
            bodyStorageDirectory: scratch
        )
        XCTAssertNotNil(preparation.body)
        XCTAssertNil(preparation.bodyFile)
        XCTAssertEqual(listDirectory(scratch), [], "小块请求体不该产生临时文件")
    }

    func testMultipartStreamingCopiesFileInChunks() throws {
        let scratch = makeScratchDirectory("chunks")
        let cacheDir = scratch.appendingPathComponent("cache", isDirectory: true)
        let chunkSize = BodyEncoder.fileCopyChunkSize
        XCTAssertEqual(chunkSize, 256 * 1024)

        // 2 MB（整 8 块）
        let exactURL = try makePayloadFile(in: scratch, name: "exact.bin", size: 2 * 1024 * 1024)
        let exact = try BodyEncoder.streamMultipart(
            parts: [.file(name: "f", path: exactURL.path, contentType: nil)],
            boundary: "B",
            resolver: VariableResolver(),
            directory: cacheDir
        )
        XCTAssertEqual(exact.chunkCount, 8, "2 MB 文件分片应按 256 KB 分块拷贝 8 次")
        exact.file.deleteFile()

        // 2 MB + 1 字节（9 块）
        let oddURL = try makePayloadFile(in: scratch, name: "odd.bin", size: 2 * 1024 * 1024 + 1)
        let odd = try BodyEncoder.streamMultipart(
            parts: [.file(name: "f", path: oddURL.path, contentType: nil)],
            boundary: "B",
            resolver: VariableResolver(),
            directory: cacheDir
        )
        XCTAssertEqual(odd.chunkCount, 9)
        odd.file.deleteFile()

        // 10 字节小文件（1 块，不是 0 块）
        let tinyURL = try makePayloadFile(in: scratch, name: "tiny.bin", size: 10)
        let tiny = try BodyEncoder.streamMultipart(
            parts: [.file(name: "f", path: tinyURL.path, contentType: nil)],
            boundary: "B",
            resolver: VariableResolver(),
            directory: cacheDir
        )
        XCTAssertEqual(tiny.chunkCount, 1)
        tiny.file.deleteFile()
    }

    func testMultipartStreamingDoesNotReadWholeFileIntoMemory() throws {
        let scratch = makeScratchDirectory("footprint")
        let cacheDir = scratch.appendingPathComponent("cache", isDirectory: true)
        let size = 16 * 1024 * 1024 // 16 MB 稀疏文件

        let sparseURL = scratch.appendingPathComponent("sparse.bin")
        XCTAssertTrue(FileManager.default.createFile(atPath: sparseURL.path, contents: nil))
        let handle = try FileHandle(forWritingTo: sparseURL)
        try handle.truncate(atOffset: UInt64(size))
        try handle.close()

        // 预热：让 FileHandle / 缓存目录准备等一次性开销落在测量之前。
        let warmURL = try makePayloadFile(in: scratch, name: "warm.bin", size: 4096)
        let warm = try BodyEncoder.streamMultipart(
            parts: [.file(name: "f", path: warmURL.path, contentType: nil)],
            boundary: "B",
            resolver: VariableResolver(),
            directory: cacheDir
        )
        warm.file.deleteFile()

        let before = physFootprintBytes()
        let result = try BodyEncoder.streamMultipart(
            parts: [.file(name: "f", path: sparseURL.path, contentType: nil)],
            boundary: "B",
            resolver: VariableResolver(),
            directory: cacheDir
        )
        let after = physFootprintBytes()
        let expected = try BodyEncoder.multipartData(
            parts: [.file(name: "f", path: sparseURL.path, contentType: nil)],
            boundary: "B",
            resolver: VariableResolver()
        )
        XCTAssertEqual(result.file.byteCount, expected.count)
        XCTAssertEqual(result.chunkCount, size / BodyEncoder.fileCopyChunkSize)
        let outputSize = try FileManager.default.attributesOfItem(atPath: result.file.fileURL.path)[.size] as? Int
        XCTAssertEqual(outputSize, expected.count)
        result.file.deleteFile()

        guard before > 0, after >= before else {
            throw XCTSkip("拿不到 phys_footprint（before=\(before) after=\(after)）")
        }
        let delta = after - before
        // 旧实现要把 16 MB 文件整块 Data(contentsOf:) 再 append 进大 Data（≥16 MB）；流式分块拷贝只该有几百 KB 级临时。
        XCTAssertLessThan(delta, 8 * 1024 * 1024, "流式拷贝不应把 16 MB 文件整块读进内存（footprint 增量 \(delta)）")
    }

    func testMultipartMissingFileThrowsAndLeavesNoTempFile() throws {
        let scratch = makeScratchDirectory("missing")
        let cacheDir = scratch.appendingPathComponent("cache", isDirectory: true)
        let missingPath = scratch.appendingPathComponent("nope-\(UUID().uuidString).bin").path
        XCTAssertThrowsError(try RequestPreparer.prepare(
            APIRequest(method: .post, url: "https://api.test/upload", body: .multipart([
                .text(name: "a", value: "1"),
                .file(name: "f", path: missingPath, contentType: nil)
            ])),
            environment: nil,
            bodyStorageDirectory: cacheDir
        )) { error in
            guard case BodyEncoderError.fileNotFound = error else {
                return XCTFail("应为 fileNotFound，实际 \(error)")
            }
        }
        XCTAssertEqual(listDirectory(cacheDir), [], "构建失败不应留下半截请求体临时文件")
    }

    // MARK: - raw / form 阈值

    func testLargeRawBodySpillsToFileAroundThreshold() throws {
        let scratch = makeScratchDirectory("raw-threshold")
        let threshold = BodyEncoder.streamingThreshold
        XCTAssertEqual(threshold, 256 * 1024)

        let small = String(repeating: "a", count: threshold)
        let smallPrep = try RequestPreparer.prepare(
            APIRequest(method: .post, url: "https://api.test/raw", body: .raw(text: small, contentType: "text/plain")),
            environment: nil,
            bodyStorageDirectory: scratch
        )
        XCTAssertEqual(smallPrep.body?.count, threshold, "恰好等于阈值仍留在内存")
        XCTAssertNil(smallPrep.bodyFile)

        let large = String(repeating: "b", count: threshold + 1)
        let largePrep = try RequestPreparer.prepare(
            APIRequest(method: .post, url: "https://api.test/raw", body: .raw(text: large, contentType: "text/plain")),
            environment: nil,
            bodyStorageDirectory: scratch
        )
        XCTAssertNil(largePrep.body, "超过阈值应落盘")
        let largeFile = try XCTUnwrap(largePrep.bodyFile)
        XCTAssertEqual(largeFile.byteCount, threshold + 1)
        XCTAssertEqual(try largeFile.readAll(), Data(large.utf8))
        XCTAssertEqual(largePrep.headerValue(for: "Content-Type"), "text/plain")
        // 清理：只留下这一个文件，大小对得上
        XCTAssertEqual(listDirectory(scratch), [largeFile.fileURL.lastPathComponent])
        largeFile.deleteFile()
    }

    // MARK: - binary base64 流式解码

    func testLargeBinaryBase64StreamsAndMatchesLegacyDecode() throws {
        let scratch = makeScratchDirectory("base64")
        let cacheDir = scratch.appendingPathComponent("cache", isDirectory: true)
        let payloadURL = try makePayloadFile(in: scratch, name: "payload.bin", size: 700 * 1024)
        let payload = try Data(contentsOf: payloadURL)
        let base64 = payload.base64EncodedString()
        XCTAssertGreaterThan(base64.utf8.count * 3 / 4, BodyEncoder.streamingThreshold)

        let preparation = try RequestPreparer.prepare(
            APIRequest(method: .post, url: "https://api.test/bin", body: .binary(base64: base64)),
            environment: nil,
            bodyStorageDirectory: cacheDir
        )
        XCTAssertNil(preparation.body, "大 base64 不应整块解码进内存")
        let bodyFile = try XCTUnwrap(preparation.bodyFile)
        XCTAssertEqual(bodyFile.byteCount, payload.count)
        XCTAssertEqual(try bodyFile.readAll(), payload, "流式解码字节应与原始文件一致")
        XCTAssertEqual(preparation.headerValue(for: "Content-Type"), "application/octet-stream")
        // 旧内存解码对照
        let legacy = try XCTUnwrap(BodyEncoder.encode(.binary(base64: base64), resolver: VariableResolver()))
        XCTAssertEqual(try bodyFile.readAll(), legacy.data)
    }

    func testLargeBase64WithLineBreaksAndWhitespaceDecodesLikeLegacy() throws {
        let scratch = makeScratchDirectory("base64-ws")
        let cacheDir = scratch.appendingPathComponent("cache", isDirectory: true)
        let payloadURL = try makePayloadFile(in: scratch, name: "payload.bin", size: 400 * 1024 + 5)
        let payload = try Data(contentsOf: payloadURL)
        let raw = payload.base64EncodedString()
        // 每 76 个字符插换行 + 首尾空白
        var wrapped = " \n"
        var index = raw.startIndex
        while index < raw.endIndex {
            let end = raw.index(index, offsetBy: 76, limitedBy: raw.endIndex) ?? raw.endIndex
            wrapped += raw[index..<end] + "\r\n"
            index = end
        }
        wrapped += "\t "

        let preparation = try RequestPreparer.prepare(
            APIRequest(method: .post, url: "https://api.test/bin", body: .binary(base64: wrapped)),
            environment: nil,
            bodyStorageDirectory: cacheDir
        )
        let bodyFile = try XCTUnwrap(preparation.bodyFile)
        XCTAssertEqual(try bodyFile.readAll(), payload)
    }

    func testSmallBinaryBase64StaysInMemoryAndRejectsGarbage() throws {
        let scratch = makeScratchDirectory("base64-small")
        let payload = Data([0x00, 0x01, 0xFF, 0x7F])
        let small = try RequestPreparer.prepare(
            APIRequest(method: .post, url: "https://api.test/bin", body: .binary(base64: payload.base64EncodedString())),
            environment: nil,
            bodyStorageDirectory: scratch
        )
        XCTAssertEqual(small.body, payload)
        XCTAssertNil(small.bodyFile)

        XCTAssertThrowsError(try RequestPreparer.prepare(
            APIRequest(method: .post, url: "https://api.test/bin", body: .binary(base64: "!!!!not-base64!!!!")),
            environment: nil,
            bodyStorageDirectory: scratch
        )) { error in
            guard case BodyEncoderError.invalidBase64 = error else {
                return XCTFail("应为 invalidBase64，实际 \(error)")
            }
        }
    }

    func testLargeInvalidBase64ThrowsAndLeavesNoTempFile() throws {
        let scratch = makeScratchDirectory("base64-bad")
        let cacheDir = scratch.appendingPathComponent("cache", isDirectory: true)
        let garbage = String(repeating: "QUJD", count: 200_000) + "!!!!"
        XCTAssertGreaterThan(garbage.utf8.count * 3 / 4, BodyEncoder.streamingThreshold)
        XCTAssertThrowsError(try RequestPreparer.prepare(
            APIRequest(method: .post, url: "https://api.test/bin", body: .binary(base64: garbage)),
            environment: nil,
            bodyStorageDirectory: cacheDir
        )) { error in
            guard case BodyEncoderError.invalidBase64 = error else {
                return XCTFail("应为 invalidBase64，实际 \(error)")
            }
        }
        XCTAssertEqual(listDirectory(cacheDir), [], "解码失败不应留下半截请求体临时文件")
    }

    // MARK: - RequestBodyFile 生命周期

    func testRequestBodyFileDeletesOnReleaseAndDeleteIsIdempotent() throws {
        let scratch = makeScratchDirectory("lifecycle")
        let payloadURL = try makePayloadFile(in: scratch, name: "p.bin", size: 1024)
        var file: RequestBodyFile? = try BodyEncoder.streamMultipart(
            parts: [.file(name: "f", path: payloadURL.path, contentType: nil)],
            boundary: "B",
            resolver: VariableResolver(),
            directory: scratch
        ).file
        let url = try XCTUnwrap(file?.fileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        file?.deleteFile()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNoThrow(file?.deleteFile(), "重复删除幂等")
        file = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: - uploadTask(fromFile:) 真实上传（本地 socket 服务）

    func testUploadTaskFromFileSendsExactBytesReportsProgressAndDeletesTempFile() async throws {
        let scratch = makeScratchDirectory("upload")
        let cacheDir = scratch.appendingPathComponent("cache", isDirectory: true)
        // 8 MB：URLSession 的 uploadTask(fromFile:) 会先缓冲前几 MB 才开始报 didSendBodyData，文件太小只回调一次。
        let fileSize = 8 * 1024 * 1024 + 7
        let payloadURL = try makePayloadFile(in: scratch, name: "upload.bin", size: fileSize)

        // 服务端读请求体时每 64 KB 歇 2 ms：让上传慢下来，确保 didSendBodyData 多次回调。
        let server = try LocalHTTPTestServer(bodyReadChunkDelay: 0.002) { _ in
            LocalHTTPTestServer.Response(status: 200, headers: ["Content-Type": "application/json"], body: Data("{\"ok\":true}".utf8))
        }
        server.start()
        defer { server.stop() }

        let parts: [MultipartPart] = [
            .text(name: "title", value: "上传测试"),
            .file(name: "file", path: payloadURL.path, contentType: "application/octet-stream")
        ]
        let preparation = try RequestPreparer.prepare(
            APIRequest(method: .post, url: server.baseURL + "/upload", body: .multipart(parts)),
            environment: nil,
            bodyStorageDirectory: cacheDir
        )
        let bodyFile = try XCTUnwrap(preparation.bodyFile)
        let tempURL = bodyFile.fileURL
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempURL.path))

        let uploads = SyncCollector<(Int64, Int64?)>()
        let client = HTTPClient(
            configuration: .ephemeral,
            storageDirectory: scratch.appendingPathComponent("responses", isDirectory: true),
            progressInterval: 0
        )
        let response = try await client.send(
            preparation,
            timeout: 30,
            uploadProgress: { sent, total in
                uploads.append((sent, total))
            }
        )

        // 响应
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.bodyText(), "{\"ok\":true}")

        // 请求体：本地 socket 服务收到的字节应与旧编码器（同 boundary）逐字节一致
        let received = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(received.method, "POST")
        XCTAssertEqual(received.path, "/upload")
        let sentBoundary = try boundary(from: preparation)
        let expected = try BodyEncoder.multipartData(parts: parts, boundary: sentBoundary, resolver: VariableResolver())
        XCTAssertEqual(received.body.count, expected.count, "uploadTask(fromFile:) 上传的字节数应等于请求体总字节数")
        XCTAssertEqual(received.body, expected, "uploadTask(fromFile:) 上传的内容应与旧编码器一致")
        XCTAssertEqual(received.headers["content-length"], "\(expected.count)")
        XCTAssertEqual(received.headers["content-type"], "multipart/form-data; boundary=\(sentBoundary)")

        // 上传进度（didSendBodyData）
        let updates = uploads.snapshot()
        XCTAssertGreaterThanOrEqual(updates.count, 2, "8 MB 文件上传应有多次上传进度回调")
        XCTAssertEqual(updates.last?.0, Int64(expected.count), "最后一次回调的已发送字节数 = 请求体总长度")
        XCTAssertEqual(updates.last?.1, Int64(expected.count), "应带上预期总字节数")
        let sentValues = updates.map(\.0)
        XCTAssertEqual(sentValues, sentValues.sorted(), "上传进度单调不减")
        XCTAssertTrue(sentValues.allSatisfy { $0 > 0 && $0 <= Int64(expected.count) })

        // 上传完删临时文件
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempURL.path), "上传结束后请求体临时文件应被删掉")
        XCTAssertEqual(listDirectory(cacheDir), [])
    }

    func testSmallUploadStillWorksOverRealSocket() async throws {
        let scratch = makeScratchDirectory("upload-small")
        let server = try LocalHTTPTestServer { _ in
            LocalHTTPTestServer.Response(status: 200, headers: ["Content-Type": "text/plain"], body: Data("ok".utf8))
        }
        server.start()
        defer { server.stop() }
        let client = HTTPClient(
            configuration: .ephemeral,
            storageDirectory: scratch.appendingPathComponent("responses", isDirectory: true)
        )
        let uploads = SyncCollector<(Int64, Int64?)>()
        let response = try await client.send(
            APIRequest(method: .post, url: server.baseURL + "/small", body: .rawJSON("{\"a\":1}")),
            timeout: 10,
            uploadProgress: { sent, total in uploads.append((sent, total)) }
        )
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.bodyText(), "ok")
        let received = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(received.body, Data("{\"a\":1}".utf8))
        XCTAssertEqual(uploads.snapshot().last?.0, 7, "小请求体（dataTask）也会回调 didSendBodyData")
    }

    func testCancellationDuringFileUploadDeletesRequestBodyTempFile() async throws {
        let scratch = makeScratchDirectory("upload-cancel")
        let cacheDir = scratch.appendingPathComponent("cache", isDirectory: true)
        let payloadURL = try makePayloadFile(in: scratch, name: "big.bin", size: 8 * 1024 * 1024)

        // 服务端读完请求头后先睡 2 秒不读请求体 → 客户端上传卡在半路
        let server = try LocalHTTPTestServer(bodyReadDelay: 2.0) { _ in
            LocalHTTPTestServer.Response(status: 200, body: Data("late".utf8))
        }
        server.start()
        defer { server.stop() }

        let preparation = try RequestPreparer.prepare(
            APIRequest(method: .post, url: server.baseURL + "/slow-upload", body: .multipart([
                .file(name: "file", path: payloadURL.path, contentType: nil)
            ])),
            environment: nil,
            bodyStorageDirectory: cacheDir
        )
        let bodyFile = try XCTUnwrap(preparation.bodyFile)
        let tempURL = bodyFile.fileURL
        let client = HTTPClient(
            configuration: .ephemeral,
            storageDirectory: scratch.appendingPathComponent("responses", isDirectory: true)
        )

        let task = Task { try await client.send(preparation, timeout: 30) }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempURL.path), "上传进行中临时文件应还在")

        let started = DispatchTime.now().uptimeNanoseconds
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("取消后应抛错")
        } catch {
            // CancellationError 等均可
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        XCTAssertLessThan(elapsedMs, 1_500, "取消应立即生效，不等服务端读完")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempURL.path), "取消后请求体临时文件应被删掉")
        XCTAssertEqual(listDirectory(cacheDir), [])
    }

    func testFailureDuringFileUploadDeletesRequestBodyTempFile() async throws {
        let scratch = makeScratchDirectory("upload-fail")
        let cacheDir = scratch.appendingPathComponent("cache", isDirectory: true)
        let payloadURL = try makePayloadFile(in: scratch, name: "f.bin", size: 512 * 1024)

        MockURLProtocol.reset(stub: .init(error: URLError(.cannotConnectToHost)))
        let preparation = try RequestPreparer.prepare(
            APIRequest(method: .post, url: "https://api.test/fail", body: .multipart([
                .file(name: "file", path: payloadURL.path, contentType: nil)
            ])),
            environment: nil,
            bodyStorageDirectory: cacheDir
        )
        let bodyFile = try XCTUnwrap(preparation.bodyFile)
        let tempURL = bodyFile.fileURL

        let client = HTTPClient(
            configuration: MockURLProtocol.makeConfiguration(),
            storageDirectory: scratch.appendingPathComponent("responses", isDirectory: true)
        )
        do {
            _ = try await client.send(preparation, timeout: 10)
            XCTFail("应抛错")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cannotConnectToHost)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempURL.path), "发送失败后请求体临时文件应被删掉")
        XCTAssertEqual(listDirectory(cacheDir), [])
    }
}
