import XCTest
@testable import TRequestCore

/// `RequestExecution.prepare` 接入集合 / 分组继承：继承头 / 认证先合并进请求 → 前置脚本（可改 / 删）→
/// 变量按五层优先级合并 → `RequestPreparer` 校验（CRLF 规则仍生效）。
final class RequestExecutionInheritanceTests: XCTestCase {

    override func setUp() {
        super.setUp()
        MockURLProtocol.reset()
    }

    private func bearer(_ id: String = "cred-bearer", token: String = "tok-123") -> StoredCredential {
        StoredCredential(id: id, name: "Bearer", kind: .bearer, secret: .bearer(token: token))
    }

    private func basic(_ id: String = "cred-basic") -> StoredCredential {
        StoredCredential(id: id, name: "Basic", kind: .basic, secret: .basic(username: "alice", password: "pw"))
    }

    private func apiKeyQuery(_ id: String = "cred-apikey", name: String = "api_key", key: String = "k-1") -> StoredCredential {
        StoredCredential(id: id, name: "API Key", kind: .apiKey, secret: .apiKey(key: key), queryParamName: name)
    }

    private struct Fixture {
        let request: APIRequest
        let collection: CollectionGroup
        var inheritance: RequestInheritance? { collection.inheritance(forRequestID: request.id) }
    }

    private func makeFixture(
        request: APIRequest,
        collectionVariables: [KeyValueItem] = [],
        collectionHeaders: [KeyValueItem] = [],
        innerHeaders: [KeyValueItem] = [],
        collectionAuth: APIAuthRef? = nil
    ) -> Fixture {
        let inner = CollectionGroup(name: "内层", items: [.request(request)], headers: innerHeaders.isEmpty ? nil : innerHeaders)
        let collection = CollectionGroup(
            name: "集合",
            items: [.group(inner)],
            variables: collectionVariables.isEmpty ? nil : collectionVariables,
            headers: collectionHeaders.isEmpty ? nil : collectionHeaders,
            auth: collectionAuth
        )
        return Fixture(request: request, collection: collection)
    }

    // MARK: - 继承头 / 认证进入 ExecutionPreparation

    func testPrepareAppliesInheritedHeadersAndCollectionAuth() throws {
        let request = APIRequest(name: "R", method: .get, url: "https://api.test/users")
        let fixture = makeFixture(
            request: request,
            collectionHeaders: [KeyValueItem(key: "X-Col", value: "c")],
            innerHeaders: [KeyValueItem(key: "X-Inner", value: "i")],
            collectionAuth: .credentialRef("cred-bearer")
        )
        let credentials = CredentialTable([bearer()])
        let execution = try RequestExecution.prepare(
            request,
            inheritance: fixture.inheritance,
            credentials: credentials
        )
        let prep = try XCTUnwrap(execution.preparation)
        XCTAssertEqual(prep.headerValue(for: "X-Col"), "c")
        XCTAssertEqual(prep.headerValue(for: "X-Inner"), "i")
        XCTAssertEqual(prep.headerValue(for: "Authorization"), "Bearer tok-123", "继承的集合认证仍由 AuthInjector 注入")
        XCTAssertTrue(prep.unresolved.credentials.isEmpty)
        XCTAssertEqual(execution.request.headers.map(\.key), ["X-Col", "X-Inner"], "执行用的有效请求带继承头")
        XCTAssertEqual(execution.request.auth, .credentialRef("cred-bearer"))
        XCTAssertTrue(request.headers.isEmpty, "原请求不被改")
        XCTAssertEqual(request.auth, APIAuthRef.none)
    }

    func testPrepareRequestOwnAuthOverridesInheritedAuth() throws {
        let request = APIRequest(name: "R", method: .get, url: "https://api.test/users", auth: .credentialRef("cred-basic"))
        let fixture = makeFixture(request: request, collectionAuth: .credentialRef("cred-bearer"))
        let execution = try RequestExecution.prepare(
            request,
            inheritance: fixture.inheritance,
            credentials: CredentialTable([bearer(), basic()])
        )
        let prep = try XCTUnwrap(execution.preparation)
        let expected = "Basic " + Data("alice:pw".utf8).base64EncodedString()
        XCTAssertEqual(prep.headerValue(for: "Authorization"), expected)
        XCTAssertEqual(execution.request.auth, .credentialRef("cred-basic"))
    }

