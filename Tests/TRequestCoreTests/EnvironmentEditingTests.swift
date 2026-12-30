import XCTest
@testable import TRequestCore

final class EnvironmentEditingTests: XCTestCase {

    // MARK: - 重名处理

    func testUniqueNameAppendsNumberOnCollision() {
        let existing = [
            APIEnvironment(name: "新环境"),
            APIEnvironment(name: "新环境 2"),
            APIEnvironment(name: "Staging")
        ]
        XCTAssertEqual(EnvironmentEditing.uniqueName("新环境", in: existing), "新环境 3")
        XCTAssertEqual(EnvironmentEditing.uniqueName("新环境 2", in: existing), "新环境 2 2")
        XCTAssertEqual(EnvironmentEditing.uniqueName("Staging", in: existing), "Staging 2")
        XCTAssertEqual(EnvironmentEditing.uniqueName("Production", in: existing), "Production")
        XCTAssertEqual(EnvironmentEditing.uniqueName("  Production  ", in: existing), "Production", "名字去两端空白")
        XCTAssertEqual(EnvironmentEditing.uniqueName("   ", in: existing), "新环境 3", "空白名回退默认名后照样去重")
        XCTAssertEqual(EnvironmentEditing.uniqueName("   ", in: []), EnvironmentEditing.defaultName)
        XCTAssertEqual(EnvironmentEditing.uniqueName("Dev", in: []), "Dev")
    }

    func testUniqueNameExcludingSelfKeepsOwnName() {
        let env = APIEnvironment(name: "Dev")
        let staged = APIEnvironment(name: "Staging")
        XCTAssertEqual(
            EnvironmentEditing.uniqueName("Dev", in: [env, staged], excluding: env.id),
            "Dev",
            "正在改名的那条自己占的名字不算冲突"
        )
        XCTAssertEqual(
            EnvironmentEditing.uniqueName("Staging", in: [env, staged], excluding: env.id),
            "Staging 2"
        )
    }

    // MARK: - 新建 / 改名 / 删除

    func testMakeEnvironmentAndAddEnvironment() {
        var list: [APIEnvironment] = []
        let first = EnvironmentEditing.addEnvironment(to: &list)
        XCTAssertEqual(first.name, "新环境")
        XCTAssertTrue(first.variables.isEmpty)

        let second = EnvironmentEditing.addEnvironment(named: "新环境", to: &list, variables: [KeyValueItem(key: "a", value: "1")])
        XCTAssertEqual(second.name, "新环境 2")
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(second.variables.count, 1)
        XCTAssertEqual(list.map { $0.id }, [first.id, second.id])
    }

    func testRenameEnvironmentDeduplicatesAndPreservesID() {
        let dev = APIEnvironment(name: "Dev")
        let staging = APIEnvironment(name: "Staging")
        var list = [dev, staging]

        XCTAssertTrue(EnvironmentEditing.renameEnvironment(id: dev.id, to: "  QA  ", in: &list))
        XCTAssertEqual(list[0].name, "QA")
        XCTAssertEqual(list[0].id, dev.id, "改名保留 id")

        // 改成已存在的名字：自动编号
        XCTAssertTrue(EnvironmentEditing.renameEnvironment(id: dev.id, to: "Staging", in: &list))
        XCTAssertEqual(list[0].name, "Staging 2")

        // 改成自己现在的名字：不算改动
        XCTAssertFalse(EnvironmentEditing.renameEnvironment(id: dev.id, to: "Staging 2", in: &list))
        // 空名忽略
        XCTAssertFalse(EnvironmentEditing.renameEnvironment(id: dev.id, to: "   ", in: &list))
        XCTAssertEqual(list[0].name, "Staging 2")
        // 找不到 id
        XCTAssertFalse(EnvironmentEditing.renameEnvironment(id: UUID(), to: "X", in: &list))
    }

    func testRemoveEnvironmentReturnsRemovedAndKeepsOthers() {
        let first = APIEnvironment(name: "A")
        let second = APIEnvironment(name: "B")
        var list = [first, second]

        let removed = EnvironmentEditing.removeEnvironment(id: first.id, from: &list)
        XCTAssertEqual(removed?.id, first.id)
        XCTAssertEqual(list.map { $0.id }, [second.id])
        XCTAssertNil(EnvironmentEditing.removeEnvironment(id: first.id, from: &list))
    }

    func testSortedMatchesStoreOrdering() {
        let list = [
            APIEnvironment(name: "staging"),
            APIEnvironment(name: "Dev"),
            APIEnvironment(name: "Prod")
        ]
        XCTAssertEqual(EnvironmentEditing.sorted(list).map { $0.name }, ["Dev", "Prod", "staging"])
    }

    // MARK: - 选中环境恢复

    func testRestoredSelection() {
        let a = APIEnvironment(name: "A")
        let b = APIEnvironment(name: "B")
        XCTAssertEqual(EnvironmentEditing.restoredSelection(storedID: b.id, in: [a, b]), b.id)
        XCTAssertNil(EnvironmentEditing.restoredSelection(storedID: UUID(), in: [a, b]), "存着的环境已被删：回到无环境")
        XCTAssertNil(EnvironmentEditing.restoredSelection(storedID: nil, in: [a, b]), "没有记录：默认无环境，不擅自选第一个")
    }
}
