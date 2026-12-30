import XCTest
import TRequestCore
@testable import TRequestApp

/// App 侧 Insomnia 导入（文件 → 预览 sheet → 确认写入 / 撤销 / 环境 / 敏感值留空 / 文案）的测试。
/// 文件都放临时目录；不弹面板、不启动界面。
@MainActor
final class InsomniaImportAppModelTests: XCTestCase {

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    override func tearDown() {
        L10n.setLanguageOverride(.simplifiedChinese)
        super.tearDown()
    }

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-insomnia-app-tests-\(UUID().uuidString)", isDirectory: true)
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

    private func writeFile(_ text: String, name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    // MARK: - 夹具

    /// Insomnia v4 导出：workspace「Shop API」+ Users 分组（2 条请求）+ Staging 环境 + cookie_jar（跳过）。
    private let insomniaExport = """
    {
      "_type": "export",
      "__export_format": 4,
      "__export_source": "insomnia.desktop.app:v2023.5.8",
      "resources": [
        {"_id": "wrk_1", "_type": "workspace", "parentId": null, "name": "Shop API", "scope": "collection"},
        {"_id": "fld_users", "_type": "request_group", "parentId": "wrk_1", "name": "Users"},
        {"_id": "req_list", "_type": "request", "parentId": "fld_users", "name": "List users", "method": "GET",
         "url": "{{ _.baseUrl }}/users",
         "parameters": [{"name": "page", "value": "1"}],
         "headers": [{"name": "Accept", "value": "application/json"}],
         "authentication": {"type": "bearer", "token": "{{ _.token }}"}},
        {"_id": "req_create", "_type": "request", "parentId": "fld_users", "name": "Create user", "method": "POST",
         "url": "{{ _.baseUrl }}/users",
         "headers": [{"name": "Content-Type", "value": "application/json"}],
         "body": {"mimeType": "application/json", "text": "{\\"name\\":\\"{{ _.userName }}\\"}"},
         "authentication": {"type": "none"}},
        {"_id": "env_base", "_type": "environment", "parentId": "wrk_1", "name": "Base Environment", "data": {}},
        {"_id": "env_staging", "_type": "environment", "parentId": "env_base", "name": "Staging",
         "data": {"baseUrl": "https://staging.example.com", "api_token": "tok-secret-value"}},
        {"_id": "jar_1", "_type": "cookie_jar", "parentId": "wrk_1", "name": "Default Jar", "cookies": []}
      ]
    }
    """

    /// 两个 workspace 的导出（各自一条请求）。
    private let twoWorkspacesExport = """
    {
      "_type": "export", "__export_format": 4,
      "resources": [
        {"_id": "wrk_a", "_type": "workspace", "name": "Shop"},
        {"_id": "req_a", "_type": "request", "parentId": "wrk_a", "name": "A", "method": "GET", "url": "https://a.example.com"},
        {"_id": "wrk_b", "_type": "workspace", "name": "Blog"},
        {"_id": "req_b", "_type": "request", "parentId": "wrk_b", "name": "B", "method": "GET", "url": "https://b.example.com"}
      ]
    }
    """

    /// 只含环境、没有任何 workspace / 请求的导出。
    private let environmentOnlyExport = """
    {
      "_type": "export", "__export_format": 4,
      "resources": [
        {"_id": "env_1", "_type": "environment", "name": "Staging", "data": {"baseUrl": "https://staging.example.com"}}
      ]
    }
    """

    // MARK: - 用例

    func testInsomniaImportStagesPreviewThenWritesCollectionsAndEnvironments() async throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let file = try writeFile(insomniaExport, name: "insomnia-export.json", in: root)

        await model.stageInsomniaImport(from: file)
        let plan = try XCTUnwrap(model.importPlan)
        XCTAssertEqual(plan.kind, .insomnia)
        XCTAssertTrue(plan.isSuccess, "\(plan.errors)")
        XCTAssertTrue(plan.errors.isEmpty)
        XCTAssertEqual(plan.title, "Shop API")
        XCTAssertEqual(plan.collectionNames, ["Shop API"])
        XCTAssertEqual(plan.requestCount, 2)
        XCTAssertEqual(plan.environmentNames, ["Staging"])
        XCTAssertTrue(plan.warnings.contains { $0.contains("cookie_jar") }, "\(plan.warnings)")
        XCTAssertTrue(plan.warnings.contains { $0.contains("api_token") }, "\(plan.warnings)")
        XCTAssertTrue(plan.summaryText.contains("1 个集合") && plan.summaryText.contains("2 个请求"), plan.summaryText)
        XCTAssertTrue(plan.summaryText.contains("1 个环境"), plan.summaryText)
        XCTAssertTrue(model.collections.isEmpty, "预览阶段还不能写项目")

        XCTAssertTrue(model.confirmImportPreview())
        XCTAssertNil(model.importPlan, "确认后 sheet 关闭")
        XCTAssertEqual(model.collections.map(\.name), ["Shop API"])
        let requests = model.collections[0].flattenedRequests().map(\.request)
        XCTAssertEqual(requests.map(\.name), ["List users", "Create user"])
        XCTAssertEqual(requests[0].url, "{{baseUrl}}/users")
        XCTAssertEqual(requests[0].headers.first(where: { $0.key == "Authorization" })?.value, "Bearer {{token}}")
        XCTAssertEqual(requests[1].body, .raw(text: #"{"name":"{{userName}}"}"#, contentType: "application/json"))
        XCTAssertEqual(model.environments.map(\.name), ["Staging"])
        XCTAssertEqual(model.environments.first?.variables.first(where: { $0.key == "baseUrl" })?.value, "https://staging.example.com")

        // 展开并选中第一个新集合的第一条请求
        let firstCollection = model.collections[0]
        XCTAssertFalse(model.collapsedCollectionIDs.contains(firstCollection.id))
        XCTAssertEqual(model.primaryRequestID, firstCollection.flattenedRequests().first?.request.id)

        // 状态栏文案带请求数与提示条数
        let message = try XCTUnwrap(model.message)
        XCTAssertTrue(message.contains("已导入 Insomnia「Shop API」：2 个请求"), message)
        XCTAssertTrue(message.contains("环境 「Staging」"), message)
        XCTAssertTrue(message.contains("条提示"), message)

        // 已落盘：重开项目读得到集合 + 环境
        let reloaded = openEmptyProject(root)
        XCTAssertEqual(reloaded.collections.map(\.name), ["Shop API"])
        XCTAssertEqual(reloaded.collections.first?.flattenedRequests().count, 2)
        XCTAssertEqual(reloaded.environments.map(\.name), ["Staging"])
        XCTAssertEqual(reloaded.environments.first?.variables.map(\.key), ["api_token", "baseUrl"])
    }

    func testInsomniaImportDedupesCollidingCollectionAndEnvironmentNames() async throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "collision-test", initGit: false)
        try store.save(collection: CollectionGroup(name: "Shop API", items: []))
        let model = openEmptyProject(root)
        XCTAssertNotNil(model.addEnvironment(named: "Staging"))
        let file = try writeFile(insomniaExport, name: "export.json", in: root)

        await model.stageInsomniaImport(from: file)
        let plan = try XCTUnwrap(model.importPlan)
        XCTAssertTrue(plan.isSuccess, "\(plan.errors)")
        XCTAssertEqual(plan.collectionNames, ["Shop API 2"])
        XCTAssertEqual(plan.environmentNames, ["Staging 2"])

        XCTAssertTrue(model.confirmImportPreview())
        XCTAssertEqual(Set(model.collections.map(\.name)), Set(["Shop API", "Shop API 2"]))
        XCTAssertEqual(Set(model.environments.map(\.name)), Set(["Staging", "Staging 2"]))
    }

