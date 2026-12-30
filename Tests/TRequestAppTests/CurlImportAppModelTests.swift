import XCTest
import TRequestCore
@testable import TRequestApp

/// AppModel 里的 cURL 行为：导入（落到哪个集合、选中、提示透传）、复制为 cURL（当前环境解析）、
/// 以及导入的 multipart 请求体在草稿自动保存时不被冲掉。全部在临时目录里跑，不弹窗口、不碰剪贴板。
@MainActor
final class CurlImportAppModelTests: XCTestCase {

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-app-curl-tests-\(UUID().uuidString)", isDirectory: true)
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

    // MARK: - 导入

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    func testImportCreatesDefaultCollectionWhenProjectHasNoCollections() throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        XCTAssertTrue(model.collections.isEmpty)

        let outcome = model.importCurl("curl 'https://api.example.com/v1/users'")
        guard case .imported(let requestID, let requestName, let collectionName, let warnings) = outcome else {
            return XCTFail("应该导入成功：\(outcome)")
        }
        XCTAssertEqual(requestName, "api.example.com/v1/users")
        XCTAssertEqual(collectionName, "默认集合")
        XCTAssertTrue(warnings.isEmpty)
        XCTAssertEqual(model.collections.map(\.name), ["默认集合"])
        XCTAssertEqual(model.collections[0].items.count, 1)
        XCTAssertEqual(model.collections[0].items[0].request?.id, requestID)

        // 导入后选中它、编辑器切到它
        XCTAssertEqual(model.primaryRequestID, requestID)
        XCTAssertEqual(model.selectedRequestIDs, [requestID])
        XCTAssertTrue(model.draftIsPersisted)
        XCTAssertEqual(model.draftID, requestID)
        XCTAssertEqual(model.draftURL, "https://api.example.com/v1/users")
        XCTAssertEqual(model.draftMethod, .get)

