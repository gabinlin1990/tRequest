import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// WebSocket 界面纯逻辑：时间线缓冲（条数 / 文本字节裁剪 + 丢弃计数）、预览 / 二进制摘要 / 详情截断、
/// 字节与时间文案、关闭码说明、状态 / 计数 / Ping 文案。
final class WebSocketSupportTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - WebSocketMessageBuffer

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    func testBufferAppendsInOrderAndAssignsIncreasingIDs() {
        var buffer = WebSocketMessageBuffer(maxMessages: 500, maxTextBytes: 1024)
        let first = buffer.append(direction: .received, kind: .text, text: "hello", byteCount: 5, time: t0)
        let second = buffer.append(direction: .sent, kind: .text, text: "world", byteCount: 5, time: t0.addingTimeInterval(1))
        let third = buffer.append(direction: .received, kind: .binary, preview: Data([0xab, 0xcd]), byteCount: 4096, time: t0.addingTimeInterval(2))

        XCTAssertEqual([first.id, second.id, third.id], [1, 2, 3])
        XCTAssertEqual(buffer.items.map(\.id), [1, 2, 3])
        XCTAssertEqual(buffer.items.map(\.direction), [.received, .sent, .received])
        XCTAssertEqual(buffer.items.map(\.kind), [.text, .text, .binary])
        XCTAssertEqual(buffer.items[2].preview, Data([0xab, 0xcd]))
        XCTAssertEqual(buffer.items[2].byteCount, 4096)
        XCTAssertEqual(buffer.totalAppended, 3)
        XCTAssertEqual(buffer.droppedCount, 0)
        XCTAssertEqual(buffer.retainedTextBytes, 10)
    }

    func testBufferTrimsOldestAtMessageLimitAndCountsDropped() {
        var buffer = WebSocketMessageBuffer(maxMessages: 3, maxTextBytes: 1024)
        for index in 1...5 {
            buffer.append(direction: .received, kind: .text, text: "m\(index)", byteCount: 2, time: t0.addingTimeInterval(Double(index)))
        }
        XCTAssertEqual(buffer.items.map(\.text), ["m3", "m4", "m5"], "超上限丢最旧的，保留最近 3 条")
        XCTAssertEqual(buffer.items.map(\.id), [3, 4, 5], "id 仍是单调递增的累计序号")
        XCTAssertEqual(buffer.droppedCount, 2)
        XCTAssertEqual(buffer.totalAppended, 5)
        XCTAssertEqual(buffer.retainedTextBytes, 6, "被挤掉的文本不再计入保留字节")
    }

    func testBufferTrimsOldestAtTextByteBudget() {
        var buffer = WebSocketMessageBuffer(maxMessages: 500, maxTextBytes: 10)
        buffer.append(direction: .received, kind: .text, text: "12345", byteCount: 5, time: t0)   // 5
        buffer.append(direction: .received, kind: .text, text: "67890", byteCount: 5, time: t0)   // 10
        XCTAssertEqual(buffer.items.count, 2)
        buffer.append(direction: .sent, kind: .text, text: "abc", byteCount: 3, time: t0)         // 13 > 10 → 丢第一条 → 8
        XCTAssertEqual(buffer.items.map(\.text), ["67890", "abc"])
        XCTAssertEqual(buffer.droppedCount, 1)
        XCTAssertEqual(buffer.retainedTextBytes, 8)

        // 再来一条大的：10 + 3 + 3 = 16 → 丢 67890 → 6；仍 ≤ 10
        buffer.append(direction: .sent, kind: .text, text: "def", byteCount: 3, time: t0)
        XCTAssertEqual(buffer.items.map(\.text), ["abc", "def"])
        XCTAssertEqual(buffer.droppedCount, 2)
        XCTAssertEqual(buffer.retainedTextBytes, 6)
    }

    func testBufferBinaryDoesNotCountTowardTextBudget() {
        var buffer = WebSocketMessageBuffer(maxMessages: 500, maxTextBytes: 8)
        buffer.append(direction: .received, kind: .text, text: "12345678", byteCount: 8, time: t0)
        buffer.append(direction: .received, kind: .binary, preview: Data([1, 2, 3]), byteCount: 500_000, time: t0)
        XCTAssertEqual(buffer.items.count, 2, "二进制只留预览，不占文本字节预算（也不因总大小被挤掉）")
        XCTAssertEqual(buffer.retainedTextBytes, 8)
        XCTAssertEqual(buffer.droppedCount, 0)
    }

    func testBufferClearResetsItemsCountersAndIDs() {
        var buffer = WebSocketMessageBuffer(maxMessages: 2, maxTextBytes: 1024)
        for index in 1...4 {
            buffer.append(direction: .received, kind: .text, text: "m\(index)", byteCount: 2, time: t0)
        }
        XCTAssertEqual(buffer.items.count, 2)
        XCTAssertEqual(buffer.droppedCount, 2)

        buffer.clear()
        XCTAssertTrue(buffer.items.isEmpty)
        XCTAssertEqual(buffer.droppedCount, 0)
        XCTAssertEqual(buffer.totalAppended, 0)
        XCTAssertEqual(buffer.retainedTextBytes, 0)

        let item = buffer.append(direction: .sent, kind: .text, text: "fresh", byteCount: 5, time: t0)
        XCTAssertEqual(item.id, 1, "清空后 id 从 1 重新计")
    }

    // MARK: - 预览 / 详情

    func testTextPreviewCollapsesWhitespaceTruncatesAndHandlesEmpty() {
        XCTAssertEqual(WSDisplaySupport.textPreview("  hello \n  world\t!"), "hello world !")
        XCTAssertEqual(WSDisplaySupport.textPreview(""), "（空文本）")
        XCTAssertEqual(WSDisplaySupport.textPreview("   \n\t "), "（空白文本）")
        XCTAssertEqual(WSDisplaySupport.textPreview("abcdef", limit: 3), "abc…")
        XCTAssertEqual(WSDisplaySupport.textPreview("abc", limit: 3), "abc")
    }

    func testBinarySummaryShowsHexEllipsisAndSize() {
        let preview = Data([0x61, 0x62, 0x63])
        XCTAssertEqual(
            WSDisplaySupport.binarySummary(byteCount: 3, preview: preview),
            "[binary 3 B] 61 62 63"
        )
        XCTAssertEqual(
            WSDisplaySupport.binarySummary(byteCount: 2048, preview: preview),
            "[binary 2.0 KB] 61 62 63 …",
            "预览不足总长时末尾加 …（只留前 64 字节预览）"
        )
        XCTAssertEqual(WSDisplaySupport.binarySummary(byteCount: 0, preview: Data()), "[binary 0 B]")
    }

    func testHexStringUsesLowercaseAndPrefixLimit() {
        let data = Data([0x00, 0x0f, 0x10, 0xff])
        XCTAssertEqual(WSDisplaySupport.hexString(data), "00 0f 10 ff")
        XCTAssertEqual(WSDisplaySupport.hexString(data, limit: 2), "00 0f")
        XCTAssertEqual(WSDisplaySupport.hexString(data, limit: 0), "")
    }

    func testDetailOfTextTruncatesAtLimit() {
        let item = WSMessageItem(id: 1, direction: .received, kind: .text, time: t0, text: "0123456789", preview: Data(), byteCount: 10)
        let full = WSDisplaySupport.detail(of: item, limit: 20)
        XCTAssertEqual(full.text, "0123456789")
        XCTAssertFalse(full.isTruncated)
        XCTAssertEqual(full.totalCharacters, 10)

        let cut = WSDisplaySupport.detail(of: item, limit: 4)
        XCTAssertEqual(cut.text, "0123")
        XCTAssertTrue(cut.isTruncated)
        XCTAssertEqual(cut.totalCharacters, 10)
    }

    func testDetailOfBinaryShowsPreviewHexAndTotalSizeNote() {
        let item = WSMessageItem(id: 2, direction: .received, kind: .binary, time: t0, text: nil, preview: Data([0xde, 0xad]), byteCount: 4096)
        let detail = WSDisplaySupport.detail(of: item)
        XCTAssertTrue(detail.text.hasPrefix("de ad\n\n"), detail.text)
        XCTAssertTrue(detail.text.contains("4.0 KB"), detail.text)
        XCTAssertTrue(detail.text.contains("4096 字节"), detail.text)
        XCTAssertTrue(detail.text.contains("仅保留前 2 字节预览"), detail.text)
        XCTAssertFalse(detail.isTruncated)

        let empty = WSMessageItem(id: 3, direction: .received, kind: .binary, time: t0, text: nil, preview: Data(), byteCount: 0)
        XCTAssertTrue(WSDisplaySupport.detail(of: empty).text.hasPrefix("（空二进制消息）"))
    }

    func testLinePreviewRoutesTextAndBinary() {
        let text = WSMessageItem(id: 1, direction: .sent, kind: .text, time: t0, text: "  ping  ", preview: Data(), byteCount: 4)
        XCTAssertEqual(WSDisplaySupport.linePreview(of: text), "ping")
        let binary = WSMessageItem(id: 2, direction: .received, kind: .binary, time: t0, text: nil, preview: Data([0x01]), byteCount: 10)
        XCTAssertEqual(WSDisplaySupport.linePreview(of: binary), "[binary 10 B] 01 …")
    }

    // MARK: - 格式化

    func testFormatByteCount() {
        XCTAssertEqual(WSDisplaySupport.formatByteCount(0), "0 B")
        XCTAssertEqual(WSDisplaySupport.formatByteCount(1023), "1023 B")
        XCTAssertEqual(WSDisplaySupport.formatByteCount(1024), "1.0 KB")
        XCTAssertEqual(WSDisplaySupport.formatByteCount(1536), "1.5 KB")
        XCTAssertEqual(WSDisplaySupport.formatByteCount(1_048_576), "1.00 MB")
        XCTAssertEqual(WSDisplaySupport.formatByteCount(-5), "0 B")
    }

    func testDurationAndTimestampText() {
        XCTAssertEqual(WSDisplaySupport.durationText(12.4), "12 ms")
        XCTAssertEqual(WSDisplaySupport.durationText(1500), "1.50 s")
        XCTAssertEqual(WSDisplaySupport.durationText(-1), "0 ms")
        // HH:mm:ss（本地时区，长度与分隔符固定）
        let text = WSDisplaySupport.timestampText(t0)
        XCTAssertEqual(text.count, 8)
        XCTAssertEqual(text.split(separator: ":").count, 3)
    }

    func testCloseCodeTextAndStatusDetail() {
        XCTAssertEqual(WSDisplaySupport.closeCodeText(1000), "1000 正常关闭")
        XCTAssertEqual(WSDisplaySupport.closeCodeText(1001), "1001 离开")
        XCTAssertEqual(WSDisplaySupport.closeCodeText(4999), "4999")

        var state = WebSocketStreamState(phase: .connecting, url: "ws://a/b", startedAt: t0)
        XCTAssertEqual(WSDisplaySupport.statusDetail(for: state), "正在连接…")

        state.phase = .open
        XCTAssertEqual(WSDisplaySupport.statusDetail(for: state), "在线")
        state.protocolName = "chat"
        XCTAssertEqual(WSDisplaySupport.statusDetail(for: state), "在线 · 子协议 chat")

        state.phase = .closed
        state.closeCode = 1001
        state.closeReason = "bye"
        XCTAssertEqual(WSDisplaySupport.statusDetail(for: state), "已断开 · 1001 离开 · 原因：bye")
        state.closeReason = nil
        XCTAssertEqual(WSDisplaySupport.statusDetail(for: state), "已断开 · 1001 离开")
        state.closeCode = nil
        XCTAssertEqual(WSDisplaySupport.statusDetail(for: state), "已断开")

        state.phase = .failed
        state.errorMessage = "握手失败：HTTP 401"
        XCTAssertEqual(WSDisplaySupport.statusDetail(for: state), "握手失败：HTTP 401")
        state.errorMessage = nil
        XCTAssertEqual(WSDisplaySupport.statusDetail(for: state), "连接失败")

        state.phase = .stopped
        XCTAssertEqual(WSDisplaySupport.statusDetail(for: state), "已停止")
    }

    func testCountsAndPingText() {
        XCTAssertEqual(WSDisplaySupport.countsText(sent: 2, received: 3, dropped: 0), "发送 2 · 接收 3")
        XCTAssertEqual(WSDisplaySupport.countsText(sent: 0, received: 0, dropped: 4), "发送 0 · 接收 0 · 丢弃 4")
        XCTAssertEqual(WSDisplaySupport.pingText(lastPingMs: nil, isPinging: false, failed: false), "—")
        XCTAssertEqual(WSDisplaySupport.pingText(lastPingMs: 12.6, isPinging: false, failed: false), "13 ms")
        XCTAssertEqual(WSDisplaySupport.pingText(lastPingMs: 12.6, isPinging: true, failed: false), "Ping…")
        XCTAssertEqual(WSDisplaySupport.pingText(lastPingMs: 12.6, isPinging: false, failed: true), "失败")
    }

    func testPhaseTitlesAndActiveFlags() {
        XCTAssertEqual(WSConnectionPhase.connecting.title, "连接中…")
        XCTAssertEqual(WSConnectionPhase.open.title, "在线")
        XCTAssertEqual(WSConnectionPhase.closed.title, "已断开")
        XCTAssertEqual(WSConnectionPhase.failed.title, "失败")
        XCTAssertEqual(WSConnectionPhase.stopped.title, "已停止")
        XCTAssertTrue(WSConnectionPhase.connecting.isActive)
        XCTAssertTrue(WSConnectionPhase.open.isActive)
        XCTAssertFalse(WSConnectionPhase.closed.isActive)
        XCTAssertFalse(WSConnectionPhase.failed.isActive)
        XCTAssertFalse(WSConnectionPhase.stopped.isActive)

        var state = WebSocketStreamState(phase: .open, url: "ws://a/b", startedAt: t0)
        XCTAssertNil(state.durationMs, "进行中不算耗时")
        state.endedAt = t0.addingTimeInterval(1.5)
        XCTAssertEqual(state.durationMs ?? 0, 1500, accuracy: 0.001)
    }
}
