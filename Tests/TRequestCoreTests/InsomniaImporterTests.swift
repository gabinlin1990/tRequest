import XCTest
@testable import TRequestCore

final class InsomniaImporterTests: XCTestCase {

    private func parse(_ json: String) -> InsomniaImportResult {
        InsomniaImporter.parse(jsonData: json)
    }

    /// 把导入结果（集合 / 请求 / 环境 / warnings）全部编码成文本，用来断言敏感值没有出现在任何产物里。
    private func encodedText(_ result: InsomniaImportResult) throws -> String {
        var parts: [String] = []
        parts.append(try XCTUnwrap(String(data: JSONCoding.encode(result.collections), encoding: .utf8)))
        parts.append(try XCTUnwrap(String(data: JSONCoding.encode(result.requests), encoding: .utf8)))
        parts.append(try XCTUnwrap(String(data: JSONCoding.encode(result.environments), encoding: .utf8)))
        parts.append(result.warnings.joined(separator: "\n"))
        parts.append(result.errors.joined(separator: "\n"))
        return parts.joined(separator: "\n")
    }

    // MARK: - 夹具

    /// v4 完整样例：workspace + 嵌套分组 + 3 条请求（query/header/body/bearer）+ 2 个环境（空 base + Staging）+ 1 个 cookie_jar。
    private let v4FullSample = """
    {
      "_type": "export",
      "__export_format": 4,
      "__export_date": "2024-01-01T00:00:00.000Z",
      "__export_source": "insomnia.desktop.app:v2023.5.8",
      "resources": [
        {
          "_id": "wrk_1", "parentId": null, "modified": 1, "created": 1,
          "name": "Shop API", "description": "", "scope": "collection", "_type": "workspace"
        },
        {
          "_id": "fld_users", "parentId": "wrk_1", "name": "Users", "_type": "request_group",
          "description": "", "environment": {}, "environmentPropertyOrder": null, "metaSortKey": -1
        },
        {
          "_id": "req_list", "parentId": "fld_users", "_type": "request", "name": "List users",
          "method": "GET", "url": "{{ _.baseUrl }}/users",
          "parameters": [
            {"name": "page", "value": "1", "disabled": false, "id": "p1"},
            {"name": "q", "value": "ignored", "disabled": true, "id": "p2"}
          ],
          "headers": [
            {"name": "Accept", "value": "application/json", "id": "h1"},
            {"name": "X-Off", "value": "no", "disabled": true, "id": "h2"}
          ],
          "body": {},
          "authentication": {"type": "bearer", "token": "{{ _.token }}"}
        },
        {
          "_id": "req_create", "parentId": "fld_users", "_type": "request", "name": "Create user",
          "method": "POST", "url": "{{ _.baseUrl }}/users",
          "headers": [{"name": "Content-Type", "value": "application/json"}],
          "body": {"mimeType": "application/json", "text": "{\\"name\\":\\"{{ _.userName }}\\"}"},
          "authentication": {"type": "none"}
        },
        {
          "_id": "fld_admin", "parentId": "fld_users", "name": "Admin", "_type": "request_group"
        },
        {
          "_id": "req_admin", "parentId": "fld_admin", "_type": "request", "name": "Admin stats",
          "method": "GET", "url": "{{ _.baseUrl }}/admin/stats"
        },
        {
          "_id": "env_base", "parentId": "wrk_1", "_type": "environment", "name": "Base Environment",
          "data": {}, "dataPropertyOrder": null, "isPrivate": false
        },
        {
          "_id": "env_staging", "parentId": "env_base", "_type": "environment", "name": "Staging",
          "data": {
            "baseUrl": "https://staging.example.com",
            "pageSize": 25,
            "debug": true
          },
          "isPrivate": false
        },
        {
          "_id": "jar_1", "parentId": "wrk_1", "_type": "cookie_jar", "name": "Default Jar", "cookies": []
        }
      ]
    }
    """

    // MARK: - 最小导出 / 错误

