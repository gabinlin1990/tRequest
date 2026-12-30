import XCTest
@testable import TRequestCore

/// 大二进制请求体文件引用（P0-E）：`.trequest/files/<sha256>.bin` + 集合 JSON 只写引用。
final class BinaryBodyStorageTests: XCTestCase {

    private var scratchDirectories: [URL] = []

    override func tearDown() {
        for url in scratchDirectories {
            try? FileManager.default.removeItem(at: url)
        }
        scratchDirectories = []
        super.tearDown()
    }

    // MARK: - 辅助

    private func makeTemporaryDirectory(_ label: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-binary-\(label)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        scratchDirectories.append(url)
        return url
    }

    private func makeProject(_ label: String = "project") throws -> (root: URL, store: ProjectStore) {
        let root = makeTemporaryDirectory(label)
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        return (root, store)
    }

    /// 确定内容的测试字节（按索引变化，便于发现错位）。
    private func makeBytes(_ count: Int, seed: Int = 17) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for index in 0..<count {
                base[index] = UInt8((index &* 31 &+ seed) & 0xFF)
            }
        }
        return data
    }

    private func collectionFile(_ root: URL, id: UUID) -> URL {
        root.appendingPathComponent("collections/\(id.uuidString).json")
    }

    private func binaryFiles(in root: URL) -> [String] {
        let dir = root.appendingPathComponent(".trequest/files")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.sorted()
    }

    // MARK: - 外置 + 读回

    func testLargeBinarySavedAsFileReferenceNotBase64() throws {
        let (root, store) = try makeProject()
        let data = makeBytes(64 * 1024)
        let sha = BinaryBodyStorage.sha256Hex(data)
        let request = APIRequest(name: "上传大文件", method: .post, url: "https://api.test/upload", body: .binary(data: data))
        let collection = CollectionGroup(name: "二进制", items: [.request(request)])
        try store.save(collection: collection)

        let fileURL = collectionFile(root, id: collection.id)
        let text = try String(contentsOf: fileURL, encoding: .utf8)
        let jsonSize = try Data(contentsOf: fileURL).count
        XCTAssertFalse(text.contains("\"base64\""), "集合 JSON 不应再内嵌 base64：\(text.prefix(300))")
        XCTAssertTrue(text.contains("\"binaryFile\" : \"files/\(sha).bin\""), String(text.prefix(400)))
        XCTAssertTrue(text.contains("\"sha256\" : \"\(sha)\""))
        XCTAssertTrue(text.contains("\"byteCount\" : 65536"))
        XCTAssertLessThan(jsonSize, 4096, "64 KB 二进制外置后集合 JSON 应很小（\(jsonSize) 字节）")

        let binURL = root.appendingPathComponent(".trequest/files/\(sha).bin")
        XCTAssertTrue(FileManager.default.fileExists(atPath: binURL.path), ".trequest/files/<sha>.bin 应存在")
        XCTAssertEqual(try Data(contentsOf: binURL), data, "文件内容应与原始字节一致")
        XCTAssertEqual(BinaryBodyStorage.sha256Hex(try Data(contentsOf: binURL)), sha)
        XCTAssertEqual(SecureFilePermissions.permissions(of: binURL), 0o600, "二进制文件权限 0600")
        XCTAssertEqual(SecureFilePermissions.permissions(of: binURL.deletingLastPathComponent()), 0o700, "files 目录权限 0700")
    }

    func testHydrationReadsBackSameBytes() throws {
        let (root, store) = try makeProject()
        let data = makeBytes(40 * 1024)
        let request = APIRequest(name: "大文件", method: .post, url: "https://api.test/upload", body: .binary(data: data))
        let collection = CollectionGroup(name: "二进制", items: [.request(request)])
        try store.save(collection: collection)

        var loading = store
        let loaded = loading.listCollections()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertTrue(loading.warnings.isEmpty, "校验通过不应有告警：\(loading.warnings)")
        let body = try XCTUnwrap(loaded.first?.flattenedRequests().first?.request.body)
        XCTAssertEqual(body, .binary(data: data), "读回应还原成原始字节（API 兼容）")
        XCTAssertEqual(body.binaryByteCount, data.count)
        XCTAssertEqual(loaded.first, collection, "读回后的集合与保存前相等")
        _ = root
    }

    func testRepeatedSaveReusesSameFileAndDeduplicates() throws {
        let (root, store) = try makeProject()
        let data = makeBytes(32 * 1024)
        let sha = BinaryBodyStorage.sha256Hex(data)
        let first = CollectionGroup(name: "A", items: [
            .request(APIRequest(name: "一", method: .post, url: "https://api.test/a", body: .binary(data: data)))
        ])
        try store.save(collection: first)
        XCTAssertEqual(binaryFiles(in: root), ["\(sha).bin"])
        let binURL = root.appendingPathComponent(".trequest/files/\(sha).bin")
        let firstModification = try FileManager.default.attributesOfItem(atPath: binURL.path)[.modificationDate] as? Date

        // 同一集合再保存一次 + 另一个集合用同一份内容：复用同一个文件（不重写）
        try store.save(collection: first)
        let second = CollectionGroup(name: "B", items: [
            .request(APIRequest(name: "二", method: .post, url: "https://api.test/b", body: .binary(data: data)))
        ])
        try store.save(collection: second)

        XCTAssertEqual(binaryFiles(in: root), ["\(sha).bin"], "同内容去重：只有一个文件")
        let secondModification = try FileManager.default.attributesOfItem(atPath: binURL.path)[.modificationDate] as? Date
        XCTAssertEqual(firstModification, secondModification, "已存在的同 sha 文件不应重写")
    }

    func testSmallBinaryStaysInlineBase64() throws {
        let (root, store) = try makeProject()
        let small = makeBytes(1024)
        let request = APIRequest(name: "小图标", method: .post, url: "https://api.test/icon", body: .binary(data: small))
        let collection = CollectionGroup(name: "小", items: [.request(request)])
        try store.save(collection: collection)

        let text = try String(contentsOf: collectionFile(root, id: collection.id), encoding: .utf8)
        XCTAssertTrue(text.contains("\"base64\""), "小二进制仍内联 base64")
        XCTAssertFalse(text.contains("\"binaryFile\""))
        XCTAssertEqual(binaryFiles(in: root), [], "不产生 .trequest/files 文件")

        var loading = store
        XCTAssertEqual(loading.listCollections(), [collection])
        XCTAssertTrue(loading.warnings.isEmpty)
    }

    func testThresholdBoundaryExactlySixteenKBExternalizes() throws {
        let (root, store) = try makeProject()
        let threshold = BinaryBodyStorage.inlineThreshold
        XCTAssertEqual(threshold, 16 * 1024)
        let below = CollectionGroup(name: "below", items: [
            .request(APIRequest(name: "小一字节", method: .post, url: "https://api.test/below",
                                body: .binary(data: makeBytes(threshold - 1))))
        ])
        let at = CollectionGroup(name: "at", items: [
            .request(APIRequest(name: "刚好阈值", method: .post, url: "https://api.test/at",
                                body: .binary(data: makeBytes(threshold))))
        ])
        try store.save(collection: below)
        try store.save(collection: at)
        let belowText = try String(contentsOf: collectionFile(root, id: below.id), encoding: .utf8)
        let atText = try String(contentsOf: collectionFile(root, id: at.id), encoding: .utf8)
        XCTAssertTrue(belowText.contains("\"base64\""), "阈值以下内联")
        XCTAssertFalse(belowText.contains("\"binaryFile\""))
        XCTAssertTrue(atText.contains("\"binaryFile\""), "刚好 16 KB 外置")
        XCTAssertFalse(atText.contains("\"base64\""))
    }

    // MARK: - 旧项目兼容 / 迁移

    func testOldInlineLargeBinaryLoadsAndMigratesOnNextSave() throws {
        let (root, store) = try makeProject()
        let data = makeBytes(24 * 1024, seed: 5)
        let sha = BinaryBodyStorage.sha256Hex(data)
        let legacyCollection = CollectionGroup(name: "旧项目", items: [
            .request(APIRequest(name: "旧内联", method: .post, url: "https://api.test/old", body: .binary(data: data)))
        ])
        // 模拟旧版本写出的文件：直接 JSON 编码（内联 base64），不经过 save(collection:) 的外置。
        let legacyURL = collectionFile(root, id: legacyCollection.id)
        let legacyData = try JSONCoding.encode(legacyCollection)
        XCTAssertTrue(String(data: legacyData, encoding: .utf8)?.contains("\"base64\"") ?? false)
        try legacyData.write(to: legacyURL)

        // 加载：旧内联正常读回、无告警
        var loading = store
        let loaded = loading.listCollections()
        XCTAssertEqual(loaded, [legacyCollection], "旧内联 base64 项目加载正常")
        XCTAssertTrue(loading.warnings.isEmpty, "\(loading.warnings)")

        // 再保存一次：迁移成文件引用
        let loadedCollection = try XCTUnwrap(loaded.first)
        try store.save(collection: loadedCollection)
        let migratedText = try String(contentsOf: legacyURL, encoding: .utf8)
        XCTAssertFalse(migratedText.contains("\"base64\""), "再保存后迁移成文件引用")
        XCTAssertTrue(migratedText.contains("\"binaryFile\" : \"files/\(sha).bin\""))
        XCTAssertEqual(binaryFiles(in: root), ["\(sha).bin"])
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(".trequest/files/\(sha).bin")), data)
    }

    // MARK: - 缺失 / 损坏 / 非法路径

    func testMissingBinaryFileWarnsAndKeepsReference() throws {
        let (root, store) = try makeProject()
        let data = makeBytes(20 * 1024)
        let sha = BinaryBodyStorage.sha256Hex(data)
        let request = APIRequest(name: "缺文件", method: .post, url: "https://api.test/missing", body: .binary(data: data))
        let collection = CollectionGroup(name: "缺失", items: [.request(request)])
        try store.save(collection: collection)

        let binURL = root.appendingPathComponent(".trequest/files/\(sha).bin")
        try FileManager.default.removeItem(at: binURL)

        var loading = store
        let loaded = loading.listCollections()
        XCTAssertEqual(loaded.count, 1, "文件缺失不崩，集合仍加载")
        XCTAssertEqual(loading.warnings.count, 1, "\(loading.warnings)")
        XCTAssertTrue(loading.warnings[0].contains("文件缺失"), loading.warnings[0])
        let body = try XCTUnwrap(loaded.first?.flattenedRequests().first?.request.body)
        XCTAssertEqual(body, .binaryFile(path: "files/\(sha).bin", byteCount: data.count, sha256: sha), "保留引用，不静默变空")
        XCTAssertTrue(body.isEmpty == false, "有字节数记录的引用不算空")

        // 再保存：引用保留（不会丢成 none / 空 base64）
        try store.save(collection: loaded[0])
        let text = try String(contentsOf: collectionFile(root, id: collection.id), encoding: .utf8)
        XCTAssertTrue(text.contains("\"binaryFile\" : \"files/\(sha).bin\""))
        XCTAssertFalse(text.contains("\"base64\""))
    }

    func testCorruptedBinaryFileFailsSHAAndIsNotLoaded() throws {
        let (root, store) = try makeProject()
        let data = makeBytes(20 * 1024, seed: 3)
        let sha = BinaryBodyStorage.sha256Hex(data)
        let request = APIRequest(name: "被改坏", method: .post, url: "https://api.test/corrupt", body: .binary(data: data))
        let collection = CollectionGroup(name: "损坏", items: [.request(request)])
        try store.save(collection: collection)

        let binURL = root.appendingPathComponent(".trequest/files/\(sha).bin")
        var tampered = data
        tampered[100] ^= 0xFF
        try tampered.write(to: binURL)

        var loading = store
        let loaded = loading.listCollections()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loading.warnings.count, 1, "\(loading.warnings)")
        XCTAssertTrue(loading.warnings[0].contains("sha256 不匹配"), loading.warnings[0])
        let body = try XCTUnwrap(loaded.first?.flattenedRequests().first?.request.body)
        XCTAssertEqual(body, .binaryFile(path: "files/\(sha).bin", byteCount: data.count, sha256: sha), "校验失败不读入损坏数据")

        // 发送路径：sha 不匹配抛明确错误（不静默发坏数据）
        let baseDirectory = root.appendingPathComponent(".trequest", isDirectory: true)
        XCTAssertThrowsError(try BodyEncoder.encode(body, resolver: VariableResolver(), binaryFileBaseDirectory: baseDirectory)) { error in
            guard case BodyEncoderError.binaryFileCorrupted(let path) = error else {
                return XCTFail("应为 binaryFileCorrupted，实际 \(error)")
            }
            XCTAssertEqual(path, "files/\(sha).bin")
        }
    }

    func testInvalidBinaryFilePathRejected() throws {
        let (root, store) = try makeProject()
        let json = """
        {
          "schemaVersion": 1,
          "id": "\(UUID().uuidString)",
          "name": "非法引用",
          "items": [
            { "type": "request", "request": {
              "name": "越界", "method": "POST", "url": "https://api.test/x",
              "body": { "type": "binary", "binaryFile": "../outside.bin", "byteCount": 3, "sha256": "" }
            } }
          ]
        }
        """
        let fileURL = root.appendingPathComponent("collections/\(UUID().uuidString).json")
        try Data(json.utf8).write(to: fileURL)
        // 在项目外面放一个同名文件，确认不会被读到
        try Data("secret".utf8).write(to: root.appendingPathComponent("outside.bin"))

        var loading = store
        let loaded = loading.listCollections()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loading.warnings.count, 1, "\(loading.warnings)")
        XCTAssertTrue(loading.warnings[0].contains("路径不合法"), loading.warnings[0])
        let body = try XCTUnwrap(loaded.first?.flattenedRequests().first?.request.body)
        if case .binaryFile(let path, _, _) = body {
            XCTAssertEqual(path, "../outside.bin")
        } else {
            XCTFail("非法路径应保留引用不读入：\(body)")
        }
    }

    func testBinaryFileCodableShapeRoundTrip() throws {
        let body: RequestBody = .binaryFile(path: "files/abc.bin", byteCount: 1234, sha256: "deadbeef")
        let data = try JSONCoding.encode(body)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(json.contains("\"type\" : \"binary\""))
        XCTAssertTrue(json.contains("\"binaryFile\" : \"files/abc.bin\""))
        XCTAssertTrue(json.contains("\"byteCount\" : 1234"))
        XCTAssertTrue(json.contains("\"sha256\" : \"deadbeef\""))
        XCTAssertFalse(json.contains("\"base64\""))
        XCTAssertEqual(try JSONCoding.decode(RequestBody.self, from: data), body)

        // 旧形态（只有 base64）仍解码为 .binary
        let legacy = Data(#"{"type":"binary","base64":"AQID"}"#.utf8)
        XCTAssertEqual(try JSONCoding.decode(RequestBody.self, from: legacy), .binary(base64: "AQID"))
        // 未知类型回退 none
        XCTAssertEqual(try JSONCoding.decode(RequestBody.self, from: Data(#"{"type":"future"}"#.utf8)), .none)
    }

    // MARK: - 发送：编码器拿到完整字节

    func testBodyEncoderReadsFullBytesFromReferenceAndStreamsUpload() throws {
        let (root, store) = try makeProject()
        let data = makeBytes(48 * 1024, seed: 9)
        let sha = BinaryBodyStorage.sha256Hex(data)
        let collection = CollectionGroup(name: "二进制", items: [
            .request(APIRequest(name: "大文件", method: .post, url: "https://api.test/upload", body: .binary(data: data)))
        ])
        try store.save(collection: collection)
        let reference: RequestBody = .binaryFile(path: "files/\(sha).bin", byteCount: data.count, sha256: sha)
        let baseDirectory = root.appendingPathComponent(".trequest", isDirectory: true)

        // 内存编码
        let encoded = try XCTUnwrap(BodyEncoder.encode(reference, resolver: VariableResolver(), binaryFileBaseDirectory: baseDirectory))
        XCTAssertEqual(encoded.data, data)
        XCTAssertEqual(encoded.contentType, "application/octet-stream")

        // 上传编码：流式复制到临时文件
        let cache = makeTemporaryDirectory("cache")
        let output = try XCTUnwrap(BodyEncoder.encodeForUpload(
            reference, resolver: VariableResolver(), directory: cache, binaryFileBaseDirectory: baseDirectory
        ))
        let file = try XCTUnwrap(output.file)
        XCTAssertEqual(output.byteCount, data.count)
        XCTAssertEqual(output.contentType, "application/octet-stream")
        XCTAssertEqual(try file.readAll(), data, "落盘请求体内容与原始字节一致")
        file.deleteFile()

        // 没有项目目录 / 路径非法 → 明确错误
        XCTAssertThrowsError(try BodyEncoder.encode(reference, resolver: VariableResolver())) { error in
            guard case BodyEncoderError.binaryFileUnavailable(let path) = error else {
                return XCTFail("应为 binaryFileUnavailable，实际 \(error)")
            }
            XCTAssertEqual(path, "files/\(sha).bin")
        }
    }

    func testRequestPreparerResolvesBinaryFileAndHTTPUploadReceivesExactBytes() async throws {
        let (root, store) = try makeProject()
        let data = makeBytes(70 * 1024, seed: 21)
        let sha = BinaryBodyStorage.sha256Hex(data)
        let collection = CollectionGroup(name: "二进制", items: [
            .request(APIRequest(name: "大文件", method: .post, url: "https://api.test/upload", body: .binary(data: data)))
        ])
        try store.save(collection: collection)
        let reference: RequestBody = .binaryFile(path: "files/\(sha).bin", byteCount: data.count, sha256: sha)

        let server = try LocalHTTPTestServer { _ in
            LocalHTTPTestServer.Response(status: 200, headers: ["Content-Type": "text/plain"], body: Data("ok".utf8))
        }
        server.start()
        defer { server.stop() }
        let cache = makeTemporaryDirectory("cache")

        let request = APIRequest(name: "引用发送", method: .post, url: server.baseURL + "/upload", body: reference)
        // 没有项目目录 → 准备阶段明确报错（不发空 body）
        XCTAssertThrowsError(try RequestPreparer.prepare(request, resolver: VariableResolver(), bodyStorageDirectory: cache)) { error in
            guard case BodyEncoderError.binaryFileUnavailable = error else {
                return XCTFail("应为 binaryFileUnavailable，实际 \(error)")
            }
        }
        // 有项目目录 → 校验 sha 后流式落到请求体文件
        let preparation = try RequestPreparer.prepare(
            request,
            resolver: VariableResolver(),
            bodyStorageDirectory: cache,
            projectDirectory: root
        )
        XCTAssertTrue(preparation.isBodyFileBacked, "大二进制请求体应落盘（uploadTask fromFile）")
        XCTAssertEqual(preparation.bodyByteCount, data.count)
        XCTAssertEqual(preparation.headerValue(for: "Content-Type"), "application/octet-stream")

        let client = HTTPClient(
            configuration: .ephemeral,
            storageDirectory: makeTemporaryDirectory("responses")
        )
        let response = try await client.send(preparation, timeout: 30)
        XCTAssertEqual(response.statusCode, 200)
        let received = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(received.method, "POST")
        XCTAssertEqual(received.path, "/upload")
        XCTAssertEqual(received.body.count, data.count, "本地 HTTP 服务收到的字节数一致")
        XCTAssertEqual(received.body, data, "本地 HTTP 服务收到的内容一致")
        XCTAssertEqual(received.headers["content-length"], "\(data.count)")

        // 加载路径（ProjectStore 已还原成 .binary(base64:)）发送同样拿到完整字节
        var loading = store
        let hydrated = try XCTUnwrap(loading.listCollections().first?.flattenedRequests().first?.request.body)
        XCTAssertEqual(hydrated, .binary(data: data))
        let hydratedPrep = try RequestPreparer.prepare(
            APIRequest(name: "内联发送", method: .post, url: server.baseURL + "/upload", body: hydrated),
            resolver: VariableResolver(),
            bodyStorageDirectory: cache,
            projectDirectory: root
        )
        let response2 = try await client.send(hydratedPrep, timeout: 30)
        XCTAssertEqual(response2.statusCode, 200)
        XCTAssertEqual(server.requests.last?.body, data)
    }

    // MARK: - 孤儿清理

    func testCleanupOrphanBinaryFilesRemovesOnlyUnreferenced() throws {
        let (root, store) = try makeProject()
        let dataA = makeBytes(20 * 1024, seed: 1)
        let dataB = makeBytes(20 * 1024, seed: 2)
        let shaA = BinaryBodyStorage.sha256Hex(dataA)
        let shaB = BinaryBodyStorage.sha256Hex(dataB)
        let collectionA = CollectionGroup(name: "A", items: [
            .request(APIRequest(name: "a", method: .post, url: "https://api.test/a", body: .binary(data: dataA)))
        ])
        let collectionB = CollectionGroup(name: "B", items: [
            .request(APIRequest(name: "b", method: .post, url: "https://api.test/b", body: .binary(data: dataB)))
        ])
        try store.save(collection: collectionA)
        try store.save(collection: collectionB)
        XCTAssertEqual(binaryFiles(in: root), ["\(shaA).bin", "\(shaB).bin"].sorted())

        // 删掉集合 B：文件不立即删（孤儿），cleanup 才回收
        try store.delete(collectionID: collectionB.id)
        XCTAssertEqual(binaryFiles(in: root).count, 2, "删除集合不立即删文件")
        let removed = store.cleanupOrphanBinaryFiles()
        XCTAssertEqual(removed, ["\(shaB).bin"])
        XCTAssertEqual(binaryFiles(in: root), ["\(shaA).bin"], "被引用的文件保留")
        XCTAssertEqual(store.cleanupOrphanBinaryFiles(), [], "再清一次没有孤儿")

        // 集合文件坏了：放弃清理（宁可不删也不误删）
        let collectionC = CollectionGroup(name: "C", items: [
            .request(APIRequest(name: "c", method: .post, url: "https://api.test/c", body: .binary(data: makeBytes(20 * 1024, seed: 7))))
        ])
        try store.save(collection: collectionC)
        try store.delete(collectionID: collectionC.id)
        try Data("{ not json".utf8).write(to: root.appendingPathComponent("collections/broken.json"))
        XCTAssertEqual(store.cleanupOrphanBinaryFiles(), [], "有集合文件解析失败时不做清理")
        XCTAssertEqual(binaryFiles(in: root).count, 2, "孤儿文件仍在（保守）")
    }

    // MARK: - 导出 / 代码生成 / cURL 行为

    func testExportersHandleBinaryFileReference() throws {
        let data = makeBytes(20 * 1024)
        let sha = BinaryBodyStorage.sha256Hex(data)
        let body: RequestBody = .binaryFile(path: "files/\(sha).bin", byteCount: data.count, sha256: sha)
        let request = APIRequest(name: "引用二进制", method: .post, url: "https://api.test/bin", body: body)

        let curl = CurlGenerator.generateDetailed(request)
        XCTAssertTrue(curl.warnings.contains { $0.contains("项目文件引用") }, "\(curl.warnings)")
        XCTAssertTrue(curl.command.contains("--data-binary"), curl.command)
        XCTAssertTrue(curl.command.contains("files/\(sha).bin"), curl.command)

        let code = CodeGenerator.generateDetailed(language: .swift, request: request)
        XCTAssertTrue(code.warnings.contains { $0.contains("二进制请求体") }, "\(code.warnings)")
        XCTAssertTrue(code.snippet.contains("body.bin"), "代码里用文件占位注释，不内联数据")

        let export = OpenAPIExporter.export(collection: CollectionGroup(name: "c", items: [.request(request)]))
        XCTAssertTrue(export.warnings.contains { $0.contains("项目文件引用") }, "\(export.warnings)")
        XCTAssertNil(OpenAPIJSON.parse(export.json).error, "导出的 JSON 必须合法")
        XCTAssertTrue(export.json.contains("\"format\": \"binary\"") || export.json.contains("\"format\":\"binary\""),
                      "OpenAPI 里仍是 binary 占位：\(export.json.prefix(400))")
        XCTAssertFalse(export.json.contains(String(data.base64EncodedString().prefix(64))), "OpenAPI 导出不含二进制数据")
    }

    // MARK: - 模板 / 目录

    func testProjectLayoutIncludesBinaryFilesDirectoryAndGitignore() throws {
        let root = makeTemporaryDirectory("layout")
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        var isDirectory: ObjCBool = false
        let filesDir = root.appendingPathComponent(".trequest/files")
        XCTAssertTrue(FileManager.default.fileExists(atPath: filesDir.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertEqual(store.binaryFilesDirectoryURL.standardizedFileURL.path, filesDir.standardizedFileURL.path)
        let gitignore = try String(contentsOf: root.appendingPathComponent(".gitignore"), encoding: .utf8)
        XCTAssertTrue(gitignore.contains(".trequest/"), ".trequest/files 已被 .trequest/ 规则忽略")
    }
}
