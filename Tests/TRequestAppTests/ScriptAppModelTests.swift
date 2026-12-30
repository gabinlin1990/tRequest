import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// AppModel 层的脚本 / 断言接线：草稿字段存取与自动保存、发送流程（前置 / 后置 / 声明式断言）、
/// 运行时上下文（跨请求 + `.trequest/state.json` 持久化 + 清空）、结果发布状态、编辑器纯逻辑。
/// 全部在临时目录里跑，不弹窗、不连真实网络（URLProtocol stub）。
@MainActor
final class ScriptAppModelTests: XCTestCase {

    override func setUp() {
        L10n.setLanguageOverride(.simplifiedChinese)
        super.setUp()
        HistoryStubURLProtocol.reset()
    }

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-app-script-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func makeModel(_ root: URL) -> AppModel {
        let model = AppModel()
        model.urlSessionConfiguration = HistoryStubURLProtocol.makeConfiguration()
        model.openOrCreateProject(at: root)
        return model
    }

    private func stateFile(_ root: URL) -> URL {
        root.appendingPathComponent(".trequest/state.json")
    }

    private func collectionText(_ root: URL, model: AppModel) throws -> String {
        let id = try XCTUnwrap(model.collections.first?.id)
        let url = root.appendingPathComponent("collections/\(id.uuidString).json")
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func waitUntil(
        timeout: TimeInterval = 3,
        _ condition: @escaping () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    // MARK: - 草稿字段 ↔ 集合 JSON

    func testDraftScriptsAndAssertionsSaveToCollectionJSONAndReload() throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        let rule = AssertionRule(type: .jsonPathEquals, name: "token 等于 abc", path: "$.token", expected: "abc")
        model.draftPreRequestScript = "request.setHeader('X-Pre', '1');"
        model.draftPostResponseScript = "context.set('token', 't');"
        model.draftAssertions = [rule]

        // draftRequest 带上三个字段
        let draft = model.draftRequest()
        XCTAssertEqual(draft.preRequestScript, "request.setHeader('X-Pre', '1');")
        XCTAssertEqual(draft.postResponseScript, "context.set('token', 't');")
        XCTAssertEqual(draft.assertions, [rule])

        model.saveDraft()
        let text = try collectionText(root, model: model)
        XCTAssertTrue(text.contains("\"preRequestScript\""))
        XCTAssertTrue(text.contains("\"postResponseScript\""))
        XCTAssertTrue(text.contains("\"assertions\""))
        XCTAssertTrue(text.contains("jsonPathEquals"))

        // 重开项目：请求里的字段 + 编辑器草稿都恢复
        let reopened = makeModel(root)
        let saved = try XCTUnwrap(reopened.collections.first?.flattenedRequests().first?.request)
        XCTAssertEqual(saved.preRequestScript, "request.setHeader('X-Pre', '1');")
        XCTAssertEqual(saved.postResponseScript, "context.set('token', 't');")
        XCTAssertEqual(saved.assertions, [rule])
        XCTAssertEqual(reopened.draftPreRequestScript, saved.preRequestScript)
        XCTAssertEqual(reopened.draftPostResponseScript, saved.postResponseScript)
        XCTAssertEqual(reopened.draftAssertions, [rule])
    }

    func testEmptyScriptsAreOmittedAndClearingRemovesKeysFromJSON() throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.saveDraft()
        let initial = try collectionText(root, model: model)
        XCTAssertFalse(initial.contains("preRequestScript"), "没写脚本时 JSON 保持旧格式")
        XCTAssertFalse(initial.contains("postResponseScript"))
        XCTAssertFalse(initial.contains("assertions"))

        model.draftPreRequestScript = "console.log(1);"
        model.saveDraft()
        XCTAssertTrue(try collectionText(root, model: model).contains("preRequestScript"))

        model.draftPreRequestScript = ""
        model.saveDraft()
        XCTAssertFalse(try collectionText(root, model: model).contains("preRequestScript"), "清空脚本后不再写出这个键")
    }

    func testDraftScriptsReloadOnSelectionSwitch() throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        let firstID = model.draftID
        model.draftPreRequestScript = "// first"
        model.draftAssertions = [ScriptEditorSupport.newRule(type: .statusIsOk)]
        model.saveDraft()

