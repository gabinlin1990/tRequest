import XCTest
@testable import TRequestApp

/// 行号尺的增量行首索引（Q7 / T3）：每次按键只重扫改动所在的那一段，结果必须和全量扫描一致。
final class LineStartIndexTests: XCTestCase {

    private func ns(_ text: String) -> NSString { text as NSString }

    /// 把一次编辑应用到文本上（旧文本 → 新文本），返回新文本与编辑描述。
    private func apply(_ edit: (location: Int, oldLength: Int, newLength: Int, replacement: String), to old: String) -> (String, LineStartIndex.Edit) {
        let ns = old as NSString
        let new = ns.replacingCharacters(in: NSRange(location: edit.location, length: edit.oldLength), with: edit.replacement)
        return (new, LineStartIndex.Edit(location: edit.location, oldLength: edit.oldLength, newLength: edit.newLength))
    }

    /// 增量更新一次，断言与全量重扫一致。
    private func assertEdit(
        _ index: inout LineStartIndex,
        old: String,
        edit: (location: Int, oldLength: Int, newLength: Int, replacement: String),
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> String {
        let (new, model) = apply(edit, to: old)
        index.apply(model, to: ns(new))
        XCTAssertEqual(index.starts, LineStartIndex.lineStarts(in: ns(new)), "增量结果必须与全量扫描一致", file: file, line: line)
        XCTAssertEqual(index.textLength, ns(new).length, "长度跟着更新", file: file, line: line)
        return new
    }

    // MARK: - 全量

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    func testRebuildMatchesNSStringLineRangesForMixedLineEndings() {
        let samples = [
            "",
            "abc",
            "a\nb\nc",
            "a\nb\nc\n",
            "a\r\nb\r\nc",
            "a\rb\r\nc\n\nd",
            "第一行\n第二行\n\n第四行",
            "\n\n\n",
            "a\u{2028}b\u{2029}c\u{0085}d"
        ]
        for sample in samples {
            let index = LineStartIndex(text: sample)
            XCTAssertEqual(index.starts, LineStartIndex.lineStarts(in: ns(sample)), "全量结果：\(sample.debugDescription)")
            XCTAssertEqual(index.starts.first, 0)
            XCTAssertTrue(index.starts.allSatisfy { $0 >= 0 && $0 < max(ns(sample).length, 1) })
        }
        XCTAssertEqual(LineStartIndex(text: "").lineCount, 1, "空文本算 1 行")
        XCTAssertEqual(LineStartIndex(text: "a\nb\nc").starts, [0, 2, 4])
    }

    // MARK: - 增量：插入 / 删除 / 拼接

    func testInsertNewlineInMiddleAddsOneLine() {
        var index = LineStartIndex(text: "hello world")
        var text = "hello world"
        text = assertEdit(&index, old: text, edit: (5, 0, 1, "\n"))
        XCTAssertEqual(text, "hello\n world")
        XCTAssertEqual(index.starts, [0, 6])
        // 再插一个换行到已有的换行前
        text = assertEdit(&index, old: text, edit: (0, 0, 1, "\n"))
        XCTAssertEqual(index.starts, [0, 1, 7])
    }

    func testDeleteRangeAcrossLinesRemovesThoseLineStarts() {
        var index = LineStartIndex(text: "a\nbb\nccc\ndddd")
        XCTAssertEqual(index.starts, [0, 2, 5, 9])
        // 删掉 "bb\nccc"（从 2 到 8，跨 2 个换行）
        let text = assertEdit(&index, old: "a\nbb\nccc\ndddd", edit: (2, 6, 0, ""))
        XCTAssertEqual(text, "a\n\ndddd")
        XCTAssertEqual(index.starts, [0, 2, 3])
    }

    func testTypingCharactersWithoutNewlinesKeepsStartsAndShiftsLaterLines() {
        var index = LineStartIndex(text: "one\ntwo\nthree")
        XCTAssertEqual(index.starts, [0, 4, 8])
        var text = "one\ntwo\nthree"
        // 在第一行中间敲 3 个字符：行首不变，后面的行首整体 +3（其余行不重扫）
        text = assertEdit(&index, old: text, edit: (1, 0, 3, "abc"))
        XCTAssertEqual(index.starts, [0, 7, 11])
        // 在第二行中间退格删 1 个字符（不碰换行）
        text = assertEdit(&index, old: text, edit: (8, 1, 0, ""))
        XCTAssertEqual(index.starts, [0, 7, 10])
    }

    func testCRLFJoinAndSplitAreHandledAsOneBreak() {
        // 把 "a\rb\nc" 里的 b 删掉 → "\r" 和 "\n" 拼成 CRLF：第二行行首不该再存在
        var index = LineStartIndex(text: "a\rb\nc")
        XCTAssertEqual(index.starts, LineStartIndex.lineStarts(in: ns("a\rb\nc")))
        let joined = assertEdit(&index, old: "a\rb\nc", edit: (2, 1, 0, ""))
        XCTAssertEqual(joined, "a\r\nc")
        XCTAssertEqual(index.starts, [0, 3], "CRLF 是一个换行")

        // 反向：把 CRLF 拆成 CR + 普通字符 → 出现新的行首
        var split = LineStartIndex(text: "a\r\nc")
        let text = assertEdit(&split, old: "a\r\nc", edit: (2, 0, 1, "X"))
        XCTAssertEqual(text, "a\rX\nc")
        XCTAssertEqual(split.starts, [0, 2, 4], "拆开后 \r 和 \n 各自成行")
    }

    func testInsertAtDocumentStartAndEnd() {
        var index = LineStartIndex(text: "mid")
        var text = "mid"
        text = assertEdit(&index, old: text, edit: (0, 0, 1, "\n"))
        XCTAssertEqual(text, "\nmid")
        XCTAssertEqual(index.starts, [0, 1])
        // 末尾追加「换行 + 字符」：多出一行（只追加换行不算新行，和 NSString 行语义一致）
        text = assertEdit(&index, old: text, edit: (4, 0, 2, "\nx"))
        XCTAssertEqual(text, "\nmid\nx")
        XCTAssertEqual(index.starts, [0, 1, 5])
        // 结尾的换行不额外产出空行（与 NSString 行语义一致）
        XCTAssertEqual(LineStartIndex.lineStarts(in: ns("mid\n")), [0])
    }

    func testSequentialEditsStayConsistentWithFullScan() {
        var text = "{\n  \"a\": 1,\n  \"b\": 2\n}"
        var index = LineStartIndex(text: text)
        XCTAssertEqual(index.starts, [0, 2, 12, 21])
        // 1) 在第二行插一个换行
        text = assertEdit(&index, old: text, edit: (6, 0, 1, "\n"))
        // 2) 删掉一行内容
        text = assertEdit(&index, old: text, edit: (3, 4, 0, ""))
        // 3) 末尾追加
        let end = (text as NSString).length
        text = assertEdit(&index, old: text, edit: (end, 0, 3, "\n}"))
        // 4) 中间整段替换（含换行）
        text = assertEdit(&index, old: text, edit: (1, 4, 5, "x\ny\nz"))
        // 5) 删光重来
        text = assertEdit(&index, old: text, edit: (0, (text as NSString).length, 2, "ab"))
        XCTAssertEqual(index.starts, [0])
    }

    // MARK: - 随机化（确定性种子）：任意编辑后都与全量扫描一致

    func testRandomizedEditsMatchFullScan() {
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func next() -> UInt64 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return seed >> 33
        }
        var text = "line1\nline2\r\nline3"
        var index = LineStartIndex(text: text)
        for _ in 0..<400 {
            let nsText = text as NSString
            let length = nsText.length
            let replacements = ["", "\n", "x", "\r", "\r\n", "ab\ncd", "Z"]
            let replacement = replacements[Int(next() % UInt64(replacements.count))]
            let location = Int(next() % UInt64(length + 1))
            let maxDelete = min(length - location, 6)
            let oldLength = maxDelete == 0 ? 0 : Int(next() % UInt64(maxDelete + 1))
            text = assertEdit(&index, old: text, edit: (location, oldLength, (replacement as NSString).length, replacement))
            XCTAssertLessThanOrEqual(index.starts.count, nsText.length + 1)
        }
    }

