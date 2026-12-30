import XCTest
@testable import TRequestCore

/// `MiniYAML`：够用就好的 YAML 子集解析器（块映射 / 序列 / 标量 / flow / 块标量 / 注释 / 锚点 / 错误）。
final class MiniYAMLTests: XCTestCase {

    private func parse(_ text: String) -> OpenAPIValue? {
        let result = MiniYAML.parse(text)
        XCTAssertNil(result.error, "不应报错：\(String(describing: result.error))")
        return result.value
    }

    private func errorOf(_ text: String) -> MiniYAMLErrorInfo? {
        MiniYAML.parse(text).error
    }

    // MARK: 块结构

    func testBlockMappingNestedAndSequence() {
        let value = parse("""
        name: demo
        version: 1
        tags:
          - name: pets
            description: 宠物
          - name: store
        nested:
          a: b
          c:
            - 1
            - 2
        """)
        XCTAssertEqual(value?.string("name"), "demo")
        XCTAssertEqual(value?.member("version"), .number("1"))
        let tags = value?.array("tags")
        XCTAssertEqual(tags?.count, 2)
        XCTAssertEqual(tags?[0].string("name"), "pets")
        XCTAssertEqual(tags?[0].string("description"), "宠物")
        XCTAssertEqual(tags?[1].string("name"), "store")
        XCTAssertEqual(value?.member("nested")?.string("a"), "b")
        XCTAssertEqual(value?.member("nested")?.member("c"), .array([.number("1"), .number("2")]))
    }

    func testCompactSequenceMappingAndNestedSequence() {
        let value = parse("""
        items:
          - name: a
            tags: [x, y]
          - name: b
          - - nested1
            - nested2
        matrix:
          - [1, 2]
          - [3, 4]
        """)
        let items = value?.array("items")
        XCTAssertEqual(items?.count, 3)
        XCTAssertEqual(items?[0].string("name"), "a")
        XCTAssertEqual(items?[0].array("tags"), [.string("x"), .string("y")])
        XCTAssertEqual(items?[1].string("name"), "b")
        XCTAssertEqual(items?[2], .array([.string("nested1"), .string("nested2")]))
        XCTAssertEqual(value?.member("matrix"), .array([
            .array([.number("1"), .number("2")]),
            .array([.number("3"), .number("4")])
        ]))
    }

    func testIndentlessSequenceAndEmptyValue() {
        let value = parse("""
        key:
        - a
        - b
        other: 1
        empty:
        last: ~
        """)
        XCTAssertEqual(value?.member("key"), .array([.string("a"), .string("b")]))
        XCTAssertEqual(value?.member("other"), .number("1"))
        XCTAssertEqual(value?.member("empty"), .null)
        XCTAssertEqual(value?.member("last"), .null)
    }

    func testSequenceOfPlainScalarsAndEmpties() {
        let value = parse("""
        list:
          - one
          - "two: three"
          -
          -    spaced
        """)
        XCTAssertEqual(value?.array("list"), [
            .string("one"), .string("two: three"), .null, .string("spaced")
        ])
    }

    // MARK: 标量

    func testScalarTypesAndNumberNormalization() {
        let value = parse("""
        a: null
        b: ~
        c: true
        d: False
        e: 42
        f: -3.5
        g: .5
        h: 1.
        i: +7
        j: 1e3
        k: 0x1f
        l: 0o17
        m: yes
        n: "true"
        o: '42'
        p: 007
        q: hello world
        r: 2024-01-01
        """)
        XCTAssertEqual(value?.member("a"), .null)
        XCTAssertEqual(value?.member("b"), .null)
        XCTAssertEqual(value?.member("c"), .bool(true))
        XCTAssertEqual(value?.member("d"), .bool(false))
        XCTAssertEqual(value?.member("e"), .number("42"))
        XCTAssertEqual(value?.member("f"), .number("-3.5"))
        XCTAssertEqual(value?.member("g"), .number("0.5"))
        XCTAssertEqual(value?.member("h"), .number("1.0"))
        XCTAssertEqual(value?.member("i"), .number("7"))
        XCTAssertEqual(value?.member("j"), .number("1e3"))
        XCTAssertEqual(value?.member("k"), .number("31"))
        XCTAssertEqual(value?.member("l"), .number("15"))
        XCTAssertEqual(value?.member("m"), .string("yes"))
        XCTAssertEqual(value?.member("n"), .string("true"))
        XCTAssertEqual(value?.member("o"), .string("42"))
        XCTAssertEqual(value?.member("p"), .number("7"))
        XCTAssertEqual(value?.member("q"), .string("hello world"))
        XCTAssertEqual(value?.member("r"), .string("2024-01-01"))
    }

