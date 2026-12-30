import XCTest
@testable import TRequestCore

/// 报告导出：JUnit XML 结构 / 转义、JSON 往返、schemaVersion。
final class RunnerReportExporterTests: XCTestCase {

    private func makeItem(
        index: Int,
        name: String,
        status: RunnerItemStatus,
        iterationIndex: Int = 0,
        statusCode: Int? = nil,
        durationMs: Double? = nil,
        errorCategory: RunnerErrorCategory? = nil,
        errorMessage: String? = nil,
        skipReason: String? = nil,
        assertions: [AssertionOutcome] = []
    ) -> RunnerItemResult {
        RunnerItemResult(
            index: index,
            iterationIndex: iterationIndex,
            requestID: UUID(),
            requestName: name,
            method: .get,
            url: "http://127.0.0.1:1/item",
            statusCode: statusCode,
            durationMs: durationMs,
            responseByteCount: statusCode != nil ? 12 : nil,
            status: status,
            errorCategory: errorCategory,
            errorMessage: errorMessage,
            skipReason: skipReason,
            assertions: assertions
        )
    }

    private func mixedReport() -> RunnerReport {
        let failedAssertion = AssertionOutcome(
            name: "statusEquals",
            kind: .statusEquals,
            passed: false,
            message: "状态码 200，期望 201",
            actual: "200",
            expected: "201"
        )
        let items = [
            makeItem(index: 0, name: "登录成功", status: .passed, statusCode: 200, durationMs: 120),
            makeItem(
                index: 1,
                name: "断言失败",
                status: .failed,
                statusCode: 200,
                durationMs: 80,
                errorCategory: .assertion,
                errorMessage: "断言未通过（1/1 项失败）",
                assertions: [failedAssertion]
            ),
            makeItem(index: 2, name: "500 错误", status: .failed, statusCode: 500, durationMs: 30, errorCategory: .status, errorMessage: "状态码 500 不在成功范围 200–399"),
            makeItem(index: 3, name: "超时请求", status: .failed, errorCategory: .timeout, errorMessage: "请求超时：The request timed out."),
            makeItem(index: 4, name: "SSE 流", status: .skipped, skipReason: Runner.sseSkipReason),
            makeItem(index: 5, name: "取消项", status: .cancelled, errorMessage: Runner.cancelledMessage)
        ]
        return RunnerReport(
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            finishedAt: Date(timeIntervalSince1970: 1_700_000_002.5),
            cancelled: false,
            configuration: RunnerConfiguration(),
            items: items
        )
    }

    // MARK: - JUnit

    func testJUnitStructureCountsAndTime() throws {
        let report = mixedReport()
        let xml = JUnitReportExporter.export(report)

        XCTAssertTrue(xml.hasPrefix("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"))
        XCTAssertTrue(xml.contains("<testsuites name=\"tRequest Runner\" tests=\"6\" failures=\"2\" errors=\"1\" skipped=\"2\" time=\"0.230\">"), xml)
        XCTAssertTrue(xml.contains("<testsuite name=\"tRequest Runner\" tests=\"6\" failures=\"2\" errors=\"1\" skipped=\"2\" time=\"0.230\" timestamp=\"2023-11-14T22:13:22.500Z\">"), xml)
        XCTAssertTrue(xml.hasSuffix("</testsuite>\n</testsuites>\n"))

        XCTAssertTrue(xml.contains("<testcase name=\"登录成功\" classname=\"tRequest.Runner\" time=\"0.120\"/>"), xml)
        XCTAssertTrue(xml.contains("<testcase name=\"断言失败\" classname=\"tRequest.Runner\" time=\"0.080\">"), xml)
        XCTAssertTrue(xml.contains("<failure message=\"断言未通过（1/1 项失败）\" type=\"assertion\">断言未通过（1/1 项失败）\n断言「statusEquals」失败：状态码 200，期望 201</failure>"), xml)
        XCTAssertTrue(xml.contains("<failure message=\"状态码 500 不在成功范围 200–399\" type=\"status\">"), xml)
        XCTAssertTrue(xml.contains("<error message=\"请求超时：The request timed out.\" type=\"timeout\">"), xml)
        XCTAssertTrue(xml.contains("<skipped message=\"SSE 请求暂不支持批量运行\"/>"), xml)
        XCTAssertTrue(xml.contains("<skipped message=\"运行已取消\"/>"), xml)

        let occurrences = xml.components(separatedBy: "<testcase ").count - 1
        XCTAssertEqual(occurrences, 6, "每项一个 testcase")

        // 整份 XML 必须是良构的。
        XCTAssertTrue(XMLParser(data: Data(xml.utf8)).parse(), "JUnit XML 应能通过 XMLParser 解析")
    }

