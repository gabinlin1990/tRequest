import XCTest
@testable import TRequestCore

/// 多级变量作用域：优先级（请求级 > context > 集合级 > 分组级（由内向外）> 环境变量）、
/// 与 `RequestPreparer.prepare` / `diagnose` 的集成、继承头 / 双认证注入的组合。
final class VariableScopeTests: XCTestCase {

    private func varItem(_ key: String, _ value: String, enabled: Bool = true, isSecret: Bool = false) -> KeyValueItem {
        KeyValueItem(key: key, value: value, enabled: enabled, isSecret: isSecret)
    }

    private func bearer(_ id: String = "cred-bearer", token: String = "tok-123") -> StoredCredential {
        StoredCredential(id: id, name: "Bearer 令牌", kind: .bearer, secret: .bearer(token: token))
    }

    private func basic(_ id: String = "cred-basic", username: String = "alice", password: String = "pw") -> StoredCredential {
        StoredCredential(id: id, name: "Basic", kind: .basic, secret: .basic(username: username, password: password))
    }

    /// 集合 → 外层分组 → 内层分组 → 请求 的嵌层，方便测各层变量 / 请求头 / 认证。
    private struct Fixture {
        let request: APIRequest
        let inner: CollectionGroup
        let outer: CollectionGroup
        let collection: CollectionGroup
        var inheritance: RequestInheritance? { collection.inheritance(forRequestID: request.id) }
    }

    private func makeFixture(
        request: APIRequest,
        outerVariables: [KeyValueItem] = [],
        innerVariables: [KeyValueItem] = [],
        collectionVariables: [KeyValueItem] = [],
        outerHeaders: [KeyValueItem] = [],
        innerHeaders: [KeyValueItem] = [],
        collectionHeaders: [KeyValueItem] = [],
        outerAuth: APIAuthRef? = nil,
        innerAuth: APIAuthRef? = nil,
        collectionAuth: APIAuthRef? = nil
    ) -> Fixture {
        let inner = CollectionGroup(
            name: "内层",
            items: [.request(request)],
            variables: innerVariables.isEmpty ? nil : innerVariables,
            headers: innerHeaders.isEmpty ? nil : innerHeaders,
            auth: innerAuth
        )
        let outer = CollectionGroup(
            name: "外层",
            items: [.group(inner)],
            variables: outerVariables.isEmpty ? nil : outerVariables,
            headers: outerHeaders.isEmpty ? nil : outerHeaders,
            auth: outerAuth
        )
        let collection = CollectionGroup(
            name: "集合",
            items: [.group(outer)],
            variables: collectionVariables.isEmpty ? nil : collectionVariables,
            headers: collectionHeaders.isEmpty ? nil : collectionHeaders,
            auth: collectionAuth
        )
        return Fixture(request: request, inner: inner, outer: outer, collection: collection)
    }

    // MARK: - VariableScope 纯函数

    func testTableIgnoresDisabledAndEmptyKeysAndTrimsKeys() {
        let table = VariableScope.table(from: [
            varItem(" host ", "a"),
            varItem("off", "x", enabled: false),
            varItem("   ", "blank"),
            varItem("", "blank2"),
            varItem("host", "b"),
            varItem("empty", "")
        ])
        XCTAssertEqual(table, ["host": "b", "empty": ""], "key 去空白；同名后写覆盖先写；空值算已定义")
    }