    func testPrepareInheritedHeaderPlaceholdersUseCollectionVariablesOverEnvironment() throws {
        let request = APIRequest(name: "R", method: .get, url: "https://api.test/x")
        let fixture = makeFixture(
            request: request,
            collectionVariables: [KeyValueItem(key: "token", value: "col-token")],
            collectionHeaders: [KeyValueItem(key: "X-Token", value: "{{token}}")]
        )
        let env = APIEnvironment(name: "E", variables: [KeyValueItem(key: "token", value: "env-token")])
        let execution = try RequestExecution.prepare(request, environment: env, inheritance: fixture.inheritance)
        let prep = try XCTUnwrap(execution.preparation)
        XCTAssertEqual(prep.headerValue(for: "X-Token"), "col-token", "集合变量 > 环境变量，参与继承头解析")
    }

    // MARK: - 前置脚本与继承的先后顺序

    func testPreScriptSeesInheritedHeadersAndCanSetAnotherHeader() throws {
        let request = APIRequest(
            name: "R",
            method: .get,
            url: "https://api.test/x",
            preRequestScript: "request.setHeader('X-Seen', request.getHeader('X-Col') + ':' + request.getHeader('X-Inner'));"
        )
        let fixture = makeFixture(
            request: request,
            collectionHeaders: [KeyValueItem(key: "X-Col", value: "c")],
            innerHeaders: [KeyValueItem(key: "X-Inner", value: "i")]
        )
        let execution = try RequestExecution.prepare(request, inheritance: fixture.inheritance)
        let prep = try XCTUnwrap(execution.preparation)
        XCTAssertEqual(prep.headerValue(for: "X-Seen"), "c:i", "继承头在前置脚本之前就合并进请求，脚本看得到")
        XCTAssertEqual(prep.headerValue(for: "X-Col"), "c")
        XCTAssertNil(execution.abortedBy)
    }

    func testPreScriptCanDeleteInheritedHeaderAndItIsNotReAdded() throws {
        let request = APIRequest(
            name: "R",
            method: .get,
            url: "https://api.test/x",
            preRequestScript: "request.removeHeader('X-Col');"
        )
        let fixture = makeFixture(
            request: request,
            collectionHeaders: [KeyValueItem(key: "X-Col", value: "c"), KeyValueItem(key: "X-Keep", value: "k")],
            innerHeaders: [KeyValueItem(key: "X-Inner", value: "i")]
        )
        let execution = try RequestExecution.prepare(request, inheritance: fixture.inheritance)
        let prep = try XCTUnwrap(execution.preparation)
        XCTAssertNil(prep.headerValue(for: "X-Col"), "脚本删掉的继承头不能在准备阶段被加回来")
        XCTAssertEqual(prep.headerValue(for: "X-Keep"), "k")
        XCTAssertEqual(prep.headerValue(for: "X-Inner"), "i")
    }

    func testPreScriptCanModifyInheritedHeader() throws {
        let request = APIRequest(
            name: "R",
            method: .get,
            url: "https://api.test/x",
            preRequestScript: "request.setHeader('X-Col', 'changed-by-script');"
        )
        let fixture = makeFixture(request: request, collectionHeaders: [KeyValueItem(key: "X-Col", value: "c")])
        let execution = try RequestExecution.prepare(request, inheritance: fixture.inheritance)
        let prep = try XCTUnwrap(execution.preparation)
        XCTAssertEqual(prep.headerValue(for: "X-Col"), "changed-by-script")
    }

