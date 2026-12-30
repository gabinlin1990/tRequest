import XCTest
@testable import TRequestCore

/// Postman `pm.*` 兼容垫片（`Scripting/PmShim.swift`）：映射表、失败语义、安全边界、与现有桥接共存。
final class PmShimTests: XCTestCase {

    // MARK: - 辅助

    private func makeRequest(
        method: String = "GET",
        url: String = "https://api.test/v1/items",
        headers: [ScriptHeader] = [],
        queryItems: [ScriptHeader] = [],
        body: String = "",
        bodyEditable: Bool = true
    ) -> ScriptRequest {
        ScriptRequest(method: method, url: url, headers: headers, queryItems: queryItems, body: body, bodyEditable: bodyEditable)
    }

    private func makeSnapshot(
        status: Int = 200,
        headers: [String: String] = ["Content-Type": "application/json", "X-Trace": "abc"],
        durationMs: Double = 12.5,
        body: String = "{\"id\":7,\"name\":\"alice\"}",
        bodyTruncated: Bool = false
    ) -> ScriptResponseSnapshot {
        ScriptResponseSnapshot(
            statusCode: status,
            headers: headers,
            durationMs: durationMs,
            bodyText: body,
            bodyByteCount: body.utf8.count,
            bodyTruncated: bodyTruncated
        )
    }

    @discardableResult
    private func runPre(
        _ script: String,
        request: ScriptRequest? = nil,
        environment: [String: String] = [:],
        context: [String: String] = [:],
        collectionVariables: [String: String] = [:]
    ) -> PreRequestScriptResult {
        ScriptEngine.runPreRequest(
            script: script,
            request: request ?? makeRequest(),
            environment: environment,
            context: context,
            collectionVariables: collectionVariables
        )
    }

    @discardableResult
    private func runPost(
        _ script: String,
        response: ScriptResponseSnapshot? = nil,
        environment: [String: String] = [:],
        context: [String: String] = [:],
        collectionVariables: [String: String] = [:],
        request: ScriptRequest? = nil
    ) -> PostResponseScriptResult {
        ScriptEngine.runPostResponse(
            script: script,
            response: response ?? makeSnapshot(),
            environment: environment,
            context: context,
            collectionVariables: collectionVariables,
            request: request
        )
    }

    // MARK: - 暴露范围与共存

