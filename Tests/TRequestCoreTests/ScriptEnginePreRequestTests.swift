import XCTest
@testable import TRequestCore

final class ScriptEnginePreRequestTests: XCTestCase {

    private func makeRequest(
        method: String = "GET",
        url: String = "https://api.example.com/users",
        headers: [ScriptHeader] = [],
        queryItems: [ScriptHeader] = [],
        body: String = "",
        bodyEditable: Bool = true
    ) -> ScriptRequest {
        ScriptRequest(method: method, url: url, headers: headers, queryItems: queryItems, body: body, bodyEditable: bodyEditable)
    }

    // MARK: - 沙箱隔离

    func testSandboxDoesNotExposeHostObjects() {
        let script = """
        var hostNames = ["require", "fetch", "process", "NSFileManager", "XMLHttpRequest", "readFile", "writeFile", "child_process", "import", "module", "exports", "Bun", "Deno"];
        var found = [];
        for (var i = 0; i < hostNames.length; i++) {
          if (typeof this[hostNames[i]] !== "undefined") { found.push(hostNames[i]); }
        }
        console.log(found.length === 0 ? "clean" : found.join(","));
        console.log(typeof require + "," + typeof fetch + "," + typeof process + "," + typeof NSFileManager);
        console.log(typeof __trequestNativeCall);
        """
        let result = ScriptEngine.runPreRequest(script: script, request: makeRequest())
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs.first, "clean")
        XCTAssertEqual(result.logs.dropFirst().first, "undefined,undefined,undefined,undefined")
        XCTAssertEqual(result.logs.last, "undefined")
    }

    func testSandboxGlobalEnumerationOnlyContainsWhitelist() {
        let script = """
        var global = new Function("return this")();
        var names = Object.getOwnPropertyNames(global);
        var suspicious = [];
        for (var i = 0; i < names.length; i++) {
          var name = names[i];
          if (/native|bridge|NSFile|NSTask|host|objc|swift|file/i.test(name)) { suspicious.push(name); }
        }
        console.log(suspicious.join(","));
        console.log(["request", "env", "context", "assert", "console", "credential"].filter(function (k) {
          return typeof global[k] === "undefined";
        }).join(","));
        console.log(typeof global.response);
        """
        let result = ScriptEngine.runPreRequest(script: script, request: makeRequest())
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs.count, 3)
        XCTAssertEqual(result.logs[0], "")
        XCTAssertEqual(result.logs[1], "")
        // 前置脚本没有 response 对象
        XCTAssertEqual(result.logs[2], "undefined")
    }

    func testSandboxStateDoesNotLeakBetweenRuns() {
        let first = ScriptEngine.runPreRequest(
            script: "globalThis.leaked = 123; var localVar = 456; context.set(\"k\", \"v\");",
            request: makeRequest()
        )
        XCTAssertNil(first.error)
        XCTAssertEqual(first.context["k"], "v")

        let second = ScriptEngine.runPreRequest(
            script: "console.log(typeof leaked + \",\" + typeof localVar);",
            request: makeRequest()
        )
        XCTAssertNil(second.error)
        XCTAssertEqual(second.logs, ["undefined,undefined"])
        XCTAssertTrue(second.context.isEmpty)
    }

    // MARK: - 改请求

    func testPreRequestModifiesMethodUrlBodyHeadersAndQuery() {
        let request = makeRequest(
            method: "GET",
            url: "https://api.example.com/users",
            headers: [ScriptHeader(name: "Accept", value: "application/json")],
            queryItems: [ScriptHeader(name: "page", value: "1")],
            body: ""
        )
        let script = """
        request.method = "post";
        request.url = "https://api.example.com/users/" + env.get("userId");
        request.setHeader("Content-Type", "application/json");
        request.setHeader("X-Trace", "trace-1");
        request.setQuery("page", "2");
        request.setQuery("size", "50");
        request.body = JSON.stringify({ name: "alice" });
        console.log(request.method, request.url, request.body);
        """
        let result = ScriptEngine.runPreRequest(
            script: script,
            request: request,
            environment: ["userId": "42"]
        )
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertTrue(result.requestModified)
        XCTAssertEqual(result.request.method, "POST")
        XCTAssertEqual(result.request.url, "https://api.example.com/users/42")
        XCTAssertEqual(result.request.headers, [
            ScriptHeader(name: "Accept", value: "application/json"),
            ScriptHeader(name: "Content-Type", value: "application/json"),
            ScriptHeader(name: "X-Trace", value: "trace-1")
        ])
        XCTAssertEqual(result.request.queryItems, [
            ScriptHeader(name: "page", value: "2"),
            ScriptHeader(name: "size", value: "50")
        ])
        XCTAssertEqual(result.request.body, "{\"name\":\"alice\"}")
        XCTAssertEqual(result.logs, ["POST https://api.example.com/users/42 {\"name\":\"alice\"}"])
    }

    func testHeaderOperationsAreCaseInsensitive() {
        let request = makeRequest(headers: [
            ScriptHeader(name: "Content-Type", value: "text/plain"),
            ScriptHeader(name: "X-Old", value: "1")
        ])
        let script = """
        console.log(request.getHeader("content-type"));
        console.log(request.hasHeader("X-OLD"));
        request.setHeader("content-TYPE", "application/json");
        console.log(request.removeHeader("x-old"));
        console.log(request.removeHeader("x-old"));
        console.log(JSON.stringify(request.headers));
        request.headers = { "X-New": "a", "X-Other": "b" };
        console.log(request.getHeader("x-new"));
        console.log(request.getHeader("X-Missing"));
        """
        let result = ScriptEngine.runPreRequest(script: script, request: request)
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, [
            "text/plain",
            "true",
            "true",
            "false",
            "{\"content-TYPE\":\"application/json\"}",
            "a",
            "null"
        ])
        XCTAssertEqual(result.request.headers, [
            ScriptHeader(name: "X-New", value: "a"),
            ScriptHeader(name: "X-Other", value: "b")
        ])
    }

    func testQueryOperationsAndQueryObject() {
        let request = makeRequest(queryItems: [
            ScriptHeader(name: "page", value: "1"),
            ScriptHeader(name: "keep", value: "yes")
        ])
        let script = """
        console.log(request.getQuery("PAGE"));
        request.setQuery("page", "3");
        console.log(request.removeQuery("keep"));
        console.log(request.hasQuery("keep"));
        console.log(JSON.stringify(request.query));
        request.query = { "a": "1", "b": "2" };
        console.log(request.getQuery("b"));
        """
        let result = ScriptEngine.runPreRequest(script: script, request: request)
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, ["1", "true", "false", "{\"page\":\"3\"}", "2"])
        XCTAssertEqual(result.request.queryItems, [
            ScriptHeader(name: "a", value: "1"),
            ScriptHeader(name: "b", value: "2")
        ])
    }

    func testBodyNotEditableForFormBodyThrowsAndKeepsRequestUntouched() {
        let request = makeRequest(method: "POST", body: "", bodyEditable: false)
        let script = """
        console.log(request.bodyEditable);
        request.body = "nope";
        """
        let result = ScriptEngine.runPreRequest(script: script, request: request)
        XCTAssertEqual(result.logs, ["false"])
        XCTAssertEqual(result.error?.kind, .runtime)
        XCTAssertTrue(result.error?.message.contains("不支持在脚本里修改 body") ?? false, result.error?.message ?? "")
        XCTAssertEqual(result.error?.line, 2)
        XCTAssertFalse(result.requestModified)
        XCTAssertEqual(result.request.body, "")
    }

    func testInvalidMethodThrowsWithLineNumber() {
        let script = """
        request.setHeader("X-A", "1");
        request.method = "FOO";
        console.log("unreachable");
        """
        let result = ScriptEngine.runPreRequest(script: script, request: makeRequest())
        XCTAssertEqual(result.error?.kind, .runtime)
        XCTAssertEqual(result.error?.line, 2)
        XCTAssertTrue(result.error?.message.contains("不支持的 HTTP 方法") ?? false, result.error?.message ?? "")
        XCTAssertTrue(result.error?.message.contains("第 2 行") ?? false, result.error?.message ?? "")
        // 出错前改的 header 仍保留，出错后的日志没有
        XCTAssertEqual(result.request.headers, [ScriptHeader(name: "X-A", value: "1")])
        XCTAssertTrue(result.requestModified)
        XCTAssertTrue(result.logs.isEmpty)
        XCTAssertEqual(result.request.method, "GET")
    }

    func testEmptyUrlAndEmptyHeaderNameAreRejected() {
        let emptyUrl = ScriptEngine.runPreRequest(script: "request.url = '   ';", request: makeRequest())
        XCTAssertEqual(emptyUrl.error?.kind, .runtime)
        XCTAssertTrue(emptyUrl.error?.message.contains("URL 不能为空") ?? false)

        let emptyHeader = ScriptEngine.runPreRequest(script: "request.setHeader('', 'x');", request: makeRequest())
        XCTAssertEqual(emptyHeader.error?.kind, .runtime)
        XCTAssertTrue(emptyHeader.error?.message.contains("请求头名称不能为空") ?? false)

        let newlineHeader = ScriptEngine.runPreRequest(script: "request.setHeader('X-A', 'a' + String.fromCharCode(13) + String.fromCharCode(10) + 'b');", request: makeRequest())
        XCTAssertEqual(newlineHeader.error?.kind, .runtime)
        XCTAssertTrue(newlineHeader.error?.message.contains("不能包含换行") ?? false)
    }

    // MARK: - 变量

    func testEnvOperationsAndMutations() {
        let script = """
        console.log(env.get("baseUrl"));
        console.log(env.has("baseUrl"));
        console.log(env.get("missing"));
        env.set("token", "t-1");
        console.log(env.get("token"));
        console.log(env.keys().join(","));
        console.log(Object.keys(env.all()).sort().join(",") + "=" + env.all().token);
        console.log(env.unset("baseUrl"));
        console.log(env.unset("baseUrl"));
        """
        let result = ScriptEngine.runPreRequest(
            script: script,
            request: makeRequest(),
            environment: ["baseUrl": "https://a.example.com", "zeta": "z"]
        )
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, [
            "https://a.example.com",
            "true",
            "null",
            "t-1",
            "baseUrl,token,zeta",
            "baseUrl,token,zeta=t-1",
            "true",
            "false"
        ])
        XCTAssertEqual(result.environment, ["token": "t-1", "zeta": "z"])
        XCTAssertEqual(result.environmentMutations, [
            .set(key: "token", value: "t-1"),
            .unset(key: "baseUrl")
        ])
        // 输入字典不被改动
        XCTAssertEqual(result.logs.count, 8)
    }

    func testContextOperationsAndMutationReplay() {
        let script = """
        console.log(context.get("step"));
        context.set("step", "2");
        context.set("token", "abc");
        context.unset("legacy");
        console.log(context.has("legacy"));
        console.log(Object.keys(context.all()).sort().join(",") + "=" + context.get("token"));
        console.log(context.unset("neverExisted"));
        """
        let result = ScriptEngine.runPreRequest(
            script: script,
            request: makeRequest(),
            context: ["step": "1", "legacy": "x"]
        )
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs[0], "1")
        XCTAssertEqual(result.logs[1], "false")
        XCTAssertEqual(result.logs[2], "step,token=abc")
        XCTAssertEqual(result.logs[3], "false")
        XCTAssertEqual(result.context, ["step": "2", "token": "abc"])
        XCTAssertEqual(result.contextMutations, [
            .set(key: "step", value: "2"),
            .set(key: "token", value: "abc"),
            .unset(key: "legacy")
        ])
        // 回放到初始表应得到同样的最终结果
        var replayed = ["step": "1", "legacy": "x"]
        ScriptVariableMutation.apply(result.contextMutations, to: &replayed)
        XCTAssertEqual(replayed, ["step": "2", "token": "abc"])
    }

    func testSetThenUnsetSameKeyRecordsBothMutations() {
        let result = ScriptEngine.runPreRequest(
            script: "context.set(\"tmp\", \"v\"); context.unset(\"tmp\");",
            request: makeRequest()
        )
        XCTAssertNil(result.error)
        XCTAssertEqual(result.contextMutations, [.set(key: "tmp", value: "v"), .unset(key: "tmp")])
        XCTAssertTrue(result.context.isEmpty)
    }

    func testEmptyVariableNameIsRejected() {
        let result = ScriptEngine.runPreRequest(script: "context.set('  ', 'x');", request: makeRequest())
        XCTAssertEqual(result.error?.kind, .runtime)
        XCTAssertTrue(result.error?.message.contains("变量名不能为空") ?? false)
    }

    func testCredentialProviderCallback() {
        let input = PreRequestScriptInput(
            script: """
            console.log(credential("token-1"));
            console.log(credential("missing"));
            console.log(credential(""));
            """,
            request: makeRequest(),
            credentialProvider: { id in id == "token-1" ? "secret-value" : nil }
        )
        let result = ScriptEngine.runPreRequest(input)
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, ["secret-value", "null", "null"])

        let noProvider = ScriptEngine.runPreRequest(
            script: "console.log(credential('token-1'));",
            request: makeRequest()
        )
        XCTAssertNil(noProvider.error)
        XCTAssertEqual(noProvider.logs, ["null"])
    }

    // MARK: - 日志

    func testConsoleLogCapturesAndFormatsValues() {
        let script = """
        console.log("a", 1, true, null, undefined, { x: 1 });
        console.warn("warn-line");
        console.error("err-line");
        console.info("info-line");
        console.debug("debug-line");
        """
        let result = ScriptEngine.runPreRequest(script: script, request: makeRequest())
        XCTAssertNil(result.error)
        XCTAssertEqual(result.logs, [
            "a 1 true null undefined {\"x\":1}",
            "warn-line",
            "err-line",
            "info-line",
            "debug-line"
        ])
    }

    func testLogEntryAndCountLimits() {
        let limits = ScriptLimits(maxLogEntries: 3, maxLogCharacters: 10)
        let result = ScriptEngine.runPreRequest(
            script: "for (var i = 0; i < 10; i++) { console.log('line-' + i + '-abcdefghij'); }",
            request: makeRequest(),
            limits: limits
        )
        XCTAssertNil(result.error)
        XCTAssertEqual(result.logs.count, 4)
        XCTAssertEqual(result.logs[0], "line-0-abc…（已截断）")
        XCTAssertEqual(result.logs[3], "[日志过多，后续条目已省略]")
    }

    // MARK: - 空白脚本 / 错误

    func testEmptyScriptIsNoOp() {
        let request = makeRequest(headers: [ScriptHeader(name: "A", value: "1")])
        let result = ScriptEngine.runPreRequest(script: "   \n\t ", request: request)
        XCTAssertNil(result.error)
        XCTAssertEqual(result.request, request)
        XCTAssertFalse(result.requestModified)
        XCTAssertTrue(result.logs.isEmpty)
        XCTAssertTrue(result.assertions.isEmpty)
        XCTAssertEqual(result.durationMs, 0)
    }

    func testSyntaxErrorReturnsChineseMessageWithLine() {
        let script = """
        var a = 1;
        var b = ;
        """
        let result = ScriptEngine.runPreRequest(script: script, request: makeRequest())
        XCTAssertEqual(result.error?.kind, .syntax)
        XCTAssertEqual(result.error?.line, 2)
        XCTAssertTrue(result.error?.message.hasPrefix("脚本语法错误（第 2 行）") ?? false, result.error?.message ?? "")
        XCTAssertTrue(result.error?.detail?.contains("SyntaxError") ?? false)
        XCTAssertFalse(result.requestModified)
    }

    func testRuntimeErrorReturnsChineseMessageWithLine() {
        let script = """
        var a = 1;
        var b = 2;
        nonexistentFunction();
        """
        let result = ScriptEngine.runPreRequest(script: script, request: makeRequest())
        XCTAssertEqual(result.error?.kind, .runtime)
        XCTAssertEqual(result.error?.line, 3)
        XCTAssertTrue(result.error?.message.contains("脚本运行出错（第 3 行）") ?? false, result.error?.message ?? "")
        XCTAssertTrue(result.error?.message.contains("ReferenceError") ?? false)
    }

    func testThrowErrorInsideScriptIsCaptured() {
        let result = ScriptEngine.runPreRequest(
            script: "console.log('before'); throw new Error('自定义失败');",
            request: makeRequest()
        )
        XCTAssertEqual(result.error?.kind, .runtime)
        XCTAssertTrue(result.error?.message.contains("自定义失败") ?? false)
        XCTAssertEqual(result.logs, ["before"])
    }

    // MARK: - 超时

    func testSupportsExecutionTimeoutOnThisSystem() {
        XCTAssertTrue(ScriptEngine.supportsExecutionTimeout, "dlsym 应能找到 JSContextGroupSetExecutionTimeLimit")
    }

    func testInfiniteLoopTimesOut() throws {
        try XCTSkipUnless(ScriptEngine.supportsExecutionTimeout, "当前系统没有超时符号，跳过死循环测试")
        let result = ScriptEngine.runPreRequest(
            script: "while (true) {}",
            request: makeRequest(),
            limits: ScriptLimits(timeoutMs: 150)
        )
        XCTAssertEqual(result.error?.kind, .timeout)
        XCTAssertTrue(result.timedOut)
        XCTAssertTrue(result.error?.message.contains("脚本执行超时") ?? false, result.error?.message ?? "")
        XCTAssertTrue(result.error?.message.contains("150") ?? false)
        XCTAssertLessThan(result.durationMs, 5000)
    }

    func testTimeoutInsideFunctionAndContextStillUsableNextRun() throws {
        try XCTSkipUnless(ScriptEngine.supportsExecutionTimeout, "当前系统没有超时符号，跳过死循环测试")
        let timedOut = ScriptEngine.runPreRequest(
            script: "context.set('beforeLoop', '1');\nfunction spin() { while (true) {} }\nspin();",
            request: makeRequest(),
            limits: ScriptLimits(timeoutMs: 150)
        )
        XCTAssertEqual(timedOut.error?.kind, .timeout)
        // 超时前改的变量保留
        XCTAssertEqual(timedOut.context["beforeLoop"], "1")

        let next = ScriptEngine.runPreRequest(
            script: "context.set('ok', '2');",
            request: makeRequest()
        )
        XCTAssertNil(next.error)
        XCTAssertEqual(next.context, ["ok": "2"])
    }

    func testNormalScriptDoesNotTimeOutWithTightLimit() {
        let result = ScriptEngine.runPreRequest(
            script: "var sum = 0; for (var i = 0; i < 100; i++) { sum += i; } console.log(sum);",
            request: makeRequest(),
            limits: ScriptLimits(timeoutMs: 2000)
        )
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, ["4950"])
    }

    // MARK: - 前置阶段的断言

    func testResponseAssertionsInPreRequestRecordFailureWithoutThrowing() {
        let script = """
        assert.status(200);
        assert.isOk();
        assert.jsonPath("$.a");
        assert.responseTime(100);
        assert.header("Content-Type");
        assert.bodyContains("x");
        assert.fail("手动失败");
        console.log("still-running");
        context.set("after", "yes");
        """
        let result = ScriptEngine.runPreRequest(script: script, request: makeRequest())
        XCTAssertNil(result.error)
        XCTAssertEqual(result.logs, ["still-running"])
        XCTAssertEqual(result.context["after"], "yes")
        XCTAssertEqual(result.assertions.count, 7)
        XCTAssertTrue(result.assertions.allSatisfy { !$0.passed })
        XCTAssertTrue(result.hasFailedAssertions)
        XCTAssertTrue(result.assertions[0].message.contains("当前脚本阶段没有响应"))
        XCTAssertEqual(result.assertions[6].kind, .fail)
        XCTAssertEqual(result.assertions[6].message, "手动失败")
    }

    // MARK: - APIRequest 桥接

    func testScriptRequestFromAPIRequest() {
        var apiRequest = APIRequest(name: "Demo", method: .post, url: "https://api.example.com/x")
        apiRequest.headers = [
            KeyValueItem(key: "X-Enabled", value: "1", enabled: true),
            KeyValueItem(key: "X-Disabled", value: "2", enabled: false),
            KeyValueItem(key: "  ", value: "ignored", enabled: true)
        ]
        apiRequest.queryItems = [KeyValueItem(key: "q", value: "v", enabled: true)]
        apiRequest.body = .raw(text: "{\"a\":1}", contentType: "application/json")

        let snapshot = ScriptRequest(apiRequest)
        XCTAssertEqual(snapshot.method, "POST")
        XCTAssertEqual(snapshot.url, "https://api.example.com/x")
        XCTAssertEqual(snapshot.headers, [ScriptHeader(name: "X-Enabled", value: "1")])
        XCTAssertEqual(snapshot.queryItems, [ScriptHeader(name: "q", value: "v")])
        XCTAssertEqual(snapshot.body, "{\"a\":1}")
        XCTAssertTrue(snapshot.bodyEditable)

        let formRequest = APIRequest(name: "Form", method: .post, url: "https://api.example.com/form", body: .formUrlEncoded([KeyValueItem(key: "a", value: "b")]))
        let formSnapshot = ScriptRequest(formRequest)
        XCTAssertFalse(formSnapshot.bodyEditable)
        XCTAssertEqual(formSnapshot.body, "")
    }

    func testApplyingModifiedSnapshotKeepsDisabledRowsAndIDs() {
        var apiRequest = APIRequest(name: "Demo", method: .get, url: "https://api.example.com/x")
        let enabledID = UUID()
        let disabledID = UUID()
        apiRequest.headers = [
            KeyValueItem(id: enabledID, key: "X-Enabled", value: "1", enabled: true),
            KeyValueItem(id: disabledID, key: "X-Disabled", value: "2", enabled: false)
        ]
        apiRequest.queryItems = [KeyValueItem(key: "page", value: "1", enabled: true)]
        apiRequest.body = .raw(text: "old", contentType: "application/json")

        var snapshot = ScriptRequest(apiRequest)
        snapshot.method = "PUT"
        snapshot.url = "https://api.example.com/y"
        snapshot.headers = [
            ScriptHeader(name: "x-enabled", value: "updated"),
            ScriptHeader(name: "X-Added", value: "new")
        ]
        snapshot.queryItems = [ScriptHeader(name: "page", value: "2"), ScriptHeader(name: "size", value: "10")]
        snapshot.body = "new-body"

        let updated = snapshot.applying(to: apiRequest)
        XCTAssertEqual(updated.method, .put)
        XCTAssertEqual(updated.url, "https://api.example.com/y")
        XCTAssertEqual(updated.headers.count, 3)
        XCTAssertEqual(updated.headers[0].id, enabledID)
        XCTAssertEqual(updated.headers[0].key, "x-enabled")
        XCTAssertEqual(updated.headers[0].value, "updated")
        XCTAssertEqual(updated.headers[1].id, disabledID)
        XCTAssertEqual(updated.headers[1].enabled, false)
        XCTAssertEqual(updated.headers[2].key, "X-Added")
        XCTAssertEqual(updated.headers[2].value, "new")
        XCTAssertEqual(updated.queryItems.map(\.key), ["page", "size"])
        XCTAssertEqual(updated.queryItems.map(\.value), ["2", "10"])
        // raw 保留原 Content-Type
        XCTAssertEqual(updated.body, .raw(text: "new-body", contentType: "application/json"))
    }

    func testApplyingRemovesDeletedEnabledRowsAndAddsBodyToNone() {
        var apiRequest = APIRequest(name: "Demo", method: .post, url: "https://api.example.com/x")
        apiRequest.headers = [KeyValueItem(key: "X-Remove", value: "1", enabled: true)]
        apiRequest.body = .none

        let snapshot = ScriptRequest(method: "POST", url: "https://api.example.com/x", headers: [], queryItems: [], body: "hello", bodyEditable: true)
        let updated = snapshot.applying(to: apiRequest)
        XCTAssertTrue(updated.headers.isEmpty)
        XCTAssertEqual(updated.body, .raw(text: "hello", contentType: "text/plain"))

        // form 请求体不会被脚本冲掉
        let formRequest = APIRequest(name: "Form", method: .post, url: "https://api.example.com/f", body: .formUrlEncoded([KeyValueItem(key: "a", value: "b")]))
        var formSnapshot = ScriptRequest(formRequest)
        formSnapshot.body = "should-not-apply"
        let untouched = formSnapshot.applying(to: formRequest)
        XCTAssertEqual(untouched.body, formRequest.body)

        // 原 raw 被脚本清空仍保留 raw 容器
        var rawRequest = APIRequest(name: "Raw", method: .post, url: "https://api.example.com/r")
        rawRequest.body = .raw(text: "abc", contentType: "application/json")
        let cleared = ScriptRequest(method: "POST", url: "https://api.example.com/r", body: "", bodyEditable: true)
        XCTAssertEqual(cleared.applying(to: rawRequest).body, .raw(text: "", contentType: "application/json"))
    }

    // MARK: - 限额默认值

    func testDefaultLimits() {
        let limits = ScriptLimits.default
        XCTAssertEqual(limits.timeoutMs, 2000)
        XCTAssertEqual(limits.responseBodyByteLimit, 64 * 1024)
        XCTAssertEqual(limits.maxLogEntries, 200)
        XCTAssertEqual(limits.maxLogCharacters, 4000)
    }
}