    func testMinimalExportWithWorkspaceAndSingleRequest() {
        let result = parse("""
        {
          "_type": "export",
          "__export_format": 4,
          "resources": [
            {"_id": "wrk_1", "_type": "workspace", "parentId": null, "name": "Demo"},
            {"_id": "req_1", "_type": "request", "parentId": "wrk_1", "name": "List users",
             "method": "GET", "url": "https://api.example.com/users"}
          ]
        }
        """)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertTrue(result.errors.isEmpty)
        XCTAssertEqual(result.collections.count, 1)
        let collection = result.collection
        XCTAssertEqual(collection?.name, "Demo")
        XCTAssertEqual(collection?.id, PostmanImporter.stableUUID("insomnia:collection:Demo"))
        XCTAssertEqual(result.requests.count, 1)
        XCTAssertEqual(result.requests.first?.name, "List users")
        XCTAssertEqual(result.requests.first?.method, .get)
        XCTAssertEqual(result.requests.first?.url, "https://api.example.com/users")
        XCTAssertEqual(result.requests.first?.body, RequestBody.none)
        XCTAssertEqual(result.requests.first?.headers, [])
        XCTAssertEqual(result.requests.first?.queryItems, [])
        XCTAssertEqual(collection?.items, [.request(result.requests[0])])
        XCTAssertTrue(result.warnings.isEmpty, "最小导出不该有 warning：\(result.warnings)")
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

    func testNonInsomniaJSONIsRejected() {
        // 缺 _type: export
        let missingType = parse(#"{"resources": []}"#)
        XCTAssertFalse(missingType.isSuccess)
        XCTAssertTrue(missingType.errors.contains { $0.contains("_type") && $0.contains("export") }, "\(missingType.errors)")

        // 别的 _type
        let wrongType = parse(#"{"_type": "workspace", "resources": []}"#)
        XCTAssertFalse(wrongType.isSuccess)
        XCTAssertTrue(wrongType.errors.contains { $0.contains("不是 Insomnia 导出文件") })

        // 有 _type: export 但缺 resources
        let missingResources = parse(#"{"_type": "export", "__export_format": 4}"#)
        XCTAssertFalse(missingResources.isSuccess)
        XCTAssertTrue(missingResources.errors.contains { $0.contains("resources") })

        // resources 不是数组
        let badResources = parse(#"{"_type": "export", "resources": {"a": 1}}"#)
        XCTAssertFalse(badResources.isSuccess)
        XCTAssertTrue(badResources.errors.contains { $0.contains("resources") })

        // 空 resources → 没有可导入内容
        let empty = parse(#"{"_type": "export", "resources": []}"#)
        XCTAssertFalse(empty.isSuccess)
        XCTAssertTrue(empty.errors.contains { $0.contains("没有可导入的内容") }, "\(empty.errors)")
        XCTAssertTrue(empty.collections.isEmpty)
        XCTAssertTrue(empty.warnings.isEmpty, "空文件不该因为空工作区再报 warning：\(empty.warnings)")
    }

    func testOversizedInputIsRejected() {
        let huge = String(repeating: "a", count: InsomniaImporter.maxFileBytes + 1)
        let result = parse(huge)
        XCTAssertFalse(result.isSuccess)
        XCTAssertEqual(result.errors.count, 1)
        XCTAssertTrue(result.errors[0].contains("10 MB 上限"), "\(result.errors)")
    }

    func testKnownExportFormatsParseWithoutWarningAndUnknownFormatWarns() {
        func export(format: Int) -> String {
            """
            {
              "_type": "export", "__export_format": \(format),
              "resources": [
                {"_id": "wrk_1", "_type": "workspace", "name": "Demo"},
                {"_id": "req_1", "_type": "request", "parentId": "wrk_1", "name": "Ping", "method": "GET", "url": "https://e.com/ping"}
              ]
            }
            """
        }
        for format in 3...5 {
            let result = parse(export(format: format))
            XCTAssertTrue(result.isSuccess, "format \(format)：\(result.errors)")
            XCTAssertTrue(result.warnings.isEmpty, "format \(format) 不该有 warning：\(result.warnings)")
            XCTAssertEqual(result.requests.map(\.name), ["Ping"])
        }
        let future = parse(export(format: 99))
        XCTAssertTrue(future.isSuccess, "未知格式只给 warning 仍尝试解析")
        XCTAssertTrue(future.warnings.contains { $0.contains("__export_format = 99") }, "\(future.warnings)")
        XCTAssertEqual(future.requests.map(\.name), ["Ping"])

        // 不带 __export_format 也能解析
        let noFormat = parse("""
        {"_type": "export", "resources": [{"_id": "wrk_1", "_type": "workspace", "name": "Demo"},
         {"_id": "req_1", "_type": "request", "parentId": "wrk_1", "name": "R", "method": "GET", "url": "https://e.com"}]}
        """)
        XCTAssertTrue(noFormat.isSuccess)
        XCTAssertTrue(noFormat.warnings.isEmpty)
    }

    // MARK: - v4 完整样例

    func testV4FullSampleMapsWorkspaceGroupsRequestsAndEnvironments() throws {
        let result = parse(v4FullSample)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertEqual(result.collections.count, 1)
        let collection = try XCTUnwrap(result.collection)
        XCTAssertEqual(collection.name, "Shop API")

        // 树：Users 分组里有 List users / Create user 和子分组 Admin（含 Admin stats）
        XCTAssertEqual(collection.items.count, 1)
        guard case .group(let usersGroup) = collection.items[0] else {
            return XCTFail("第一个 item 应该是 Users 分组")
        }
        XCTAssertEqual(usersGroup.name, "Users")
        XCTAssertEqual(usersGroup.id, PostmanImporter.stableUUID("insomnia:group:ws#0|grp#1"))
        XCTAssertEqual(usersGroup.items.count, 3)
        XCTAssertEqual(usersGroup.items[0].request?.name, "List users")
        XCTAssertEqual(usersGroup.items[1].request?.name, "Create user")
        guard case .group(let adminGroup) = usersGroup.items[2] else {
            return XCTFail("Users 下第三个 item 应该是 Admin 子分组")
        }
        XCTAssertEqual(adminGroup.name, "Admin")
        XCTAssertEqual(adminGroup.items.compactMap(\.request?.name), ["Admin stats"])

        // 平铺列表与树一致（深度优先）
        XCTAssertEqual(result.requests.map(\.name), ["List users", "Create user", "Admin stats"])

        // List users：变量转换、query / header 去 disabled、bearer 占位符 → Authorization 头
        let list = result.requests[0]
        XCTAssertEqual(list.url, "{{baseUrl}}/users")
        XCTAssertEqual(list.method, .get)
        XCTAssertEqual(list.queryItems.map(\.key), ["page"])
        XCTAssertEqual(list.queryItems.first?.value, "1")
        let authHeader = try XCTUnwrap(list.headers.first { $0.key == "Authorization" })
        XCTAssertEqual(authHeader.value, "Bearer {{token}}")
        XCTAssertEqual(list.headers.map(\.key), ["Accept", "Authorization"], "disabled 的 X-Off 不导入")
        XCTAssertEqual(list.body, RequestBody.none)
        XCTAssertEqual(list.auth, .none)

        // Create user：raw JSON body 内变量转换，Content-Type 来自 mimeType / 头
        let create = result.requests[1]
        XCTAssertEqual(create.method, .post)
        XCTAssertEqual(create.url, "{{baseUrl}}/users")
        XCTAssertEqual(create.headers.map(\.key), ["Content-Type"])
        XCTAssertEqual(create.body, .raw(text: #"{"name":"{{userName}}"}"#, contentType: "application/json"))

        // Admin stats：无头无体
        let admin = result.requests[2]
        XCTAssertEqual(admin.url, "{{baseUrl}}/admin/stats")
        XCTAssertTrue(admin.headers.isEmpty)
        XCTAssertEqual(admin.body, RequestBody.none)

        // 环境：空 base 跳过；Staging 导入（键按字典序、数字 / 布尔转文本）
        XCTAssertEqual(result.environments.map(\.name), ["Staging"])
        let staging = try XCTUnwrap(result.environments.first)
        XCTAssertEqual(staging.id, PostmanImporter.stableUUID("insomnia:environment:Staging"))
        XCTAssertEqual(staging.variables.map(\.key), ["baseUrl", "debug", "pageSize"])
        XCTAssertEqual(staging.variables.map(\.value), ["https://staging.example.com", "true", "25"])
        XCTAssertTrue(staging.variables.allSatisfy(\.enabled))

        // 未知资源类型：cookie_jar 跳过并汇总 warning
        XCTAssertTrue(result.warnings.contains { $0.contains("cookie_jar") && $0.contains("1 条") }, "\(result.warnings)")
        // bearer 占位符 warning
        XCTAssertTrue(result.warnings.contains { $0.contains("List users") && $0.contains("bearer") }, "\(result.warnings)")
    }

    // MARK: - 变量语法转换

    func testVariableSyntaxConversionVariants() {
        XCTAssertEqual(InsomniaImporter.convertVariables("{{ _.baseUrl }}/users"), "{{baseUrl}}/users")
        XCTAssertEqual(InsomniaImporter.convertVariables("{{_.x}}"), "{{x}}")
        XCTAssertEqual(InsomniaImporter.convertVariables("{{  _.a-b.c  }}"), "{{a-b.c}}")
        XCTAssertEqual(InsomniaImporter.convertVariables("{{ _.baseUrl }}:{{ _.port }}/p"), "{{baseUrl}}:{{port}}/p")
        XCTAssertEqual(InsomniaImporter.convertVariables("{{ _.a }}{{ _.b }}"), "{{a}}{{b}}")

        // 其他形式不误伤
        XCTAssertEqual(InsomniaImporter.convertVariables("{{ var }}"), "{{ var }}")
        XCTAssertEqual(InsomniaImporter.convertVariables("{{plain}}"), "{{plain}}")
        XCTAssertEqual(InsomniaImporter.convertVariables("Bearer {{token}}"), "Bearer {{token}}")
        XCTAssertEqual(InsomniaImporter.convertVariables("{{ _ }}"), "{{ _ }}")
        XCTAssertEqual(InsomniaImporter.convertVariables("{{ _. }}"), "{{ _. }}")
        XCTAssertEqual(InsomniaImporter.convertVariables("no variables here"), "no variables here")
        XCTAssertEqual(
            InsomniaImporter.convertVariables("{% response 'body', 'req_1', 'b64::JC5pZA==::46b' %}"),
            "{% response 'body', 'req_1', 'b64::JC5pZA==::46b' %}"
        )
    }

    func testVariableConversionAppliedToURLHeadersQueryAndBody() throws {
        let result = parse("""
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "wrk_1", "_type": "workspace", "name": "Vars"},
            {"_id": "req_1", "_type": "request", "parentId": "wrk_1", "name": "R", "method": "GET",
             "url": "{{ _.baseUrl }}/{{_.version}}/items",
             "parameters": [{"name": "key", "value": "{{ _.apiKey }}"}],
             "headers": [{"name": "X-Trace", "value": "trace-{{ _.traceId }}"}],
             "body": {"mimeType": "text/plain", "text": "hi {{ _.name }} and {{plain}}"}}
          ]
        }
        """)
        let request = try XCTUnwrap(result.requests.first)
        XCTAssertEqual(request.url, "{{baseUrl}}/{{version}}/items")
        XCTAssertEqual(request.queryItems.first?.value, "{{apiKey}}")
        XCTAssertEqual(request.headers.first?.value, "trace-{{traceId}}")
        XCTAssertEqual(request.body, .raw(text: "hi {{name}} and {{plain}}", contentType: "text/plain"))
        XCTAssertTrue(result.warnings.isEmpty, "\(result.warnings)")
    }

    func testTemplateTagsAreKeptVerbatimWithWarning() throws {
        let result = parse("""
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "wrk_1", "_type": "workspace", "name": "Tpl"},
            {"_id": "req_1", "_type": "request", "parentId": "wrk_1", "name": "With template",
             "method": "POST", "url": "{{ _.baseUrl }}/items/{% response 'body', 'req_0', 'b64::JC5pZA==::46b' %}",
             "body": {"mimeType": "application/json", "text": "{\\"id\\":\\"{% response 'body', 'req_0', 'b64::JC5pZA==::46b' %}\\"}"}}
          ]
        }
        """)
        let request = try XCTUnwrap(result.requests.first)
        XCTAssertTrue(request.url.contains("{% response 'body', 'req_0'"), request.url)
        XCTAssertEqual(request.body, .raw(text: "{\"id\":\"{% response 'body', 'req_0', 'b64::JC5pZA==::46b' %}\"}", contentType: "application/json"))
        XCTAssertTrue(result.warnings.contains { $0.contains("With template") && $0.contains("模板标签") }, "\(result.warnings)")
    }

    // MARK: - 请求体

    func testFormUrlEncodedBodyMapping() throws {
        let result = parse("""
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "wrk_1", "_type": "workspace", "name": "Form"},
            {"_id": "req_1", "_type": "request", "parentId": "wrk_1", "name": "F", "method": "POST",
             "url": "https://e.com/f",
             "body": {"mimeType": "application/x-www-form-urlencoded", "params": [
               {"name": "a", "value": "1"},
               {"name": "b", "value": "2", "disabled": true},
               {"name": "", "value": "empty-name"},
               {"name": "c", "value": "{{ _.v }}"}
             ]}}
          ]
        }
        """)
        let request = try XCTUnwrap(result.requests.first)
        guard case .formUrlEncoded(let items) = request.body else {
            return XCTFail("应该是 form-urlencoded 请求体：\(request.body)")
        }
        XCTAssertEqual(items.map(\.key), ["a", "c"])
        XCTAssertEqual(items.map(\.value), ["1", "{{v}}"])
        XCTAssertTrue(items.allSatisfy(\.enabled))
        XCTAssertTrue(result.warnings.isEmpty, "\(result.warnings)")
    }

    func testMultipartBodyMapping() throws {
        let result = parse("""
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "wrk_1", "_type": "workspace", "name": "Multi"},
            {"_id": "req_1", "_type": "request", "parentId": "wrk_1", "name": "M", "method": "POST",
             "url": "https://e.com/m",
             "body": {"mimeType": "multipart/form-data", "params": [
               {"name": "note", "value": "hi {{ _.who }}", "type": "text"},
               {"name": "avatar", "type": "file", "fileName": "/tmp/avatar.png", "contentType": "image/png"},
               {"name": "many", "type": "file", "fileName": ["/tmp/a.txt", "/tmp/b.txt"]},
               {"name": "emptyfile", "type": "file"},
               {"type": "file", "fileName": "/tmp/noname.txt"}
             ]}}
          ]
        }
        """)
        let request = try XCTUnwrap(result.requests.first)
        XCTAssertEqual(request.body, .multipart([
            .text(name: "note", value: "hi {{who}}"),
            .file(name: "avatar", path: "/tmp/avatar.png", contentType: "image/png"),
            .file(name: "many", path: "/tmp/a.txt", contentType: nil)
        ]))
        XCTAssertTrue(result.warnings.contains { $0.contains("many") && $0.contains("2 个文件") }, "\(result.warnings)")
        XCTAssertTrue(result.warnings.contains { $0.contains("emptyfile") && $0.contains("没有文件路径") }, "\(result.warnings)")
        XCTAssertTrue(result.warnings.contains { $0.contains("缺少 name") }, "\(result.warnings)")
    }

    func testOctetStreamBodySkippedAndOtherContentTypesBecomeRaw() throws {
        let result = parse("""
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "wrk_1", "_type": "workspace", "name": "Bodies"},
            {"_id": "req_bin", "_type": "request", "parentId": "wrk_1", "name": "Bin", "method": "POST",
             "url": "https://e.com/bin",
             "body": {"mimeType": "application/octet-stream", "fileName": "/tmp/data.bin"}},
            {"_id": "req_xml", "_type": "request", "parentId": "wrk_1", "name": "Xml", "method": "POST",
             "url": "https://e.com/xml",
             "body": {"mimeType": "application/xml", "text": "<a/>"}},
            {"_id": "req_text", "_type": "request", "parentId": "wrk_1", "name": "Text", "method": "POST",
             "url": "https://e.com/text",
             "body": {"mimeType": "text/plain; charset=utf-8", "text": "hello"}},
            {"_id": "req_no_mime", "_type": "request", "parentId": "wrk_1", "name": "NoMime", "method": "POST",
             "url": "https://e.com/nomime",
             "body": {"text": "just text"}},
            {"_id": "req_empty_text", "_type": "request", "parentId": "wrk_1", "name": "EmptyText", "method": "POST",
             "url": "https://e.com/empty",
             "body": {"mimeType": "application/json", "text": ""}}
          ]
        }
        """)
        let byName = Dictionary(uniqueKeysWithValues: result.requests.map { ($0.name, $0) })
        XCTAssertEqual(byName["Bin"]?.body, RequestBody.none)
        XCTAssertTrue(result.warnings.contains { $0.contains("Bin") && $0.contains("application/octet-stream") }, "\(result.warnings)")
        XCTAssertEqual(byName["Xml"]?.body, .raw(text: "<a/>", contentType: "application/xml"))
        XCTAssertEqual(byName["Text"]?.body, .raw(text: "hello", contentType: "text/plain; charset=utf-8"))
        XCTAssertEqual(byName["NoMime"]?.body, .raw(text: "just text", contentType: "text/plain"))
        XCTAssertTrue(result.warnings.contains { $0.contains("NoMime") && $0.contains("缺少 mimeType") }, "\(result.warnings)")
        XCTAssertEqual(byName["EmptyText"]?.body, RequestBody.none)
    }

    func testExplicitContentTypeHeaderOverridesRawBodyContentType() throws {
        let result = parse("""
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "wrk_1", "_type": "workspace", "name": "CT"},
            {"_id": "req_1", "_type": "request", "parentId": "wrk_1", "name": "R", "method": "POST",
             "url": "https://e.com/r",
             "headers": [{"name": "Content-Type", "value": "application/vnd.api+json"}],
             "body": {"mimeType": "application/json", "text": "{\\"a\\":1}"}}
          ]
        }
        """)
        let request = try XCTUnwrap(result.requests.first)
        XCTAssertEqual(request.body, .raw(text: "{\"a\":1}", contentType: "application/vnd.api+json"))
    }

    // MARK: - 认证

    func testBearerAuthPlaceholderKeptPlaintextNotWritten() throws {
        let result = parse("""
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "wrk_1", "_type": "workspace", "name": "Auth"},
            {"_id": "req_placeholder", "_type": "request", "parentId": "wrk_1", "name": "Placeholder", "method": "GET",
             "url": "https://e.com/a", "authentication": {"type": "bearer", "token": "{{ _.token }}"}},
            {"_id": "req_prefix", "_type": "request", "parentId": "wrk_1", "name": "Prefix", "method": "GET",
             "url": "https://e.com/b", "authentication": {"type": "bearer", "prefix": "Token", "token": "{{ _.t }}"}},
            {"_id": "req_plain", "_type": "request", "parentId": "wrk_1", "name": "Plain", "method": "GET",
             "url": "https://e.com/c", "authentication": {"type": "bearer", "token": "literal-token-abc"}},
            {"_id": "req_empty", "_type": "request", "parentId": "wrk_1", "name": "Empty", "method": "GET",
             "url": "https://e.com/d", "authentication": {"type": "bearer", "token": ""}},
            {"_id": "req_disabled", "_type": "request", "parentId": "wrk_1", "name": "Disabled", "method": "GET",
             "url": "https://e.com/e", "authentication": {"type": "bearer", "token": "ignored-token", "disabled": true}}
          ]
        }
        """)
        let byName = Dictionary(uniqueKeysWithValues: result.requests.map { ($0.name, $0) })
        XCTAssertEqual(byName["Placeholder"]?.headers.map(\.key), ["Authorization"])
        XCTAssertEqual(byName["Placeholder"]?.headers.first?.value, "Bearer {{token}}")
        XCTAssertEqual(byName["Prefix"]?.headers.first?.value, "Token {{t}}")

        XCTAssertTrue(byName["Plain"]?.headers.isEmpty ?? false, "明文 bearer 不写入请求头")
        XCTAssertTrue(result.warnings.contains { $0.contains("Plain") && $0.contains("明文") }, "\(result.warnings)")
        XCTAssertFalse(result.warnings.contains { $0.contains("literal-token-abc") }, "warning 不能泄露明文 token：\(result.warnings)")

        XCTAssertTrue(byName["Empty"]?.headers.isEmpty ?? false)
        XCTAssertTrue(result.warnings.contains { $0.contains("Empty") && $0.contains("没有 token") }, "\(result.warnings)")

        // disabled 的认证整块跳过：不写头也不报 warning
        XCTAssertTrue(byName["Disabled"]?.headers.isEmpty ?? false)
        XCTAssertFalse(result.warnings.contains { $0.contains("Disabled") }, "\(result.warnings)")
    }

    func testApiKeyAuthHeaderQueryAndPlaintext() throws {
        let result = parse("""
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "wrk_1", "_type": "workspace", "name": "Keys"},
            {"_id": "req_header", "_type": "request", "parentId": "wrk_1", "name": "H", "method": "GET",
             "url": "https://e.com/h", "authentication": {"type": "apikey", "key": "X-API-Key", "value": "{{ _.apiKey }}", "addTo": "header"}},
            {"_id": "req_query", "_type": "request", "parentId": "wrk_1", "name": "Q", "method": "GET",
             "url": "https://e.com/q", "authentication": {"type": "apikey", "key": "api_key", "value": "{{ _.apiKey }}", "addTo": "query"}},
            {"_id": "req_plain", "_type": "request", "parentId": "wrk_1", "name": "P", "method": "GET",
             "url": "https://e.com/p", "authentication": {"type": "apikey", "key": "X-Key", "value": "sk-live-plaintext", "addTo": "header"}},
            {"_id": "req_cookie", "_type": "request", "parentId": "wrk_1", "name": "C", "method": "GET",
             "url": "https://e.com/c", "authentication": {"type": "apikey", "key": "k", "value": "{{ _.k }}", "addTo": "cookie"}},
            {"_id": "req_missing", "_type": "request", "parentId": "wrk_1", "name": "M", "method": "GET",
             "url": "https://e.com/m", "authentication": {"type": "apikey", "key": "", "value": ""}}
          ]
        }
        """)
        let byName = Dictionary(uniqueKeysWithValues: result.requests.map { ($0.name, $0) })
        XCTAssertEqual(byName["H"]?.headers.map(\.key), ["X-API-Key"])
        XCTAssertEqual(byName["H"]?.headers.first?.value, "{{apiKey}}")
        XCTAssertEqual(byName["Q"]?.headers, [])
        XCTAssertEqual(byName["Q"]?.queryItems.map(\.key), ["api_key"])
        XCTAssertEqual(byName["Q"]?.queryItems.first?.value, "{{apiKey}}")
        XCTAssertTrue(byName["P"]?.headers.isEmpty ?? false)
        XCTAssertTrue(byName["P"]?.queryItems.isEmpty ?? false)
        XCTAssertFalse(result.warnings.contains { $0.contains("sk-live-plaintext") })
        XCTAssertTrue(result.warnings.contains { $0.contains("P") && $0.contains("apikey") && $0.contains("明文") }, "\(result.warnings)")
        XCTAssertTrue(byName["C"]?.headers.isEmpty ?? false)
        XCTAssertTrue(result.warnings.contains { $0.contains("C") && $0.contains("Cookie") }, "\(result.warnings)")
        XCTAssertTrue(result.warnings.contains { $0.contains("M") && $0.contains("缺少 key") }, "\(result.warnings)")
    }

    func testBasicUnsupportedAndOAuth2AuthOnlyWarnWithoutSecrets() throws {
        let result = parse("""
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "wrk_1", "_type": "workspace", "name": "Auths"},
            {"_id": "req_basic", "_type": "request", "parentId": "wrk_1", "name": "BasicReq", "method": "GET",
             "url": "https://e.com/basic", "authentication": {"type": "basic", "username": "alice-user", "password": "pw-secret-1"}},
            {"_id": "req_digest", "_type": "request", "parentId": "wrk_1", "name": "DigestReq", "method": "GET",
             "url": "https://e.com/digest", "authentication": {"type": "digest", "username": "bob", "password": "pw-secret-2"}},
            {"_id": "req_aws", "_type": "request", "parentId": "wrk_1", "name": "AwsReq", "method": "GET",
             "url": "https://e.com/aws", "authentication": {"type": "aws", "accessKeyId": "AKIA-PLACEHOLDER"}},
            {"_id": "req_oauth2", "_type": "request", "parentId": "wrk_1", "name": "OAuthReq", "method": "GET",
             "url": "https://e.com/oauth",
             "authentication": {
               "type": "oauth2",
               "grantType": "authorization_code",
               "authorizationUrl": "https://auth.example.com/authorize",
               "accessTokenUrl": "https://auth.example.com/token",
               "clientId": "cid-123",
               "clientSecret": "client-secret-value",
               "scope": "read write",
               "username": "oauth-user",
               "password": "oauth-password-value"
             }}
          ]
        }
        """)
        let byName = Dictionary(uniqueKeysWithValues: result.requests.map { ($0.name, $0) })
        for name in ["BasicReq", "DigestReq", "AwsReq", "OAuthReq"] {
            XCTAssertTrue(byName[name]?.headers.isEmpty ?? false, "\(name) 不该写入请求头")
            XCTAssertEqual(byName[name]?.auth, APIAuthRef.none, "认证只记引用，导入不猜测凭证")
        }
        XCTAssertTrue(result.warnings.contains { $0.contains("BasicReq") && $0.contains("basic") }, "\(result.warnings)")
        XCTAssertTrue(result.warnings.contains { $0.contains("DigestReq") && $0.contains("digest") }, "\(result.warnings)")
        XCTAssertTrue(result.warnings.contains { $0.contains("AwsReq") && $0.contains("aws") && $0.contains("暂不支持") }, "\(result.warnings)")
        XCTAssertTrue(
            result.warnings.contains {
                $0.contains("OAuthReq") && $0.contains("oauth2")
                    && $0.contains("grantType: authorization_code")
                    && $0.contains("https://auth.example.com/authorize")
                    && $0.contains("https://auth.example.com/token")
                    && $0.contains("clientId: cid-123")
                    && $0.contains("scope: read write")
            },
            "OAuth2 warning 应带非敏感配置摘要：\(result.warnings)"
        )
        // 敏感值绝不能出现在 warning 或结果的 JSON 里
        let encoded = try encodedText(result)
        for secret in ["pw-secret-1", "pw-secret-2", "client-secret-value", "oauth-password-value", "alice-user", "oauth-user"] {
            XCTAssertFalse(encoded.contains(secret), "导入结果泄露了敏感值 \(secret)")
        }
        XCTAssertFalse(result.warnings.contains { $0.contains("BasicReq") && $0.contains("pw-secret-1") })
    }

    // MARK: - 头部 / query 细节

    func testDisabledHeadersAndParametersIgnoredEmptyNamesSkipped() throws {
        let result = parse("""
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "wrk_1", "_type": "workspace", "name": "H"},
            {"_id": "req_1", "_type": "request", "parentId": "wrk_1", "name": "R", "method": "GET",
             "url": "https://e.com/r?inUrl=1",
             "parameters": [{"name": "", "value": "x"}, {"name": "keep", "value": "1"}],
             "headers": [{"name": "A", "value": "1"}, {"name": "", "value": "nope"}, {"name": "B", "value": "2", "disabled": true}]}
          ]
        }
        """)
        let request = try XCTUnwrap(result.requests.first)
        XCTAssertEqual(request.headers.map(\.key), ["A"])
        XCTAssertEqual(request.queryItems.map(\.key), ["keep"])
        XCTAssertEqual(request.url, "https://e.com/r?inUrl=1", "URL 原样保留（不拆 query）")
        XCTAssertTrue(result.warnings.isEmpty, "\(result.warnings)")
    }

    func testMethodMappingAndNameDefaults() throws {
        let result = parse("""
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "wrk_1", "_type": "workspace", "name": "Methods"},
            {"_id": "r1", "_type": "request", "parentId": "wrk_1", "name": "a", "method": "get", "url": "https://e.com/a"},
            {"_id": "r2", "_type": "request", "parentId": "wrk_1", "name": "b", "method": "POST", "url": "https://e.com/b"},
            {"_id": "r3", "_type": "request", "parentId": "wrk_1", "name": "c", "method": "put", "url": "https://e.com/c"},
            {"_id": "r4", "_type": "request", "parentId": "wrk_1", "name": "d", "method": "PATCH", "url": "https://e.com/d"},
            {"_id": "r5", "_type": "request", "parentId": "wrk_1", "name": "e", "method": "DELETE", "url": "https://e.com/e"},
            {"_id": "r6", "_type": "request", "parentId": "wrk_1", "name": "f", "method": "HEAD", "url": "https://e.com/f"},
            {"_id": "r7", "_type": "request", "parentId": "wrk_1", "name": "g", "method": "OPTIONS", "url": "https://e.com/g"},
            {"_id": "r8", "_type": "request", "parentId": "wrk_1", "name": "h", "method": "PURGE", "url": "https://e.com/h"},
            {"_id": "r9", "_type": "request", "parentId": "wrk_1", "name": "i", "url": "https://e.com/i"},
            {"_id": "r10", "_type": "request", "parentId": "wrk_1", "method": "POST", "url": "https://e.com/anon"},
            {"_id": "r11", "_type": "request", "parentId": "wrk_1", "name": "no-url", "method": "GET"}
          ]
        }
        """)
        XCTAssertEqual(result.requests.map(\.method), [.get, .post, .put, .patch, .delete, .head, .options, .get, .get, .post, .get])
        XCTAssertTrue(result.warnings.contains { $0.contains("PURGE") && $0.contains("GET") }, "\(result.warnings)")
        let anon = try XCTUnwrap(result.requests.first { $0.name == "POST https://e.com/anon" })
        XCTAssertEqual(anon.method, .post)
        XCTAssertTrue(result.warnings.contains { $0.contains("缺少名称") && $0.contains("POST https://e.com/anon") }, "\(result.warnings)")
        XCTAssertTrue(result.requests.contains { $0.name == "no-url" })
        XCTAssertTrue(result.warnings.contains { $0.contains("no-url") && $0.contains("没有 URL") }, "\(result.warnings)")
    }

    // MARK: - 未知资源 / 多个 workspace / 孤儿 / 循环

    func testUnknownResourceTypesAndNonObjectEntriesSkippedWithWarnings() throws {
        let result = parse("""
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "wrk_1", "_type": "workspace", "name": "Mixed"},
            {"_id": "jar_1", "_type": "cookie_jar", "name": "Jar"},
            {"_id": "jar_2", "_type": "cookie_jar", "name": "Jar 2"},
            {"_id": "spc_1", "_type": "api_spec", "name": "Spec"},
            {"_id": "uts_1", "_type": "unit_test_suite", "name": "Suite"},
            "junk-entry",
            42,
            {"_id": "req_1", "_type": "request", "parentId": "wrk_1", "name": "R", "method": "GET", "url": "https://e.com"}
          ]
        }
        """)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertEqual(result.requests.map(\.name), ["R"])
        XCTAssertTrue(result.warnings.contains { $0.contains("跳过 2 条不支持的资源类型「cookie_jar」") }, "\(result.warnings)")
        XCTAssertTrue(result.warnings.contains { $0.contains("跳过 1 条不支持的资源类型「api_spec」") }, "\(result.warnings)")
        XCTAssertTrue(result.warnings.contains { $0.contains("跳过 1 条不支持的资源类型「unit_test_suite」") }, "\(result.warnings)")
        XCTAssertTrue(result.warnings.contains { $0.contains("跳过 2 条无法识别的资源") }, "\(result.warnings)")
    }

    func testMultipleWorkspacesEachBecomesCollectionWithUniqueNames() throws {
        let result = parse("""
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "wrk_a", "_type": "workspace", "name": "Shop"},
            {"_id": "req_a", "_type": "request", "parentId": "wrk_a", "name": "A", "method": "GET", "url": "https://a.example.com"},
            {"_id": "wrk_b", "_type": "workspace", "name": "Shop"},
            {"_id": "req_b", "_type": "request", "parentId": "wrk_b", "name": "B", "method": "GET", "url": "https://b.example.com"},
            {"_id": "wrk_c", "_type": "workspace", "name": "Blog"},
            {"_id": "req_c", "_type": "request", "parentId": "wrk_c", "name": "C", "method": "GET", "url": "https://c.example.com"},
            {"_id": "req_orphan", "_type": "request", "name": "Orphan", "method": "GET", "url": "https://orphan.example.com"}
          ]
        }
        """)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertEqual(result.collections.map(\.name), ["Shop", "Shop 2", "Blog", "导入的 Insomnia"])
        XCTAssertEqual(result.collections[0].flattenedRequests().map(\.request.name), ["A"])
        XCTAssertEqual(result.collections[1].flattenedRequests().map(\.request.name), ["B"])
        XCTAssertEqual(result.collections[2].flattenedRequests().map(\.request.name), ["C"])
        XCTAssertEqual(result.collections[3].flattenedRequests().map(\.request.name), ["Orphan"])
        // 两个同名 workspace 的集合 id 不同
        XCTAssertNotEqual(result.collections[0].id, result.collections[1].id)
    }

    func testOrphanGroupsAndRequestsAttachToRootWithWarning() throws {
        let result = parse("""
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "wrk_1", "_type": "workspace", "name": "Solo"},
            {"_id": "fld_ok", "_type": "request_group", "parentId": "wrk_1", "name": "OK"},
            {"_id": "req_ok", "_type": "request", "parentId": "fld_ok", "name": "Inside", "method": "GET", "url": "https://e.com/inside"},
            {"_id": "fld_orphan", "_type": "request_group", "parentId": "fld_missing", "name": "OrphanFolder"},
            {"_id": "req_in_orphan", "_type": "request", "parentId": "fld_orphan", "name": "InOrphan", "method": "GET", "url": "https://e.com/in-orphan"},
            {"_id": "req_lost", "_type": "request", "parentId": "req_ok", "name": "Lost", "method": "GET", "url": "https://e.com/lost"}
          ]
        }
        """)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        let collection = try XCTUnwrap(result.collection)
        XCTAssertEqual(collection.name, "Solo")
        // 根上：fld_ok、fld_orphan（挂根）、req_lost（parentId 指向请求 → 挂根）
        let rootGroups = collection.items.compactMap(\.group?.name)
        XCTAssertEqual(rootGroups, ["OK", "OrphanFolder"])
        let rootRequests = collection.items.compactMap(\.request?.name)
        XCTAssertEqual(rootRequests, ["Lost"])
        XCTAssertEqual(collection.flattenedRequests().map(\.request.name), ["Inside", "InOrphan", "Lost"])
        XCTAssertTrue(result.warnings.contains { $0.contains("OrphanFolder") && $0.contains("找不到对应分组或工作区") }, "\(result.warnings)")
        XCTAssertTrue(result.warnings.contains { $0.contains("Lost") && $0.contains("找不到对应分组或工作区") }, "\(result.warnings)")
    }

    func testGroupCyclesAreBrokenAndAttachedToRoot() throws {
        let result = parse("""
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "wrk_1", "_type": "workspace", "name": "Cycle"},
            {"_id": "grp_a", "_type": "request_group", "parentId": "grp_b", "name": "A"},
            {"_id": "grp_b", "_type": "request_group", "parentId": "grp_a", "name": "B"},
            {"_id": "req_b", "_type": "request", "parentId": "grp_b", "name": "InB", "method": "GET", "url": "https://e.com/b"},
            {"_id": "grp_self", "_type": "request_group", "parentId": "grp_self", "name": "Self"}
          ]
        }
        """)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        let collection = try XCTUnwrap(result.collection)
        // A 先出现 → 作为根分组；B 挂在 A 下；Self 挂根（自身已在建组时被跳过）
        XCTAssertEqual(collection.items.compactMap(\.group?.name), ["A", "Self"])
        guard case .group(let a) = collection.items[0] else { return XCTFail("缺少 A 分组") }
        XCTAssertEqual(a.items.compactMap(\.group?.name), ["B"])
        XCTAssertEqual(a.flattenedRequests().map(\.request.name), ["InB"])
        XCTAssertTrue(result.warnings.contains { $0.contains("A") && $0.contains("引用链无法到达工作区") }, "\(result.warnings)")
        XCTAssertTrue(result.warnings.contains { $0.contains("Self") && $0.contains("循环引用") }, "\(result.warnings)")
        // 不挂死、每个分组只出现一次
        XCTAssertEqual(collection.flattenedRequests().count, 1)
    }

    func testDeepGroupNestingIsCappedWithWarning() {
        var json = "{\"_type\": \"export\", \"__export_format\": 4, \"resources\": [{\"_id\": \"wrk_1\", \"_type\": \"workspace\", \"name\": \"Deep\"},"
        let levels = InsomniaImporter.maxNestingDepth + 8
        for i in 0..<levels {
            let parent = i == 0 ? "wrk_1" : "g\(i - 1)"
            json += "{\"_id\": \"g\(i)\", \"_type\": \"request_group\", \"parentId\": \"\(parent)\", \"name\": \"F\(i)\"},"
        }
        json += "{\"_id\": \"req_leaf\", \"_type\": \"request\", \"parentId\": \"g\(levels - 1)\", \"name\": \"Leaf\", \"method\": \"GET\", \"url\": \"https://e.com/leaf\"}]}"
        let result = parse(json)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertTrue(result.requests.isEmpty)
        XCTAssertTrue(result.warnings.contains { $0.contains("嵌套超过 \(InsomniaImporter.maxNestingDepth) 层") }, "\(result.warnings)")
    }

    // MARK: - 环境

    func testEnvironmentsSkipPrivateAndBlankSensitiveValues() throws {
        let result = parse("""
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "wrk_1", "_type": "workspace", "name": "Env"},
            {"_id": "req_1", "_type": "request", "parentId": "wrk_1", "name": "R", "method": "GET", "url": "https://e.com"},
            {"_id": "env_base", "_type": "environment", "parentId": "wrk_1", "name": "Base Environment", "data": {}},
            {"_id": "env_dev", "_type": "environment", "parentId": "env_base", "name": "Dev", "data": {
              "baseUrl": "https://dev.example.com",
              "api_token": "tok-secret-1",
              "db_password": "pw-secret-2",
              "clientSecret": "cs-secret-3",
              "API_KEY": "key-secret-4",
              "apiHost": "plain-name",
              "nested": {"a": 1},
              "nothing": null,
              "templated": "{% uuid %}"
            }},
            {"_id": "env_private", "_type": "environment", "parentId": "wrk_1", "name": "Local Secrets", "isPrivate": true,
              "data": {"password": "private-secret-5"}},
            {"_id": "env_orphan", "_type": "environment", "name": "", "data": {"x": "1"}}
          ]
        }
        """)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertEqual(result.environments.map(\.name), ["Dev", "未命名环境"])
        let dev = try XCTUnwrap(result.environments.first)
        let byKey = Dictionary(uniqueKeysWithValues: dev.variables.map { ($0.key, $0) })
        XCTAssertEqual(byKey["baseUrl"]?.value, "https://dev.example.com")
        XCTAssertEqual(byKey["api_token"]?.value, "")
        XCTAssertEqual(byKey["db_password"]?.value, "")
        XCTAssertEqual(byKey["clientSecret"]?.value, "")
        XCTAssertEqual(byKey["API_KEY"]?.value, "")
        XCTAssertEqual(byKey["apiHost"]?.value, "plain-name", "键名不含敏感关键词的变量原样导入")
        XCTAssertEqual(byKey["nested"]?.value, "{\"a\":1}")
        XCTAssertNil(byKey["nothing"], "null 值跳过")
        XCTAssertEqual(byKey["templated"]?.value, "{% uuid %}")

        // secret 明文不能进结果 / warning
        let encoded = try encodedText(result)
        for secret in ["tok-secret-1", "pw-secret-2", "cs-secret-3", "key-secret-4", "private-secret-5"] {
            XCTAssertFalse(encoded.contains(secret), "导入结果泄露了敏感值 \(secret)")
        }
        XCTAssertTrue(result.warnings.contains { $0.contains("api_token") && $0.contains("疑似凭证") }, "\(result.warnings)")
        XCTAssertTrue(result.warnings.contains { $0.contains("Local Secrets") && $0.contains("isPrivate") }, "\(result.warnings)")
        XCTAssertTrue(result.warnings.contains { $0.contains("templated") && $0.contains("模板标签") }, "\(result.warnings)")
        XCTAssertTrue(result.warnings.contains { $0.contains("缺少名称") }, "\(result.warnings)")
    }

    func testEnvironmentsOfMultipleWorkspacesArePrefixedWithWorkspaceName() throws {
        let result = parse("""
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "wrk_a", "_type": "workspace", "name": "Shop"},
            {"_id": "req_a", "_type": "request", "parentId": "wrk_a", "name": "A", "method": "GET", "url": "https://a.example.com"},
            {"_id": "wrk_b", "_type": "workspace", "name": "Blog"},
            {"_id": "req_b", "_type": "request", "parentId": "wrk_b", "name": "B", "method": "GET", "url": "https://b.example.com"},
            {"_id": "env_a_base", "_type": "environment", "parentId": "wrk_a", "name": "Base Environment", "data": {"host": "https://a.example.com"}},
            {"_id": "env_a_dev", "_type": "environment", "parentId": "env_a_base", "name": "Dev", "data": {"host": "https://dev.a.example.com"}},
            {"_id": "env_b_base", "_type": "environment", "parentId": "wrk_b", "name": "Base Environment", "data": {"host": "https://b.example.com"}}
          ]
        }
        """)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertEqual(
            result.environments.map(\.name),
            ["Shop · Base Environment", "Shop · Dev", "Blog · Base Environment"]
        )
        XCTAssertEqual(result.environments[1].variables.map(\.key), ["host"])
        XCTAssertEqual(result.environments[1].variables.first?.value, "https://dev.a.example.com")
        XCTAssertEqual(result.environments[1].id, PostmanImporter.stableUUID("insomnia:environment:Shop · Dev"))
    }

    func testEnvironmentOnlyExportImportsWithoutCollections() throws {
        let result = parse("""
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "env_1", "_type": "environment", "name": "Staging", "data": {"baseUrl": "https://staging.example.com"}}
          ]
        }
        """)
        XCTAssertTrue(result.isSuccess, "只导环境也算成功：\(result.errors)")
        XCTAssertTrue(result.collections.isEmpty)
        XCTAssertEqual(result.environments.map(\.name), ["Staging"])
        XCTAssertEqual(result.environments.first?.variables.map(\.key), ["baseUrl"])
    }

    // MARK: - 脚本

    func testPureJavaScriptScriptsAreImportedAndInsomniaAPIScriptsSkipped() throws {
        let result = parse("""
        {
          "_type": "export", "__export_format": 4,
          "resources": [
            {"_id": "wrk_1", "_type": "workspace", "name": "Scripts"},
            {"_id": "req_pure", "_type": "request", "parentId": "wrk_1", "name": "Pure", "method": "GET",
             "url": "https://e.com/pure",
             "preRequestScript": "const ts = Date.now();\\r\\nrequest.setHeader('X-Ts', String(ts));",
             "afterResponseScript": "console.log(response.status);"},
            {"_id": "req_insomnia", "_type": "request", "parentId": "wrk_1", "name": "InsomniaAPI", "method": "GET",
             "url": "https://e.com/insomnia",
             "preRequestScript": "const id = insomnia.environment.get('id'); request.setHeader('X-Id', id);",
             "afterResponseScript": "const env = require('insomnia-environment'); console.log(env);"},
            {"_id": "req_modern", "_type": "request", "parentId": "wrk_1", "name": "EventScripts", "method": "GET",
             "url": "https://e.com/events",
             "preRequestScript": "console.log('top');",
             "events": [
               {"listen": "prerequest", "script": {"exec": ["const a = 1;", "console.log(a);"]}},
               {"listen": "test", "script": {"exec": ["console.log(response.status);"]}},
               {"listen": "bogus", "script": {"exec": ["noop();"]}}
             ]},
            {"_id": "req_plain_only", "_type": "request", "parentId": "wrk_1", "name": "NoScripts", "method": "GET",
             "url": "https://e.com/none", "preRequestScript": "", "afterResponseScript": null}
          ]
        }
        """)
        let byName = Dictionary(uniqueKeysWithValues: result.requests.map { ($0.name, $0) })

        let pure = try XCTUnwrap(byName["Pure"])
        XCTAssertEqual(pure.preRequestScript, "const ts = Date.now();\nrequest.setHeader('X-Ts', String(ts));")
        XCTAssertEqual(pure.postResponseScript, "console.log(response.status);")
        XCTAssertTrue(result.warnings.contains { $0.contains("Pure") && $0.contains("前置脚本已按原样导入") }, "\(result.warnings)")
        XCTAssertTrue(result.warnings.contains { $0.contains("Pure") && $0.contains("后置脚本已按原样导入") }, "\(result.warnings)")

        let blocked = try XCTUnwrap(byName["InsomniaAPI"])
        XCTAssertEqual(blocked.preRequestScript, "", "含 insomnia.* 的脚本不导入")
        XCTAssertEqual(blocked.postResponseScript, "", "含 require 的脚本不导入")
        XCTAssertTrue(result.warnings.contains { $0.contains("InsomniaAPI") && $0.contains("前置脚本用到了 Insomnia / Node 专属 API") }, "\(result.warnings)")
        XCTAssertTrue(result.warnings.contains { $0.contains("InsomniaAPI") && $0.contains("后置脚本用到了 Insomnia / Node 专属 API") }, "\(result.warnings)")

        let modern = try XCTUnwrap(byName["EventScripts"])
        XCTAssertEqual(modern.preRequestScript, "console.log('top');\n\nconst a = 1;\nconsole.log(a);")
        XCTAssertEqual(modern.postResponseScript, "console.log(response.status);")
        XCTAssertTrue(result.warnings.contains { $0.contains("bogus") }, "\(result.warnings)")

        let none = try XCTUnwrap(byName["NoScripts"])
        XCTAssertEqual(none.preRequestScript, "")
        XCTAssertEqual(none.postResponseScript, "")
        XCTAssertFalse(result.warnings.contains { $0.contains("NoScripts") }, "\(result.warnings)")
    }

    func testScriptAPIUsageDetection() {
        XCTAssertFalse(InsomniaImporter.usesInsomniaOnlyAPI("console.log(1);"))
        XCTAssertTrue(InsomniaImporter.usesInsomniaOnlyAPI("insomnia.variables.get('x')"))
        XCTAssertTrue(InsomniaImporter.usesInsomniaOnlyAPI("const lib = require('lodash');"))
        XCTAssertTrue(InsomniaImporter.usesInsomniaOnlyAPI("module.exports = function () {};"))
    }

    // MARK: - 稳定性 / 上限 / 落盘往返

    func testDeterministicResultAcrossRepeatedParses() {
        let first = parse(v4FullSample)
        let second = parse(v4FullSample)
        XCTAssertTrue(first.isSuccess)
        XCTAssertEqual(first, second, "同一份 Insomnia 导出重复解析应得到完全一致的结果（含全部 UUID）")
        XCTAssertEqual(first.requests.count, 3)
        XCTAssertEqual(Set(first.requests.map(\.id)).count, 3)
        XCTAssertEqual(first.requests[0].headers.first?.id, second.requests[0].headers.first?.id)
    }

    func testWarningLimitCapsOutput() {
        // 每条明文 bearer 请求都会生成一条不同的 warning（请求名不同）；超过上限后末尾补省略说明。
        var resources: [String] = ["{\"_id\": \"wrk_1\", \"_type\": \"workspace\", \"name\": \"Noisy\"}"]
        let count = InsomniaImporter.maxWarnings + 15
        for i in 0..<count {
            resources.append("{\"_id\": \"req_\(i)\", \"_type\": \"request\", \"parentId\": \"wrk_1\", \"name\": \"R\(i)\", \"method\": \"GET\", \"url\": \"https://e.com/\(i)\", \"authentication\": {\"type\": \"bearer\", \"token\": \"plain-\(i)\"}}")
        }
        let json = "{\"_type\": \"export\", \"__export_format\": 4, \"resources\": [\(resources.joined(separator: ","))]}"
        let result = parse(json)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertEqual(result.requests.count, count)
        XCTAssertEqual(result.warnings.count, InsomniaImporter.maxWarnings + 1)
        XCTAssertTrue(result.warnings.last?.contains("条警告未列出") ?? false, result.warnings.last ?? "")
    }

    func testImportedResultRoundTripsThroughProjectStore() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-insomnia-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let result = parse(v4FullSample)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        for collection in result.collections {
            try store.save(collection: collection)
        }
        for environment in result.environments {
            try store.save(environment: environment)
        }

        var reloaded = try ProjectStore.loadProject(at: root)
        let collections = reloaded.listCollections()
        XCTAssertEqual(collections.map(\.name), ["Shop API"])
        XCTAssertEqual(collections.first?.flattenedRequests().map(\.request), result.requests)
        let environments = reloaded.listEnvironments()
        XCTAssertEqual(environments.map(\.name), ["Staging"])
        XCTAssertEqual(environments.first?.variables.map(\.key), ["baseUrl", "debug", "pageSize"])
        XCTAssertEqual(environments.first?.variables.map(\.value), ["https://staging.example.com", "true", "25"])
    }
}

