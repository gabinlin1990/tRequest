import XCTest
@testable import TRequestCore

final class ModelsTests: XCTestCase {

    // MARK: - 往返

    func testProjectMetaRoundtrip() throws {
        let meta = ProjectMeta(schemaVersion: 1, id: UUID(), name: "演示项目")
        let data = try JSONCoding.encode(meta)
        let decoded = try JSONCoding.decode(ProjectMeta.self, from: data)
        XCTAssertEqual(decoded, meta)
    }

    func testAPIRequestRoundtripWithEveryBodyKind() throws {
        let bodies: [RequestBody] = [
            .none,
            .raw(text: "{\"a\":1}", contentType: "application/json"),
            .rawXML("<a/>"),
            .rawText("hello"),
            .formUrlEncoded([KeyValueItem(key: "a", value: "1"), KeyValueItem(key: "b", value: "两", enabled: false)]),
            .multipart([
                .text(name: "field", value: "value"),
                .file(name: "upload", path: "/tmp/x.txt", contentType: "text/plain"),
                .file(name: "upload2", path: "/tmp/y.bin", contentType: nil)
            ]),
            .binary(data: Data([0x00, 0xFF, 0x10]))
        ]

        for body in bodies {
            let request = APIRequest(
                name: "请求",
                method: .post,
                url: "https://example.com/api",
                queryItems: [KeyValueItem(key: "q", value: "1")],
                headers: [KeyValueItem(key: "X-Test", value: "yes")],
                body: body,
                auth: .credentialRef("cred-1")
            )
            let data = try JSONCoding.encode(request)
            let decoded = try JSONCoding.decode(APIRequest.self, from: data)
            XCTAssertEqual(decoded, request, "请求体往返失败：\(body.kindName)")
        }
    }

    func testCollectionTreeRoundtrip() throws {
        let leaf = APIRequest(name: "GET 用户", method: .get, url: "https://example.com/users")
        let nested = CollectionGroup(
            name: "用户",
            items: [.request(leaf)]
        )
        let collection = CollectionGroup(name: "主集合", items: [.request(leaf), .group(nested)])

        let data = try JSONCoding.encode(collection)
        let decoded = try JSONCoding.decode(CollectionGroup.self, from: data)
        XCTAssertEqual(decoded, collection)
        XCTAssertEqual(decoded.flattenedRequests().map { $0.request.id }, [leaf.id, leaf.id])
        XCTAssertEqual(decoded.flattenedRequests().last?.path, ["用户"])
    }

    func testEnvironmentRoundtrip() throws {
        let environment = APIEnvironment(
            name: "测试环境",
            variables: [
                KeyValueItem(key: "baseUrl", value: "https://staging.example.com"),
                KeyValueItem(key: "token", value: "{{cred:staging-token}}"),
                KeyValueItem(key: "off", value: "x", enabled: false)
            ]
        )
        let data = try JSONCoding.encode(environment)
        let decoded = try JSONCoding.decode(APIEnvironment.self, from: data)
        XCTAssertEqual(decoded, environment)
        XCTAssertEqual(decoded.variableContext, ["baseUrl": "https://staging.example.com", "token": "{{cred:staging-token}}"])
    }

    func testCredentialRefRoundtripAndNoPlaintextFields() throws {
        let ref = CredentialRef(
            id: "cred-1",
            name: "内网 SSO",
            kind: .customHTTP,
            headerName: "Authorization",
            queryParamName: nil,
            endpoint: "http://127.0.0.1:8080/token",
            jsonPath: "$.token",
            expiryJSONPath: "$.expiresAt",
            note: "本地提供者"
        )
        let data = try JSONCoding.encode(CredentialRefsFile(refs: [ref]))
        let decoded = try JSONCoding.decode(CredentialRefsFile.self, from: data)
        XCTAssertEqual(decoded.refs, [ref])

        let json = String(data: data, encoding: .utf8) ?? ""
        XCTAssertFalse(json.lowercased().contains("password"), "凭证引用文件不应包含 password 字段")
        XCTAssertFalse(json.lowercased().contains("secret"), "凭证引用文件不应包含 secret 字段")
    }

    // MARK: - 容忍解码

    func testHTTPMethodUnknownFallsBackToGET() throws {
        let data = Data("\"BREW\"".utf8)
        let decoded = try JSONCoding.decode(HTTPMethod.self, from: data)
        XCTAssertEqual(decoded, .get)

        let lower = try JSONCoding.decode(HTTPMethod.self, from: Data("\" post \"".utf8))
        XCTAssertEqual(lower, .post)
    }

