import XCTest
@testable import TRequestCore

/// `SSEParser`：按 WHATWG 规范增量解析（行尾 / 字段 / 注释 / 跨 chunk UTF-8 / 上限保护）。
final class SSEParserTests: XCTestCase {

    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeParser(limits: SSEParser.Limits = .default, date: Date? = nil) -> SSEParser {
        let stamp = date ?? fixedDate
        return SSEParser(limits: limits, now: { stamp })
    }

    // MARK: - 基本派发

    func testSingleEventDispatchesOnBlankLine() {
        var parser = makeParser()
        let events = parser.feed("data: hello\n\n")
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.event, "message", "没写 event 字段缺省 message")
        XCTAssertEqual(events.first?.data, "hello")
        XCTAssertNil(events.first?.id)
        XCTAssertNil(events.first?.retryMilliseconds)
        XCTAssertEqual(events.first?.receivedAt, fixedDate)
    }

    func testMultipleEventsInOneChunk() {
        var parser = makeParser()
        let events = parser.feed("data: 1\n\ndata: 2\n\n")
        XCTAssertEqual(events.map(\.data), ["1", "2"])
    }

    func testUnfinishedBlockWaitsForBlankLine() {
        var parser = makeParser()
        XCTAssertTrue(parser.feed("data: first\n").isEmpty, "没有空行不派发")
        XCTAssertTrue(parser.hasPendingEventBlock)
        let events = parser.feed("\n")
        XCTAssertEqual(events.map(\.data), ["first"])
        XCTAssertFalse(parser.hasPendingEventBlock)
    }

    func testMultilineDataJoinedWithNewline() {
        var parser = makeParser()
        let events = parser.feed("data: line1\ndata: line2\ndata:line3\n\n")
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.data, "line1\nline2\nline3", "多行 data 用 \\n 连接；冒号后没空格也算")
    }

    func testEventFieldCustomNameAndResetToDefault() {
        var parser = makeParser()
        let events = parser.feed("event: ping\ndata: a\n\ndata: b\n\n")
        XCTAssertEqual(events.map(\.event), ["ping", "message"], "事件类型派发后重置，下一条回 default message")
        XCTAssertEqual(events.map(\.data), ["a", "b"])
    }

    func testEventTypeWithoutDataDoesNotDispatchAndResetsType() {
        var parser = makeParser()
        let events = parser.feed("event: ping\n\n")
        XCTAssertTrue(events.isEmpty, "data 缓冲为空不派发")
        let next = parser.feed("data: ok\n\n")
        XCTAssertEqual(next.count, 1)
        XCTAssertEqual(next.first?.event, "message", "上一条的 event 类型没泄漏到这一条")
    }

    func testDataFieldWithEmptyValueDispatchesEmptyString() {
        var parser = makeParser()
        let events = parser.feed("data:\n\n")
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.data, "", "data: 有空值 → data 缓冲非空（换行）→ 派发空 data")
    }

    func testDataFieldWithoutColonTreatedAsEmptyValue() {
        var parser = makeParser()
        let events = parser.feed("data\n\n")
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.data, "")
    }

    func testBlankLinesAloneDispatchNothing() {
        var parser = makeParser()
        XCTAssertTrue(parser.feed("\n\n\n").isEmpty)
        let events = parser.feed("data: x\n\n\n\n")
        XCTAssertEqual(events.map(\.data), ["x"])
    }

    func testCommentLinesIgnored() {
        var parser = makeParser()
        let events = parser.feed(": keep-alive\ndata: hi\n: trailing comment\n\n")
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.data, "hi")
        XCTAssertTrue(parser.feed(": only comment\n\n").isEmpty)
    }

    func testUnknownFieldsIgnored() {
        var parser = makeParser()
        let events = parser.feed("foo: bar\nevent: custom\nbaz\ndata: v\n\n")
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.event, "custom")
        XCTAssertEqual(events.first?.data, "v")
    }

    func testLeadingSpaceStrippedOnlyOnce() {
        var parser = makeParser()
        let events = parser.feed("data:  two spaces\n\n")
        XCTAssertEqual(events.first?.data, " two spaces", "只去掉冒号后的一个空格")
    }

    // MARK: - id / retry

    func testIdPersistsAcrossEventsAndCanBeReset() {
        var parser = makeParser()
        let first = parser.feed("id: 42\ndata: a\n\n")
        XCTAssertEqual(first.first?.id, "42")
        let second = parser.feed("data: b\n\n")
        XCTAssertEqual(second.first?.id, "42", "last event ID 跨事件保留")
        let reset = parser.feed("id:\ndata: c\n\n")
        XCTAssertNil(reset.first?.id, "id: 空值把 last event ID 重置为空")
        XCTAssertEqual(parser.lastEventID, nil)
    }

    func testIdWithNULIgnored() {
        var parser = makeParser()
        _ = parser.feed("id: good\ndata: a\n\n")
        let events = parser.feed("id: bad\u{0}id\ndata: b\n\n")
        XCTAssertEqual(events.first?.id, "good", "含 NUL 的 id 整条忽略，保留上一个 last event ID")
    }

    func testRetryParsingAndInvalidValuesIgnored() {
        var parser = makeParser()
        let events = parser.feed("retry: 3000\ndata: x\n\n")
        XCTAssertEqual(events.first?.retryMilliseconds, 3000)
        XCTAssertEqual(parser.retryMilliseconds, 3000)

        // 非纯数字 / 负数 / 空值一律忽略
        let ignored = parser.feed("retry: abc\nretry: 12x\nretry: -5\nretry:\ndata: y\n\n")
        XCTAssertNil(ignored.first?.retryMilliseconds)
        XCTAssertEqual(parser.retryMilliseconds, 3000, "非法 retry 不覆盖旧值")

        // 没有 data 的 retry 块不派发事件，但会更新重连间隔
        let none = parser.feed("retry: 1500\n\n")
        XCTAssertTrue(none.isEmpty)
        XCTAssertEqual(parser.retryMilliseconds, 1500)
        XCTAssertNil(parser.lastEventID)
    }

    // MARK: - 换行

    func testCRLFLineEndings() {
        var parser = makeParser()
        let events = parser.feed("event: a\r\ndata: 1\r\n\r\n")
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.event, "a")
        XCTAssertEqual(events.first?.data, "1")
    }

    func testCROnlyLineEndings() {
        var parser = makeParser()
        let events = parser.feed("data: 1\r\rdata: 2\r\r")
        XCTAssertEqual(events.map(\.data), ["1", "2"])
    }

    func testCRLFForBlankLineDispatches() {
        var parser = makeParser()
        let events = parser.feed("data: a\r\n\r\n")
        XCTAssertEqual(events.map(\.data), ["a"])
    }

    func testCRLFSplitAcrossChunks() {
        var parser = makeParser()
        var events: [SSEEvent] = []
        for piece in ["data: hi\r", "\n\r", "\n"] {
            events.append(contentsOf: parser.feed(Data(piece.utf8)))
        }
        XCTAssertEqual(events.map(\.data), ["hi"], "\\r\\n 跨块算一个换行；后面的 \\r\\n 是空行，只派发一次")
    }

    func testCRLFCRLFWithAllBytesSeparateChunks() {
        var parser = makeParser()
        var events: [SSEEvent] = []
        for byte in Data("event: e\r\ndata: v\r\n\r\n".utf8) {
            events.append(contentsOf: parser.feed(Data([byte])))
        }
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.event, "e")
        XCTAssertEqual(events.first?.data, "v")
    }

    // MARK: - 跨 chunk 边界

    func testLinesSplitAcrossManyChunks() {
        var parser = makeParser()
        var events: [SSEEvent] = []
        for piece in ["da", "ta: v", "al", "ue\n", "\n"] {
            events.append(contentsOf: parser.feed(Data(piece.utf8)))
        }
        XCTAssertEqual(events.map(\.data), ["value"])
    }

    func testUTF8MultibyteSplitAcrossChunks() {
        let bytes = Array("data: 你好🌍\n\n".utf8)
        // 逐字节喂（多字节字符必然被块边界劈开）
        var parser = makeParser()
        var events: [SSEEvent] = []
        for byte in bytes {
            events.append(contentsOf: parser.feed(Data([byte])))
        }
        XCTAssertEqual(events.map(\.data), ["你好🌍"])

        // 在 emoji 的 4 个字节中间切一刀（'🌍' 的 UTF-8 字节 = F0 9F 8C 8D）
        let emojiStart = bytes.indices.first { index in
            index + 3 < bytes.count
                && bytes[index] == 0xF0 && bytes[index + 1] == 0x9F
                && bytes[index + 2] == 0x8C && bytes[index + 3] == 0x8D
        }!
        var splitParser = makeParser()
        var splitEvents: [SSEEvent] = []
        splitEvents.append(contentsOf: splitParser.feed(Data(bytes[0..<(emojiStart + 2)])))
        splitEvents.append(contentsOf: splitParser.feed(Data(bytes[(emojiStart + 2)...])))
        XCTAssertEqual(splitEvents.map(\.data), ["你好🌍"])
    }

    func testEmptyDataChunkIsNoOp() {
        var parser = makeParser()
        XCTAssertTrue(parser.feed(Data()).isEmpty)
        XCTAssertTrue(parser.feed("").isEmpty)
    }

    // MARK: - EOF

    func testPendingBlockDiscardedAtFinish() {
        var parser = makeParser()
        let first = parser.feed("data: a\n\ndata: pending\n")
        XCTAssertEqual(first.map(\.data), ["a"])
        XCTAssertTrue(parser.hasPendingEventBlock)
        parser.finish()
        XCTAssertFalse(parser.hasPendingEventBlock)
        // finish 之后新的输入重新从头开始
        let after = parser.feed("data: b\n\n")
        XCTAssertEqual(after.map(\.data), ["b"])
    }

    func testBlockWithoutTrailingNewlineNotDispatchedAtFinish() {
        var parser = makeParser()
        XCTAssertTrue(parser.feed("data: tail").isEmpty)
        parser.finish()
        XCTAssertTrue(parser.feed(Data()).isEmpty)
    }

    // MARK: - 上限保护（防 DoS）

    func testOversizedEventDataIsSkippedAndNextEventWorks() {
        let limits = SSEParser.Limits(maxEventDataBytes: 64, maxLineBytes: 4096)
        var parser = makeParser(limits: limits)
        let big = String(repeating: "x", count: 100)
        let events = parser.feed("data: \(big)\n\ndata: ok\n\n")
        XCTAssertEqual(events.map(\.data), ["ok"], "超限事件被跳过，后续事件正常")
        XCTAssertEqual(parser.skippedEventCount, 1)
    }

    func testOversizedEventDataAcrossMultipleLinesSkipped() {
        let limits = SSEParser.Limits(maxEventDataBytes: 32, maxLineBytes: 4096)
        var parser = makeParser(limits: limits)
        // 每行 20 字节（+换行），两行累计超过 32 → 跳过；继续来的 data 行也忽略直到空行
        let line = String(repeating: "a", count: 20)
        let events = parser.feed("data: \(line)\ndata: \(line)\ndata: still-ignored\n\ndata: next\n\n")
        XCTAssertEqual(events.map(\.data), ["next"])
        XCTAssertEqual(parser.skippedEventCount, 1, "同一个超限事件块只计一次")
    }

    func testExactEventDataLimitBoundary() {
        // data 缓冲包含每行末尾的换行：5 字节内容 + 1 字节换行 = 6
        var allowed = makeParser(limits: SSEParser.Limits(maxEventDataBytes: 6, maxLineBytes: 4096))
        XCTAssertEqual(allowed.feed("data: 12345\n\n").map(\.data), ["12345"])
        XCTAssertEqual(allowed.skippedEventCount, 0)

        var rejected = makeParser(limits: SSEParser.Limits(maxEventDataBytes: 5, maxLineBytes: 4096))
        XCTAssertTrue(rejected.feed("data: 12345\n\n").isEmpty)
        XCTAssertEqual(rejected.skippedEventCount, 1)
    }

    func testOversizedLineSkipsBlockAndRecovers() {
        let limits = SSEParser.Limits(maxEventDataBytes: 4096, maxLineBytes: 16)
        var parser = makeParser(limits: limits)
        let long = String(repeating: "y", count: 40)
        let events = parser.feed("data: \(long)\n\ndata: ok\n\n")
        XCTAssertEqual(events.map(\.data), ["ok"])
        XCTAssertEqual(parser.skippedEventCount, 1)
    }

    func testOversizedLineWithoutBlankLineThenMoreDataLineStaysSkipped() {
        let limits = SSEParser.Limits(maxEventDataBytes: 4096, maxLineBytes: 12)
        var parser = makeParser(limits: limits)
        let long = String(repeating: "z", count: 30)
        XCTAssertTrue(parser.feed("data: \(long)\ndata: more\n").isEmpty, "整个事件块跳过")
        XCTAssertEqual(parser.skippedEventCount, 1)
        XCTAssertTrue(parser.feed("\n").isEmpty)
        XCTAssertEqual(parser.feed("data: fresh\n\n").map(\.data), ["fresh"])
    }

    // MARK: - 时间戳

    func testReceivedAtUsesClockAtDispatchTime() {
        let clock = SSEStampsClock([Date(timeIntervalSince1970: 100), Date(timeIntervalSince1970: 200)])
        let parser = SSEParser(limits: .default, now: { clock.next() })
        var mutable = parser
        let events = mutable.feed("data: one\n\ndata: two\n\n")
        XCTAssertEqual(events.map(\.receivedAt), [Date(timeIntervalSince1970: 100), Date(timeIntervalSince1970: 200)])
    }
}

