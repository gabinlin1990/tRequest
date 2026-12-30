import XCTest
import TRequestCore
@testable import TRequestApp

/// AppModel 里的环境行为：环境切换的持久化（`.trequest/state.json`，不进 Git）、
/// 环境文件增删改（`environments/<id>.json`）、变量表防抖保存落盘。
/// 全部在临时目录里跑，不弹任何窗口 / 面板。
@MainActor
final class EnvironmentAppModelTests: XCTestCase {

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-app-env-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func stateFile(_ root: URL) -> URL {
        root.appendingPathComponent(".trequest/state.json")
    }

    private func environmentFiles(_ root: URL) -> [String] {
        let dir = root.appendingPathComponent("environments")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.sorted()
    }

    // MARK: - 选中环境的持久化

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    func testSelectedEnvironmentStartsEmptyAndPersistsAcrossReopen() throws {
        let root = makeTemporaryDirectory()
        let first = AppModel()
        first.openOrCreateProject(at: root)
        XCTAssertEqual(first.environments, [])
        XCTAssertNil(first.selectedEnvironmentID, "没有记录时默认无环境，不擅自选一个")

        let id = try XCTUnwrap(first.addEnvironment(named: "Staging"))
        XCTAssertEqual(first.environments.map { $0.name }, ["Staging"])
        XCTAssertNil(first.selectedEnvironmentID, "新建环境不会自动变成当前环境")

        first.selectEnvironment(id)
        XCTAssertEqual(first.selectedEnvironmentID, id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stateFile(root).path), "选择写到 .trequest/state.json")
        let saved = try JSONCoding.decode(ProjectLocalState.self, from: Data(contentsOf: stateFile(root)))
        XCTAssertEqual(saved.selectedEnvironmentID, id)

        // 重开同一个项目：恢复上次选中的环境
        let reopened = AppModel()
        reopened.openOrCreateProject(at: root)
        XCTAssertEqual(reopened.environments.map { $0.id }, [id])
        XCTAssertEqual(reopened.selectedEnvironmentID, id)