    func testRequestTolerantDecodeWithMissingAndUnknownFields() throws {
        let json = """
        {
          "name": "只有名字",
          "method": "PURGE",
          "url": "https://example.com",
          "unknownField": { "nested": [1, 2, 3] },
          "headers": [{ "key": "X-A" }]
        }
        """
        let request = try JSONCoding.decode(APIRequest.self, from: Data(json.utf8))
        XCTAssertEqual(request.name, "只有名字")
        XCTAssertEqual(request.method, .get, "未知方法回退 GET")
        XCTAssertEqual(request.url, "https://example.com")
        XCTAssertTrue(request.queryItems.isEmpty)
        XCTAssertEqual(request.headers.count, 1)
        XCTAssertEqual(request.headers.first?.key, "X-A")
        XCTAssertEqual(request.headers.first?.value, "")
        XCTAssertEqual(request.headers.first?.enabled, true)
        XCTAssertEqual(request.body, .none)
        XCTAssertEqual(request.auth, .none)
    }

    func testEmptyObjectDecodesToDefaults() throws {
        let request = try JSONCoding.decode(APIRequest.self, from: Data("{}".utf8))
        XCTAssertEqual(request.method, .get)
        XCTAssertEqual(request.url, "")
        XCTAssertEqual(request.body, .none)
        XCTAssertEqual(request.auth, .none)
        XCTAssertFalse(request.id.uuidString.isEmpty)

        let at = try JSONCoding.decode(APIAuthRef.self, from: Data("{\"type\":\"whatever\"}".utf8))
        XCTAssertEqual(at, .none)

        let stringAuth = try JSONCoding.decode(APIAuthRef.self, from: Data("\"cred-9\"".utf8))
        XCTAssertEqual(stringAuth, .credentialRef("cred-9"))
    }

    func testBodyTolerantDecodeAliases() throws {
        let rawJson = try JSONCoding.decode(RequestBody.self, from: Data("{\"type\":\"rawJson\",\"text\":\"{}\"}".utf8))
        XCTAssertEqual(rawJson, .raw(text: "{}", contentType: "application/json"))

        let rawXML = try JSONCoding.decode(RequestBody.self, from: Data("{\"type\":\"rawXml\",\"text\":\"<a/>\"}".utf8))
        XCTAssertEqual(rawXML, .raw(text: "<a/>", contentType: "application/xml"))

        let unknown = try JSONCoding.decode(RequestBody.self, from: Data("{\"type\":\"graphql\"}".utf8))
        XCTAssertEqual(unknown, .none)

        let missingType = try JSONCoding.decode(RequestBody.self, from: Data("{}".utf8))
        XCTAssertEqual(missingType, .none)
    }

    func testCollectionItemTolerantDecodeWithoutType() throws {
        let json = """
        {
          "name": "无 type 的集合",
          "items": [
            { "type": "request", "request": { "name": "R1", "url": "https://a" } },
            { "name": "R2", "method": "POST", "url": "https://b" },
            { "type": "group", "group": { "name": "G", "items": [] } },
            { "nonsense": true }
          ]
        }
        """
        let collection = try JSONCoding.decode(CollectionGroup.self, from: Data(json.utf8))
        XCTAssertEqual(collection.name, "无 type 的集合")
        XCTAssertEqual(collection.schemaVersion, 1)
        XCTAssertEqual(collection.items.count, 4)
        XCTAssertEqual(collection.items[0].request?.name, "R1")
        XCTAssertEqual(collection.items[1].request?.name, "R2")
        XCTAssertEqual(collection.items[1].request?.method, .post)
        XCTAssertEqual(collection.items[2].group?.name, "G")
        XCTAssertNotNil(collection.items[3].request, "坏条目兜底成空请求，不整棵树失败")
    }

    func testUpdateRequestMutatesNestedTree() {
        let request = APIRequest(name: "原名字", method: .get, url: "https://a")
        let nested = CollectionGroup(name: "G", items: [.request(request)])
        var collection = CollectionGroup(name: "C", items: [.group(nested)])

        var edited = request
        edited.name = "新名字"
        edited.method = .put
        XCTAssertTrue(collection.updateRequest(edited))
        XCTAssertEqual(collection.flattenedRequests().first?.request.name, "新名字")
        XCTAssertEqual(collection.flattenedRequests().first?.request.method, .put)

        let stranger = APIRequest(name: "不在树里")
        XCTAssertFalse(collection.updateRequest(stranger))
    }

    func testHTTPMethodCapabilities() {
        XCTAssertEqual(HTTPMethod.allCases.count, 7)
        XCTAssertEqual(HTTPMethod.get.displayName, "GET")
        XCTAssertFalse(HTTPMethod.get.allowsBody)
        XCTAssertTrue(HTTPMethod.post.allowsBody)
    }
}
