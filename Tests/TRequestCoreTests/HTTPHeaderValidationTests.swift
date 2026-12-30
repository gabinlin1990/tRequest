import XCTest
@testable import TRequestCore

/// 安全审计 M1（请求头校验）与 L2（URL 协议白名单）的纯逻辑测试。
final class HTTPHeaderValidationTests: XCTestCase {

    // MARK: - 请求头名

    func testValidHeaderNames() {
        for name in ["Authorization", "X-Api-Key", "Content-Type", "x_custom", "A!#$%&'*+-.^_`|~", "a1"] {
            XCTAssertTrue(HTTPHeaderValidation.isValidName(name), "应合法：\(name)")
        }
    }

    func testInvalidHeaderNames() {
        let invalid: [String] = [
            "",
            "X Trace",          // 空格
            "X:Trace",          // 冒号
            "X-A\r\nX-B",       // CRLF 折叠出的第二个头
            "X-A\n",            // 尾部 LF
            "X-A\r",            // 尾部 CR
            "X-A\u{0}B",        // NUL
            "X-A\tB",           // 制表符不是 tchar
            "X-中文"            // 非 ASCII
        ]
        for name in invalid {
            XCTAssertFalse(HTTPHeaderValidation.isValidName(name), "应非法：\(name.debugDescription)")
        }
    }

    // MARK: - 请求头值

    func testValidHeaderValues() {
        for value in ["", "Bearer abc.def", "值里可以有中文", "tab\there", "a b c"] {
            XCTAssertTrue(HTTPHeaderValidation.isValidValue(value), "应合法：\(value.debugDescription)")
        }
    }

    func testInvalidHeaderValues() {
        let invalid: [String] = [
            "a\r\nb",
            "a\nb",
            "a\rb",
            "a\u{0}b",
            "a\u{1}b",
            "a\u{1F}b",
            "a\u{7F}b"
        ]
        for value in invalid {
            XCTAssertFalse(HTTPHeaderValidation.isValidValue(value), "应非法：\(value.debugDescription)")
        }
    }

    // MARK: - issue 文案

    func testIssueMessages() {
        XCTAssertEqual(HTTPHeaderValidation.issue(name: "", value: "x"), "请求头名称不能为空")
        XCTAssertEqual(HTTPHeaderValidation.issue(name: "X-A\r\nX-B", value: "x"), "请求头名称不能包含换行或控制字符")
        XCTAssertTrue(HTTPHeaderValidation.issue(name: "X Trace", value: "x")?.contains("非法字符") ?? false)
        XCTAssertTrue(HTTPHeaderValidation.issue(name: "X Trace", value: "x")?.contains("X Trace") ?? false)
        XCTAssertEqual(HTTPHeaderValidation.issue(name: "X-A", value: "a\r\nb"), "请求头值不能包含换行或控制字符")
        XCTAssertEqual(HTTPHeaderValidation.issue(name: "X-A", value: "a\u{1}b"), "请求头值包含非法控制字符")
        XCTAssertNil(HTTPHeaderValidation.issue(name: "X-A", value: "ok"))
        XCTAssertNil(HTTPHeaderValidation.issue(name: "X-A", value: ""))
    }

    // MARK: - safeDisplay

    func testSafeDisplayEscapesControlCharacters() {
        XCTAssertEqual(HTTPHeaderValidation.safeDisplay("a\r\nb"), "a\\r\\nb")
        XCTAssertEqual(HTTPHeaderValidation.safeDisplay("a\u{0}b"), "a\\x00b")
        XCTAssertEqual(HTTPHeaderValidation.safeDisplay("X-Trace"), "X-Trace")
        let long = HTTPHeaderValidation.safeDisplay(String(repeating: "a", count: 200), limit: 10)
        XCTAssertTrue(long.count <= 12, long)
        XCTAssertTrue(long.hasSuffix("…"), long)
    }

    // MARK: - L2 URL 协议白名单

    func testURLSchemeWhitelist() {
        XCTAssertTrue(HTTPURLPolicy.isAllowedScheme("http"))
        XCTAssertTrue(HTTPURLPolicy.isAllowedScheme("https"))
        XCTAssertTrue(HTTPURLPolicy.isAllowedScheme("HTTPS"), "大小写不敏感")
        for scheme in ["file", "ftp", "gopher", "data", "ws", "wss", "javascript", ""] {
            XCTAssertFalse(HTTPURLPolicy.isAllowedScheme(scheme), "不应允许：\(scheme)")
        }
        XCTAssertFalse(HTTPURLPolicy.isAllowedScheme(nil))
        XCTAssertTrue(HTTPURLPolicy.isAllowed(URL(string: "https://api.test/x")))
        XCTAssertFalse(HTTPURLPolicy.isAllowed(URL(string: "file:///etc/passwd")))
        XCTAssertFalse(HTTPURLPolicy.isAllowed(nil))
        XCTAssertEqual(HTTPURLPolicy.allowedSchemesText, "http / https")
    }
}
