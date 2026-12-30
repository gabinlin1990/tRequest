import XCTest
@testable import TRequestCore

/// 多级变量 / secret 变量 / 集合与分组级 headers·auth 的模型层 Codable 容错与向后兼容：
/// - 旧 JSON（没有新字段）解码出默认值；
/// - 新字段为 nil / 空 / false 时编码**不写键**（旧项目 JSON 字节不变）；
/// - 坏类型回退不崩；`schemaVersion` 不变。
final class VariablesInheritanceModelTests: XCTestCase {

    private func jsonString<T: Encodable>(_ value: T) throws -> String {
        let data = try JSONCoding.encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - KeyValueItem.isSecret

    func testKeyValueItemLegacyJSONDecodesWithSecretFalse() throws {
        let json = #"{"id":"11111111-1111-1111-1111-111111111111","key":"host","value":"https://x","enabled":true}"#
        let item = try JSONCoding.decode(KeyValueItem.self, from: Data(json.utf8))
        XCTAssertEqual(item.key, "host")
        XCTAssertEqual(item.value, "https://x")
        XCTAssertTrue(item.enabled)
        XCTAssertFalse(item.isSecret, "缺 isSecret 字段回退 false")
    }

    func testKeyValueItemDefaultInitIsNotSecret() {
        let item = KeyValueItem(key: "k", value: "v")
        XCTAssertFalse(item.isSecret)
        XCTAssertEqual(KeyValueItem(key: "k", value: "v", enabled: false).isSecret, false)
        XCTAssertTrue(KeyValueItem(key: "k", value: "v", isSecret: true).isSecret)
    }

    func testKeyValueItemIsSecretFalseDoesNotEncodeKey() throws {
        let item = KeyValueItem(key: "k", value: "v")
        let json = try jsonString(item)
        XCTAssertFalse(json.contains("isSecret"), "isSecret=false 不写键，旧 JSON 字节保持原样：\(json)")
        XCTAssertTrue(json.contains("\"key\""))
        XCTAssertTrue(json.contains("\"value\""))
        XCTAssertTrue(json.contains("\"enabled\""))
    }

    func testKeyValueItemIsSecretTrueRoundtripWritesKey() throws {
        let item = KeyValueItem(key: "token", value: "", isSecret: true)
        let json = try jsonString(item)
        XCTAssertTrue(json.contains("\"isSecret\" : true"), json)
        let decoded = try JSONCoding.decode(KeyValueItem.self, from: Data(json.utf8))
        XCTAssertEqual(decoded, item)
        XCTAssertTrue(decoded.isSecret)
    }

    func testKeyValueItemBadIsSecretTypeFallsBackFalse() throws {
        let json = #"{"key":"k","value":"v","isSecret":"yes"}"#
        let item = try JSONCoding.decode(KeyValueItem.self, from: Data(json.utf8))
        XCTAssertFalse(item.isSecret, "坏类型回退 false，不崩")
        let numeric = try JSONCoding.decode(KeyValueItem.self, from: Data(#"{"key":"k","isSecret":1}"#.utf8))
        XCTAssertFalse(numeric.isSecret)
    }

    // MARK: - CollectionGroup 的 variables / headers / auth

    func testLegacyCollectionJSONDecodesNewFieldsAsNil() throws {
        let json = """
        {
          "schemaVersion": 1,
          "id": "22222222-2222-2222-2222-222222222222",
          "name": "老集合",
          "items": [
            { "type": "request", "request": { "id": "33333333-3333-3333-3333-333333333333", "name": "R", "url": "https://a" } }
          ]
        }
        """
        let collection = try JSONCoding.decode(CollectionGroup.self, from: Data(json.utf8))
        XCTAssertEqual(collection.name, "老集合")
        XCTAssertNil(collection.variables, "旧集合没有 variables")
        XCTAssertNil(collection.headers, "旧集合没有 headers")
        XCTAssertNil(collection.auth, "旧集合没有 auth")
        XCTAssertEqual(collection.schemaVersion, 1)
        XCTAssertEqual(collection.items.count, 1)
    }

    func testCollectionWithNilNewFieldsEncodesNoNewKeys() throws {
        let collection = CollectionGroup(name: "C", items: [])
        let json = try jsonString(collection)
        for key in ["variables", "headers", "auth"] {
            XCTAssertFalse(json.contains("\"\(key)\""), "nil 字段不写键（不能出现 \(key)）：\(json)")
        }
        XCTAssertTrue(json.contains("\"schemaVersion\" : 1"), "schemaVersion 不变")
    }

    func testCollectionNewFieldsRoundtrip() throws {
        let group = CollectionGroup(
            name: "用户",
            items: [],
            variables: [KeyValueItem(key: "groupVar", value: "g")],
            headers: [KeyValueItem(key: "X-Group", value: "1")],
            auth: .credentialRef("cred-group")
        )
        let collection = CollectionGroup(
            name: "主集合",
            items: [.group(group)],
            variables: [KeyValueItem(key: "base", value: "https://api"), KeyValueItem(key: "secret", value: "", isSecret: true)],
            headers: [KeyValueItem(key: "X-Col", value: "c")],
            auth: .credentialRef("cred-col")
        )
        let data = try JSONCoding.encode(collection)
        let decoded = try JSONCoding.decode(CollectionGroup.self, from: data)
        XCTAssertEqual(decoded, collection)
        XCTAssertEqual(decoded.variables?.map(\.key), ["base", "secret"])
        XCTAssertEqual(decoded.variables?.last?.isSecret, true)
        XCTAssertEqual(decoded.headers?.first?.value, "c")
        XCTAssertEqual(decoded.auth, .credentialRef("cred-col"))
        let nested = try XCTUnwrap(decoded.items.first?.group)
        XCTAssertEqual(nested.variables?.first?.value, "g")
        XCTAssertEqual(nested.headers?.first?.key, "X-Group")
        XCTAssertEqual(nested.auth, .credentialRef("cred-group"))
        XCTAssertEqual(decoded.schemaVersion, 1)
    }

    func testCollectionEmptyVariablesAndNoneAuthNormalizeToNil() throws {
        let collection = CollectionGroup(name: "C", items: [], variables: [], headers: [], auth: APIAuthRef.none)
        XCTAssertNil(collection.variables)
        XCTAssertNil(collection.headers)
        XCTAssertNil(collection.auth)
        let json = try jsonString(collection)
        XCTAssertFalse(json.contains("\"variables\""))
        XCTAssertFalse(json.contains("\"headers\""))
        XCTAssertFalse(json.contains("\"auth\""))

        // 解码时 [] / {"type":"none"} 同样归一成 nil
        let decoded = try JSONCoding.decode(CollectionGroup.self, from: Data("""
        {"name":"C","variables":[],"headers":[],"auth":{"type":"none"}}
        """.utf8))
        XCTAssertNil(decoded.variables)
        XCTAssertNil(decoded.headers)
        XCTAssertNil(decoded.auth)
    }

    func testCollectionBadTypesFallBackToNilWithoutBreakingItems() throws {
        let json = """
        {
          "name": "坏字段集合",
          "variables": 5,
          "headers": { "X": 1 },
          "auth": 42,
          "items": [
            { "type": "request", "request": { "name": "R", "url": "https://a" } }
          ]
        }
        """
        let collection = try JSONCoding.decode(CollectionGroup.self, from: Data(json.utf8))
        XCTAssertNil(collection.variables)
        XCTAssertNil(collection.headers)
        XCTAssertNil(collection.auth)
        XCTAssertEqual(collection.items.count, 1, "坏的新字段不影响树加载")
        XCTAssertEqual(collection.items.first?.request?.name, "R")
    }

    func testCollectionNewFieldsDecodeTolerantlyPerItem() throws {
        // 新字段里个别条目缺字段 / 未知字段 / 未知 auth 类型：容忍
        let json = """
        {
          "name": "C",
          "variables": [ { "key": "a" }, { "key": "b", "value": "2", "future": true } ],
          "headers": [ { "key": "X-Test", "value": "v", "enabled": false } ],
          "auth": { "type": "credentialRef", "id": "cred-9" }
        }
        """
        let collection = try JSONCoding.decode(CollectionGroup.self, from: Data(json.utf8))
        XCTAssertEqual(collection.variables?.map(\.key), ["a", "b"])
        XCTAssertEqual(collection.variables?.map(\.value), ["", "2"])
        XCTAssertEqual(collection.headers?.first?.enabled, false)
        XCTAssertEqual(collection.auth, .credentialRef("cred-9"))
    }

    // MARK: - APIRequest.variables

    func testLegacyRequestJSONDecodesVariablesAsNil() throws {
        let json = #"{"name":"R","method":"GET","url":"https://a","headers":[]}"#
        let request = try JSONCoding.decode(APIRequest.self, from: Data(json.utf8))
        XCTAssertNil(request.variables)
        let encoded = try jsonString(request)
        XCTAssertFalse(encoded.contains("\"variables\""), "旧请求编码不写 variables：\(encoded)")
    }

    func testRequestVariablesRoundtrip() throws {
        let request = APIRequest(
            name: "R",
            url: "https://{{host}}/{{token}}",
            variables: [
                KeyValueItem(key: "host", value: "api.test"),
                KeyValueItem(key: "token", value: "top-secret", isSecret: true)
            ]
        )
        let data = try JSONCoding.encode(request)
        let decoded = try JSONCoding.decode(APIRequest.self, from: data)
        XCTAssertEqual(decoded, request)
        XCTAssertEqual(decoded.variables?.count, 2)
        XCTAssertEqual(decoded.variables?.last?.isSecret, true)
    }

    func testRequestNilOrEmptyVariablesEncodeNoKey() throws {
        let nilRequest = APIRequest(name: "R", url: "https://a")
        XCTAssertFalse(try jsonString(nilRequest).contains("\"variables\""))

        let emptyRequest = APIRequest(name: "R", url: "https://a", variables: [])
        XCTAssertNil(emptyRequest.variables, "空数组归一成 nil")
        XCTAssertFalse(try jsonString(emptyRequest).contains("\"variables\""))
    }

    func testRequestBadVariablesTypeFallsBackNil() throws {
        let request = try JSONCoding.decode(APIRequest.self, from: Data(#"{"name":"R","url":"https://a","variables":"nope"}"#.utf8))
        XCTAssertNil(request.variables)
        let badItems = try JSONCoding.decode(APIRequest.self, from: Data(#"{"name":"R","variables":[42]}"#.utf8))
        XCTAssertNil(badItems.variables, "坏条目整体回退 nil，不崩")
        XCTAssertEqual(badItems.name, "R")
    }

    func testRequestVariablesDecodedTolerantlyAndEmptyNormalized() throws {
        let empty = try JSONCoding.decode(APIRequest.self, from: Data(#"{"name":"R","variables":[]}"#.utf8))
        XCTAssertNil(empty.variables)

        let tolerant = try JSONCoding.decode(APIRequest.self, from: Data(#"{"name":"R","variables":[{"key":"a","value":"1"},{"key":"b"}]}"#.utf8))
        XCTAssertEqual(tolerant.variables?.map(\.key), ["a", "b"])
        XCTAssertEqual(tolerant.variables?.map(\.value), ["1", ""])
        XCTAssertEqual(tolerant.variables?.map(\.isSecret), [false, false])
    }

    func testCollectionAndRequestWithNewFieldsStillHashableAndIdentifiable() throws {
        let a = CollectionGroup(name: "C", variables: [KeyValueItem(key: "k", value: "v")])
        let b = CollectionGroup(id: a.id, name: "C", variables: [KeyValueItem(key: "k", value: "v")])
        // KeyValueItem 的 id 不同 → 不相等；同类值可哈希放进 Set / 字典。
        XCTAssertNotEqual(a, b)
        var set: Set<CollectionGroup> = []
        set.insert(a)
        set.insert(a)
        XCTAssertEqual(set.count, 1)
        let dict: [APIRequest: Int] = [APIRequest(name: "R", variables: [KeyValueItem(key: "x", value: "1")]): 1]
        XCTAssertEqual(dict.count, 1)
    }
}