        model.newRequest()
        let secondID = model.draftID
        XCTAssertNotEqual(firstID, secondID)
        XCTAssertEqual(model.draftPreRequestScript, "", "切到新请求草稿清空")
        XCTAssertTrue(model.draftAssertions.isEmpty)

        model.selectOnly(firstID)
        XCTAssertEqual(model.draftPreRequestScript, "// first")
        XCTAssertEqual(model.draftAssertions.map(\.type), [.statusIsOk])

        model.selectOnly(secondID)
        XCTAssertEqual(model.draftPreRequestScript, "")
        XCTAssertTrue(model.draftAssertions.isEmpty)
    }

    func testScriptEditsAutosaveToProjectFile() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftPreRequestScript = "context.set('saved', 'yes');"
        model.draftPostResponseScript = "assert.isOk();"
        model.draftAssertions = [ScriptEditorSupport.newRule(type: .responseTime)]
        model.scheduleAutosave()

        let saved = await waitUntil {
            let text = (try? self.collectionText(root, model: model)) ?? ""
            return text.contains("context.set('saved', 'yes');") && text.contains("assert.isOk();") && text.contains("responseTime")
        }
        XCTAssertTrue(saved, "0.6s 防抖后脚本 / 断言应写进集合 JSON")
    }

    // MARK: - 发送流程：前置 / 后置 / 声明式断言

    func testSendRunsPreAndPostScriptsPublishesResultAndPersistsContext() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/users"
        model.draftPreRequestScript = "request.setHeader('X-Pre', '1'); console.log('pre ran');"
        model.draftPostResponseScript = """
        var d = JSON.parse(response.body);
        context.set("token", d.token);
        assert.status(200);
        """
        model.draftAssertions = [ScriptEditorSupport.newRule(type: .statusIsOk)]

        HistoryStubURLProtocol.reset(.init(
            statusCode: 200,
            headers: ["Content-Type": "application/json"],
            body: Data("{\"token\":\"abc\"}".utf8)
        ))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished, "请求应结束")

        let sent = try XCTUnwrap(HistoryStubURLProtocol.requests.first)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Pre"), "1", "前置脚本改的请求头应发出去")

        let result = try XCTUnwrap(model.executionResult, "发送完成后应发布执行结果")
        XCTAssertFalse(result.aborted)
        XCTAssertNil(result.scriptError)
        XCTAssertEqual(result.scriptLogs, ["pre ran"])
        XCTAssertEqual(result.assertions.count, 2, "1 条声明式 + 1 条脚本 assert")
        XCTAssertTrue(result.assertions.allSatisfy(\.passed))
        XCTAssertEqual(result.assertionSummary, "断言 2/2 通过")
        XCTAssertEqual(result.assertions.first?.name, "状态码为 2xx")
        XCTAssertEqual(model.responseError, nil)
        XCTAssertEqual(model.contextVariables, ["token": "abc"], "后置脚本的 context.set 落到运行时上下文")
        XCTAssertTrue(model.message?.contains("断言 2/2 通过") ?? false, model.message ?? "nil")

        // 上下文写进 .trequest/state.json（不进 Git）
        let saved = try JSONCoding.decode(ProjectLocalState.self, from: Data(contentsOf: stateFile(root)))
        XCTAssertEqual(saved.contextVariables, ["token": "abc"])
    }

    func testFailedAssertionsSurfaceInResultAndMessage() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/x"
        var rule = ScriptEditorSupport.newRule(type: .statusEquals)
        rule.status = 201
        model.draftAssertions = [rule, ScriptEditorSupport.newRule(type: .statusIsOk)]

        HistoryStubURLProtocol.reset(.init(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data("{}".utf8)))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)

        let result = try XCTUnwrap(model.executionResult)
        XCTAssertEqual(result.assertions.count, 2)
        XCTAssertTrue(result.hasFailedAssertions)
        XCTAssertEqual(result.passedCount, 1)
        XCTAssertEqual(result.failedCount, 1)
        XCTAssertEqual(result.assertionSummary, "断言 1/2 通过")
        XCTAssertEqual(result.assertions[0].passed, false)
        XCTAssertEqual(result.assertions[0].actual, "200")
        XCTAssertEqual(result.assertions[0].expected, "201")
        XCTAssertTrue(model.message?.contains("断言 1/2 通过") ?? false, model.message ?? "nil")
        XCTAssertNil(model.responseError, "断言失败不改写响应 / 错误状态")
    }

    func testPreScriptErrorAbortsSendAndSurfacesScriptError() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/x"
        model.draftPreRequestScript = "context.set('before', 'kept'); console.log('before'); throw new Error('boom');"

        HistoryStubURLProtocol.reset()
        model.send()
        // 前置脚本在后台线程跑（Q10）：等中止结果回来
        let aborted = await waitUntil { !model.isSending && model.responseError != nil }
        XCTAssertTrue(aborted, "前置脚本出错应结束发送状态")

        XCTAssertFalse(model.isSending, "前置脚本出错中止发送，不进入发送中状态")
        XCTAssertNil(model.response)
        XCTAssertTrue(model.responseError?.contains("前置脚本出错") ?? false, model.responseError ?? "nil")
        let result = try XCTUnwrap(model.executionResult)
        XCTAssertTrue(result.aborted)
        XCTAssertEqual(result.preRequestError?.kind, .runtime)
        XCTAssertTrue(result.preRequestError?.message.contains("boom") ?? false)
        XCTAssertEqual(result.scriptLogs, ["before"])
        XCTAssertTrue(HistoryStubURLProtocol.requests.isEmpty, "不应真的发请求")
        XCTAssertEqual(model.contextVariables, ["before": "kept"], "出错前写进 context 的值保留")
        XCTAssertEqual(model.historyEntries.count, 1, "中止也按失败记一条历史")
        XCTAssertNotNil(model.historyEntries.first?.errorMessage)
        XCTAssertNil(model.historyEntries.first?.statusCode)
    }

    func testContextChainsBetweenRequestsThroughModel() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)

        // 请求 A：登录，后置脚本把 token 写进 context
        model.newRequest()
        let idA = model.draftID
        model.draftMethod = .post
        model.draftURL = "https://api.test/login"
        model.draftPostResponseScript = "context.set('token', JSON.parse(response.body).token);"
        model.saveDraft()

        // 请求 B：URL / 请求头用 {{token}}，前置脚本再用 context.get 读一次
        model.newRequest()
        let idB = model.draftID
        model.draftURL = "https://api.test/me"
        model.draftHeaders = [KeyValueItem(key: "Authorization", value: "Bearer {{token}}")]
        model.draftPreRequestScript = "request.setHeader('X-Seen', context.get('token'));"
        model.saveDraft()
        model.refreshVariableHintNow()
        XCTAssertNotNil(model.draftVariableHint, "还没登录取 token：未定义变量提示")

        HistoryStubURLProtocol.reset(.init(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data("{\"token\":\"t-123\"}".utf8)))
        model.selectOnly(idA)
        model.send()
        var finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)
        XCTAssertEqual(model.contextVariables, ["token": "t-123"])

        model.selectOnly(idB)
        model.refreshVariableHintNow()
        XCTAssertNil(model.draftVariableHint, "上下文里有 token 了，草稿提示不再报未定义")
        model.send()
        finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)

        let sent = try XCTUnwrap(HistoryStubURLProtocol.requests.last)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Authorization"), "Bearer t-123", "占位符用上一个请求写入的 context 解析")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Seen"), "t-123", "前置脚本 context.get 能读到")
        XCTAssertEqual(model.contextVariables["token"], "t-123")
    }

    // MARK: - 上下文持久化 / 清空

    func testContextPersistsAcrossReopenAndClearKeepsSelectedEnvironment() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let envID = try XCTUnwrap(model.addEnvironment(named: "Dev"))
        model.selectEnvironment(envID)
        model.newRequest()
        model.draftURL = "https://api.test/x"
        model.draftPostResponseScript = "context.set('token', 'abc');"
        model.saveDraft()

        HistoryStubURLProtocol.reset()
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)

        var saved = try JSONCoding.decode(ProjectLocalState.self, from: Data(contentsOf: stateFile(root)))
        XCTAssertEqual(saved.selectedEnvironmentID, envID, "写 context 不会冲掉选中的环境")
        XCTAssertEqual(saved.contextVariables, ["token": "abc"])

        // 重开恢复上下文 + 环境
        let reopened = makeModel(root)
        XCTAssertEqual(reopened.contextVariables, ["token": "abc"])
        XCTAssertEqual(reopened.selectedEnvironmentID, envID)

        // 清空上下文：环境选择不受影响
        XCTAssertTrue(reopened.clearContextVariables())
        XCTAssertFalse(reopened.clearContextVariables(), "已经是空的再清返回 false")
        XCTAssertTrue(reopened.contextVariables.isEmpty)
        saved = try JSONCoding.decode(ProjectLocalState.self, from: Data(contentsOf: stateFile(root)))
        XCTAssertEqual(saved.contextVariables, [:])
        XCTAssertEqual(saved.selectedEnvironmentID, envID)

        // 切环境（无环境）也不会把上下文写没
        HistoryStubURLProtocol.reset()
        reopened.send()
        let finishedAgain = await waitUntil { !reopened.isSending && reopened.response != nil }
        XCTAssertTrue(finishedAgain)
        XCTAssertEqual(reopened.contextVariables, ["token": "abc"])
        reopened.selectEnvironment(nil)
        saved = try JSONCoding.decode(ProjectLocalState.self, from: Data(contentsOf: stateFile(root)))
        XCTAssertNil(saved.selectedEnvironmentID)
        XCTAssertEqual(saved.contextVariables, ["token": "abc"], "切换环境不冲掉上下文")
    }

    // MARK: - 结果发布状态清空

    func testSwitchingRequestAndStartingNewSendClearExecutionResult() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        let firstID = model.draftID
        model.draftURL = "https://api.test/x"
        model.draftAssertions = [ScriptEditorSupport.newRule(type: .statusIsOk)]
        model.saveDraft()
        model.newRequest()

        HistoryStubURLProtocol.reset(.init(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data("{}".utf8)))
        model.selectOnly(firstID)
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)
        XCTAssertNotNil(model.executionResult)

        // 切到另一个请求：结果一起清掉
        model.newRequest()
        XCTAssertNil(model.executionResult)
        XCTAssertNil(model.response)

        // 重新选中并开始新发送：开始发送时旧结果立即清掉
        model.selectOnly(firstID)
        XCTAssertNil(model.executionResult)
        model.send()
        XCTAssertNil(model.executionResult, "新发送一开始就清空旧结果")
        let finishedAgain = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finishedAgain)
        XCTAssertNotNil(model.executionResult)
    }

    func testCancelAndNetworkFailureLeaveNoExecutionResult() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/slow"
        model.draftPreRequestScript = "context.set('pre', 'ran');"

        // 取消
        HistoryStubURLProtocol.reset(.init(statusCode: 200, headers: [:], body: Data("late".utf8), delay: 1.0))
        model.send()
        try? await Task.sleep(nanoseconds: 80_000_000)
        model.cancel()
        let cancelled = await waitUntil { model.responseError == "请求已取消" }
        XCTAssertTrue(cancelled)
        XCTAssertNil(model.executionResult)
        XCTAssertNil(model.response)
        XCTAssertFalse(model.isSending)
        XCTAssertEqual(model.contextVariables["pre"], "ran", "取消前前置脚本已跑过的 context 保留")

        // 网络失败
        HistoryStubURLProtocol.reset(.init(error: URLError(.cannotConnectToHost)))
        model.send()
        let failed = await waitUntil { !model.isSending && model.responseError != nil }
        XCTAssertTrue(failed)
        XCTAssertNil(model.executionResult)
        XCTAssertTrue(model.responseError?.contains("请求失败") ?? false)
        XCTAssertEqual(model.contextVariables["pre"], "ran")
    }

    // MARK: - 编辑器纯逻辑（ScriptEditorSupport）

    func testAssertionRuleDefaultsAndTypeSwitching() {
        let defaultRule = ScriptEditorSupport.newRule()
        XCTAssertEqual(defaultRule.type, .statusEquals)
        XCTAssertEqual(defaultRule.name, "状态码等于")
        XCTAssertTrue(defaultRule.enabled)
        XCTAssertEqual(defaultRule.status, 200)
        XCTAssertNil(defaultRule.path)
        XCTAssertNil(defaultRule.maxMs)

        let timeRule = ScriptEditorSupport.newRule(type: .responseTime)
        XCTAssertEqual(timeRule.name, "响应耗时小于阈值")
        XCTAssertEqual(timeRule.maxMs, 1000)
        XCTAssertNil(timeRule.status)

        // 改类型：保留 id / 启用状态 / 默认名跟着换；旧参数清掉、新参数给默认值
        var rule = ScriptEditorSupport.newRule(type: .statusEquals)
        rule.enabled = false
        let switched = ScriptEditorSupport.changingType(of: rule, to: .jsonPathEquals)
        XCTAssertEqual(switched.id, rule.id)
        XCTAssertEqual(switched.type, .jsonPathEquals)
        XCTAssertEqual(switched.name, "JSONPath 等于")
        XCTAssertFalse(switched.enabled)
        XCTAssertNil(switched.status, "旧类型参数清掉")
        XCTAssertNil(switched.path)
        XCTAssertNil(switched.expected)

        // 自定义名字保留
        rule.name = "我的断言"
        rule.status = 204
        let switchedAgain = ScriptEditorSupport.changingType(of: rule, to: .statusInRange)
        XCTAssertEqual(switchedAgain.name, "我的断言")
        XCTAssertEqual(switchedAgain.minStatus, 200)
        XCTAssertEqual(switchedAgain.maxStatus, 299)
        XCTAssertNil(switchedAgain.status)

        // 同类型不变
        XCTAssertEqual(ScriptEditorSupport.changingType(of: rule, to: .statusEquals), rule)

        // 下拉选项：未知类型也能显示出来，不重复
        let options = ScriptEditorSupport.assertionKindOptions(including: .unknown("futureKind"))
        XCTAssertEqual(options.last, .unknown("futureKind"))
        XCTAssertEqual(options.filter { $0 == .unknown("futureKind") }.count, 1)
        XCTAssertEqual(
            ScriptEditorSupport.assertionKindOptions(including: .statusIsOk).filter { $0 == .statusIsOk }.count,
            1
        )
    }

    func testEditorSupportCountingSummariesAndLogFormatting() {
        XCTAssertEqual(ScriptEditorSupport.nonEmptyScriptCount(pre: "", post: ""), 0)
        XCTAssertEqual(ScriptEditorSupport.nonEmptyScriptCount(pre: "a", post: ""), 1)
        XCTAssertEqual(ScriptEditorSupport.nonEmptyScriptCount(pre: "a", post: "b"), 2)
        XCTAssertEqual(ScriptEditorSupport.nonEmptyScriptCount(pre: " \n", post: "\t"), 0)

        XCTAssertTrue(ScriptEditorSupport.contextSummary([:]).contains("空"))
        let summary = ScriptEditorSupport.contextSummary(["token": "super-secret", "userId": "42"])
        XCTAssertTrue(summary.contains("2 个"))
        XCTAssertTrue(summary.contains("token"))
        XCTAssertTrue(summary.contains("userId"))
        XCTAssertFalse(summary.contains("super-secret"), "摘要只显示键名，不显示值（可能有 token）")

        XCTAssertEqual(ScriptEditorSupport.formattedLogs([]), "")
        XCTAssertEqual(ScriptEditorSupport.formattedLogs(["a", "b"]), "a\nb")
        let many = (0..<10).map { "line\($0)" }
        let limitedEntries = ScriptEditorSupport.formattedLogs(many, maxEntries: 3, maxCharacters: 10_000)
        XCTAssertTrue(limitedEntries.hasPrefix("line0\nline1\nline2"))
        XCTAssertTrue(limitedEntries.contains("日志过长"))
        let limitedChars = ScriptEditorSupport.formattedLogs(["12345", "67890", "abcde"], maxEntries: 10, maxCharacters: 8)
        XCTAssertTrue(limitedChars.contains("日志过长"))
        XCTAssertFalse(limitedChars.contains("abcde"))
    }
}
