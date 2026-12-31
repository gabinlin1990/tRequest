import XCTest
import TRequestCore
@testable import TRequestApp

/// 响应文本按可见行虚拟化（`VirtualTextSupport.swift`）：行/列字节索引、按行读、选中复制、
/// 视口几何、渲染策略与 AppModel 的显示文件生命周期。纯逻辑单测：不建视图、不起 GUI。
@MainActor
final class VirtualTextSupportTests: XCTestCase {

    private var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-virtualtext-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDirectory { try? FileManager.default.removeItem(at: tempDirectory) }
        super.tearDown()
    }

    private func writeFile(_ text: String, name: String = "display.txt") throws -> URL {
        let url = tempDirectory.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    /// 把文档的显示行重组成逻辑文本（续行不插换行）。
    private func reconstructedText(_ document: VirtualTextDocument) -> String {
        var lines: [(number: Int, text: String)] = []
        for index in 0..<document.rowCount {
            let row = document.layout.rows[index]
            let text = document.row(at: index)
            if let last = lines.last, last.number == row.lineNumber {
                lines[lines.count - 1].text += text
            } else {
                lines.append((row.lineNumber, text))
            }
        }
        return lines.map(\.text).joined(separator: "\n")
    }

    // MARK: - 行索引

    func testLayoutSplitsLinesByLFWithLineNumbers() {
        let layout = VirtualTextLayout.build(bytes: Array("alpha\nbeta\ngamma".utf8))
        XCTAssertEqual(layout.rows.count, 3)
        XCTAssertEqual(layout.lineCount, 3)
        XCTAssertEqual(layout.rows.map(\.lineNumber), [1, 2, 3])
        XCTAssertEqual(layout.rows.map(\.isLineStart), [true, true, true])
        XCTAssertEqual(layout.rows.map(\.byteLength), [5, 4, 5])
        XCTAssertEqual(layout.rows.map(\.byteOffset), [0, 6, 11])
        XCTAssertEqual(layout.rows.map(\.columns), [5, 4, 5])
    }

    func testLayoutCRLFTreatedAsSingleBreak() {
        let text = "one\r\ntwo\r\n"
        let layout = VirtualTextLayout.build(bytes: Array(text.utf8))
        XCTAssertEqual(layout.rows.count, 2, "CRLF 是一个换行；结尾换行不多产空行")
        XCTAssertEqual(layout.rows.map(\.lineNumber), [1, 2])
        XCTAssertEqual(layout.rows.map(\.byteOffset), [0, 5])
        XCTAssertEqual(layout.rows.map(\.byteLength), [3, 3], "行内容不含 CR/LF")
        let doc = try! VirtualTextDocument(fileURL: writeFile(text))
        XCTAssertEqual(doc.row(at: 0), "one")
        XCTAssertEqual(doc.row(at: 1), "two")
        XCTAssertEqual(reconstructedText(doc), "one\ntwo")
    }

    func testLayoutLoneCRIsLineBreakAndEmptyLinesBecomeRows() {
        let layout = VirtualTextLayout.build(bytes: Array("a\rb\n\nc\n".utf8))
        XCTAssertEqual(layout.rows.map(\.lineNumber), [1, 2, 3, 4])
        XCTAssertEqual(layout.rows.map(\.byteLength), [1, 1, 0, 1], "空行也有一条空显示行")
        XCTAssertEqual(layout.lineCount, 4)
        let doc = try! VirtualTextDocument(fileURL: writeFile("a\rb\n\nc\n"))
        XCTAssertEqual((0..<doc.rowCount).map { doc.row(at: $0) }, ["a", "b", "", "c"])

        XCTAssertTrue(VirtualTextLayout.build(bytes: [UInt8]()).rows.isEmpty, "空文本没有行")
        let onlyNewline = VirtualTextLayout.build(bytes: Array("\n".utf8))
        XCTAssertEqual(onlyNewline.rows.count, 1, "单个换行 = 一条空行")
        XCTAssertEqual(onlyNewline.rows[0].byteLength, 0)
    }

    func testLayoutChunkBoundaryAcrossCRLFAndMultiByteUTF8() {
        // 文本里混 CRLF（0D 0A）+ 3 字节中文，用 3 字节的块喂：所有边界都跨块。
        let text = "甲\r\n乙丙\n丁"
        let bytes = Array(text.utf8)
        let reference = VirtualTextLayout.build(bytes: bytes, readChunkSize: 64 * 1024)
        for chunk in [1, 2, 3, 4, 5] {
            let chunked = VirtualTextLayout.build(bytes: bytes, readChunkSize: chunk)
            XCTAssertEqual(chunked.rows, reference.rows, "readChunkSize=\(chunk) 的索引必须一致")
            XCTAssertEqual(chunked.lineCount, 3)
            XCTAssertEqual(chunked.fileByteCount, bytes.count)
        }
        XCTAssertEqual(reference.rows.map(\.lineNumber), [1, 2, 3])
        XCTAssertEqual(reference.rows[0].byteLength, 3, "行内容只算「甲」，不含 CRLF")
    }

    func testLayoutEndsWithIncompleteUTF8SequenceUsesReplacement() {
        // "a" + 一个被截断的 3 字节中文首字节 E4 B8
        let layout = VirtualTextLayout.build(bytes: [0x61, 0xE4, 0xB8])
        XCTAssertEqual(layout.rows.count, 1)
        XCTAssertEqual(layout.rows[0].byteLength, 3)
        let doc = try! VirtualTextDocument(fileURL: {
            let url = tempDirectory.appendingPathComponent("broken.txt")
            try! Data([0x61, 0xE4, 0xB8]).write(to: url)
            return url
        }())
        let broken = doc.row(at: 0)
        XCTAssertTrue(broken.hasPrefix("a"))
        XCTAssertTrue(broken.contains("\u{FFFD}"), "非法 / 截断字节按替换字符显示，不崩")
        XCTAssertLessThanOrEqual(broken.count, 3)
    }

    // MARK: - 列宽 / 超长行折行

    func testLayoutCJKCountsTwoColumnsAndChunksAtColumnBoundary() {
        // 每字 2 列；maxColumns = 5 → 一行最多放 2 个中文（4 列），第 3 个字开新显示行。
        let text = "中文测"
        let layout = VirtualTextLayout.build(bytes: Array(text.utf8), maxColumns: 5)
        XCTAssertEqual(layout.rows.count, 2)
        XCTAssertEqual(layout.rows[0].columns, 4)
        XCTAssertEqual(layout.rows[0].isLineStart, true)
        XCTAssertEqual(layout.rows[1].columns, 2)
        XCTAssertEqual(layout.rows[1].isLineStart, false, "续行不是逻辑行起点")
        XCTAssertEqual(layout.rows[1].lineNumber, 1, "续行仍是同一逻辑行")
        XCTAssertEqual(layout.maxRowColumns, 4)
        let doc = try! VirtualTextDocument(fileURL: writeFile(text), maxColumns: 5)
        XCTAssertEqual(doc.row(at: 0), "中文")
        XCTAssertEqual(doc.row(at: 1), "测")
        XCTAssertEqual(reconstructedText(doc), text)
        XCTAssertEqual(VirtualTextLayout.displayColumns(of: 0x4E2D), 2)
        XCTAssertEqual(VirtualTextLayout.displayColumns(of: 0x41), 1)
        XCTAssertEqual(VirtualTextLayout.displayColumns(of: 0x0301), 0)
    }

    func testLongSingleLineSplitsIntoFixedColumnRows() {
        // 195,894 字符单行：默认 120 列 → ceil(195894 / 120) = 1633 条显示行。
        let text = String(repeating: "x", count: 195_894)
        let layout = VirtualTextLayout.build(bytes: Array(text.utf8))
        XCTAssertEqual(layout.rows.count, Int(ceil(195_894.0 / Double(VirtualTextLimits.maxColumns))))
        XCTAssertEqual(layout.lineCount, 1)
        XCTAssertEqual(layout.rows.allSatisfy { $0.lineNumber == 1 }, true)
        XCTAssertEqual(layout.rows.filter(\.isLineStart).count, 1, "只有第一条是逻辑行起点（行号栏只标一次）")
        XCTAssertEqual(layout.rows.last?.columns, 195_894 % VirtualTextLimits.maxColumns)
        XCTAssertEqual(layout.rows.reduce(0) { $0 + $1.columns }, 195_894)
        XCTAssertEqual(layout.rows.reduce(0) { $0 + $1.byteLength }, 195_894)
        XCTAssertLessThanOrEqual(layout.maxRowColumns, VirtualTextLimits.maxColumns)
        // 最后一行按偏移读出来正好是结尾那一段
        let url = try! writeFile(text)
        let doc = try! VirtualTextDocument(fileURL: url)
        let last = doc.row(at: doc.rowCount - 1)
        XCTAssertEqual(last.count, 195_894 % VirtualTextLimits.maxColumns)
        XCTAssertEqual(doc.row(at: 0).count, 120)
        XCTAssertEqual(doc.row(at: 1).count, 120)
    }

    // MARK: - 文档按需读

    func testDocumentRowReadsOnlyThatRowsBytesNotWholeFile() throws {
        let lines = (0..<2000).map { "line-\($0)-\(String(repeating: "z", count: 80))" }
        let text = lines.joined(separator: "\n")
        let url = try writeFile(text)
        let document = try VirtualTextDocument(fileURL: url)
        XCTAssertEqual(document.rowCount, 2000)
        XCTAssertEqual(document.bytesRead, 0, "建索引不算行读取（索引构建走单独的读）")

        let rowText = document.row(at: 1234)
        XCTAssertEqual(rowText, lines[1234])
        XCTAssertEqual(document.bytesRead, lines[1234].utf8.count, "只 pread 了这一行的字节，不是整份文件")
        XCTAssertLessThan(document.bytesRead, text.utf8.count / 100)

        XCTAssertEqual(document.row(at: -1), "")
        XCTAssertEqual(document.row(at: 5000), "")
    }

    func testDocumentAllTextAndCharacterLimitAndClose() throws {
        let text = "第一行\nsecond line\nthird"
        let url = try writeFile(text)
        let document = try VirtualTextDocument(fileURL: url)
        XCTAssertEqual(document.allText(), text)
        XCTAssertEqual(document.allText(characterLimit: 4), "第一行\n", "字符上限按 UTF-8 字节上限 ×4 截断")
        XCTAssertEqual(document.allText(characterLimit: 0), "")
        XCTAssertFalse(document.isClosed)
        document.close()
        XCTAssertTrue(document.isClosed)
        document.close()
        XCTAssertTrue(document.isClosed, "close 幂等")
        XCTAssertEqual(document.row(at: 0), "", "关闭后不再读")
    }

    func testDocumentSelectedRowsJoinWithNewlines() throws {
        let longLine = String(repeating: "a", count: 300)
        let text = "\(longLine)\nshort\nlast"
        let url = try writeFile(text)
        let document = try VirtualTextDocument(fileURL: url, maxColumns: 120)
        // rows: [0]=longLine[0..<120] [1]=longLine[120..<240] [2]=longLine[240..<300] [3]="short" [4]="last"
        XCTAssertEqual(document.rowCount, 5)
        XCTAssertEqual(document.layout.rows.map(\.lineNumber), [1, 1, 1, 2, 3])
        XCTAssertEqual(document.text(forSelectedRows: IndexSet([3, 4])), "short\nlast")
        XCTAssertEqual(document.text(forSelectedRows: IndexSet([0, 1, 2])),
                       String(longLine.prefix(120)) + "\n" + String(longLine.dropFirst(120).prefix(120)) + "\n" + String(longLine.suffix(60)))
        XCTAssertEqual(document.text(forSelectedRows: IndexSet()), "")
    }

    // MARK: - 视口几何

    func testGeometryVisibleRowsOverscanAndBounds() {
        // 行高 16，视口 160（10 行），滚到第 50 行顶部
        let range = VirtualTextGeometry.visibleRows(scrollOffset: 50 * 16, viewportHeight: 160, rowHeight: 16, rowCount: 200, overscan: 2)
        XCTAssertEqual(range.lowerBound, 48)
        XCTAssertEqual(range.upperBound, 63, "10 可见 + 1 半截 + 上下各 2 行缓冲")

        let top = VirtualTextGeometry.visibleRows(scrollOffset: 0, viewportHeight: 160, rowHeight: 16, rowCount: 200, overscan: 2)
        XCTAssertEqual(top, 0..<13)
        let bottom = VirtualTextGeometry.visibleRows(scrollOffset: 10_000, viewportHeight: 160, rowHeight: 16, rowCount: 200, overscan: 2)
        XCTAssertEqual(bottom.upperBound, 200, "超出底部时截到 rowCount")
        XCTAssertLessThanOrEqual(bottom.lowerBound, 200)
    }

    func testGeometryEmptyInvalidAndPageMath() {
        XCTAssertEqual(VirtualTextGeometry.visibleRows(scrollOffset: 0, viewportHeight: 0, rowHeight: 16, rowCount: 10), 0..<0)
        XCTAssertEqual(VirtualTextGeometry.visibleRows(scrollOffset: 0, viewportHeight: 100, rowHeight: 0, rowCount: 10), 0..<0)
        XCTAssertEqual(VirtualTextGeometry.visibleRows(scrollOffset: 0, viewportHeight: 100, rowHeight: 16, rowCount: 0), 0..<0)
        XCTAssertEqual(VirtualTextGeometry.pageRows(viewportHeight: 160, rowHeight: 16), 10)
        XCTAssertEqual(VirtualTextGeometry.pageRows(viewportHeight: 0, rowHeight: 16), 1)
        XCTAssertEqual(VirtualTextGeometry.offset(ofRow: 5, rowHeight: 16), 80)
        XCTAssertEqual(VirtualTextGeometry.contentHeight(rowCount: 10, rowHeight: 16), 160)
        XCTAssertEqual(VirtualTextGeometry.maxScrollOffset(rowCount: 10, rowHeight: 16, viewportHeight: 60), 100)
        XCTAssertEqual(VirtualTextGeometry.maxScrollOffset(rowCount: 1, rowHeight: 16, viewportHeight: 60), 0)
    }

    // MARK: - AppModel：小文本内联 / 大文本落盘虚拟化 / 用完即删

    private func makeResponse(headers: [String: String], body: String) -> HTTPResponse {
        let data = Data(body.utf8)
        return HTTPResponse(
            statusCode: 200,
            headers: headers,
            body: try! ResponseBody(data: data),
            durationMs: 3,
            byteCount: data.count,
            finalURL: nil
        )
    }

    func testAppModelSmallResponseStaysInlineWithoutDisplayFile() {
        let model = AppModel()
        let raw = #"{"small":true}"#
        model.response = makeResponse(headers: ["Content-Type": "application/json"], body: raw)
        model.loadResponseText(pretty: false)
        let state = model.responseTextView
        XCTAssertEqual(state?.text, raw)
        XCTAssertEqual(state?.characterCount, raw.count)
        XCTAssertNil(state?.displayFileURL)
        XCTAssertEqual(state?.isVirtualized, false)
        XCTAssertEqual(model.fullDisplayedResponseText(), raw)
    }

    func testAppModelLargeRawVirtualizesToDiskAndReadsPrefixOnly() throws {
        let payload = String(repeating: "x", count: 50_000)
        let body = "{\"data\":\"\(payload)\"}" // > 32,000 字符
        let response = makeResponse(headers: ["Content-Type": "application/json"], body: body)
        let model = AppModel()
        model.response = response
        model.loadResponseText(pretty: false)
        let state = try XCTUnwrap(model.responseTextView)
        XCTAssertTrue(state.isVirtualized)
        XCTAssertEqual(state.text, "", "大文本状态不把正文常驻内存")
        XCTAssertEqual(state.characterCount, body.count)
        XCTAssertFalse(state.isPretty)
        let fileURL = try XCTUnwrap(state.displayFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), body)
        // 响应体只读了限定额度（不是整份 body 全读）
        XCTAssertLessThanOrEqual(response.body.totalBytesRead, ResponseBodyDisplay.sniffByteLimit + AppModel.bodyPreviewLimit * 4)
        // 虚拟化文档能从落盘文件按行读回完整文本
        let document = try VirtualTextDocument(fileURL: fileURL)
        XCTAssertEqual(reconstructedText(document), body)
        XCTAssertEqual(model.fullDisplayedResponseText(), body, "复制按钮仍拿完整文本（从显示文件读）")
        XCTAssertEqual(state.displayFileURL, fileURL)
    }

    func testAppModelLargePrettyWritesFormattedDisplayFileAndDeletesOldRawFile() throws {
        let payload = String(repeating: "y", count: 40_000)
        let raw = "{\"a\":1,\"data\":\"\(payload)\"}"
        let model = AppModel()
        model.response = makeResponse(headers: ["Content-Type": "application/json"], body: raw)
        model.loadResponseText(pretty: false)
        let rawURL = try XCTUnwrap(model.responseTextView?.displayFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: rawURL.path))

        model.loadResponseText(pretty: true)
        let prettyState = try XCTUnwrap(model.responseTextView)
        XCTAssertTrue(prettyState.isPretty)
        XCTAssertTrue(prettyState.isVirtualized)
        XCTAssertEqual(prettyState.text, "")
        XCTAssertFalse(prettyState.prettyFailed)
        XCTAssertEqual(prettyState.characterCount, JSONTools.prettyJSON(raw)?.count)
        let prettyURL = try XCTUnwrap(prettyState.displayFileURL)
        XCTAssertNotEqual(prettyURL, rawURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rawURL.path), "换状态时旧显示文件立即删除")
        XCTAssertEqual(try String(contentsOf: prettyURL, encoding: .utf8), JSONTools.prettyJSON(raw))
        // 落盘文件能按可见行完整读回，格式与 Core prettyJSON 一致
        let document = try VirtualTextDocument(fileURL: prettyURL)
        XCTAssertEqual(reconstructedText(document), JSONTools.prettyJSON(raw))
        XCTAssertEqual(document.allText(), JSONTools.prettyJSON(raw))
        XCTAssertTrue(document.rowCount > 100, "Pretty 多行 → 多条显示行")
    }

    func testAppModelSwitchingModesBackAndForthDeletesPreviousDisplayFile() throws {
        let payload = String(repeating: "z", count: 40_000)
        let raw = "{\"data\":\"\(payload)\"}"
        let model = AppModel()
        model.response = makeResponse(headers: ["Content-Type": "application/json"], body: raw)
        model.loadResponseText(pretty: true)
        let prettyURL = try XCTUnwrap(model.responseTextView?.displayFileURL)
        model.loadResponseText(pretty: false)
        let rawURL = try XCTUnwrap(model.responseTextView?.displayFileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: prettyURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: rawURL.path))
        model.loadResponseText(pretty: true)
        let prettyURL2 = try XCTUnwrap(model.responseTextView?.displayFileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rawURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: prettyURL2.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: prettyURL2.path))
    }

    func testAppModelClearingOrReplacingResponseDeletesDisplayFile() throws {
        let payload = String(repeating: "q", count: 40_000)
        let raw = "{\"data\":\"\(payload)\"}"
        let model = AppModel()
        model.response = makeResponse(headers: ["Content-Type": "application/json"], body: raw)
        model.loadResponseText(pretty: false)
        let firstURL = try XCTUnwrap(model.responseTextView?.displayFileURL)

        // 换响应：派生状态清空 + 旧显示文件删除
        model.response = makeResponse(headers: ["Content-Type": "text/plain"], body: "small")
        XCTAssertNil(model.responseTextView)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstURL.path))

        model.response = makeResponse(headers: ["Content-Type": "text/plain"], body: String(repeating: "k", count: 40_000))
        model.loadResponseText(pretty: false)
        let secondURL = try XCTUnwrap(model.responseTextView?.displayFileURL)
        model.response = nil
        XCTAssertNil(model.responseTextView)
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondURL.path))
    }

    func testAppModelLoadResponseTreeDropsDisplayFile() throws {
        let payload = String(repeating: "w", count: 40_000)
        let raw = "{\"data\":\"\(payload)\"}"
        let model = AppModel()
        model.response = makeResponse(headers: ["Content-Type": "application/json"], body: raw)
        model.loadResponseText(pretty: false)
        let url = try XCTUnwrap(model.responseTextView?.displayFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        // 切到树状：文本状态清空 → 显示文件删除
        model.responseTreeBuilder = { _ in .invalid(line: 1, column: 1, message: "stub") }
        model.loadResponseTree()
        XCTAssertNil(model.responseTextView)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}