    func testPmIsExposedAlongsideExistingGlobalsInPreRequest() {
        let script = """
        var names = ['pm', 'env', 'context', 'assert', 'console', 'request', 'credential', 'postman'];
        var missing = names.filter(function (n) { return typeof globalThis[n] === 'undefined'; });
        console.log('missing=' + missing.join(','));
        console.log('response=' + typeof globalThis.response);
        console.log('pm=' + [
          typeof pm.test, typeof pm.expect, typeof pm.variables, typeof pm.environment,
          typeof pm.globals, typeof pm.collectionVariables, typeof pm.request, typeof pm.response
        ].join(','));
        """
        let result = runPre(script)
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, [
            "missing=",
            "response=undefined",
            "pm=function,function,object,object,object,object,object,undefined"
        ])
    }

    func testPmResponseOnlyExistsInPostResponseAndPmRequestUsesPassedSnapshot() {
        let withoutRequest = runPost("console.log(typeof pm.response + ',' + typeof pm.request + ',' + typeof globalThis.request);")
        XCTAssertNil(withoutRequest.error, withoutRequest.error?.message ?? "")
        XCTAssertEqual(withoutRequest.logs, ["object,undefined,undefined"])

        let withRequest = runPost(
            "console.log(typeof globalThis.request + ',' + pm.request.method + ',' + pm.request.url.toString());",
            request: makeRequest(method: "POST", url: "https://api.test/v1/orders")
        )
        XCTAssertNil(withRequest.error, withRequest.error?.message ?? "")
        XCTAssertEqual(withRequest.logs, ["undefined,POST,https://api.test/v1/orders"])
    }

    func testPmPropertyWhitelistIsExactlyTheSupportedSurface() {
        let pre = runPre("console.log(Object.getOwnPropertyNames(pm).sort().join(','));")
        XCTAssertNil(pre.error, pre.error?.message ?? "")
        XCTAssertEqual(pre.logs, ["collectionVariables,environment,expect,globals,request,test,variables"])

        // 后置：response 也在；没传 request 快照时没有 pm.request（这里没传 request）。
        let post = runPost("console.log(Object.getOwnPropertyNames(pm).sort().join(','));")
        XCTAssertNil(post.error, post.error?.message ?? "")
        XCTAssertEqual(post.logs, ["collectionVariables,environment,expect,globals,response,test,variables"])
    }

    func testPmDoesNotOverrideConsoleOrExistingAssertObjects() {
        let script = """
        console.log('typeof=' + typeof console.log + ',' + typeof console.warn + ',' + typeof console.error + ',' + typeof assert.status + ',' + typeof env.set + ',' + typeof context.set + ',' + typeof request.setHeader + ',' + typeof credential);
        console.log('pmLog=' + typeof pm.log + ',' + typeof pm.console);
        """
        let result = runPre(script)
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, [
            "typeof=function,function,function,function,function,function,function,function",
            "pmLog=undefined,undefined"
        ])
    }

    // MARK: - 变量映射

    func testPmEnvironmentMapsToEnvBridge() {
        let script = """
        pm.environment.set('token', 'abc');
        console.log('get=' + pm.environment.get('token'));
        console.log('has=' + pm.environment.has('token') + ',' + pm.environment.has('missing'));
        env.set('native', '1');
        console.log('sync=' + pm.environment.get('native') + ',' + env.get('token'));
        console.log('unset=' + pm.environment.unset('token') + ',' + pm.environment.has('token') + ',' + (pm.environment.get('token') === null));
        """
        let result = runPre(script, environment: ["seed": "s"])
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, [
            "get=abc",
            "has=true,false",
            "sync=1,abc",
            "unset=true,false,true"
        ])
        XCTAssertEqual(result.environment, ["seed": "s", "native": "1"])
        XCTAssertEqual(result.environmentMutations, [
            .set(key: "token", value: "abc"),
            .set(key: "native", value: "1"),
            .unset(key: "token")
        ])
        XCTAssertTrue(result.context.isEmpty, "pm.environment 不写 context")
    }

    func testPmVarsSetGetUnsetHasMapToContextWithEnvFallback() {
        let script = """
        console.log('ctx=' + pm.variables.get('token'));
        console.log('fallback=' + pm.variables.get('onlyEnv'));
        console.log('has=' + pm.variables.has('token') + ',' + pm.variables.has('onlyEnv') + ',' + pm.variables.has('nope'));
        pm.variables.set('token', 'new');
        pm.variables.set('extra', 'x');
        console.log('ctx.set=' + context.get('token') + ',' + context.get('extra'));
        console.log('env.untouched=' + env.get('token'));
        console.log('after=' + pm.variables.get('token'));
        console.log('unset=' + pm.variables.unset('extra') + ',' + context.has('extra'));
        """
        let result = runPre(script, environment: ["token": "env", "onlyEnv": "e2"], context: ["token": "ctx"])
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, [
            "ctx=ctx",
            "fallback=e2",
            "has=true,true,false",
            "ctx.set=new,x",
            "env.untouched=env",
            "after=new",
            "unset=true,false"
        ])
        XCTAssertEqual(result.context, ["token": "new"])
        XCTAssertEqual(result.contextMutations, [
            .set(key: "token", value: "new"),
            .set(key: "extra", value: "x"),
            .unset(key: "extra")
        ])
        XCTAssertEqual(result.environment, ["token": "env", "onlyEnv": "e2"], "pm.variables.set 不改环境变量")
    }

    func testPmGlobalsMapToContext() {
        let script = """
        pm.globals.set('g', '1');
        console.log('globals=' + pm.globals.get('g') + ',' + pm.globals.has('g') + ',' + context.get('g'));
        console.log('fallback=' + (pm.globals.get('missing') === null));
        pm.globals.unset('g');
        console.log('after=' + pm.globals.has('g') + ',' + context.has('g'));
        """
        let result = runPre(script)
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, ["globals=1,true,1", "fallback=true", "after=false,false"])
        XCTAssertTrue(result.context.isEmpty)
        XCTAssertEqual(result.contextMutations, [.set(key: "g", value: "1"), .unset(key: "g")])
    }

    func testPmCollectionVariablesReadCollectionScopeAndAreReadOnly() {
        let script = """
        console.log('get=' + pm.collectionVariables.get('baseUrl'));
        console.log('has=' + pm.collectionVariables.has('baseUrl') + ',' + pm.collectionVariables.has('missing'));
        console.log('fallback=' + (pm.collectionVariables.get('missing') === null));
        console.log('env=' + (pm.collectionVariables.get('onlyEnv') === null));
        console.log('ctx=' + (pm.collectionVariables.get('onlyContext') === null));
        pm.collectionVariables.set('x', '1');
        console.log('unset=' + pm.collectionVariables.unset('x'));
        console.log('after=' + pm.collectionVariables.get('baseUrl'));
        """
        let result = runPre(
            script,
            environment: ["onlyEnv": "e"],
            context: ["onlyContext": "c"],
            collectionVariables: ["baseUrl": "https://api.example.com", "off": ""]
        )
        XCTAssertNil(result.error, result.error?.message ?? "")
        let warnings = result.logs.filter { $0.contains("pm.collectionVariables 只读") }
        XCTAssertEqual(warnings.count, 1, "写入只记一条 warning：\(result.logs)")
        // warning 在第一次 set 时输出（位于 unset 那行之前）。
        XCTAssertEqual(result.logs.first, "get=https://api.example.com", "读不打 warning：\(result.logs)")
        XCTAssertTrue(result.logs.contains("has=true,false"))
        XCTAssertTrue(result.logs.contains("fallback=true"))
        XCTAssertTrue(result.logs.contains("env=true"), "pm.collectionVariables 不读环境变量")
        XCTAssertTrue(result.logs.contains("ctx=true"), "pm.collectionVariables 不读 context")
        XCTAssertTrue(result.logs.contains("after=https://api.example.com"), "写入被忽略，读到的仍是集合变量")
        XCTAssertEqual(result.logs.count, 8)
        XCTAssertEqual(result.context, ["onlyContext": "c"], "collectionVariables 不写 context")
        XCTAssertEqual(result.environment, ["onlyEnv": "e"], "collectionVariables 不写 env")
        XCTAssertTrue(result.environmentMutations.isEmpty)
        XCTAssertTrue(result.contextMutations.isEmpty)
    }

    func testPmCollectionVariablesWithoutCollectionContextReturnEmpty() {
        let script = """
        console.log('get=' + pm.collectionVariables.get('x'));
        console.log('has=' + pm.collectionVariables.has('x'));
        """
        let result = runPre(script)
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, ["get=null", "has=false"], "没有集合变量时不打 warning，只读空值")
    }

    func testPmCollectionVariablesReadableInPostResponse() {
        let script = "console.log(pm.collectionVariables.get('baseUrl') + pm.response.code);"
        let result = runPost(script, collectionVariables: ["baseUrl": "https://api.example.com/"])
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, ["https://api.example.com/200"])
    }

    // MARK: - pm.request

    func testPmRequestUrlAndMethod() {
        let request = makeRequest(method: "PATCH", url: "https://api.test/v1/items?page=2")
        let result = runPre(
            """
            console.log(pm.request.url.toString());
            console.log(pm.request.url.raw);
            console.log(pm.request.method);
            """,
            request: request
        )
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, [
            "https://api.test/v1/items?page=2",
            "https://api.test/v1/items?page=2",
            "PATCH"
        ])
        XCTAssertFalse(result.requestModified)
    }

    func testPmRequestHeadersGetSetUpsertAddRemove() {
        let request = makeRequest(
            method: "POST",
            headers: [ScriptHeader(name: "Accept", value: "application/json"), ScriptHeader(name: "X-Old", value: "1")]
        )
        let script = """
        console.log('missing=' + (pm.request.headers.get('X-None') === null));
        console.log('get=' + pm.request.headers.get('accept'));
        pm.request.headers.set('X-Old', '2');
        pm.request.headers.upsert('X-New', 'a');
        pm.request.headers.upsert('X-New', 'b');
        pm.request.headers.add('X-Add', 'one');
        pm.request.headers.set('x-lower', 'L');
        pm.request.headers.remove('Accept');
        console.log('has=' + pm.request.headers.has('X-New') + ',' + pm.request.headers.has('Accept'));
        console.log('values=' + pm.request.headers.get('X-Old') + ',' + pm.request.headers.get('X-New') + ',' + pm.request.headers.get('X-Lower'));
        """
        let result = runPre(script, request: request)
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, [
            "missing=true",
            "get=application/json",
            "has=true,false",
            "values=2,b,L"
        ])
        XCTAssertTrue(result.requestModified)
        XCTAssertEqual(result.request.headers, [
            ScriptHeader(name: "X-Old", value: "2"),
            ScriptHeader(name: "X-New", value: "b"),
            ScriptHeader(name: "X-Add", value: "one"),
            ScriptHeader(name: "x-lower", value: "L")
        ])
    }

    func testPmRequestHeadersSetRejectsInvalidHeaderThroughHostError() {
        let script = """
        try {
          pm.request.headers.set('X Bad', '1');
          console.log('no-error');
        } catch (error) {
          console.log('caught=' + error.message);
        }
        """
        let result = runPre(script)
        XCTAssertNil(result.error, "try/catch 之后脚本继续执行")
        XCTAssertEqual(result.logs.count, 1)
        XCTAssertTrue(result.logs[0].hasPrefix("caught="), result.logs[0])
        XCTAssertTrue(result.logs[0].contains("非法字符"), result.logs[0])
        XCTAssertTrue(result.request.headers.isEmpty)
    }

    func testPmRequestBodyRawForEditableAndNullForUnsupported() {
        let raw = runPre(
            """
            console.log(pm.request.body.raw);
            console.log(pm.request.body.mode);
            console.log(String(pm.request.body));
            """,
            request: makeRequest(method: "POST", body: "{\"a\":1}", bodyEditable: true)
        )
        XCTAssertNil(raw.error, raw.error?.message ?? "")
        XCTAssertEqual(raw.logs, ["{\"a\":1}", "raw", "{\"a\":1}"])

        let unsupported = runPre(
            "console.log(pm.request.body === null);",
            request: makeRequest(method: "POST", body: "", bodyEditable: false)
        )
        XCTAssertNil(unsupported.error, unsupported.error?.message ?? "")
        XCTAssertEqual(unsupported.logs.count, 2)
        XCTAssertTrue(unsupported.logs[0].contains("pm.request.body 仅支持 raw"), unsupported.logs[0])
        XCTAssertEqual(unsupported.logs[1], "true")
    }

    // MARK: - pm.response

    func testPmResponseCodeStatusTimeSizeHeadersText() {
        let headerBytes = "Content-Type: application/json\r\n".utf8.count + "X-Trace: abc\r\n".utf8.count
        let body = "{\"id\":7,\"name\":\"alice\"}"
        let script = """
        console.log('code=' + pm.response.code);
        console.log('status=' + pm.response.status);
        console.log('time=' + pm.response.responseTime);
        console.log('size=' + pm.response.size().body + ',' + pm.response.size().header + ',' + pm.response.size().total);
        console.log('header=' + pm.response.headers.get('content-type') + ',' + (pm.response.headers.get('X-Missing') === null));
        console.log('has=' + pm.response.headers.has('x-trace') + ',' + pm.response.headers.has('X-Missing'));
        console.log('text=' + pm.response.text());
        """
        let result = runPost(script, response: makeSnapshot(status: 201, body: body))
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, [
            "code=201",
            "status=Created",
            "time=12.5",
            "size=\(body.utf8.count),\(headerBytes),\(body.utf8.count + headerBytes)",
            "header=application/json,true",
            "has=true,false",
            "text=\(body)"
        ])
    }

    func testPmResponseStatusTextForOkAndUnknownStatus() {
        let ok = runPost("console.log(pm.response.status);", response: makeSnapshot(status: 200))
        XCTAssertEqual(ok.logs, ["OK"])

        let unknown = runPost("console.log('[' + pm.response.status + ']');", response: makeSnapshot(status: 599))
        XCTAssertNil(unknown.error, unknown.error?.message ?? "")
        XCTAssertEqual(unknown.logs, ["[]"])
    }

    func testPmResponseJsonParsesBody() {
        let script = """
        pm.test('json body', function () {
          var body = pm.response.json();
          pm.expect(body.id).to.equal(7);
          pm.expect(body.name).to.equal('alice');
          pm.expect(pm.response.json().items.length).to.equal(2);
        });
        """
        let result = runPost(script, response: makeSnapshot(body: "{\"id\":7,\"name\":\"alice\",\"items\":[1,2]}"))
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.assertions.count, 1)
        XCTAssertEqual(result.assertions.first?.name, "json body")
        XCTAssertEqual(result.assertions.first?.passed, true)
    }

    func testPmResponseJsonThrowsOnInvalidJSON() {
        let topLevel = runPost("pm.response.json();", response: makeSnapshot(body: "not json"))
        XCTAssertEqual(topLevel.error?.kind, .runtime)
        XCTAssertTrue(topLevel.error?.message.contains("pm.response.json() 失败") ?? false, topLevel.error?.message ?? "")
        XCTAssertTrue(topLevel.error?.message.contains("不是合法 JSON") ?? false, topLevel.error?.message ?? "")
        XCTAssertTrue(topLevel.assertions.isEmpty)

        let insideTest = runPost(
            """
            pm.test('invalid json', function () { pm.response.json(); });
            context.set('after', 'yes');
            """,
            response: makeSnapshot(body: "not json")
        )
        XCTAssertNil(insideTest.error, "pm.test 内抛错被捕获，脚本继续")
        XCTAssertEqual(insideTest.context["after"], "yes")
        XCTAssertEqual(insideTest.assertions.count, 1)
        XCTAssertEqual(insideTest.assertions.first?.name, "invalid json")
        XCTAssertEqual(insideTest.assertions.first?.passed, false)
        XCTAssertTrue(insideTest.assertions.first?.message.contains("不是合法 JSON") ?? false, insideTest.assertions.first?.message ?? "")
    }

    func testPmResponseJsonThrowsOnTruncatedBody() {
        let topLevel = runPost("pm.response.json();", response: makeSnapshot(body: "{\"id\":7", bodyTruncated: true))
        XCTAssertEqual(topLevel.error?.kind, .runtime)
        XCTAssertTrue(topLevel.error?.message.contains("截断") ?? false, topLevel.error?.message ?? "")

        let insideTest = runPost(
            "pm.test('truncated', function () { pm.response.json(); });",
            response: makeSnapshot(body: "{\"id\":7", bodyTruncated: true)
        )
        XCTAssertNil(insideTest.error)
        XCTAssertEqual(insideTest.assertions.count, 1)
        XCTAssertEqual(insideTest.assertions.first?.passed, false)
        XCTAssertTrue(insideTest.assertions.first?.message.contains("截断") ?? false, insideTest.assertions.first?.message ?? "")
    }

    // MARK: - pm.response.to.have.status

    func testPmResponseToHaveStatusPassRecordsNothing() {
        let script = """
        pm.response.to.have.status(200);
        pm.response.to.have.status('200');
        pm.response.to.have.status('OK');
        context.set('reached', 'yes');
        """
        let result = runPost(script, response: makeSnapshot(status: 200))
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertTrue(result.assertions.isEmpty, "满足时不记断言：\(result.assertions)")
        XCTAssertEqual(result.context["reached"], "yes")
    }

    func testPmResponseToHaveStatusFailureRecordsAssertionInsteadOfThrowing() {
        let script = """
        pm.response.to.have.status(200);
        context.set('reached', 'yes');
        """
        let result = runPost(script, response: makeSnapshot(status: 404))
        XCTAssertNil(result.error, "不 throw，脚本继续")
        XCTAssertEqual(result.context["reached"], "yes")
        XCTAssertEqual(result.assertions.count, 1)
        let outcome = result.assertions[0]
        XCTAssertEqual(outcome.name, "status")
        XCTAssertEqual(outcome.kind, .statusEquals)
        XCTAssertEqual(outcome.passed, false)
        XCTAssertEqual(outcome.actual, "404")
        XCTAssertEqual(outcome.expected, "200")
        XCTAssertTrue(outcome.message.contains("期望状态码 200，实际 404"), outcome.message)
        XCTAssertTrue(result.hasFailedAssertions)
    }

    func testPmResponseToHaveStatusAcceptsNumericStringAndStatusText() {
        let result = runPost(
            """
            pm.response.to.have.status('OK');
            pm.response.to.have.status('404');
            pm.response.to.have.status('Not Found');
            """,
            response: makeSnapshot(status: 404)
        )
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.assertions.count, 1)
        XCTAssertEqual(result.assertions.first?.passed, false)
        XCTAssertEqual(result.assertions.first?.expected, "OK")
    }

    func testPmResponseToHaveStatusFailureInsidePmTestStillRecordsFailedAssertion() {
        let result = runPost(
            "pm.test('status ok', function () { pm.response.to.have.status(201); });",
            response: makeSnapshot(status: 200)
        )
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertTrue(result.hasFailedAssertions)
        XCTAssertEqual(result.assertions.first?.name, "status")
        XCTAssertEqual(result.assertions.first?.passed, false)
        XCTAssertEqual(result.assertions.first?.expected, "201")
    }

    // MARK: - pm.expect

    func testPmExpectMatchersPassWithoutRecordingAssertions() {
        let script = """
        pm.expect(2).to.equal(2);
        pm.expect('a').to.eq('a');
        pm.expect({ a: 1, b: [1, 2] }).to.eql({ a: 1, b: [1, 2] });
        pm.expect({ a: 1 }).to.deep.equal({ a: 1 });
        pm.expect(true).to.be.ok;
        pm.expect(1).to.be.ok;
        pm.expect(true).to.be.true;
        pm.expect(false).to.be.false;
        pm.expect('hello world').to.include('world');
        pm.expect([1, 2, 3]).to.include(2);
        pm.expect([{ a: 1 }]).to.include({ a: 1 });
        pm.expect({ a: 1, b: 2 }).to.include({ a: 1 });
        pm.expect({ a: 1 }).to.have.property('a');
        pm.expect({ a: 1 }).to.have.property('a', 1);
        pm.expect(5).to.be.above(3);
        pm.expect(5).to.be.below(9);
        pm.expect('x').to.be.a('string');
        pm.expect([1]).to.be.an('array');
        pm.expect(null).to.be.a('null');
        pm.expect(1).to.not.equal(2);
        pm.expect(true).to.not.be.false;
        pm.expect(5).to.not.be.above(9);
        pm.expect('abc').to.not.include('z');
        pm.expect({ a: 1 }).to.not.have.property('b');
        context.set('done', 'yes');
        """
        let result = runPre(script)
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.context["done"], "yes")
        XCTAssertTrue(result.assertions.isEmpty, "全部通过不记断言：\(result.assertions)")
    }

    func testPmExpectFailureInsidePmTestRecordsFailedOutcomeWithTestName() {
        let script = """
        pm.test('equal fails', function () {
          pm.expect(1).to.equal(2);
        });
        pm.test('after failure still runs', function () {
          pm.expect('abc').to.include('z');
        });
        pm.test('passes', function () {
          pm.expect(1 + 1).to.equal(2);
        });
        context.set('continued', 'yes');
        """
        let result = runPre(script)
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.context["continued"], "yes")
        XCTAssertEqual(result.assertions.count, 3)

        XCTAssertEqual(result.assertions[0].name, "equal fails")
        XCTAssertEqual(result.assertions[0].passed, false)
        XCTAssertEqual(result.assertions[0].kind, .unknown("pmTest"))
        XCTAssertTrue(result.assertions[0].message.contains("期望 1 等于 2"), result.assertions[0].message)
        XCTAssertEqual(result.assertions[0].actual, "1")
        XCTAssertEqual(result.assertions[0].expected, "2")

        XCTAssertEqual(result.assertions[1].name, "after failure still runs")
        XCTAssertEqual(result.assertions[1].passed, false)
        XCTAssertTrue(result.assertions[1].message.contains("期望 \"abc\" 包含 \"z\""), result.assertions[1].message)
        XCTAssertEqual(result.assertions[1].actual, "\"abc\"")
        XCTAssertEqual(result.assertions[1].expected, "\"z\"")

        XCTAssertEqual(result.assertions[2].name, "passes")
        XCTAssertEqual(result.assertions[2].passed, true)
        XCTAssertEqual(result.assertions[2].kind, .unknown("pmTest"))
    }

    func testPmExpectNegationFailureMessage() {
        let result = runPre(
            """
            pm.test('not equal fails', function () {
              pm.expect(1).to.not.equal(1);
            });
            pm.test('not ok fails', function () {
              pm.expect(1).to.not.be.ok;
            });
            """
        )
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.assertions.count, 2)
        XCTAssertTrue(result.assertions[0].message.contains("不等于"), result.assertions[0].message)
        XCTAssertTrue(result.assertions[1].message.contains("为假值"), result.assertions[1].message)
    }

    func testPmExpectFailureAtTopLevelRecordsFailureWithoutAbortingScript() {
        let script = """
        pm.expect(1).to.equal(2);
        context.set('afterTopLevel', 'yes');
        pm.expect('abc').to.include('z');
        env.set('afterSecond', 'ok');
        """
        let result = runPre(script)
        XCTAssertNil(result.error, "顶层 pm.expect 失败不抛错")
        XCTAssertEqual(result.context["afterTopLevel"], "yes")
        XCTAssertEqual(result.environment["afterSecond"], "ok")
        XCTAssertEqual(result.assertions.count, 2)
        let first = result.assertions[0]
        XCTAssertEqual(first.name, "pm.expect")
        XCTAssertEqual(first.kind, .unknown("pmTest"))
        XCTAssertEqual(first.passed, false)
        XCTAssertEqual(first.actual, "1")
        XCTAssertEqual(first.expected, "2")
        XCTAssertTrue(first.message.contains("pm.expect 断言失败"), first.message)
        XCTAssertTrue(first.message.contains("期望 1 等于 2"), first.message)
        XCTAssertEqual(result.assertions[1].passed, false)
        XCTAssertTrue(result.assertions[1].message.contains("包含"), result.assertions[1].message)
    }

    func testPmTestHandlesNonFunctionCallbackAndNonErrorThrows() {
        let result = runPre(
            """
            pm.test('bad callback', 123);
            pm.test('string throw', function () { throw 'boom'; });
            pm.test('no message', function () { throw new Error(''); });
            """
        )
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.assertions.count, 3)
        XCTAssertEqual(result.assertions[0].name, "bad callback")
        XCTAssertTrue(result.assertions[0].message.contains("回调函数"), result.assertions[0].message)
        XCTAssertEqual(result.assertions[1].name, "string throw")
        XCTAssertEqual(result.assertions[1].message, "boom")
        XCTAssertEqual(result.assertions[2].name, "no message")
        XCTAssertEqual(result.assertions[2].passed, false)
    }

    func testPmTestCoexistsWithNativeAssertionsInOrder() {
        let script = """
        assert.isOk();
        pm.test('t1', function () { pm.expect(false).to.be.true; });
        assert.status(200);
        pm.test('t2', function () { pm.expect(true).to.be.true; });
        """
        let result = runPost(script, response: makeSnapshot(status: 500))
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.assertions.map(\.name), ["isOk", "t1", "status", "t2"])
        XCTAssertEqual(result.assertions.map(\.passed), [false, false, false, true])
    }

    // MARK: - postman.setNextRequest

    func testPostmanSetNextRequestIsNoOpWithWarning() {
        let result = runPre(
            """
            postman.setNextRequest('Next Request');
            context.set('ok', '1');
            """
        )
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.context["ok"], "1")
        XCTAssertEqual(result.logs.count, 1)
        XCTAssertTrue(result.logs[0].contains("postman.setNextRequest 暂不支持"), result.logs[0])
        XCTAssertTrue(result.logs[0].contains("Next Request"), result.logs[0])
    }

    // MARK: - 安全边界

    func testPmObjectsHaveNullPrototypeAndNeverLeakNativeBridge() {
        let script = """
        console.log('pmProto=' + (pm.__proto__ === undefined));
        console.log('storeProto=' + (pm.variables.__proto__ === undefined) + ',' + (pm.environment.__proto__ === undefined) + ',' + (pm.request.headers.__proto__ === undefined));
        console.log('expectProto=' + (pm.expect(1).__proto__ === undefined));
        console.log('nativeGlobal=' + typeof globalThis.__trequestNativeCall);
        var nativeHits = [];
        function scan(value, path, depth) {
          if (depth > 3 || value === null || value === undefined) return;
          var kind = typeof value;
          if (kind === 'function') {
            var source = '';
            try { source = Function.prototype.toString.call(value); } catch (error) { source = 'unreadable'; }
            if (source.indexOf('[native code]') >= 0 || source.indexOf('nativeCall') >= 0) nativeHits.push(path);
            return;
          }
          if (kind !== 'object') return;
          var names = Object.getOwnPropertyNames(value);
          for (var i = 0; i < names.length; i++) {
            var descriptor = Object.getOwnPropertyDescriptor(value, names[i]);
            if (descriptor && 'value' in descriptor) scan(descriptor.value, path + '.' + names[i], depth + 1);
          }
        }
        scan(pm, 'pm', 0);
        console.log('nativeHits=' + nativeHits.join(','));
        """
        let result = runPre(script)
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, [
            "pmProto=true",
            "storeProto=true,true,true",
            "expectProto=true",
            "nativeGlobal=undefined",
            "nativeHits="
        ])
    }

    func testPmPrototypePollutionKeysStayAsPlainVariableStrings() {
        let script = """
        pm.variables.set('__proto__', 'bad');
        pm.environment.set('__proto__', 'env-bad');
        pm.environment.set('constructor', 'x');
        console.log('polluted=' + typeof ({}).bad + ',' + typeof Object.prototype.bad + ',' + (({}).constructor === Object));
        console.log('ctx=' + context.get('__proto__') + ',' + pm.variables.get('__proto__'));
        console.log('env=' + env.get('__proto__') + ',' + pm.environment.get('__proto__'));
        console.log('protoIntact=' + (pm.__proto__ === undefined) + ',' + (Object.prototype.constructor === Object));
        """
        let result = runPre(script)
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.context["__proto__"], "bad")
        XCTAssertEqual(result.environment["__proto__"], "env-bad")
        XCTAssertEqual(result.environment["constructor"], "x")
        XCTAssertTrue(result.logs[1].hasPrefix("ctx=bad,bad"), result.logs[1])
        XCTAssertTrue(result.logs[2].hasPrefix("env=env-bad,env-bad"), result.logs[2])
        XCTAssertTrue(result.logs[3].hasPrefix("protoIntact=true,"), result.logs[3])
    }

    func testGlobalEnumerationStaysCleanWithPmShim() {
        let script = """
        var global = new Function('return this')();
        var names = Object.getOwnPropertyNames(global);
        var suspicious = [];
        for (var i = 0; i < names.length; i++) {
          if (/native|bridge|NSFile|NSTask|objc|swift/i.test(names[i])) suspicious.push(names[i]);
        }
        console.log('suspect=' + suspicious.join(','));
        console.log('pm=' + (names.indexOf('pm') >= 0) + ',' + (names.indexOf('postman') >= 0));
        console.log('host=' + typeof require + ',' + typeof fetch + ',' + typeof process + ',' + typeof XMLHttpRequest);
        """
        let result = runPre(script)
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, [
            "suspect=",
            "pm=true,true",
            "host=undefined,undefined,undefined,undefined"
        ])
    }

    // MARK: - 与 RequestExecution 的接线

    func testRequestExecutionPassesRequestSnapshotToPostResponsePmRequest() async throws {
        MockURLProtocol.reset(stub: .init(
            statusCode: 200,
            headers: ["Content-Type": "application/json"],
            body: Data("{\"id\":7}".utf8)
        ))
        defer { MockURLProtocol.reset() }
        let request = APIRequest(
            method: .post,
            url: "https://api.test/users",
            headers: [KeyValueItem(key: "X-Trace", value: "t-1")],
            postResponseScript: """
            console.log(pm.request.method + ' ' + pm.request.url.toString());
            console.log(pm.request.headers.get('X-Trace'));
            console.log(typeof globalThis.request);
            pm.test('id is 7', function () { pm.expect(pm.response.json().id).to.equal(7); });
            """
        )
        let client = HTTPClient(configuration: MockURLProtocol.makeConfiguration())
        let result = try await RequestExecution.run(request, client: client, timeout: 10)
        XCTAssertNil(result.scriptError, result.scriptError?.message ?? "")
        XCTAssertEqual(result.scriptLogs, [
            "POST https://api.test/users",
            "t-1",
            "undefined"
        ])
        XCTAssertEqual(result.assertions.count, 1)
        XCTAssertEqual(result.assertions.first?.name, "id is 7")
        XCTAssertEqual(result.assertions.first?.passed, true)
    }

    func testRequestExecutionPassesCollectionVariablesToPreAndPostScripts() async throws {
        MockURLProtocol.reset(stub: .init(
            statusCode: 200,
            headers: ["Content-Type": "application/json"],
            body: Data("{\"id\":7}".utf8)
        ))
        defer { MockURLProtocol.reset() }
        let request = APIRequest(
            name: "coll",
            method: .get,
            url: "{{baseUrl}}/users",
            preRequestScript: "console.log('pre=' + pm.collectionVariables.get('token'));",
            postResponseScript: "console.log('post=' + pm.collectionVariables.get('baseUrl'));"
        )
        let collection = CollectionGroup(
            name: "C",
            items: [.request(request)],
            variables: [
                KeyValueItem(key: "baseUrl", value: "https://api.test"),
                KeyValueItem(key: "token", value: "t-1"),
                KeyValueItem(key: "disabled", value: "no", enabled: false)
            ]
        )
        let inheritance = collection.inheritance(forRequestID: request.id)
        let client = HTTPClient(configuration: MockURLProtocol.makeConfiguration())
        let result = try await RequestExecution.run(request, inheritance: inheritance, client: client, timeout: 10)
        XCTAssertNil(result.scriptError, result.scriptError?.message ?? "")
        XCTAssertEqual(result.scriptLogs, ["pre=t-1", "post=https://api.test"])
        XCTAssertEqual(result.response?.statusCode, 200)

        // 不传 inheritance：集合变量表为空 → pm.collectionVariables 读不到（URL 用字面量，不依赖集合变量）。
        let bareRequest = APIRequest(
            name: "bare",
            method: .get,
            url: "https://api.test/users",
            preRequestScript: request.preRequestScript,
            postResponseScript: request.postResponseScript
        )
        let bare = try await RequestExecution.run(bareRequest, client: client, timeout: 10)
        XCTAssertEqual(bare.scriptLogs, ["pre=null", "post=null"])
    }
}
