import XCTest
import TRequestCore
@testable import TRequestApp

/// 响应体 JSON 树（「树状」显示模式）的 App 侧纯逻辑 + AppModel 懒加载：
/// 严格 RFC 8259 解析（保键序 / 数字原文 / 转义 / 代理对 / 深度上限 / BOM / 重复键）、
/// 非标 JSON 宽松回退（注释 + 尾随逗号）、节点上限截断、默认展开规则、路径与复制、
/// 大数组分页、全部展开 / 折叠、搜索、格式化（双语）、AppModel 懒构建 / 换响应清空 / 竞态。
@MainActor
final class JSONTreeTests: XCTestCase {

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    override func tearDown() {
        L10n.setLanguageOverride(nil)
        super.tearDown()
    }

    // MARK: - 辅助

    private func parseDocument(_ text: String, file: StaticString = #filePath, line: UInt = #line) -> JSONTreeDocument? {
        switch JSONTreeParser.parse(text) {
        case .success(let document):
            return document
        case .failure(let error):
            XCTFail("应该解析成功，却失败：第 \(error.line) 行第 \(error.column) 列 \(error.message)", file: file, line: line)
            return nil
        }
    }

    private func parseError(_ text: String, file: StaticString = #filePath, line: UInt = #line) -> JSONTreeParseError? {
        switch JSONTreeParser.parse(text) {
        case .success:
            XCTFail("应该解析失败，却成功了", file: file, line: line)
            return nil
        case .failure(let error):
            return error
        }
    }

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

    private func waitForTreeState(
        _ model: AppModel,
        timeout: TimeInterval = 3.0,
        until predicate: (ResponseTreeState) -> Bool
    ) async -> ResponseTreeState {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate(model.responseTreeState) { return model.responseTreeState }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return model.responseTreeState
    }

    private func readyDocument(_ state: ResponseTreeState) -> JSONTreeDocument? {
        if case .ready(let document) = state { return document }
        return nil
    }

    private func rowIDs(_ viewModel: JSONTreeViewModel) -> [String] {
        viewModel.rows.map(\.id)
    }

    // MARK: - 严格解析：键序 / 类型 / 数字原文