    // MARK: - 兜底与查询

    func testMismatchedEditFallsBackToFullRebuild() {
        var index = LineStartIndex(text: "a\nb\nc")
        // 假装编辑发生在别的文本上（长度对不上）→ 全量重建，不崩、不出垃圾
        index.apply(LineStartIndex.Edit(location: 1, oldLength: 0, newLength: 1), to: ns("完全不同的很长文本\n第二行\n第三行\n第四行"))
        XCTAssertEqual(index.starts, LineStartIndex.lineStarts(in: ns("完全不同的很长文本\n第二行\n第三行\n第四行")))
        // 越界的编辑也一样兜底
        index.apply(LineStartIndex.Edit(location: 9_999, oldLength: 99, newLength: 99), to: ns("x\ny"))
        XCTAssertEqual(index.starts, [0, 2])
    }

    func testLineIndexOfOffset() {
        let index = LineStartIndex(text: "aa\nbbb\nc")
        XCTAssertEqual(index.starts, [0, 3, 7])
        XCTAssertEqual(index.lineIndex(at: 0), 0)
        XCTAssertEqual(index.lineIndex(at: 2), 0, "行尾换行符前还是本行")
        XCTAssertEqual(index.lineIndex(at: 3), 1)
        XCTAssertEqual(index.lineIndex(at: 6), 1)
        XCTAssertEqual(index.lineIndex(at: 7), 2)
        XCTAssertEqual(index.lineIndex(at: 8), 2)
    }
}
