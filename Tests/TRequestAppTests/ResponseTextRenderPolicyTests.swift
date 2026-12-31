import XCTest
@testable import TRequestApp

/// 响应文本区渲染上限（`ResponseTextRenderPolicy`）：大响应默认只渲染前缀 +「显示全部」，
/// 小响应完全不变。纯逻辑单测：不建文本视图、不起 GUI。
final class ResponseTextRenderPolicyTests: XCTestCase {

    func testSmallTextIsRenderedInFullWithNoBanner() {
        let text = String(repeating: "a", count: 500)
        let plan = ResponseTextRenderPolicy.plan(for: text, showAll: false)
        XCTAssertEqual(plan.renderedText, text)
        XCTAssertEqual(plan.totalCharacterCount, 500)
        XCTAssertFalse(plan.isCapped)
        XCTAssertFalse(plan.isExpanded)
        XCTAssertEqual(plan.limit, ResponseTextRenderPolicy.defaultCharacterLimit)
    }

    func testTextExactlyAtLimitIsNotCapped() {
        let text = String(repeating: "b", count: ResponseTextRenderPolicy.defaultCharacterLimit)
        let plan = ResponseTextRenderPolicy.plan(for: text, showAll: false)
        XCTAssertFalse(plan.isCapped)
        XCTAssertEqual(plan.renderedText.count, ResponseTextRenderPolicy.defaultCharacterLimit)
    }

    func testLargeTextIsCappedToLimitByDefault() {
        let text = String(repeating: "x", count: ResponseTextRenderPolicy.defaultCharacterLimit + 1000)
        let plan = ResponseTextRenderPolicy.plan(for: text, showAll: false)
        XCTAssertTrue(plan.isCapped)
        XCTAssertFalse(plan.isExpanded)
        XCTAssertEqual(plan.renderedText.count, ResponseTextRenderPolicy.defaultCharacterLimit)
        XCTAssertEqual(plan.totalCharacterCount, text.count)
        XCTAssertTrue(text.hasPrefix(plan.renderedText), "默认渲染的必须是原文前缀")
    }

    func testShowAllRendersFullTextAndIsMarkedExpanded() {
        let text = String(repeating: "y", count: 50_000)
        let plan = ResponseTextRenderPolicy.plan(for: text, showAll: true)
        XCTAssertFalse(plan.isCapped)
        XCTAssertTrue(plan.isExpanded)
        XCTAssertEqual(plan.renderedText, text)
        XCTAssertEqual(plan.totalCharacterCount, 50_000)
        XCTAssertEqual(plan.renderedText.count, 50_000)
    }

    func testSmallTextIsNotMarkedExpandedEvenIfShowAllRequested() {
        let text = "tiny"
        let plan = ResponseTextRenderPolicy.plan(for: text, showAll: true)
        XCTAssertFalse(plan.isCapped)
        XCTAssertFalse(plan.isExpanded, "小文本没有提示条，showAll 状态无意义")
        XCTAssertEqual(plan.renderedText, "tiny")
    }

    func testCustomLimitAndZeroLimit() {
        let text = "0123456789"
        let limited = ResponseTextRenderPolicy.plan(for: text, showAll: false, limit: 4)
        XCTAssertTrue(limited.isCapped)
        XCTAssertEqual(limited.renderedText, "0123")
        XCTAssertEqual(limited.limit, 4)

        let zero = ResponseTextRenderPolicy.plan(for: text, showAll: false, limit: 0)
        XCTAssertTrue(zero.isCapped)
        XCTAssertEqual(zero.renderedText, "")
    }

    func testCountsGraphemeClustersNotUTF16Units() {
        // 200,001 个 emoji（每个 2 UTF-16 码元）：按 Character 计是 200,001 → 超过 32,000 上限；
        // 截断后仍是完整字符（不会劈坏代理对）。
        let text = String(repeating: "😀", count: 40_000)
        let plan = ResponseTextRenderPolicy.plan(for: text, showAll: false)
        XCTAssertTrue(plan.isCapped)
        XCTAssertEqual(plan.renderedText.count, ResponseTextRenderPolicy.defaultCharacterLimit)
        XCTAssertEqual(plan.renderedText.utf16.count, ResponseTextRenderPolicy.defaultCharacterLimit * 2)
    }

    func testEstimatedExtraMegabytesGrowsWithExtraCharacters() {
        XCTAssertEqual(ResponseTextRenderPolicy.estimatedExtraMegabytes(totalCharacterCount: 32_000), 0)
        XCTAssertEqual(ResponseTextRenderPolicy.estimatedExtraMegabytes(totalCharacterCount: 100), 0)
        // 195,894 - 32,000 = 163,894 字符 × 220 B ≈ 34 MB
        let big = ResponseTextRenderPolicy.estimatedExtraMegabytes(totalCharacterCount: 195_894)
        XCTAssertEqual(big, 34)
        XCTAssertGreaterThan(ResponseTextRenderPolicy.estimatedExtraMegabytes(totalCharacterCount: 290_914), big)
    }

    func testGroupedNumber() {
        XCTAssertEqual(ResponseTextRenderPolicy.groupedNumber(0), "0")
        XCTAssertEqual(ResponseTextRenderPolicy.groupedNumber(999), "999")
        XCTAssertEqual(ResponseTextRenderPolicy.groupedNumber(1000), "1,000")
        XCTAssertEqual(ResponseTextRenderPolicy.groupedNumber(32_000), "32,000")
        XCTAssertEqual(ResponseTextRenderPolicy.groupedNumber(195_894), "195,894")
        XCTAssertEqual(ResponseTextRenderPolicy.groupedNumber(-1234567), "-1,234,567")
    }
}
