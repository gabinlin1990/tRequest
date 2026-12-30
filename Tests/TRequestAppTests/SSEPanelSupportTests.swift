import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// SSE 界面纯逻辑：预览 / 详情截断 / 耗时与计数文案 / 相位（`SSEPanelSupport.swift`）。
final class SSEPanelSupportTests: XCTestCase {

    private func event(_ data: String, event: String = "message", id: String? = nil, retry: Int? = nil) -> SSEEvent {
        SSEEvent(
            event: event,
            data: data,
            id: id,
            retryMilliseconds: retry,
            receivedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    func testListPreviewCollapsesWhitespace() {
        let value = event("line1\nline2\t  line3")
        XCTAssertEqual(SSEDisplaySupport.listPreview(of: value), "line1 line2 line3")
    }

    func testListPreviewEmptyAndWhitespaceOnly() {
        XCTAssertEqual(SSEDisplaySupport.listPreview(of: event("")), "（空 data）")
        XCTAssertEqual(SSEDisplaySupport.listPreview(of: event("  \n\t ")), "（空白 data）")
    }

    func testListPreviewTruncatesWithEllipsis() {
        let long = String(repeating: "a", count: 200)
        let preview = SSEDisplaySupport.listPreview(of: event(long))
        XCTAssertEqual(preview.count, SSEModelLimits.previewCharacterLimit + 1, "截到上限 + 省略号")
        XCTAssertTrue(preview.hasSuffix("…"))
        XCTAssertTrue(preview.hasPrefix(String(repeating: "a", count: SSEModelLimits.previewCharacterLimit)))

        let exact = String(repeating: "b", count: SSEModelLimits.previewCharacterLimit)
        XCTAssertEqual(SSEDisplaySupport.listPreview(of: event(exact)), exact, "正好等于上限不截断")
    }

    func testListPreviewKeepsJSONReadable() {
        let json = "{\"id\":1,\"name\":\"alice\"}"
        XCTAssertEqual(SSEDisplaySupport.listPreview(of: event(json)), json)
    }

    func testDetailTruncationBoundary() {
        let limit = SSEModelLimits.detailCharacterLimit
        let exact = String(repeating: "x", count: limit)
        let exactDetail = SSEDisplaySupport.detail(of: event(exact))
        XCTAssertFalse(exactDetail.isTruncated)
        XCTAssertEqual(exactDetail.text.count, limit)
        XCTAssertEqual(exactDetail.totalCharacters, limit)

        let longer = String(repeating: "y", count: limit + 10)
        let truncated = SSEDisplaySupport.detail(of: event(longer))
        XCTAssertTrue(truncated.isTruncated)
        XCTAssertEqual(truncated.text.count, limit)
        XCTAssertEqual(truncated.totalCharacters, limit + 10)
    }

    func testDetailPreservesMultilineData() {
        let multiline = "line1\nline2\nline3"
        let detail = SSEDisplaySupport.detail(of: event(multiline))
        XCTAssertEqual(detail.text, multiline)
        XCTAssertFalse(detail.isTruncated)
    }

    func testDurationText() {
        XCTAssertEqual(SSEDisplaySupport.durationText(0), "0 ms")
        XCTAssertEqual(SSEDisplaySupport.durationText(450), "450 ms")
        XCTAssertEqual(SSEDisplaySupport.durationText(999), "999 ms")
        XCTAssertEqual(SSEDisplaySupport.durationText(1000), "1.00 s")
        XCTAssertEqual(SSEDisplaySupport.durationText(1234), "1.23 s")
        XCTAssertEqual(SSEDisplaySupport.durationText(-5), "0 ms", "负数按 0")
    }

    func testEventCountText() {
        XCTAssertEqual(SSEDisplaySupport.eventCountText(total: 0, retained: 0, dropped: 0), "事件 0")
        XCTAssertEqual(SSEDisplaySupport.eventCountText(total: 12, retained: 12, dropped: 0), "事件 12")
        XCTAssertEqual(
            SSEDisplaySupport.eventCountText(total: 505, retained: 500, dropped: 5),
            "事件 505（界面保留最近 500 个）"
        )
    }

    func testPhaseTitlesAndActiveFlag() {
        XCTAssertEqual(SSEConnectionPhase.connecting.title, "连接中…")
        XCTAssertEqual(SSEConnectionPhase.open.title, "在线")
        XCTAssertEqual(SSEConnectionPhase.closed.title, "已结束")
        XCTAssertEqual(SSEConnectionPhase.failed.title, "出错")
        XCTAssertEqual(SSEConnectionPhase.stopped.title, "已停止")
        XCTAssertTrue(SSEConnectionPhase.connecting.isActive)
        XCTAssertTrue(SSEConnectionPhase.open.isActive)
        XCTAssertFalse(SSEConnectionPhase.closed.isActive)
        XCTAssertFalse(SSEConnectionPhase.failed.isActive)
        XCTAssertFalse(SSEConnectionPhase.stopped.isActive)
    }

    func testTimestampTextFormat() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let text = SSEDisplaySupport.timestampText(date)
        XCTAssertNotNil(text.range(of: #"^\d{2}:\d{2}:\d{2}\.\d{3}$"#, options: .regularExpression), text)
        XCTAssertEqual(SSEDisplaySupport.timestampText(date), text, "同一时间输出稳定")
    }

    func testStreamStateDurationAndActive() {
        let start = Date(timeIntervalSince1970: 1000)
        var state = SSEStreamState(phase: .connecting, startedAt: start)
        XCTAssertTrue(state.isActive)
        XCTAssertNil(state.durationMs, "进行中不算耗时")

        state.phase = .closed
        state.endedAt = start.addingTimeInterval(1.5)
        XCTAssertFalse(state.isActive)
        XCTAssertEqual(state.durationMs ?? -1, 1500, accuracy: 0.001)
    }
}
