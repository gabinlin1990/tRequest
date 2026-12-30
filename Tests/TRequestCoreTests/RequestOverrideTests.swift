import XCTest
@testable import TRequestCore

/// 请求级覆盖：`APIRequest.timeoutOverride` / `redirectPolicyOverride` 的 Codable 容错与生效规则。
final class RequestOverrideTests: XCTestCase {

    func testDefaultsAreNilAndNotEncoded() throws {
        let request = APIRequest(name: "r", method: .get, url: "https://example.test/x")
        XCTAssertNil(request.timeoutOverride)
        XCTAssertNil(request.redirectPolicyOverride)
        let data = try JSONEncoder().encode(request)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(json.contains("timeoutOverride"), "nil 时不写键（旧 JSON 不变）")
        XCTAssertFalse(json.contains("redirectPolicyOverride"), "nil 时不写键（旧 JSON 不变）")
    }

    func testRoundTripPreservesOverrides() throws {
        let request = APIRequest(
            name: "r",
            method: .post,
            url: "https://example.test/x",
            timeoutOverride: 2.5,
            redirectPolicyOverride: RedirectPolicyOverride.none
        )
        let data = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(APIRequest.self, from: data)
        XCTAssertEqual(decoded.timeoutOverride, 2.5)
        XCTAssertEqual(decoded.redirectPolicyOverride, RedirectPolicyOverride.none)
    }

    func testDecodeIgnoresInvalidTimeoutOverrides() throws {
        for bad in ["0", "-3", "\"fast\"", "null", "true"] {
            let json = "{\"url\":\"https://e.test\",\"timeoutOverride\":\(bad)}"
            let decoded = try JSONDecoder().decode(APIRequest.self, from: Data(json.utf8))
            XCTAssertNil(decoded.timeoutOverride, "非法超时 \(bad) 应被忽略")
        }
        let ok = try JSONDecoder().decode(APIRequest.self, from: Data("{\"timeoutOverride\":7}".utf8))
        XCTAssertEqual(ok.timeoutOverride, 7)
    }

    func testDecodeIgnoresUnknownRedirectOverride() throws {
        let decoded = try JSONDecoder().decode(APIRequest.self, from: Data("{\"redirectPolicyOverride\":\"always\"}".utf8))
        XCTAssertNil(decoded.redirectPolicyOverride, "未知值忽略（回退默认跟随）")
        let follow = try JSONDecoder().decode(APIRequest.self, from: Data("{\"redirectPolicyOverride\":\"follow\"}".utf8))
        XCTAssertEqual(follow.redirectPolicyOverride, RedirectPolicyOverride.follow)
    }

    func testEffectiveTimeoutUsesValidOverrideOnly() {
        let request = APIRequest(timeoutOverride: 1.5)
        XCTAssertEqual(request.effectiveTimeout(default: 60), 1.5)
        XCTAssertEqual(APIRequest(timeoutOverride: 0).effectiveTimeout(default: 60), 60)
        XCTAssertEqual(APIRequest(timeoutOverride: -1).effectiveTimeout(default: 60), 60)
        XCTAssertEqual(APIRequest(timeoutOverride: .nan).effectiveTimeout(default: 60), 60)
        XCTAssertEqual(APIRequest(timeoutOverride: .infinity).effectiveTimeout(default: 60), 60)
        XCTAssertEqual(APIRequest().effectiveTimeout(default: 60), 60)
    }

    func testEffectiveRedirectPolicyMapping() {
        XCTAssertNil(APIRequest().effectiveRedirectPolicy)
        XCTAssertEqual(APIRequest(redirectPolicyOverride: RedirectPolicyOverride.follow).effectiveRedirectPolicy, HTTPRedirectPolicy.follow)
        XCTAssertEqual(APIRequest(redirectPolicyOverride: RedirectPolicyOverride.none).effectiveRedirectPolicy, HTTPRedirectPolicy.none)
    }

    func testOldRequestJSONStillDecodesWithNilOverrides() throws {
        let legacy = """
        {"id":"11111111-1111-1111-1111-111111111111","name":"旧请求","method":"GET","url":"https://e.test/a",
         "queryItems":[],"headers":[],"body":{"kind":"none"},"auth":{"kind":"none"}}
        """
        let decoded = try JSONDecoder().decode(APIRequest.self, from: Data(legacy.utf8))
        XCTAssertNil(decoded.timeoutOverride)
        XCTAssertNil(decoded.redirectPolicyOverride)
        XCTAssertEqual(decoded.name, "旧请求")
    }
}
