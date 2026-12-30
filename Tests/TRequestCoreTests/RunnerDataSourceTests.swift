import XCTest
@testable import TRequestCore

/// Runner 数据源：CSV / JSON 解析与边界。
final class RunnerDataSourceTests: XCTestCase {

    // MARK: - CSV

    func testCSVBasicHeaderAndRows() throws {
        let source = try RunnerDataSource.parseCSV("id,name\n1,alice\n2,bob\n")
        XCTAssertEqual(source.columns, ["id", "name"])
        XCTAssertEqual(source.rowCount, 2)
        XCTAssertEqual(source.rows[0], ["id": "1", "name": "alice"])
        XCTAssertEqual(source.rows[1], ["id": "2", "name": "bob"])
    }

    func testCSVQuotedFieldsWithCommasEscapedQuotesAndNewlines() throws {
        let csv = "id,note\n1,\"hello, world\"\n2,\"say \"\"hi\"\"\"\n3,\"line1\nline2\"\n"
        let source = try RunnerDataSource.parseCSV(csv)
        XCTAssertEqual(source.columns, ["id", "note"])
        XCTAssertEqual(source.rowCount, 3)
        XCTAssertEqual(source.rows[0]["note"], "hello, world")
        XCTAssertEqual(source.rows[1]["note"], "say \"hi\"")
        XCTAssertEqual(source.rows[2]["note"], "line1\nline2", "引号里的换行属于字段内容，不切行")
    }

    func testCSVCRLFBOMAndBlankLines() throws {
        let csv = "\u{FEFF}id,name\r\n1,alice\r\n\r\n2,bob\r\n\r\n"
        let source = try RunnerDataSource.parseCSV(csv)
        XCTAssertEqual(source.columns, ["id", "name"], "BOM 被去掉、表头去首尾空白")
        XCTAssertEqual(source.rowCount, 2, "空行被跳过")
        XCTAssertEqual(source.rows[0]["name"], "alice")
        XCTAssertEqual(source.rows[1]["name"], "bob")
    }

    func testCSVHeaderTrimmedValuesNotTrimmed() throws {
        let source = try RunnerDataSource.parseCSV(" id , name \n 1 , alice \n")
        XCTAssertEqual(source.columns, ["id", "name"])
        XCTAssertEqual(source.rows[0]["id"], " 1 ", "数据值原样保留，不 trim")
        XCTAssertEqual(source.rows[0]["name"], " alice ")
    }

    func testCSVEmptyFieldsAndShortRowsPadWithEmptyString() throws {
        let source = try RunnerDataSource.parseCSV("a,b,c\n1,,3\n4,5\n")
        XCTAssertEqual(source.rows[0], ["a": "1", "b": "", "c": "3"])
        XCTAssertEqual(source.rows[1], ["a": "4", "b": "5", "c": ""], "字段少于表头时缺的列补空串")
    }

    func testCSVQuotedEmptyStringIsARowButBlankLineIsNot() throws {
        let source = try RunnerDataSource.parseCSV("a\n\"\"\n\n")
        XCTAssertEqual(source.columns, ["a"])
        XCTAssertEqual(source.rowCount, 1, "引号包的空字段是一条数据行；空行不是")
        XCTAssertEqual(source.rows[0]["a"], "")
    }

    func testCSVHeaderOnlyHasNoRows() throws {
        let source = try RunnerDataSource.parseCSV("id,name\n")
        XCTAssertEqual(source.columns, ["id", "name"])
        XCTAssertTrue(source.isEmpty)
        XCTAssertEqual(source.rowCount, 0)
    }

    func testCSVHeaderErrors() {
        XCTAssertThrowsError(try RunnerDataSource.parseCSV("")) { error in
            XCTAssertEqual(error as? RunnerDataError, .emptyInput)
        }
        XCTAssertThrowsError(try RunnerDataSource.parseCSV("\n\n")) { error in
            XCTAssertEqual(error as? RunnerDataError, .emptyInput)
        }
        XCTAssertThrowsError(try RunnerDataSource.parseCSV("id,,name\n1,2,3\n")) { error in
            XCTAssertEqual(error as? RunnerDataError, .emptyHeader(column: 2))
        }
        XCTAssertThrowsError(try RunnerDataSource.parseCSV("id,id\n1,2\n")) { error in
            XCTAssertEqual(error as? RunnerDataError, .duplicateHeader(name: "id"))
        }
    }

    func testCSVRowWithMoreFieldsThanHeaderErrors() {
        XCTAssertThrowsError(try RunnerDataSource.parseCSV("id,name\n1,alice,extra\n")) { error in
            XCTAssertEqual(error as? RunnerDataError, .rowColumnMismatch(row: 1, expected: 2, found: 3))
        }
    }

    func testCSVUnterminatedQuoteErrors() {
        XCTAssertThrowsError(try RunnerDataSource.parseCSV("id,note\n1,\"unclosed\n")) { error in
            XCTAssertEqual(error as? RunnerDataError, .unterminatedQuote(record: 2))
        }
    }

