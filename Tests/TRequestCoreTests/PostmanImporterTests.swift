import XCTest
@testable import TRequestCore

final class PostmanImporterTests: XCTestCase {

    private func parse(_ json: String) -> PostmanImportResult {
        PostmanImporter.parse(jsonData: json)
    }

    private let schema21 = "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"

    // MARK: - 最小 collection / 错误

    func testMinimalCollectionWithSingleRequest() {
        let result = parse("""
        {
          "info": {"_postman_id": "abc", "name": "Demo API", "schema": "\(schema21)"},
          "item": [
            {"name": "Get users", "request": {"method": "GET", "url": "https://api.example.com/users"}}
          ]
        }
        """)
        XCTAssertTrue(result.isSuccess)
        XCTAssertTrue(result.errors.isEmpty)
        XCTAssertEqual(result.collections.count, 1)
        let collection = result.collection
        XCTAssertEqual(collection?.name, "Demo API")
        XCTAssertEqual(collection?.id, PostmanImporter.stableUUID("postman:collection:Demo API"))
        XCTAssertEqual(result.requests.count, 1)
        XCTAssertEqual(result.requests.first?.name, "Get users")
        XCTAssertEqual(result.requests.first?.method, .get)
        XCTAssertEqual(result.requests.first?.url, "https://api.example.com/users")
        XCTAssertEqual(result.requests.first?.body, RequestBody.none)
        XCTAssertEqual(result.requests.first?.headers, [])
        XCTAssertEqual(result.requests.first?.queryItems, [])
        XCTAssertEqual(collection?.items, [.request(result.requests[0])])
        XCTAssertTrue(result.warnings.isEmpty, "最小 collection 不该有 warning：\(result.warnings)")
        XCTAssertTrue(result.environments.isEmpty)
    }

    func testInvalidJSONReturnsErrorWithoutCrashing() {
        let result = parse("{ not json")
        XCTAssertFalse(result.isSuccess)
        XCTAssertEqual(result.errors.count, 1)
        XCTAssertTrue(result.errors[0].contains("不是合法的 JSON"))
        XCTAssertTrue(result.collections.isEmpty)
        XCTAssertTrue(result.requests.isEmpty)
        XCTAssertTrue(result.warnings.isEmpty)
    }

    func testTopLevelNonObjectIsError() {
        for text in ["[]", "\"hello\"", "42", "null"] {
            let result = parse(text)
            XCTAssertFalse(result.isSuccess, "输入 \(text) 应失败")
            XCTAssertTrue(result.errors.contains { $0.contains("顶层不是 JSON 对象") })
        }
    }

    func testObjectMissingInfoAndItemIsError() {
        let result = parse(#"{"foo": 1}"#)
        XCTAssertFalse(result.isSuccess)
        XCTAssertTrue(result.errors.contains { $0.contains("不是 Postman 集合") })
    }

    func testSchemaV1IsRejected() {
        let result = parse("""
        {
          "info": {"name": "Old", "schema": "https://schema.getpostman.com/json/collection/v1.0.0/collection.json"},
          "item": []
        }
        """)
        XCTAssertFalse(result.isSuccess)
        XCTAssertTrue(result.errors.contains { $0.contains("只支持 Postman Collection v2.1") })
    }

    func testMissingInfoUsesDefaultNameWithWarning() {
        let result = parse("""
        {"item": [{"name": "Ping", "request": {"method": "GET", "url": "https://api.example.com/ping"}}]}
        """)
        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.collection?.name, "Postman Collection")
        XCTAssertTrue(result.warnings.contains { $0.contains("缺少 info") })
        XCTAssertEqual(result.requests.count, 1)
    }

