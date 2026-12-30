import XCTest
import TRequestCore
@testable import TRequestApp

/// App 接线（OpenAPI 导入/导出、Postman 导入、复制为代码）的纯逻辑 + AppModel 行为测试。
/// 文件都放临时目录；不弹面板、不碰剪贴板（剪贴板写入只编译推断，message 文案走纯函数断言）。
@MainActor
final class ImportExportAppModelTests: XCTestCase {

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-importexport-tests-\(UUID().uuidString)", isDirectory: true)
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

    private let openAPIJSON = """
    {
      "openapi": "3.0.3",
      "info": { "title": "Demo API", "version": "1.0.0" },
      "servers": [ { "url": "https://api.example.com" } ],
      "paths": {
        "/pets": {
          "get": {
            "summary": "列出宠物",
            "tags": ["pets"],
            "responses": { "200": { "description": "OK" } }
          }
        },
        "/orders": {
          "post": {
            "summary": "新建订单",
            "tags": ["orders"],
            "responses": { "200": { "description": "OK" } }
          }
        },
        "/health": {
          "get": {
            "summary": "健康检查",
            "responses": { "200": { "description": "OK" } }
          }
        }
      }
    }
    """

    private let openAPIYAML = """
    openapi: 3.0.3
    info:
      title: YAML API
      version: "1.0.0"
    servers:
      - url: https://api.example.com
    paths:
      /ping:
        get:
          summary: Ping
          tags:
            - ops
          responses:
            '200':
              description: OK
    """

    private let postmanCollection = """
    {
      "info": {
        "name": "Demo API",
        "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"
      },
      "variable": [
        { "key": "baseUrl", "value": "https://api.example.com", "type": "string" }
      ],
      "item": [
        {
          "name": "Users",
          "item": [
            { "name": "List users", "request": { "method": "GET", "url": "https://api.example.com/users" } }
          ]
        },
        { "name": "Ping", "request": { "method": "GET", "url": "https://api.example.com/ping" } }
      ]
    }
    """

    private let postmanEnvironment = """
    {
      "id": "env-1",
      "name": "Dev",
      "values": [
        { "key": "baseUrl", "value": "https://dev.example.com", "type": "default", "enabled": true },
        { "key": "token", "value": "s3cr3t-value", "type": "secret", "enabled": true },
        { "key": "disabledVar", "value": "off-value", "type": "default", "enabled": false }
      ],
      "_postman_variable_scope": "environment"
    }
    """

    // MARK: - OpenAPI 导入

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    func testOpenAPIImportStagesPreviewThenWritesCollectionsPerTag() async throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let file = try writeFile(openAPIJSON, name: "demo.json", in: root)

        await model.stageOpenAPIImport(from: file)
        let plan = try XCTUnwrap(model.importPlan)
        XCTAssertEqual(plan.kind, .openAPI)
        XCTAssertTrue(plan.isSuccess)
        XCTAssertTrue(plan.errors.isEmpty)
        XCTAssertEqual(plan.title, "Demo API")
        // 按 tag 分组：pets / orders / 未分组（没 tag 的归「未分组」）
        XCTAssertEqual(plan.collectionNames, ["pets", "orders", "未分组"])
        XCTAssertEqual(plan.requestCount, 3)
        XCTAssertTrue(model.collections.isEmpty, "预览阶段还不能写项目")

        XCTAssertTrue(model.confirmImportPreview())
        XCTAssertNil(model.importPlan, "确认后 sheet 关闭")
        XCTAssertEqual(model.collections.map(\.name), ["pets", "orders", "未分组"])
        XCTAssertEqual(model.collections.reduce(0) { $0 + $1.flattenedRequests().count }, 3)

        // 展开并选中第一个新集合的第一条请求
        let firstCollection = model.collections[0]
        XCTAssertFalse(model.collapsedCollectionIDs.contains(firstCollection.id))
        XCTAssertEqual(model.primaryRequestID, firstCollection.flattenedRequests().first?.request.id)
        XCTAssertTrue(model.message?.contains("已导入 OpenAPI「Demo API」") ?? false, "\(model.message ?? "")")

