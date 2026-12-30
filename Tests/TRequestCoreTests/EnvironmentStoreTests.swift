import XCTest
@testable import TRequestCore

final class EnvironmentStoreTests: XCTestCase {

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-env-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    // MARK: - 环境文件增删改

    func testSaveRenameAndDeleteEnvironmentFiles() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)

        var environments: [APIEnvironment] = []
        let staging = EnvironmentEditing.addEnvironment(
            named: "Staging",
            to: &environments,
            variables: [KeyValueItem(key: "baseUrl", value: "https://staging.example.com")]
        )
        let dev = EnvironmentEditing.addEnvironment(named: "Dev", to: &environments)
        for environment in environments {
            try store.save(environment: environment)
        }

        XCTAssertTrue(exists(root.appendingPathComponent("environments/\(staging.id.uuidString).json")))
        XCTAssertTrue(exists(root.appendingPathComponent("environments/\(dev.id.uuidString).json")))

        // 改名 + 改变量：id 不变 → 还是同一个文件
        let renameIndex = try XCTUnwrap(environments.firstIndex(where: { $0.id == staging.id }))
        XCTAssertTrue(EnvironmentEditing.renameEnvironment(id: staging.id, to: "QA", in: &environments))
        environments[renameIndex].variables.append(KeyValueItem(key: "token", value: "{{cred:qa-token}}"))
        try store.save(environment: environments[renameIndex])

        var loading = store
        let listed = loading.listEnvironments()
        XCTAssertEqual(listed.map { $0.name }, ["Dev", "QA"], "按名称排序")
        let reloaded = try XCTUnwrap(listed.first(where: { $0.id == staging.id }))
        XCTAssertEqual(reloaded.variables.map { $0.key }, ["baseUrl", "token"])
        XCTAssertFalse(exists(root.appendingPathComponent("environments/QA.json")), "改名不新建文件，仍用 id 命名")

        // 删除
        try store.delete(environmentID: dev.id)
        XCTAssertFalse(exists(root.appendingPathComponent("environments/\(dev.id.uuidString).json")))
        var afterDelete = store
        XCTAssertEqual(afterDelete.listEnvironments().map { $0.id }, [staging.id])
        // 删不存在的环境：静默忽略，不抛错
        XCTAssertNoThrow(try store.delete(environmentID: UUID()))
    }

    func testEnvironmentWithMissingAndUnknownFieldsLoads() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        let json = """
        {
          "name": "极简环境",
          "futureField": { "nested": [1, 2] },
          "variables": [
            { "key": "baseUrl", "value": "https://x" },
            { "key": "off" }
          ]
        }
        """
        try Data(json.utf8).write(to: root.appendingPathComponent("environments/minimal.json"))

        var loading = store
        let environments = loading.listEnvironments()
        XCTAssertEqual(environments.count, 1)
        let environment = try XCTUnwrap(environments.first)
        XCTAssertEqual(environment.name, "极简环境")
        XCTAssertEqual(environment.schemaVersion, 1)
        XCTAssertEqual(environment.variables.map { $0.key }, ["baseUrl", "off"])
        XCTAssertEqual(environment.variables.map { $0.value }, ["https://x", ""])
        XCTAssertEqual(environment.variables.map { $0.enabled }, [true, true])
        XCTAssertTrue(loading.warnings.isEmpty, "字段缺失是容忍的，不该有告警：\(loading.warnings)")
    }

    func testEnvironmentWithUnknownSchemaVersionLoadsWithWarning() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        let json = """
        { "schemaVersion": 9, "id": "11111111-1111-1111-1111-111111111111", "name": "未来环境", "variables": [] }
        """
        try Data(json.utf8).write(to: root.appendingPathComponent("environments/future.json"))

        var loading = store
        let environments = loading.listEnvironments()
        XCTAssertEqual(environments.map { $0.name }, ["未来环境"])
        XCTAssertEqual(environments.first?.id.uuidString, "11111111-1111-1111-1111-111111111111")
        XCTAssertEqual(loading.warnings.count, 1)
        XCTAssertTrue(loading.warnings[0].contains("future.json"))
    }

    func testListEnvironmentsSkipsBrokenFileWithWarning() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        let good = APIEnvironment(name: "好的环境")
        try store.save(environment: good)
        try Data("{ not json".utf8).write(to: root.appendingPathComponent("environments/broken.json"))

        var loading = store
        let environments = loading.listEnvironments()
        XCTAssertEqual(environments.map { $0.name }, ["好的环境"])
        XCTAssertEqual(loading.warnings.count, 1)
        XCTAssertTrue(loading.warnings[0].contains("broken.json"))
    }

    // MARK: - 本地状态（.trequest/state.json，不进 Git）

    func testLocalStateDefaultsToNoSelection() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        XCTAssertNil(store.loadLocalState().selectedEnvironmentID)
    }

    func testLocalStateRoundtripUnderGitignoredDirectory() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        let chosen = UUID()
        try store.saveLocalState(ProjectLocalState(selectedEnvironmentID: chosen))

        XCTAssertEqual(
            store.localStateFileURL.path,
            root.appendingPathComponent(".trequest/state.json").path,
            "本地状态必须落在 .trequest/ 下"
        )
        XCTAssertTrue(ProjectTemplates.gitignoreRules.contains(".trequest/"), ".trequest/ 必须在自动生成的 .gitignore 里")
        XCTAssertEqual(store.loadLocalState().selectedEnvironmentID, chosen)

        // 清回「无环境」
        try store.saveLocalState(ProjectLocalState(selectedEnvironmentID: nil))
        XCTAssertNil(store.loadLocalState().selectedEnvironmentID)

        // 不残留临时文件
        let entries = try FileManager.default.contentsOfDirectory(atPath: store.localDirectoryURL.path)
        XCTAssertTrue(entries.contains("state.json"))
        XCTAssertFalse(entries.contains { $0.hasSuffix(".tmp") }, "不应残留临时文件：\(entries)")
    }

    func testLocalStateToleratesBrokenAndPartialContent() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        let file = store.localStateFileURL
        let parent = file.deletingLastPathComponent()

        try Data("这不是 JSON".utf8).write(to: file)
        XCTAssertNil(store.loadLocalState().selectedEnvironmentID, "损坏的文件回退默认值")

        try Data("{\"selectedEnvironmentID\": \"not-a-uuid\", \"unknown\": 1}".utf8).write(to: file)
        XCTAssertNil(store.loadLocalState().selectedEnvironmentID, "非法 UUID 当没有")

        try Data("{\"selectedEnvironmentID\": null, \"schemaVersion\": 99}".utf8).write(to: file)
        let state = store.loadLocalState()
        XCTAssertNil(state.selectedEnvironmentID)
        XCTAssertEqual(state.schemaVersion, 99, "未知版本按原值读，不崩")

        let id = UUID()
        try Data("{\"id\": \"\(id.uuidString)\", \"selectedEnvironmentID\": \"\(id.uuidString)\"}".utf8).write(to: file)
        XCTAssertEqual(store.loadLocalState().selectedEnvironmentID, id)

        // 目录不在了也能写回来
        try FileManager.default.removeItem(at: parent)
        XCTAssertNoThrow(try store.saveLocalState(ProjectLocalState(selectedEnvironmentID: id)))
        XCTAssertEqual(store.loadLocalState().selectedEnvironmentID, id)
    }
}