    func testMissingItemArrayStillImportsEmptyCollection() {
        let result = parse("""
        {"info": {"name": "Empty", "schema": "\(schema21)"}}
        """)
        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.collection?.items, [])
        XCTAssertTrue(result.warnings.contains { $0.contains("缺少 item") })
    }

    func testUnknownSchemaWarnsButParses() {
        let result = parse("""
        {"info": {"name": "Custom", "schema": "https://example.com/my-schema.json"}, "item": []}
        """)
        XCTAssertTrue(result.isSuccess)
        XCTAssertTrue(result.warnings.contains { $0.contains("未知的 schema") })
    }

    // MARK: - 文件夹树

    func testNestedFoldersMapToGroups() {
        let result = parse("""
        {
          "info": {"name": "Tree"},
          "item": [
            {
              "name": "Users",
              "item": [
                {
                  "name": "Admin",
                  "item": [
                    {"name": "Get admin", "request": {"method": "GET", "url": "https://api.example.com/admin"}}
                  ]
                },
                {"name": "List", "request": {"method": "GET", "url": "https://api.example.com/users"}}
              ]
            },
            {"name": "Health", "request": {"method": "GET", "url": "https://api.example.com/health"}}
          ]
        }
        """)
        XCTAssertTrue(result.isSuccess)
        let collection = result.collection
        XCTAssertEqual(collection?.items.count, 2)
        guard case .group(let users)? = collection?.items.first else {
            return XCTFail("第一个 item 应是分组")
        }
        XCTAssertEqual(users.name, "Users")
        XCTAssertEqual(users.items.count, 2)
        guard case .group(let admin)? = users.items.first else {
            return XCTFail("Users 里第一个应是 Admin 分组")
        }
        XCTAssertEqual(admin.name, "Admin")
        XCTAssertEqual(admin.items.count, 1)
        XCTAssertEqual(admin.items.first?.request?.name, "Get admin")
        XCTAssertEqual(users.items.last?.request?.name, "List")
        XCTAssertEqual(collection?.items.last?.request?.name, "Health")

        let flattened = collection?.flattenedRequests() ?? []
        XCTAssertEqual(flattened.map { $0.request.name }, ["Get admin", "List", "Health"])
        XCTAssertEqual(flattened.map { $0.path }, [["Users", "Admin"], ["Users"], []])
        XCTAssertEqual(result.requests.map { $0.name }, ["Get admin", "List", "Health"])
        XCTAssertNotEqual(users.id, admin.id)
        XCTAssertNotEqual(users.id, result.collection?.id)
    }

    func testEmptyFolderIsKept() {
        let result = parse("""
        {"info": {"name": "Folders"}, "item": [{"name": "Empty folder", "item": []}]}
        """)
        XCTAssertTrue(result.isSuccess)
        guard case .group(let folder)? = result.collection?.items.first else {
            return XCTFail("空文件夹应保留为分组")
        }
        XCTAssertEqual(folder.name, "Empty folder")
        XCTAssertTrue(folder.items.isEmpty)
        XCTAssertTrue(result.requests.isEmpty)
    }

    func testUnrecognizedItemSkippedWithWarning() {
        let result = parse("""
        {"info": {"name": "Weird"}, "item": [{"name": "No request no item"}, "junk", {"name": "Still fine", "request": {"method": "GET", "url": "https://api.example.com/ok"}}]}
        """)
        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.requests.count, 1)
        XCTAssertTrue(result.warnings.contains { $0.contains("跳过无法识别的 item") && $0.contains("No request no item") })
        XCTAssertTrue(result.warnings.contains { $0.contains("不是对象") })
    }

    func testRequestStringFormFallsBackToURL() {
        let result = parse("""
        {"info": {"name": "Str"}, "item": [{"name": "Quick", "request": "https://api.example.com/quick"}]}
        """)
        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.requests.count, 1)
        XCTAssertEqual(result.requests[0].url, "https://api.example.com/quick")
        XCTAssertEqual(result.requests[0].method, .get)
        XCTAssertTrue(result.warnings.contains { $0.contains("request 字段是字符串") })
    }

    func testMissingNamesGetDefaultsWithWarning() {
        let result = parse("""
        {"info": {"name": "Noname"}, "item": [{"request": {"method": "GET", "url": "https://api.example.com/a"}}, {"item": []}]}
        """)
        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.requests.first?.name, "未命名请求")
        XCTAssertTrue(result.warnings.contains { $0.contains("缺少名称") })
        if case .group(let group)? = result.collection?.items.last {
            XCTAssertEqual(group.name, "未命名分组")
        } else {
            XCTFail("第二个 item 应是分组")
        }
    }

    // MARK: - URL

    func testURLObjectRawAndQueryArray() {
        let result = parse("""
        {
          "info": {"name": "URL"},
          "item": [{
            "name": "List",
            "request": {
              "method": "GET",
              "url": {
                "raw": "https://api.example.com/users?page=2&sort=asc&off=1",
                "protocol": "https",
                "host": ["api", "example", "com"],
                "path": ["users"],
                "query": [
                  {"key": "page", "value": "2"},
                  {"key": "sort", "value": "asc"},
                  {"key": "off", "value": "1", "disabled": true},
                  {"key": "", "value": "nameless"}
                ]
              }
            }
          }]
        }
        """)
        let request = result.requests[0]
        XCTAssertEqual(request.url, "https://api.example.com/users")
        XCTAssertEqual(request.queryItems.map(\.key), ["page", "sort"])
        XCTAssertEqual(request.queryItems.map(\.value), ["2", "asc"])
        XCTAssertTrue(request.queryItems.allSatisfy { $0.enabled })
        XCTAssertTrue(result.warnings.isEmpty, "\(result.warnings)")
    }

    func testURLObjectWithoutRawComposedFromParts() {
        let result = parse("""
        {
          "info": {"name": "Compose"},
          "item": [{
            "name": "Compose",
            "request": {
              "method": "GET",
              "url": {
                "protocol": "https",
                "host": ["api", "example", "com"],
                "port": "8443",
                "path": ["v1", "users"],
                "query": []
              }
            }
          }]
        }
        """)
        XCTAssertEqual(result.requests[0].url, "https://api.example.com:8443/v1/users")
        XCTAssertTrue(result.requests[0].queryItems.isEmpty)
        XCTAssertTrue(result.warnings.isEmpty, "\(result.warnings)")
    }

    func testURLHostAsStringWithoutProtocolWarns() {
        let result = parse("""
        {
          "info": {"name": "Templated"},
          "item": [{
            "name": "Templated",
            "request": {"method": "GET", "url": {"host": "{{baseUrl}}", "path": ["users"]}}
          }]
        }
        """)
        XCTAssertEqual(result.requests[0].url, "{{baseUrl}}/users")
        XCTAssertTrue(result.warnings.contains { $0.contains("缺少 protocol") })
    }

    func testURLPathVariablesWarn() {
        let result = parse("""
        {
          "info": {"name": "PathVars"},
          "item": [{
            "name": "Get user",
            "request": {
              "method": "GET",
              "url": {
                "raw": "https://api.example.com/users/:id",
                "host": ["api", "example", "com"],
                "path": ["users", ":id"],
                "variable": [{"key": "id", "value": "42"}]
              }
            }
          }]
        }
        """)
        XCTAssertEqual(result.requests[0].url, "https://api.example.com/users/:id")
        XCTAssertTrue(result.warnings.contains { $0.contains("路径变量") && $0.contains(":id") })
    }

    func testAllDisabledQueryFallsBackToRawQueryString() {
        let result = parse("""
        {
          "info": {"name": "RawQuery"},
          "item": [{
            "name": "Raw",
            "request": {
              "method": "GET",
              "url": {
                "raw": "https://api.example.com/search?q=hello+world&lang=zh",
                "host": ["api", "example", "com"],
                "path": ["search"],
                "query": [{"key": "q", "value": "hello+world", "disabled": true}]
              }
            }
          }]
        }
        """)
        XCTAssertEqual(result.requests[0].url, "https://api.example.com/search")
        XCTAssertEqual(result.requests[0].queryItems.map(\.key), ["q", "lang"])
        XCTAssertEqual(result.requests[0].queryItems.map(\.value), ["hello world", "zh"])
    }

    func testRequestWithoutURLWarns() {
        let result = parse("""
        {"info": {"name": "NoURL"}, "item": [{"name": "Empty", "request": {"method": "GET"}}]}
        """)
        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.requests[0].url, "")
        XCTAssertTrue(result.warnings.contains { $0.contains("没有 URL") })
    }

    // MARK: - 请求头

    func testHeadersDisabledAndEmptyKeySkipped() {
        let result = parse("""
        {
          "info": {"name": "Headers"},
          "item": [{
            "name": "H",
            "request": {
              "method": "GET",
              "url": "https://api.example.com/h",
              "header": [
                {"key": "Accept", "value": "application/json", "type": "text"},
                {"key": "X-Off", "value": "1", "disabled": true},
                {"key": "", "value": "nameless"},
                {"key": "X-Second", "value": "2"}
              ]
            }
          }]
        }
        """)
        let headers = result.requests[0].headers
        XCTAssertEqual(headers.map(\.key), ["Accept", "X-Second"])
        XCTAssertEqual(headers.map(\.value), ["application/json", "2"])
        XCTAssertTrue(headers.allSatisfy { $0.enabled })
    }

    func testHeaderStringFormParsedWithWarning() {
        let result = parse("""
        {
          "info": {"name": "HeaderText"},
          "item": [{
            "name": "H",
            "request": {
              "method": "GET",
              "url": "https://api.example.com/h",
              "header": "Accept: text/plain\\nX-Trace:   t1  \\n// comment line\\nBadLineWithoutColon"
            }
          }]
        }
        """)
        let headers = result.requests[0].headers
        XCTAssertEqual(headers.map(\.key), ["Accept", "X-Trace"])
        XCTAssertEqual(headers.map(\.value), ["text/plain", "t1"])
        XCTAssertTrue(result.warnings.contains { $0.contains("header 是字符串形式") })
    }

    // MARK: - 请求体

    func testRawBodyWithJSONLanguage() {
        let result = parse("""
        {
          "info": {"name": "Body"},
          "item": [{
            "name": "Create",
            "request": {
              "method": "POST",
              "url": "https://api.example.com/users",
              "body": {"mode": "raw", "raw": "{\\"a\\": 1}", "options": {"raw": {"language": "json"}}}
            }
          }]
        }
        """)
        XCTAssertEqual(result.requests[0].body, .raw(text: "{\"a\": 1}", contentType: "application/json"))
        XCTAssertTrue(result.warnings.isEmpty, "\(result.warnings)")
    }

    func testRawBodyLanguageMappingGuessingAndExplicitHeader() {
        let xml = parse("""
        {"info":{"name":"B"},"item":[{"name":"x","request":{"method":"POST","url":"https://e.com","body":{"mode":"raw","raw":"<a/>","options":{"raw":{"language":"xml"}}}}}]}
        """)
        XCTAssertEqual(xml.requests[0].body, .raw(text: "<a/>", contentType: "application/xml"))

        let guessedJSON = parse("""
        {"info":{"name":"B"},"item":[{"name":"x","request":{"method":"POST","url":"https://e.com","body":{"mode":"raw","raw":"[1, 2]"}}}]}
        """)
        XCTAssertEqual(guessedJSON.requests[0].body, .raw(text: "[1, 2]", contentType: "application/json"))

        let plain = parse("""
        {"info":{"name":"B"},"item":[{"name":"x","request":{"method":"POST","url":"https://e.com","body":{"mode":"raw","raw":"hello"}}}]}
        """)
        XCTAssertEqual(plain.requests[0].body, .raw(text: "hello", contentType: "text/plain"))

        let explicit = parse("""
        {"info":{"name":"B"},"item":[{"name":"x","request":{"method":"POST","url":"https://e.com","header":[{"key":"Content-Type","value":"application/vnd.api+json"}],"body":{"mode":"raw","raw":"{\\"a\\":1}","options":{"raw":{"language":"json"}}}}}]}
        """)
        XCTAssertEqual(explicit.requests[0].body, .raw(text: "{\"a\":1}", contentType: "application/vnd.api+json"))
    }

    func testEmptyRawBodyBecomesNone() {
        let result = parse("""
        {"info":{"name":"B"},"item":[{"name":"x","request":{"method":"POST","url":"https://e.com","body":{"mode":"raw","raw":""}}}]}
        """)
        XCTAssertEqual(result.requests[0].body, .none)
    }

    func testUrlEncodedBodyMapsToFormUrlEncoded() {
        let result = parse("""
        {
          "info": {"name": "B"},
          "item": [{
            "name": "Login",
            "request": {
              "method": "POST",
              "url": "https://api.example.com/login",
              "body": {
                "mode": "urlencoded",
                "urlencoded": [
                  {"key": "user", "value": "alice", "type": "text"},
                  {"key": "pass", "value": "secret"},
                  {"key": "off", "value": "1", "disabled": true},
                  {"key": "", "value": "nameless"}
                ]
              }
            }
          }]
        }
        """)
        guard case .formUrlEncoded(let items) = result.requests[0].body else {
            return XCTFail("urlencoded 应映射成 formUrlEncoded")
        }
        XCTAssertEqual(items.map(\.key), ["user", "pass"])
        XCTAssertEqual(items.map(\.value), ["alice", "secret"])
        XCTAssertTrue(items.allSatisfy { $0.enabled })
    }

    func testFormDataBodyMapsToMultipart() {
        let result = parse("""
        {
          "info": {"name": "B"},
          "item": [{
            "name": "Upload",
            "request": {
              "method": "POST",
              "url": "https://api.example.com/upload",
              "body": {
                "mode": "formdata",
                "formdata": [
                  {"key": "title", "value": "hello", "type": "text"},
                  {"key": "file", "type": "file", "src": "/tmp/a.pdf", "contentType": "application/pdf"},
                  {"key": "files", "type": "file", "src": ["/tmp/one.txt", "/tmp/two.txt"]},
                  {"key": "off", "value": "x", "type": "text", "disabled": true},
                  {"key": "nofile", "type": "file", "src": ""},
                  {"key": "", "value": "nameless", "type": "text"}
                ]
              }
            }
          }]
        }
        """)
        guard case .multipart(let parts) = result.requests[0].body else {
            return XCTFail("formdata 应映射成 multipart")
        }
        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual(parts[0], .text(name: "title", value: "hello"))
        XCTAssertEqual(parts[1], .file(name: "file", path: "/tmp/a.pdf", contentType: "application/pdf"))
        XCTAssertEqual(parts[2], .file(name: "files", path: "/tmp/one.txt", contentType: nil))
        XCTAssertTrue(result.warnings.contains { $0.contains("多文件字段") })
        XCTAssertTrue(result.warnings.contains { $0.contains("nofile") && $0.contains("没有文件路径") })
        XCTAssertTrue(result.warnings.contains { $0.contains("缺少 key") })
    }

    func testGraphQLAndFileAndUnknownBodyModesWarn() {
        let graphql = parse("""
        {"info":{"name":"B"},"item":[{"name":"GQL","request":{"method":"POST","url":"https://e.com/graphql","body":{"mode":"graphql","graphql":{"query":"{ me { id } }","variables":"{}"}}}}]}
        """)
        XCTAssertEqual(graphql.requests[0].body, .none)
        XCTAssertTrue(graphql.warnings.contains { $0.contains("GraphQL") })

        let file = parse("""
        {"info":{"name":"B"},"item":[{"name":"File","request":{"method":"POST","url":"https://e.com","body":{"mode":"file","file":{"src":"/tmp/x.bin"}}}}]}
        """)
        XCTAssertEqual(file.requests[0].body, .none)
        XCTAssertTrue(file.warnings.contains { $0.contains("file 模式") })

        let weird = parse("""
        {"info":{"name":"B"},"item":[{"name":"Weird","request":{"method":"POST","url":"https://e.com","body":{"mode":"protojson","protojson":{}}}}]}
        """)
        XCTAssertEqual(weird.requests[0].body, .none)
        XCTAssertTrue(weird.warnings.contains { $0.contains("protojson") && $0.contains("不支持") })
    }

    // MARK: - 认证

    func testBearerPlaintextWarnsWithoutLeakingSecret() {
        let result = parse("""
        {
          "info": {"name": "Auth"},
          "item": [{
            "name": "Secured",
            "request": {
              "method": "GET",
              "url": "https://api.example.com/me",
              "auth": {"type": "bearer", "bearer": [{"key": "token", "value": "s3cr3t-token-xyz", "type": "string"}]}
            }
          }]
        }
        """)
        let request = result.requests[0]
        XCTAssertTrue(request.headers.isEmpty)
        XCTAssertEqual(request.auth, .none)
        XCTAssertTrue(result.warnings.contains { $0.contains("bearer") && $0.contains("明文") })
        XCTAssertFalse(result.warnings.joined().contains("s3cr3t-token-xyz"), "warning 不能把明文 token 回显出来")
    }

    func testBearerPlaceholderKeptAsAuthorizationHeader() {
        let result = parse("""
        {
          "info": {"name": "Auth"},
          "item": [{
            "name": "Proxy",
            "request": {
              "method": "GET",
              "url": "https://api.example.com/me",
              "auth": {"type": "bearer", "bearer": [{"key": "token", "value": "{{api_token}}"}]}
            }
          }]
        }
        """)
        XCTAssertEqual(result.requests[0].headers.map(\.key), ["Authorization"])
        XCTAssertEqual(result.requests[0].headers.first?.value, "Bearer {{api_token}}")
        XCTAssertTrue(result.warnings.contains { $0.contains("占位符") })
    }

    func testApiKeyHeaderAndQueryPlaceholdersPlusUnsupportedAuth() {
        let headerCase = parse("""
        {"info":{"name":"Auth"},"item":[{"name":"ApiKey","request":{"method":"GET","url":"https://e.com","auth":{"type":"apikey","apikey":[{"key":"key","value":"X-Api-Key"},{"key":"value","value":"{{api_key}}"},{"key":"in","value":"header"}]}}}]}
        """)
        XCTAssertEqual(headerCase.requests[0].headers.first?.key, "X-Api-Key")
        XCTAssertEqual(headerCase.requests[0].headers.first?.value, "{{api_key}}")
        XCTAssertTrue(headerCase.warnings.contains { $0.contains("X-Api-Key") && $0.contains("占位符") })

        let queryCase = parse("""
        {"info":{"name":"Auth"},"item":[{"name":"ApiKeyQ","request":{"method":"GET","url":"https://e.com","auth":{"type":"apikey","apikey":[{"key":"key","value":"api_key"},{"key":"value","value":"{{api_key}}"},{"key":"in","value":"query"}]}}}]}
        """)
        XCTAssertTrue(queryCase.requests[0].headers.isEmpty)
        XCTAssertEqual(queryCase.requests[0].queryItems.map(\.key), ["api_key"])
        XCTAssertEqual(queryCase.requests[0].queryItems.first?.value, "{{api_key}}")

        let plaintext = parse("""
        {"info":{"name":"Auth"},"item":[{"name":"Literal","request":{"method":"GET","url":"https://e.com","auth":{"type":"apikey","apikey":[{"key":"key","value":"X-Api-Key"},{"key":"value","value":"literal-secret"},{"key":"in","value":"header"}]}}}]}
        """)
        XCTAssertTrue(plaintext.requests[0].headers.isEmpty)
        XCTAssertFalse(plaintext.warnings.joined().contains("literal-secret"))
        XCTAssertTrue(plaintext.warnings.contains { $0.contains("明文") })

        let basic = parse("""
        {"info":{"name":"Auth"},"item":[{"name":"Basic","request":{"method":"GET","url":"https://e.com","auth":{"type":"basic","basic":[{"key":"username","value":"u"},{"key":"password","value":"p"}]}}}]}
        """)
        XCTAssertTrue(basic.warnings.contains { $0.contains("basic") && $0.contains("凭证仓库") })

        let oauth = parse("""
        {"info":{"name":"Auth"},"item":[{"name":"OAuth","request":{"method":"GET","url":"https://e.com","auth":{"type":"oauth2","oauth2":[]}}}]}
        """)
        XCTAssertTrue(oauth.warnings.contains { $0.contains("oauth2") && $0.contains("暂不支持") })

        let noauth = parse("""
        {"info":{"name":"Auth"},"item":[{"name":"Open","request":{"method":"GET","url":"https://e.com","auth":{"type":"noauth"}}}]}
        """)
        XCTAssertTrue(noauth.warnings.isEmpty)
    }

    func testAuthValueWithNoPlaceholderDoesNotReplaceExistingHeader() {
        let result = parse("""
        {
          "info": {"name": "Auth"},
          "item": [{
            "name": "Dup",
            "request": {
              "method": "GET",
              "url": "https://e.com",
              "header": [{"key": "authorization", "value": "Bearer {{manual}}"}],
              "auth": {"type": "bearer", "bearer": [{"key": "token", "value": "{{api_token}}"}]}
            }
          }]
        }
        """)
        XCTAssertEqual(result.requests[0].headers.count, 1)
        XCTAssertEqual(result.requests[0].headers.first?.value, "Bearer {{manual}}")
    }

    // MARK: - 集合变量 → 环境

    func testCollectionVariablesCreateEnvironmentAndKeepPlaceholders() {
        let result = parse("""
        {
          "info": {"name": "Demo API", "schema": "\(schema21)"},
          "item": [{"name": "Get", "request": {"method": "GET", "url": "{{baseUrl}}/users"}}],
          "variable": [
            {"key": "baseUrl", "value": "https://api.example.com", "type": "string"},
            {"key": "token", "value": "super-secret", "type": "secret"},
            {"key": "off", "value": "1", "disabled": true},
            {"value": "no-key"}
          ]
        }
        """)
        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.requests[0].url, "{{baseUrl}}/users")
        XCTAssertEqual(result.environments.count, 1)
        let env = result.environments[0]
        XCTAssertEqual(env.name, "Demo API 变量")
        XCTAssertEqual(env.id, PostmanImporter.stableUUID("postman:environment:Demo API"))
        XCTAssertEqual(env.variables.map(\.key), ["baseUrl", "token", "off"])
        XCTAssertEqual(env.variables[0].value, "https://api.example.com")
        XCTAssertEqual(env.variables[1].value, "", "secret 变量的值不能写进项目文件")
        XCTAssertFalse(env.variables[2].enabled)
        XCTAssertEqual(result.variables, env.variables)
        XCTAssertTrue(result.warnings.contains { $0.contains("token") && $0.contains("secret") })
        XCTAssertFalse(result.warnings.joined().contains("super-secret"))
        XCTAssertTrue(result.warnings.contains { $0.contains("缺少 key") })
    }

    // MARK: - 脚本事件

    func testItemScriptsAreImportedAsRealScriptsWithMappingWarning() {
        let result = parse("""
        {
          "info": {"name": "Scripts"},
          "item": [{
            "name": "With scripts",
            "request": {"method": "GET", "url": "https://api.example.com/s"},
            "event": [
              {"listen": "prerequest", "script": {"type": "text/javascript", "exec": ["pm.environment.set(\\"ts\\", Date.now());", "console.log(\\"pre\\");"]}},
              {"listen": "test", "script": {"type": "text/javascript", "exec": "pm.test(\\"ok\\", function () { pm.response.to.have.status(200); });"}},
              {"listen": "mystery", "script": {"exec": ["x();"]}},
              {"listen": "prerequest", "script": {"src": "https://example.com/pre.js"}}
            ]
          }]
        }
        """)
        XCTAssertTrue(result.isSuccess)
        let request = result.requests[0]
        // pm.* 兼容垫片已存在：prerequest / test 直接落到前置 / 后置脚本（不再注释保留），CR 被规整掉。
        XCTAssertEqual(request.preRequestScript, "pm.environment.set(\"ts\", Date.now());\nconsole.log(\"pre\");")
        XCTAssertEqual(request.postResponseScript, "pm.test(\"ok\", function () { pm.response.to.have.status(200); });")
        XCTAssertTrue(result.warnings.contains { $0.contains("prerequest") && $0.contains("已导入为前置脚本") })
        XCTAssertTrue(result.warnings.contains { $0.contains("test 脚本") && $0.contains("已导入为后置脚本") })
        XCTAssertTrue(result.warnings.contains { $0.contains("mystery") && $0.contains("未知的脚本事件") })
        XCTAssertTrue(result.warnings.contains { $0.contains("pre.js") && $0.contains("外部脚本") })
    }

    func testImportedPostmanScriptsRunInSandbox() throws {
        let result = parse("""
        {
          "info": {"name": "Run"},
          "variable": [{"key": "base", "value": "https://api.example.com"}],
          "item": [{
            "name": "Run scripts",
            "request": {"method": "GET", "url": "{{base}}/ping"},
            "event": [
              {"listen": "prerequest", "script": {"exec": ["pm.environment.set(\\"stamp\\", \\"t1\\");", "console.log('coll=' + pm.collectionVariables.get('base'));"]}},
              {"listen": "test", "script": {"exec": ["pm.test(\\"状态 200\\", function () {", "  pm.response.to.have.status(200);", "  pm.expect(pm.response.json().ok).to.equal(true);", "});"]}}
            ]
          }]
        }
        """)
        XCTAssertTrue(result.isSuccess)
        let request = result.requests[0]
        let snapshot = ScriptResponseSnapshot(
            statusCode: 200,
            headers: ["Content-Type": "application/json"],
            durationMs: 5,
            bodyText: "{\"ok\":true}",
            bodyByteCount: 11,
            bodyTruncated: false
        )
        let pre = ScriptEngine.runPreRequest(
            script: request.preRequestScript,
            request: ScriptRequest(request),
            environment: [:],
            context: [:],
            collectionVariables: ["base": "https://api.example.com"]
        )
        XCTAssertNil(pre.error, pre.error?.message ?? "")
        XCTAssertEqual(pre.environment["stamp"], "t1")
        XCTAssertEqual(pre.logs, ["coll=https://api.example.com"])

        let post = ScriptEngine.runPostResponse(
            script: request.postResponseScript,
            response: snapshot,
            environment: pre.environment,
            context: [:],
            collectionVariables: ["base": "https://api.example.com"],
            request: ScriptRequest(request)
        )
        XCTAssertNil(post.error, post.error?.message ?? "")
        XCTAssertEqual(post.assertions.count, 1)
        XCTAssertEqual(post.assertions.first?.name, "状态 200")
        XCTAssertEqual(post.assertions.first?.passed, true)
    }

    func testCollectionAndFolderLevelScriptsWarnAndAreNotImported() {
        let result = parse("""
        {
          "info": {"name": "CollScripts"},
          "event": [{"listen": "test", "script": {"exec": ["pm.test(\\"c\\", () => {});"]}}],
          "auth": {"type": "bearer", "bearer": [{"key": "token", "value": "{{t}}"}]},
          "item": [{
            "name": "Folder",
            "auth": {"type": "basic", "basic": []},
            "event": [{"listen": "prerequest", "script": {"exec": ["console.log(1);"]}}],
            "item": [{"name": "Leaf", "request": {"method": "GET", "url": "https://api.example.com/leaf"}}]
          }]
        }
        """)
        XCTAssertTrue(result.isSuccess)
        XCTAssertTrue(result.warnings.contains { $0.contains("集合级脚本") })
        XCTAssertTrue(result.warnings.contains { $0.contains("集合级 auth") && $0.contains("bearer") })
        XCTAssertTrue(result.warnings.contains { $0.contains("分组") && $0.contains("auth") && $0.contains("basic") })
        XCTAssertTrue(result.warnings.contains { $0.contains("分组") && $0.contains("脚本事件") })
        let leaf = result.requests[0]
        XCTAssertEqual(leaf.preRequestScript, "")
        XCTAssertEqual(leaf.postResponseScript, "")
        XCTAssertTrue(leaf.headers.isEmpty)
    }

    // MARK: - 方法

    func testMethodMappingAndUnknownFallback() {
        let result = parse("""
        {
          "info": {"name": "Methods"},
          "item": [
            {"name": "a", "request": {"method": "get", "url": "https://e.com/a"}},
            {"name": "b", "request": {"method": "POST", "url": "https://e.com/b"}},
            {"name": "c", "request": {"method": "put", "url": "https://e.com/c"}},
            {"name": "d", "request": {"method": "PATCH", "url": "https://e.com/d"}},
            {"name": "e", "request": {"method": "DELETE", "url": "https://e.com/e"}},
            {"name": "f", "request": {"method": "HEAD", "url": "https://e.com/f"}},
            {"name": "g", "request": {"method": "OPTIONS", "url": "https://e.com/g"}},
            {"name": "h", "request": {"method": "PURGE", "url": "https://e.com/h"}},
            {"name": "i", "request": {"url": "https://e.com/i"}}
          ]
        }
        """)
        XCTAssertEqual(result.requests.map(\.method), [.get, .post, .put, .patch, .delete, .head, .options, .get, .get])
        XCTAssertTrue(result.warnings.contains { $0.contains("PURGE") && $0.contains("GET") })
    }

    // MARK: - 稳定性 / 容错 / 规模

    func testDeterministicIDsAcrossRuns() {
        let json = """
        {
          "info": {"name": "Stable", "schema": "\(schema21)"},
          "item": [
            {"name": "Folder", "item": [{"name": "Req", "request": {"method": "POST", "url": "https://e.com/r", "header": [{"key": "A", "value": "1"}], "body": {"mode": "urlencoded", "urlencoded": [{"key": "k", "value": "v"}]}}}]},
            {"name": "Other", "request": {"method": "GET", "url": {"raw": "https://e.com/o?x=1", "query": [{"key": "x", "value": "1"}]}}}
          ],
          "variable": [{"key": "baseUrl", "value": "https://e.com"}]
        }
        """
        let first = parse(json)
        let second = parse(json)
        XCTAssertTrue(first.isSuccess)
        XCTAssertEqual(first, second, "同一份 Postman JSON 重复导入应得到完全一致的结果（含全部 UUID）")
        XCTAssertEqual(first.requests.count, 2)
        XCTAssertNotEqual(first.requests[0].id, first.requests[1].id)
        XCTAssertEqual(first.requests[0].headers.first?.id, second.requests[0].headers.first?.id)

        let renamed = parse(json.replacingOccurrences(of: "\"Stable\"", with: "\"OtherName\""))
        XCTAssertNotEqual(first.collection?.id, renamed.collection?.id)
        XCTAssertNotEqual(first.requests[0].id, renamed.requests[0].id)
    }

    func testUnknownFieldsAreIgnored() {
        let result = parse("""
        {
          "info": {"name": "Extra", "description": {"content": "hi"}, "_exporter_id": "1"},
          "protocolProfileBehavior": {"disableBodyPruning": true},
          "item": [{
            "name": "R",
            "id": "item-1",
            "request": {
              "method": "GET",
              "url": "https://e.com/r",
              "description": "desc",
              "unknownField": [1, 2, 3],
              "proxy": {"host": "localhost"}
            },
            "response": [],
            "protocolProfileBehavior": {}
          }]
        }
        """)
        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.requests.count, 1)
        XCTAssertTrue(result.warnings.isEmpty, "\(result.warnings)")
    }

    func testManyRequestsImportedWithoutCrash() {
        var items: [String] = []
        for i in 0..<200 {
            items.append("{\"name\": \"Req \(i)\", \"request\": {\"method\": \"GET\", \"url\": \"https://api.example.com/r/\(i)\", \"header\": [{\"key\": \"X-Index\", \"value\": \"\(i)\"}]}}")
        }
        let json = "{\"info\": {\"name\": \"Many\"}, \"item\": [\(items.joined(separator: ","))]}"
        let result = parse(json)
        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.requests.count, 200)
        XCTAssertEqual(result.collection?.items.count, 200)
        XCTAssertEqual(result.requests[199].url, "https://api.example.com/r/199")
        XCTAssertEqual(Set(result.requests.map(\.id)).count, 200, "200 个请求的 id 应互不相同")
        XCTAssertTrue(result.warnings.isEmpty, "\(result.warnings)")
    }

    func testDeepNestingIsCappedWithWarning() {
        var json = "{\"info\": {\"name\": \"Deep\"}, \"item\": ["
        let levels = PostmanImporter.maxNestingDepth + 10
        for i in 0..<levels {
            json += "{\"name\": \"F\(i)\", \"item\": ["
        }
        json += "{\"name\": \"Leaf\", \"request\": {\"method\": \"GET\", \"url\": \"https://e.com/leaf\"}}"
        for _ in 0..<levels { json += "]}" }
        json += "]}"
        let result = parse(json)
        XCTAssertTrue(result.isSuccess)
        XCTAssertTrue(result.requests.isEmpty)
        XCTAssertTrue(result.warnings.contains { $0.contains("嵌套超过 \(PostmanImporter.maxNestingDepth) 层") })
    }

    func testWarningLimitCapsOutput() {
        // 每条都是不同请求的未支持体，产生大量不同 warning；超过上限后末尾加省略说明。
        var items: [String] = []
        for i in 0..<(PostmanImporter.maxWarnings + 20) {
            items.append("{\"name\": \"G\(i)\", \"request\": {\"method\": \"POST\", \"url\": \"https://e.com/g\(i)\", \"body\": {\"mode\": \"graphql\", \"graphql\": {}}}}")
        }
        let result = parse("{\"info\": {\"name\": \"Noisy\"}, \"item\": [\(items.joined(separator: ","))]}")
        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.requests.count, PostmanImporter.maxWarnings + 20)
        XCTAssertEqual(result.warnings.count, PostmanImporter.maxWarnings + 1)
        XCTAssertTrue(result.warnings.last?.contains("条警告未列出") ?? false)
    }
}