    func testMergedContextLayerPriorityHighToLow() {
        let request = APIRequest(name: "R", variables: [varItem("k", "request")])
        let inner = CollectionGroup(name: "内", variables: [varItem("k", "inner")])
        let outer = CollectionGroup(name: "外", variables: [varItem("k", "outer")])
        let collection = CollectionGroup(name: "C", items: [.group(outer)], variables: [varItem("k", "collection")])
        _ = inner

        let inheritance = RequestInheritance(
            collection: InheritedScope(group: collection),
            ancestorGroups: [InheritedScope(group: inner), InheritedScope(group: outer)]
        )

        // 五层同 key：请求级赢
        var merged = VariableScope.mergedContext(
            environment: ["k": "env"],
            inheritance: inheritance,
            context: ["k": "context"],
            requestVariables: request.variables ?? []
        )
        XCTAssertEqual(merged["k"], "request")

        // 去掉请求级 → context 赢
        merged = VariableScope.mergedContext(environment: ["k": "env"], inheritance: inheritance, context: ["k": "context"], requestVariables: [])
        XCTAssertEqual(merged["k"], "context")

        // 去掉 context → 集合级赢（按规格：集合级 > 分组级）
        merged = VariableScope.mergedContext(environment: ["k": "env"], inheritance: inheritance, context: [:], requestVariables: [])
        XCTAssertEqual(merged["k"], "collection")

        // 去掉集合级 → 内层分组赢（分组仍由内向外）
        let collectionWithoutVars = CollectionGroup(name: "C", items: [.group(outer)])
        let inheritance2 = RequestInheritance(
            collection: InheritedScope(group: collectionWithoutVars),
            ancestorGroups: [InheritedScope(group: inner), InheritedScope(group: outer)]
        )
        merged = VariableScope.mergedContext(environment: ["k": "env"], inheritance: inheritance2, context: [:], requestVariables: [])
        XCTAssertEqual(merged["k"], "inner", "分组由内向外：内层赢外层")

        // 去掉内层 → 外层赢
        let inheritance3 = RequestInheritance(
            collection: InheritedScope(group: collectionWithoutVars),
            ancestorGroups: [InheritedScope(group: outer)]
        )
        merged = VariableScope.mergedContext(environment: ["k": "env"], inheritance: inheritance3, context: [:], requestVariables: [])
        XCTAssertEqual(merged["k"], "outer")

        // 去掉分组 → 环境变量
        let inheritance4 = RequestInheritance(collection: InheritedScope(group: collectionWithoutVars))
        merged = VariableScope.mergedContext(environment: ["k": "env"], inheritance: inheritance4, context: [:], requestVariables: [])
        XCTAssertEqual(merged["k"], "env")

        // 没有 inheritance → 只剩 env + context + 请求级
        merged = VariableScope.mergedContext(environment: ["a": "1", "b": "1"], context: ["b": "2"], requestVariables: [varItem("c", "3")])
        XCTAssertEqual(merged, ["a": "1", "b": "2", "c": "3"])
    }

    func testMergedContextHonoursDisabledAndEmptyKeyInEveryLayer() {
        let request = APIRequest(name: "R", variables: [varItem("k", "req-disabled", enabled: false), varItem("  ", "blank"), varItem("only", "req")])
        let inner = CollectionGroup(name: "内", variables: [varItem("k", "inner-disabled", enabled: false), varItem("", "blank")])
        let collection = CollectionGroup(name: "C", variables: [varItem("k", "collection")])
        let inheritance = RequestInheritance(collection: InheritedScope(group: collection), ancestorGroups: [InheritedScope(group: inner)])
        let merged = VariableScope.mergedContext(
            environment: ["k": "env", "only": "env-only", "envOnly": "e"],
            inheritance: inheritance,
            context: ["k": "ctx"],
            requestVariables: request.variables ?? []
        )
        XCTAssertEqual(merged["k"], "ctx", "请求级禁用的条目不算覆盖；分组禁用 / 空 key 也跳过")
        XCTAssertEqual(merged["only"], "req", "请求级启用条目覆盖 context / env")
        XCTAssertEqual(merged["envOnly"], "e")
        XCTAssertEqual(merged.count, 3, "空 key / 禁用 / 空白 key 不进表")
    }

    func testMergedContextConvenienceOverload() {
        let request = APIRequest(name: "R", url: "https://a", variables: [varItem("reqOnly", "r")])
        let env = APIEnvironment(name: "E", variables: [varItem("host", "env"), varItem("envOnly", "e")])
        let collection = CollectionGroup(name: "C", variables: [varItem("host", "col"), varItem("colOnly", "c")])
        let inheritance = RequestInheritance(collection: InheritedScope(group: collection))
        let merged = VariableScope.mergedContext(environment: env, overrides: ["ctxOnly": "x"], inheritance: inheritance, request: request)
        XCTAssertEqual(merged, [
            "host": "col",
            "envOnly": "e",
            "colOnly": "c",
            "ctxOnly": "x",
            "reqOnly": "r"
        ])
    }

    // MARK: - RequestPreparer 集成