        // 已落盘：新开一个 AppModel 读得到（重开项目按名字排序，集合成员一致）
        // 顺序用集合比：`localizedStandardCompare` 的结果跟当前 locale 走（本机 zh 把「未分组」排最前，runner 的 en 排最后），
        // 只断言内容一致、不断言跨机器的排序顺序。
        let reloaded = openEmptyProject(root)
        XCTAssertEqual(Set(reloaded.collections.map(\.name)), Set(["未分组", "orders", "pets"]))
        XCTAssertEqual(reloaded.collections.reduce(0) { $0 + $1.flattenedRequests().count }, 3)
    }

    func testOpenAPIImportFromYAML() async throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let file = try writeFile(openAPIYAML, name: "demo.yaml", in: root)

        await model.stageOpenAPIImport(from: file)
        let plan = try XCTUnwrap(model.importPlan)
        XCTAssertTrue(plan.isSuccess, "\(plan.errors) / \(plan.warnings)")
        XCTAssertEqual(plan.title, "YAML API")
        XCTAssertEqual(plan.collectionNames, ["ops"])
        XCTAssertTrue(model.confirmImportPreview())
        XCTAssertEqual(model.collections.map(\.name), ["ops"])
        let request = try XCTUnwrap(model.collections[0].flattenedRequests().first?.request)
        XCTAssertEqual(request.url, "https://api.example.com/ping")
    }

    func testOpenAPIImportRenamesCollidingCollectionNames() async throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "import-export-test", initGit: false)
        try store.save(collection: CollectionGroup(name: "pets", items: []))

        let model = openEmptyProject(root)
        let file = try writeFile(openAPIJSON, name: "demo.json", in: root)
        await model.stageOpenAPIImport(from: file)
        let plan = try XCTUnwrap(model.importPlan)
        XCTAssertEqual(plan.collectionNames, ["pets 2", "orders", "未分组"])

        XCTAssertTrue(model.confirmImportPreview())
        XCTAssertEqual(Set(model.collections.map(\.name)), Set(["pets", "pets 2", "orders", "未分组"]))
    }

    func testOpenAPIImportInvalidFileShowsErrorsWithoutTouchingProject() async throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let file = try writeFile("{ not valid json", name: "broken.json", in: root)

        await model.stageOpenAPIImport(from: file)
        let plan = try XCTUnwrap(model.importPlan)
        XCTAssertFalse(plan.isSuccess)
        XCTAssertFalse(plan.errors.isEmpty)
        XCTAssertTrue(plan.collections.isEmpty)

        XCTAssertFalse(model.confirmImportPreview(), "解析失败的计划不写项目")
        XCTAssertTrue(model.collections.isEmpty)
        XCTAssertNil(model.importPlan)
    }

    func testOpenAPIImportRejectsFileOverTenMegabytes() async throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        // 10 MB + 1 字节的合法 JSON（{"openapi":"3.0.3", ... 填充空格}）——必须先被大小上限拦住
        var text = "{\"openapi\":\"3.0.3\""
        let padding = Int(ImportExportSupport.maxImportFileBytes) + 1 - text.utf8.count
        text += String(repeating: " ", count: padding)
        let file = try writeFile(text, name: "huge.json", in: root)

        await model.stageOpenAPIImport(from: file)
        let plan = try XCTUnwrap(model.importPlan)
        XCTAssertFalse(plan.isSuccess)
        XCTAssertEqual(plan.errors.count, 1)
        XCTAssertTrue(plan.errors[0].contains("超过"), plan.errors[0])
        XCTAssertTrue(plan.errors[0].contains("10.0 MB"), plan.errors[0])
        XCTAssertFalse(model.confirmImportPreview())
    }

    func testOpenAPIImportUndoRemovesCollectionsFromDiskAndRedoRestores() async throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let file = try writeFile(openAPIJSON, name: "demo.json", in: root)

        await model.stageOpenAPIImport(from: file)
        XCTAssertTrue(model.confirmImportPreview())
        XCTAssertEqual(model.collections.count, 3)
        XCTAssertTrue(model.canUndo)
        let collectionIDs = model.collections.map(\.id)

        model.undo()
        XCTAssertTrue(model.collections.isEmpty, "撤销导入后集合清空")
        let reloadedAfterUndo = openEmptyProject(root)
        XCTAssertTrue(reloadedAfterUndo.collections.isEmpty, "撤销后集合文件也要删掉，重开项目不会再冒出来")

        model.redo()
        XCTAssertEqual(Set(model.collections.map(\.id)), Set(collectionIDs))
        let reloadedAfterRedo = openEmptyProject(root)
        XCTAssertEqual(reloadedAfterRedo.collections.count, 3)
    }

    // MARK: - Postman 导入

    func testPostmanCollectionImportStagesAndWritesCollectionAndEnvironment() async throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let file = try writeFile(postmanCollection, name: "demo.postman_collection.json", in: root)

        await model.stagePostmanImport(from: file)
        let plan = try XCTUnwrap(model.importPlan)
        XCTAssertEqual(plan.kind, .postmanCollection)
        XCTAssertTrue(plan.isSuccess, "\(plan.errors)")
        XCTAssertEqual(plan.collectionNames, ["Demo API"])
        XCTAssertEqual(plan.requestCount, 2)
        XCTAssertEqual(plan.environmentNames, ["Demo API 变量"], "集合级变量生成环境")

        XCTAssertTrue(model.confirmImportPreview())
        XCTAssertEqual(model.collections.map(\.name), ["Demo API"])
        XCTAssertEqual(model.environments.map(\.name), ["Demo API 变量"])
        XCTAssertEqual(model.environments.first?.variables.map(\.key), ["baseUrl"])

        // 已落盘：重开项目读得到集合 + 环境
        let reloaded = openEmptyProject(root)
        XCTAssertEqual(reloaded.collections.map(\.name), ["Demo API"])
        XCTAssertEqual(reloaded.collections.first?.flattenedRequests().count, 2)
        XCTAssertEqual(reloaded.environments.map(\.name), ["Demo API 变量"])
        XCTAssertTrue(model.message?.contains("已导入 Postman 集合「Demo API」") ?? false, "\(model.message ?? "")")
    }

    func testPostmanEnvironmentImportDetectedAndSecretValuesBlanked() async throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let file = try writeFile(postmanEnvironment, name: "Dev.postman_environment.json", in: root)

        await model.stagePostmanImport(from: file)
        let plan = try XCTUnwrap(model.importPlan)
        XCTAssertEqual(plan.kind, .postmanEnvironment, "自动识别为 Postman 环境")
        XCTAssertTrue(plan.isSuccess, "\(plan.errors)")
        XCTAssertTrue(plan.collections.isEmpty)
        XCTAssertEqual(plan.environmentNames, ["Dev"])
        XCTAssertEqual(plan.variableCount, 3)
        XCTAssertTrue(plan.warnings.contains { $0.contains("token") && $0.contains("secret") }, "\(plan.warnings)")

        let environment = try XCTUnwrap(plan.environments.first)
        let byKey = Dictionary(uniqueKeysWithValues: environment.variables.map { ($0.key, $0) })
        XCTAssertEqual(byKey["baseUrl"]?.value, "https://dev.example.com")
        XCTAssertEqual(byKey["baseUrl"]?.enabled, true)
        XCTAssertEqual(byKey["token"]?.value, "", "secret 类型的值留空")
        XCTAssertEqual(byKey["disabledVar"]?.enabled, false)

        XCTAssertTrue(model.confirmImportPreview())
        XCTAssertEqual(model.environments.map(\.name), ["Dev"])
        XCTAssertTrue(model.message?.contains("已导入 Postman 环境") ?? false, "\(model.message ?? "")")

        // 项目文件里绝不能出现 secret 明文
        let envDir = root.appendingPathComponent(ProjectTemplates.Directory.environments, isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: envDir, includingPropertiesForKeys: nil)
        XCTAssertFalse(files.isEmpty)
        for fileURL in files {
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            XCTAssertFalse(content.contains("s3cr3t-value"), "secret 明文进了项目文件：\(fileURL.lastPathComponent)")
        }

        let reloaded = openEmptyProject(root)
        XCTAssertEqual(reloaded.environments.map(\.name), ["Dev"])
        XCTAssertEqual(reloaded.environments.first?.variables.map(\.key), ["baseUrl", "token", "disabledVar"])
    }

    func testPostmanEnvironmentNameCollisionGetsSuffix() async throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        _ = model.addEnvironment(named: "Dev")
        let file = try writeFile(postmanEnvironment, name: "Dev.postman_environment.json", in: root)

        await model.stagePostmanImport(from: file)
        let plan = try XCTUnwrap(model.importPlan)
        XCTAssertEqual(plan.kind, .postmanEnvironment)
        XCTAssertEqual(plan.environmentNames, ["Dev 2"])
        XCTAssertTrue(model.confirmImportPreview())
        XCTAssertEqual(Set(model.environments.map(\.name)), Set(["Dev", "Dev 2"]))
    }

    func testPostmanInvalidJSONIsReportedAsErrors() async throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let file = try writeFile("{ nope", name: "broken.postman_collection.json", in: root)

        await model.stagePostmanImport(from: file)
        let plan = try XCTUnwrap(model.importPlan)
        XCTAssertFalse(plan.isSuccess)
        XCTAssertFalse(plan.errors.isEmpty)
        XCTAssertTrue(plan.collections.isEmpty)
        XCTAssertFalse(model.confirmImportPreview())
        XCTAssertTrue(model.collections.isEmpty)
    }

    func testPostmanObjectWithItemIsNotDetectedAsEnvironment() throws {
        // collection 形状 JSON（有 info / item）即使带 values 也不能当环境
        let text = """
        {"info":{"name":"X"},"item":[],"values":[{"key":"a","value":"1"}]}
        """
        let value = try XCTUnwrap(OpenAPIJSON.parse(text).value)
        XCTAssertFalse(ImportExportSupport.looksLikePostmanEnvironment(value))
        // 环境形状才认
        let envValue = try XCTUnwrap(OpenAPIJSON.parse(postmanEnvironment).value)
        XCTAssertTrue(ImportExportSupport.looksLikePostmanEnvironment(envValue))
    }

    // MARK: - 代码生成

    func testCodeGenerationSwitchLanguageAndResolveSelectedEnvironment() throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        let envID = try XCTUnwrap(model.addEnvironment(named: "Dev"))
        model.setEnvironmentVariables(id: envID, [
            KeyValueItem(key: "baseUrl", value: "https://dev.example.com"),
            KeyValueItem(key: "token", value: "tok-1")
        ])
        model.selectEnvironment(envID)
        model.flushEnvironmentSaves()

        let request = APIRequest(
            name: "更新用户",
            method: .put,
            url: "{{baseUrl}}/users/1",
            headers: [
                KeyValueItem(key: "Content-Type", value: "application/json"),
                KeyValueItem(key: "Authorization", value: "Bearer {{token}}")
            ],
            body: .rawJSON(#"{"name":"alice"}"#)
        )

        let curl = model.codeGeneration(for: request, language: .curl)
        XCTAssertEqual(curl.language, .curl)
        XCTAssertTrue(curl.snippet.contains("curl"), curl.snippet)
        XCTAssertTrue(curl.snippet.contains("https://dev.example.com/users/1"), curl.snippet)
        XCTAssertTrue(curl.snippet.contains("Bearer tok-1"), curl.snippet)

        let swift = model.codeGeneration(for: request, language: .swift)
        XCTAssertEqual(swift.language, .swift)
        XCTAssertTrue(swift.snippet.contains("URLSession"), swift.snippet)
        XCTAssertTrue(swift.snippet.contains("https://dev.example.com/users/1"), swift.snippet)

        let python = model.codeGeneration(for: request, language: .python)
        XCTAssertTrue(python.snippet.contains("import requests"), python.snippet)
        XCTAssertTrue(python.snippet.contains("https://dev.example.com/users/1"), python.snippet)

        let js = model.codeGeneration(for: request, language: .javascript)
        XCTAssertTrue(js.snippet.contains("fetch("), js.snippet)
        XCTAssertTrue(js.snippet.contains("https://dev.example.com/users/1"), js.snippet)

        // 四种语言片段互不相同
        let snippets = [curl.snippet, swift.snippet, python.snippet, js.snippet]
        XCTAssertEqual(Set(snippets).count, 4)

        // 切成「无环境」：占位符原样保留并带提醒
        model.selectEnvironment(nil)
        let unresolved = model.codeGeneration(for: request, language: .swift)
        XCTAssertTrue(unresolved.snippet.contains("{{baseUrl}}"), unresolved.snippet)
        XCTAssertTrue(unresolved.warnings.contains { $0.contains("baseUrl") }, "\(unresolved.warnings)")
    }

    func testCodeCopyMessageIncludesLanguageAndFirstWarning() {
        let swift = CodeGeneration(language: .swift, snippet: "let x = 1", warnings: [])
        XCTAssertEqual(
            ImportExportSupport.codeCopyMessage(requestName: "更新用户", generation: swift),
            "已复制「更新用户」的 Swift 代码"
        )
        let python = CodeGeneration(
            language: .python,
            snippet: "import requests",
            warnings: ["占位符 {{missing}} 未解析", "第二条提醒"]
        )
        XCTAssertEqual(
            ImportExportSupport.codeCopyMessage(requestName: "查询", generation: python),
            "已复制「查询」的 Python 代码 · 占位符 {{missing}} 未解析"
        )
    }

    func testDraftCodeGenerationReflectsUnsavedDraftEdits() throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        guard case .imported = model.importCurl("curl 'https://api.example.com/v1/users'") else {
            return XCTFail("应该导入成功")
        }
        XCTAssertNotNil(model.draftRequest())
        model.draftURL = "https://api.example.com/v1/orders"
        model.draftMethod = .patch
        model.draftName = "改订单"
        let generation = model.codeGeneration(for: model.draftRequest(), language: .curl)
        XCTAssertEqual(generation.snippet, "curl -X PATCH 'https://api.example.com/v1/orders'")
        XCTAssertEqual(generation.language, .curl)
    }

    // MARK: - 导出 OpenAPI

    func testExportOpenAPIWritesReimportableJSONAndSurfacesWarnings() async throws {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        _ = model.importCurl("curl -H 'Authorization: Bearer secret-token' 'https://api.example.com/users'")
        let collectionID = try XCTUnwrap(model.collections.first?.id)

        model.beginOpenAPIExport(scopeCollectionID: collectionID)
        let sheet = try XCTUnwrap(model.exportSheet)
        XCTAssertEqual(sheet.scopes.map(\.id), [ImportExportSupport.allScopeID, collectionID.uuidString])
        XCTAssertEqual(sheet.selectedScopeID, collectionID.uuidString, "从集合进来默认选这个集合")
        XCTAssertEqual(sheet.suggestedFilename, "\(model.collections[0].name).openapi.json")

        let destination = root.appendingPathComponent("exported.openapi.json")
        await model.exportOpenAPI(scopeID: sheet.selectedScopeID, to: destination)

        let outcome = try XCTUnwrap(model.exportSheet?.outcome)
        XCTAssertEqual(outcome.operationCount, 1)
        XCTAssertEqual(outcome.destinationPath, destination.path)
        XCTAssertTrue(outcome.warnings.contains { $0.contains("Authorization") }, "\(outcome.warnings)")
        XCTAssertNil(model.exportSheet?.errorMessage)
        XCTAssertTrue(model.message?.contains("已导出 OpenAPI") ?? false, "\(model.message ?? "")")
        // 敏感值不能进导出文件
        let written = try String(contentsOf: destination, encoding: .utf8)
        XCTAssertFalse(written.contains("secret-token"))

        // 导出内容可被 Core 重新导入
        let reimported = OpenAPIImporter.importSpec(written)
        XCTAssertTrue(reimported.isSuccess, "\(reimported.errors)")
        XCTAssertEqual(reimported.requestCount, 1)
        let request = try XCTUnwrap(reimported.collections.first?.flattenedRequests().first?.request)
        XCTAssertEqual(request.method, .get)
        XCTAssertEqual(request.url, "https://api.example.com/users")

        model.dismissExportSheet()
        XCTAssertNil(model.exportSheet)
    }

    func testExportProjectScopeContainsOnlySelectedCollection() async throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "scope-test", initGit: false)
        try store.save(collection: CollectionGroup(name: "Alpha", items: [
            .request(APIRequest(name: "A", method: .get, url: "https://api.example.com/alpha"))
        ]))
        try store.save(collection: CollectionGroup(name: "Beta", items: [
            .request(APIRequest(name: "B", method: .get, url: "https://api.example.com/beta"))
        ]))

        let model = openEmptyProject(root)
        let betaID = try XCTUnwrap(model.collections.first(where: { $0.name == "Beta" })?.id)
        model.beginOpenAPIExport(scopeCollectionID: betaID)
        XCTAssertEqual(model.exportSheet?.selectedScopeID, betaID.uuidString)
        XCTAssertEqual(model.exportSheet?.suggestedFilename, "Beta.openapi.json")

        let destination = root.appendingPathComponent("beta.openapi.json")
        await model.exportOpenAPI(scopeID: betaID.uuidString, to: destination)
        XCTAssertEqual(model.exportSheet?.outcome?.operationCount, 1)

        let written = try String(contentsOf: destination, encoding: .utf8)
        let doc = try XCTUnwrap(OpenAPIJSON.parse(written).value)
        let pathKeys = try XCTUnwrap(doc.object("paths")).map(\.key)
        XCTAssertEqual(pathKeys, ["/beta"])

        // 切到整个项目：默认文件名跟着换，导出含两个路径
        model.updateOpenAPIExportScope(ImportExportSupport.allScopeID)
        XCTAssertEqual(model.exportSheet?.suggestedFilename, "scope-test.openapi.json")
        let allDestination = root.appendingPathComponent("all.openapi.json")
        await model.exportOpenAPI(scopeID: ImportExportSupport.allScopeID, to: allDestination)
        XCTAssertEqual(model.exportSheet?.outcome?.operationCount, 2)
        let allDoc = try XCTUnwrap(OpenAPIJSON.parse(try String(contentsOf: allDestination, encoding: .utf8)).value)
        XCTAssertEqual(Set(try XCTUnwrap(allDoc.object("paths")).map(\.key)), Set(["/alpha", "/beta"]))
    }

    func testExportEmptyProjectShowsMessageInsteadOfSheet() {
        let root = makeTemporaryDirectory()
        let model = openEmptyProject(root)
        model.beginOpenAPIExport()
        XCTAssertNil(model.exportSheet)
        XCTAssertEqual(model.message, "项目里还没有请求，无法导出 OpenAPI")
    }

    func testExportScopeWithoutRequestsReportsInlineError() async throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "empty-scope", initGit: false)
        try store.save(collection: CollectionGroup(name: "有请求", items: [
            .request(APIRequest(name: "A", method: .get, url: "https://api.example.com/a"))
        ]))
        try store.save(collection: CollectionGroup(name: "空集合", items: []))

        let model = openEmptyProject(root)
        let emptyID = try XCTUnwrap(model.collections.first(where: { $0.name == "空集合" })?.id)
        model.beginOpenAPIExport()
        XCTAssertNotNil(model.exportSheet, "项目里有请求，sheet 正常打开")

        let destination = root.appendingPathComponent("empty.openapi.json")
        await model.exportOpenAPI(scopeID: emptyID.uuidString, to: destination)
        let sheet = try XCTUnwrap(model.exportSheet)
        XCTAssertNil(sheet.outcome)
        XCTAssertEqual(sheet.errorMessage, "集合「空集合」里还没有可导出的请求")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path), "失败时不该写出文件")
        XCTAssertTrue(model.message?.contains("导出 OpenAPI 失败") ?? false, "\(model.message ?? "")")
    }

    // MARK: - 纯逻辑辅助

    func testUniqueNamesAvoidsExistingAndWithinBatchCollisions() {
        XCTAssertEqual(
            ImportExportSupport.uniqueNames(["pets", "pets", "orders"], existing: ["orders", "orders 2"]),
            ["pets", "pets 2", "orders 3"]
        )
        XCTAssertEqual(ImportExportSupport.uniqueNames(["  ", ""], existing: []), ["未命名", "未命名 2"])
    }

    func testReadImportTextStripsBOMAndEnforcesSizeLimit() throws {
        let directory = makeTemporaryDirectory()
        let bomFile = directory.appendingPathComponent("bom.json")
        try Data([0xEF, 0xBB, 0xBF] + Array("{}\n".utf8)).write(to: bomFile)
        XCTAssertEqual(try ImportExportSupport.readImportText(at: bomFile), "{}\n")

        let smallLimitFile = try writeFile("{\"a\":1}", name: "tiny.json", in: directory)
        XCTAssertThrowsError(try ImportExportSupport.readImportText(at: smallLimitFile, maxBytes: 4)) { error in
            guard case ImportExportError.fileTooLarge(let fileName, let bytes, let limitBytes) = error else {
                return XCTFail("应该是 fileTooLarge：\(error)")
            }
            XCTAssertEqual(fileName, "tiny.json")
            XCTAssertEqual(bytes, 7)
            XCTAssertEqual(limitBytes, 4)
            XCTAssertTrue(error.localizedDescription.contains("超过"), error.localizedDescription)
        }
    }

    func testSanitizedFilenameAndCodeMessageFormatting() {
        XCTAssertEqual(ImportExportSupport.sanitizedFilename("a/b:c  d"), "a-b-c d")
        XCTAssertEqual(ImportExportSupport.sanitizedFilename("  \n "), "tRequest")
        XCTAssertEqual(
            ImportExportSupport.suggestedFilename(scopeID: ImportExportSupport.allScopeID, scopeTitle: "当前项目（项目）", projectName: "我的/项目"),
            "我的-项目.openapi.json"
        )
        XCTAssertEqual(ImportExportSupport.formatBytes(10 * 1024 * 1024), "10.0 MB")
        XCTAssertEqual(ImportExportSupport.formatBytes(2048), "2 KB")
    }
}
