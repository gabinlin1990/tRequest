import XCTest
@testable import TRequestApp

/// 响应文本区渲染策略（`ResponseTextRenderPolicy`）：小文本内联 NSTextView，大文本走按行虚拟化
/// （显示文本落盘、按可见行 `pread`）。纯逻辑单测：不建视图、不起 GUI。
final class ResponseTextRenderPolicyTests: XCTestCase {

    func testSmallTextStaysInline() {
        XCTAssertFalse(ResponseTextRenderPolicy.shouldVirtualize(text: ""))
        XCTAssertFalse(ResponseTextRenderPolicy.shouldVirtualize(text: "{\"a\":1}"))
        XCTAssertFalse(ResponseTextRenderPolicy.shouldVirtualize(characterCount: 1))
    }

    func testExactlyAtThresholdStaysInline() {
        let threshold = ResponseTextRenderPolicy.virtualizationThreshold
        XCTAssertEqual(threshold, 32_000, "阈值保持 32,000 字符（超过才虚拟化，不再截断）")
        XCTAssertFalse(ResponseTextRenderPolicy.shouldVirtualize(characterCount: threshold))
        XCTAssertTrue(ResponseTextRenderPolicy.shouldVirtualize(characterCount: threshold + 1))
    }

    func testLargeTextIsVirtualizedByCharacterCount() {
        // 195,894 字符（200 KB 紧凑 JSON）→ 虚拟化
        XCTAssertTrue(ResponseTextRenderPolicy.shouldVirtualize(characterCount: 195_894))
        // 按 Character 计，emoji 不劈代理对：40,000 个 emoji（每 2 UTF-16 码元）字符数 40,000 → 虚拟化
        let emoji = String(repeating: "😀", count: 40_000)
        XCTAssertTrue(ResponseTextRenderPolicy.shouldVirtualize(text: emoji))
        XCTAssertFalse(ResponseTextRenderPolicy.shouldVirtualize(text: String(repeating: "😀", count: 16_000)))
    }

    func testCustomThresholdZeroAndNegative() {
        XCTAssertFalse(ResponseTextRenderPolicy.shouldVirtualize(characterCount: 0, threshold: 0))
        XCTAssertTrue(ResponseTextRenderPolicy.shouldVirtualize(characterCount: 1, threshold: 0))
        // 负数阈值按 0 处理（空文本仍不虚拟化）
        XCTAssertFalse(ResponseTextRenderPolicy.shouldVirtualize(characterCount: 0, threshold: -10))
        XCTAssertTrue(ResponseTextRenderPolicy.shouldVirtualize(text: "abcd", threshold: 3))
    }
}
