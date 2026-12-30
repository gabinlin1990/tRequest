import XCTest
@testable import TRequestCore

/// `JSONTools`：保序格式化 / 压缩 / 校验（行列）/ 词法 token（偏移、非法输入容错）。
final class JSONToolsTests: XCTestCase {

    // MARK: - pretty：保序 + 缩进 + 空容器

    func testPrettyKeepsKeyOrderAndUsesTwoSpaceIndent() {
        let input = #"{"z":1,"a":2,"m":{"y":true,"b":null}}"#
        let expected = """
        {
          "z": 1,
          "a": 2,
          "m": {
            "y": true,
            "b": null
          }
        }
        """
        XCTAssertEqual(JSONTools.prettyJSON(input), expected)
    }

    func testPrettyNestedArraysAndCompactEmptyContainers() {
        let input = #"{"a":[1,[2,3],{"k":"v"}],"e":{},"f":[]}"#
        let expected = """
        {
          "a": [
            1,
            [
              2,
              3
            ],
            {
              "k": "v"
            }
          ],
          "e": {},
          "f": []
        }
        """
        XCTAssertEqual(JSONTools.prettyJSON(input), expected)
    }

    func testPrettyRootScalarsAndEmptyRoots() {
        XCTAssertEqual(JSONTools.prettyJSON("  {}  "), "{}")
        XCTAssertEqual(JSONTools.prettyJSON("[]"), "[]")
        XCTAssertEqual(JSONTools.prettyJSON(#" "hi" "#), #""hi""#)
        XCTAssertEqual(JSONTools.prettyJSON("42"), "42")
        XCTAssertEqual(JSONTools.prettyJSON("true"), "true")
        XCTAssertEqual(JSONTools.prettyJSON("null"), "null")
    }

    func testPrettyPreservesNumberLiteralsVerbatim() {
        let input = #"{"a":1.0,"b":1e5,"c":-0.0,"d":123456789012345678901234567890,"e":1.50,"f":1E+10,"g":-2.5e-3}"#
        let expected = """
        {
          "a": 1.0,
          "b": 1e5,
          "c": -0.0,
          "d": 123456789012345678901234567890,
          "e": 1.50,
          "f": 1E+10,
          "g": -2.5e-3
        }
        """
        XCTAssertEqual(JSONTools.prettyJSON(input), expected)
    }

    func testPrettyPreservesEscapesAndUnicodeVerbatim() {
        let input = #"{"esc":"a\"b\\c\/d\n\t\u4e2d\u6587","raw":"中文😀"}"#
        let expected = #"""
        {
          "esc": "a\"b\\c\/d\n\t\u4e2d\u6587",
          "raw": "中文😀"
        }
        """#
        XCTAssertEqual(JSONTools.prettyJSON(input), expected)
    }

    func testPrettyIsIdempotentAndKeepsDuplicateKeys() {
        let input = #"{"a":1,"a":2,"nested":{"b":[{"c":3}]}}"#
        let once = JSONTools.prettyJSON(input)
        XCTAssertNotNil(once)
        XCTAssertEqual(JSONTools.prettyJSON(once ?? ""), once)
        XCTAssertTrue((once ?? "").contains(#""a": 1,"#))
        XCTAssertTrue((once ?? "").contains(#""a": 2"#), "重复键不能互相覆盖")
    }

    func testPrettyReturnsNilForInvalidOrEmptyInput() {
        XCTAssertNil(JSONTools.prettyJSON(""))
        XCTAssertNil(JSONTools.prettyJSON("   \n "))
        XCTAssertNil(JSONTools.prettyJSON(#"{"a":1,}"#))
        XCTAssertNil(JSONTools.prettyJSON("{}{}"))
        XCTAssertNil(JSONTools.prettyJSON(#"{"a":}"#))
        XCTAssertNil(JSONTools.prettyJSON("[1, 2"))
    }

    // MARK: - minify

    func testMinifyStripsStructuralWhitespaceButKeepsStringSpaces() {
        let input = """
        {
          "msg" : "hello   world",
          "list" : [ 1 , 2 , { "k" : [ ] } ]
        }
        """
        XCTAssertEqual(JSONTools.minifyJSON(input), #"{"msg":"hello   world","list":[1,2,{"k":[]}]}"#)
    }

    func testMinifyMatchesPrettyRoundTripAndPreservesLiterals() {
        let input = #"{"b":1.0,"a":"x\"y","c":[true,null]}"#
        let pretty = JSONTools.prettyJSON(input) ?? ""
        XCTAssertEqual(JSONTools.minifyJSON(pretty), input)
    }

    func testMinifyReturnsNilForInvalidInput() {
        XCTAssertNil(JSONTools.minifyJSON(""))
        XCTAssertNil(JSONTools.minifyJSON(#"{"a":01}"#))
        XCTAssertNil(JSONTools.minifyJSON(#"{"a":1"#))
    }

    // MARK: - validate：合法

    func testValidateAcceptsCommonDocuments() {
        XCTAssertEqual(JSONTools.validateJSON("{}"), .ok)
        XCTAssertEqual(JSONTools.validateJSON("[]"), .ok)
        XCTAssertEqual(JSONTools.validateJSON(#" { "a" : [ 1 , 2.5 , -3e+2 , true , false , null , { } , [ ] , "s" ] } "#), .ok)
        XCTAssertEqual(JSONTools.validateJSON(#""just a string""#), .ok)
        XCTAssertEqual(JSONTools.validateJSON("0"), .ok)
        XCTAssertEqual(JSONTools.validateJSON("-0.5e-7"), .ok)
        XCTAssertEqual(JSONTools.validateJSON("\n\n\t {\"a\":1} \n"), .ok)
    }

    func testValidateAcceptsEscapedQuotesAndUnicodeEscapes() {
        XCTAssertEqual(JSONTools.validateJSON(#"{"a":"quote \" backslash \\ slash \/ \b\f\n\r\t unicode \u00e9"}"#), .ok)
        XCTAssertTrue(JSONTools.validateJSON(#"{"a":"中文 😀"}"#).isValid)
    }

    // MARK: - validate：错误行列（1-based）

    func testValidateReportsMissingColonWithColumn() {
        let result = JSONTools.validateJSON(#"{"a" 1}"#)
        guard case .error(let message, let line, let column) = result else {
            return XCTFail("应该报错")
        }
        XCTAssertEqual(message, "键后面缺少冒号「:」")
        XCTAssertEqual(line, 1)
        XCTAssertEqual(column, 6) // 指向 `1`
    }

    func testValidateReportsTrailingCommaOnCorrectLineAndColumn() {
        let input = """
        {
          "a": 1,
          "b": [1, 2,],
          "c": 3
        }
        """
        let result = JSONTools.validateJSON(input)
        XCTAssertEqual(result, .error(message: "结尾多了一个逗号", line: 3, column: 14))
        XCTAssertEqual(result.errorLine, 3)
        XCTAssertEqual(result.errorColumn, 14)
        XCTAssertFalse(result.isValid)
        XCTAssertEqual(result.errorMessage, "结尾多了一个逗号")
    }

    func testValidateReportsObjectTrailingComma() {
        let result = JSONTools.validateJSON("{\n  \"a\": 1,\n}")
        XCTAssertEqual(result, .error(message: "结尾多了一个逗号", line: 3, column: 1))
    }

    func testValidateReportsMissingValue() {
        let result = JSONTools.validateJSON(#"{"a": }"#)
        XCTAssertEqual(result.errorLine, 1)
        XCTAssertEqual(result.errorColumn, 7)
        XCTAssertEqual(result.errorMessage, "意外的字符「}」，这里应该是一个 JSON 值")
    }

    func testValidateReportsMissingClosingBraceAtEnd() {
        let result = JSONTools.validateJSON(#"{"a": 1"#)
        XCTAssertEqual(result.errorMessage, "对象没有闭合，缺少「}」")
        XCTAssertEqual(result.errorLine, 1)
        XCTAssertEqual(result.errorColumn, 8) // 文本末尾之后一列
    }

    func testValidateReportsMissingCommaInObjectAndArray() {
        let objectResult = JSONTools.validateJSON(#"{"a":1 "b":2}"#)
        XCTAssertEqual(objectResult.errorMessage, "对象成员之间缺少逗号（或对象缺少结束的「}」）")
        XCTAssertEqual(objectResult.errorColumn, 8)

        let arrayResult = JSONTools.validateJSON("[1 2]")
        XCTAssertEqual(arrayResult.errorMessage, "数组元素之间缺少逗号（或数组缺少结束的「]」）")
        XCTAssertEqual(arrayResult.errorColumn, 4)
    }

    func testValidateReportsUnterminatedString() {
        let result = JSONTools.validateJSON(#"{"a": "abc}"#)
        XCTAssertEqual(result.errorMessage, "字符串没有闭合（缺少结束的双引号）")
        XCTAssertEqual(result.errorLine, 1)
        XCTAssertEqual(result.errorColumn, 7) // 指向字符串开头
    }

    func testValidateReportsControlCharacterInsideString() {
        let input = "{\"a\": \"x\ny\"}"
        let result = JSONTools.validateJSON(input)
        XCTAssertEqual(result.errorMessage, "字符串里不能直接出现换行或控制字符（要写成 \\n 这类转义）")
        XCTAssertEqual(result.errorLine, 1)
        XCTAssertEqual(result.errorColumn, 7)
    }

    func testValidateReportsBadEscapes() {
        let badChar = JSONTools.validateJSON(#"{"a": "x\qy"}"#)
        XCTAssertEqual(badChar.errorMessage, "字符串里有无效的转义序列「\\q」")

        let badUnicode = JSONTools.validateJSON(#"{"a": "\u12G4"}"#)
        XCTAssertEqual(badUnicode.errorMessage, "字符串里有无效的 \\u 转义（后面要跟 4 位十六进制数）")
    }

    func testValidateReportsBadNumbers() {
        XCTAssertEqual(JSONTools.validateJSON(#"{"a": 01}"#).errorMessage, "无效的数字「01」")
        XCTAssertEqual(JSONTools.validateJSON(#"{"a": 1.}"#).errorMessage, "无效的数字「1.」")
        XCTAssertEqual(JSONTools.validateJSON(#"{"a": 1e}"#).errorMessage, "无效的数字「1e」")
        XCTAssertEqual(JSONTools.validateJSON(#"{"a": -}"#).errorMessage, "无效的数字「-」")
        XCTAssertEqual(JSONTools.validateJSON(#"{"a": 1.2.3}"#).errorMessage, "无效的数字「1.2.3」")
        XCTAssertEqual(JSONTools.validateJSON(#"{"a": 123abc}"#).errorMessage, "无效的数字「123abc」")
    }

    func testValidateReportsBadLiteralsAndUnexpectedChars() {
        XCTAssertEqual(JSONTools.validateJSON(#"{"a": tru}"#).errorMessage, "无效的字面量「tru」（应为 true / false / null）")
        XCTAssertEqual(JSONTools.validateJSON(#"{"a": True}"#).errorMessage, "无效的字面量「True」（JSON 只有小写的 true / false / null）")
        XCTAssertEqual(JSONTools.validateJSON(#"{"a": @}"#).errorMessage, "意外的字符「@」")
        XCTAssertEqual(JSONTools.validateJSON("[1,,2]").errorMessage, "意外的字符「,」，这里应该是一个 JSON 值")
        XCTAssertEqual(JSONTools.validateJSON(#"{1: 2}"#).errorMessage, "对象的键必须是双引号字符串")
    }

    func testValidateReportsTrailingContentEmptyAndDeepNesting() {
        XCTAssertEqual(JSONTools.validateJSON(#"{} {}"#), .error(message: "文档末尾有多余内容", line: 1, column: 4))
        XCTAssertEqual(JSONTools.validateJSON(""), .error(message: "内容为空", line: 1, column: 1))
        XCTAssertEqual(JSONTools.validateJSON(" \n\t "), .error(message: "内容为空", line: 1, column: 1))

        let deep = String(repeating: "[", count: 300) + String(repeating: "]", count: 300)
        let deepResult = JSONTools.validateJSON(deep)
        XCTAssertFalse(deepResult.isValid)
        XCTAssertTrue(deepResult.errorMessage?.contains("嵌套层级过深") == true)
        // 上限以内要合法（256 层以内）
        let okayDepth = String(repeating: "[", count: 200) + String(repeating: "]", count: 200)
        XCTAssertTrue(JSONTools.validateJSON(okayDepth).isValid)
    }

    // MARK: - tokenize：类型与偏移

    func testTokenizeClassifiesAllKindsAndCoversWholeInput() {
        let input = #"{"a": 1, "b": [true, false, null, "x\"y"], "c": -1.5e+2}"#
        let tokens = JSONTools.tokenize(input)
        XCTAssertEqual(tokens.map(\.text).joined(), input, "token 必须首尾相接覆盖整段输入")

        var cursor = 0
        for token in tokens {
            XCTAssertEqual(token.range.location, cursor)
            XCTAssertEqual((input as NSString).substring(with: token.range), token.text)
            cursor += token.range.length
        }
        XCTAssertEqual(cursor, (input as NSString).length)

        let byKind = Dictionary(grouping: tokens, by: \.kind)
        XCTAssertEqual(byKind[.key]?.map(\.text), [#""a""#, #""b""#, #""c""#])
        XCTAssertEqual(byKind[.string]?.map(\.text), [#""x\"y""#])
        XCTAssertEqual(byKind[.number]?.map(\.text), ["1", "-1.5e+2"])
        XCTAssertEqual(byKind[.bool]?.map(\.text), ["true", "false"])
        XCTAssertEqual(byKind[.null]?.map(\.text), ["null"])
        XCTAssertEqual(byKind[.punctuation]?.map(\.text), ["{", ":", ",", ":", "[", ",", ",", ",", "]", ",", ":", "}"])
        XCTAssertNil(byKind[.invalid])
    }

    func testTokenizeRecognisesKeyAcrossWhitespaceAndNewlines() {
        let input = "{\n  \"key\"\n  : 1\n}"
        let tokens = JSONTools.tokenize(input).filter { $0.kind != .whitespace }
        XCTAssertEqual(tokens.map(\.kind), [.punctuation, .key, .punctuation, .number, .punctuation])
        XCTAssertEqual(tokens[1].text, #""key""#)
    }

    func testTokenizeUsesUTF16OffsetsForEmojiAndCJK() {
        let input = #"["😀", "中文", 1]"#
        let tokens = JSONTools.tokenize(input).filter { $0.kind != .whitespace }
        XCTAssertEqual(tokens.map(\.kind), [.punctuation, .string, .punctuation, .string, .punctuation, .number, .punctuation])
        XCTAssertEqual(tokens[1].text, #""😀""#)
        XCTAssertEqual(tokens[1].range, NSRange(location: 1, length: 4), "😀 占 2 个 UTF-16 码元，加两个引号一共 4")
        XCTAssertEqual(tokens[3].text, #""中文""#)
        XCTAssertEqual(tokens[3].range, NSRange(location: 7, length: 4))
        XCTAssertEqual(tokens[5].range, NSRange(location: 13, length: 1))
        XCTAssertTrue(JSONTools.validateJSON(input).isValid)
    }

    func testTokenizeHandlesEscapedBackslashBeforeClosingQuote() {
        let input = #"["a\\", "b"]"#
        let tokens = JSONTools.tokenize(input).filter { $0.kind != .whitespace }
        XCTAssertEqual(tokens.map(\.kind), [.punctuation, .string, .punctuation, .string, .punctuation])
        XCTAssertEqual(tokens[1].text, #""a\\""#)
        XCTAssertEqual(tokens[3].text, #""b""#)
        XCTAssertTrue(JSONTools.validateJSON(input).isValid)
    }

    // MARK: - tokenize：非法 / 不完整输入不崩，尽量给出已有 token

    func testTokenizeOnIncompleteInputStillReturnsTokens() {
        let cases = [
            #"{"a": "未闭合"#,
            #"{"a": 1"#,
            "[1, 2, ",
            #"{"a" 1}"#,
            "{",
            "[",
            "\"",
            #"{"a": tru}"#,
            #"{"a": 1,}"#,
            #"["a\"]"#,
            #"{"a": "\u12"}"#,
            "{\"a\": \"line1\nline2\"}",
            #"{'single': 1}"#,
            "😀 {{variable}} 🎉",
            "not json at all",
        ]
        for input in cases {
            let tokens = JSONTools.tokenize(input)
            XCTAssertEqual(tokens.map(\.text).joined(), input, "输入：\(input)")
            var cursor = 0
            for token in tokens {
                XCTAssertEqual(token.range.location, cursor, "输入：\(input)")
                XCTAssertGreaterThan(token.range.length, 0, "输入：\(input)")
                cursor += token.range.length
            }
            XCTAssertEqual(cursor, (input as NSString).length, "输入：\(input)")
            // 以上输入都不是合法 JSON（tokenize 本身不抛错、不崩、不丢字）
            XCTAssertFalse(JSONTools.validateJSON(input).isValid, "输入：\(input)")
        }
    }

    func testTokenizeUnterminatedStringStopsAtRawNewlineSoLaterLinesStillTokenize() {
        let input = "{\"a\": \"oops\n\"b\": 1}"
        let tokens = JSONTools.tokenize(input).filter { $0.kind != .whitespace }
        XCTAssertEqual(tokens.first?.kind, .punctuation)
        XCTAssertEqual(tokens[1].kind, .key)
        XCTAssertEqual(tokens[3].kind, .invalid, "裸换行前的未闭合字符串")
        XCTAssertEqual(tokens[3].text, "\"oops\n", "非法 token 把惹祸的换行也带上（报错要说明是控制字符）")
        XCTAssertEqual(tokens[4].kind, .key, "下一行的键还能正常识别")
        XCTAssertEqual(tokens[4].text, "\"b\"")
    }

    func testTokenizeMarksInvalidNumbersAndWords() {
        let tokens = JSONTools.tokenize("01 1.2.3 -1.5e+2 True null true false -").filter { $0.kind != .whitespace }
        XCTAssertEqual(tokens.map(\.kind), [.invalid, .invalid, .number, .invalid, .null, .bool, .bool, .invalid])
        XCTAssertEqual(tokens.map(\.text), ["01", "1.2.3", "-1.5e+2", "True", "null", "true", "false", "-"])
    }

    // MARK: - 其他

    func testIsJSONContentTypeAndVariablePlaceholderHelpers() {
        XCTAssertTrue(JSONTools.isJSONContentType("application/json"))
        XCTAssertTrue(JSONTools.isJSONContentType("application/json; charset=utf-8"))
        XCTAssertTrue(JSONTools.isJSONContentType("application/problem+json"))
        XCTAssertTrue(JSONTools.isJSONContentType("TEXT/JSON"))
        XCTAssertFalse(JSONTools.isJSONContentType("text/plain"))
        XCTAssertFalse(JSONTools.isJSONContentType("text/html"))
        XCTAssertFalse(JSONTools.isJSONContentType(nil))
        XCTAssertFalse(JSONTools.isJSONContentType(""))

        XCTAssertTrue(JSONTools.containsVariablePlaceholders(#"{"url": "{{base}}/x"}"#))
        XCTAssertTrue(JSONTools.containsVariablePlaceholders("{{"))
        XCTAssertFalse(JSONTools.containsVariablePlaceholders(#"{"url": "x"}"#))
    }

    func testLargeDocumentPerformanceSanity() {
        // ~40KB 的 JSON：tokenize + validate + pretty 都要能跑完且结果正确
        let item = #"{"id":12345,"name":"item \"quoted\"","tags":["a","b"],"ok":true,"score":1.5,"note":null}"#
        let items = Array(repeating: item, count: 400)
        let doc = "[" + items.joined(separator: ",") + "]"
        XCTAssertGreaterThan(doc.utf8.count, 30_000)

        let tokens = JSONTools.tokenize(doc)
        XCTAssertEqual(tokens.map(\.text).joined(), doc)
        XCTAssertTrue(JSONTools.validateJSON(doc).isValid)
        let pretty = JSONTools.prettyJSON(doc)
        XCTAssertNotNil(pretty)
        XCTAssertEqual(JSONTools.minifyJSON(pretty ?? ""), doc)
        XCTAssertEqual(JSONTools.minifyJSON(doc), doc)
    }

    // MARK: - tokenizeRanges（高亮路径不造 String，Q8 / H1）

    func testTokenizeRangesMatchesTokenizeKindsAndRanges() {
        let samples = [
            #"{"a": 1, "b": [true, false, null], "c": {"d": "x\"y"}, "e": 1.5e-3}"#,
            #"{"unterminated": "abc"#,
            "  {  }\n\t[1,2,3,]  ",
            "not json at all: ???",
            "{\"k\": \"值\"}",
            "01 1.2.3 -1.5e+2 True null true false -"
        ]
        for sample in samples {
            let full = JSONTools.tokenize(sample)
            let ranges = JSONTools.tokenizeRanges(sample)
            XCTAssertEqual(ranges.map(\.kind), full.map(\.kind), "kind 序列一致：\(sample)")
            XCTAssertEqual(ranges.map(\.range), full.map(\.range), "range 序列一致：\(sample)")
            // 首尾相接、覆盖全文（按 range 长度求和 = 文本长度）
            let covered = ranges.reduce(0) { $0 + $1.range.length }
            XCTAssertEqual(covered, (sample as NSString).length, "恰好覆盖整个输入：\(sample)")
            var cursor = 0
            for token in ranges {
                XCTAssertEqual(token.range.location, cursor, "token 首尾相接：\(sample)")
                cursor = NSMaxRange(token.range)
            }
            // 按 range 取回原文拼起来 = 原文本（原文照程序化取，不靠 token.text）
            let ns = sample as NSString
            XCTAssertEqual(ranges.map { ns.substring(with: $0.range) }.joined(), sample)
        }
    }

    func testTokenizeRangesKeywordAndPunctuationKinds() {
        let text = #"{"t":true,"f":false,"n":null,"T":True,"x":nope}"#
        let kinds = JSONTools.tokenizeRanges(text).filter { $0.kind != .whitespace }
        // 找 true / false / null 的 kind
        func kindOf(_ literal: String) -> JSONTokenKind? {
            let ns = text as NSString
            let range = ns.range(of: literal)
            guard range.location != NSNotFound else { return nil }
            return JSONTools.tokenizeRanges(text).first { $0.range == range }?.kind
        }
        XCTAssertEqual(kindOf("true"), .bool)
        XCTAssertEqual(kindOf("false"), .bool)
        XCTAssertEqual(kindOf("null"), .null)
        XCTAssertEqual(kindOf("True"), .invalid, "大小写敏感")
        XCTAssertEqual(kindOf("nope"), .invalid, "关键字必须整词匹配（nope 不是 null）")
        // 标点：{ } : , 都是 punctuation：2 个花括号 + 5 个冒号 + 4 个逗号
        XCTAssertEqual(kinds.filter { $0.kind == .punctuation }.count, 11)
        XCTAssertEqual(kinds.last?.kind, .punctuation, "以 } 收尾")
    }

    func testTokenizeRangesLargeDocumentDoesNotCoverWithWrongCount() {
        // 200k 字符以内的量级：tokenizeRanges 能跑完，range 覆盖全文，kind 合法（普通测试就够，内存实测留给基准）
        let item = #"{"id":12345,"ok":true,"name":"abc"}"#
        let doc = "[" + Array(repeating: item, count: 2_000).joined(separator: ",") + "]"
        let ns = doc as NSString
        XCTAssertGreaterThan(ns.length, 50_000)
        let ranges = JSONTools.tokenizeRanges(doc)
        XCTAssertEqual(ranges.reduce(0) { $0 + $1.range.length }, ns.length)
        XCTAssertEqual(ranges.filter { $0.kind == .key }.count, 6_000)
        XCTAssertEqual(ranges.filter { $0.kind == .bool }.count, 2_000)
    }
}