/// `SSEEventBuffer`：界面只保留最近 N 条 / 字节上限（内存约定）。
final class SSEEventBufferTests: XCTestCase {
    private func event(_ data: String, at seconds: TimeInterval = 0) -> SSEEvent {
        SSEEvent(data: data, receivedAt: Date(timeIntervalSince1970: 1_800_000_000 + seconds))
    }

    func testKeepsOrderAndCountsTotal() {
        var buffer = SSEEventBuffer(maxEvents: 10, maxDataBytes: 1024)
        buffer.append(event("a"))
        buffer.append(event("b"))
        XCTAssertEqual(buffer.events.map(\.data), ["a", "b"])
        XCTAssertEqual(buffer.totalAppended, 2)
        XCTAssertEqual(buffer.droppedCount, 0)
    }

    func testDropsOldestWhenEventLimitExceeded() {
        var buffer = SSEEventBuffer(maxEvents: 3, maxDataBytes: 1024)
        for index in 1...5 {
            buffer.append(event("\(index)"))
        }
        XCTAssertEqual(buffer.events.map(\.data), ["3", "4", "5"])
        XCTAssertEqual(buffer.totalAppended, 5)
        XCTAssertEqual(buffer.droppedCount, 2)
    }

    func testDropsOldestWhenDataByteLimitExceeded() {
        // 每条 data 4 字节；总上限 9 字节 → 最多同时留 2 条
        var buffer = SSEEventBuffer(maxEvents: 100, maxDataBytes: 9)
        buffer.append(event("aaaa"))
        buffer.append(event("bbbb"))
        buffer.append(event("cccc"))
        XCTAssertEqual(buffer.events.map(\.data), ["bbbb", "cccc"])
        XCTAssertEqual(buffer.totalAppended, 3)
        XCTAssertEqual(buffer.droppedCount, 1)
    }