        // 切回「无环境」也记住
        reopened.selectEnvironment(nil)
        let third = AppModel()
        third.openOrCreateProject(at: root)
        XCTAssertNil(third.selectedEnvironmentID)
    }

    func testSelectEnvironmentIgnoresUnknownID() throws {
        let root = makeTemporaryDirectory()
        let model = AppModel()
        model.openOrCreateProject(at: root)
        let id = try XCTUnwrap(model.addEnvironment(named: "Dev"))
        model.selectEnvironment(UUID())
        XCTAssertNil(model.selectedEnvironmentID, "不存在的环境 id 不生效")
        model.selectEnvironment(id)
        model.selectEnvironment(UUID())
        XCTAssertEqual(model.selectedEnvironmentID, id, "无效 id 不会把当前环境清掉")
    }

    func testStoredSelectionOfDeletedEnvironmentFallsBackToNoEnvironment() throws {
        let root = makeTemporaryDirectory()
        let id = try XCTUnwrap({
            let model = AppModel()
            model.openOrCreateProject(at: root)
            let envID = model.addEnvironment(named: "Dev")
            model.selectEnvironment(envID)
            return envID
        }())
        // 直接把环境文件删掉（模拟手动删文件 / git 切分支）
        try FileManager.default.removeItem(at: root.appendingPathComponent("environments/\(id.uuidString).json"))

        let reopened = AppModel()
        reopened.openOrCreateProject(at: root)
        XCTAssertTrue(reopened.environments.isEmpty)
        XCTAssertNil(reopened.selectedEnvironmentID, "存着的环境不在了 → 无环境")
    }

    // MARK: - 环境文件的增删改

    func testAddRenameDeleteEnvironmentWriteAndRemoveFiles() throws {
        let root = makeTemporaryDirectory()
        let model = AppModel()
        model.openOrCreateProject(at: root)

        let first = try XCTUnwrap(model.addEnvironment(named: "Dev"))
        let second = try XCTUnwrap(model.addEnvironment(named: "Dev"))
        XCTAssertEqual(model.environments.map { $0.id }, [first, second])
        XCTAssertEqual(model.environments.map { $0.name }, ["Dev", "Dev 2"], "重名自动编号，id 各自保留")
        XCTAssertEqual(environmentFiles(root).count, 2)

        XCTAssertTrue(model.renameEnvironment(id: second, to: "Staging"))
        XCTAssertEqual(model.environments.map { $0.name }, ["Dev", "Staging"])
        XCTAssertEqual(environmentFiles(root).count, 2, "改名不新建文件（仍按 id 命名）")
        // 改成已有名字：自动编号（原来就叫「Dev 2」，改成被占用的「Dev」→「Dev 2」）
        XCTAssertTrue(model.renameEnvironment(id: second, to: "Dev"))
        XCTAssertEqual(model.environments.map { $0.name }, ["Dev", "Dev 2"])
        XCTAssertFalse(model.renameEnvironment(id: second, to: "Dev 2"), "名字没变不算改动")
        // 空名忽略
        XCTAssertFalse(model.renameEnvironment(id: first, to: "  "))
        XCTAssertEqual(model.environments.map { $0.name }, ["Dev", "Dev 2"])

        // 选中的环境被删：回到无环境并落盘
        model.selectEnvironment(second)
        XCTAssertEqual(model.selectedEnvironmentID, second)
        XCTAssertTrue(model.deleteEnvironment(id: second))
        XCTAssertEqual(model.environments.map { $0.id }, [first])
        XCTAssertNil(model.selectedEnvironmentID)
        XCTAssertEqual(environmentFiles(root), ["\(first.uuidString).json"])
        let saved = try JSONCoding.decode(ProjectLocalState.self, from: Data(contentsOf: stateFile(root)))
        XCTAssertNil(saved.selectedEnvironmentID)

        // 重开验证磁盘状态
        let reopened = AppModel()
        reopened.openOrCreateProject(at: root)
        XCTAssertEqual(reopened.environments.map { $0.id }, [first])
        XCTAssertNil(reopened.selectedEnvironmentID)
    }

    // MARK: - 变量表自动保存

    func testSetEnvironmentVariablesUpdatesMemoryAndFlushesToDisk() throws {
        let root = makeTemporaryDirectory()
        let model = AppModel()
        model.openOrCreateProject(at: root)
        let id = try XCTUnwrap(model.addEnvironment(named: "QA"))

        model.setEnvironmentVariables(id: id, [
            KeyValueItem(key: "baseUrl", value: "https://qa.example.com"),
            KeyValueItem(key: "off", value: "x", enabled: false)
        ])
        XCTAssertEqual(model.environment(withID: id)?.variables.map { $0.key }, ["baseUrl", "off"], "内存立即更新")

        // 防抖还没到：文件里暂时还是旧的；主动 flush 后落盘
        model.flushEnvironmentSaves()
        let reopened = AppModel()
        reopened.openOrCreateProject(at: root)
        let loaded = try XCTUnwrap(reopened.environment(withID: id))
        XCTAssertEqual(loaded.variables.map { $0.key }, ["baseUrl", "off"])
        XCTAssertEqual(loaded.variables.map { $0.value }, ["https://qa.example.com", "x"])
        XCTAssertEqual(loaded.variables.map { $0.enabled }, [true, false])
        XCTAssertEqual(loaded.variableContext, ["baseUrl": "https://qa.example.com"], "禁用的变量不进上下文")
    }

    func testFlushSkipsDeletedEnvironment() throws {
        let root = makeTemporaryDirectory()
        let model = AppModel()
        model.openOrCreateProject(at: root)
        let id = try XCTUnwrap(model.addEnvironment(named: "QA"))
        model.setEnvironmentVariables(id: id, [KeyValueItem(key: "a", value: "1")])
        // 还没 flush 就删掉：不该把删掉的环境又写回磁盘
        XCTAssertTrue(model.deleteEnvironment(id: id))
        model.flushEnvironmentSaves()
        XCTAssertTrue(environmentFiles(root).isEmpty)
    }

    // MARK: - 草稿变量提示（请求区的「未定义变量」小字）

    func testDraftVariableHintReflectsDraftAndCurrentEnvironment() throws {
        let root = makeTemporaryDirectory()
        let model = AppModel()
        model.openOrCreateProject(at: root)
        model.newRequest()
        model.draftURL = "{{baseUrl}}/users/{{id}}"
        model.refreshVariableHintNow()
        XCTAssertEqual(model.draftVariableHint, "未定义变量：baseUrl、id", "没有环境时两个都未定义")

        let id = try XCTUnwrap(model.addEnvironment(named: "QA"))
        model.setEnvironmentVariables(id: id, [KeyValueItem(key: "baseUrl", value: "https://qa.example.com")])
        model.refreshVariableHintNow()
        XCTAssertEqual(model.draftVariableHint, "未定义变量：baseUrl、id", "只是新建了环境，还没切过去")

        model.selectEnvironment(id)
        model.refreshVariableHintNow()
        XCTAssertEqual(model.draftVariableHint, "未定义变量：id", "选了只定义了 baseUrl 的环境")

        model.setEnvironmentVariables(id: id, [
            KeyValueItem(key: "baseUrl", value: "https://qa.example.com"),
            KeyValueItem(key: "id", value: "42")
        ])
        model.refreshVariableHintNow()
        XCTAssertNil(model.draftVariableHint, "变量补齐后提示消失")

        model.draftHeaders = [KeyValueItem(key: "Authorization", value: "Bearer {{cred:sso}}")]
        model.refreshVariableHintNow()
        XCTAssertEqual(model.draftVariableHint, "未解析凭证：sso")

        // 切回无环境：两个普通变量重新变成未定义，凭证仍提示
        model.selectEnvironment(nil)
        model.refreshVariableHintNow()
        XCTAssertEqual(model.draftVariableHint, "未定义变量：baseUrl、id；未解析凭证：sso")
    }

    // MARK: - 提示是防抖缓存（Q2）：不在 body 里逐键重算

    func testDraftVariableHintIsCachedUntilExplicitRefreshOrDebounce() async throws {
        let root = makeTemporaryDirectory()
        let model = AppModel()
        model.openOrCreateProject(at: root)
        model.newRequest()
        model.draftURL = "{{cachedVar}}/x"
        // 草稿改了但还没到 0.3s 防抖点：缓存值仍是旧值（视图只读缓存，不会每键重算）
        XCTAssertNil(model.draftVariableHint)

        // 显式刷新立刻更新
        model.refreshVariableHintNow()
        XCTAssertEqual(model.draftVariableHint, "未定义变量：cachedVar")

        // 调度防抖刷新：0.3 秒后自动更新
        model.draftURL = "https://api.test/ok"
        model.scheduleVariableHintRefresh()
        XCTAssertEqual(model.draftVariableHint, "未定义变量：cachedVar", "防抖期间还是旧值")
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, model.draftVariableHint != nil {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNil(model.draftVariableHint, "防抖到点后自动重算")
    }
}