    func testInsomniaMultiWorkspaceImportIsUndoableAndRedoable() async throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let file = try writeFile(twoWorkspacesExport, name: "two.json", in: root)

        await model.stageInsomniaImport(from: file)
        let plan = try XCTUnwrap(model.importPlan)
        XCTAssertTrue(plan.isSuccess, "\(plan.errors)")
        XCTAssertEqual(plan.collectionNames, ["Shop", "Blog"])
        XCTAssertEqual(plan.requestCount, 2)

        XCTAssertTrue(model.confirmImportPreview())
        XCTAssertEqual(model.collections.map(\.name), ["Shop", "Blog"])
        XCTAssertTrue(model.canUndo)
        let collectionIDs = model.collections.map(\.id)
        let message = try XCTUnwrap(model.message)
        XCTAssertTrue(message.contains("已导入 Insomnia：2 个集合、2 个请求"), message)

        model.undo()
        XCTAssertTrue(model.collections.isEmpty, "撤销导入后集合清空")
        XCTAssertTrue(openEmptyProject(root).collections.isEmpty, "撤销后集合文件也要删掉，重开项目不会再冒出来")

        model.redo()
        XCTAssertEqual(Set(model.collections.map(\.id)), Set(collectionIDs))
        XCTAssertEqual(Set(openEmptyProject(root).collections.map(\.name)), Set(["Shop", "Blog"]))
    }

    func testInsomniaInvalidJSONReportsErrorsWithoutTouchingProject() async throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let file = try writeFile("{ broken", name: "broken.json", in: root)

        await model.stageInsomniaImport(from: file)
        let plan = try XCTUnwrap(model.importPlan)
        XCTAssertEqual(plan.kind, .insomnia)
        XCTAssertFalse(plan.isSuccess)
        XCTAssertTrue(plan.errors.contains { $0.contains("不是合法的 JSON") }, "\(plan.errors)")
        XCTAssertTrue(plan.collections.isEmpty)

        XCTAssertFalse(model.confirmImportPreview(), "解析失败的计划不写项目")
        XCTAssertTrue(model.collections.isEmpty)
        XCTAssertNil(model.importPlan)
    }

    func testInsomniaNonInsomniaJSONIsRejectedWithClearError() async throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let file = try writeFile(#"{"foo": 1}"#, name: "other.json", in: root)

        await model.stageInsomniaImport(from: file)
        let plan = try XCTUnwrap(model.importPlan)
        XCTAssertFalse(plan.isSuccess)
        XCTAssertTrue(plan.errors.contains { $0.contains("不是 Insomnia 导出文件") }, "\(plan.errors)")
        XCTAssertFalse(model.confirmImportPreview())
        XCTAssertTrue(model.collections.isEmpty)
    }

    func testInsomniaImportRejectsFileOverTenMegabytes() async throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let url = root.appendingPathComponent("huge.json")
        try Data(repeating: 0x20, count: ImportExportSupport.maxImportFileBytes + 1).write(to: url)

        await model.stageInsomniaImport(from: url)
        let plan = try XCTUnwrap(model.importPlan)
        XCTAssertFalse(plan.isSuccess)
        XCTAssertEqual(plan.errors.count, 1)
        XCTAssertTrue(plan.errors[0].contains("超过"), plan.errors[0])
        XCTAssertTrue(plan.errors[0].contains("10.0 MB"), plan.errors[0])
        XCTAssertFalse(model.confirmImportPreview())
    }

    func testInsomniaSecretsNeverReachProjectFiles() async throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let export = """
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "wrk_1", "_type": "workspace", "name": "Secrets"},
            {"_id": "req_1", "_type": "request", "parentId": "wrk_1", "name": "Plain bearer", "method": "GET",
             "url": "https://e.com/a", "authentication": {"type": "bearer", "token": "bearer-plaintext-value"}},
            {"_id": "env_1", "_type": "environment", "parentId": "wrk_1", "name": "Dev",
             "data": {"api_token": "env-secret-token", "baseUrl": "https://dev.example.com"}}
          ]
        }
        """
        let file = try writeFile(export, name: "secrets.json", in: root)
        await model.stageInsomniaImport(from: file)
        let plan = try XCTUnwrap(model.importPlan)
        XCTAssertTrue(plan.isSuccess, "\(plan.errors)")
        XCTAssertTrue(plan.warnings.contains { $0.contains("api_token") && $0.contains("疑似凭证") }, "\(plan.warnings)")
        XCTAssertTrue(plan.warnings.contains { $0.contains("Plain bearer") && $0.contains("明文") }, "\(plan.warnings)")

        XCTAssertTrue(model.confirmImportPreview())
        let secrets = ["bearer-plaintext-value", "env-secret-token"]
        for directory in ["collections", "environments"] {
            let dir = root.appendingPathComponent(directory, isDirectory: true)
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            XCTAssertFalse(files.isEmpty, "\(directory) 里应有导出的文件")
            for fileURL in files {
                let content = try String(contentsOf: fileURL, encoding: .utf8)
                for secret in secrets {
                    XCTAssertFalse(content.contains(secret), "\(secret) 泄漏进了 \(directory)/\(fileURL.lastPathComponent)")
                }
            }
        }
        // 环境变量本身保留 key（值为空）供用户填写
        let dev = try XCTUnwrap(model.environments.first { $0.name == "Dev" })
        XCTAssertEqual(dev.variables.first { $0.key == "api_token" }?.value, "")
        XCTAssertEqual(dev.variables.first { $0.key == "baseUrl" }?.value, "https://dev.example.com")
    }

    func testInsomniaEnvironmentOnlyExportImportsEnvironment() async throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let file = try writeFile(environmentOnlyExport, name: "env.json", in: root)

        await model.stageInsomniaImport(from: file)
        let plan = try XCTUnwrap(model.importPlan)
        XCTAssertTrue(plan.isSuccess, "\(plan.errors)")
        XCTAssertTrue(plan.collections.isEmpty)
        XCTAssertEqual(plan.environmentNames, ["Staging"])
        XCTAssertEqual(plan.variableCount, 1)

        XCTAssertTrue(model.confirmImportPreview())
        XCTAssertTrue(model.collections.isEmpty)
        XCTAssertEqual(model.environments.map(\.name), ["Staging"])
        let message = try XCTUnwrap(model.message)
        XCTAssertTrue(message.contains("已导入 Insomnia 环境：1 个变量"), message)
    }

    func testInsomniaImportMessagesAndKindNameInEnglish() throws {
        XCTAssertEqual(ImportPlanKind.insomnia.displayName, "Insomnia")
        let plan = ImportExportSupport.makeInsomniaPlan(
            text: insomniaExport,
            sourceName: "export.json",
            existingCollectionNames: [],
            existingEnvironmentNames: []
        )
        XCTAssertTrue(plan.isSuccess, "\(plan.errors)")
        let message = ImportExportSupport.importCompletionMessage(
            plan: plan,
            importedCollections: plan.collections,
            importedEnvironmentNames: plan.environmentNames
        )
        XCTAssertTrue(message.contains("已导入 Insomnia「Shop API」：2 个请求"), message)
        XCTAssertTrue(message.contains("环境 「Staging」"), message)

        L10n.setLanguageOverride(.english)
        let englishTitle = ImportPlanKind.insomnia.displayName
        XCTAssertEqual(englishTitle, "Insomnia")
        let englishPlan = ImportExportSupport.makeInsomniaPlan(
            text: insomniaExport,
            sourceName: "export.json",
            existingCollectionNames: [],
            existingEnvironmentNames: []
        )
        let englishMessage = ImportExportSupport.importCompletionMessage(
            plan: englishPlan,
            importedCollections: englishPlan.collections,
            importedEnvironmentNames: englishPlan.environmentNames
        )
        XCTAssertTrue(englishMessage.contains("Imported Insomnia “Shop API”: 2 request(s)"), englishMessage)
        XCTAssertTrue(englishMessage.contains("environment “Staging”"), englishMessage)
        XCTAssertTrue(englishMessage.contains("warning(s)"), englishMessage)
    }
}