    func testCSVDataLimits() {
        let wideHeader = (0..<65).map { "c\($0)" }.joined(separator: ",")
        let wideRow = (0..<65).map { "v\($0)" }.joined(separator: ",")
        XCTAssertThrowsError(try RunnerDataSource.parseCSV(wideHeader + "\n" + wideRow + "\n")) { error in
            XCTAssertEqual(error as? RunnerDataError, .tooManyColumns(columns: 65, limit: 64))
        }

        var manyRows = "a\n"
        manyRows += String(repeating: "x\n", count: RunnerDataSource.maxRows + 1)
        XCTAssertThrowsError(try RunnerDataSource.parseCSV(manyRows)) { error in
            XCTAssertEqual(error as? RunnerDataError, .tooManyRows(rows: RunnerDataSource.maxRows + 1, limit: RunnerDataSource.maxRows))
        }

        let huge = "a\n" + String(repeating: "x", count: RunnerDataSource.maxBytes + 1)
        XCTAssertThrowsError(try RunnerDataSource.parseCSV(huge)) { error in
            guard case .tooLarge(let bytes, let limit) = (error as? RunnerDataError) else {
                return XCTFail("应报 tooLarge，实际：\(error)")
            }
            XCTAssertGreaterThan(bytes, RunnerDataSource.maxBytes)
            XCTAssertEqual(limit, RunnerDataSource.maxBytes)
        }
    }

    func testCSVInvalidUTF8Errors() {
        let data = Data([0xFF, 0xFE, 0x00, 0x41])
        XCTAssertThrowsError(try RunnerDataSource.parseCSV(data: data)) { error in
            XCTAssertEqual(error as? RunnerDataError, .invalidUTF8)
        }
    }

    func testCSVFromDataParsesUTF8() throws {
        let data = Data("id,city\n1,北京\n".utf8)
        let source = try RunnerDataSource.parseCSV(data: data)
        XCTAssertEqual(source.rows[0]["city"], "北京")
    }

    // MARK: - JSON

    func testJSONRowsTypesCoercedToStringsAndColumnsSorted() throws {
        let json = """
        [
          {"id": 1, "active": true, "score": 1.5, "name": "alice", "note": null, "meta": {"b": 2, "a": 1}},
          {"id": 2, "active": false, "score": 2, "tags": ["x", "y"]}
        ]
        """
        let source = try RunnerDataSource.parseJSON(json)
        XCTAssertEqual(source.columns, ["active", "id", "meta", "name", "note", "score", "tags"], "列按字母序")
        XCTAssertEqual(source.rowCount, 2)
        XCTAssertEqual(source.rows[0]["id"], "1")
        XCTAssertEqual(source.rows[0]["active"], "true")
        XCTAssertEqual(source.rows[0]["score"], "1.5")
        XCTAssertEqual(source.rows[0]["name"], "alice")
        XCTAssertEqual(source.rows[0]["note"], "", "null → 空串")
        XCTAssertEqual(source.rows[0]["meta"], "{\"a\":1,\"b\":2}", "嵌套对象 → 紧凑 JSON")
        XCTAssertEqual(source.rows[1]["id"], "2")
        XCTAssertEqual(source.rows[1]["active"], "false")
        XCTAssertEqual(source.rows[1]["score"], "2", "整数数字不带 .0")
        XCTAssertEqual(source.rows[1]["tags"], "[\"x\",\"y\"]", "嵌套数组 → 紧凑 JSON")
        XCTAssertEqual(source.rows[1]["name"], "", "缺失列补空串")
    }

    func testJSONIntegerFormattingKeepsIntegersWithoutDecimal() throws {
        let source = try RunnerDataSource.parseJSON("[{\"n\": 42, \"big\": 9007199254740991, \"neg\": -7}]")
        XCTAssertEqual(source.rows[0]["n"], "42")
        XCTAssertEqual(source.rows[0]["big"], "9007199254740991")
        XCTAssertEqual(source.rows[0]["neg"], "-7")
    }

    func testJSONEmptyArrayAndErrors() throws {
        let empty = try RunnerDataSource.parseJSON("[]")
        XCTAssertEqual(empty.columns, [])
        XCTAssertTrue(empty.isEmpty)

        XCTAssertThrowsError(try RunnerDataSource.parseJSON("{\"a\": 1}")) { error in
            XCTAssertEqual(error as? RunnerDataError, .jsonRootNotArray)
        }
        XCTAssertThrowsError(try RunnerDataSource.parseJSON("[1, 2]")) { error in
            XCTAssertEqual(error as? RunnerDataError, .jsonItemNotObject(index: 1))
        }
        XCTAssertThrowsError(try RunnerDataSource.parseJSON("not json")) { error in
            guard case .invalidJSON = (error as? RunnerDataError) else {
                return XCTFail("应报 invalidJSON，实际：\(error)")
            }
        }
    }

    func testJSONRowLimitAndColumnsSortedDeterministically() throws {
        var json = "["
        for index in 0..<(RunnerDataSource.maxRows + 1) {
            if index > 0 { json += "," }
            json += "{\"a\": \(index)}"
        }
        json += "]"
        XCTAssertThrowsError(try RunnerDataSource.parseJSON(json)) { error in
            XCTAssertEqual(error as? RunnerDataError, .tooManyRows(rows: RunnerDataSource.maxRows + 1, limit: RunnerDataSource.maxRows))
        }
    }
}