    func testParseObjectPreservesOrderAndTypes() throws {
        let doc = try XCTUnwrap(parseDocument(#"{"b":1,"a":"x","c":true,"d":null,"e":false}"#))
        XCTAssertEqual(doc.root.kind, .object)
        XCTAssertEqual(doc.root.members.map(\.key), ["b", "a", "c", "d", "e"])
        XCTAssertEqual(doc.root.members[0].value.kind, .number)
        XCTAssertEqual(doc.root.members[0].value.scalar, "1")
        XCTAssertEqual(doc.root.members[1].value.kind, .string)
        XCTAssertEqual(doc.root.members[1].value.scalar, "x")
        XCTAssertEqual(doc.root.members[2].value.kind, .bool)
        XCTAssertEqual(doc.root.members[2].value.scalar, "true")
        XCTAssertEqual(doc.root.members[3].value.kind, .null)
        XCTAssertEqual(doc.root.members[3].value.scalar, "null")
        XCTAssertEqual(doc.root.members[4].value.scalar, "false")
        XCTAssertEqual(doc.nodeCount, 6)
        XCTAssertFalse(doc.isTruncated)
        XCTAssertFalse(doc.isLenient)
    }

    func testNumberLiteralsKeepOriginalText() throws {
        let doc = try XCTUnwrap(parseDocument(#"{"big":123456789012345678901234567890,"float":1.2300,"exp":1e5,"neg":-0.25,"zero":0}"#))
        let scalars = doc.root.members.map { $0.value.scalar ?? "" }
        XCTAssertEqual(scalars, ["123456789012345678901234567890", "1.2300", "1e5", "-0.25", "0"])
    }

    func testEmptyObjectArrayAndScalarRoots() throws {
        let containers = try XCTUnwrap(parseDocument(#"{"o":{},"a":[]}"#))
        XCTAssertEqual(containers.root.members[0].value.kind, .object)
        XCTAssertEqual(containers.root.members[0].value.childCount, 0)
        XCTAssertFalse(containers.root.members[0].value.hasExpandableContent)
        XCTAssertEqual(containers.root.members[1].value.kind, .array)
        XCTAssertEqual(containers.root.members[1].value.childCount, 0)
        XCTAssertEqual(containers.nodeCount, 3)

        let stringRoot = try XCTUnwrap(parseDocument(#""hello""#))
        XCTAssertEqual(stringRoot.root.kind, .string)
        XCTAssertEqual(stringRoot.root.scalar, "hello")
        XCTAssertEqual(stringRoot.nodeCount, 1)

        let numberRoot = try XCTUnwrap(parseDocument("42"))
        XCTAssertEqual(numberRoot.root.kind, .number)
        XCTAssertEqual(numberRoot.root.scalar, "42")

        let boolRoot = try XCTUnwrap(parseDocument("true"))
        XCTAssertEqual(boolRoot.root.kind, .bool)

        let nullRoot = try XCTUnwrap(parseDocument(" null "))
        XCTAssertEqual(nullRoot.root.kind, .null)
    }

    func testUnicodeEscapesSurrogatePairsAndChinese() throws {
        let doc = try XCTUnwrap(parseDocument(#"{"s":"\u4f60\u597d","emoji":"\ud83d\ude00","quote":"a\"b\\c\nd","中文键":"值"}"#))
        XCTAssertEqual(doc.root.members[0].value.scalar, "你好")
        XCTAssertEqual(doc.root.members[1].value.scalar, "😀")
        XCTAssertEqual(doc.root.members[2].value.scalar, "a\"b\\c\nd")
        XCTAssertEqual(doc.root.members[3].key, "中文键")
        XCTAssertEqual(doc.root.members[3].value.scalar, "值")
    }

    func testUnpairedSurrogateIsRejected() {
        let high = parseError(#"{"a":"\ud83d"}"#)
        XCTAssertNotNil(high)
        XCTAssertTrue(high?.message.contains("代理项") ?? false)
        XCTAssertNotNil(parseError(#"{"a":"\ude00"}"#))
    }

    func testBOMIsIgnored() throws {
        let doc = try XCTUnwrap(parseDocument("\u{FEFF}{\"a\":1}"))
        XCTAssertEqual(doc.root.members.first?.key, "a")
    }

    func testDuplicateKeysKeepBothInOrder() throws {
        let doc = try XCTUnwrap(parseDocument(#"{"a":1,"a":2}"#))
        XCTAssertEqual(doc.root.members.count, 2)
        XCTAssertEqual(doc.root.members.map(\.key), ["a", "a"])
        XCTAssertEqual(doc.root.members.map { $0.value.scalar ?? "" }, ["1", "2"])

        // 重复键在树上靠「下标 id」区分，不会撞 id。
        let viewModel = JSONTreeViewModel(document: doc)
        XCTAssertEqual(rowIDs(viewModel), ["$", "$/0", "$/1"])
        XCTAssertEqual(viewModel.rows[1].path, "$.a")
        XCTAssertEqual(viewModel.rows[2].path, "$.a")
    }

    // MARK: - 非法 JSON / 边界

    func testInvalidJSONReportsLineAndColumn() {
        let error = parseError("{\n  \"a\" 1\n}")
        XCTAssertEqual(error?.line, 2)
        XCTAssertEqual(error?.column, 7)
        XCTAssertEqual(error?.message, "键后面缺少冒号「:」")

        let empty = parseError("   ")
        XCTAssertEqual(empty?.message, "内容为空")

        let garbage = parseError("{} trailing")
        XCTAssertEqual(garbage?.message, "文档末尾有多余内容")

        XCTAssertNotNil(parseError(#"{"a":True}"#))
        XCTAssertNotNil(parseError(#"{"a":01}"#))
        XCTAssertNotNil(parseError("[1 2]"))
        XCTAssertNotNil(parseError("{\"a\":}"))
        XCTAssertNotNil(parseError("\"unterminated"))
        XCTAssertNotNil(parseError("{\"a\": 1"))
    }

    func testDepthLimitPreventsStackOverflow() {
        let ok = String(repeating: "[", count: 512) + String(repeating: "]", count: 512)
        XCTAssertNotNil(parseDocument(ok), "512 层正好在上限内")

        let tooDeep = String(repeating: "[", count: 513) + String(repeating: "]", count: 513)
        let error = parseError(tooDeep)
        XCTAssertTrue(error?.message.contains("嵌套层级过深") ?? false)
    }

    // MARK: - 非标准 JSON：宽松回退

    func testLenientCommentsAndTrailingCommas() throws {
        let text = """
        {
          // 行注释
          "a": 1, /* 块
          注释 */ "b": [1, 2,],
          "c": {"x": true,},
        }
        """
        let doc = try XCTUnwrap(parseDocument(text))
        XCTAssertTrue(doc.isLenient)
        XCTAssertEqual(doc.root.members.map(\.key), ["a", "b", "c"])
        XCTAssertEqual(doc.root.members[0].value.scalar, "1")
        XCTAssertEqual(doc.root.members[1].value.kind, .array)
        XCTAssertEqual(doc.root.members[1].value.items.count, 2)
        XCTAssertEqual(doc.root.members[2].value.members.count, 1)
    }

    func testLenientDoesNotStripCommentMarkersInsideStrings() throws {
        let doc = try XCTUnwrap(parseDocument(#"{"url": "http://example.com/a//b/*c*/",}"#))
        XCTAssertTrue(doc.isLenient)
        XCTAssertEqual(doc.root.members.first?.value.scalar, "http://example.com/a//b/*c*/")
    }

    func testStrictValidJSONIsNotMarkedLenient() throws {
        let doc = try XCTUnwrap(parseDocument(#"{"a":"// not a comment"}"#))
        XCTAssertFalse(doc.isLenient)
        XCTAssertEqual(doc.root.members.first?.value.scalar, "// not a comment")
    }

    func testLenientDoesNotAcceptSingleQuotesOrUnquotedKeys() {
        XCTAssertNotNil(parseError("{'a': 1}"))
        XCTAssertNotNil(parseError("{a: 1}"))
        // 宽松处理后仍非法：返回严格解析的原始错误位置。
        let error = parseError("{\n  // comment\n  'a': 1\n}")
        XCTAssertEqual(error?.line, 3)
    }

    // MARK: - 路径 / 预览 / 复制

    func testPathGeneration() {
        XCTAssertEqual(JSONTreeFormat.objectPath(parent: "$", key: "data"), "$.data")
        XCTAssertEqual(JSONTreeFormat.objectPath(parent: "$.data", key: "items_2"), "$.data.items_2")
        XCTAssertEqual(JSONTreeFormat.objectPath(parent: "$.data", key: "a-b"), "$.data[\"a-b\"]")
        XCTAssertEqual(JSONTreeFormat.objectPath(parent: "$.data", key: "中文"), "$.data[\"中文\"]")
        XCTAssertEqual(JSONTreeFormat.objectPath(parent: "$", key: ""), "$[\"\"]")
        XCTAssertEqual(JSONTreeFormat.arrayPath(parent: "$.data.items", index: 0), "$.data.items[0]")
        XCTAssertEqual(JSONTreeFormat.arrayPath(parent: "$", index: 3), "$[3]")
        XCTAssertTrue(JSONTreeFormat.isIdentifierKey("_a1"))
        XCTAssertFalse(JSONTreeFormat.isIdentifierKey("1a"))
        XCTAssertFalse(JSONTreeFormat.isIdentifierKey("a.b"))
        XCTAssertFalse(JSONTreeFormat.isIdentifierKey("a b"))
        XCTAssertFalse(JSONTreeFormat.isIdentifierKey(""))

        // 整棵树的行路径：$.data.items[0].name / $["weird key"][0]
        let doc = parseDocument(#"{"data":{"items":[{"name":"x"}]},"weird key":[1]}"#)!
        let viewModel = JSONTreeViewModel(document: doc)
        viewModel.expandAll()
        let paths = Set(viewModel.rows.map(\.path))
        XCTAssertTrue(paths.contains("$.data.items[0].name"))
        XCTAssertTrue(paths.contains("$[\"weird key\"][0]"))
        XCTAssertTrue(paths.contains("$"))
    }

    func testStringPreviewTruncatesAt200CharsAndEscapes() {
        let short = JSONTreeFormat.scalarPreview(kind: .string, scalar: "a\"b\nc")
        XCTAssertEqual(short, #""a\"b\nc""#)

        let long = String(repeating: "x", count: 250)
        let preview = JSONTreeFormat.scalarPreview(kind: .string, scalar: long)
        XCTAssertTrue(preview.hasPrefix("\""))
        XCTAssertTrue(preview.hasSuffix("…\""))
        // 200 个 x + 引号 + 省略号
        XCTAssertEqual(preview.count, 200 + 3)

        XCTAssertEqual(JSONTreeFormat.scalarPreview(kind: .string, scalar: String(repeating: "y", count: 200)).count, 202)
        XCTAssertEqual(JSONTreeFormat.scalarPreview(kind: .number, scalar: "12345678901234567890"), "12345678901234567890")
        XCTAssertEqual(JSONTreeFormat.scalarPreview(kind: .bool, scalar: "false"), "false")
        XCTAssertEqual(JSONTreeFormat.scalarPreview(kind: .null, scalar: "null"), "null")
    }

    func testCopyValueAndCompactJSON() throws {
        let doc = try XCTUnwrap(parseDocument(#"{"s":"line1\nline2\"q\"","n":123456789012345678901234567890,"o":{"b":2,"a":[1,true,null]},"arr":[1,2]}"#))
        let s = doc.root.members[0].value
        let n = doc.root.members[1].value
        let o = doc.root.members[2].value
        // 字符串复制解码后的原样文本
        XCTAssertEqual(JSONTreeFormat.copyValue(s), "line1\nline2\"q\"")
        // 大整数原文
        XCTAssertEqual(JSONTreeFormat.copyValue(n), "123456789012345678901234567890")
        // 容器紧凑 JSON（保键序、数字原文）
        XCTAssertEqual(JSONTreeFormat.copyValue(o), #"{"b":2,"a":[1,true,null]}"#)
        XCTAssertEqual(JSONTreeFormat.copyValue(JSONTreeValue.null), "null")
        XCTAssertEqual(JSONTreeFormat.jsonStringLiteral("a\"b\\c\n"), #""a\"b\\c\n""#)
    }

    func testSummaryAndPseudoRowTextsAreBilingual() {
        XCTAssertEqual(JSONTreeFormat.objectSummary(count: 3), "{…} 3 个键")
        XCTAssertEqual(JSONTreeFormat.arraySummary(count: 12), "[…] 12 项")
        XCTAssertEqual(JSONTreeFormat.objectSummary(count: 0), "{}")
        XCTAssertEqual(JSONTreeFormat.arraySummary(count: 0), "[]")

        L10n.setLanguageOverride(.english)
        XCTAssertEqual(JSONTreeFormat.objectSummary(count: 3), "{…} 3 keys")
        XCTAssertEqual(JSONTreeFormat.arraySummary(count: 12), "[…] 12 items")
        XCTAssertEqual(JSONTreeFormat.loadMoreText(remaining: 7), "…7 more items (click to show all)")
        XCTAssertFalse(JSONTreeFormat.loadMoreText(remaining: 7).contains("项"))

        let doc = parseDocument(#"{"a":1}"#)!
        let viewModel = JSONTreeViewModel(document: doc)
        let status = viewModel.statusText
        XCTAssertEqual(status, "2 nodes · 1 expanded")
        XCTAssertFalse(status.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }, "英文界面页脚不能有中文")
    }

    // MARK: - 视图模型：默认展开 / 展开折叠 / 分页 / 上限

    func testDefaultExpansionExpandsRootAndFirstLevelContainersWhenSmall() {
        let doc = parseDocument(#"{"data":{"a":1},"list":[1,2]}"#)!
        let viewModel = JSONTreeViewModel(document: doc)
        XCTAssertEqual(viewModel.expandedIDs, ["$", "$/0", "$/1"])
        XCTAssertEqual(rowIDs(viewModel), ["$", "$/0", "$/0/0", "$/1", "$/1/0", "$/1/1"])
        XCTAssertEqual(viewModel.rows.map(\.depth), [0, 1, 2, 1, 2, 2])
        XCTAssertEqual(viewModel.rows[3].keyLabel, "list")
        XCTAssertEqual(viewModel.rows[4].keyLabel, "[0]")
        XCTAssertTrue(viewModel.rows[4].isArrayIndex)
        XCTAssertEqual(viewModel.expandedNodeCount, 3)
        XCTAssertEqual(viewModel.statusText, "6 个节点 · 已展开 3")

        // 根子项 > 20：第一层容器不自动展开
        let many = "{" + (0..<21).map { "\"k\($0)\":{\"v\":\($0)}" }.joined(separator: ",") + "}"
        let bigDoc = parseDocument(many)!
        let bigModel = JSONTreeViewModel(document: bigDoc)
        XCTAssertEqual(bigModel.expandedIDs, ["$"])
        XCTAssertEqual(bigModel.rows.count, 22, "只有根 + 21 个折叠的第一层容器")
        XCTAssertFalse(bigModel.rows[1].isExpanded)
    }

    func testToggleExpandAndCollapse() {
        let doc = parseDocument(#"{"data":{"a":1}}"#)!
        let viewModel = JSONTreeViewModel(document: doc, defaultExpanded: false)
        XCTAssertEqual(rowIDs(viewModel), ["$"])
        XCTAssertFalse(viewModel.rows[0].isExpanded)

        viewModel.toggle("$")
        XCTAssertEqual(rowIDs(viewModel), ["$", "$/0"])
        XCTAssertTrue(viewModel.rows[0].isExpanded)
        XCTAssertFalse(viewModel.rows[1].isExpanded)

        viewModel.toggle("$/0")
        XCTAssertEqual(rowIDs(viewModel), ["$", "$/0", "$/0/0"])

        // 叶子不可展开：toggle 是 no-op
        viewModel.toggle("$/0/0")
        XCTAssertEqual(rowIDs(viewModel), ["$", "$/0", "$/0/0"])

        viewModel.toggle("$/0")
        XCTAssertEqual(rowIDs(viewModel), ["$", "$/0"])
    }

    func testLargeArrayPagesAt50AndRevealsRest() throws {
        let body = "[" + (0..<120).map(String.init).joined(separator: ",") + "]"
        let doc = try XCTUnwrap(parseDocument(body))
        let viewModel = JSONTreeViewModel(document: doc)
        // 根展开：1 + 50 + 「…还有 70 项」
        XCTAssertEqual(viewModel.rows.count, 52)
        XCTAssertEqual(viewModel.rows.first?.id, "$")
        XCTAssertEqual(viewModel.rows.last?.role, .loadMore(remaining: 70))
        XCTAssertEqual(viewModel.rows.last?.depth, 1)
        XCTAssertTrue(viewModel.rows.last?.valueText?.contains("70") ?? false)

        // 点「还有 70 项」→ 全部展开
        viewModel.revealAll(moreRowID: "$#more")
        XCTAssertEqual(viewModel.rows.count, 121)
        XCTAssertFalse(viewModel.rows.contains { if case .loadMore = $0.role { return true } else { return false } })
        XCTAssertEqual(viewModel.rows.last?.keyLabel, "[119]")
        XCTAssertEqual(viewModel.rows.last?.path, "$[119]")
        XCTAssertEqual(viewModel.rows.last?.valueText, "119")
    }

    func testExpandAllAndCollapseAll() {
        let doc = parseDocument(#"{"a":{"b":[{"c":1},{"c":2}]},"d":{"e":true}}"#)!
        let viewModel = JSONTreeViewModel(document: doc, defaultExpanded: false)
        viewModel.expandAll()
        // 节点：$, a, b, [0], c, [1], c, d, e = 9
        XCTAssertEqual(viewModel.rows.count, 9)
        XCTAssertEqual(viewModel.expandedNodeCount, 6)
        XCTAssertFalse(viewModel.rows.contains { !$0.isExpandable && $0.role != .node })

        viewModel.collapseAll()
        XCTAssertEqual(rowIDs(viewModel), ["$"])
        XCTAssertTrue(viewModel.rows[0].isExpandable)
        XCTAssertFalse(viewModel.rows[0].isExpanded)
        XCTAssertEqual(viewModel.expandedNodeCount, 0)
    }

    // MARK: - 键盘导航（选中行 / 上下 / 左右 / 回车 / ⌘C）

    func testMoveSelectionStartsAtFirstOrDefaultLastRow() {
        let doc = parseDocument(#"{"a":{"b":1},"c":2}"#)!
        let viewModel = JSONTreeViewModel(document: doc)
        XCTAssertNil(viewModel.selectedRowID)
        XCTAssertNil(viewModel.selectedRowIndex)

        // 没选中时 ↓ 从第一行开始
        XCTAssertTrue(viewModel.moveSelection(by: 1))
        XCTAssertEqual(viewModel.selectedRowID, "$")
        XCTAssertEqual(viewModel.selectedRowIndex, 0)

        // ↓ 逐行往下；到底后停住（不再变化）
        XCTAssertTrue(viewModel.moveSelection(by: 1))
        XCTAssertEqual(viewModel.selectedRowID, viewModel.rows[1].id)
        XCTAssertTrue(viewModel.selectLastRow())
        let last = viewModel.rows.last!.id
        XCTAssertEqual(viewModel.selectedRowID, last)
        XCTAssertFalse(viewModel.moveSelection(by: 1), "已在最后一行 → 不变")
        XCTAssertEqual(viewModel.selectedRowID, last)

        // ↑ 往回走；到顶停住
        XCTAssertTrue(viewModel.moveSelection(by: -1))
        XCTAssertNotEqual(viewModel.selectedRowID, last)
        XCTAssertTrue(viewModel.selectFirstRow())
        XCTAssertEqual(viewModel.selectedRowID, "$")
        XCTAssertFalse(viewModel.moveSelection(by: -1))

        // 没选中时 ↑ 从最后一行开始
        let fresh = JSONTreeViewModel(document: doc)
        XCTAssertTrue(fresh.moveSelection(by: -1))
        XCTAssertEqual(fresh.selectedRowID, fresh.rows.last?.id)
    }

    func testSelectRowIgnoresInvisibleIDs() {
        let doc = parseDocument(#"{"a":{"b":1}}"#)!
        let viewModel = JSONTreeViewModel(document: doc, defaultExpanded: false)
        XCTAssertEqual(rowIDs(viewModel), ["$"])
        XCTAssertFalse(viewModel.selectRow(id: "$/0"), "折叠着看不到的子行不能选中")
        XCTAssertNil(viewModel.selectedRowID)
        XCTAssertTrue(viewModel.selectRow(id: "$"))
        XCTAssertEqual(viewModel.selectedRowID, "$")
    }

    func testExpandOrGoToFirstChildAndCollapseOrGoToParent() {
        let doc = parseDocument(#"{"a":{"b":1},"c":2}"#)!
        let viewModel = JSONTreeViewModel(document: doc, defaultExpanded: false)
        viewModel.selectRow(id: "$")

        // → 展开根（折叠 → 展开）
        XCTAssertTrue(viewModel.expandOrGoToFirstChild())
        XCTAssertEqual(rowIDs(viewModel), ["$", "$/0", "$/1"])
        XCTAssertEqual(viewModel.selectedRowID, "$", "展开时选中行不动")
        // → 已展开 → 选中第一个子行
        XCTAssertTrue(viewModel.expandOrGoToFirstChild())
        XCTAssertEqual(viewModel.selectedRowID, "$/0")
        // → 子行是折叠容器 → 展开它
        XCTAssertTrue(viewModel.expandOrGoToFirstChild())
        XCTAssertEqual(rowIDs(viewModel), ["$", "$/0", "$/0/0", "$/1"])
        // → 已展开 → 进入第一个子行（叶子）
        XCTAssertTrue(viewModel.expandOrGoToFirstChild())
        XCTAssertEqual(viewModel.selectedRowID, "$/0/0")
        // 叶子 → 无动作（选中不变）
        XCTAssertFalse(viewModel.expandOrGoToFirstChild())
        XCTAssertEqual(viewModel.selectedRowID, "$/0/0")

        // ← 叶子 → 选父行
        XCTAssertTrue(viewModel.collapseOrGoToParent())
        XCTAssertEqual(viewModel.selectedRowID, "$/0")
        // ← 展开着的容器 → 折叠（选中留在容器上）
        XCTAssertTrue(viewModel.collapseOrGoToParent())
        XCTAssertEqual(rowIDs(viewModel), ["$", "$/0", "$/1"])
        XCTAssertEqual(viewModel.selectedRowID, "$/0")
        XCTAssertFalse(viewModel.rows[1].isExpanded)
        // 再 ←（已折叠）→ 选父行（根）
        XCTAssertTrue(viewModel.collapseOrGoToParent())
        XCTAssertEqual(viewModel.selectedRowID, "$")
        // 根还展开着 → ← 折叠根
        XCTAssertTrue(viewModel.collapseOrGoToParent())
        XCTAssertEqual(viewModel.selectedRowID, "$")
        XCTAssertFalse(viewModel.rows[0].isExpanded)
        // 根已折叠 → ← 无动作（没有父行）
        XCTAssertFalse(viewModel.collapseOrGoToParent())
        XCTAssertEqual(viewModel.selectedRowID, "$")
    }

    func testToggleSelectedRowOnContainerLeafAndLoadMore() {
        let doc = parseDocument(#"{"a":{"b":1},"c":2}"#)!
        let viewModel = JSONTreeViewModel(document: doc, defaultExpanded: false)
        XCTAssertFalse(viewModel.toggleSelectedRow(), "没选中 → 无动作")

        viewModel.selectRow(id: "$/0")
        viewModel.selectRow(id: "$") // 先选中根，再展开/折叠
        XCTAssertTrue(viewModel.toggleSelectedRow())
        XCTAssertEqual(rowIDs(viewModel), ["$", "$/0", "$/1"])
        viewModel.selectRow(id: "$/1") // 叶子
        XCTAssertFalse(viewModel.toggleSelectedRow(), "叶子不切换")
        viewModel.selectRow(id: "$/0")
        XCTAssertTrue(viewModel.toggleSelectedRow())
        XCTAssertEqual(rowIDs(viewModel), ["$", "$/0", "$/0/0", "$/1"])
        XCTAssertTrue(viewModel.toggleSelectedRow())
        XCTAssertEqual(rowIDs(viewModel), ["$", "$/0", "$/1"])

        // 大数组的「…还有 N 项」行：回车 = 展开全部
        let big = "[" + (0..<120).map(String.init).joined(separator: ",") + "]"
        let bigModel = JSONTreeViewModel(document: parseDocument(big)!)
        let moreID = bigModel.rows.last!.id
        XCTAssertTrue(moreID.hasSuffix("#more"))
        bigModel.selectRow(id: moreID)
        XCTAssertTrue(bigModel.toggleSelectedRow())
        XCTAssertEqual(bigModel.rows.count, 121)
    }

    func testSelectionFallsBackToNearestVisibleAncestorAfterCollapse() {
        let doc = parseDocument(#"{"a":{"b":{"c":1}},"d":2}"#)!
        let viewModel = JSONTreeViewModel(document: doc, defaultExpanded: false)
        viewModel.selectRow(id: "$")
        viewModel.expandOrGoToFirstChild() // 展开 $
        viewModel.selectRow(id: "$/0")
        viewModel.expandOrGoToFirstChild() // 展开 $/0
        viewModel.selectRow(id: "$/0/0")
        viewModel.expandOrGoToFirstChild() // 展开 $/0/0
        viewModel.selectRow(id: "$/0/0/0")
        XCTAssertEqual(viewModel.selectedRowID, "$/0/0/0")

        // 直接折叠 $/0：选中的深孙子不可见 → 回退到 $/0
        viewModel.toggle("$/0")
        XCTAssertEqual(viewModel.selectedRowID, "$/0")
        // 全部折叠：选中的 $/0 也看不到了 → 回退到根
        viewModel.collapseAll()
        XCTAssertEqual(viewModel.selectedRowID, "$")

        // 搜索过滤掉选中行 → 回退到最近的可见祖先
        let vm2 = JSONTreeViewModel(document: doc)
        vm2.expandAll()
        XCTAssertTrue(vm2.selectRow(id: "$/0/0/0"))
        vm2.setSearchQuery("d")
        XCTAssertEqual(vm2.selectedRowID, "$", "被过滤掉的选中行回退到仍可见的根")
        vm2.setSearchQuery("")
        XCTAssertEqual(vm2.selectedRowID, "$")
    }

    func testCopySelectedValueForLeafContainerAndPseudoRow() {
        let doc = parseDocument(#"{"a":"hello","b":[1,2],"c":null}"#)!
        let viewModel = JSONTreeViewModel(document: doc)
        XCTAssertNil(viewModel.copySelectedValue(), "没选中 → nil")

        viewModel.selectRow(id: "$/0")
        XCTAssertEqual(viewModel.copySelectedValue(), "hello", "字符串原文不带引号")
        viewModel.selectRow(id: "$/1")
        XCTAssertEqual(viewModel.copySelectedValue(), "[1,2]", "容器 → 紧凑 JSON")
        viewModel.selectRow(id: "$/2")
        XCTAssertEqual(viewModel.copySelectedValue(), "null")

        // 伪行（…还有 N 项）不可复制
        let big = "[" + (0..<120).map(String.init).joined(separator: ",") + "]"
        let bigModel = JSONTreeViewModel(document: parseDocument(big)!)
        bigModel.selectRow(id: bigModel.rows.last!.id)
        XCTAssertNil(bigModel.copySelectedValue())
    }

    func testParentIDDerivation() {
        XCTAssertEqual(JSONTreeViewModel.parentID(of: "$/0/2"), "$/0")
        XCTAssertEqual(JSONTreeViewModel.parentID(of: "$/0"), "$")
        XCTAssertNil(JSONTreeViewModel.parentID(of: "$"))
        XCTAssertEqual(JSONTreeViewModel.parentID(of: "$/0#more"), "$/0", "伪行的父行 = 所属容器")
        XCTAssertEqual(JSONTreeViewModel.parentID(of: "$#omitted"), "$")
    }

    func testNodeLimitTruncatesAndCountsOmittedNodes() throws {
        let count = 60_000
        let body = "[" + (0..<count).map(String.init).joined(separator: ",") + "]"
        let doc = try XCTUnwrap(parseDocument(body))
        XCTAssertEqual(JSONTreeLimits.maxNodes, 50_000)
        XCTAssertEqual(doc.nodeCount, 50_000)
        XCTAssertTrue(doc.isTruncated)
        XCTAssertEqual(doc.root.items.count, 49_999)
        XCTAssertEqual(doc.root.omittedChildren, count - 49_999)
        XCTAssertEqual(doc.omittedNodeCount, count - 49_999)

        let viewModel = JSONTreeViewModel(document: doc)
        // 根展开：1 + 50 + 还有… + 截断提示行
        viewModel.expandAll()
        XCTAssertEqual(viewModel.rows.count, 50_000 + 1, "50,000 个节点行 + 1 行截断提示")
        XCTAssertEqual(viewModel.rows.last?.role, .truncated(remaining: doc.root.omittedChildren))
        XCTAssertTrue(viewModel.statusText.contains("节点上限"))
        XCTAssertTrue(viewModel.statusText.contains("省略"))
        // 截断行不可展开 / 无路径复制
        let last = try XCTUnwrap(viewModel.rows.last)
        XCTAssertFalse(last.isExpandable)
        XCTAssertNil(viewModel.value(forID: last.id))
    }

    // MARK: - 搜索

    func testSearchMatchesKeysAndValuesAndKeepsAncestors() {
        let doc = parseDocument(#"{"user":{"name":"Alice","age":30},"other":{"name":"Bob"}}"#)!
        let viewModel = JSONTreeViewModel(document: doc)

        viewModel.collapseAll()
        viewModel.setSearchQuery("name")
        // 命中两个 name 键；只显示命中 + 祖先（$ / user / other）
        XCTAssertEqual(rowIDs(viewModel), ["$", "$/0", "$/0/0", "$/1", "$/1/0"])
        XCTAssertEqual(viewModel.searchResult?.matchCount, 2)
        XCTAssertEqual(viewModel.searchResult?.matchedIDs, ["$/0/0", "$/1/0"])
        XCTAssertEqual(viewModel.rows.filter(\.isSearchMatch).count, 2)
        XCTAssertEqual(viewModel.searchStatusText, "匹配 2 个")

        // 值匹配（忽略大小写）
        viewModel.setSearchQuery("  ALICE ")
        XCTAssertEqual(viewModel.searchQuery, "ALICE")
        XCTAssertEqual(rowIDs(viewModel), ["$", "$/0", "$/0/0"])
        XCTAssertEqual(viewModel.rows.last?.isSearchMatch, true)
        XCTAssertEqual(viewModel.rows.last?.path, "$.user.name")

        // 不匹配任何东西 → 只剩根（visibleIDs 为空时根也不显示）
        viewModel.setSearchQuery("zzz-nothing")
        XCTAssertEqual(viewModel.searchResult?.matchCount, 0)
        XCTAssertTrue(viewModel.rows.isEmpty)
        XCTAssertEqual(viewModel.searchStatusText, "匹配 0 个")

        // 清空搜索 → 恢复完整树（展开状态仍是 collapseAll 后的）
        viewModel.setSearchQuery("")
        XCTAssertNil(viewModel.searchResult)
        XCTAssertNil(viewModel.searchStatusText)
        XCTAssertEqual(rowIDs(viewModel), ["$"])
    }

    func testSearchTruncatesAtLimit() {
        let body = "[" + (0..<30).map { "{\"dup\":\($0)}" }.joined(separator: ",") + "]"
        let doc = parseDocument(body)!
        let result = JSONTreeViewModel.search(document: doc, query: "dup", limit: 10)
        XCTAssertEqual(result.matchCount, 10)
        XCTAssertTrue(result.isTruncated)
        XCTAssertEqual(result.matchedIDs.count, 10)
        // 祖先都在 visibleIDs 里
        XCTAssertTrue(result.visibleIDs.contains("$"))
        XCTAssertTrue(result.visibleIDs.contains("$/0"))
    }

    // MARK: - 取值 / 复制（按 id）

    func testValueLookupByIDAndCopy() {
        let doc = parseDocument(#"{"a":[{"b":"text"},{"b":2}]}"#)!
        let viewModel = JSONTreeViewModel(document: doc)
        XCTAssertEqual(viewModel.value(forID: "$")?.kind, .object)
        XCTAssertEqual(viewModel.value(forID: "$/0/1/0")?.scalar, "2")
        XCTAssertEqual(viewModel.copyValue(forID: "$/0/0/0"), "text")
        XCTAssertEqual(viewModel.copyValue(forID: "$/0/0"), #"{"b":"text"}"#)
        XCTAssertNil(viewModel.value(forID: "$/9"))
        XCTAssertNil(viewModel.value(forID: "bogus"))
        XCTAssertNil(viewModel.value(forID: "$#more"))
        viewModel.expandAll()
        XCTAssertEqual(viewModel.rows.last?.id, "$/0/1/0")
    }

    func testLenientDocumentBannerStatusAndRowText() {
        let doc = parseDocument("{\"a\":1, // note\n}")!
        XCTAssertTrue(doc.isLenient)
        let viewModel = JSONTreeViewModel(document: doc)
        XCTAssertTrue(viewModel.statusText.contains("非标准 JSON"))
        XCTAssertTrue(viewModel.statusText.contains("宽松模式"))

        L10n.setLanguageOverride(.english)
        viewModel.refreshLocalizedRows()
        XCTAssertTrue(viewModel.statusText.contains("non-standard JSON"))
        XCTAssertFalse(viewModel.statusText.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) })
    }

    func testTreeModeEnumTitlesAreLocalized() {
        XCTAssertEqual(ResponseBodyMode.tree.rawValue, "Tree")
        XCTAssertEqual(ResponseBodyMode.tree.title, "树状")
        XCTAssertEqual(ResponseBodyMode.pretty.title, "Pretty")
        L10n.setLanguageOverride(.english)
        XCTAssertEqual(ResponseBodyMode.tree.title, "Tree")
    }

    // MARK: - AppModel：懒构建 / 换响应清空 / 超大 / 不合法 / 竞态

    func testTreeIsLazyAndBuiltOnlyWhenRequested() async throws {
        let raw = #"{"b":2,"a":{"x":[1,2]}}"#
        let response = makeResponse(headers: ["Content-Type": "application/json"], body: raw)
        let model = AppModel()
        model.response = response
        XCTAssertEqual(model.responseTreeState, .idle)

        model.ensureResponseDisplayLoaded()
        XCTAssertEqual(model.responseDisplay?.isJSON, true)
        XCTAssertEqual(model.responseTreeState, .idle, "分类不构建树（默认不解析）")
        XCTAssertNil(model.responseTextView)
        XCTAssertLessThanOrEqual(response.body.totalBytesRead, ResponseBodyDisplay.sniffByteLimit)

        model.loadResponseTree()
        let state = await waitForTreeState(model) { if case .ready = $0 { return true } else { return false } }
        let doc = try XCTUnwrap(readyDocument(state))
        XCTAssertEqual(doc.root.members.map(\.key), ["b", "a"])
        XCTAssertEqual(doc.nodeCount, 6)
        XCTAssertNil(model.responseTextView, "树状模式同一时间只留树，不留文本")

        // 同一响应再调一次不重复构建（还是 ready）
        model.loadResponseTree()
        XCTAssertEqual(model.responseTreeState, state)

        // 切回 Raw：树状态清空
        model.loadResponseText(pretty: false)
        XCTAssertEqual(model.responseTreeState, .idle)
        XCTAssertNotNil(model.responseTextView)
    }

    func testNonJSONBinaryAndImageResponsesIgnoreTree() {
        let model = AppModel()
        model.response = makeResponse(headers: ["Content-Type": "text/plain"], body: "hello")
        model.loadResponseTree()
        XCTAssertEqual(model.responseTreeState, .idle)

        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00])
        model.response = HTTPResponse(
            statusCode: 200,
            headers: ["Content-Type": "image/png"],
            body: try! ResponseBody(data: png),
            durationMs: 1,
            byteCount: png.count,
            finalURL: nil
        )
        model.loadResponseTree()
        XCTAssertEqual(model.responseTreeState, .idle)

        model.response = HTTPResponse(
            statusCode: 200,
            headers: ["Content-Type": "application/json"],
            body: try! ResponseBody(data: Data([0x00, 0x01, 0x02, 0x03])),
            durationMs: 1,
            byteCount: 4,
            finalURL: nil
        )
        model.loadResponseTree()
        XCTAssertEqual(model.responseTreeState, .idle, "二进制（含 NUL）不当 JSON 解析")
    }

    func testTooLargeByBytesRejectedWithoutReadingFile() async {
        // 2 MB + 一点的 JSON：按字节上限直接拒绝，不读文件
        let big = "{\"data\":\"" + String(repeating: "x", count: JSONTreeLimits.maxSourceBytes) + "\"}"
        let response = makeResponse(headers: ["Content-Type": "application/json"], body: big)
        XCTAssertGreaterThan(response.body.byteCount, JSONTreeLimits.maxSourceBytes)

        let direct = AppModel.buildResponseTree(body: response.body)
        XCTAssertEqual(direct, .tooLarge(byteCount: response.body.byteCount))
        XCTAssertEqual(response.body.totalBytesRead, 0, "超字节上限不读文件")

        let model = AppModel()
        model.response = response
        model.loadResponseTree()
        // byteCount 超限同步给 .tooLarge（不用等后台）
        XCTAssertEqual(model.responseTreeState, .tooLarge(byteCount: response.body.byteCount))
        XCTAssertNil(model.responseTextView)
    }

    func testTooLargeByCharactersAfterPrefixRead() {
        // 250,000 字符（< 2 MB 字节上限，但超过 200,000 字符显示上限）→ 读前缀后判过大
        let text = "{\"data\":\"" + String(repeating: "y", count: 250_000) + "\"}"
        let response = makeResponse(headers: ["Content-Type": "application/json"], body: text)
        let state = AppModel.buildResponseTree(body: response.body)
        XCTAssertEqual(state, .tooLarge(byteCount: response.body.byteCount))
        XCTAssertLessThanOrEqual(
            response.body.totalBytesRead,
            ResponseBodyDisplay.sniffByteLimit + JSONTreeLimits.maxSourceCharacters * 4
        )
    }

    func testInvalidJSONProducesInvalidStateWithPosition() async {
        // 缺冒号：宽松预处理也救不了（注释 / 尾随逗号会被宽松模式接受并标 isLenient）
        let raw = "{\n  \"a\" 1\n}"
        let direct = AppModel.parseResponseTree(raw)
        guard case .invalid(let line, let column, let message) = direct else {
            return XCTFail("应该是 .invalid，实际：\(direct)")
        }
        XCTAssertEqual(line, 2)
        XCTAssertEqual(column, 7)
        XCTAssertEqual(message, "键后面缺少冒号「:」")

        let model = AppModel()
        model.response = makeResponse(headers: ["Content-Type": "application/json"], body: raw)
        model.loadResponseTree()
        let state = await waitForTreeState(model) { if case .invalid = $0 { return true } else { return false } }
        guard case .invalid(let l, _, _) = state else {
            return XCTFail("应为 .invalid，实际：\(state)")
        }
        XCTAssertEqual(l, 2)
    }

    func testLenientJSONBuildsReadyWithFlag() async throws {
        let model = AppModel()
        model.response = makeResponse(
            headers: ["Content-Type": "application/json"],
            body: "{\n  \"a\": 1, // comment\n  \"b\": [1, 2,],\n}"
        )
        model.loadResponseTree()
        let state = await waitForTreeState(model) { if case .ready = $0 { return true } else { return false } }
        let doc = try XCTUnwrap(readyDocument(state))
        XCTAssertTrue(doc.isLenient)
        XCTAssertEqual(doc.root.members.map(\.key), ["a", "b"])
    }

    func testResponseChangeClearsTreeAndDiscardsStaleResult() async throws {
        let bodyA = #"{"which":"AAA","pad":"1234567890"}"#
        let bodyB = #"{"which":"BBB"}"#
        let model = AppModel()
        // 慢构建器：A 睡 150ms 才返回；B 立刻返回。
        model.responseTreeBuilder = { body in
            let marker = body.byteCount == Data(bodyA.utf8).count ? "AAA" : "BBB"
            if marker == "AAA" { usleep(150_000) }
            return AppModel.parseResponseTree(#"{"which":"\#(marker)"}"#)
        }

        model.response = makeResponse(headers: ["Content-Type": "application/json"], body: bodyA)
        model.loadResponseTree()
        XCTAssertEqual(model.responseTreeState, .loading)

        // 没等 A 完成就换响应 B
        model.response = makeResponse(headers: ["Content-Type": "application/json"], body: bodyB)
        XCTAssertEqual(model.responseTreeState, .idle, "换响应清空树状态")
        model.loadResponseTree()

        let state = await waitForTreeState(model) { if case .ready = $0 { return true } else { return false } }
        let doc = try XCTUnwrap(readyDocument(state))
        XCTAssertEqual(doc.root.members.first?.value.scalar, "BBB")

        // 等 A 的迟到结果回来：必须被代次丢弃，不能覆盖 B
        try? await Task.sleep(nanoseconds: 250_000_000)
        let finalDoc = try XCTUnwrap(readyDocument(model.responseTreeState))
        XCTAssertEqual(finalDoc.root.members.first?.value.scalar, "BBB")
    }

    func testSwitchingBackToTextDiscardsInFlightTreeBuild() async {
        let body = #"{"a":1}"#
        let model = AppModel()
        model.responseTreeBuilder = { _ in
            usleep(120_000)
            return AppModel.parseResponseTree(#"{"a":1}"#)
        }
        model.response = makeResponse(headers: ["Content-Type": "application/json"], body: body)
        model.loadResponseTree()
        XCTAssertEqual(model.responseTreeState, .loading)

        // 用户在构建完成前切回 Raw
        model.loadResponseText(pretty: false)
        XCTAssertEqual(model.responseTreeState, .idle)
        XCTAssertNotNil(model.responseTextView)

        try? await Task.sleep(nanoseconds: 220_000_000)
        XCTAssertEqual(model.responseTreeState, .idle, "切回文本后迟到的树构建结果被丢弃")
    }
}
