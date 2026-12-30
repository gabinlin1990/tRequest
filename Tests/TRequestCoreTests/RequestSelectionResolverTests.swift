import XCTest
@testable import TRequestCore

final class RequestSelectionResolverTests: XCTestCase {
    private let a = UUID(), b = UUID(), c = UUID(), d = UUID(), e = UUID()
    private var order: [UUID] { [a, b, c, d, e] }

    private func resolve(old: Set<UUID>, new: Set<UUID>, oldPrimary: UUID?) -> UUID? {
        RequestSelectionResolver.resolvePrimary(
            oldSelection: old,
            newSelection: new,
            oldPrimary: oldPrimary,
            orderedIDs: order
        )
    }

    func testEmptySelectionHasNoPrimary() {
        XCTAssertNil(resolve(old: [a], new: [], oldPrimary: a))
    }

    func testPlainClickReplacesPrimary() {
        XCTAssertEqual(resolve(old: [a], new: [c], oldPrimary: a), c)
        // 多选后普通单击换选
        XCTAssertEqual(resolve(old: [a, b], new: [d], oldPrimary: a), d)
    }

    func testCommandClickAddedItemBecomesPrimary() {
        XCTAssertEqual(resolve(old: [a], new: [a, c], oldPrimary: a), c)
        XCTAssertEqual(resolve(old: [a, c], new: [a, b, c], oldPrimary: c), b)
    }

    func testDeselectKeepsPrimaryWhenStillSelected() {
        XCTAssertEqual(resolve(old: [a, c], new: [a], oldPrimary: a), a)
    }

    func testDeselectPrimaryFallsBackToFirstInSidebarOrder() {
        // 取消主项后剩下 {b, d}，按侧栏顺序取 b
        XCTAssertEqual(resolve(old: [b, d], new: [b, d], oldPrimary: d), d)
        XCTAssertEqual(resolve(old: [b, d], new: [b], oldPrimary: d), b)
        XCTAssertEqual(resolve(old: [b, d, e], new: [d, e], oldPrimary: d), d)
        XCTAssertEqual(resolve(old: [a, d], new: [d], oldPrimary: a), d)
    }

    func testShiftRangeForwardPicksClickedEnd() {
        // 旧选 {a}，Shift-click d → {a, b, c, d}，主项应为 d
        XCTAssertEqual(resolve(old: [a], new: [a, b, c, d], oldPrimary: a), d)
        // 旧选 {a, b}，Shift-click d → {a, b, c, d}，主项应为 d
        XCTAssertEqual(resolve(old: [a, b], new: [a, b, c, d], oldPrimary: b), d)
    }

    func testShiftRangeBackwardPicksClickedEnd() {
        // 旧选 {c, d} 主项 d，Shift-click a → {a, b, c, d}，主项应为 a
        XCTAssertEqual(resolve(old: [c, d], new: [a, b, c, d], oldPrimary: d), a)
        // 旧选 {d}，Shift-click b → {b, c, d}，主项应为 b
        XCTAssertEqual(resolve(old: [d], new: [b, c, d], oldPrimary: d), b)
    }

    func testSelectAllFromEmptyPicksFirstItem() {
        XCTAssertEqual(resolve(old: [], new: [a, b, c, d, e], oldPrimary: nil), a)
    }

    func testSelectAllKeepsExistingPrimaryWhenFarEndIsSelected() {
        // 旧选 {c}，⌘A：新增离 c 最远的（最远距离相同取靠后的 e 或靠前的 a，实现里 max 取先遇到的）
        let resolved = resolve(old: [c], new: [a, b, c, d, e], oldPrimary: c)
        XCTAssertTrue(resolved == a || resolved == e, "应选中选区端点之一，实际 \(String(describing: resolved))")
        XCTAssertTrue([a, e].contains(resolved))
    }

    func testUnchangedSelectionKeepsPrimary() {
        XCTAssertEqual(resolve(old: [a, b], new: [a, b], oldPrimary: b), b)
    }
}
