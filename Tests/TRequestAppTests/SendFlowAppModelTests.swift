import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// 发送流程的并发 / 安全接线（Q1 发送代次、Q9 切走取消、Q10 准备移出主线程、
/// 安全审计 M3 项目外文件确认、准备告警、脱敏历史重放、请求体落盘目录）。
/// 全部在临时目录里跑，URLProtocol stub 不连真实网络，不弹窗口（确认弹窗用闭包注入）。
@MainActor
final class SendFlowAppModelTests: XCTestCase {

    override func setUp() {
        L10n.setLanguageOverride(.simplifiedChinese)
        super.setUp()
        HistoryStubURLProtocol.reset()
    }

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-app-send-tests-\(UUID().uuidString)", isDirectory: true)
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

    private func waitUntil(
        timeout: TimeInterval = 4,
        _ condition: @escaping () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func response(_ status: Int, body: String) -> HistoryStubURLProtocol.Stub {
        .init(statusCode: status, headers: ["Content-Type": "text/plain"], body: Data(body.utf8))
    }

    // MARK: - Q1 发送代次：取消后立刻重发，旧任务不得覆盖新状态

    func testCancelThenImmediateResendKeepsNewResponse() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/slow-a"

        // A：慢响应（0.8s 后回来）
        var slow = response(200, body: "A")
        slow.delay = 0.8
        HistoryStubURLProtocol.reset(slow)
        model.send()
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertTrue(model.isSending, "A 在途")
        model.cancel()
        XCTAssertFalse(model.isSending, "取消立即生效")
        XCTAssertEqual(model.responseError, "请求已取消")

        // B：取消后立刻重发（快响应）
        model.draftURL = "https://api.test/fast-b"
        HistoryStubURLProtocol.reset(response(201, body: "B"))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished, "B 应完成")
        XCTAssertEqual(model.response?.statusCode, 201)
        XCTAssertNil(model.responseError)

