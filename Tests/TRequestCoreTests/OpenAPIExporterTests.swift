import XCTest
@testable import TRequestCore

/// `OpenAPIExporter`：导出结构、参数 / 请求体映射、敏感信息不导出、多主机、冲突与「导出 → 回读」往返。
final class OpenAPIExporterTests: XCTestCase {

    // MARK: 夹具

    private func makeCollections() -> [CollectionGroup] {
        let users = CollectionGroup(name: "users", items: [
            .request(APIRequest(
                name: "List users",
                method: .get,
                url: "https://api.example.com/users",
                queryItems: [
                    KeyValueItem(key: "page", value: "1"),
                    KeyValueItem(key: "q", value: ""),
                    KeyValueItem(key: "disabled", value: "x", enabled: false)
                ],
                headers: [
                    KeyValueItem(key: "X-Trace", value: "t-1"),
                    KeyValueItem(key: "Accept", value: "application/json")
                ]
            )),
            .request(APIRequest(
                name: "Get user",
                method: .get,
                url: "https://api.example.com/users/{{userId}}",
                headers: [KeyValueItem(key: "X-Trace", value: "{{trace}}")]
            )),
            .request(APIRequest(
                name: "Create user",
                method: .post,
                url: "https://api.example.com/users",
                body: .raw(text: #"{"name":"Ada","age":36,"tags":["a"],"active":true}"#, contentType: "application/json")
            )),
            .request(APIRequest(
                name: "Update user",
                method: .put,
                url: "https://api.example.com/users/{{userId}}",
                body: .raw(text: #"{"name":"{{name}}"}"#, contentType: "application/json")
            )),
            .request(APIRequest(
                name: "Delete user",
                method: .delete,
                url: "https://api.example.com/users/{{userId}}"
            ))
        ])
        let forms = CollectionGroup(name: "forms", items: [
            .request(APIRequest(
                name: "Login",
                method: .post,
                url: "https://api.example.com/login",
                body: .formUrlEncoded([
                    KeyValueItem(key: "username", value: "alice"),
                    KeyValueItem(key: "remember", value: "")
                ])
            )),
            .request(APIRequest(
                name: "Upload",
                method: .post,
                url: "https://api.example.com/upload",
                body: .multipart([
                    .text(name: "caption", value: "hi"),
                    .file(name: "file", path: "/tmp/a.png", contentType: "image/png")
                ])
            )),
            .request(APIRequest(
                name: "Raw text",
                method: .post,
                url: "https://api.example.com/raw",
                body: .raw(text: "hello\nworld", contentType: "text/plain")
            )),
            .group(CollectionGroup(name: "nested", items: [
                .request(APIRequest(name: "Nested ping", method: .get, url: "https://api.example.com/nested/ping"))
            ]))
        ])
        return [users, forms]
    }

    private func exportedDocument(_ result: OpenAPIExportResult) -> OpenAPIValue? {
        let parsed = OpenAPIJSON.parse(result.json)
        XCTAssertNil(parsed.error, "导出的 JSON 必须合法：\(parsed.error ?? "")")
        return parsed.value
    }

    // MARK: 结构

    func testExportDocumentStructure() {
        let result = OpenAPIExporter.export(collections: makeCollections(), title: "Demo API", version: "2.0.1")
        XCTAssertEqual(result.operationCount, 9)
        XCTAssertTrue(result.json.hasSuffix("\n"))
        let doc = exportedDocument(result)
        XCTAssertEqual(doc?.string("openapi"), "3.0.3")
        XCTAssertEqual(doc?.member("info")?.string("title"), "Demo API")
        XCTAssertEqual(doc?.member("info")?.string("version"), "2.0.1")
        XCTAssertEqual(doc?.array("servers")?.first?.string("url"), "https://api.example.com")
        XCTAssertEqual(result.tagNames, ["users", "forms", "nested"])
        XCTAssertEqual(doc?.array("tags")?.compactMap { $0.string("name") }, ["users", "forms", "nested"])

        let paths = doc?.object("paths")?.map(\.key)
        XCTAssertEqual(paths, ["/users", "/users/{userId}", "/login", "/upload", "/raw", "/nested/ping"])

        let listOp = doc?.member("paths")?.member("/users")?.member("get")
        XCTAssertEqual(listOp?.string("summary"), "List users")
        XCTAssertEqual(listOp?.array("tags"), [.string("users")])
        XCTAssertEqual(listOp?.member("responses")?.member("200")?.string("description"), "OK")
        XCTAssertTrue(result.warnings.contains { $0.contains("multipart 文件字段「file」") })

        // 单集合导出：标题默认用集合名
        let single = OpenAPIExporter.export(collection: makeCollections()[0])
        XCTAssertEqual(exportedDocument(single)?.member("info")?.string("title"), "users")
        XCTAssertEqual(single.operationCount, 5)
    }

    func testExportedParametersAndPathTemplates() {
        let result = OpenAPIExporter.export(collections: makeCollections())
        let doc = exportedDocument(result)

        // GET /users：query 参数（page 有值、q 空值无 example、disabled 不导出）+ header 参数
        let listParams = doc?.member("paths")?.member("/users")?.member("get")?.array("parameters") ?? []
        let queryParams = listParams.filter { $0.string("in") == "query" }
        XCTAssertEqual(queryParams.map { $0.string("name") ?? "" }, ["page", "q"])
        XCTAssertEqual(queryParams[0].string("example"), "1")
        XCTAssertNil(queryParams[1].member("example"))
        let headerParams = listParams.filter { $0.string("in") == "header" }
        XCTAssertEqual(headerParams.map { $0.string("name") ?? "" }, ["X-Trace", "Accept"])
        XCTAssertEqual(headerParams[0].string("example"), "t-1")
        XCTAssertEqual(headerParams[1].string("example"), "application/json")

        // /users/{userId}：path 参数必填，三个方法共用
        let userPath = doc?.member("paths")?.member("/users/{userId}")
        for method in ["get", "put", "delete"] {
            let pathParams = userPath?.member(method)?.array("parameters")?.filter { $0.string("in") == "path" } ?? []
            XCTAssertEqual(pathParams.count, 1, "\(method) 应有 1 个 path 参数")
            XCTAssertEqual(pathParams.first?.string("name"), "userId")
            XCTAssertEqual(pathParams.first?.bool("required"), true)
            XCTAssertEqual(pathParams.first?.member("schema")?.string("type"), "string")
        }
        // 占位符 header 值保留
        let getHeaders = userPath?.member("get")?.array("parameters")?.filter { $0.string("in") == "header" } ?? []
        XCTAssertEqual(getHeaders.first?.string("example"), "{{trace}}")
    }

    func testExportedRequestBodyShapes() {
        let result = OpenAPIExporter.export(collections: makeCollections())
        let doc = exportedDocument(result)
        let paths = doc?.member("paths")

        // JSON 请求体：schema 从示例反推 + example 原值
        let createBody = paths?.member("/users")?.member("post")?.member("requestBody")?.member("content")?.member("application/json")
        XCTAssertEqual(createBody?.member("schema")?.string("type"), "object")
        let props = createBody?.member("schema")?.object("properties")?.map(\.key)
        XCTAssertEqual(props, ["name", "age", "tags", "active"])
        XCTAssertEqual(createBody?.member("schema")?.member("properties")?.member("age")?.string("type"), "integer")
        XCTAssertEqual(createBody?.member("schema")?.member("properties")?.member("tags")?.member("items")?.string("type"), "string")
        XCTAssertEqual(createBody?.member("schema")?.member("properties")?.member("active")?.string("type"), "boolean")
        XCTAssertEqual(createBody?.member("example")?.string("name"), "Ada")

        // 表单
        let loginContent = paths?.member("/login")?.member("post")?.member("requestBody")?.member("content")
        let loginProps = loginContent?.member("application/x-www-form-urlencoded")?.member("schema")?.object("properties")
        XCTAssertEqual(loginProps?.map(\.key), ["username", "remember"])
        XCTAssertEqual(loginProps?.first?.value.member("example"), .string("alice"))

        // multipart：文本字段 example + 文件字段 binary 占位
        let uploadProps = paths?.member("/upload")?.member("post")?.member("requestBody")?.member("content")?
            .member("multipart/form-data")?.member("schema")?.object("properties")
        XCTAssertEqual(uploadProps?.map(\.key), ["caption", "file"])
        XCTAssertEqual(uploadProps?.first?.value.member("example"), .string("hi"))
        XCTAssertEqual(uploadProps?.last?.value.string("format"), "binary")

        // 纯文本 raw：schema string + example 原文
        let rawContent = paths?.member("/raw")?.member("post")?.member("requestBody")?.member("content")?.member("text/plain")
        XCTAssertEqual(rawContent?.member("schema")?.string("type"), "string")
        XCTAssertEqual(rawContent?.member("example"), .string("hello\nworld"))
    }

    // MARK: 敏感信息 / 凭据不导出

    func testSensitiveHeadersAndValuesAreNeverExported() {
        let collection = CollectionGroup(name: "secure", items: [
            .request(APIRequest(
                name: "Secret request",
                method: .post,
                url: "https://api.example.com/secret",
                queryItems: [
                    KeyValueItem(key: "api_key", value: "realsecret"),
                    KeyValueItem(key: "token", value: "{{token}}"),
                    KeyValueItem(key: "page", value: "1")
                ],
                headers: [
                    KeyValueItem(key: "Authorization", value: "Bearer abc.def"),
                    KeyValueItem(key: "Cookie", value: "sid=123"),
                    KeyValueItem(key: "X-Trace", value: "ok")
                ],
                body: .formUrlEncoded([
                    KeyValueItem(key: "password", value: "hunter2"),
                    KeyValueItem(key: "username", value: "alice")
                ])
            ))
        ])
        let result = OpenAPIExporter.export(collections: [collection])
        XCTAssertFalse(result.json.contains("realsecret"))
        XCTAssertFalse(result.json.contains("Bearer abc.def"))
        XCTAssertFalse(result.json.contains("hunter2"))
        XCTAssertFalse(result.json.contains("sid=123"))
        XCTAssertTrue(result.json.contains("{{token}}"), "占位符不是真实凭证，应保留")
        XCTAssertTrue(result.warnings.contains { $0.contains("已跳过敏感请求头「Authorization」") })
        XCTAssertTrue(result.warnings.contains { $0.contains("已跳过敏感请求头「Cookie」") })
        XCTAssertTrue(result.warnings.contains { $0.contains("查询参数「api_key」的值疑似敏感") })
        XCTAssertTrue(result.warnings.contains { $0.contains("表单字段「password」的值疑似敏感") })

        // 回读：敏感值变成空，占位符与普通值保留
        XCTAssertTrue(result.warnings.contains { $0.contains("已跳过敏感请求头") })
        let reimported = OpenAPIImporter.importSpec(result.json)
        let request = reimported.collections.first?.flattenedRequests().first?.request
        XCTAssertEqual(request?.queryItems.map(\.key), ["api_key", "token", "page"])
        XCTAssertEqual(request?.queryItems.map(\.value), ["", "{{token}}", "1"])
        XCTAssertEqual(request?.headers.map(\.key), ["X-Trace"])
    }

    // MARK: 往返

    func testRoundTripExportImportPreservesMethodsPathsParamsBodiesAndTags() {
        let collections = makeCollections()
        let export = OpenAPIExporter.export(collections: collections, title: "Roundtrip", version: "9.9")
        let reimported = OpenAPIImporter.importSpec(export.json)
        XCTAssertTrue(reimported.isSuccess, "\(reimported.errors)")
        XCTAssertEqual(reimported.title, "Roundtrip")
        XCTAssertEqual(reimported.version, "9.9")

        // 分组（tags）与顺序
        XCTAssertEqual(reimported.collections.map(\.name), ["users", "forms", "nested"])
        XCTAssertEqual(reimported.collections.map { $0.flattenedRequests().count }, [5, 3, 1])

        func find(_ name: String) -> APIRequest? {
            reimported.collections.flatMap { $0.flattenedRequests() }.map(\.request).first { $0.name == name }
        }

        // 方法 + URL
        XCTAssertEqual(find("List users")?.method, .get)
        XCTAssertEqual(find("List users")?.url, "https://api.example.com/users")
        XCTAssertEqual(find("Get user")?.url, "https://api.example.com/users/{{userId}}")
        XCTAssertEqual(find("Create user")?.method, .post)
        XCTAssertEqual(find("Update user")?.method, .put)
        XCTAssertEqual(find("Delete user")?.method, .delete)
        XCTAssertEqual(find("Delete user")?.url, "https://api.example.com/users/{{userId}}")
        XCTAssertEqual(find("Nested ping")?.url, "https://api.example.com/nested/ping")

        // query / header 参数
        let list = find("List users")
        XCTAssertEqual(list?.queryItems.map(\.key), ["page", "q"])
        XCTAssertEqual(list?.queryItems.map(\.value), ["1", ""])
        XCTAssertEqual(list?.headers.map(\.key), ["X-Trace", "Accept"])
        XCTAssertEqual(list?.headers.map(\.value), ["t-1", "application/json"])
        let get = find("Get user")
        XCTAssertEqual(get?.headers.map(\.value), ["{{trace}}"])

        // JSON 请求体（值一致）
        let create = find("Create user")
        guard case .raw(let createText, let createType)? = create?.body else { return XCTFail("Create user 应有 JSON 请求体") }
        XCTAssertEqual(createType, "application/json")
        XCTAssertEqual(OpenAPIJSON.parse(createText).value, OpenAPIJSON.parse(#"{"name":"Ada","age":36,"tags":["a"],"active":true}"#).value)

        let update = find("Update user")
        guard case .raw(let updateText, let updateType)? = update?.body else { return XCTFail("Update user 应有 JSON 请求体") }
        XCTAssertEqual(updateType, "application/json")
        XCTAssertEqual(OpenAPIJSON.parse(updateText).value, OpenAPIJSON.parse(#"{"name":"{{name}}"}"#).value)

        // 表单
        let login = find("Login")
        guard case .formUrlEncoded(let formItems)? = login?.body else { return XCTFail("Login 应是表单") }
        XCTAssertEqual(formItems.map(\.key), ["username", "remember"])
        XCTAssertEqual(formItems.map(\.value), ["alice", ""])

        // multipart：文本字段值保留，文件字段恢复为「空路径待填」
        let upload = find("Upload")
        guard case .multipart(let parts)? = upload?.body else { return XCTFail("Upload 应是 multipart") }
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts[0], .text(name: "caption", value: "hi"))
        XCTAssertEqual(parts[1], .file(name: "file", path: "", contentType: nil))

        // raw 文本
        XCTAssertEqual(find("Raw text")?.body, .raw(text: "hello\nworld", contentType: "text/plain"))

        // 没有请求体
        XCTAssertEqual(find("Delete user")?.body, RequestBody.none)
        XCTAssertEqual(find("Nested ping")?.body, RequestBody.none)
    }

    func testRoundTripKeepsTemplateJSONBodyThatIsNotValidJSON() {
        let collection = CollectionGroup(name: "templated", items: [
            .request(APIRequest(
                name: "Count",
                method: .post,
                url: "https://api.example.com/count",
                body: .raw(text: #"{"count": {{count}}, "name": "x"}"#, contentType: "application/json")
            ))
        ])
        let export = OpenAPIExporter.export(collections: [collection])
        let content = exportedDocument(export)?.member("paths")?.member("/count")?.member("post")?
            .member("requestBody")?.member("content")?.member("application/json")
        XCTAssertEqual(content?.member("schema")?.string("type"), "string")
        XCTAssertEqual(content?.member("example"), .string(#"{"count": {{count}}, "name": "x"}"#))

        let reimported = OpenAPIImporter.importSpec(export.json)
        let body = reimported.collections.first?.flattenedRequests().first?.request.body
        XCTAssertEqual(body, .raw(text: #"{"count": {{count}}, "name": "x"}"#, contentType: "application/json"))
    }

    func testRoundTripBinaryBodyAndRelativePathWithoutServers() {
        let binaryCollection = CollectionGroup(name: "misc", items: [
            .request(APIRequest(name: "Bin", method: .post, url: "https://api.example.com/bin", body: .binary(base64: ""))),
            .request(APIRequest(name: "Bin with data", method: .post, url: "https://api.example.com/bin2", body: .binary(base64: "AQID")))
        ])
        let export = OpenAPIExporter.export(collections: [binaryCollection])
        let doc = exportedDocument(export)
        XCTAssertEqual(doc?.member("paths")?.member("/bin")?.member("post")?.member("requestBody")?
            .member("content")?.member("application/octet-stream")?.member("schema")?.string("format"), "binary")
        XCTAssertTrue(export.warnings.contains { $0.contains("二进制请求体内容无法写入 OpenAPI") })

        let reimported = OpenAPIImporter.importSpec(export.json)
        XCTAssertTrue(reimported.isSuccess, "\(reimported.errors)")
        let requests = reimported.collections.flatMap { $0.flattenedRequests() }.map(\.request)
        XCTAssertEqual(requests.first { $0.name == "Bin" }?.body, .binary(base64: ""))
        // 有内容的二进制无法表达 → 回读为空占位（已 warning）
        XCTAssertEqual(requests.first { $0.name == "Bin with data" }?.body, .binary(base64: ""))

        // 只有相对路径的集合：导出没有 servers，回读仍是相对路径
        let relativeCollection = CollectionGroup(name: "rel", items: [
            .request(APIRequest(name: "Relative", method: .get, url: "/health"))
        ])
        let relativeExport = OpenAPIExporter.export(collections: [relativeCollection])
        XCTAssertNil(exportedDocument(relativeExport)?.member("servers"))
        let relativeImport = OpenAPIImporter.importSpec(relativeExport.json)
        XCTAssertTrue(relativeImport.isSuccess, "\(relativeImport.errors)")
        XCTAssertEqual(relativeImport.collections.first?.flattenedRequests().first?.request.url, "/health")
    }

    // MARK: 多主机 / 冲突 / 跳过

    func testDifferentOriginsUseOperationServersAndSurviveRoundTrip() {
        let collection = CollectionGroup(name: "mixed", items: [
            .request(APIRequest(name: "Main one", method: .get, url: "https://main.example.com/a")),
            .request(APIRequest(name: "Main two", method: .get, url: "https://main.example.com/b")),
            .request(APIRequest(name: "Other", method: .get, url: "http://other.example.com:8080/c"))
        ])
        let export = OpenAPIExporter.export(collections: [collection])
        let doc = exportedDocument(export)
        XCTAssertEqual(doc?.array("servers")?.first?.string("url"), "https://main.example.com")
        let otherOp = doc?.member("paths")?.member("/c")?.member("get")
        XCTAssertEqual(otherOp?.array("servers")?.first?.string("url"), "http://other.example.com:8080")
        XCTAssertTrue(export.warnings.contains { $0.contains("operation.servers") })

        let reimported = OpenAPIImporter.importSpec(export.json)
        XCTAssertTrue(reimported.isSuccess, "\(reimported.errors)")
        let requests = reimported.collections.flatMap { $0.flattenedRequests() }.map(\.request)
        XCTAssertEqual(requests.first { $0.name == "Main one" }?.url, "https://main.example.com/a")
        XCTAssertEqual(requests.first { $0.name == "Other" }?.url, "http://other.example.com:8080/c")
    }

    func testPathWithSamePathDifferentMethodsMergesAndDuplicateMethodWarns() {
        let first = CollectionGroup(name: "first", items: [
            .request(APIRequest(name: "Get item", method: .get, url: "https://api.example.com/items")),
            .request(APIRequest(name: "Create item", method: .post, url: "https://api.example.com/items"))
        ])
        let second = CollectionGroup(name: "second", items: [
            .request(APIRequest(name: "Duplicate get", method: .get, url: "https://api.example.com/items")),
            .request(APIRequest(name: "Delete item", method: .delete, url: "https://api.example.com/items"))
        ])
        let export = OpenAPIExporter.export(collections: [first, second])
        XCTAssertEqual(export.operationCount, 3)
        XCTAssertTrue(export.warnings.contains { $0.contains("路径「/items」的 GET 已存在") })
        let pathItem = exportedDocument(export)?.member("paths")?.member("/items")
        XCTAssertEqual(pathItem?.objectMembers?.map(\.key), ["get", "post", "delete"])
        XCTAssertEqual(pathItem?.member("get")?.string("summary"), "Get item")
    }

    func testUnsupportedOrEmptyURLsAreSkippedWithWarnings() {
        let collection = CollectionGroup(name: "bad", items: [
            .request(APIRequest(name: "Empty", method: .get, url: "")),
            .request(APIRequest(name: "FTP", method: .get, url: "ftp://example.com/file")),
            .request(APIRequest(name: "No scheme", method: .get, url: "example.com/path")),
            .request(APIRequest(name: "OK", method: .get, url: "https://api.example.com/ok"))
        ])
        let export = OpenAPIExporter.export(collections: [collection])
        XCTAssertEqual(export.operationCount, 1)
        XCTAssertTrue(export.warnings.contains { $0.contains("请求「Empty」没有 URL") })
        XCTAssertTrue(export.warnings.contains { $0.contains("请求「FTP」的 URL") })
        XCTAssertTrue(export.warnings.contains { $0.contains("请求「No scheme」的 URL") })
        XCTAssertEqual(exportedDocument(export)?.object("paths")?.map(\.key), ["/ok"])
    }

    func testQueryEmbeddedInURLIsExportedAndRoundTrips() {
        let collection = CollectionGroup(name: "urlquery", items: [
            .request(APIRequest(
                name: "Search",
                method: .get,
                url: "https://api.example.com/search?term=swift&limit=5",
                queryItems: [KeyValueItem(key: "extra", value: "yes")]
            ))
        ])
        let export = OpenAPIExporter.export(collections: [collection])
        let params = exportedDocument(export)?.member("paths")?.member("/search")?.member("get")?.array("parameters") ?? []
        XCTAssertEqual(params.map { $0.string("name") ?? "" }, ["extra", "term", "limit"])
        XCTAssertEqual(params.map { $0.string("example") ?? "" }, ["yes", "swift", "5"])

        let reimported = OpenAPIImporter.importSpec(export.json)
        let request = reimported.collections.first?.flattenedRequests().first?.request
        XCTAssertEqual(request?.url, "https://api.example.com/search")
        XCTAssertEqual(request?.queryItems.map(\.key), ["extra", "term", "limit"])
        XCTAssertEqual(request?.queryItems.map(\.value), ["yes", "swift", "5"])
    }

    func testExportHandlesEmptyCollections() {
        let export = OpenAPIExporter.export(collections: [])
        XCTAssertEqual(export.operationCount, 0)
        XCTAssertTrue(export.warnings.isEmpty)
        let doc = exportedDocument(export)
        XCTAssertEqual(doc?.string("openapi"), "3.0.3")
        XCTAssertEqual(doc?.object("paths")?.count, 0)
        XCTAssertNil(doc?.member("servers"))
        XCTAssertNil(doc?.member("tags"))
    }

    func testUnicodeAndSpecialCharactersSurviveRoundTrip() {
        let collection = CollectionGroup(name: "中文分组", items: [
            .request(APIRequest(
                name: "查询 \"用户\"\\路径",
                method: .get,
                url: "https://api.example.com/中文",
                queryItems: [KeyValueItem(key: "关键字", value: "值 with space")],
                headers: [KeyValueItem(key: "X-Note", value: "行1")],
                body: .raw(text: "{\"title\":\"你好\\n世界\"}", contentType: "application/json")
            ))
        ])
        let export = OpenAPIExporter.export(collections: [collection])
        XCTAssertTrue(export.warnings.isEmpty, "\(export.warnings)")
        let reimported = OpenAPIImporter.importSpec(export.json)
        XCTAssertTrue(reimported.isSuccess, "\(reimported.errors)")
        XCTAssertEqual(reimported.collections.map(\.name), ["中文分组"])
        let request = reimported.collections.first?.flattenedRequests().first?.request
        XCTAssertEqual(request?.name, "查询 \"用户\"\\路径")
        XCTAssertEqual(request?.url, "https://api.example.com/中文")
        XCTAssertEqual(request?.queryItems.map(\.key), ["关键字"])
        XCTAssertEqual(request?.queryItems.map(\.value), ["值 with space"])
        guard case .raw(let text, _)? = request?.body else { return XCTFail("应有 JSON 请求体") }
        XCTAssertEqual(OpenAPIJSON.parse(text).value?.string("title"), "你好\n世界")
    }
}