    func testPrepareResolvesVariablesFromEveryLayer() throws {
        let request = APIRequest(
            name: "R",
            url: "https://{{host}}/{{envOnly}}/{{outerOnly}}/{{innerOnly}}/{{collectionOnly}}/{{contextOnly}}/{{requestOnly}}",
            variables: [varItem("host", "request.host"), varItem("requestOnly", "r")]
        )
        let fixture = makeFixture(
            request: request,
            outerVariables: [varItem("outerOnly", "o"), varItem("host", "outer.host")],
            innerVariables: [varItem("innerOnly", "i"), varItem("host", "inner.host")],
            collectionVariables: [varItem("collectionOnly", "c"), varItem("host", "collection.host")]
        )
        let environment = APIEnvironment(name: "E", variables: [varItem("envOnly", "e"), varItem("host", "env.host")])
        let preparation = try RequestPreparer.prepare(
            request,
            environment: environment,
            overrides: ["contextOnly": "x", "host": "context.host"],
            inheritance: fixture.inheritance
        )
        XCTAssertEqual(preparation.url.absoluteString, "https://request.host/e/o/i/c/x/r")
        XCTAssertTrue(preparation.unresolved.isEmpty, "\(preparation.unresolved)")
    }

    func testPrepareWithoutInheritanceKeepsOldBehaviorAndAppliesRequestVariables() throws {
        let request = APIRequest(name: "R", url: "https://{{host}}/{{reqOnly}}", variables: [varItem("reqOnly", "r")])
        let environment = APIEnvironment(name: "E", variables: [varItem("host", "env.host")])
        let fixture = makeFixture(request: request, collectionVariables: [varItem("host", "collection.host")])
        let preparation = try RequestPreparer.prepare(request, environment: environment)
        XCTAssertEqual(preparation.url.absoluteString, "https://env.host/r", "不传 inheritance 不继承集合变量，但请求级变量生效")
        XCTAssertNotNil(fixture.inheritance)
    }

    func testPrepareContextWinsOverCollectionContextAndRequestVariablesWinOverContext() throws {
        let request = APIRequest(name: "R", url: "https://{{host}}", variables: [varItem("host", "req.host")])
        let fixture = makeFixture(request: request, collectionVariables: [varItem("host", "col.host")])
        let env = APIEnvironment(name: "E", variables: [varItem("host", "env.host")])
        let prep = try RequestPreparer.prepare(request, environment: env, overrides: ["host": "ctx.host"], inheritance: fixture.inheritance)
        XCTAssertEqual(prep.url.absoluteString, "https://req.host")

        let plain = APIRequest(name: "R2", url: "https://{{host}}")
        let fixture2 = makeFixture(request: plain, collectionVariables: [varItem("host", "col.host")])
        let prep2 = try RequestPreparer.prepare(plain, environment: env, overrides: ["host": "ctx.host"], inheritance: fixture2.inheritance)
        XCTAssertEqual(prep2.url.absoluteString, "https://ctx.host")
    }

    func testCollectionVariableWinsOverGroupAndEnvironment() throws {
        let request = APIRequest(name: "R", url: "https://{{host}}")
        let fixture = makeFixture(
            request: request,
            outerVariables: [varItem("host", "outer.host")],
            innerVariables: [varItem("host", "inner.host")],
            collectionVariables: [varItem("host", "collection.host")]
        )
        let env = APIEnvironment(name: "E", variables: [varItem("host", "env.host")])
        let prep = try RequestPreparer.prepare(request, environment: env, inheritance: fixture.inheritance)
        XCTAssertEqual(prep.url.absoluteString, "https://collection.host")
    }

    func testDisabledEnvironmentVariableShadowedByCollectionIsNotMissing() throws {
        let request = APIRequest(name: "R", url: "https://{{host}}/{{nope}}")
        let fixture = makeFixture(request: request, collectionVariables: [varItem("host", "collection.host")])
        let env = APIEnvironment(name: "E", variables: [varItem("host", "env.host", enabled: false)])
        let prep = try RequestPreparer.prepare(request, environment: env, inheritance: fixture.inheritance)
        XCTAssertEqual(prep.url.absoluteString, "https://collection.host/%7B%7Bnope%7D%7D")
        XCTAssertEqual(prep.unresolvedVariables, ["nope"], "被更高优先级覆盖的变量不算缺失，只有真正没定义的才上报")
    }