    func testAlwaysKeepsNewestEvenIfOversized() {
        var buffer = SSEEventBuffer(maxEvents: 100, maxDataBytes: 4)
        buffer.append(event(String(repeating: "x", count: 10)))
        XCTAssertEqual(buffer.events.count, 1, "至少保留刚收到的这一条")
        XCTAssertEqual(buffer.droppedCount, 0)
    }

    func testClearResetsCounters() {
        var buffer = SSEEventBuffer(maxEvents: 2, maxDataBytes: 1024)
        buffer.append(event("a"))
        buffer.append(event("b"))
        buffer.append(event("c"))
        XCTAssertEqual(buffer.droppedCount, 1)
        buffer.clear()
        XCTAssertTrue(buffer.events.isEmpty)
        XCTAssertEqual(buffer.totalAppended, 0)
        XCTAssertEqual(buffer.droppedCount, 0)
    }
}


/// `SSEParser` 的 `now` 闭包是 `@Sendable`：用带锁的小盒子按顺序发时间戳（测试用）。
private final class SSEStampsClock: @unchecked Sendable {
    private let lock = NSLock()
    private var stamps: [Date]

    init(_ stamps: [Date]) { self.stamps = stamps }

    func next() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return stamps.isEmpty ? Date(timeIntervalSince1970: 0) : stamps.removeFirst()
    }
}
