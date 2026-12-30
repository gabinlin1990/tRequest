import XCTest
@testable import TRequestCore

/// `OpenAPIImporter`：JSON / YAML 导入、tags 分组、参数、请求体、$ref、3.1 差异、错误结构、Swagger 2.0。
final class OpenAPIImportTests: XCTestCase {

    // MARK: 夹具

    private let petstoreJSON = """
    {
      "openapi": "3.0.3",
      "info": { "title": "Pet Store", "version": "1.2.3" },
      "servers": [
        {
          "url": "https://{env}.petstore.example.com:{port}/v1",
          "description": "主服务器",
          "variables": {
            "env": { "default": "api" },
            "port": { "default": "8443" }
          }
        },
        { "url": "https://backup.petstore.example.com/v1" }
      ],
      "tags": [
        { "name": "pets", "description": "宠物相关" },
        { "name": "store", "description": "订单" }
      ],
      "security": [ { "bearerAuth": [] } ],
      "x-api-id": "petstore-1",
      "components": {
        "securitySchemes": {
          "bearerAuth": { "type": "http", "scheme": "bearer" },
          "apiKeyAuth": { "type": "apiKey", "in": "header", "name": "X-API-Key" }
        },
        "schemas": {
          "Pet": {
            "type": "object",
            "required": ["id", "name"],
            "properties": {
              "id": { "type": "integer", "example": 7 },
              "name": { "type": "string", "example": "Rex" },
              "tag": { "type": "string" }
            },
            "x-internal": true
          },
          "NewPet": {
            "allOf": [
              { "$ref": "#/components/schemas/Pet" },
              { "type": "object", "properties": { "age": { "type": "integer", "default": 1 } } }
            ]
          }
        },
        "parameters": {
          "limitParam": {
            "name": "limit",
            "in": "query",
            "description": "每页数量",
            "schema": { "type": "integer", "default": 20 }
          }
        },
        "requestBodies": {
          "PetBody": {
            "content": {
              "application/json": {
                "schema": { "$ref": "#/components/schemas/NewPet" }
              }
            }
          }
        }
      },
      "paths": {
        "/pets": {
          "x-path-ext": true,
          "get": {
            "summary": "列出宠物",
            "operationId": "listPets",
            "tags": ["pets", "store"],
            "parameters": [
              { "$ref": "#/components/parameters/limitParam" },
              { "name": "status", "in": "query", "schema": { "type": "string", "enum": ["available", "sold"] } },
              { "name": "X-Request-Id", "in": "header", "example": "req-1", "schema": { "type": "string" } }
            ],
            "responses": { "200": { "description": "OK" } }
          },
          "post": {
            "summary": "新建宠物",
            "tags": ["pets"],
            "requestBody": { "$ref": "#/components/requestBodies/PetBody" },
            "responses": { "201": { "description": "Created" } }
          }
        },
        "/pets/{petId}": {
          "parameters": [
            { "name": "petId", "in": "path", "required": true, "schema": { "type": "string" } }
          ],
          "get": {
            "operationId": "getPet",
            "tags": ["pets"],
            "responses": { "200": { "description": "OK" } }
          },
          "delete": {
            "summary": "删除宠物",
            "tags": ["pets"],
            "responses": { "204": { "description": "No Content" } }
          }
        },
        "/pets/{petId}/photo": {
          "post": {
            "summary": "上传照片",
            "tags": ["pets"],
            "requestBody": {
              "content": {
                "multipart/form-data": {
                  "schema": {
                    "type": "object",
                    "properties": {
                      "caption": { "type": "string", "example": "walk" },
                      "file": { "type": "string", "format": "binary" }
                    }
                  }
                }
              }
            },
            "responses": { "200": { "description": "OK" } }
          }
        },
        "/login": {
          "post": {
            "summary": "登录",
            "security": [ { "apiKeyAuth": [] } ],
            "requestBody": {
              "content": {
                "application/x-www-form-urlencoded": {
                  "schema": {
                    "type": "object",
                    "properties": {
                      "username": { "type": "string", "example": "alice" },
                      "password": { "type": "string" }
                    }
                  }
                }
              }
            },
            "responses": { "200": { "description": "OK" } }
          }
        },
        "/upload": {
          "post": {
            "summary": "上传二进制",
            "requestBody": {
              "content": {
                "application/octet-stream": {
                  "schema": { "type": "string", "format": "binary" }
                }
              }
            },
            "responses": { "200": { "description": "OK" } }
          }
        },
        "/search": {
          "get": {
            "summary": "搜索",
            "x-codeSamples": [],
            "parameters": [
              { "name": "q", "in": "query", "required": true, "schema": { "type": "string" } },
              { "name": "session", "in": "cookie", "schema": { "type": "string" } },
              { "name": "Authorization", "in": "header", "schema": { "type": "string" } }
            ],
            "responses": { "200": { "description": "OK" } }
          }
        },
        "/trace-me": {
          "trace": { "summary": "trace 不支持", "responses": { "200": { "description": "OK" } } }
        }
      }
    }
    """

