import XCTest
@testable import TRequestCore

/// GraphQL 第一版（Core）：模型 Codable / body 编码 + 插值 / RequestPreparer 接线 / 响应解析 / 本地 HTTP 集成。
final class GraphQLTests: XCTestCase {

    private func jsonObject(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func makeTemporaryDirectory(_ label: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-graphql-tests-\(label)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - 模型：GraphQLRequest Codable

    func testGraphQLRequestDefaults() {
        let graphQL = GraphQLRequest()
        XCTAssertEqual(graphQL.query, "")
        XCTAssertEqual(graphQL.variables, "")
        XCTAssertEqual(graphQL.operationName, "")
    }

    func testGraphQLRequestRoundtrip() throws {
        let graphQL = GraphQLRequest(
            query: "query Hero($ep: Episode!) { hero(episode: $ep) { name } }",
            variables: "{\"ep\": \"JEDI\"}",
            operationName: "Hero"
        )
        let data = try JSONCoding.encode(graphQL)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"variables\""), text)
        XCTAssertTrue(text.contains("\"operationName\""), text)
        let decoded = try JSONCoding.decode(GraphQLRequest.self, from: data)
        XCTAssertEqual(decoded, graphQL)
    }

    func testGraphQLRequestEncodingOmitsEmptyOptionalFields() throws {
        let data = try JSONCoding.encode(GraphQLRequest(query: "{ viewer { login } }"))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("\"variables\""), text)
        XCTAssertFalse(text.contains("\"operationName\""), text)
        XCTAssertTrue(text.contains("\"query\""), text)
    }

    func testGraphQLRequestDecodeToleratesMissingAndBadTypes() throws {
        let json = "{\"query\": 123, \"variables\": [1, 2], \"operationName\": {\"x\": 1}, \"unknown\": true}"
        let decoded = try JSONCoding.decode(GraphQLRequest.self, from: Data(json.utf8))
        XCTAssertEqual(decoded, GraphQLRequest())
        let partial = try JSONCoding.decode(GraphQLRequest.self, from: Data("{\"query\": \"{ a }\"}".utf8))
        XCTAssertEqual(partial, GraphQLRequest(query: "{ a }"))
    }

    // MARK: - 模型：APIRequest.graphQL

    func testAPIRequestWithoutGraphQLOmitsKey() throws {
        let request = APIRequest(name: "r", method: .post, url: "https://api.test/x")
        XCTAssertNil(request.graphQL)
        XCTAssertFalse(request.isGraphQL)
        let text = String(decoding: try JSONCoding.encode(request), as: UTF8.self)
        XCTAssertFalse(text.contains("graphQL"), "graphQL 为 nil 时不写键（旧 JSON 字节不变）：\(text)")
    }

    func testAPIRequestGraphQLRoundtrip() throws {
        let graphQL = GraphQLRequest(
            query: "mutation Login($email: String!) { login(email: $email) { token } }",
            variables: "{\"email\": \"a@b.c\"}",
            operationName: "Login"
        )
        let request = APIRequest(
            name: "登录",
            method: .post,
            url: "https://api.test/graphql",
            graphQL: graphQL
        )
        XCTAssertTrue(request.isGraphQL)
        let data = try JSONCoding.encode(request)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"graphQL\""), text)
        let decoded = try JSONCoding.decode(APIRequest.self, from: data)
        XCTAssertEqual(decoded.graphQL, graphQL)
        XCTAssertEqual(decoded, request)
    }

    func testAPIRequestDecodeGraphQLBadTypeFallsBackToNil() throws {
        for bad in ["\"not-an-object\"", "123", "[{\"query\": \"x\"}]", "true"] {
            let json = """
            {"id":"\(UUID().uuidString)","name":"r","method":"POST","url":"https://api.test/graphql",
             "queryItems":[],"headers":[],"body":{"type":"none"},"auth":{"type":"none"},"graphQL":\(bad)}
            """
            let decoded = try JSONCoding.decode(APIRequest.self, from: Data(json.utf8))
            XCTAssertNil(decoded.graphQL, "坏类型 graphQL=\(bad) 应回退 nil")
            XCTAssertFalse(decoded.isGraphQL)
        }
    }

    func testAPIRequestDecodeGraphQLObjectWithBadFieldsTolerates() throws {
        let json = """
        {"id":"\(UUID().uuidString)","name":"r","method":"POST","url":"https://api.test/graphql",
         "queryItems":[],"headers":[],"body":{"type":"none"},"auth":{"type":"none"},
         "graphQL":{"query":42,"variables":{"a":1},"operationName":null}}
        """
        let decoded = try JSONCoding.decode(APIRequest.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.graphQL, GraphQLRequest(query: "", variables: "", operationName: ""))
        XCTAssertTrue(decoded.isGraphQL)
    }

    // MARK: - body 编码（GraphQLRequestPreparer）

    func testMakeBodyBuildsStandardJSONWithEscaping() throws {
        let graphQL = GraphQLRequest(
            query: "query Q($s: String!) {\n  echo(s: $s) # 中文 \"引号\" \\ 反斜杠 \t tab\n}",
            variables: "{\n  \"s\": \"line1\\nline2\",\n  \"n\": 1.50\n}",
            operationName: "Q"
        )
        let built = try GraphQLRequestPreparer.makeBody(graphQL, variables: [:])
        XCTAssertEqual(built.contentType, "application/json")
        let object = try jsonObject(built.body)
        XCTAssertEqual(Set(object.keys), ["query", "variables", "operationName"])
        XCTAssertEqual(object["query"] as? String, graphQL.query)
        XCTAssertEqual(object["operationName"] as? String, "Q")
        let variables = try XCTUnwrap(object["variables"] as? [String: Any])
        XCTAssertEqual(variables["s"] as? String, "line1\nline2")
        // 原文数字写法 1.50 经 minify 保留
        let text = String(decoding: built.body, as: UTF8.self)
        XCTAssertTrue(text.contains("\"n\":1.50"), text)
        // 控制字符必须转义成合法 JSON，body 可被 JSON 解析（上面 jsonObject 已解析）；原始换行不应出现在字符串外
        let reparsed = try JSONSerialization.jsonObject(with: built.body, options: [.fragmentsAllowed])
        XCTAssertNotNil(reparsed as? [String: Any])
    }

    func testMakeBodyOmitsEmptyOrWhitespaceOperationName() throws {
        for name in ["", "   ", "\n\t"] {
            let built = try GraphQLRequestPreparer.makeBody(
                GraphQLRequest(query: "{ a }", variables: "{}", operationName: name),
                variables: [:]
            )
            let object = try jsonObject(built.body)
            XCTAssertNil(object["operationName"], "空 / 纯空白 operationName 应省略键：\(name.debugDescription)")
            XCTAssertEqual(Set(object.keys), ["query", "variables"])
        }
    }

    func testMakeBodyEmptyOrNullVariablesBecomesEmptyObject() throws {
        for raw in ["", "   ", "\n", "null", " null "] {
            let built = try GraphQLRequestPreparer.makeBody(
                GraphQLRequest(query: "{ a }", variables: raw),
                variables: [:]
            )
            let object = try jsonObject(built.body)
            let variables = try XCTUnwrap(object["variables"] as? [String: Any])
            XCTAssertTrue(variables.isEmpty, "\(raw.debugDescription) → {}")
            let text = String(decoding: built.body, as: UTF8.self)
            XCTAssertTrue(text.contains("\"variables\":{}"), text)
        }
    }

    func testMakeBodyInvalidVariablesJSONThrows() {
        let graphQL = GraphQLRequest(query: "{ a }", variables: "{\"id\": }")
        XCTAssertThrowsError(try GraphQLRequestPreparer.makeBody(graphQL, variables: [:])) { error in
            guard case GraphQLPreparationError.invalidVariablesJSON(let message, let line, let column) = error else {
                return XCTFail("应抛 invalidVariablesJSON，实际：\(error)")
            }
            XCTAssertFalse(message.isEmpty)
            XCTAssertEqual(line, 1)
            XCTAssertNotNil(column)
            XCTAssertTrue((error as? GraphQLPreparationError)?.errorDescription?.contains("variables") ?? false)
        }
    }

    func testMakeBodyInvalidVariablesAfterInterpolationGivesEscapingHint() {
        // 模板本身合法（变量放在字符串引号里），但变量值里的引号把 JSON 撑破了 → 专属错误 + 转义提示。
        let graphQL = GraphQLRequest(query: "query Q($name: String!) { u(name: $name) { id } }", variables: "{\"name\": \"{{userName}}\"}")
        XCTAssertThrowsError(try GraphQLRequestPreparer.makeBody(graphQL, variables: ["userName": "a\"b"])) { error in
            guard case GraphQLPreparationError.invalidVariablesJSONAfterVariables(let message, let line, let column) = error else {
                return XCTFail("应抛 invalidVariablesJSONAfterVariables，实际：\(error)")
            }
            XCTAssertFalse(message.isEmpty)
            XCTAssertEqual(line, 1)
            XCTAssertNotNil(column)
            let description = (error as? GraphQLPreparationError)?.errorDescription ?? ""
            XCTAssertTrue(description.contains("替换 {{变量}} 后"), description)
            XCTAssertTrue(description.contains("转义"), description)
        }
    }

    func testMakeBodyInvalidRawTemplateStillReportsPlainInvalidVariablesJSON() {
        // 模板自己就写错了（不是合法 JSON）→ 仍然报普通 invalidVariablesJSON，不误报为「变量值没转义」。
        // 这里用「多一个尾逗号」：替换前、替换后都不是合法 JSON。
        let graphQL = GraphQLRequest(query: "{ a }", variables: "{\"id\": \"{{id}}\", }")
        XCTAssertThrowsError(try GraphQLRequestPreparer.makeBody(graphQL, variables: ["id": "7"])) { error in
            guard case GraphQLPreparationError.invalidVariablesJSON = error else {
                return XCTFail("应抛 invalidVariablesJSON，实际：\(error)")
            }
        }
    }

    func testMakeBodyValidTemplateWithEscapedVariableValueStaysValid() throws {
        // 变量值自带转义后的引号 → 插值后仍是合法 JSON（不会误报）。
        let graphQL = GraphQLRequest(query: "{ a }", variables: "{\"name\": \"{{userName}}\"}")
        let built = try GraphQLRequestPreparer.makeBody(graphQL, variables: ["userName": "a\\\"b"])
        let object = try jsonObject(built.body)
        let variables = try XCTUnwrap(object["variables"] as? [String: Any])
        XCTAssertEqual(variables["name"] as? String, "a\"b", "变量值里的 \\\" 转义后就是 JSON 字面量 a\\\"b")
    }

    func testMakeBodyNonObjectVariablesThrows() {
        for raw in ["[1, 2]", "\"text\"", "42", "true"] {
            XCTAssertThrowsError(try GraphQLRequestPreparer.makeBody(
                GraphQLRequest(query: "{ a }", variables: raw),
                variables: [:]
            )) { error in
                XCTAssertEqual(error as? GraphQLPreparationError, .variablesNotObject, "variables=\(raw)")
            }
        }
    }

    func testMakeBodyInterpolatesVariablesInQueryVariablesAndOperationName() throws {
        let graphQL = GraphQLRequest(
            query: "query {{op}}($id: ID!) { user(id: $id) { name } }",
            variables: "{\"id\": \"{{userId}}\", \"tag\": \"{{ tag }} {{missing}}\"}",
            operationName: " {{op}} "
        )
        let built = try GraphQLRequestPreparer.makeBody(
            graphQL,
            variables: ["op": "UserQuery", "userId": "u-42", "tag": "vip"]
        )
        let object = try jsonObject(built.body)
        XCTAssertEqual(object["query"] as? String, "query UserQuery($id: ID!) { user(id: $id) { name } }")
        XCTAssertEqual(object["operationName"] as? String, "UserQuery")
        let variables = try XCTUnwrap(object["variables"] as? [String: Any])
        XCTAssertEqual(variables["id"] as? String, "u-42")
        XCTAssertEqual(variables["tag"] as? String, "vip {{missing}}", "未定义变量原样保留")
    }

    func testMakeBodyResolvesCredentialPlaceholder() throws {
        let graphQL = GraphQLRequest(
            query: "query { me }",
            variables: "{\"token\": \"{{cred:apiToken}}\"}"
        )
        let resolver = VariableResolver(context: [:], extraProvider: { key in
            key == "cred:apiToken" ? "secret-token" : nil
        })
        let built = try GraphQLRequestPreparer.makeBody(graphQL, resolver: resolver)
        let object = try jsonObject(built.body)
        let variables = try XCTUnwrap(object["variables"] as? [String: Any])
        XCTAssertEqual(variables["token"] as? String, "secret-token")
    }

    func testJSONStringEscaping() {
        XCTAssertEqual(GraphQLRequestPreparer.jsonString("a\"b\\c\n\r\t\u{08}\u{0C}\u{01}"), "\"a\\\"b\\\\c\\n\\r\\t\\b\\f\\u0001\"")
        XCTAssertEqual(GraphQLRequestPreparer.jsonString("中文/😀"), "\"中文/😀\"")
    }

    // MARK: - RequestPreparer 接线

    func testPrepareGraphQLBuildsJSONBodyAndDefaultContentType() throws {
        let environment = APIEnvironment(name: "E", variables: [
            KeyValueItem(key: "baseUrl", value: "https://api.test"),
            KeyValueItem(key: "episode", value: "JEDI")
        ])
        let request = APIRequest(
            name: "Hero",
            method: .post,
            url: "{{baseUrl}}/graphql",
            body: .raw(text: "this body must be ignored", contentType: "text/plain"),
            graphQL: GraphQLRequest(
                query: "query Hero($ep: Episode!) { hero(episode: $ep) { name } }",
                variables: "{\"ep\": \"{{episode}}\"}",
                operationName: "Hero"
            )
        )
        let preparation = try RequestPreparer.prepare(request, environment: environment)
        XCTAssertEqual(preparation.url.absoluteString, "https://api.test/graphql")
        XCTAssertEqual(preparation.headerValue(for: "Content-Type"), "application/json")
        XCTAssertNil(preparation.bodyFile, "GraphQL body 小，留在内存")
        let body = try XCTUnwrap(preparation.body)
        let object = try jsonObject(body)
        XCTAssertEqual(object["query"] as? String, "query Hero($ep: Episode!) { hero(episode: $ep) { name } }")
        XCTAssertEqual(object["operationName"] as? String, "Hero")
        let variables = try XCTUnwrap(object["variables"] as? [String: Any])
        XCTAssertEqual(variables["ep"] as? String, "JEDI")
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("this body must be ignored"), "GraphQL 模式忽略 request.body")
        XCTAssertTrue(preparation.warnings.isEmpty, "\(preparation.warnings)")
        XCTAssertTrue(preparation.unresolved.isEmpty)
    }

    func testPrepareGraphQLPreservesExplicitContentType() throws {
        let request = APIRequest(
            method: .post,
            url: "https://api.test/graphql",
            headers: [KeyValueItem(key: "content-type", value: "application/graphql-response+json")],
            graphQL: GraphQLRequest(query: "{ a }")
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil)
        XCTAssertEqual(preparation.headerValue(for: "Content-Type"), "application/graphql-response+json")
        XCTAssertEqual(preparation.headers.filter { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }.count, 1)
        XCTAssertNotNil(preparation.body)
    }

    func testPrepareGraphQLInvalidVariablesJSONThrows() {
        let request = APIRequest(
            method: .post,
            url: "https://api.test/graphql",
            graphQL: GraphQLRequest(query: "{ a }", variables: "{not json")
        )
        XCTAssertThrowsError(try RequestPreparer.prepare(request, environment: nil)) { error in
            guard case GraphQLPreparationError.invalidVariablesJSON = error else {
                return XCTFail("应抛 invalidVariablesJSON，实际：\(error)")
            }
        }
    }

    func testPrepareGraphQLUnresolvedPlaceholderInVariablesBecomesInvalidJSONError() {
        // variables 里的 {{missing}} 没定义 → 解析后 JSON 非法 → 准备错误（query 里的未定义变量则不抛，只记诊断）。
        let request = APIRequest(
            method: .post,
            url: "https://api.test/graphql",
            graphQL: GraphQLRequest(query: "{ a }", variables: "{\"id\": {{missing}}}")
        )
        XCTAssertThrowsError(try RequestPreparer.prepare(request, environment: nil)) { error in
            guard case GraphQLPreparationError.invalidVariablesJSON = error else {
                return XCTFail("应抛 invalidVariablesJSON，实际：\(error)")
            }
        }
    }

    func testPrepareGraphQLQueryUnresolvedPlaceholderIsDiagnosedNotFatal() throws {
        let request = APIRequest(
            method: .post,
            url: "https://api.test/graphql",
            graphQL: GraphQLRequest(
                query: "query { field(arg: \"{{missingInQuery}}\") }",
                variables: "{\"known\": \"{{knownVar}}\"}",
                operationName: "Op{{missingOp}}"
            )
        )
        // 不定义的变量保留原样、不拦发送；diagnose 能收集到（query / operationName 里的）。
        let diagnosed = RequestPreparer.diagnose(request, variables: ["knownVar": "x"])
        XCTAssertEqual(diagnosed.variables, ["missingInQuery", "missingOp"])

        let preparation = try RequestPreparer.prepare(request, variables: ["knownVar": "x"])
        XCTAssertEqual(preparation.unresolved.variables, ["missingInQuery", "missingOp"])
        let object = try jsonObject(try XCTUnwrap(preparation.body))
        XCTAssertEqual(object["operationName"] as? String, "Op{{missingOp}}")
        let variables = try XCTUnwrap(object["variables"] as? [String: Any])
        XCTAssertEqual(variables["known"] as? String, "x")
    }

    func testDiagnoseGraphQLIgnoresRequestBodyVariables() {
        // GraphQL 模式下诊断看 query / variables / operationName，不看被忽略的 request.body。
        let request = APIRequest(
            method: .post,
            url: "https://api.test/graphql",
            body: .raw(text: "body-{{bodyOnlyVar}}", contentType: "text/plain"),
            graphQL: GraphQLRequest(query: "query { a(arg: \"{{gqlVar}}\") }")
        )
        let diagnosed = RequestPreparer.diagnose(request, variables: [:])
        XCTAssertEqual(diagnosed.variables, ["gqlVar"])
    }

    func testPrepareGraphQLTakesPriorityOverSSEMode() throws {
        // 约定：graphQL 存在 > requestMode（.sse）；本层只产出 GraphQL JSON body，传输方式由调用方按 graphQL 优先判断。
        let request = APIRequest(
            method: .post,
            url: "https://api.test/graphql",
            requestMode: .sse,
            graphQL: GraphQLRequest(query: "{ a }")
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil)
        let object = try jsonObject(try XCTUnwrap(preparation.body))
        XCTAssertEqual(object["query"] as? String, "{ a }")
        XCTAssertEqual(preparation.headerValue(for: "Content-Type"), "application/json")
    }

    func testExecutionPrepareCarriesGraphQLBody() throws {
        let request = APIRequest(
            method: .post,
            url: "https://api.test/graphql",
            graphQL: GraphQLRequest(query: "query($n: Int!) { inc(n: $n) }", variables: "{\"n\": 1}")
        )
        let execution = try RequestExecution.prepare(request, context: [:])
        XCTAssertNil(execution.abortedBy)
        let preparation = try XCTUnwrap(execution.preparation)
        let object = try jsonObject(try XCTUnwrap(preparation.body))
        XCTAssertEqual(object["query"] as? String, "query($n: Int!) { inc(n: $n) }")
        XCTAssertEqual(preparation.headerValue(for: "Content-Type"), "application/json")
    }

    // MARK: - 响应解析（GraphQLResponseParser）

    func testParseDataOnly() {
        let parsed = GraphQLResponseParser.parse(jsonText: "{\"data\":{\"hello\":\"world\",\"count\":2}}")
        XCTAssertNil(parsed.parseError)
        XCTAssertTrue(parsed.hasData)
        XCTAssertFalse(parsed.hasErrors)
        XCTAssertTrue(parsed.isSuccess)
        let dataJSON = try? jsonObject(Data((parsed.dataJSON ?? "").utf8))
        XCTAssertEqual(dataJSON?["hello"] as? String, "world")
        XCTAssertEqual(dataJSON?["count"] as? Int, 2)
    }

    func testParseDataAndErrors() throws {
        let text = """
        {"data":{"user":null},"errors":[{"message":"Cannot query field \\"user\\""}]}
        """
        let parsed = GraphQLResponseParser.parse(jsonText: text)
        XCTAssertNil(parsed.parseError)
        XCTAssertTrue(parsed.hasData)
        XCTAssertTrue(parsed.hasErrors)
        XCTAssertFalse(parsed.isSuccess)
        XCTAssertEqual(parsed.errors.count, 1)
        XCTAssertEqual(parsed.errors[0].message, "Cannot query field \"user\"")
        XCTAssertTrue(parsed.errors[0].locations.isEmpty)
        XCTAssertTrue(parsed.errors[0].path.isEmpty)
        let data = try jsonObject(Data((parsed.dataJSON ?? "").utf8))
        XCTAssertTrue(data["user"] is NSNull)
    }

    func testParseErrorsOnlyWithNullData() {
        let text = "{\"data\":null,\"errors\":[{\"message\":\"boom\"}]}"
        let parsed = GraphQLResponseParser.parse(jsonText: text)
        XCTAssertNil(parsed.parseError)
        XCTAssertNil(parsed.dataJSON, "data: null 不算有数据")
        XCTAssertFalse(parsed.hasData)
        XCTAssertTrue(parsed.hasErrors)
        XCTAssertFalse(parsed.isSuccess)
        XCTAssertEqual(parsed.errors.map(\.message), ["boom"])
    }

    func testParseLocationsAndPath() {
        let text = """
        {"data":null,"errors":[
          {"message":"err1","locations":[{"line":3,"column":15},{"line":7,"column":1}],"path":["user","friends",2,"name"]},
          {"message":"err2","path":["viewer"]},
          "not-an-object",
          {"locations":[{"column":4}]}
        ]}
        """
        let parsed = GraphQLResponseParser.parse(jsonText: text)
        XCTAssertEqual(parsed.errors.count, 3, "非对象条目跳过")
        XCTAssertEqual(parsed.errors[0].locations, [
            GraphQLErrorLocation(line: 3, column: 15),
            GraphQLErrorLocation(line: 7, column: 1)
        ])
        XCTAssertEqual(parsed.errors[0].path, [.key("user"), .key("friends"), .index(2), .key("name")])
        XCTAssertEqual(parsed.errors[1].path, [.key("viewer")])
        XCTAssertTrue(parsed.errors[1].locations.isEmpty)
        XCTAssertEqual(parsed.errors[2].message, "", "缺 message 回退空串")
        XCTAssertEqual(parsed.errors[2].locations, [GraphQLErrorLocation(line: 0, column: 4)])
    }

    func testParseNonJSONTolerated() {
        let parsed = GraphQLResponseParser.parse(jsonText: "<html><body>502 Bad Gateway</body></html>")
        XCTAssertNotNil(parsed.parseError)
        XCTAssertNil(parsed.dataJSON)
        XCTAssertFalse(parsed.hasData)
        XCTAssertFalse(parsed.hasErrors)
        XCTAssertFalse(parsed.isSuccess)
    }

    func testParseTopLevelNonObjectTolerated() {
        for text in ["[1,2,3]", "\"hello\"", "42", "true", "null"] {
            let parsed = GraphQLResponseParser.parse(jsonText: text)
            XCTAssertNotNil(parsed.parseError, "顶层不是对象：\(text)")
            XCTAssertFalse(parsed.hasData)
            XCTAssertFalse(parsed.isSuccess)
        }
    }

    func testParseEmptyDataTolerated() {
        let parsed = GraphQLResponseParser.parse(data: Data())
        XCTAssertNotNil(parsed.parseError)
        XCTAssertFalse(parsed.isSuccess)
    }

    func testParseJSONWithoutGraphQLKeys() {
        let parsed = GraphQLResponseParser.parse(jsonText: "{\"ok\":true}")
        XCTAssertNil(parsed.parseError)
        XCTAssertNil(parsed.dataJSON)
        XCTAssertTrue(parsed.errors.isEmpty)
        XCTAssertFalse(parsed.hasData)
        XCTAssertFalse(parsed.hasErrors)
        XCTAssertFalse(parsed.isSuccess)
    }

    func testParseInvalidUTF8DoesNotCrash() {
        let bytes = Data([0x7B, 0xFF, 0xFE, 0x7D])
        let parsed = GraphQLResponseParser.parse(data: bytes)
        XCTAssertNotNil(parsed.parseError)
        XCTAssertFalse(parsed.isSuccess)
    }

    func testParseDataPreservesUnicodeAndNestedStructures() throws {
        let text = "{\"data\":{\"greeting\":\"你好 🌍\",\"items\":[1,{\"a\":true}]}}"
        let parsed = GraphQLResponseParser.parse(jsonText: text)
        XCTAssertNil(parsed.parseError)
        let data = try jsonObject(Data((parsed.dataJSON ?? "").utf8))
        XCTAssertEqual(data["greeting"] as? String, "你好 🌍")
        let items = try XCTUnwrap(data["items"] as? [Any])
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual((items[1] as? [String: Any])?["a"] as? Bool, true)
    }

    // MARK: - 本地 HTTP 集成（LocalHTTPTestServer）

    func testGraphQLPostThroughRequestPreparerAndHTTPClient() async throws {
        let storage = makeTemporaryDirectory("storage")
        defer { try? FileManager.default.removeItem(at: storage) }

        let server = try LocalHTTPTestServer { request in
            LocalHTTPTestServer.Response(
                status: 200,
                headers: ["Content-Type": "application/json"],
                body: Data("{\"data\":{\"hello\":\"world\"}}".utf8)
            )
        }
        server.start()
        defer { server.stop() }

        let environment = APIEnvironment(name: "E", variables: [
            KeyValueItem(key: "who", value: "tRequest")
        ])
        let request = APIRequest(
            name: "Hello",
            method: .post,
            url: server.baseURL + "/graphql",
            graphQL: GraphQLRequest(
                query: "query Hello($msg: String!) { hello(msg: $msg) }",
                variables: "{\"msg\": \"hi-{{who}}\"}",
                operationName: "Hello"
            )
        )
        let preparation = try RequestPreparer.prepare(request, environment: environment)
        let client = HTTPClient(
            configuration: .ephemeral,
            storageDirectory: storage.appendingPathComponent("responses", isDirectory: true),
            progressInterval: 0
        )
        let response = try await client.send(preparation, timeout: 15)
        XCTAssertEqual(response.statusCode, 200)

        // 服务器收到的请求
        let sent = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(sent.method, "POST")
        XCTAssertEqual(sent.path, "/graphql")
        XCTAssertEqual(sent.headers["content-type"], "application/json")
        let sentObject = try jsonObject(sent.body)
        XCTAssertEqual(sentObject["query"] as? String, "query Hello($msg: String!) { hello(msg: $msg) }")
        XCTAssertEqual(sentObject["operationName"] as? String, "Hello")
        let sentVariables = try XCTUnwrap(sentObject["variables"] as? [String: Any])
        XCTAssertEqual(sentVariables["msg"] as? String, "hi-tRequest", "variables 里的 {{var}} 应解析")

        // 响应解析
        let responseText = response.bodyText()
        let parsed = GraphQLResponseParser.parse(jsonText: responseText)
        XCTAssertNil(parsed.parseError)
        XCTAssertTrue(parsed.isSuccess)
        XCTAssertFalse(parsed.hasErrors)
        XCTAssertEqual(parsed.dataJSON, "{\"hello\":\"world\"}")
    }

    func testGraphQLErrorResponseStillHTTP200() async throws {
        let storage = makeTemporaryDirectory("errors")
        defer { try? FileManager.default.removeItem(at: storage) }

        let server = try LocalHTTPTestServer { _ in
            LocalHTTPTestServer.Response(
                status: 200,
                headers: ["Content-Type": "application/json"],
                body: Data("{\"data\":null,\"errors\":[{\"message\":\"boom\",\"locations\":[{\"line\":1,\"column\":9}],\"path\":[\"hello\"]}]}".utf8)
            )
        }
        server.start()
        defer { server.stop() }

        let request = APIRequest(
            method: .post,
            url: server.baseURL + "/graphql",
            graphQL: GraphQLRequest(query: "{ hello }")
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil)
        let client = HTTPClient(
            configuration: .ephemeral,
            storageDirectory: storage.appendingPathComponent("responses", isDirectory: true),
            progressInterval: 0
        )
        let response = try await client.send(preparation, timeout: 15)
        XCTAssertEqual(response.statusCode, 200, "GraphQL 错误常见是 HTTP 200 + errors")
        let parsed = GraphQLResponseParser.parse(jsonText: response.bodyText())
        XCTAssertTrue(parsed.hasErrors)
        XCTAssertFalse(parsed.hasData)
        XCTAssertFalse(parsed.isSuccess)
        XCTAssertEqual(parsed.errors.first?.message, "boom")
        XCTAssertEqual(parsed.errors.first?.locations, [GraphQLErrorLocation(line: 1, column: 9)])
        XCTAssertEqual(parsed.errors.first?.path, [.key("hello")])
    }
}