        // 已落盘：新开一个 AppModel 读得到
        let reloaded = openEmptyProject(root)
        XCTAssertEqual(reloaded.collections.count, 1)
        XCTAssertEqual(reloaded.collections[0].items.first?.request?.url, "https://api.example.com/v1/users")
    }

    func testImportAddsToCollectionOfPrimarySelection() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "curl-test", initGit: false)
        let first = APIRequest(name: "第一", method: .get, url: "https://one.example/a")
        let second = APIRequest(name: "第二", method: .get, url: "https://two.example/b")
        try store.save(collection: CollectionGroup(name: "集合一", items: [.request(first)]))
        try store.save(collection: CollectionGroup(name: "集合二", items: [.request(second)]))

        let model = AppModel()
        model.openOrCreateProject(at: root)
        // 打开项目默认选中第一条请求（在哪个集合取决于集合文件顺序，这里按名字找）
        model.selectOnly(second.id)
        XCTAssertEqual(model.primaryRequestID, second.id)
        XCTAssertEqual(model.collectionID(containing: second.id), model.collections.first(where: { $0.name == "集合二" })?.id)

        let outcome = model.importCurl("curl -X POST 'https://three.example/c' -d 'a=1'")
        guard case .imported(let requestID, _, let collectionName, _) = outcome else {
            return XCTFail("应该导入成功：\(outcome)")
        }
        XCTAssertEqual(collectionName, "集合二")
        let collectionOne = try XCTUnwrap(model.collections.first(where: { $0.name == "集合一" }))
        let collectionTwo = try XCTUnwrap(model.collections.first(where: { $0.name == "集合二" }))
        XCTAssertEqual(collectionOne.items.count, 1, "集合一不该被动")
        XCTAssertEqual(collectionTwo.items.count, 2)
        XCTAssertEqual(collectionTwo.items.last?.request?.id, requestID)
        XCTAssertEqual(model.primaryRequestID, requestID)
        XCTAssertEqual(model.draftMethod, .post)
    }

    func testImportFallsBackToFirstCollectionWhenNothingSelected() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "curl-test", initGit: false)
        let only = APIRequest(name: "唯一", method: .get, url: "https://one.example/a")
        try store.save(collection: CollectionGroup(name: "集合一", items: [.request(only)]))
        // 放两个集合并清掉选区：不选任何请求时加到「第一个集合」（listCollections 的顺序）
        try store.save(collection: CollectionGroup(name: "集合二", items: []))

        let model = AppModel()
        model.openOrCreateProject(at: root)
        model.selectedRequestIDs = []
        model.primaryRequestID = nil
        let firstCollectionName = model.collections.first?.name

        let outcome = model.importCurl("curl 'https://x.example/new'")
        guard case .imported(_, _, let collectionName, _) = outcome else {
            return XCTFail("应该导入成功：\(outcome)")
        }
        XCTAssertEqual(collectionName, firstCollectionName)
        let collectionOne = try XCTUnwrap(model.collections.first(where: { $0.name == "集合一" }))
        XCTAssertEqual(collectionOne.items.count, collectionName == "集合一" ? 2 : 1)
    }

    func testImportJSONRequestSelectsDraftWithJSONBody() throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let text = """
        curl 'https://api.example.com/v1/users' \\
          -X POST \\
          -H 'Content-Type: application/json' \\
          --data-raw '{"name":"alice"}'
        """
        let outcome = model.importCurl(text)
        guard case .imported(_, let requestName, _, let warnings) = outcome else {
            return XCTFail("应该导入成功：\(outcome)")
        }
        XCTAssertEqual(requestName, "api.example.com/v1/users")
        XCTAssertTrue(warnings.isEmpty)
        XCTAssertEqual(model.draftMethod, .post)
        XCTAssertEqual(model.draftBodyKind, .json)
        XCTAssertEqual(model.draftBodyText, #"{"name":"alice"}"#)
        XCTAssertEqual(model.draftRequest().body, .raw(text: #"{"name":"alice"}"#, contentType: "application/json"))
        XCTAssertTrue(model.draftHeaders.contains { $0.key == "Content-Type" && $0.value == "application/json" })
    }

    func testImportPropagatesParserWarnings() throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let outcome = model.importCurl("curl --compressed -u alice:secret https://x.example/private")
        guard case .imported(_, _, _, let warnings) = outcome else {
            return XCTFail("应该导入成功：\(outcome)")
        }
        XCTAssertTrue(warnings.contains { $0.contains("--compressed") }, "\(warnings)")
        XCTAssertTrue(warnings.contains { $0.contains("-u") && $0.contains("明文") }, "\(warnings)")
        // -u 变成 Authorization: Basic 头（模型没有存明文凭证的位置）
        XCTAssertTrue(model.draftHeaders.contains { $0.key == "Authorization" && $0.value.hasPrefix("Basic ") })
    }

    func testImportFailureLeavesProjectUntouched() throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let notCurl = model.importCurl("wget https://x.example")
        guard case .failed(let notCurlErrors) = notCurl else {
            return XCTFail("不是 curl 应该失败")
        }
        XCTAssertTrue(notCurlErrors.contains { $0.contains("不是 curl 命令") }, "\(notCurlErrors)")
        let unfinished = model.importCurl("curl 'https://x.example")
        guard case .failed(let quoteErrors) = unfinished else {
            return XCTFail("引号没闭合应该失败")
        }
        XCTAssertTrue(quoteErrors.contains { $0.contains("单引号没有闭合") }, "\(quoteErrors)")
        XCTAssertTrue(model.collections.isEmpty, "失败时不该建集合 / 请求")
        XCTAssertNil(model.primaryRequestID)
    }

    func testImportWithoutProjectFails() {
        let model = AppModel()
        let outcome = model.importCurl("curl https://x.example")
        guard case .failed(let errors) = outcome else {
            return XCTFail("没有打开项目应该失败")
        }
        XCTAssertTrue(errors.contains { $0.contains("请先新建或打开一个项目") }, "\(errors)")
    }

    // MARK: - 草稿保留非 raw 请求体（导入的 -F multipart 不会被自动保存冲掉）

    func testImportedMultipartBodySurvivesDraftEditsAndSave() throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let outcome = model.importCurl("curl 'https://up.example/upload' -F 'file=@/tmp/a.png;type=image/png' -F 'note=hi'")
        guard case .imported(let requestID, _, _, let warnings) = outcome else {
            return XCTFail("应该导入成功：\(outcome)")
        }
        // -F 引用绝对路径会带一条「请确认来源可信」的 warning（M3）；除此之外没有别的警告
        XCTAssertEqual(warnings.count, 1, "\(warnings)")
        XCTAssertTrue(warnings.allSatisfy { $0.contains("绝对路径") }, "\(warnings)")

        XCTAssertEqual(model.draftBodyKind, .multipart)
        let expectedBody: RequestBody = .multipart([
            .file(name: "file", path: "/tmp/a.png", contentType: "image/png"),
            .text(name: "note", value: "hi")
        ])
        XCTAssertEqual(model.draftRequest().body, expectedBody, "草稿原样保留 multipart 请求体")
        XCTAssertEqual(model.draftMultipartParts.map(\.kind), [.file, .text])
        XCTAssertEqual(model.draftMultipartParts.first?.path, "/tmp/a.png")
        XCTAssertEqual(model.draftMultipartParts.first?.contentType, "image/png")

        // 改个名字再保存（等价于自动保存落盘）：请求体必须原样保留
        model.draftName = "上传文件"
        model.saveDraft()
        let stored = try XCTUnwrap(model.collections.first?.request(withID: requestID))
        XCTAssertEqual(stored.name, "上传文件")
        XCTAssertEqual(stored.body, expectedBody)
    }

    // MARK: - 复制为 cURL（纯逻辑，不写剪贴板）

    func testCurlGenerationResolvesWithSelectedEnvironment() throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let envID = try XCTUnwrap(model.addEnvironment(named: "Dev"))
        model.setEnvironmentVariables(id: envID, [
            KeyValueItem(key: "baseUrl", value: "https://dev.example.com"),
            KeyValueItem(key: "token", value: "tok-1")
        ])
        model.selectEnvironment(envID)

        let request = APIRequest(
            name: "更新",
            method: .put,
            url: "{{baseUrl}}/users/1",
            headers: [
                KeyValueItem(key: "Content-Type", value: "application/json"),
                KeyValueItem(key: "Authorization", value: "Bearer {{token}}")
            ],
            body: .rawJSON(#"{"name":"{{missing}}"}"#)
        )
        let generation = model.curlGeneration(for: request)
        XCTAssertTrue(generation.command.contains("-X PUT 'https://dev.example.com/users/1'"), generation.command)
        XCTAssertTrue(generation.command.contains("-H 'Authorization: Bearer tok-1'"), generation.command)
        XCTAssertTrue(generation.command.contains(#"-d '{"name":"{{missing}}"}'"#), "没定义的变量原样保留：\n\(generation.command)")
        XCTAssertTrue(generation.warnings.contains { $0.contains("missing") }, "\(generation.warnings)")
        XCTAssertTrue(generation.warnings.contains { $0.contains("Authorization") }, "\(generation.warnings)")

        // 切成「无环境」：保留占位符
        model.selectEnvironment(nil)
        let plain = model.curlGeneration(for: request)
        XCTAssertTrue(plain.command.contains("'{{baseUrl}}/users/1'"), plain.command)
        XCTAssertTrue(plain.warnings.contains { $0.contains("baseUrl") }, "\(plain.warnings)")
        model.flushEnvironmentSaves()
    }

    func testDraftGenerationReflectsUnsavedDraftEdits() throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        guard case .imported = model.importCurl("curl 'https://api.example.com/v1/users'") else {
            return XCTFail("应该导入成功")
        }
        model.draftURL = "https://api.example.com/v1/orders"
        model.draftMethod = .patch
        model.draftName = "改订单"
        let generation = model.curlGeneration(for: model.draftRequest())
        XCTAssertEqual(generation.command, "curl -X PATCH 'https://api.example.com/v1/orders'")
    }
}