    private func request(_ result: OpenAPIImportResult, collection: String, name: String) -> APIRequest? {
        guard let group = result.collections.first(where: { $0.name == collection }) else { return nil }
        return group.flattenedRequests().map(\.request).first(where: { $0.name == name })
    }

    // MARK: JSON 导入（Petstore）

    func testPetstoreJSONMetadataAndServers() {
        let result = OpenAPIImporter.importSpec(petstoreJSON)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertEqual(result.title, "Pet Store")
        XCTAssertEqual(result.version, "1.2.3")
        XCTAssertEqual(result.specVersion, "3.0")
        XCTAssertEqual(result.servers.count, 2)
        XCTAssertEqual(result.servers[0].url, "https://api.petstore.example.com:8443/v1")
        XCTAssertEqual(result.servers[0].rawURL, "https://{env}.petstore.example.com:{port}/v1")
        XCTAssertEqual(result.servers[0].variables["env"], "api")
        XCTAssertEqual(result.servers[0].variables["port"], "8443")
        XCTAssertEqual(result.baseURL, "https://api.petstore.example.com:8443/v1")
        XCTAssertEqual(result.tags.map(\.name), ["pets", "store"])
        XCTAssertEqual(result.tags.first?.description, "宠物相关")
    }

    func testPetstoreJSONGroupingByFirstTagAndUngrouped() {
        let result = OpenAPIImporter.importSpec(petstoreJSON)
        // store 标签没有挂请求 → 不生成空集合；未分组放最后
        XCTAssertEqual(result.collections.map(\.name), ["pets", "未分组"])
        XCTAssertEqual(result.collections[0].items.count, 5)
        XCTAssertEqual(result.collections[1].items.count, 3)
        // 「列出宠物」有 tags ["pets", "store"] → 归第一个 tag
        XCTAssertEqual(result.collections[0].flattenedRequests().map(\.request.name),
                       ["列出宠物", "新建宠物", "getPet", "删除宠物", "上传照片"])
        XCTAssertEqual(result.collections[1].flattenedRequests().map(\.request.name),
                       ["登录", "上传二进制", "搜索"])
        // trace 被跳过
        XCTAssertEqual(result.requestCount, 8)
        XCTAssertTrue(result.warnings.contains { $0.contains("TRACE") })
    }

    func testQueryAndHeaderParametersAndPathTemplate() {
        let result = OpenAPIImporter.importSpec(petstoreJSON)
        let list = request(result, collection: "pets", name: "列出宠物")
        XCTAssertNotNil(list)
        XCTAssertEqual(list?.method, .get)
        XCTAssertEqual(list?.url, "https://api.petstore.example.com:8443/v1/pets")
        XCTAssertEqual(list?.queryItems.map(\.key), ["limit", "status"])
        XCTAssertEqual(list?.queryItems.map(\.value), ["20", "available"])
        XCTAssertEqual(list?.headers.map(\.key), ["X-Request-Id"])
        XCTAssertEqual(list?.headers.map(\.value), ["req-1"])
        XCTAssertEqual(list?.auth, APIAuthRef.none)

        let getPet = request(result, collection: "pets", name: "getPet")
        XCTAssertEqual(getPet?.url, "https://api.petstore.example.com:8443/v1/pets/{{petId}}")
        XCTAssertTrue(getPet?.queryItems.isEmpty == true)
        XCTAssertEqual(getPet?.method, .get)

        let deletePet = request(result, collection: "pets", name: "删除宠物")
        XCTAssertEqual(deletePet?.method, .delete)
        XCTAssertEqual(deletePet?.url, "https://api.petstore.example.com:8443/v1/pets/{{petId}}")
    }

    func testJSONRequestBodyFromRefWithAllOfExample() {
        let result = OpenAPIImporter.importSpec(petstoreJSON)
        let create = request(result, collection: "pets", name: "新建宠物")
        guard case .raw(let text, let contentType)? = create?.body else {
            return XCTFail("应有 raw JSON 请求体")
        }
        XCTAssertEqual(contentType, "application/json")
        let parsed = OpenAPIJSON.parse(text)
        XCTAssertNotNil(parsed.value, "请求体应是合法 JSON：\(text)")
        XCTAssertEqual(parsed.value, .object([
            OpenAPIObjectMember(key: "id", value: .number("7")),
            OpenAPIObjectMember(key: "name", value: .string("Rex")),
            OpenAPIObjectMember(key: "tag", value: .string("")),
            OpenAPIObjectMember(key: "age", value: .number("1"))
        ]))
    }

    func testMultipartFormAndBinaryBodies() {
        let result = OpenAPIImporter.importSpec(petstoreJSON)
        let photo = request(result, collection: "pets", name: "上传照片")
        guard case .multipart(let parts)? = photo?.body else {
            return XCTFail("应是 multipart 请求体")
        }
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts[0], .text(name: "caption", value: "walk"))
        XCTAssertEqual(parts[1], .file(name: "file", path: "", contentType: nil))

