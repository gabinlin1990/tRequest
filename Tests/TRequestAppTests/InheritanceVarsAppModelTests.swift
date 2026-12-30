import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// 0.2 接线：多级变量 / secret / 集合·分组继承在 App 的编辑与发送接线 +
/// 请求级变量（含私密值）落盘与回填 + 请求级覆盖 UI 的纯逻辑。
/// 全部在临时目录里跑；HTTP 走 `HistoryStubURLProtocol` / `RunnerStubURLProtocol`（不连外网）或本地 SSE 测试服务器，
/// 不弹窗口 / 面板、不启 GUI、不碰真实 Keychain。
@MainActor
final class InheritanceVarsAppModelTests: XCTestCase {

    override func setUp() {
        L10n.setLanguageOverride(.simplifiedChinese)
        super.setUp()
        HistoryStubURLProtocol.reset()
        RunnerStubURLProtocol.reset()
    }

    // MARK: - 夹具

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-app-vars-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func writeCollections(_ collections: [CollectionGroup], to root: URL) throws {
        let store = try ProjectStore.createProject(at: root, name: "vars-tests", initGit: false)
        for collection in collections {
            try store.save(collection: collection)
        }
    }

    private func makeModel(_ root: URL, configure: ((AppModel) -> Void)? = nil) -> AppModel {
        let model = AppModel()
        model.urlSessionConfiguration = HistoryStubURLProtocol.makeConfiguration()
        model.networkSettingsProvider = { NetworkSettings() }
        configure?(model)
        model.openOrCreateProject(at: root)
        return model
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func okStub() -> HistoryStubURLProtocol.Stub {
        .init(statusCode: 200, headers: ["Content-Type": "text/plain"], body: Data("ok".utf8))
    }

    private func collectionFiles(_ root: URL) -> [URL] {
        let directory = root.appendingPathComponent("collections", isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func collectionFileText(_ root: URL) throws -> String {
        try collectionFiles(root).map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
    }

    /// 直接解码集合文件（**不**回填 secret）：用来断言 secret 值确实不在仓库文件里。
    private func rawCollections(_ root: URL) throws -> [CollectionGroup] {
        try collectionFiles(root).map { url in
            try JSONCoding.decode(CollectionGroup.self, from: Data(contentsOf: url))
        }
    }

    private func environmentFileText(_ root: URL) throws -> String {
        let directory = root.appendingPathComponent("environments", isDirectory: true)
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "json" }
        return try files.map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
    }

    private func secretsText(_ root: URL) throws -> String {
        let url = root.appendingPathComponent(".trequest/secrets.json")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// 项目目录里进 Git 的那部分文本（排除 .git / .trequest）：secret 明文不得出现在这里。
    private func projectFileText(_ root: URL) -> String {
        var parts: [String] = []
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return ""
        }
        for case let url as URL in enumerator {
            if url.pathComponents.contains(".git") || url.pathComponents.contains(".trequest") { continue }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                parts.append(text)
            }
        }
        return parts.joined(separator: "\n")
    }

    private func configureVault(_ model: AppModel) -> URL {
        let directory = makeTemporaryDirectory()
        let key = Data((0..<32).map { UInt8($0) })
        model.configureCredentialVault(directory: directory, masterKeyProvider: InMemoryMasterKeyProvider(key: key))
        return directory
    }

    private func bearerCredential(id: String, name: String, token: String) -> StoredCredential {
        StoredCredential(
            id: id,
            name: name,
            kind: .bearer,
            secret: .bearer(token: token),
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    private func sendAndWait(_ model: AppModel) async -> Bool {
        model.send()
        return await waitUntil { !model.isSending && (model.response != nil || model.responseError != nil) }
    }

    private func assertSendSucceeds(_ model: AppModel, file: StaticString = #filePath, line: UInt = #line) async {
        let finished = await sendAndWait(model)
        XCTAssertTrue(finished, model.responseError ?? "请求应完成", file: file, line: line)
    }

    // MARK: - 1. 发送路径接继承（startSend）

    func testStartSendAppliesInheritedCollectionAndGroupHeaders() async throws {
        let root = makeTemporaryDirectory()
        let request = APIRequest(
            name: "继承头",
            url: "https://api.test/headers",
            headers: [
                KeyValueItem(key: "X-Request", value: "req"),
                KeyValueItem(key: "X-Override", value: "request-wins")
            ]
        )
        let group = CollectionGroup(
            name: "内层",
            items: [.request(request)],
            headers: [
                KeyValueItem(key: "X-Group", value: "group"),
                KeyValueItem(key: "X-Override", value: "group-loses-to-request")
            ]
        )
        let collection = CollectionGroup(
            name: "集合",
            items: [.group(group)],
            headers: [
                KeyValueItem(key: "X-Col", value: "col"),
                KeyValueItem(key: "X-Override", value: "collection-loses")
            ]
        )
        try writeCollections([collection], to: root)
        let model = makeModel(root)
        model.selectOnly(request.id)
        HistoryStubURLProtocol.reset(okStub())

        let finished = await sendAndWait(model)
        XCTAssertTrue(finished, model.responseError ?? "请求应完成")
        let sent = try XCTUnwrap(HistoryStubURLProtocol.requests.first)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Col"), "col", "集合默认请求头应继承到发送")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Group"), "group", "分组默认请求头应继承到发送")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Request"), "req")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Override"), "request-wins", "请求自身头覆盖继承头")
    }

    func testStartSendResolvesCollectionGroupAndRequestVariablesPrecedence() async throws {
        let root = makeTemporaryDirectory()
        let withRequestVar = APIRequest(
            name: "请求级",
            url: "{{baseUrl}}/{{who}}/{{groupVar}}",
            variables: [KeyValueItem(key: "who", value: "request")]
        )
        let withoutRequestVar = APIRequest(name: "集合级", url: "{{baseUrl}}/{{who}}/{{groupVar}}")
        let group = CollectionGroup(
            name: "内层",
            items: [.request(withRequestVar), .request(withoutRequestVar)],
            variables: [
                KeyValueItem(key: "who", value: "group"),
                KeyValueItem(key: "groupVar", value: "g")
            ]
        )
        let collection = CollectionGroup(
            name: "集合",
            items: [.group(group)],
            variables: [
                KeyValueItem(key: "baseUrl", value: "https://api.test"),
                KeyValueItem(key: "who", value: "collection")
            ]
        )
        try writeCollections([collection], to: root)
        let model = makeModel(root)
        let envID = try XCTUnwrap(model.addEnvironment(named: "Dev"))
        model.setEnvironmentVariables(id: envID, [KeyValueItem(key: "who", value: "env")])
        model.flushEnvironmentSaves()
        model.selectEnvironment(envID)

        HistoryStubURLProtocol.reset(okStub())
        model.selectOnly(withRequestVar.id)
        await assertSendSucceeds(model)
        let firstURL = try XCTUnwrap(HistoryStubURLProtocol.requests.last?.url?.absoluteString)
        XCTAssertEqual(firstURL, "https://api.test/request/g", "请求级变量 > 集合级 > 分组级 > 环境变量")

        HistoryStubURLProtocol.reset(okStub())
        model.selectOnly(withoutRequestVar.id)
        await assertSendSucceeds(model)
        let secondURL = try XCTUnwrap(HistoryStubURLProtocol.requests.last?.url?.absoluteString)
        XCTAssertEqual(secondURL, "https://api.test/collection/g", "集合级 > 分组级 > 环境变量；分组变量仍然生效")
    }

    func testStartSendInjectsInheritedCollectionAuth() async throws {
        let root = makeTemporaryDirectory()
        let request = APIRequest(name: "集合认证", url: "https://api.test/auth")
        let collection = CollectionGroup(
            name: "集合",
            items: [.request(request)],
            auth: .credentialRef("cred-col")
        )
        try writeCollections([collection], to: root)
        let model = makeModel(root) { _ = self.configureVault($0) }
        XCTAssertTrue(model.saveCredential(bearerCredential(id: "cred-col", name: "集合令牌", token: "col-token")))
        model.selectOnly(request.id)
        HistoryStubURLProtocol.reset(okStub())

        await assertSendSucceeds(model)
        let sent = try XCTUnwrap(HistoryStubURLProtocol.requests.first)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Authorization"), "Bearer col-token", "集合默认认证应注入")
    }

    func testGroupAuthOverridesCollectionAuthAndRequestAuthWins() async throws {
        let root = makeTemporaryDirectory()
        let inherited = APIRequest(name: "继承分组认证", url: "https://api.test/group-auth")
        let ownAuth = APIRequest(
            name: "自带认证",
            url: "https://api.test/own-auth",
            auth: .credentialRef("cred-request")
        )
        let group = CollectionGroup(
            name: "内层",
            items: [.request(inherited), .request(ownAuth)],
            auth: .credentialRef("cred-group")
        )
        let collection = CollectionGroup(
            name: "集合",
            items: [.group(group)],
            auth: .credentialRef("cred-col")
        )
        try writeCollections([collection], to: root)
        let model = makeModel(root) { _ = self.configureVault($0) }
        XCTAssertTrue(model.saveCredential(bearerCredential(id: "cred-col", name: "集合令牌", token: "col-token")))
        XCTAssertTrue(model.saveCredential(bearerCredential(id: "cred-group", name: "分组令牌", token: "group-token")))
        XCTAssertTrue(model.saveCredential(bearerCredential(id: "cred-request", name: "请求令牌", token: "request-token")))

        HistoryStubURLProtocol.reset(okStub())
        model.selectOnly(inherited.id)
        await assertSendSucceeds(model)
        XCTAssertEqual(
            HistoryStubURLProtocol.requests.first?.value(forHTTPHeaderField: "Authorization"),
            "Bearer group-token",
            "分组默认认证由近及远优先于集合"
        )

        HistoryStubURLProtocol.reset(okStub())
        model.selectOnly(ownAuth.id)
        await assertSendSucceeds(model)
        XCTAssertEqual(
            HistoryStubURLProtocol.requests.first?.value(forHTTPHeaderField: "Authorization"),
            "Bearer request-token",
            "请求自身 auth 优先于继承"
        )
    }

    // MARK: - 2. draftVariableHint 带 inheritance

    func testDraftVariableHintUsesInheritedVariables() throws {
        let root = makeTemporaryDirectory()
        let request = APIRequest(name: "提示", url: "{{baseUrl}}/{{groupVar}}/{{missingVar}}")
        let group = CollectionGroup(name: "内层", items: [.request(request)], variables: [KeyValueItem(key: "groupVar", value: "g")])
        let collection = CollectionGroup(
            name: "集合",
            items: [.group(group)],
            variables: [KeyValueItem(key: "baseUrl", value: "https://api.test")]
        )
        try writeCollections([collection], to: root)
        let model = makeModel(root)
        model.selectOnly(request.id)
        model.refreshVariableHintNow()
        let hint = try XCTUnwrap(model.draftVariableHint)
        XCTAssertTrue(hint.contains("missingVar"), hint)
        XCTAssertFalse(hint.contains("baseUrl"), "集合 / 分组变量已定义，不应报未定义：\(hint)")
        XCTAssertFalse(hint.contains("groupVar"), "分组变量已定义，不应报未定义：\(hint)")
    }

    // MARK: - 3. 请求级变量（含 secret）保存往返

    func testDraftVariablesSaveAndReloadRoundTrip() throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/vars"
        model.draftVariables = [
            KeyValueItem(key: "region", value: "cn"),
            KeyValueItem(key: "disabledVar", value: "x", enabled: false)
        ]
        model.saveDraft()
        let savedID = model.draftID
        let saved = try XCTUnwrap(model.findRequest(id: savedID))
        XCTAssertEqual(saved.variables?.map(\.key), ["region", "disabledVar"])

        model.newRequest()
        XCTAssertEqual(model.draftVariables, [], "新请求草稿变量为空")
        model.selectOnly(savedID)
        XCTAssertEqual(model.draftVariables.map(\.key), ["region", "disabledVar"], "重选请求恢复请求级变量")

        let reopened = makeModel(root)
        reopened.selectOnly(savedID)
        XCTAssertEqual(reopened.draftVariables.map(\.value), ["cn", "x"])
        XCTAssertEqual(reopened.draftVariables.last?.enabled, false)
    }

    func testRequestLevelSecretVariableStoredInSecretsOnlyAndRefilled() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/secret"
        model.draftHeaders = [KeyValueItem(key: "X-Token", value: "{{apiToken}}")]
        let secretItem = KeyValueItem(key: "apiToken", value: "req-super-secret", isSecret: true)
        model.draftVariables = [
            KeyValueItem(key: "plain", value: "plain-value"),
            secretItem
        ]
        model.saveDraft()
        let savedID = model.draftID

        let rawText = try collectionFileText(root)
        XCTAssertFalse(rawText.contains("req-super-secret"), "secret 明文不得进 collections JSON")
        XCTAssertTrue(rawText.contains("plain-value"), "非 secret 变量照常进仓库文件")
        XCTAssertTrue(rawText.contains("\"isSecret\""), rawText)

        let raw = try XCTUnwrap(rawCollections(root).first?.request(withID: savedID))
        let storedSecret = try XCTUnwrap(raw.variables?.first(where: { $0.key == "apiToken" }))
        XCTAssertTrue(storedSecret.isSecret)
        XCTAssertEqual(storedSecret.value, "", "secret 条目在集合文件里 value 为空")

        let secrets = try secretsText(root)
        XCTAssertTrue(secrets.contains("req-super-secret"), "真值应落本机 .trequest/secrets.json")
        let collectionID = try XCTUnwrap(model.collectionID(containing: savedID))
        let decodedSecrets = try JSONCoding.decode(ProjectSecrets.self, from: Data(contentsOf: root.appendingPathComponent(".trequest/secrets.json")))
        XCTAssertEqual(decodedSecrets.secret(scope: collectionID, itemID: secretItem.id), "req-super-secret")

        // 重开项目：secret 值由 store listCollections 回填进内存，运行期 {{apiToken}} 解析到明文。
        let reopened = makeModel(root)
        reopened.selectOnly(savedID)
        XCTAssertEqual(reopened.draftVariables.first(where: { $0.key == "apiToken" })?.value, "req-super-secret")
        HistoryStubURLProtocol.reset(okStub())
        await assertSendSucceeds(reopened)
        XCTAssertEqual(
            HistoryStubURLProtocol.requests.first?.value(forHTTPHeaderField: "X-Token"),
            "req-super-secret",
            "回填后的 secret 变量应参与发送解析"
        )
    }

    // MARK: - 4. 环境 secret 变量（KeyValueEditor 私密列的数据通路）

    func testEnvironmentSecretVariableStoredInSecretsAndRefilled() throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let envID = try XCTUnwrap(model.addEnvironment(named: "Dev"))
        let secretItem = KeyValueItem(key: "password", value: "env-super-secret", isSecret: true)
        let plainItem = KeyValueItem(key: "host", value: "https://api.test")
        model.setEnvironmentVariables(id: envID, [secretItem, plainItem])
        model.flushEnvironmentSaves()

        let envText = try environmentFileText(root)
        XCTAssertFalse(envText.contains("env-super-secret"), "secret 明文不得进 environments JSON")
        XCTAssertTrue(envText.contains("https://api.test"), "非 secret 不受影响")
        let encodedEnv = try JSONCoding.decode(APIEnvironment.self, from: Data(contentsOf: root.appendingPathComponent("environments/\(envID.uuidString).json")))
        let storedSecret = try XCTUnwrap(encodedEnv.variables.first(where: { $0.key == "password" }))
        XCTAssertEqual(storedSecret.value, "")
        XCTAssertTrue(storedSecret.isSecret)
        XCTAssertEqual(encodedEnv.variables.first(where: { $0.key == "host" })?.value, "https://api.test")

        let decodedSecrets = try JSONCoding.decode(ProjectSecrets.self, from: Data(contentsOf: root.appendingPathComponent(".trequest/secrets.json")))
        XCTAssertEqual(decodedSecrets.secret(scope: envID, itemID: secretItem.id), "env-super-secret")

        let reopened = makeModel(root)
        let reloadedEnv = try XCTUnwrap(reopened.environment(withID: envID))
        XCTAssertEqual(reloadedEnv.variables.first(where: { $0.key == "password" })?.value, "env-super-secret", "重开环境时 secret 值按条目 id 回填")
        XCTAssertEqual(reloadedEnv.variables.first(where: { $0.key == "host" })?.value, "https://api.test")
    }

    func testEditingSecretEnvironmentVariableUpdatesSecretsNotEnvironmentJSON() throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let envID = try XCTUnwrap(model.addEnvironment(named: "Dev"))
        let secretItem = KeyValueItem(key: "token", value: "first-secret", isSecret: true)
        model.setEnvironmentVariables(id: envID, [secretItem])
        model.flushEnvironmentSaves()

        var edited = try XCTUnwrap(model.environment(withID: envID)?.variables)
        edited[0].value = "second-secret"
        model.setEnvironmentVariables(id: envID, edited)
        model.flushEnvironmentSaves()

        let envText = try environmentFileText(root)
        XCTAssertFalse(envText.contains("first-secret"))
        XCTAssertFalse(envText.contains("second-secret"))
        let decodedSecrets = try JSONCoding.decode(ProjectSecrets.self, from: Data(contentsOf: root.appendingPathComponent(".trequest/secrets.json")))
        XCTAssertEqual(decodedSecrets.secret(scope: envID, itemID: secretItem.id), "second-secret", "改值只更新本机 secrets")

        // 取消「私密」勾选后再保存：值回到环境文件、secrets 里该条被清掉。
        var publicItem = edited[0]
        publicItem.isSecret = false
        model.setEnvironmentVariables(id: envID, [publicItem])
        model.flushEnvironmentSaves()
        let envTextAfter = try environmentFileText(root)
        XCTAssertTrue(envTextAfter.contains("second-secret"), "取消私密后值写回环境文件")
        let secretsAfter = try JSONCoding.decode(ProjectSecrets.self, from: Data(contentsOf: root.appendingPathComponent(".trequest/secrets.json")))
        XCTAssertNil(secretsAfter.secret(scope: envID, itemID: secretItem.id), "不再私密的条目从 secrets 清掉")
    }

    // MARK: - 5. 集合 / 分组设置（保存 / 撤销 / secret / 归一化）

    func testSaveCollectionSettingsPersistsVariablesHeadersAndAuth() throws {
        let root = makeTemporaryDirectory()
        let collection = CollectionGroup(name: "订单", items: [.request(APIRequest(name: "A", url: "https://api.test/a"))])
        try writeCollections([collection], to: root)
        let model = makeModel(root)
        let secretItem = KeyValueItem(key: "apiKey", value: "collection-super-secret", isSecret: true)
        let variables = [
            KeyValueItem(key: "tenant", value: "acme"),
            secretItem
        ]
        let headers = [KeyValueItem(key: "X-Client", value: "tRequest")]
        XCTAssertTrue(model.saveCollectionSettings(
            collectionID: collection.id,
            variables: variables,
            headers: headers,
            auth: .credentialRef("cred-col")
        ))

        let updated = try XCTUnwrap(model.collections.first(where: { $0.id == collection.id }))
        XCTAssertEqual(updated.variables?.count, 2)
        XCTAssertEqual(updated.headers?.map(\.key), ["X-Client"])
        XCTAssertEqual(updated.auth, .credentialRef("cred-col"))

        let rawText = try collectionFileText(root)
        XCTAssertFalse(rawText.contains("collection-super-secret"), "集合 secret 明文不得进集合 JSON")
        XCTAssertTrue(rawText.contains("tenant"), rawText)
        XCTAssertTrue(rawText.contains("X-Client"))
        XCTAssertTrue(rawText.contains("cred-col"))
        let raw = try XCTUnwrap(rawCollections(root).first(where: { $0.id == collection.id }))
        XCTAssertEqual(raw.variables?.first(where: { $0.key == "apiKey" })?.value, "")
        XCTAssertEqual(raw.variables?.first(where: { $0.key == "apiKey" })?.isSecret, true)

        let decodedSecrets = try JSONCoding.decode(ProjectSecrets.self, from: Data(contentsOf: root.appendingPathComponent(".trequest/secrets.json")))
        XCTAssertEqual(decodedSecrets.secret(scope: collection.id, itemID: secretItem.id), "collection-super-secret")

        let reopened = makeModel(root)
        let reloaded = try XCTUnwrap(reopened.collections.first(where: { $0.id == collection.id }))
        XCTAssertEqual(reloaded.variables?.first(where: { $0.key == "apiKey" })?.value, "collection-super-secret", "重开集合时 secret 回填")
        XCTAssertEqual(reloaded.headers?.first?.value, "tRequest")
        XCTAssertEqual(reloaded.auth, .credentialRef("cred-col"))
    }

    func testClearingCollectionSettingsRemovesJSONKeys() throws {
        let root = makeTemporaryDirectory()
        let collection = CollectionGroup(
            name: "订单",
            items: [.request(APIRequest(name: "A", url: "https://api.test/a"))],
            variables: [KeyValueItem(key: "v", value: "1")],
            headers: [KeyValueItem(key: "X-H", value: "h")],
            auth: .credentialRef("cred-x")
        )
        try writeCollections([collection], to: root)
        let model = makeModel(root)
        XCTAssertTrue(model.saveCollectionSettings(
            collectionID: collection.id,
            variables: [],
            headers: [],
            auth: .none
        ))
        let raw = try XCTUnwrap(rawCollections(root).first(where: { $0.id == collection.id }))
        XCTAssertNil(raw.variables)
        XCTAssertNil(raw.headers)
        XCTAssertNil(raw.auth)
        let fileURL = try XCTUnwrap(collectionFiles(root).first)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any])
        XCTAssertNil(json["variables"], "空数组归一成 nil，不写键")
        XCTAssertNil(json["headers"])
        XCTAssertNil(json["auth"])
    }

    func testSaveCollectionSettingsCanBeUndoneAndRedone() throws {
        let root = makeTemporaryDirectory()
        let collection = CollectionGroup(name: "订单", items: [.request(APIRequest(name: "A", url: "https://api.test/a"))])
        try writeCollections([collection], to: root)
        let model = makeModel(root)
        XCTAssertTrue(model.saveCollectionSettings(
            collectionID: collection.id,
            variables: [KeyValueItem(key: "tenant", value: "acme")],
            headers: [KeyValueItem(key: "X-Client", value: "tRequest")],
            auth: .credentialRef("cred-col")
        ))
        XCTAssertNotNil(model.collections.first?.variables)

        model.undo()
        let undone = try XCTUnwrap(model.collections.first(where: { $0.id == collection.id }))
        XCTAssertNil(undone.variables, "撤销恢复集合设置前的状态")
        XCTAssertNil(undone.headers)
        XCTAssertNil(undone.auth)
        let rawAfterUndo = try XCTUnwrap(rawCollections(root).first(where: { $0.id == collection.id }))
        XCTAssertNil(rawAfterUndo.variables, "撤销同时写回磁盘")

        model.redo()
        let redone = try XCTUnwrap(model.collections.first(where: { $0.id == collection.id }))
        XCTAssertEqual(redone.variables?.first?.value, "acme")
        XCTAssertEqual(redone.headers?.first?.key, "X-Client")
        XCTAssertEqual(redone.auth, .credentialRef("cred-col"))
    }

    func testSaveGroupSettingsPersistsIntoNestedGroupAndUndo() throws {
        let root = makeTemporaryDirectory()
        let inner = APIRequest(name: "内层请求", url: "https://api.test/inner")
        let innerGroup = CollectionGroup(name: "子分组", items: [.request(inner)])
        let outerGroup = CollectionGroup(name: "外层", items: [.group(innerGroup)])
        let collection = CollectionGroup(name: "订单", items: [.group(outerGroup)])
        try writeCollections([collection], to: root)
        let model = makeModel(root)
        let secretItem = KeyValueItem(key: "groupSecret", value: "group-super-secret", isSecret: true)
        XCTAssertTrue(model.saveGroupSettings(
            collectionID: collection.id,
            groupID: innerGroup.id,
            variables: [secretItem, KeyValueItem(key: "region", value: "cn")],
            headers: [KeyValueItem(key: "X-Group", value: "inner")],
            auth: .credentialRef("cred-group")
        ))

        let updatedGroup = try XCTUnwrap(model.collections.first?.group(withID: innerGroup.id))
        XCTAssertEqual(updatedGroup.variables?.count, 2)
        XCTAssertEqual(updatedGroup.headers?.first?.value, "inner")
        XCTAssertEqual(updatedGroup.auth, .credentialRef("cred-group"))

        let rawText = try collectionFileText(root)
        XCTAssertFalse(rawText.contains("group-super-secret"), "分组 secret 明文不得进集合 JSON")
        let rawGroup = try XCTUnwrap(rawCollections(root).first?.group(withID: innerGroup.id))
        XCTAssertEqual(rawGroup.variables?.first(where: { $0.key == "groupSecret" })?.value, "")
        let decodedSecrets = try JSONCoding.decode(ProjectSecrets.self, from: Data(contentsOf: root.appendingPathComponent(".trequest/secrets.json")))
        XCTAssertEqual(decodedSecrets.secret(scope: collection.id, itemID: secretItem.id), "group-super-secret", "分组 secret 归集合 id 作用域")

        let reopened = makeModel(root)
        let reloadedInner = try XCTUnwrap(reopened.collections.first?.group(withID: innerGroup.id))
        XCTAssertEqual(reloadedInner.variables?.first(where: { $0.key == "groupSecret" })?.value, "group-super-secret", "重开回填分组 secret")

        model.undo()
        let undone = try XCTUnwrap(model.collections.first?.group(withID: innerGroup.id))
        XCTAssertNil(undone.variables)
        XCTAssertNil(undone.headers)
        XCTAssertNil(undone.auth)
    }

    // MARK: - 6. 请求级覆盖（超时 / 重定向）

    func testRequestOverridesPersistWithRequestAndApplyOnSend() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/overrides"
        model.draftTimeoutOverride = 2.5
        model.draftRedirectPolicyOverride = RedirectPolicyOverride.none
        model.saveDraft()
        let savedID = model.draftID

        let saved = try XCTUnwrap(model.draftRequest())
        XCTAssertEqual(saved.timeoutOverride, 2.5)
        XCTAssertEqual(saved.redirectPolicyOverride, RedirectPolicyOverride.none)
        XCTAssertEqual(saved.effectiveRedirectPolicy, HTTPRedirectPolicy.none)

        // 重开项目：覆盖字段随请求持久化
        let reopened = makeModel(root)
        reopened.selectOnly(savedID)
        XCTAssertEqual(reopened.draftTimeoutOverride, 2.5)
        XCTAssertEqual(reopened.draftRedirectPolicyOverride, RedirectPolicyOverride.none)

        HistoryStubURLProtocol.reset(okStub())
        await assertSendSucceeds(reopened)
        XCTAssertEqual(HistoryStubURLProtocol.requests.first?.timeoutInterval ?? 0, 2.5, accuracy: 0.0001, "请求级超时覆盖随发送生效")

        // 清空覆盖并保存：JSON 不写这两个键（旧 JSON 字节不变）
        reopened.draftTimeoutOverride = nil
        reopened.draftRedirectPolicyOverride = nil
        reopened.saveDraft()
        let text = try collectionFileText(root)
        XCTAssertFalse(text.contains("timeoutOverride"), text)
        XCTAssertFalse(text.contains("redirectPolicyOverride"), text)
    }

    func testRedirectPolicyOverrideNoneDoesNotFollowRedirect() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/redirect"
        model.draftRedirectPolicyOverride = RedirectPolicyOverride.none
        HistoryStubURLProtocol.reset(.init(
            statusCode: 302,
            headers: ["Location": "https://api.test/elsewhere", "Content-Type": "text/plain"],
            body: Data()
        ))
        await assertSendSucceeds(model)
        XCTAssertEqual(model.response?.statusCode, 302, "不跟随重定向：原样返回 3xx")
        XCTAssertEqual(HistoryStubURLProtocol.requests.count, 1, "不应再发跟随请求")
    }

    func testTimeoutOverrideDraftParsingHelpers() {
        XCTAssertNil(RequestEditorView.parseTimeoutText(""))
        XCTAssertNil(RequestEditorView.parseTimeoutText("   "))
        XCTAssertNil(RequestEditorView.parseTimeoutText("abc"))
        XCTAssertNil(RequestEditorView.parseTimeoutText("-1"))
        XCTAssertNil(RequestEditorView.parseTimeoutText("0"))
        XCTAssertNil(RequestEditorView.parseTimeoutText("inf"))
        XCTAssertNil(RequestEditorView.parseTimeoutText("nan"))
        XCTAssertEqual(RequestEditorView.parseTimeoutText("2.5"), 2.5)
        XCTAssertEqual(RequestEditorView.parseTimeoutText(" 12 "), 12)
        XCTAssertEqual(RequestEditorView.timeoutText(for: nil), "")
        XCTAssertEqual(RequestEditorView.timeoutText(for: 12), "12")
        XCTAssertEqual(RequestEditorView.timeoutText(for: 2.5), "2.5")
    }

    // MARK: - 7. 继承来源摘要（认证 tab 小字）

    func testInheritedAuthSummaryReportsCollectionOrGroupSource() throws {
        let collectionAuthRequest = APIRequest(name: "集合继承", url: "https://api.test/1")
        let groupAuthRequest = APIRequest(name: "分组继承", url: "https://api.test/2")
        let ownAuthRequest = APIRequest(name: "自带认证", url: "https://api.test/3", auth: .credentialRef("cred-own"))
        let group = CollectionGroup(
            name: "内层",
            items: [.request(groupAuthRequest), .request(ownAuthRequest)],
            auth: .credentialRef("cred-group")
        )
        let collection = CollectionGroup(
            name: "订单",
            items: [.request(collectionAuthRequest), .group(group)],
            auth: .credentialRef("cred-col")
        )
        let root = makeTemporaryDirectory()
        try writeCollections([collection], to: root)
        let model = makeModel(root)

        let fromCollection = try XCTUnwrap(model.inheritedAuthSummary(for: collectionAuthRequest.id))
        XCTAssertFalse(fromCollection.isGroup)
        XCTAssertEqual(fromCollection.sourceName, "订单")
        XCTAssertEqual(fromCollection.auth, .credentialRef("cred-col"))

        let fromGroup = try XCTUnwrap(model.inheritedAuthSummary(for: groupAuthRequest.id))
        XCTAssertTrue(fromGroup.isGroup)
        XCTAssertEqual(fromGroup.sourceName, "内层")
        XCTAssertEqual(fromGroup.auth, .credentialRef("cred-group"))

        // 请求自身有 auth → 不算继承
        XCTAssertNil(model.inheritedAuthSummary(for: ownAuthRequest.id))

        let plainRequest = APIRequest(name: "无继承", url: "https://api.test/4")
        let plainCollection = CollectionGroup(name: "空集合", items: [.request(plainRequest)])
        let root2 = makeTemporaryDirectory()
        try writeCollections([plainCollection], to: root2)
        let model2 = makeModel(root2)
        XCTAssertNil(model2.inheritedAuthSummary(for: plainRequest.id), "集合 / 分组都没配置认证时没有继承")
    }

    // MARK: - 8. 历史重放按请求 id 取继承；找不到就不传

    func testReplayHistoryEntryUsesInheritanceAndSkipsWhenRequestMissing() async throws {
        let root = makeTemporaryDirectory()
        let request = APIRequest(name: "重放", url: "https://api.test/replay")
        let collection = CollectionGroup(
            name: "集合",
            items: [.request(request)],
            headers: [KeyValueItem(key: "X-Col", value: "inherited")]
        )
        try writeCollections([collection], to: root)
        let model = makeModel(root)
        model.selectOnly(request.id)
        HistoryStubURLProtocol.reset(okStub())
        await assertSendSucceeds(model)
        let entry = try XCTUnwrap(model.historyEntries.first)

        // 历史重放：请求 id 还在集合树里 → 继承集合请求头
        HistoryStubURLProtocol.reset(okStub())
        XCTAssertTrue(model.replayHistoryEntry(id: entry.id))
        let firstReplayFinished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(firstReplayFinished)
        XCTAssertEqual(HistoryStubURLProtocol.requests.last?.value(forHTTPHeaderField: "X-Col"), "inherited")

        // 把请求从集合删掉后再重放：找不到所在集合 → 不传 inheritance（不崩、不带头）
        model.deleteRequests(ids: [request.id])
        HistoryStubURLProtocol.reset(okStub())
        XCTAssertTrue(model.replayHistoryEntry(id: entry.id))
        let secondReplayFinished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(secondReplayFinished)
        XCTAssertNil(HistoryStubURLProtocol.requests.last?.value(forHTTPHeaderField: "X-Col"), "请求不在树里时不套继承")
    }

    // MARK: - 9. Runner 接线（inheritances 映射传给 prepare）

    func testStartRunnerPassesInheritanceToPrepare() async throws {
        let root = makeTemporaryDirectory()
        let request = APIRequest(name: "批量继承", url: "{{baseUrl}}/ok")
        let group = CollectionGroup(
            name: "内层",
            items: [.request(request)],
            headers: [KeyValueItem(key: "X-Group", value: "group")]
        )
        let collection = CollectionGroup(
            name: "集合",
            items: [.group(group)],
            variables: [KeyValueItem(key: "baseUrl", value: "https://api.test")],
            headers: [KeyValueItem(key: "X-Col", value: "col")]
        )
        try writeCollections([collection], to: root)
        let model = AppModel()
        model.urlSessionConfiguration = RunnerStubURLProtocol.makeConfiguration()
        model.networkSettingsProvider = { NetworkSettings() }
        model.openOrCreateProject(at: root)
        model.selectRunnerCollection(collection.id)
        model.runnerSelectedRequestIDs = [request.id]
        RunnerStubURLProtocol.reset { _ in .init(status: 200, body: Data("ok".utf8)) }

        XCTAssertTrue(model.startRunner())
        let finished = await waitUntil { !model.isRunnerRunning && model.runnerReport != nil }
        XCTAssertTrue(finished, "批量运行应完成")
        let report = try XCTUnwrap(model.runnerReport)
        XCTAssertEqual(report.items.first?.status, .passed, report.items.first?.errorMessage ?? "nil")
        let sent = try XCTUnwrap(RunnerStubURLProtocol.requests.first)
        XCTAssertEqual(sent.url?.host, "api.test", "集合变量应解析到 URL")
        XCTAssertEqual(sent.url?.path, "/ok")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Col"), "col", "集合默认请求头应生效")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Group"), "group", "分组默认请求头应生效")
    }

    // MARK: - 10. SSE 接线（startSSE 也传 inheritance）

    func testStartSSEInheritsCollectionHeaderAndVariable() async throws {
        let server = try SSEAppTestServer(script: .text(["data: hello\n\n"]))
        server.start()
        addTeardownBlock { server.stop() }
        let root = makeTemporaryDirectory()
        let request = APIRequest(name: "SSE 继承", url: "{{baseUrl}}/events", requestMode: .sse)
        let collection = CollectionGroup(
            name: "集合",
            items: [.request(request)],
            variables: [KeyValueItem(key: "baseUrl", value: server.baseURL)],
            headers: [KeyValueItem(key: "X-Col", value: "sse-inherited")]
        )
        try writeCollections([collection], to: root)
        let model = AppModel()
        model.networkSettingsProvider = { NetworkSettings() }
        model.openOrCreateProject(at: root)
        model.selectOnly(request.id)

        model.send()
        let finished = await waitUntil { model.sseStream?.phase == .closed && !model.isSending }
        XCTAssertTrue(finished, "SSE 流应正常结束；当前：\(String(describing: model.sseStream?.phase))")
        let recorded = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(recorded.path, "/events", "集合变量应解析到 SSE URL")
        XCTAssertEqual(recorded.headers["x-col"], "sse-inherited", "集合默认请求头应随 SSE 请求发送")
    }

    // MARK: - 11. 草稿变量随切换请求载入

    func testDraftLoadsRequestVariablesWhenSwitchingRequests() throws {
        let root = makeTemporaryDirectory()
        let first = APIRequest(name: "A", url: "https://api.test/a", variables: [KeyValueItem(key: "a", value: "1")])
        let second = APIRequest(name: "B", url: "https://api.test/b", variables: [KeyValueItem(key: "b", value: "2")])
        let collection = CollectionGroup(name: "集合", items: [.request(first), .request(second)])
        try writeCollections([collection], to: root)
        let model = makeModel(root)

        model.selectOnly(first.id)
        XCTAssertEqual(model.draftVariables.map(\.key), ["a"])
        model.selectOnly(second.id)
        XCTAssertEqual(model.draftVariables.map(\.key), ["b"])
        model.selectOnly(first.id)
        XCTAssertEqual(model.draftVariables.map(\.value), ["1"])
    }
}