    func testJUnitCustomSuiteNameAndMultiIterationRowSuffix() throws {
        let items = [
            makeItem(index: 0, name: "List", status: .passed, iterationIndex: 0, statusCode: 200, durationMs: 10),
            makeItem(index: 1, name: "Get", status: .passed, iterationIndex: 0, statusCode: 200, durationMs: 20),
            makeItem(index: 2, name: "List", status: .passed, iterationIndex: 1, statusCode: 200, durationMs: 30),
            makeItem(index: 3, name: "Get", status: .passed, iterationIndex: 1, statusCode: 200, durationMs: 40)
        ]
        let report = RunnerReport(
            startedAt: Date(timeIntervalSince1970: 0),
            finishedAt: Date(timeIntervalSince1970: 1),
            cancelled: false,
            configuration: RunnerConfiguration(),
            items: items
        )
        let xml = JUnitReportExporter.export(report, suiteName: "API <smoke> & more")
        XCTAssertTrue(xml.contains("<testsuites name=\"API &lt;smoke&gt; &amp; more\""), xml)
        XCTAssertTrue(xml.contains("<testsuite name=\"API &lt;smoke&gt; &amp; more\""), xml)
        XCTAssertTrue(xml.contains("name=\"List [行 1]\""), xml)
        XCTAssertTrue(xml.contains("name=\"List [行 2]\""), xml)
        XCTAssertTrue(xml.contains("name=\"Get [行 2]\""), xml)
        XCTAssertTrue(XMLParser(data: Data(xml.utf8)).parse())
    }

    func testJUnitSingleIterationHasNoRowSuffix() {
        let items = [makeItem(index: 0, name: "Only", status: .passed, statusCode: 200, durationMs: 5)]
        let report = RunnerReport(
            startedAt: Date(timeIntervalSince1970: 0),
            finishedAt: Date(timeIntervalSince1970: 1),
            cancelled: false,
            configuration: RunnerConfiguration(),
            items: items
        )
        let xml = JUnitReportExporter.export(report)
        XCTAssertTrue(xml.contains("name=\"Only\""))
        XCTAssertFalse(xml.contains("[行"))
    }

    func testJUnitEscapingOfSpecialCharactersAndControlCharacters() {
        let items = [
            makeItem(
                index: 0,
                name: "A & B <tag> \"q\" 's'",
                status: .failed,
                statusCode: 500,
                durationMs: 5,
                errorCategory: .network,
                errorMessage: "err <&> \"bad\" 'x' \u{01}\u{07} end"
            )
        ]
        let report = RunnerReport(
            startedAt: Date(timeIntervalSince1970: 0),
            finishedAt: Date(timeIntervalSince1970: 1),
            cancelled: false,
            configuration: RunnerConfiguration(),
            items: items
        )
        let xml = JUnitReportExporter.export(report)

        XCTAssertTrue(xml.contains("name=\"A &amp; B &lt;tag&gt; &quot;q&quot; &apos;s&apos;\""), xml)
        XCTAssertTrue(xml.contains("message=\"err &lt;&amp;&gt; &quot;bad&quot; &apos;x&apos; \u{FFFD}\u{FFFD} end\""), xml)
        XCTAssertFalse(xml.unicodeScalars.contains("\u{01}"), "XML 1.0 非法控制字符必须去掉")
        XCTAssertFalse(xml.unicodeScalars.contains("\u{07}"))
        XCTAssertTrue(XMLParser(data: Data(xml.utf8)).parse(), "转义后应仍是良构 XML")

        // 直接测转义函数边界。
        XCTAssertEqual(JUnitReportExporter.xmlEscape("a&b<c>d\"e'f"), "a&amp;b&lt;c&gt;d&quot;e&apos;f")
        XCTAssertEqual(JUnitReportExporter.xmlEscape("line1\nline2\tend"), "line1\nline2\tend", "合法空白保留")
        XCTAssertEqual(JUnitReportExporter.xmlEscape("\u{0}\u{1F}"), "\u{FFFD}\u{FFFD}")
    }

    func testJUnitEmptyReport() {
        let report = RunnerReport(
            startedAt: Date(timeIntervalSince1970: 0),
            finishedAt: Date(timeIntervalSince1970: 0),
            cancelled: false,
            configuration: RunnerConfiguration(),
            items: []
        )
        let xml = JUnitReportExporter.export(report)
        XCTAssertTrue(xml.contains("tests=\"0\" failures=\"0\" errors=\"0\" skipped=\"0\" time=\"0.000\""))
        XCTAssertTrue(XMLParser(data: Data(xml.utf8)).parse())
    }