    func testPreScriptErrorStillAbortsWithInheritance() throws {
        let request = APIRequest(
            name: "R",
            method: .get,
            url: "https://api.test/x",
            preRequestScript: "throw new Error('boom');"
        )
        let fixture = makeFixture(request: request, collectionHeaders: [KeyValueItem(key: "X-Col", value: "c")])
        let execution = try RequestExecution.prepare(request, inheritance: fixture.inheritance)
        XCTAssertTrue(execution.isAborted)
        XCTAssertNil(execution.preparation, "前置脚本出错中止发送：不准备请求")
        XCTAssertNotNil(execution.abortedBy)
        XCTAssertEqual(execution.request.headers.map(\.key), ["X-Col"], "出错前的继承头仍体现在有效请求上")
    }

    func testPreScriptEnvSetIsBelowCollectionVariables() throws {
        let request = APIRequest(
            name: "R",
            method: .get,
            url: "https://{{host}}/x",
            preRequestScript: "env.set('host', 'script-env');"
        )
        let fixture = makeFixture(request: request, collectionVariables: [KeyValueItem(key: "host", value: "col.host")])
        let env = APIEnvironment(name: "E", variables: [KeyValueItem(key: "host", value: "env.host")])
        let execution = try RequestExecution.prepare(request, environment: env, inheritance: fixture.inheritance)
        let prep = try XCTUnwrap(execution.preparation)
        XCTAssertEqual(prep.url.host, "col.host", "集合级变量 > 环境变量（含脚本 env.set）")
        XCTAssertEqual(execution.environment["host"], "script-env", "env.set 仍只记在本次执行的环境表里")
    }

    // MARK: - 变量优先级（执行编排）

    func testContextOverridesCollectionAndRequestVariablesWinOverContext() throws {
        let plainRequest = APIRequest(name: "R", method: .get, url: "https://{{host}}/x")
        let fixture = makeFixture(request: plainRequest, collectionVariables: [KeyValueItem(key: "host", value: "col.host")])
        let env = APIEnvironment(name: "E", variables: [KeyValueItem(key: "host", value: "env.host")])

        let withContext = try RequestExecution.prepare(
            plainRequest,
            environment: env,
            context: ["host": "ctx.host"],
            inheritance: fixture.inheritance
        )
        XCTAssertEqual(withContext.preparation?.url.host, "ctx.host", "context > 集合级 > 环境变量")

        let requestWithVars = APIRequest(
            name: "R",
            method: .get,
            url: "https://{{host}}/x",
            variables: [KeyValueItem(key: "host", value: "req.host")]
        )
        let fixtureWithVars = makeFixture(request: requestWithVars, collectionVariables: [KeyValueItem(key: "host", value: "col.host")])
        let withRequestVars = try RequestExecution.prepare(
            requestWithVars,
            environment: env,
            context: ["host": "ctx.host"],
            inheritance: fixtureWithVars.inheritance
        )
        XCTAssertEqual(withRequestVars.preparation?.url.host, "req.host", "请求级 > context")
    }

    func testGroupVariablesResolvedInnerToOuterInExecution() throws {
        let request = APIRequest(name: "R", method: .get, url: "https://{{outer.host}}/{{inner.host}}")
        let inner = CollectionGroup(
            name: "内",
            items: [.request(request)],
            variables: [
                KeyValueItem(key: "inner.host", value: "inner.host"),
                KeyValueItem(key: "both", value: "inner")
            ]
        )
        let outer = CollectionGroup(
            name: "外",
            items: [.group(inner)],
            variables: [
                KeyValueItem(key: "outer.host", value: "outer.host"),
                KeyValueItem(key: "inner.host", value: "outer.host-shadowed")
            ]
        )
        let collection = CollectionGroup(name: "集合", items: [.group(outer)])
        let execution = try RequestExecution.prepare(request, inheritance: collection.inheritance(forRequestID: request.id))
        XCTAssertEqual(execution.preparation?.url.host, "outer.host")
        XCTAssertEqual(execution.preparation?.url.path, "/inner.host", "内层分组变量覆盖外层同名变量")
        XCTAssertTrue(execution.preparation?.unresolved.isEmpty ?? false)
    }