    func testSecretVariableResolvesToPlainValueAtRuntime() throws {
        let environment = APIEnvironment(name: "E", variables: [
            varItem("apiKey", "s3cr3t-value", isSecret: true),
            varItem("host", "api.test")
        ])
        let request = APIRequest(
            name: "R",
            url: "https://{{host}}/x",
            headers: [varItem("X-API-Key", "{{apiKey}}")]
        )
        let prep = try RequestPreparer.prepare(request, environment: environment)
        XCTAssertEqual(prep.headerValue(for: "X-API-Key"), "s3cr3t-value")
        XCTAssertTrue(prep.unresolved.isEmpty)
    }

    // MARK: - 继承头 / 认证 + AuthInjector

    func testPrepareAppliesInheritedHeadersWithRequestOverride() throws {
        let request = APIRequest(
            name: "R",
            method: .get,
            url: "https://api.test/users",
            headers: [varItem("X-Own", "o"), varItem("X-Shared", "req")]
        )
        let fixture = makeFixture(
            request: request,
            outerHeaders: [varItem("X-Outer", "outer"), varItem("X-Shared", "outer")],
            innerHeaders: [varItem("X-Inner", "inner")],
            collectionHeaders: [varItem("X-Col", "c"), varItem("X-Off", "skip", enabled: false), varItem("X-Shared", "col")]
        )
        let prep = try RequestPreparer.prepare(request, environment: nil, inheritance: fixture.inheritance)
        XCTAssertEqual(prep.headerValue(for: "X-Col"), "c")
        XCTAssertEqual(prep.headerValue(for: "X-Outer"), "outer")
        XCTAssertEqual(prep.headerValue(for: "X-Inner"), "inner")
        XCTAssertEqual(prep.headerValue(for: "X-Shared"), "req", "同名：请求自身 > 内层 / 外层 / 集合")
        XCTAssertEqual(prep.headerValue(for: "X-Own"), "o")
        XCTAssertNil(prep.headerValue(for: "X-Off"))
        XCTAssertEqual(request.headers.map(\.key), ["X-Own", "X-Shared"], "原请求不被改")
    }

    func testPrepareInheritedHeadersResolvedWithCollectionVariables() throws {
        let request = APIRequest(name: "R", method: .get, url: "https://api.test/x")
        let fixture = makeFixture(
            request: request,
            collectionVariables: [varItem("token", "col-token")],
            collectionHeaders: [varItem("X-Token", "{{token}}"), varItem("Accept", "application/json")]
        )
        let env = APIEnvironment(name: "E", variables: [varItem("token", "env-token")])
        let prep = try RequestPreparer.prepare(request, environment: env, inheritance: fixture.inheritance)
        XCTAssertEqual(prep.headerValue(for: "X-Token"), "col-token", "集合变量（高于环境变量）参与继承头占位符解析")
        XCTAssertEqual(prep.headerValue(for: "Accept"), "application/json")
        XCTAssertTrue(prep.unresolved.isEmpty)
    }

    func testPrepareInheritsCollectionAuthWhenRequestAuthIsNone() throws {
        let request = APIRequest(name: "R", method: .get, url: "https://api.test/x")
        let fixture = makeFixture(request: request, collectionAuth: .credentialRef("cred-bearer"))
        let credentials = CredentialTable([bearer()])
        let prep = try RequestPreparer.prepare(request, environment: nil, inheritance: fixture.inheritance, credentials: credentials)
        XCTAssertEqual(prep.headerValue(for: "Authorization"), "Bearer tok-123")
        XCTAssertTrue(prep.unresolved.credentials.isEmpty)
        XCTAssertEqual(fixture.inheritance?.effectiveAuth(for: request), .credentialRef("cred-bearer"))
    }

    func testPrepareNearestGroupAuthWinsOverOuterAndCollection() throws {
        let request = APIRequest(name: "R", method: .get, url: "https://api.test/x")
        let fixture = makeFixture(
            request: request,
            outerAuth: .credentialRef("cred-outer"),
            innerAuth: .credentialRef("cred-inner"),
            collectionAuth: .credentialRef("cred-col")
        )
        let credentials = CredentialTable([
            bearer("cred-col", token: "col"),
            bearer("cred-outer", token: "outer"),
            bearer("cred-inner", token: "inner")
        ])
        let prep = try RequestPreparer.prepare(request, environment: nil, inheritance: fixture.inheritance, credentials: credentials)
        XCTAssertEqual(prep.headerValue(for: "Authorization"), "Bearer inner")
    }