    // MARK: - JSON

    func testJSONExportImportRoundTrip() throws {
        let report = mixedReport()
        let data = try RunnerJSONExporter.export(report)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(json.contains("\"schemaVersion\""), "导出带 schemaVersion")
        XCTAssertTrue(json.contains("\"statusDistribution\""))
        XCTAssertTrue(json.contains("\"200\" : 2"), "状态码分布按对象键值导出：\(json)")

        let imported = try RunnerJSONExporter.importReport(data)
        XCTAssertEqual(imported.schemaVersion, RunnerReport.currentSchemaVersion)
        XCTAssertEqual(imported.cancelled, report.cancelled)
        XCTAssertEqual(imported.configuration, report.configuration)
        XCTAssertEqual(imported.items, report.items)
        XCTAssertEqual(imported.stats, report.stats)
        XCTAssertEqual(imported.startedAt.timeIntervalSince1970, report.startedAt.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(imported.finishedAt.timeIntervalSince1970, report.finishedAt.timeIntervalSince1970, accuracy: 0.001)

        // 再导出字节完全一致（键排序、日期格式稳定）。
        let reExported = try RunnerJSONExporter.exportString(imported)
        XCTAssertEqual(reExported, json)
    }

    func testJSONRoundTripPreservesErrorCategoriesAndUnknownAssertionKinds() throws {
        let items = [
            makeItem(
                index: 0,
                name: "weird",
                status: .failed,
                statusCode: 200,
                durationMs: 12.5,
                errorCategory: .preparation,
                errorMessage: "请求准备失败",
                assertions: [
                    AssertionOutcome(name: "custom", kind: .unknown("myCustomCheck"), passed: false, message: "不认识", actual: nil, expected: nil, path: nil)
                ]
            )
        ]
        let report = RunnerReport(
            startedAt: Date(timeIntervalSince1970: 1_700_000_000.123),
            finishedAt: Date(timeIntervalSince1970: 1_700_000_000.456),
            cancelled: true,
            configuration: RunnerConfiguration(concurrency: 2, perRequestTimeout: 5, stopOnFirstFailure: true, overrides: ["a": "b"]),
            items: items
        )
        let data = try RunnerJSONExporter.export(report)
        let imported = try RunnerJSONExporter.importReport(data)
        XCTAssertEqual(imported.items, items)
        XCTAssertTrue(imported.cancelled)
        XCTAssertEqual(imported.configuration, report.configuration)
        XCTAssertEqual(imported.stats.errorCount(for: .preparation), 1)
        XCTAssertEqual(imported.items[0].assertions[0].kind, .unknown("myCustomCheck"))
        XCTAssertFalse(imported.items[0].success)
    }

    func testReportTolerantDecodeDerivesStatsAndDefaults() throws {
        let minimal = Data("{\"schemaVersion\": 1, \"items\": []}".utf8)
        let report = try RunnerJSONExporter.importReport(minimal)
        XCTAssertEqual(report.schemaVersion, 1)
        XCTAssertEqual(report.startedAt.timeIntervalSince1970, 0)
        XCTAssertEqual(report.finishedAt.timeIntervalSince1970, 0)
        XCTAssertFalse(report.cancelled)
        XCTAssertEqual(report.configuration, RunnerConfiguration())
        XCTAssertTrue(report.items.isEmpty)
        XCTAssertEqual(report.stats.total, 0)
        XCTAssertNil(report.stats.averageDurationMs)
    }

    func testReportDurationAndContextMutations() {
        let mutation = ScriptVariableMutation.set(key: "token", value: "abc")
        let items = [
            RunnerItemResult(
                index: 0,
                iterationIndex: 0,
                requestID: UUID(),
                requestName: "a",
                method: .get,
                url: "http://x",
                status: .passed,
                contextMutations: [mutation]
            )
        ]
        let report = RunnerReport(
            startedAt: Date(timeIntervalSince1970: 10),
            finishedAt: Date(timeIntervalSince1970: 12.25),
            cancelled: false,
            configuration: RunnerConfiguration(),
            items: items
        )
        XCTAssertEqual(report.durationMs, 2250, accuracy: 0.001)
        XCTAssertEqual(report.contextMutations, [mutation])
        XCTAssertEqual(report.stats.passed, 1, "initializer 自动算统计")
    }
}