        let login = request(result, collection: "未分组", name: "登录")
        guard case .formUrlEncoded(let items)? = login?.body else {
            return XCTFail("应是表单请求体")
        }
        XCTAssertEqual(items.map(\.key), ["username", "password"])
        XCTAssertEqual(items.map(\.value), ["alice", ""])

        let upload = request(result, collection: "未分组", name: "上传二进制")
        XCTAssertEqual(upload?.body, .binary(base64: ""))
    }

    func testSecurityProducesWarningsAndNeverWritesCredentials() {
        let result = OpenAPIImporter.importSpec(petstoreJSON)
        // 全局 security（bearerAuth）→ 每个未覆盖 security 的操作都有提示
        XCTAssertTrue(result.warnings.contains { $0.contains("「列出宠物」需要认证") && $0.contains("bearerAuth（HTTP bearer）") })
        // 操作级 security 覆盖全局（登录只提示 apiKeyAuth）
        let loginWarning = result.warnings.first { $0.contains("「登录」需要认证") }
        XCTAssertNotNil(loginWarning)
        XCTAssertTrue(loginWarning?.contains("apiKeyAuth（API Key，header：X-API-Key）") == true)
        XCTAssertFalse(loginWarning?.contains("bearerAuth") == true)
        // 不写任何认证头 / 凭证
        for collection in result.collections {
            for (_, req) in collection.flattenedRequests() {
                XCTAssertEqual(req.auth, .none)
                XCTAssertFalse(req.headers.contains { $0.key.lowercased() == "authorization" || $0.key.lowercased() == "x-api-key" })
            }
        }
        // 搜索：Authorization 头参数被跳过、cookie 参数被跳过
        XCTAssertTrue(result.warnings.contains { $0.contains("已跳过认证相关请求头参数「Authorization」") })
        XCTAssertTrue(result.warnings.contains { $0.contains("暂不支持 cookie 参数「session」") })
        let search = request(result, collection: "未分组", name: "搜索")
        XCTAssertEqual(search?.queryItems.map(\.key), ["q"])
        XCTAssertTrue(search?.headers.isEmpty == true)
    }

    func testExtensionFieldsAreSummarizedInWarning() {
        let result = OpenAPIImporter.importSpec(petstoreJSON)
        let warning = result.warnings.first { $0.contains("非标准扩展字段") }
        XCTAssertNotNil(warning)
        XCTAssertTrue(warning?.contains("4 处") == true, "\(warning ?? "")")
        XCTAssertTrue(warning?.contains("x-api-id") == true)
        XCTAssertTrue(warning?.contains("x-internal") == true)
        XCTAssertTrue(warning?.contains("x-path-ext") == true)
        XCTAssertTrue(warning?.contains("x-codeSamples") == true)
    }

    // MARK: YAML 导入

    private let yamlSpec = """
    openapi: 3.0.1
    info:
      title: YAML API
      version: "2.0"
    servers:
      - url: https://yaml.example.com/api
    tags:
      - name: users
    paths:
      /users/{userId}:
        parameters:
          - name: userId
            in: path
            required: true
            schema:
              type: string
        get:
          summary: 获取用户
          tags: [users]
          parameters:
            - name: verbose
              in: query
              schema:
                type: boolean
                default: true
            - name: X-Trace
              in: header
              example: t-9
          responses:
            "200":
              description: OK
        put:
          summary: 更新用户
          tags:
            - users
          requestBody:
            content:
              application/json:
                schema:
                  type: object
                  properties:
                    name: { type: string, example: 新名字 }
                    roles:
                      type: array
                      items: { type: string, enum: [admin, user] }
          responses:
            "200":
              description: OK
      /ping:
        get:
          summary: 健康检查
          responses:
            "200":
              description: OK
    """

    func testYAMLImportBuildsSameShapeAsJSON() {
        let result = OpenAPIImporter.importSpec(yamlSpec)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertEqual(result.title, "YAML API")
        XCTAssertEqual(result.version, "2.0")
        XCTAssertEqual(result.specVersion, "3.0")
        XCTAssertEqual(result.baseURL, "https://yaml.example.com/api")
        XCTAssertEqual(result.collections.map(\.name), ["users", "未分组"])
        XCTAssertEqual(result.collections[0].flattenedRequests().map(\.request.name), ["获取用户", "更新用户"])

        let get = request(result, collection: "users", name: "获取用户")
        XCTAssertEqual(get?.method, .get)
        XCTAssertEqual(get?.url, "https://yaml.example.com/api/users/{{userId}}")
        XCTAssertEqual(get?.queryItems.map(\.key), ["verbose"])
        XCTAssertEqual(get?.queryItems.map(\.value), ["true"])
        XCTAssertEqual(get?.headers.map(\.key), ["X-Trace"])
        XCTAssertEqual(get?.headers.map(\.value), ["t-9"])

        let put = request(result, collection: "users", name: "更新用户")
        XCTAssertEqual(put?.method, .put)
        guard case .raw(let text, let contentType)? = put?.body else {
            return XCTFail("put 应有 JSON 请求体")
        }
        XCTAssertEqual(contentType, "application/json")
        XCTAssertEqual(OpenAPIJSON.parse(text).value, .object([
            OpenAPIObjectMember(key: "name", value: .string("新名字")),
            OpenAPIObjectMember(key: "roles", value: .array([.string("admin")]))
        ]))

        let ping = request(result, collection: "未分组", name: "健康检查")
        XCTAssertEqual(ping?.url, "https://yaml.example.com/api/ping")
        XCTAssertEqual(ping?.body, RequestBody.none)
    }

    func testYAMLWithFlowAndBlockScalarsAndComments() {
        let yaml = """
        # 评论
        openapi: 3.0.0
        info: { title: Flow, version: "1.0" }
        servers:
          - url: "https://flow.example.com"
        paths:
          /notes:
            post:
              summary: 创建笔记
              requestBody:
                content:
                  application/json:
                    schema:
                      type: object
                      properties:
                        title: { type: string, example: hello }
                        body: { type: string, default: "multi\\nline" }
              responses: {}
        """
        let result = OpenAPIImporter.importSpec(yaml)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertEqual(result.title, "Flow")
        let create = request(result, collection: "未分组", name: "创建笔记")
        guard case .raw(let text, _)? = create?.body else {
            return XCTFail("应有 JSON 请求体")
        }
        XCTAssertEqual(OpenAPIJSON.parse(text).value, .object([
            OpenAPIObjectMember(key: "title", value: .string("hello")),
            OpenAPIObjectMember(key: "body", value: .string("multi\nline"))
        ]))
    }

    // MARK: 3.1 差异

    func testOpenAPI31NullableTypesExamplesAndNumericExclusiveBounds() {
        let yaml = """
        openapi: 3.1.0
        info:
          title: T31
          version: "1"
        paths:
          /items:
            post:
              summary: 新建条目
              requestBody:
                content:
                  application/json:
                    schema:
                      type: [object, "null"]
                      properties:
                        name:
                          type: [string, "null"]
                          examples: ["abc"]
                        limit:
                          type: integer
                          exclusiveMinimum: 0
                          exclusiveMaximum: 10
                        kind:
                          const: special
                        nothing:
                          type: "null"
              responses: {}
        """
        let result = OpenAPIImporter.importSpec(yaml)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertEqual(result.specVersion, "3.1")
        let item = request(result, collection: "未分组", name: "新建条目")
        guard case .raw(let text, _)? = item?.body else {
            return XCTFail("应有 JSON 请求体")
        }
        XCTAssertEqual(OpenAPIJSON.parse(text).value, .object([
            OpenAPIObjectMember(key: "name", value: .string("abc")),
            OpenAPIObjectMember(key: "limit", value: .number("0")),
            OpenAPIObjectMember(key: "kind", value: .string("special")),
            OpenAPIObjectMember(key: "nothing", value: .null)
        ]))
    }

    func testOpenAPI31PrefixItemsAndExamplesArray() {
        let spec = """
        {
          "openapi": "3.1.0",
          "info": { "title": "T", "version": "1" },
          "paths": {
            "/pair": {
              "post": {
                "summary": "pair",
                "requestBody": {
                  "content": {
                    "application/json": {
                      "schema": {
                        "type": "array",
                        "prefixItems": [
                          { "type": "string", "example": "first" },
                          { "type": "integer" }
                        ]
                      }
                    }
                  }
                },
                "responses": {}
              }
            }
          }
        }
        """
        let result = OpenAPIImporter.importSpec(spec)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        let pair = request(result, collection: "未分组", name: "pair")
        guard case .raw(let text, _)? = pair?.body else { return XCTFail("应有请求体") }
        XCTAssertEqual(OpenAPIJSON.parse(text).value, .array([.string("first"), .number("0")]))
    }

    // MARK: $ref 环 / 深度 / 外部引用

    func testCyclicRefIsDetectedWithoutInfiniteRecursion() {
        let spec = """
        {
          "openapi": "3.0.0",
          "info": { "title": "Cycle", "version": "1" },
          "components": {
            "schemas": {
              "Node": {
                "type": "object",
                "properties": {
                  "name": { "type": "string" },
                  "child": { "$ref": "#/components/schemas/Node" }
                }
              }
            }
          },
          "paths": {
            "/node": {
              "post": {
                "summary": "create node",
                "requestBody": {
                  "content": {
                    "application/json": {
                      "schema": { "$ref": "#/components/schemas/Node" }
                    }
                  }
                },
                "responses": {}
              }
            }
          }
        }
        """
        let result = OpenAPIImporter.importSpec(spec)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertTrue(result.warnings.contains { $0.contains("循环引用") })
        let node = request(result, collection: "未分组", name: "create node")
        guard case .raw(let text, _)? = node?.body else { return XCTFail("应有请求体") }
        // 顶层 $ref 已展开 → 第一层子节点再展开一次，第二层子节点遇到环 → null
        XCTAssertEqual(OpenAPIJSON.parse(text).value, .object([
            OpenAPIObjectMember(key: "name", value: .string("")),
            OpenAPIObjectMember(key: "child", value: .object([
                OpenAPIObjectMember(key: "name", value: .string("")),
                OpenAPIObjectMember(key: "child", value: .null)
            ]))
        ]))
    }

    func testDeepRefChainHitsDepthLimitAndReportsWarning() {
        var schemas: [String] = []
        let depth = 45
        for level in 0..<depth {
            schemas.append("""
            "Node\(level)": {
              "type": "object",
              "properties": {
                "next": { "$ref": "#/components/schemas/Node\(level + 1)" }
              }
            }
            """)
        }
        schemas.append("""
        "Node\(depth)": { "type": "object", "properties": { "leaf": { "type": "string", "example": "end" } } }
        """)
        let spec = """
        {
          "openapi": "3.0.0",
          "info": { "title": "Deep", "version": "1" },
          "components": { "schemas": { \(schemas.joined(separator: ",")) } },
          "paths": {
            "/deep": {
              "post": {
                "summary": "deep",
                "requestBody": {
                  "content": {
                    "application/json": { "schema": { "$ref": "#/components/schemas/Node0" } }
                  }
                },
                "responses": {}
              }
            }
          }
        }
        """
        let result = OpenAPIImporter.importSpec(spec)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertTrue(result.warnings.contains { $0.contains("嵌套过深") }, "\(result.warnings)")
        let deep = request(result, collection: "未分组", name: "deep")
        guard case .raw(let text, _)? = deep?.body else { return XCTFail("应有请求体") }
        XCTAssertNotNil(OpenAPIJSON.parse(text).value, "截断后的请求体仍应是合法 JSON")
    }

    func testUnresolvedAndExternalRefsWarnAndDoNotCrash() {
        let spec = """
        {
          "openapi": "3.0.0",
          "info": { "title": "Refs", "version": "1" },
          "paths": {
            "/a": {
              "post": {
                "summary": "missing ref",
                "requestBody": {
                  "content": {
                    "application/json": {
                      "schema": { "$ref": "#/components/schemas/Nope" }
                    }
                  }
                },
                "responses": {}
              }
            },
            "/b": {
              "post": {
                "summary": "external ref",
                "requestBody": {
                  "content": {
                    "application/json": {
                      "schema": { "$ref": "https://example.com/schema.json" }
                    }
                  }
                },
                "responses": {}
              }
            }
          }
        }
        """
        let result = OpenAPIImporter.importSpec(spec)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertTrue(result.warnings.contains { $0.contains("无法解析引用") && $0.contains("Nope") })
        XCTAssertTrue(result.warnings.contains { $0.contains("不支持外部引用") })
        let missing = request(result, collection: "未分组", name: "missing ref")
        guard case .raw(let text, _)? = missing?.body else { return XCTFail("应有请求体") }
        XCTAssertEqual(text, "{}")
    }

    // MARK: servers / 基础 URL

    func testNoServersFallsBackToRelativePathWithWarning() {
        let spec = """
        openapi: 3.0.0
        info: { title: NoServer, version: "1" }
        paths:
          /health:
            get:
              summary: health
              responses: {}
        """
        let result = OpenAPIImporter.importSpec(spec)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertTrue(result.servers.isEmpty)
        XCTAssertNil(result.baseURL)
        XCTAssertTrue(result.warnings.contains { $0.contains("servers") })
        let health = request(result, collection: "未分组", name: "health")
        XCTAssertEqual(health?.url, "/health")
    }

    func testServerVariableWithoutDefaultAndUndeclaredTemplate() {
        let spec = """
        openapi: 3.0.0
        info: { title: Vars, version: "1" }
        servers:
          - url: https://{region}.example.com/{stage}
            variables:
              region: { default: eu }
              unused: { default: x }
        paths:
          /a:
            get:
              summary: a
              responses: {}
        """
        let result = OpenAPIImporter.importSpec(spec)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertEqual(result.servers.first?.url, "https://eu.example.com/{{stage}}")
        XCTAssertTrue(result.warnings.contains { $0.contains("stage") && $0.contains("未在 variables 里声明") })
        let req = request(result, collection: "未分组", name: "a")
        XCTAssertEqual(req?.url, "https://eu.example.com/{{stage}}/a")
    }

    func testOperationLevelServersOverrideBase() {
        let spec = """
        {
          "openapi": "3.0.0",
          "info": { "title": "Multi", "version": "1" },
          "servers": [ { "url": "https://main.example.com" } ],
          "paths": {
            "/a": { "get": { "summary": "a", "responses": {} } },
            "/b": {
              "get": {
                "summary": "b",
                "servers": [ { "url": "https://alt.example.com:9443/api/" } ],
                "responses": {}
              }
            }
          }
        }
        """
        let result = OpenAPIImporter.importSpec(spec)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertEqual(request(result, collection: "未分组", name: "a")?.url, "https://main.example.com/a")
        XCTAssertEqual(request(result, collection: "未分组", name: "b")?.url, "https://alt.example.com:9443/api/b")
    }

    // MARK: 请求体策略

    func testJSONBodyWithoutSchemaOrExampleFallsBackToEmptyObject() {
        let spec = """
        openapi: 3.0.0
        info: { title: B, version: "1" }
        paths:
          /x:
            post:
              summary: x
              requestBody:
                content:
                  application/json: {}
              responses: {}
        """
        let result = OpenAPIImporter.importSpec(spec)
        let req = request(result, collection: "未分组", name: "x")
        XCTAssertEqual(req?.body, .raw(text: "{}", contentType: "application/json"))
    }

    func testMediaTypeExampleBeatsSchemaExampleAndStringSchemaKeepsRawText() {
        let spec = """
        {
          "openapi": "3.0.0",
          "info": { "title": "B", "version": "1" },
          "paths": {
            "/a": {
              "post": {
                "summary": "a",
                "requestBody": {
                  "content": {
                    "application/json": {
                      "example": { "hello": "media" },
                      "schema": { "type": "object", "example": { "hello": "schema" } }
                    }
                  }
                },
                "responses": {}
              }
            },
            "/b": {
              "post": {
                "summary": "b",
                "requestBody": {
                  "content": {
                    "application/json": {
                      "example": "plain text not object",
                      "schema": { "type": "string" }
                    }
                  }
                },
                "responses": {}
              }
            },
            "/c": {
              "post": {
                "summary": "c",
                "requestBody": {
                  "content": {
                    "text/plain": {
                      "example": "hi"
                    },
                    "application/json": {
                      "schema": { "type": "object", "properties": { "k": { "type": "string", "example": "v" } } }
                    }
                  }
                },
                "responses": {}
              }
            }
          }
        }
        """
        let result = OpenAPIImporter.importSpec(spec)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        let a = request(result, collection: "未分组", name: "a")
        guard case .raw(let textA, _)? = a?.body else { return XCTFail("a 应有请求体") }
        XCTAssertEqual(OpenAPIJSON.parse(textA).value?.string("hello"), "media")

        let b = request(result, collection: "未分组", name: "b")
        XCTAssertEqual(b?.body, .raw(text: "plain text not object", contentType: "application/json"))

        // 多个 Content-Type 时优先 JSON，并给跳过提示
        let c = request(result, collection: "未分组", name: "c")
        guard case .raw(let textC, let typeC)? = c?.body else { return XCTFail("c 应有请求体") }
        XCTAssertEqual(typeC, "application/json")
        XCTAssertEqual(OpenAPIJSON.parse(textC).value?.string("k"), "v")
        XCTAssertTrue(result.warnings.contains { $0.contains("已跳过其它 Content-Type「text/plain」") })
    }

    func testUnsupportedBodyContentTypeBecomesRawTextWithWarning() {
        let spec = """
        {
          "openapi": "3.0.0",
          "info": { "title": "B", "version": "1" },
          "paths": {
            "/xml": {
              "post": {
                "summary": "xml",
                "requestBody": {
                  "content": {
                    "application/xml": {
                      "example": "<a/>"
                    }
                  }
                },
                "responses": {}
              }
            }
          }
        }
        """
        let result = OpenAPIImporter.importSpec(spec)
        let req = request(result, collection: "未分组", name: "xml")
        XCTAssertEqual(req?.body, .raw(text: "<a/>", contentType: "application/xml"))
        XCTAssertTrue(result.warnings.contains { $0.contains("按 raw 文本导入") })
    }

    // MARK: 错误结构

    func testEmptyInvalidAndNonObjectInputsReturnErrorsNotCrash() {
        XCTAssertFalse(OpenAPIImporter.importSpec("").isSuccess)
        XCTAssertTrue(OpenAPIImporter.importSpec("").errors.first?.contains("内容为空") == true)

        let badJSON = OpenAPIImporter.importSpec("{ \"openapi\": ")
        XCTAssertFalse(badJSON.isSuccess)
        XCTAssertTrue(badJSON.errors.first?.contains("JSON 解析失败") == true)
        XCTAssertTrue(badJSON.collections.isEmpty)

        let badYAML = OpenAPIImporter.importSpec("openapi: [unclosed\n")
        XCTAssertFalse(badYAML.isSuccess)
        XCTAssertTrue(badYAML.errors.first?.contains("YAML 解析失败") == true)
        XCTAssertTrue(badYAML.errors.first?.contains("行") == true)

        let arrayRoot = OpenAPIImporter.importSpec("[1, 2, 3]")
        XCTAssertFalse(arrayRoot.isSuccess)
        XCTAssertTrue(arrayRoot.errors.first?.contains("根节点必须是一个对象") == true)

        let badUTF8 = OpenAPIImporter.importSpec(data: Data([0xFF, 0xFE, 0x00]))
        XCTAssertFalse(badUTF8.isSuccess)
        XCTAssertTrue(badUTF8.errors.first?.contains("UTF-8") == true)
    }

    func testUnsupportedVersionsAndMissingFieldsReportClearErrors() {
        let missingVersion = OpenAPIImporter.importSpec("info:\n  title: x\n")
        XCTAssertFalse(missingVersion.isSuccess)
        XCTAssertTrue(missingVersion.errors.first?.contains("缺少 openapi") == true)

        let openapi4 = OpenAPIImporter.importSpec("{\"openapi\":\"4.0.0\",\"info\":{},\"paths\":{}}")
        XCTAssertFalse(openapi4.isSuccess)
        XCTAssertTrue(openapi4.errors.first?.contains("不支持的 OpenAPI 版本") == true)

        let swagger3 = OpenAPIImporter.importSpec("{\"swagger\":\"3.0\",\"info\":{},\"paths\":{}}")
        XCTAssertFalse(swagger3.isSuccess)
        XCTAssertTrue(swagger3.errors.first?.contains("不支持的 Swagger 版本") == true)

        let unverified = OpenAPIImporter.importSpec("{\"openapi\":\"3.2.0\",\"info\":{\"title\":\"x\",\"version\":\"1\"},\"paths\":{}}")
        XCTAssertTrue(unverified.isSuccess)
        XCTAssertTrue(unverified.warnings.contains { $0.contains("未验证的 OpenAPI 版本") })

        let noPaths = OpenAPIImporter.importSpec("{\"openapi\":\"3.0.0\",\"info\":{\"title\":\"x\",\"version\":\"1\"}}")
        XCTAssertFalse(noPaths.isSuccess)
        XCTAssertTrue(noPaths.errors.first?.contains("paths") == true)
    }

    func testMalformedOperationsAreSkippedWithWarnings() {
        let spec = """
        {
          "openapi": "3.0.0",
          "info": { "title": "Bad", "version": "1" },
          "paths": {
            "no-slash": { "get": { "summary": "bad", "responses": {} } },
            "/a": {
              "get": "not an object",
              "post": { "summary": "ok", "responses": {} }
            },
            "/b": "not an object"
          }
        }
        """
        let result = OpenAPIImporter.importSpec(spec)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertTrue(result.warnings.contains { $0.contains("不是以 / 开头的路径") })
        XCTAssertTrue(result.warnings.contains { $0.contains("GET /a") && $0.contains("不是对象") })
        XCTAssertTrue(result.warnings.contains { $0.contains("/b") && $0.contains("不是对象") })
        XCTAssertEqual(result.requestCount, 1)
        XCTAssertEqual(result.collections.first?.flattenedRequests().first?.request.name, "ok")
    }

    func testMissingSummaryAndOperationIDFallsBackToMethodAndPath() {
        let spec = """
        openapi: 3.0.0
        info: { title: Names, version: "1" }
        paths:
          /things/{id}:
            patch:
              tags: [" "]
              responses: {}
        """
        let result = OpenAPIImporter.importSpec(spec)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertEqual(result.collections.map(\.name), ["未分组"])
        XCTAssertEqual(result.collections.first?.flattenedRequests().first?.request.name, "PATCH /things/{id}")
    }

    func testImportFromUTF8DataWithBOM() {
        let text = petstoreJSON
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(text.data(using: .utf8)!)
        let result = OpenAPIImporter.importSpec(data: data)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertEqual(result.title, "Pet Store")
    }

    // MARK: 病态输入不崩

    func testMalformedAndPathologicalInputsDoNotCrash() {
        var inputs: [String] = [
            "{",
            "[",
            "\"",
            "'",
            "---",
            ":",
            "-",
            "  -",
            "a: [",
            "a: {",
            "a: \"",
            "a: '",
            ":::",
            "\u{0}\u{1}\u{2}",
            "a: &x *x\n",
            "openapi: 3.0.0\npaths: {}\n",
            "openapi: 3.0.0\npaths: []\n",
            "openapi: 3.0.0\npaths:\n  /a:\n    get:\n      parameters: nope\n      responses: {}\n",
            "openapi: 3.0.1\npaths:\n  /a:\n    get:\n      requestBody: 42\n",
            "openapi: 3.1.0\npaths:\n  /a:\n    get:\n      requestBody: {$ref: '#/components/requestBodies/X'}\n",
            "openapi: 3.0.0\npaths:\n  /a:\n    get:\n      parameters:\n        - 42\n        - in: query\n          name: q\n          schema: 7\n",
            String(repeating: "[", count: 600),
            String(repeating: "{a: ", count: 200) + "1" + String(repeating: "}", count: 200),
            "{\"openapi\":\"3.0.0\",\"info\":{},\"paths\":{\"/a\":{\"get\":{\"responses\":{}}}}} trailing",
            "a:\n" + String(repeating: " ", count: 5000) + "b: 1\n",
            "root:\n" + String(repeating: "- x\n", count: 2000),
            "openapi: 3.0.0\npaths:\n  /a:\n    get:\n      requestBody:\n        content:\n          application/json:\n            schema:\n              type: object\n              properties:\n                self:\n                  $ref: '#/components/schemas/S'\n"
        ]
        // 伪随机可打印字符 + 随机换行/缩进
        var generator = SystemRandomNumberGenerator()
        let alphabet = Array("abc:-[]{}#\"', \n\t|>&*0123456789.~")
        for _ in 0..<30 {
            let count = Int.random(in: 0...200, using: &generator)
            inputs.append(String((0..<count).map { _ in alphabet.randomElement(using: &generator)! }))
        }
        for input in inputs {
            // 只验证不崩、返回结构化结果（成功或 errors 都合法）
            let result = OpenAPIImporter.importSpec(input)
            XCTAssertTrue(result.isSuccess || !result.errors.isEmpty)
            _ = MiniYAML.parse(input)
        }
    }

    // MARK: Swagger 2.0 尽力而为

    func testSwagger2BestEffortConversion() {
        let spec = """
        {
          "swagger": "2.0",
          "info": { "title": "Legacy", "version": "0.9" },
          "host": "legacy.example.com",
          "basePath": "/api",
          "schemes": ["https"],
          "consumes": ["application/json"],
          "securityDefinitions": { "basicAuth": { "type": "basic" } },
          "security": [ { "basicAuth": [] } ],
          "definitions": {
            "User": {
              "type": "object",
              "properties": {
                "id": { "type": "integer" },
                "name": { "type": "string", "example": "bob" }
              }
            }
          },
          "parameters": {
            "limitParam": { "name": "limit", "in": "query", "type": "integer", "default": 10 }
          },
          "paths": {
            "/users": {
              "get": {
                "summary": "List users",
                "tags": ["users"],
                "parameters": [
                  { "name": "page", "in": "query", "type": "integer", "default": 1 },
                  { "$ref": "#/parameters/limitParam" }
                ],
                "responses": { "200": { "description": "ok" } }
              },
              "post": {
                "summary": "Create user",
                "tags": ["users"],
                "parameters": [
                  { "name": "body", "in": "body", "required": true, "schema": { "$ref": "#/definitions/User" } }
                ],
                "responses": { "200": { "description": "ok" } }
              }
            },
            "/login": {
              "post": {
                "summary": "Login",
                "consumes": ["application/x-www-form-urlencoded"],
                "parameters": [
                  { "name": "username", "in": "formData", "type": "string", "required": true },
                  { "name": "password", "in": "formData", "type": "string" }
                ],
                "responses": { "200": { "description": "ok" } }
              }
            },
            "/avatar": {
              "post": {
                "summary": "Upload avatar",
                "consumes": ["multipart/form-data"],
                "parameters": [
                  { "name": "avatar", "in": "formData", "type": "file", "required": true },
                  { "name": "note", "in": "formData", "type": "string" }
                ],
                "responses": { "200": { "description": "ok" } }
              }
            }
          }
        }
        """
        let result = OpenAPIImporter.importSpec(spec)
        XCTAssertTrue(result.isSuccess, "\(result.errors)")
        XCTAssertEqual(result.specVersion, "2.0")
        XCTAssertEqual(result.title, "Legacy")
        XCTAssertTrue(result.warnings.contains { $0.contains("Swagger 2.0") })
        XCTAssertEqual(result.baseURL, "https://legacy.example.com/api")
        XCTAssertEqual(result.collections.map(\.name), ["users", "未分组"])

        let list = request(result, collection: "users", name: "List users")
        XCTAssertEqual(list?.url, "https://legacy.example.com/api/users")
        XCTAssertEqual(list?.queryItems.map(\.key), ["page", "limit"])
        XCTAssertEqual(list?.queryItems.map(\.value), ["1", "10"])

        let create = request(result, collection: "users", name: "Create user")
        guard case .raw(let text, let type)? = create?.body else { return XCTFail("body 参数应转成 requestBody") }
        XCTAssertEqual(type, "application/json")
        XCTAssertEqual(OpenAPIJSON.parse(text).value, .object([
            OpenAPIObjectMember(key: "id", value: .number("0")),
            OpenAPIObjectMember(key: "name", value: .string("bob"))
        ]))

        let login = request(result, collection: "未分组", name: "Login")
        guard case .formUrlEncoded(let loginItems)? = login?.body else { return XCTFail("formData 应转成表单") }
        XCTAssertEqual(loginItems.map(\.key), ["username", "password"])
        XCTAssertEqual(loginItems.map(\.value), ["", ""])

        let avatar = request(result, collection: "未分组", name: "Upload avatar")
        guard case .multipart(let parts)? = avatar?.body else { return XCTFail("file 应转成 multipart 文件分片") }
        XCTAssertEqual(parts[0], .file(name: "avatar", path: "", contentType: nil))
        XCTAssertEqual(parts[1], .text(name: "note", value: ""))

        // securityDefinitions 转换后的认证提示
        XCTAssertTrue(result.warnings.contains { $0.contains("basicAuth（HTTP basic）") })
    }
}
