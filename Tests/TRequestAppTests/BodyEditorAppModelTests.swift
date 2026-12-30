import XCTest
import TRequestCore
@testable import TRequestApp

/// AppModel 的请求体草稿模型：各类型（无 / JSON / 文本 / 表单 / multipart / 二进制）载入、切换、
/// 编辑、落盘往返与二进制文件读取。全部在临时目录里跑，不弹窗口 / 面板、不连网络。
@MainActor
final class BodyEditorAppModelTests: XCTestCase {

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-app-body-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func openEmptyProject(_ root: URL) -> AppModel {
        let model = AppModel()
        model.openOrCreateProject(at: root)
        return model
    }

    /// 预置若干请求的项目（用于测试载入已有请求体的映射）。
    private func openProject(_ root: URL, requests: [APIRequest]) throws -> AppModel {
        let store = try ProjectStore.createProject(at: root, name: "body-test", initGit: false)
        try store.save(collection: CollectionGroup(name: "集合", items: requests.map { .request($0) }))
        let model = AppModel()
        model.openOrCreateProject(at: root)
        return model
    }

    /// 轮询等待（自动保存防抖 600ms）。
    private func waitUntil(timeout: TimeInterval = 3, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func makeTempFile(named name: String, bytes: [UInt8], in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    // MARK: - 载入已有请求：RequestBody → 草稿字段

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    func testLoadDraftMapsRawBodiesToJSONOrTextAndKeepsContentType() throws {
        let root = makeTemporaryDirectory()
        let jsonRequest = APIRequest(name: "JSON 请求", method: .post, url: "https://x.example/j",
                                     body: .raw(text: #"{"a":1}"#, contentType: "application/json"))
        let textRequest = APIRequest(name: "HTML 请求", method: .post, url: "https://x.example/t",
                                     body: .raw(text: "<p>hi</p>", contentType: "text/html; charset=utf-8"))
        let model = try openProject(root, requests: [jsonRequest, textRequest])

        model.selectOnly(jsonRequest.id)
        XCTAssertEqual(model.draftBodyKind, .json)
        XCTAssertEqual(model.draftBodyText, #"{"a":1}"#)
        XCTAssertEqual(model.draftBody(), .raw(text: #"{"a":1}"#, contentType: "application/json"))
        // 其他类型缓冲是空的（不串上一条请求）
        XCTAssertTrue(model.draftFormItems.isEmpty)
        XCTAssertTrue(model.draftMultipartParts.isEmpty)
        XCTAssertEqual(model.draftBinaryBase64, "")

        model.selectOnly(textRequest.id)
        XCTAssertEqual(model.draftBodyKind, .text)
        XCTAssertEqual(model.draftBodyText, "<p>hi</p>")
        XCTAssertEqual(model.draftTextContentType, "text/html; charset=utf-8", "非 JSON 的 raw Content-Type 载入后原样保留")
        XCTAssertEqual(model.draftRequest().body, .raw(text: "<p>hi</p>", contentType: "text/html; charset=utf-8"),
                       "保存回去不把 Content-Type 改成 text/plain")
    }

    func testLoadDraftMapsFormMultipartAndBinaryIntoEditableFields() throws {
        let root = makeTemporaryDirectory()
        let formItems = [
            KeyValueItem(key: "name", value: "alice"),
            KeyValueItem(key: "skip", value: "x", enabled: false)
        ]
        let parts: [MultipartPart] = [
            .text(name: "note", value: "hi"),
            .file(name: "file", path: "/tmp/a.png", contentType: "image/png")
        ]
        let binaryData = Data([0x00, 0x01, 0xFF, 0x41])
        let formRequest = APIRequest(name: "表单", method: .post, url: "https://x.example/f", body: .formUrlEncoded(formItems))
        let multipartRequest = APIRequest(name: "分片", method: .post, url: "https://x.example/m", body: .multipart(parts))
        let binaryRequest = APIRequest(name: "二进制", method: .post, url: "https://x.example/b", body: .binary(data: binaryData))
        let model = try openProject(root, requests: [formRequest, multipartRequest, binaryRequest])

        model.selectOnly(formRequest.id)
        XCTAssertEqual(model.draftBodyKind, .form)
        XCTAssertEqual(model.draftFormItems, formItems)
        XCTAssertEqual(model.draftBody(), .formUrlEncoded(formItems), "启停用的行也原样保留")

        model.selectOnly(multipartRequest.id)
        XCTAssertEqual(model.draftBodyKind, .multipart)
        XCTAssertEqual(model.draftMultipartParts.map(\.kind), [.text, .file])
        XCTAssertEqual(model.draftMultipartParts[0].name, "note")
        XCTAssertEqual(model.draftMultipartParts[0].value, "hi")
        XCTAssertEqual(model.draftMultipartParts[1].name, "file")
        XCTAssertEqual(model.draftMultipartParts[1].path, "/tmp/a.png")
        XCTAssertEqual(model.draftMultipartParts[1].contentType, "image/png")
        XCTAssertEqual(model.draftBody(), .multipart(parts))

        model.selectOnly(binaryRequest.id)
        XCTAssertEqual(model.draftBodyKind, .binary)
        XCTAssertEqual(model.draftBinaryBase64, binaryData.base64EncodedString())
        XCTAssertEqual(model.draftBinaryByteCount, binaryData.count)
        XCTAssertEqual(model.draftBody(), .binary(data: binaryData))
        XCTAssertTrue(model.draftBinaryFileName.isEmpty, "文件名不进模型，重新载入后为空")
    }

    // MARK: - 类型切换：各自缓冲保留、空类型 = none

    func testSwitchingKindKeepsEachTypeBufferAndEmptyKindsProduceNone() {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        model.newRequest()

        // 新请求默认无请求体；每种类型在没填内容时都按 none 发
        XCTAssertEqual(model.draftBodyKind, .none)
        XCTAssertEqual(model.draftBody(), .none)
        for kind in DraftBodyKind.allCases {
            model.draftBodyKind = kind
            XCTAssertEqual(model.draftBody(), .none, "空的 \(kind.title) 类型应当没有请求体")
        }

        // JSON 与文本共用文字缓冲：互切不丢字
        model.draftBodyKind = .json
        model.draftBodyText = #"{"a":1}"#
        XCTAssertEqual(model.draftBody(), .raw(text: #"{"a":1}"#, contentType: "application/json"))
        model.draftBodyKind = .text
        XCTAssertEqual(model.draftBodyText, #"{"a":1}"#)
        XCTAssertEqual(model.draftBody(), .raw(text: #"{"a":1}"#, contentType: "text/plain"))
        model.draftTextContentType = "text/csv"
        XCTAssertEqual(model.draftBody(), .raw(text: #"{"a":1}"#, contentType: "text/csv"))
        model.draftTextContentType = "   "
        XCTAssertEqual(model.draftBody(), .raw(text: #"{"a":1}"#, contentType: "text/plain"),
                       "Content-Type 留空回退 text/plain")

        // 切到表单 / multipart / 二进制再切回来：前一种类型的内容都还在
        model.draftBodyKind = .form
        XCTAssertTrue(model.draftFormItems.isEmpty)
        let formItem = KeyValueItem(key: "k", value: "v")
        model.draftFormItems = [formItem]
        model.draftBodyKind = .multipart
        XCTAssertTrue(model.draftMultipartParts.isEmpty)
        model.draftMultipartParts = [DraftMultipartPart(kind: .text, name: "n", value: "v")]
        model.draftBodyKind = .binary
        XCTAssertEqual(model.draftBinaryBase64, "")
        model.draftBinaryBase64 = Data("abc".utf8).base64EncodedString()
        model.draftBodyKind = .none
        XCTAssertEqual(model.draftBody(), .none)

        model.draftBodyKind = .json
        XCTAssertEqual(model.draftBodyText, #"{"a":1}"#)
        XCTAssertEqual(model.draftBody(), .raw(text: #"{"a":1}"#, contentType: "application/json"))
        model.draftBodyKind = .form
        XCTAssertEqual(model.draftBody(), .formUrlEncoded([formItem]))
        model.draftBodyKind = .multipart
        XCTAssertEqual(model.draftBody(), .multipart([.text(name: "n", value: "v")]))
        model.draftBodyKind = .binary
        XCTAssertEqual(model.draftBody(), .binary(base64: Data("abc".utf8).base64EncodedString()))
    }

    // MARK: - 表单 / multipart 行编辑

    func testFormItemsConvertToFormUrlEncodedAndEncoderSkipsDisabledRows() throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        model.newRequest()
        model.draftBodyKind = .form
        model.draftFormItems = [
            KeyValueItem(key: "name", value: "alice smith"),
            KeyValueItem(key: "skip", value: "off", enabled: false),
            KeyValueItem(key: "  ", value: "no-key")
        ]
        guard case .formUrlEncoded(let items) = model.draftBody() else {
            return XCTFail("应该是 formUrlEncoded")
        }
        XCTAssertEqual(items.count, 3, "空行 / 禁用的行也存进模型，方便再次编辑")

        let encoded = try XCTUnwrap(BodyEncoder.encode(model.draftBody(), resolver: VariableResolver()))
        XCTAssertEqual(String(decoding: encoded.data, as: UTF8.self), "name=alice%20smith")
        XCTAssertEqual(encoded.contentType, "application/x-www-form-urlencoded; charset=utf-8")
    }

    func testMultipartPartsConvertToModelAndNormalizeOptionalContentType() {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        model.newRequest()
        model.draftBodyKind = .multipart
        model.draftMultipartParts = [
            DraftMultipartPart(kind: .text, name: "note", value: "hi"),
            DraftMultipartPart(kind: .file, name: "file", path: "/tmp/a.png", contentType: " image/png "),
            DraftMultipartPart(kind: .file, name: "raw", path: "/tmp/b.bin", contentType: "   "),
            DraftMultipartPart(kind: .file, name: "empty", path: "")
        ]
        XCTAssertEqual(model.draftBody(), .multipart([
            .text(name: "note", value: "hi"),
            .file(name: "file", path: "/tmp/a.png", contentType: "image/png"),
            .file(name: "raw", path: "/tmp/b.bin", contentType: nil),
            .file(name: "empty", path: "", contentType: nil)
        ]), "Content-Type 空白归成 nil（交给编码器按扩展名猜）；没填完的行也原样保留")

        // DraftMultipartPart ↔ MultipartPart 往返（行 id 不参与模型，比较其余字段）
        for part in model.draftMultipartParts {
            let roundTripped = DraftMultipartPart(part.multipartPart)
            XCTAssertNotEqual(roundTripped.id, part.id, "从模型还原等于新起一行")
            XCTAssertEqual(roundTripped.kind, part.kind)
            XCTAssertEqual(roundTripped.name, part.name)
            XCTAssertEqual(roundTripped.value, part.kind == .text ? part.value : "")
            XCTAssertEqual(roundTripped.path, part.kind == .file ? part.path : "")
            XCTAssertEqual(roundTripped.contentType, part.kind == .file
                           ? part.contentType.trimmingCharacters(in: .whitespaces)
                           : "")
        }
    }

    func testMultipartIssueHintsFlagIncompleteRowsButAllowVariables() throws {
        let root = makeTemporaryDirectory()
        let existing = try makeTempFile(named: "ok.png", bytes: [1, 2, 3], in: root)

        XCTAssertEqual(BodyEditorSupport.multipartIssue(for: DraftMultipartPart(kind: .text, name: "note", value: "hi")), nil)
        XCTAssertEqual(BodyEditorSupport.multipartIssue(for: DraftMultipartPart(kind: .text, name: "  ", value: "hi")),
                       "字段名（name）是空的")
        XCTAssertEqual(BodyEditorSupport.multipartIssue(for: DraftMultipartPart(kind: .file, name: "", path: "/tmp/x")),
                       "字段名（name）是空的")
        XCTAssertEqual(BodyEditorSupport.multipartIssue(for: DraftMultipartPart(kind: .file, name: "f", path: "")),
                       "没填文件路径")
        let missing = BodyEditorSupport.multipartIssue(for: DraftMultipartPart(kind: .file, name: "f", path: "/no/such/file.png"))
        XCTAssertEqual(missing, "文件不存在：/no/such/file.png")
        XCTAssertNil(BodyEditorSupport.multipartIssue(for: DraftMultipartPart(kind: .file, name: "f", path: existing.path)))
        XCTAssertNil(BodyEditorSupport.multipartIssue(for: DraftMultipartPart(kind: .file, name: "f", path: "{{dir}}/a.png")),
                     "含 {{变量}} 的路径不在编辑期检查文件存在性")
    }

    // MARK: - 保存 / 重新打开往返（JSON 编码）

    func testMultipartAndFormBodiesSurviveSaveAndReopen() throws {
        let root = makeTemporaryDirectory()
        let fileURL = try makeTempFile(named: "pic.png", bytes: [9, 8, 7], in: root)
        let model = openEmptyProject(root)
        model.newRequest()
        model.draftName = "上传"
        model.draftBodyKind = .multipart
        model.draftMultipartParts = [
            DraftMultipartPart(kind: .text, name: "note", value: "hi"),
            DraftMultipartPart(kind: .file, name: "file", path: fileURL.path, contentType: "image/png")
        ]
        model.saveDraft()

        // 落盘 JSON 里确实是 multipart 结构
        let collectionFile = root.appendingPathComponent("collections/\(model.collections[0].id.uuidString).json")
        let jsonText = try String(contentsOf: collectionFile, encoding: .utf8)
        XCTAssertTrue(jsonText.contains(#""type" : "multipart""#), String(jsonText.prefix(400)))
        XCTAssertTrue(jsonText.contains(#""type" : "file""#))
        let decoded = try JSONCoding.decode(CollectionGroup.self, from: Data(contentsOf: collectionFile))
        let savedRequest = try XCTUnwrap(decoded.request(withID: model.draftID))
        XCTAssertEqual(savedRequest.body, .multipart([
            .text(name: "note", value: "hi"),
            .file(name: "file", path: fileURL.path, contentType: "image/png")
        ]))

        // 新 AppModel 打开项目：草稿载入成可编辑的 multipart 行
        let reopened = openEmptyProject(root)
        reopened.selectOnly(model.draftID)
        XCTAssertEqual(reopened.draftName, "上传")
        XCTAssertEqual(reopened.draftBodyKind, .multipart)
        XCTAssertEqual(reopened.draftMultipartParts.count, 2)
        XCTAssertEqual(reopened.draftMultipartParts[0].kind, .text)
        XCTAssertEqual(reopened.draftMultipartParts[0].name, "note")
        XCTAssertEqual(reopened.draftMultipartParts[0].value, "hi")
        XCTAssertEqual(reopened.draftMultipartParts[1].kind, .file)
        XCTAssertEqual(reopened.draftMultipartParts[1].path, fileURL.path)
        XCTAssertEqual(reopened.draftMultipartParts[1].contentType, "image/png")
        XCTAssertEqual(reopened.draftRequest().body, savedRequest.body)

        // 再改成表单保存：JSON 里切到 formUrlEncoded
        reopened.draftBodyKind = .form
        let formItem = KeyValueItem(key: "a", value: "1")
        reopened.draftFormItems = [formItem]
        reopened.saveDraft()
        let afterFormText = try String(contentsOf: collectionFile, encoding: .utf8)
        XCTAssertTrue(afterFormText.contains(#""type" : "formUrlEncoded""#), String(afterFormText.prefix(400)))
        let third = openEmptyProject(root)
        third.selectOnly(model.draftID)
        XCTAssertEqual(third.draftBodyKind, .form)
        XCTAssertEqual(third.draftBody(), .formUrlEncoded([formItem]))
    }

    // MARK: - 二进制文件

    func testBinaryLoadFileReadsBase64AndReportsSizeAndFileName() async throws {
        let root = makeTemporaryDirectory()
        let bytes: [UInt8] = [0x00, 0x01, 0x02, 0xFF, 0x41, 0x42]
        let fileURL = try makeTempFile(named: "data.bin", bytes: bytes, in: root)
        let model = openEmptyProject(root)
        model.newRequest()
        model.draftBodyKind = .binary

        await model.loadBinaryFile(at: fileURL)

        let expected = Data(bytes)
        XCTAssertEqual(model.draftBinaryBase64, expected.base64EncodedString())
        XCTAssertEqual(model.draftBinaryFileName, "data.bin")
        XCTAssertEqual(model.draftBinaryByteCount, bytes.count)
        XCTAssertNil(model.draftBinaryError)
        XCTAssertFalse(model.draftBinaryLoading)
        XCTAssertEqual(model.draftBody(), .binary(base64: expected.base64EncodedString()))
        XCTAssertEqual(model.draftVariableHint, nil, "二进制 base64 不参与变量扫描")

        let encoded = try XCTUnwrap(BodyEncoder.encode(model.draftBody(), resolver: VariableResolver()))
        XCTAssertEqual(encoded.data, expected, "base64 解码回原始字节")
        XCTAssertEqual(encoded.contentType, "application/octet-stream")

        // 保存再重新打开：base64 往返一致，文件名不落盘
        model.draftName = "二进制"
        model.saveDraft()
        let reopened = openEmptyProject(root)
        reopened.selectOnly(model.draftID)
        XCTAssertEqual(reopened.draftBodyKind, .binary)
        XCTAssertEqual(reopened.draftBinaryBase64, expected.base64EncodedString())
        XCTAssertEqual(reopened.draftBinaryByteCount, bytes.count)
        XCTAssertEqual(reopened.draftBinaryFileName, "")
        XCTAssertEqual(reopened.draftBody(), .binary(base64: expected.base64EncodedString()))
    }

    func testBinaryFileReaderEnforcesSizeLimitAndEmptyFile() throws {
        let root = makeTemporaryDirectory()
        let fiveBytes = try makeTempFile(named: "five.bin", bytes: [1, 2, 3, 4, 5], in: root)
        let empty = try makeTempFile(named: "empty.bin", bytes: [], in: root)

        guard case .tooLarge(let name, let size, let limit) = BodyEditorSupport.loadBinaryFile(at: fiveBytes, maxBytes: 4) else {
            return XCTFail("5 字节超过 4 字节上限应该被拒绝")
        }
        XCTAssertEqual(name, "five.bin")
        XCTAssertEqual(size, 5)
        XCTAssertEqual(limit, 4)

        guard case .loaded(let base64, _, let byteCount) = BodyEditorSupport.loadBinaryFile(at: fiveBytes, maxBytes: 5) else {
            return XCTFail("刚好在上限内应该能读")
        }
        XCTAssertEqual(base64, Data([1, 2, 3, 4, 5]).base64EncodedString())
        XCTAssertEqual(byteCount, 5)

        guard case .unreadable(_, let emptyMessage) = BodyEditorSupport.loadBinaryFile(at: empty) else {
            return XCTFail("空文件应该报不可用")
        }
        XCTAssertTrue(emptyMessage.contains("0 字节"), emptyMessage)

        guard case .unreadable(_, let missingMessage) = BodyEditorSupport.loadBinaryFile(at: root.appendingPathComponent("nope.bin")) else {
            return XCTFail("不存在的文件应该报不可用")
        }
        XCTAssertEqual(missingMessage, "文件不存在")
        XCTAssertEqual(AppModel.binaryFileSizeLimit, 20 * 1024 * 1024)
        XCTAssertEqual(BodyEditorSupport.binaryFileSizeLimit, AppModel.binaryFileSizeLimit)
    }

    func testBinaryLoadFailureSetsInlineErrorAndKeepsExistingData() async throws {
        let root = makeTemporaryDirectory()
        let good = try makeTempFile(named: "good.bin", bytes: [7, 7], in: root)
        let empty = try makeTempFile(named: "empty.bin", bytes: [], in: root)
        let model = openEmptyProject(root)
        model.newRequest()
        model.draftBodyKind = .binary
        await model.loadBinaryFile(at: good)
        let firstBase64 = model.draftBinaryBase64
        XCTAssertEqual(firstBase64, Data([7, 7]).base64EncodedString())

        await model.loadBinaryFile(at: root.appendingPathComponent("missing.bin"))
        XCTAssertNotNil(model.draftBinaryError)
        XCTAssertTrue(model.draftBinaryError?.contains("读不了文件") == true)
        XCTAssertTrue(model.draftBinaryError?.contains("文件不存在") == true)
        XCTAssertEqual(model.draftBinaryBase64, firstBase64, "失败不动已有的二进制内容")
        XCTAssertEqual(model.draftBinaryFileName, "good.bin")
        XCTAssertFalse(model.draftBinaryLoading)

        await model.loadBinaryFile(at: empty)
        XCTAssertTrue(model.draftBinaryError?.contains("0 字节") == true)
        XCTAssertEqual(model.draftBinaryBase64, firstBase64)

        // 成功读取会清掉旧错误
        await model.loadBinaryFile(at: good)
        XCTAssertNil(model.draftBinaryError)
        XCTAssertEqual(model.draftBinaryBase64, firstBase64)
    }

    func testClearBinaryFileResetsFieldsAndBody() async throws {
        let root = makeTemporaryDirectory()
        let fileURL = try makeTempFile(named: "x.bin", bytes: [1], in: root)
        let model = openEmptyProject(root)
        model.newRequest()
        model.draftBodyKind = .binary
        await model.loadBinaryFile(at: fileURL)
        XCTAssertNotEqual(model.draftBody(), .none)

        model.clearBinaryFile()
        XCTAssertEqual(model.draftBinaryBase64, "")
        XCTAssertEqual(model.draftBinaryFileName, "")
        XCTAssertNil(model.draftBinaryError)
        XCTAssertEqual(model.draftBinaryByteCount, 0)
        XCTAssertEqual(model.draftBody(), .none)
    }

    func testBase64DecodedByteCountToleratesWhitespaceAndInvalidInput() {
        let base64 = Data(repeating: 0xAB, count: 1000).base64EncodedString()
        XCTAssertEqual(BodyEditorSupport.base64DecodedByteCount(base64), 1000)
        XCTAssertEqual(BodyEditorSupport.base64DecodedByteCount(base64 + "\n"), 1000)
        XCTAssertEqual(BodyEditorSupport.base64DecodedByteCount("  "), 0)
        XCTAssertEqual(BodyEditorSupport.base64DecodedByteCount("!!!not-base64!!!"), 0)
        XCTAssertEqual(BodyEditorSupport.formatByteCount(0), "0 B")
        XCTAssertEqual(BodyEditorSupport.formatByteCount(1023), "1023 B")
        XCTAssertEqual(BodyEditorSupport.formatByteCount(1536), "1.5 KB")
        XCTAssertEqual(BodyEditorSupport.formatByteCount(20 * 1024 * 1024), "20.0 MB")
    }

    /// Q4：字节数是「数有效字符」算出来的（不真的解码），按下面这张**固定表**断言（不跟 `Data(base64Encoded:)` 比）。
    ///
    /// 为什么不用 `Data(base64Encoded:options: [.ignoreUnknownCharacters])?.count` 当参照：它的结果随 Foundation 版本变。
    /// 本机 macOS 27 / Xcode 27：`"YQ==YQ=="` → 1、`"YQ==="` → 1、`"YQ==YWJj"` → 1（补位处就停，跟本实现一致）；
    /// GitHub runner 的 macOS 15.8 / Xcode 16.4（Swift 6.1.2）：同样输入 → 4 / 0 / 6（补位后还接着吃）。
    /// 两种都说得通（都是畸形 base64），所以这里把本实现的语义钉死：补位处停、有效字符数不是 4 的倍数算 0。
    func testBase64DecodedByteCountMatchesDataDecodingForAssortedInputs() {
        let expected: [(input: String, bytes: Int)] = [
            ("", 0), (" ", 0), ("  ", 0),
            ("YQ==", 1), ("YQ", 0), ("YWI=", 2), ("YWI", 0),
            ("YWJj", 3), ("YWJj\n", 3), ("!!!not-base64!!!", 0),
            ("YQ==YQ==", 1), ("YQ==\n", 1), ("YWJjZA==", 4), ("YWJjZA", 0),
            ("Y", 0), ("YWJjZ", 0), ("YQ=", 0), ("YQ===", 1),
            ("YWJj YWJj", 6), ("-_-_", 0), ("YQ==YWJj", 1),
            (Data(repeating: 0xAB, count: 1000).base64EncodedString(), 1000),
            (Data(repeating: 0x00, count: 3).base64EncodedString(), 3),
            (Data(repeating: 0x7F, count: 2).base64EncodedString(), 2)
        ]
        for entry in expected {
            XCTAssertEqual(BodyEditorSupport.base64DecodedByteCount(entry.input), entry.bytes, "输入：\(entry.input.debugDescription)")
        }
        // 大输入也只扫字符、不解码（20 MB base64 的结果与固定规则一致即可；耗时留给基准）
        let big = Data(repeating: 0x5A, count: 300_000).base64EncodedString()
        XCTAssertEqual(BodyEditorSupport.base64DecodedByteCount(big), 300_000)
    }

    /// Q4：草稿的二进制字节数是缓存值——`draftBinaryBase64` 赋值 / 载入 / 清空时更新，视图直接读，不在 body 里解码。
    func testDraftBinaryByteCountIsCachedAndFollowsBase64Changes() async throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        model.newRequest()
        model.draftBodyKind = .binary
        XCTAssertEqual(model.draftBinaryByteCount, 0)

        model.draftBinaryBase64 = Data(repeating: 0xAB, count: 1000).base64EncodedString()
        XCTAssertEqual(model.draftBinaryByteCount, 1000, "赋值后立刻有缓存值（不需要每次再解码）")

        model.draftBinaryBase64 = ""
        XCTAssertEqual(model.draftBinaryByteCount, 0, "清空后缓存归零")

        // 读文件：字节数跟着更新
        let file = root.appendingPathComponent("blob.bin")
        try Data(repeating: 0x01, count: 4096).write(to: file)
        await model.loadBinaryFile(at: file)
        XCTAssertEqual(model.draftBinaryByteCount, 4096)
        XCTAssertEqual(model.draftBody(), .binary(base64: model.draftBinaryBase64))

        // 清掉文件
        model.clearBinaryFile()
        XCTAssertEqual(model.draftBinaryByteCount, 0)
        XCTAssertEqual(model.draftBody(), .none)

        // 带首尾空白的 base64：draftBody 仍会裁掉（语义不变）
        model.draftBinaryBase64 = "  " + Data("abc".utf8).base64EncodedString() + "\n"
        XCTAssertEqual(model.draftBinaryByteCount, 3)
        XCTAssertEqual(model.draftBody(), .binary(base64: Data("abc".utf8).base64EncodedString()))

        // 只有空白：按「没有请求体」处理
        model.draftBinaryBase64 = " \n\t "
        XCTAssertEqual(model.draftBinaryByteCount, 0)
        XCTAssertEqual(model.draftBody(), .none)
    }

    // MARK: - 大二进制文件引用（P0-E）：引用不可用时草稿保留引用

    func testUnavailableBinaryFileReferenceIsKeptInDraftAndOnSave() throws {
        let root = makeTemporaryDirectory()
        let data = Data(repeating: 0x7A, count: 20_000)
        let sha = BinaryBodyStorage.sha256Hex(data)
        let request = APIRequest(name: "缺文件二进制", method: .post, url: "https://api.test/bin",
                                 body: .binary(data: data))
        let store = try ProjectStore.createProject(at: root, name: "binary-test", initGit: false)
        let collection = CollectionGroup(name: "集合", items: [.request(request)])
        try store.save(collection: collection)
        // 删掉 .trequest/files/<sha>.bin：加载时校验失败 → 保留 .binaryFile 引用
        let binURL = root.appendingPathComponent(".trequest/files/\(sha).bin")
        try FileManager.default.removeItem(at: binURL)

        let model = AppModel()
        model.openOrCreateProject(at: root)
        XCTAssertTrue(model.warnings.contains { $0.contains("二进制请求体文件缺失") }, "\(model.warnings)")

        model.selectOnly(request.id)
        XCTAssertEqual(model.draftBodyKind, .binary)
        let expectedRef: RequestBody = .binaryFile(path: "files/\(sha).bin", byteCount: data.count, sha256: sha)
        XCTAssertEqual(model.draftBody(), expectedRef, "不可用引用原样保留，不悄悄清成 none")
        XCTAssertEqual(model.draftBinaryByteCount, data.count)
        XCTAssertEqual(model.draftBinaryFileRef, expectedRef)

        // 保存后集合 JSON 仍带引用（不丢）
        model.saveDraft()
        let jsonText = try String(contentsOf: root.appendingPathComponent("collections/\(collection.id.uuidString).json"),
                                  encoding: .utf8)
        XCTAssertTrue(jsonText.contains("\"binaryFile\" : \"files/\(sha).bin\""), String(jsonText.prefix(400)))
        XCTAssertFalse(jsonText.contains("\"base64\""))

        // 文件恢复后重新打开：校验通过 → 正常读回字节
        try data.write(to: binURL)
        let reopened = AppModel()
        reopened.openOrCreateProject(at: root)
        XCTAssertFalse(reopened.warnings.contains { $0.contains("二进制请求体") }, "\(reopened.warnings)")
        reopened.selectOnly(request.id)
        XCTAssertEqual(reopened.draftBody(), .binary(data: data))
    }

    // MARK: - 自动保存 / 变量提示

    func testBodyEditsAutosaveToProjectFile() async throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        model.newRequest()
        model.draftName = "表单请求"
        model.draftBodyKind = .form
        let formItem = KeyValueItem(key: "a", value: "1")
        model.draftFormItems = [formItem]
        // 单元测试里没有视图的 onChange，手动触发（视图里各 draft 字段的 onChange 都调它）
        model.scheduleAutosave()

        let expected: RequestBody = .formUrlEncoded([formItem])
        let saved = await waitUntil {
            model.collections.first?.request(withID: model.draftID)?.body == expected
        }
        XCTAssertTrue(saved, "自动保存应把表单请求体写回集合")

        let reopened = openEmptyProject(root)
        reopened.selectOnly(model.draftID)
        XCTAssertEqual(reopened.draftBodyKind, .form)
        XCTAssertEqual(reopened.draftBody(), expected)
    }

    func testDraftVariableHintScansFormAndMultipartBodies() {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        model.newRequest()

        model.draftBodyKind = .form
        model.draftFormItems = [KeyValueItem(key: "token", value: "{{formVar}}")]
        model.refreshVariableHintNow()
        XCTAssertEqual(model.draftVariableHint?.contains("formVar"), true, String(describing: model.draftVariableHint))

        model.draftBodyKind = .multipart
        model.draftMultipartParts = [
            DraftMultipartPart(kind: .text, name: "note", value: "{{partVar}}"),
            DraftMultipartPart(kind: .file, name: "f", path: "{{fileDir}}/a.png")
        ]
        model.refreshVariableHintNow()
        let hint = model.draftVariableHint ?? ""
        XCTAssertTrue(hint.contains("partVar"), hint)
        XCTAssertTrue(hint.contains("fileDir"), hint)

        model.draftBodyKind = .binary
        model.draftBinaryBase64 = Data("{{notAVariable}}".utf8).base64EncodedString()
        model.refreshVariableHintNow()
        XCTAssertNil(model.draftVariableHint, "二进制 base64 不做变量扫描")
    }
}