    // MARK: - 继承认证：API Key query 参数 / 显式优先

    func testInheritedAPIKeyQueryAuthInjectsQueryParameter() throws {
        let request = APIRequest(name: "R", method: .get, url: "https://api.test/x")
        let fixture = makeFixture(request: request, collectionAuth: .credentialRef("cred-apikey"))
        let execution = try RequestExecution.prepare(
            request,
            inheritance: fixture.inheritance,
            credentials: CredentialTable([apiKeyQuery()])
        )
        let prep = try XCTUnwrap(execution.preparation)
        let query = URLComponents(url: prep.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(query.first(where: { $0.name == "api_key" })?.value, "k-1")
        XCTAssertTrue(prep.unresolved.credentials.isEmpty)
    }

    func testExplicitQueryParameterWinsOverInheritedAPIKeyAuth() throws {
        let request = APIRequest(
            name: "R",
            method: .get,
            url: "https://api.test/x",
            queryItems: [KeyValueItem(key: "api_key", value: "manual")]
        )
        let fixture = makeFixture(request: request, collectionAuth: .credentialRef("cred-apikey"))
        let execution = try RequestExecution.prepare(
            request,
            inheritance: fixture.inheritance,
            credentials: CredentialTable([apiKeyQuery()])
        )
        let prep = try XCTUnwrap(execution.preparation)
        let query = URLComponents(url: prep.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let apiKeys = query.filter { $0.name == "api_key" }
        XCTAssertEqual(apiKeys.count, 1)
        XCTAssertEqual(apiKeys.first?.value, "manual")
        XCTAssertTrue(prep.notes.contains { $0.contains("显式参数优先") || $0.contains("手写优先") }, "\(prep.notes)")
    }

    // MARK: - run（MockURLProtocol）端到端

    func testRunWithInheritanceSendsInheritedHeadersAndAuth() async throws {
        MockURLProtocol.reset(stub: .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data("{\"ok\":true}".utf8)))
        let request = APIRequest(name: "R", method: .get, url: "https://api.test/users")
        let fixture = makeFixture(
            request: request,
            collectionHeaders: [KeyValueItem(key: "X-Col", value: "c")],
            collectionAuth: .credentialRef("cred-bearer")
        )
        let client = HTTPClient(configuration: MockURLProtocol.makeConfiguration())
        let result = try await RequestExecution.run(
            request,
            inheritance: fixture.inheritance,
            credentials: CredentialTable([bearer()]),
            client: client,
            timeout: 10
        )
        XCTAssertFalse(result.aborted)
        XCTAssertEqual(result.response?.statusCode, 200)
        XCTAssertEqual(result.request.headers.map(\.key), ["X-Col"])
        let sent = try XCTUnwrap(MockURLProtocol.requests.first)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Col"), "c")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Authorization"), "Bearer tok-123")
    }

    func testRunWithoutInheritanceKeepsOldBehavior() async throws {
        MockURLProtocol.reset(stub: .init(statusCode: 200, headers: [:], body: Data("ok".utf8)))
        let request = APIRequest(name: "R", method: .get, url: "https://api.test/users")
        let fixture = makeFixture(
            request: request,
            collectionHeaders: [KeyValueItem(key: "X-Col", value: "c")],
            collectionAuth: .credentialRef("cred-bearer")
        )
        let client = HTTPClient(configuration: MockURLProtocol.makeConfiguration())
        let result = try await RequestExecution.run(
            request,
            credentials: CredentialTable([bearer()]),
            client: client,
            timeout: 10
        )
        XCTAssertFalse(result.aborted)
        XCTAssertEqual(result.request, request, "不传 inheritance：请求原样不动")
        let sent = try XCTUnwrap(MockURLProtocol.requests.first)
        XCTAssertNil(sent.value(forHTTPHeaderField: "X-Col"))
        XCTAssertNil(sent.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNotNil(fixture.inheritance)
    }
}