    func testPrepareRequestOwnAuthOverridesInheritedAuth() throws {
        let request = APIRequest(name: "R", method: .get, url: "https://api.test/x", auth: .credentialRef("cred-basic"))
        let fixture = makeFixture(request: request, collectionAuth: .credentialRef("cred-bearer"))
        let credentials = CredentialTable([bearer(), basic()])
        let prep = try RequestPreparer.prepare(request, environment: nil, inheritance: fixture.inheritance, credentials: credentials)
        let expected = "Basic " + Data("alice:pw".utf8).base64EncodedString()
        XCTAssertEqual(prep.headerValue(for: "Authorization"), expected)
        XCTAssertTrue(prep.unresolved.credentials.isEmpty)
    }

    func testPrepareExplicitRequestHeaderWinsOverInheritedAuthInjection() throws {
        let request = APIRequest(
            name: "R",
            method: .get,
            url: "https://api.test/x",
            headers: [varItem("Authorization", "Custom xyz")]
        )
        let fixture = makeFixture(request: request, collectionAuth: .credentialRef("cred-bearer"))
        let credentials = CredentialTable([bearer()])
        let prep = try RequestPreparer.prepare(request, environment: nil, inheritance: fixture.inheritance, credentials: credentials)
        XCTAssertEqual(prep.headerValue(for: "Authorization"), "Custom xyz", "显式请求头优先，认证注入不覆盖")
        XCTAssertTrue(prep.notes.contains { $0.contains("手写优先") }, "仍记一条手写优先说明：\(prep.notes)")
        XCTAssertTrue(prep.unresolved.credentials.isEmpty)
    }

    func testPrepareInheritedAuthorizationHeaderCountsAsExplicitOverAuthInjection() throws {
        let request = APIRequest(name: "R", method: .get, url: "https://api.test/x")
        let fixture = makeFixture(
            request: request,
            collectionHeaders: [varItem("Authorization", "Bearer inherited-literal")],
            collectionAuth: .credentialRef("cred-bearer")
        )
        let credentials = CredentialTable([bearer()])
        let prep = try RequestPreparer.prepare(request, environment: nil, inheritance: fixture.inheritance, credentials: credentials)
        XCTAssertEqual(prep.headerValue(for: "Authorization"), "Bearer inherited-literal", "继承头 + 认证注入仍遵守显式同名头优先")
        XCTAssertTrue(prep.notes.contains { $0.contains("手写优先") })
        XCTAssertTrue(prep.unresolved.credentials.isEmpty)
    }

    func testPrepareInheritedHeaderWithCRLFOrNewlineFromVariableIsRejected() throws {
        let request = APIRequest(name: "R", method: .get, url: "https://api.test/x")
        let fixture = makeFixture(
            request: request,
            collectionVariables: [varItem("bad", "ok\r\nX-Evil: 1")],
            collectionHeaders: [varItem("X-Good", "fine"), varItem("X-Bad", "{{bad}}")]
        )
        let prep = try RequestPreparer.prepare(request, environment: nil, inheritance: fixture.inheritance)
        XCTAssertEqual(prep.headerValue(for: "X-Good"), "fine")
        XCTAssertNil(prep.headerValue(for: "X-Bad"), "继承头展开变量后含 CRLF 照样按 CRLF 规则跳过")
        XCTAssertNil(prep.headerValue(for: "X-Evil"), "不能注入额外请求头")
        XCTAssertTrue(prep.warnings.contains { $0.contains("X-Bad") }, "\(prep.warnings)")
    }

    func testPrepareInheritedAuthMissingCredentialIsReportedUnresolved() throws {
        let request = APIRequest(name: "R", method: .get, url: "https://api.test/x")
        let fixture = makeFixture(request: request, collectionAuth: .credentialRef("cred-missing"))
        let prep = try RequestPreparer.prepare(request, environment: nil, inheritance: fixture.inheritance, credentials: CredentialTable([]))
        XCTAssertNil(prep.headerValue(for: "Authorization"))
        XCTAssertEqual(prep.unresolved.credentials, ["cred-missing"], "继承来的凭证引用缺失同样记未解析凭证，不拦发送")
    }