    func testQuotedStringEscapes() {
        let value = parse(#"""
        double: "line1\nline2\t\"quoted\" \\ \u4e2d\u6587"
        single: 'it''s ok'
        hashInQuote: "a # b"
        """#)
        XCTAssertEqual(value?.string("double"), "line1\nline2\t\"quoted\" \\ 中文")
        XCTAssertEqual(value?.string("single"), "it's ok")
        XCTAssertEqual(value?.string("hashInQuote"), "a # b")
    }

    func testQuotedKeyWithColonAndSpaces() {
        let value = parse("""
        "a: b": 1
        'x y': two
        plain: 3
        """)
        XCTAssertEqual(value?.member("a: b"), .number("1"))
        XCTAssertEqual(value?.string("x y"), "two")
        XCTAssertEqual(value?.member("plain"), .number("3"))
    }

    // MARK: 注释

    func testCommentsIgnoredOutsideQuotesAndURLFragments() {
        let value = parse("""
        # top comment
        key: value # trailing
        url: https://example.com/a#frag  # real comment
        quoted: "value # not comment"
        list:
          - one # first
          - two
        """)
        XCTAssertEqual(value?.string("key"), "value")
        XCTAssertEqual(value?.string("url"), "https://example.com/a#frag")
        XCTAssertEqual(value?.string("quoted"), "value # not comment")
        XCTAssertEqual(value?.array("list"), [.string("one"), .string("two")])
    }

    // MARK: 块标量

    func testBlockScalarLiteralChompAndFolded() {
        let value = parse("""
        script: |
          line1
          line2
        strip: |-
          no newline
        keep: |+
          text

        folded: >
          one
          two

          three
        foldedStrip: >-
          a
          b
        """)
        XCTAssertEqual(value?.string("script"), "line1\nline2\n")
        XCTAssertEqual(value?.string("strip"), "no newline")
        XCTAssertEqual(value?.string("keep"), "text\n\n")
        XCTAssertEqual(value?.string("folded"), "one two\nthree\n")
        XCTAssertEqual(value?.string("foldedStrip"), "a b")
    }

    func testBlockScalarInsideSequenceAndExplicitIndent() {
        let value = parse("""
        lines:
          - |
            first
            second
          - |2
              indented
        """)
        let items = value?.array("lines")
        XCTAssertEqual(items?[0], .string("first\nsecond\n"))
        XCTAssertEqual(items?[1], .string("  indented\n"))
    }

    // MARK: flow

    func testFlowCollectionsSingleAndMultiline() {
        let value = parse("""
        list: [1, "two", {k: v, n: 3}, [a, b]]
        empty: {}
        emptyList: []
        multi: [
          one,
          two, # trailing comment
        ]
        map: {a: 1, "b c": [x, y], d: }
        """)
        XCTAssertEqual(value?.array("list"), [
            .number("1"),
            .string("two"),
            .object([
                OpenAPIObjectMember(key: "k", value: .string("v")),
                OpenAPIObjectMember(key: "n", value: .number("3"))
            ]),
            .array([.string("a"), .string("b")])
        ])
        XCTAssertEqual(value?.member("empty"), .object([]))
        XCTAssertEqual(value?.member("emptyList"), .array([]))
        XCTAssertEqual(value?.array("multi"), [.string("one"), .string("two")])
        XCTAssertEqual(value?.member("map")?.member("a"), .number("1"))
        XCTAssertEqual(value?.member("map")?.member("b c"), .array([.string("x"), .string("y")]))
        XCTAssertEqual(value?.member("map")?.member("d"), .null)
    }

    func testFlowWithURLAndApostrophePlainScalars() {
        let value = parse("""
        urls: [https://example.com/a, http://x.test:8080/b]
        notes: {text: don't worry, other: fine}
        """)
        XCTAssertEqual(value?.array("urls"), [.string("https://example.com/a"), .string("http://x.test:8080/b")])
        XCTAssertEqual(value?.member("notes")?.string("text"), "don't worry")
        XCTAssertEqual(value?.member("notes")?.string("other"), "fine")
    }

    // MARK: 文档标记 / 多文档

    func testDocumentMarkersDirectiveAndMultipleDocuments() {
        let multi = MiniYAML.parse("""
        %YAML 1.2
        ---
        a: 1
        ---
        b: 2
        """)
        XCTAssertNil(multi.error)
        XCTAssertEqual(multi.value?.member("a"), .number("1"))
        XCTAssertNil(multi.value?.member("b"))
        XCTAssertTrue(multi.warnings.contains { $0.contains("多个文档") })

        let ended = parse("""
        ---
        key: val
        ...
        """)
        XCTAssertEqual(ended?.string("key"), "val")
    }

    func testDocumentStartWithInlineMapping() {
        let value = parse("--- a: 1\n    b: 2\n")
        XCTAssertEqual(value?.member("a"), .number("1"))
        XCTAssertEqual(value?.member("b"), .number("2"))
    }

    // MARK: 锚点 / 别名 / 合并键

    func testAnchorsAliasesAndMergeKey() {
        let value = parse("""
        defaults: &def
          timeout: 30
          retries: 3
        service:
          <<: *def
          retries: 5
        alias: *def
        inline: &num 7
        reused: *num
        """)
        XCTAssertEqual(value?.member("service")?.member("timeout"), .number("30"))
        XCTAssertEqual(value?.member("service")?.member("retries"), .number("5"))
        XCTAssertEqual(value?.member("alias")?.member("timeout"), .number("30"))
        XCTAssertEqual(value?.member("alias")?.member("retries"), .number("3"))
        XCTAssertEqual(value?.member("reused"), .number("7"))
    }

    func testUnknownAliasWarnsAndBecomesNull() {
        let result = MiniYAML.parse("a: *nope\n")
        XCTAssertNil(result.error)
        XCTAssertEqual(result.value?.member("a"), .null)
        XCTAssertTrue(result.warnings.contains { $0.contains("*nope") })
    }

    // MARK: 容错与错误

    func testTabIndentWarnsAndStillParses() {
        let result = MiniYAML.parse("a:\n\tb: 1\n")
        XCTAssertNil(result.error)
        XCTAssertEqual(result.value?.member("a")?.member("b"), .number("1"))
        XCTAssertTrue(result.warnings.contains { $0.contains("Tab") })
    }

    func testIndentMismatchReportsLine() {
        let error = errorOf("a: 1\n  b: 2\n")
        XCTAssertEqual(error?.line, 2)
        XCTAssertTrue(error?.message.contains("缩进") == true)
    }

    func testUnterminatedQuoteAndFlowReportErrors() {
        let quoteError = errorOf("a: \"unterminated\n")
        XCTAssertNotNil(quoteError)
        XCTAssertTrue(quoteError?.message.contains("双引号") == true)

        let singleError = errorOf("a: 'unterminated\n")
        XCTAssertTrue(singleError?.message.contains("单引号") == true)

        let flowError = errorOf("a: [1, 2\n")
        XCTAssertNotNil(flowError)
        XCTAssertTrue(flowError?.message.contains("flow") == true)
    }

    func testMalformedBlockScalarHeaderAndMissingColon() {
        let scalarError = errorOf("a: |zz\n  text\n")
        XCTAssertNotNil(scalarError)
        XCTAssertTrue(scalarError?.message.contains("块标量") == true)

        // 映射上下文里的一行没有冒号 → 报错带行号
        let error = errorOf("a: 1\nnot a mapping line\n")
        XCTAssertNotNil(error)
        debugPrint(error ?? "")
    }

    func testEmptyAndCommentOnlyDocuments() {
        let empty = MiniYAML.parse("")
        XCTAssertNil(empty.error)
        XCTAssertEqual(empty.value, .null)
        let comments = MiniYAML.parse("# only comment\n   \n")
        XCTAssertNil(comments.error)
        XCTAssertEqual(comments.value, .null)
        let scalar = parse("just a plain scalar")
        XCTAssertEqual(scalar, .string("just a plain scalar"))
    }

    func testCRLFAndBOMHandling() {
        let value = parse("\u{FEFF}a: 1\r\nb:\r\n  - x\r\n  - y\r\n")
        XCTAssertEqual(value?.member("a"), .number("1"))
        XCTAssertEqual(value?.member("b"), .array([.string("x"), .string("y")]))
    }

    func testDeepIndentationDoesNotCrash() {
        // 200 层嵌套超过上限 → 报错而不是栈溢出
        let depth = 200
        var text = ""
        for level in 0..<depth {
            text += String(repeating: "  ", count: level) + "k\(level):\n"
        }
        text += String(repeating: "  ", count: depth) + "leaf: 1\n"
        let result = MiniYAML.parse(text)
        XCTAssertNotNil(result.error)
        XCTAssertTrue(result.error?.message.contains("嵌套") == true)
    }
}