        // 等过 A 的延迟：A 的迟到完成 / 取消回调不得覆盖 B 的状态
        try? await Task.sleep(nanoseconds: 900_000_000)
        XCTAssertEqual(model.response?.statusCode, 201, "A 的迟到响应不得覆盖 B")
        XCTAssertNil(model.responseError, "A 的取消回调不得把错误写回")
        XCTAssertFalse(model.isSending, "isSending 由 B 的完成收尾，不被 A 改回 true")
        XCTAssertEqual(model.historyEntries.count, 1, "只记 B 一条历史（A 已取消不记）")
        XCTAssertEqual(model.executionResult?.request.url, "https://api.test/fast-b")
    }

    func testStaleFailureAfterCancelDoesNotOverwriteNewResult() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/slow-a"

        var slow = response(200, body: "A")
        slow.delay = 0.7
        HistoryStubURLProtocol.reset(slow)
        model.send()
        try? await Task.sleep(nanoseconds: 120_000_000)
        model.cancel()

        // B：立刻失败（网络错误）
        HistoryStubURLProtocol.reset(.init(error: URLError(.cannotConnectToHost)))
        model.send()
        let failed = await waitUntil { !model.isSending && model.responseError != nil }
        XCTAssertTrue(failed, "B 应失败")
        let bError = model.responseError
        XCTAssertTrue(bError?.contains("请求失败") ?? false, bError ?? "nil")

        // A 的迟到成功不得把错误清掉 / 把响应写进去
        try? await Task.sleep(nanoseconds: 850_000_000)
        XCTAssertEqual(model.responseError, bError, "旧任务不得改写新发送的错误状态")
        XCTAssertNil(model.response, "旧任务的响应不得写进当前响应区")
        XCTAssertFalse(model.isSending)
        XCTAssertEqual(model.historyEntries.count, 1, "只有 B 的失败记录；A 已取消不记")
    }

    func testSendWhileSendingIsIgnoredNotQueued() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/once"
        var stub = response(200, body: "ok")
        stub.delay = 0.25
        HistoryStubURLProtocol.reset(stub)

        model.send()
        XCTAssertTrue(model.isSending)
        model.send() // 双发策略：isSending 期间直接忽略
        model.replayHistoryEntry(id: UUID()) // 找不到记录 / 也不该并发
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)
        XCTAssertEqual(HistoryStubURLProtocol.requests.count, 1, "只发出去一次")
        XCTAssertEqual(model.historyEntries.count, 1)
    }

    func testCancelIsSynchronousAndDoesNotRecordHistory() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/slow"
        var stub = response(200, body: "late")
        stub.delay = 0.5
        HistoryStubURLProtocol.reset(stub)

        model.send()
        try? await Task.sleep(nanoseconds: 80_000_000)
        model.cancel()
        XCTAssertFalse(model.isSending)
        XCTAssertEqual(model.responseError, "请求已取消")
        XCTAssertNil(model.downloadProgress)
        XCTAssertNil(model.executionResult)

        // 给被取消的任务一点时间收尾：不得写历史 / 不得改状态
        try? await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(model.historyEntries.isEmpty, "取消不记历史")
        XCTAssertEqual(model.responseError, "请求已取消")
        XCTAssertNil(model.response)
        XCTAssertFalse(model.isSending)
        // 取消后可以立刻再发（isSending 已放开）
        HistoryStubURLProtocol.reset(response(200, body: "again"))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)
        XCTAssertEqual(model.response?.statusCode, 200)
    }

    // MARK: - Q9 切换选中 / 换项目取消在途请求

    func testSwitchingSelectionAbortsInFlightSendAndDropsLateResponse() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        let slowID = model.draftID
        model.draftURL = "https://api.test/slow-a"
        model.saveDraft()
        model.newRequest()
        let otherID = model.draftID
        model.draftURL = "https://api.test/other"
        model.saveDraft()

        model.selectOnly(slowID)
        var stub = response(200, body: "A")
        stub.delay = 0.6
        HistoryStubURLProtocol.reset(stub)
        model.send()
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertTrue(model.isSending)

        // 发送中切到另一条请求：在途请求取消、状态清干净
        model.selectOnly(otherID)
        XCTAssertFalse(model.isSending, "切选中取消在途请求")
        XCTAssertNil(model.response)
        XCTAssertNil(model.responseError, "切走不显示「请求已取消」——那是上一条的状态")
        XCTAssertEqual(model.draftURL, "https://api.test/other")

        // 等过 A 的返回：不得把 A 的响应写到 B 的响应区
        try? await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertNil(model.response, "旧响应不得写进新选中的请求")
        XCTAssertNil(model.responseError)
        XCTAssertFalse(model.isSending)
        XCTAssertTrue(model.historyEntries.isEmpty, "被切走取消的请求不记历史")
        XCTAssertEqual(model.draftID, otherID)
    }

    func testSwitchingProjectAbortsInFlightSend() async throws {
        let root = makeTemporaryDirectory()
        let other = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/slow-a"

        var stub = response(200, body: "A")
        stub.delay = 0.6
        HistoryStubURLProtocol.reset(stub)
        model.send()
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertTrue(model.isSending)

        // 换项目：在途请求取消，旧响应不得写进新项目界面
        model.openOrCreateProject(at: other)
        XCTAssertFalse(model.isSending, "换项目取消在途请求")
        XCTAssertNil(model.response)
        XCTAssertNil(model.responseError)
        try? await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertNil(model.response, "旧项目的响应不得写进新项目")
        XCTAssertFalse(model.isSending)
        XCTAssertTrue(model.historyEntries.isEmpty)
    }

    // MARK: - Q10 前置脚本 + 请求准备在后台线程

    func testSendReturnsImmediatelyWhilePreScriptRunsOffMainThread() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/slow-script"
        // 前置脚本忙等 ~250ms：如果在主线程跑，send() 会卡满 250ms
        model.draftPreRequestScript = "var start = Date.now(); while (Date.now() - start < 250) {} console.log('spun');"
        HistoryStubURLProtocol.reset(response(200, body: "ok"))

        let started = Date()
        model.send()
        let callDuration = Date().timeIntervalSince(started)
        XCTAssertLessThan(callDuration, 0.12, "send() 立刻返回（脚本在后台线程跑，不占主线程），实测 \(callDuration)")
        XCTAssertTrue(model.isSending, "状态同步置为发送中")

        let finished = await waitUntil(timeout: 6) { !model.isSending && model.response != nil }
        XCTAssertTrue(finished, "后台跑完前置脚本后正常发出并完成")
        XCTAssertNil(model.responseError)
        XCTAssertEqual(model.executionResult?.scriptLogs, ["spun"], "前置脚本确实执行了")
        XCTAssertEqual(HistoryStubURLProtocol.requests.count, 1)
    }

    // MARK: - 安全 M3：读取项目目录外的文件要确认（默认按钮「取消」）

    private func makeMultipartFileDraft(model: AppModel, path: String) {
        model.newRequest()
        model.draftURL = "https://api.test/upload"
        model.draftBodyKind = .multipart
        model.draftMultipartParts = [DraftMultipartPart(kind: .file, name: "f", path: path)]
    }

    private func writeFile(_ url: URL, _ text: String) throws {
        try Data(text.utf8).write(to: url)
    }

    func testExternalFileConfirmationDeclinedCancelsSendWithoutHistory() async throws {
        let root = makeTemporaryDirectory()
        let outsideDirectory = makeTemporaryDirectory()
        let outsideFile = outsideDirectory.appendingPathComponent("secret.txt")
        try writeFile(outsideFile, "top-secret")

        let model = makeModel(root)
        makeMultipartFileDraft(model: model, path: outsideFile.path)

        var seen: [[ExternalFileReference]] = []
        model.confirmExternalFileAccess = { references in
            seen.append(references)
            return false // 用户点「取消」（默认按钮）
        }
        HistoryStubURLProtocol.reset(response(200, body: "ok"))
        model.send()
        let finished = await waitUntil { !model.isSending && model.responseError != nil }
        XCTAssertTrue(finished, "确认被拒 → 结束发送")

        XCTAssertEqual(seen.count, 1, "发送前问了一次")
        XCTAssertEqual(seen.first?.count, 1)
        XCTAssertEqual(seen.first?.first?.path, outsideFile.resolvingSymlinksInPath().path)
        XCTAssertEqual(seen.first?.first?.fieldName, "f")
        XCTAssertEqual(seen.first?.first?.byteCount, 10)
        XCTAssertTrue(HistoryStubURLProtocol.requests.isEmpty, "用户取消：不发送")
        XCTAssertTrue(model.historyEntries.isEmpty, "用户取消：不记历史")
        XCTAssertTrue(model.responseError?.contains("取消发送") ?? false, model.responseError ?? "nil")
        XCTAssertFalse(model.isSending)
    }

    func testExternalFileConfirmationApprovedSendsRequest() async throws {
        let root = makeTemporaryDirectory()
        let outsideDirectory = makeTemporaryDirectory()
        let outsideFile = outsideDirectory.appendingPathComponent("data.txt")
        try writeFile(outsideFile, "payload")

        let model = makeModel(root)
        makeMultipartFileDraft(model: model, path: outsideFile.path)

        var seen: [[ExternalFileReference]] = []
        model.confirmExternalFileAccess = { references in
            seen.append(references)
            return true // 用户点「仍要发送」
        }
        HistoryStubURLProtocol.reset(response(200, body: "ok"))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished, "确认后正常发送")
        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(seen.first?.first?.path, outsideFile.resolvingSymlinksInPath().path)
        XCTAssertEqual(HistoryStubURLProtocol.requests.count, 1)
        XCTAssertNil(model.responseError)
        XCTAssertEqual(model.historyEntries.count, 1)
    }

    func testProjectInternalMultipartFileSkipsConfirmation() async throws {
        let root = makeTemporaryDirectory()
        let insideFile = root.appendingPathComponent("local.txt")
        try writeFile(insideFile, "inside")

        let model = makeModel(root)
        makeMultipartFileDraft(model: model, path: insideFile.path)

        var askCount = 0
        model.confirmExternalFileAccess = { _ in
            askCount += 1
            return false
        }
        HistoryStubURLProtocol.reset(response(200, body: "ok"))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished, "项目内文件直接发")
        XCTAssertEqual(askCount, 0, "项目目录内的文件不弹确认")
        XCTAssertEqual(HistoryStubURLProtocol.requests.count, 1)
    }

    // MARK: - 准备阶段的告警（非法头被跳过）小字提示，不拦发送

    func testPreparationWarningsSurfaceSkippedIllegalHeader() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/x"
        model.draftHeaders = [
            KeyValueItem(key: "X-Bad", value: "line1\r\nX-Injected: evil"),
            KeyValueItem(key: "X-Good", value: "1")
        ]
        HistoryStubURLProtocol.reset(response(200, body: "ok"))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished, "非法头只跳过，不拦发送")
        XCTAssertEqual(model.preparationWarnings.count, 1, "一条告警：\(model.preparationWarnings)")
        XCTAssertTrue(model.preparationWarnings.first?.contains("X-Bad") ?? false, model.preparationWarnings.first ?? "nil")
        let sent = try XCTUnwrap(HistoryStubURLProtocol.requests.first)
        XCTAssertNil(sent.value(forHTTPHeaderField: "X-Injected"), "CRLF 注入头没被发出去")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Good"), "1")
        XCTAssertNil(model.responseError)
    }

    func testPreparationWarningsClearedOnNextSend() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/x"
        model.draftHeaders = [KeyValueItem(key: "X-Bad", value: "line1\r\nX-Injected: evil")]
        HistoryStubURLProtocol.reset(response(200, body: "ok"))
        model.send()
        _ = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertFalse(model.preparationWarnings.isEmpty)

        // 清掉坏头再发：告警清空
        model.draftHeaders = []
        HistoryStubURLProtocol.reset(response(200, body: "ok"))
        model.send()
        _ = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(model.preparationWarnings.isEmpty)
    }

    // MARK: - 脱敏历史的重放 / 载入用 replayRequest（不带占位符）

    private func makeSanitizedHistoryProject() throws -> (root: URL, entryID: UUID, project: URL) {
        let root = makeTemporaryDirectory()
        let request = APIRequest(
            name: "脱敏重放",
            method: .get,
            url: "https://api.test/me",
            queryItems: [KeyValueItem(key: "api_key", value: "k-123"), KeyValueItem(key: "page", value: "2")],
            headers: [
                KeyValueItem(key: "Authorization", value: "Bearer real-token"),
                KeyValueItem(key: "X-Trace", value: "trace-1")
            ]
        )
        let entry = RequestHistoryEntry(request: request, statusCode: 200)
        // 写盘时脱敏（HistoryRedaction）：敏感值变成「••••」占位符
        try RequestHistoryStore(projectRootURL: root).save([entry])
        return (root, entry.id, root)
    }

    func testReplayHistoryEntryDropsRedactedPlaceholders() async throws {
        let (root, entryID, _) = try makeSanitizedHistoryProject()
        let model = makeModel(root)
        let stored = try XCTUnwrap(model.historyEntries.first { $0.id == entryID })
        XCTAssertEqual(stored.request.headers.first { $0.key == "Authorization" }?.value, HistoryRedaction.redactedValue, "盘上是脱敏占位符")

        HistoryStubURLProtocol.reset(response(200, body: "ok"))
        XCTAssertTrue(model.replayHistoryEntry(id: entryID))
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished, "重放完成")
        let sent = try XCTUnwrap(HistoryStubURLProtocol.requests.first)
        XCTAssertNil(sent.value(forHTTPHeaderField: "Authorization"), "脱敏占位符不带去重放")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Trace"), "trace-1")
        let sentURL = try XCTUnwrap(sent.url?.absoluteString)
        XCTAssertFalse(sentURL.contains("api_key"), "脱敏的 query 参数也不发：\(sentURL)")
        XCTAssertTrue(sentURL.contains("page=2"), sentURL)
        XCTAssertNil(model.preparationWarnings.first { $0.contains("脱敏") }, "replayRequest 已经先去掉了占位符，不该再出现「跳过」告警：\(model.preparationWarnings)")
    }

    func testLoadHistoryEntryIntoEditorUsesReplayRequest() throws {
        let (root, entryID, _) = try makeSanitizedHistoryProject()
        let model = makeModel(root)
        let createdID = try XCTUnwrap(model.loadHistoryEntryIntoEditor(id: entryID))
        let created = try XCTUnwrap(model.collections.first?.request(withID: createdID))
        XCTAssertNil(created.headers.first { $0.key == "Authorization" }, "载入编辑器也不带脱敏占位符")
        XCTAssertEqual(created.headers.first { $0.key == "X-Trace" }?.value, "trace-1")
        XCTAssertNil(created.queryItems.first { $0.key == "api_key" })
        XCTAssertEqual(created.queryItems.first { $0.key == "page" }?.value, "2")
        XCTAssertNotEqual(created.id, entryID, "载入是新请求（新 id）")
    }

    // MARK: - 请求体落盘目录 = 项目 .trequest/cache（安全接线：不落系统临时目录）

    func testPreparedDraftStoresBodyFileInProjectCacheAndFlagsExternalFiles() throws {
        let root = makeTemporaryDirectory()
        let outsideDirectory = makeTemporaryDirectory()
        let outsideFile = outsideDirectory.appendingPathComponent("big.txt")
        try writeFile(outsideFile, String(repeating: "x", count: 1024))

        let model = makeModel(root)
        makeMultipartFileDraft(model: model, path: outsideFile.path)
        let preparation = try model.preparedDraft()
        XCTAssertTrue(preparation.isBodyFileBacked, "含文件的 multipart 必须落盘（不整块进内存）")
        let bodyPath = try XCTUnwrap(preparation.bodyFile?.fileURL.path)
        XCTAssertTrue(
            bodyPath.hasPrefix(root.appendingPathComponent(".trequest/cache").resolvingSymlinksInPath().path),
            "请求体落盘到项目 .trequest/cache/，不落系统临时目录：\(bodyPath)"
        )
        XCTAssertEqual(preparation.externalFilePaths.map(\.path), [outsideFile.resolvingSymlinksInPath().path])

        // 项目内的文件：不出现在 externalFilePaths
        let insideFile = root.appendingPathComponent("inside.txt")
        try writeFile(insideFile, "inside")
        model.draftMultipartParts = [DraftMultipartPart(kind: .file, name: "f", path: insideFile.path)]
        let insidePreparation = try model.preparedDraft()
        XCTAssertTrue(insidePreparation.externalFilePaths.isEmpty, "项目目录内文件不算外部文件")
    }

    // MARK: - Q11：一次发送里同一凭证只解密一次（脚本桥接与准备共用缓存）

    func testSingleSendDecryptsEachCredentialOnce() async throws {
        let root = makeTemporaryDirectory()
        let vaultDirectory = makeTemporaryDirectory()
        let key = Data((0..<32).map { UInt8($0) })
        let provider = InMemoryMasterKeyProvider(key: key)
        let model = AppModel()
        model.urlSessionConfiguration = HistoryStubURLProtocol.makeConfiguration()
        model.configureCredentialVault(directory: vaultDirectory, masterKeyProvider: provider)
        model.openOrCreateProject(at: root)

        let credential = StoredCredential(
            id: "sso",
            name: "SSO",
            kind: .bearer,
            secret: .bearer(token: "tok-once"),
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        XCTAssertTrue(model.saveCredential(credential))

        model.newRequest()
        model.draftURL = "https://api.test/me"
        model.draftHeaders = [
            KeyValueItem(key: "X-Copy", value: "{{cred:sso}}"),
            KeyValueItem(key: "Authorization", value: "Bearer {{cred:sso}}")
        ]
        model.draftAuth = .credentialRef("sso")
        model.draftPreRequestScript = "request.setHeader('X-Script', credential('sso'));"

        // 一次发送：占位符 ×2 + 认证注入 + 脚本 credential('sso') —— 同一个 id 只解一次
        let before = provider.callCount
        HistoryStubURLProtocol.reset(response(200, body: "ok"))
        model.send()
        _ = await waitUntil { !model.isSending && (model.response != nil || model.responseError != nil) }
        let decryptions = provider.callCount - before
        XCTAssertEqual(decryptions, 1, "一次发送里同一凭证只解一次（N3 / Q11），实际 \(decryptions)")

        let sent = try XCTUnwrap(HistoryStubURLProtocol.requests.first)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Authorization"), "Bearer tok-once")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Copy"), "tok-once")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Script"), "tok-once")
    }
}