    func testPrepareInheritedVariablesResolveInQueryAndBody() throws {
        let request = APIRequest(
            name: "R",
            method: .post,
            url: "https://api.test/x",
            queryItems: [varItem("q", "{{reqVar}}")],
            body: .rawJSON("{\"token\": \"{{colVar}}\", \"nested\": \"{{groupVar}}\"}"),
            variables: [varItem("reqVar", "req-value")]
        )
        let fixture = makeFixture(
            request: request,
            outerVariables: [varItem("groupVar", "from-outer-group")],
            collectionVariables: [varItem("colVar", "from-collection")]
        )
        let prep = try RequestPreparer.prepare(request, environment: nil, inheritance: fixture.inheritance)
        let query = URLComponents(url: prep.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(query.first(where: { $0.name == "q" })?.value, "req-value")
        let body = String(decoding: prep.body ?? Data(), as: UTF8.self)
        XCTAssertEqual(body, "{\"token\": \"from-collection\", \"nested\": \"from-outer-group\"}")
        XCTAssertTrue(prep.unresolved.isEmpty)
    }

    // MARK: - diagnose

    func testDiagnoseWithInheritanceCoversScopedVariablesAndInheritedHeaders() {
        let request = APIRequest(
            name: "R",
            method: .get,
            url: "https://api.test/{{colVar}}/{{missing}}",
            headers: [varItem("X-Key", "{{groupVar}}")]
        )
        let fixture = makeFixture(
            request: request,
            outerVariables: [varItem("outerVar", "o")],
            innerVariables: [varItem("groupVar", "g")],
            collectionVariables: [varItem("colVar", "c")],
            collectionHeaders: [varItem("X-Inherited", "{{outerVar}}")],
            collectionAuth: .credentialRef("cred-bearer")
        )
        let presence = CredentialPresenceTable([bearer()])
        let unresolved = RequestPreparer.diagnose(
            request,
            environment: APIEnvironment(name: "E", variables: [varItem("envVar", "e")]),
            inheritance: fixture.inheritance,
            presence: presence
        )
        XCTAssertEqual(unresolved.variables, ["missing"], "集合 / 分组 / 继承头里的变量都算已定义，只剩真正缺的")
        XCTAssertTrue(unresolved.credentials.isEmpty, "继承的认证凭证在 presence 里 → 不算未解析")
    }

    func testDiagnoseReportsMissingInheritedCredential() {
        let request = APIRequest(name: "R", method: .get, url: "https://api.test/{{colVar}}")
        let fixture = makeFixture(
            request: request,
            collectionVariables: [varItem("colVar", "c")],
            collectionAuth: .credentialRef("cred-missing")
        )
        let unresolved = RequestPreparer.diagnose(
            request,
            inheritance: fixture.inheritance,
            presence: CredentialPresenceTable([])
        )
        XCTAssertEqual(unresolved.variables, [])
        XCTAssertEqual(unresolved.credentials, ["cred-missing"])
        XCTAssertEqual(unresolved.hint, "未解析凭证：cred-missing")
    }

    func testDiagnoseVariablesOverloadWithInheritance() {
        let request = APIRequest(
            name: "R",
            method: .get,
            url: "https://api.test/{{colVar}}/{{ctxVar}}/{{reqVar}}/{{missing}}",
            variables: [varItem("reqVar", "r")]
        )
        let fixture = makeFixture(request: request, collectionVariables: [varItem("colVar", "c")])
        let unresolved = RequestPreparer.diagnose(
            request,
            variables: ["ctxVar": "x"],
            inheritance: fixture.inheritance
        )
        XCTAssertEqual(unresolved.variables, ["missing"])
    }

    func testDiagnoseWithoutInheritanceStillReportsCollectionScopedPlaceholdersMissing() {
        let request = APIRequest(name: "R", method: .get, url: "https://api.test/{{colVar}}")
        let fixture = makeFixture(request: request, collectionVariables: [varItem("colVar", "c")])
        let unresolved = RequestPreparer.diagnose(request, environment: nil)
        XCTAssertEqual(unresolved.variables, ["colVar"], "不传 inheritance = 旧行为（集合变量不参与）")
        XCTAssertNotNil(fixture.inheritance)
    }
}
