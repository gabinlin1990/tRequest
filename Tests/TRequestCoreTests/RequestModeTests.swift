import XCTest
@testable import TRequestCore

/// `APIRequest.requestMode`（Codable 容错 + 旧 JSON 字节不变）。
final class RequestModeTests: XCTestCase {

    func testDefaultRequestModeIsHTTP() {
        let request = APIRequest(name: "r", method: .get, url: "https://example.com")
        XCTAssertEqual(request.requestMode, .http)
        XCTAssertEqual(RequestMode(looseValue: nil), .http)
        XCTAssertEqual(RequestMode(looseValue: "unknown-mode"), .http)
        XCTAssertEqual(RequestMode(looseValue: "sse"), .sse)
    }

    func testHTTPModeEncodingOmitsRequestModeKey() throws {
        let request = APIRequest(name: "r", method: .get, url: "https://example.com")
        let data = try JSONCoding.encode(request)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("requestMode"), "默认 .http 不写 requestMode 键（旧 JSON 字节不变）：\(text)")
    }

    func testSSEModeRoundtrip() throws {
        let request = APIRequest(
            name: "事件流",
            method: .get,
            url: "https://example.com/events",
            headers: [KeyValueItem(key: "Accept", value: "text/event-stream")],
            requestMode: .sse
        )
        let data = try JSONCoding.encode(request)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"requestMode\""), text)
        XCTAssertTrue(text.contains("\"sse\""), text)
        let decoded = try JSONCoding.decode(APIRequest.self, from: data)
        XCTAssertEqual(decoded.requestMode, .sse)
        XCTAssertEqual(decoded, request)
    }

    func testOldJSONWithoutRequestModeDecodesAsHTTPAndReencodesWithoutKey() throws {
        let oldJSON = """
        {
          "id" : "\(UUID().uuidString)",
          "name" : "旧请求",
          "method" : "GET",
          "url" : "https://example.com/old",
          "queryItems" : [],
          "headers" : [],
          "body" : { "type" : "none" },
          "auth" : { "type" : "none" }
        }
        """
        let decoded = try JSONCoding.decode(APIRequest.self, from: Data(oldJSON.utf8))
        XCTAssertEqual(decoded.requestMode, .http)
        XCTAssertEqual(decoded.name, "旧请求")

        let reencoded = String(decoding: try JSONCoding.encode(decoded), as: UTF8.self)
        XCTAssertFalse(reencoded.contains("requestMode"), "缺字段的旧请求重新编码也不多出 requestMode")
    }

    func testUnknownOrMalformedRequestModeFallsBackToHTTP() throws {
        let unknown = """
        { "name": "未知模式", "method": "GET", "url": "https://example.com", "requestMode": "websocket" }
        """
        XCTAssertEqual(try JSONCoding.decode(APIRequest.self, from: Data(unknown.utf8)).requestMode, .http)

        let wrongType = """
        { "name": "类型不对", "method": "GET", "url": "https://example.com", "requestMode": 123 }
        """
        XCTAssertEqual(try JSONCoding.decode(APIRequest.self, from: Data(wrongType.utf8)).requestMode, .http)

        let nullValue = """
        { "name": "null", "method": "GET", "url": "https://example.com", "requestMode": null }
        """
        XCTAssertEqual(try JSONCoding.decode(APIRequest.self, from: Data(nullValue.utf8)).requestMode, .http)

        let objectValue = """
        { "name": "对象", "method": "GET", "url": "https://example.com", "requestMode": {"kind": "sse"} }
        """
        XCTAssertEqual(try JSONCoding.decode(APIRequest.self, from: Data(objectValue.utf8)).requestMode, .http)
    }

    func testRequestModeIsIgnoredByEqualityWhenSame() throws {
        var a = APIRequest(name: "x", method: .get, url: "https://example.com")
        let b = a
        XCTAssertEqual(a, b)
        a.requestMode = .sse
        XCTAssertNotEqual(a, b, "requestMode 参与相等性（保存 / 草稿比较要能看出模式变化）")
    }
}
