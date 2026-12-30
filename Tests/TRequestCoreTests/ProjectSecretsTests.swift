import XCTest
@testable import TRequestCore

/// secret 变量（`KeyValueItem.isSecret`）：仓库文件里 value 写空串、真值只在 `.trequest/secrets.json`（0600）、
/// 载入时按条目 id 合并回来；导出 / 分享去掉 secret 值。
final class ProjectSecretsTests: XCTestCase {

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-secrets-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func makeProject() throws -> (root: URL, store: ProjectStore) {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        return (root, store)
    }

    private func text(of url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    private func mode(_ url: URL) -> Int? {
        SecureFilePermissions.permissions(of: url)
    }

    // MARK: - 环境 secret

    func testSaveEnvironmentStripsSecretValueFromRepositoryFile() throws {
        let (_, store) = try makeProject()
        let secret = KeyValueItem(key: "apiKey", value: "s3cr3t-value", isSecret: true)
        let env = APIEnvironment(name: "Staging", variables: [
            KeyValueItem(key: "baseUrl", value: "https://staging.example.com"),
            secret
        ])
        try store.save(environment: env)

        let fileURL = store.environmentFileURL(id: env.id)
        let raw = try text(of: fileURL)
        XCTAssertFalse(raw.contains("s3cr3t-value"), "环境文件（进 Git）绝不能出现 secret 明文")
        XCTAssertTrue(raw.contains("\"isSecret\" : true"), "secret 标记保留：\(raw)")
        XCTAssertTrue(raw.contains("\"key\" : \"apiKey\""))
        XCTAssertTrue(raw.contains("https://staging.example.com"), "普通变量照常写进仓库文件")

        let onDisk = try JSONCoding.decode(APIEnvironment.self, from: Data(raw.utf8))
        let secretOnDisk = try XCTUnwrap(onDisk.variables.first { $0.key == "apiKey" })
        XCTAssertEqual(secretOnDisk.value, "", "仓库文件里 secret 条目的 value 是空串")
        XCTAssertTrue(secretOnDisk.isSecret)
        XCTAssertEqual(secretOnDisk.id, secret.id, "条目 id 保留（用来对 secrets 文件）")
    }

    func testSecretsFileLivesUnderTrequestWith0600AndContainsValue() throws {
        let (root, store) = try makeProject()
        let secret = KeyValueItem(key: "apiKey", value: "s3cr3t-value", isSecret: true)
        let env = APIEnvironment(name: "E", variables: [secret])
        try store.save(environment: env)

        let secretsURL = store.secretsFileURL
        XCTAssertEqual(secretsURL.path, root.appendingPathComponent(".trequest/secrets.json").path, "在 .trequest/ 下（已 gitignore）")
        XCTAssertTrue(FileManager.default.fileExists(atPath: secretsURL.path))
        XCTAssertEqual(mode(secretsURL), 0o600, "secrets.json 必须 0600")
        XCTAssertEqual(mode(store.localDirectoryURL), 0o700)

        let raw = try text(of: secretsURL)
        XCTAssertTrue(raw.contains("s3cr3t-value"))
        let secrets = store.secretStore.load()
        XCTAssertEqual(secrets.schemaVersion, 1)
        XCTAssertEqual(secrets.secret(scope: env.id, itemID: secret.id), "s3cr3t-value")

        let entries = try FileManager.default.contentsOfDirectory(atPath: store.localDirectoryURL.path)
        XCTAssertFalse(entries.contains { $0.hasSuffix(".tmp") }, "不残留临时文件：\(entries)")
    }

    func testListEnvironmentsRestoresSecretValueById() throws {
        let (_, store) = try makeProject()
        let secret = KeyValueItem(key: "apiKey", value: "s3cr3t-value", isSecret: true)
        let env = APIEnvironment(name: "E", variables: [
            KeyValueItem(key: "baseUrl", value: "https://x"),
            secret
        ])
        try store.save(environment: env)

        var loading = store
        let loaded = loading.listEnvironments()
        XCTAssertEqual(loaded.count, 1)
        let restored = try XCTUnwrap(loaded.first)
        XCTAssertEqual(restored, env, "落盘 → 载入往返后 secret 真值按条目 id 合并回来")
        XCTAssertEqual(restored.variables.first { $0.key == "apiKey" }?.value, "s3cr3t-value")
        XCTAssertEqual(restored.variableContext["apiKey"], "s3cr3t-value", "运行期 {{apiKey}} 解析到真值")
        XCTAssertTrue(loading.warnings.isEmpty, "\(loading.warnings)")
    }

    func testSaveEnvironmentWithoutSecretsDoesNotCreateSecretsFile() throws {
        let (_, store) = try makeProject()
        let env = APIEnvironment(name: "E", variables: [KeyValueItem(key: "a", value: "1")])
        try store.save(environment: env)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.secretsFileURL.path), "没有 secret 就不建 secrets.json")
    }

    func testSecretWithEmptyValueIsNotWrittenToSecretsFile() throws {
        let (_, store) = try makeProject()
        let env = APIEnvironment(name: "E", variables: [KeyValueItem(key: "apiKey", value: "", isSecret: true)])
        try store.save(environment: env)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.secretsFileURL.path))
        XCTAssertEqual(store.secretStore.load().secrets.isEmpty, true)
    }

    func testUnmarkingSecretOrClearingValueRemovesStoredSecret() throws {
        let (_, store) = try makeProject()
        let item = KeyValueItem(key: "apiKey", value: "abc123", isSecret: true)
        var env = APIEnvironment(name: "E", variables: [item])
        try store.save(environment: env)
        XCTAssertEqual(store.secretStore.load().secret(scope: env.id, itemID: item.id), "abc123")

        // 改成普通变量：值写回仓库文件，secrets 里的条目清掉
        env.variables = [KeyValueItem(id: item.id, key: "apiKey", value: "visible-now", isSecret: false)]
        try store.save(environment: env)
        let raw = try text(of: store.environmentFileURL(id: env.id))
        XCTAssertTrue(raw.contains("visible-now"))
        XCTAssertFalse(raw.contains("isSecret"))
        XCTAssertFalse(store.secretStore.load().hasScope(env.id), "作用域里没有 secret 了 → 条目删掉")

        // 再标回 secret 但值清空 → 也不留条目
        env.variables = [KeyValueItem(id: item.id, key: "apiKey", value: "", isSecret: true)]
        try store.save(environment: env)
        XCTAssertFalse(store.secretStore.load().hasScope(env.id))
        var loading = store
        XCTAssertEqual(loading.listEnvironments().first?.variables.first?.value, "")
    }

    func testDeletingEnvironmentRemovesSecretsScope() throws {
        let (_, store) = try makeProject()
        let secret = KeyValueItem(key: "apiKey", value: "s3cr3t-value", isSecret: true)
        let env = APIEnvironment(name: "E", variables: [secret])
        try store.save(environment: env)
        XCTAssertEqual(store.secretStore.load().secret(scope: env.id, itemID: secret.id), "s3cr3t-value")

        try store.delete(environmentID: env.id)
        XCTAssertFalse(store.secretStore.load().hasScope(env.id), "删环境同时清掉它的 secret 作用域")
    }

    func testTwoEnvironmentsHaveIndependentSecretScopes() throws {
        let (_, store) = try makeProject()
        let secretA = KeyValueItem(key: "apiKey", value: "aaa-secret", isSecret: true)
        let secretB = KeyValueItem(key: "apiKey", value: "bbb-secret", isSecret: true)
        let envA = APIEnvironment(name: "A", variables: [secretA])
        let envB = APIEnvironment(name: "B", variables: [secretB])
        try store.save(environment: envA)
        try store.save(environment: envB)

        var loading = store
        let loaded = loading.listEnvironments()
        XCTAssertEqual(loaded.first { $0.id == envA.id }?.variables.first?.value, "aaa-secret")
        XCTAssertEqual(loaded.first { $0.id == envB.id }?.variables.first?.value, "bbb-secret")

        try store.delete(environmentID: envA.id)
        let secrets = store.secretStore.load()
        XCTAssertFalse(secrets.hasScope(envA.id))
        XCTAssertEqual(secrets.secret(scope: envB.id, itemID: secretB.id), "bbb-secret", "删 A 不影响 B")
    }

    func testSecretsSurviveKeyRenameBecauseKeyedByItemID() throws {
        let (_, store) = try makeProject()
        let itemID = UUID()
        let env = APIEnvironment(name: "E", variables: [KeyValueItem(id: itemID, key: "token", value: "abc123", isSecret: true)])
        try store.save(environment: env)
        var renamed = env
        renamed.variables = [KeyValueItem(id: itemID, key: "authToken", value: "abc123", isSecret: true)]
        try store.save(environment: renamed)

        XCTAssertFalse(try text(of: store.environmentFileURL(id: env.id)).contains("abc123"))
        var loading = store
        let loaded = try XCTUnwrap(loading.listEnvironments().first)
        XCTAssertEqual(loaded.variables.first?.key, "authToken")
        XCTAssertEqual(loaded.variables.first?.value, "abc123", "按变量条目 id 存：改 key 名不丢 secret")
    }

    func testLegacyPlaintextSecretIsKeptOnLoadAndMovedToSecretsOnNextSave() throws {
        let (_, store) = try makeProject()
        let secret = KeyValueItem(key: "apiKey", value: "legacy-plain", isSecret: true)
        let env = APIEnvironment(name: "旧环境", variables: [secret])
        // 模拟旧文件：直接写仓库文件，不带 secrets.json（可能以前手写过明文）
        let fileURL = store.environmentFileURL(id: env.id)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONCoding.encode(env).write(to: fileURL)

        var loading = store
        let loaded = try XCTUnwrap(loading.listEnvironments().first)
        XCTAssertEqual(loaded.variables.first?.value, "legacy-plain", "secrets 里没有记录时保留文件里的值（不丢）")

        try store.save(environment: loaded)
        let raw = try text(of: fileURL)
        XCTAssertFalse(raw.contains("legacy-plain"), "再保存一次就把明文挪进 secrets.json")
        XCTAssertEqual(store.secretStore.load().secret(scope: env.id, itemID: secret.id), "legacy-plain")
    }

    // MARK: - 集合 / 分组 / 请求级 secret

    func testCollectionSecretsAcrossCollectionGroupAndRequestVariables() throws {
        let (root, store) = try makeProject()
        let colSecret = KeyValueItem(key: "colSecret", value: "col-secret-value", isSecret: true)
        let groupSecret = KeyValueItem(key: "groupSecret", value: "group-secret-value", isSecret: true)
        let requestSecret = KeyValueItem(key: "reqSecret", value: "req-secret-value", isSecret: true)
        let request = APIRequest(
            name: "R",
            url: "https://api.test/x",
            headers: [KeyValueItem(key: "X-Plain", value: "plain-visible")],
            variables: [KeyValueItem(key: "plainReqVar", value: "req-visible"), requestSecret]
        )
        let group = CollectionGroup(name: "G", items: [.request(request)], variables: [KeyValueItem(key: "plainGroup", value: "gv"), groupSecret])
        let collection = CollectionGroup(
            name: "C",
            items: [.group(group)],
            variables: [KeyValueItem(key: "base", value: "https://api.test"), colSecret],
            headers: [KeyValueItem(key: "X-Col", value: "c")]
        )
        try store.save(collection: collection)

        let raw = try text(of: store.collectionFileURL(id: collection.id))
        for secretValue in ["col-secret-value", "group-secret-value", "req-secret-value"] {
            XCTAssertFalse(raw.contains(secretValue), "集合文件（进 Git）不能出现 secret 明文：\(secretValue)")
        }
        XCTAssertTrue(raw.contains("plain-visible"))
        XCTAssertTrue(raw.contains("req-visible"))
        XCTAssertTrue(raw.contains("https://api.test"))

        let secrets = store.secretStore.load()
        XCTAssertEqual(secrets.secret(scope: collection.id, itemID: colSecret.id), "col-secret-value")
        XCTAssertEqual(secrets.secret(scope: collection.id, itemID: groupSecret.id), "group-secret-value")
        XCTAssertEqual(secrets.secret(scope: collection.id, itemID: requestSecret.id), "req-secret-value")
        XCTAssertEqual(mode(store.secretsFileURL), 0o600)

        var loading = store
        let loaded = try XCTUnwrap(loading.listCollections().first)
        XCTAssertEqual(loaded, collection, "集合树落盘 → 载入往返后所有层级的 secret 真值都合并回来")
        XCTAssertEqual(loaded.variables?.first { $0.key == "colSecret" }?.value, "col-secret-value")
        XCTAssertEqual(loaded.items.first?.group?.variables?.first { $0.key == "groupSecret" }?.value, "group-secret-value")
        XCTAssertEqual(
            loaded.items.first?.group?.items.first?.request?.variables?.first { $0.key == "reqSecret" }?.value,
            "req-secret-value"
        )
    }

    func testDeletingCollectionRemovesSecretsScope() throws {
        let (_, store) = try makeProject()
        let secret = KeyValueItem(key: "s", value: "collection-secret", isSecret: true)
        let collection = CollectionGroup(name: "C", variables: [secret])
        try store.save(collection: collection)
        XCTAssertTrue(store.secretStore.load().hasScope(collection.id))
        try store.delete(collectionID: collection.id)
        XCTAssertFalse(store.secretStore.load().hasScope(collection.id))
    }

    // MARK: - 容错

    func testSecretsFileTolerantToCorruptAndBadTypes() throws {
        let (_, store) = try makeProject()
        let secret = KeyValueItem(key: "apiKey", value: "s3cr3t-value", isSecret: true)
        let env = APIEnvironment(name: "E", variables: [secret])
        try store.save(environment: env)

        // 坏 JSON / 坏类型 → secrets 当空表，环境照常载入（secret 值落回空串），不崩
        try Data("这不是 JSON".utf8).write(to: store.secretsFileURL)
        XCTAssertTrue(store.secretStore.load().secrets.isEmpty)
        var loading = store
        let loaded = try XCTUnwrap(loading.listEnvironments().first)
        XCTAssertEqual(loaded.variables.first?.key, "apiKey")
        XCTAssertEqual(loaded.variables.first?.value, "")

        try Data(#"{"schemaVersion":"oops","secrets":{"a":5}}"#.utf8).write(to: store.secretsFileURL)
        let badTypes = store.secretStore.load()
        XCTAssertTrue(badTypes.secrets.isEmpty)
        XCTAssertEqual(badTypes.schemaVersion, 1, "坏 schemaVersion 回退当前版本")

        // 缺字段也算空表
        try Data("{}".utf8).write(to: store.secretsFileURL)
        XCTAssertTrue(store.secretStore.load().secrets.isEmpty)
        // 结构对但 schemaVersion 是未来的数字：按原值读，不崩
        try Data(#"{"schemaVersion":9,"secrets":{}}"#.utf8).write(to: store.secretsFileURL)
        XCTAssertEqual(store.secretStore.load().schemaVersion, 9)
    }

    // MARK: - stripping / filling / 导出

    func testStrippingSecretsReturnsMapAndDoesNotMutateOriginal() {
        let secret = KeyValueItem(key: "apiKey", value: "s3cr3t", isSecret: true)
        let env = APIEnvironment(name: "E", variables: [KeyValueItem(key: "plain", value: "p"), secret])
        let (stripped, secrets) = env.strippingSecrets()
        XCTAssertEqual(env.variables.first { $0.key == "apiKey" }?.value, "s3cr3t", "原对象不变")
        XCTAssertEqual(stripped.variables.first { $0.key == "apiKey" }?.value, "")
        XCTAssertEqual(stripped.variables.first { $0.key == "plain" }?.value, "p")
        XCTAssertEqual(secrets, [secret.id.uuidString: "s3cr3t"])
        XCTAssertEqual(stripped.fillingSecrets(secrets), env, "filling 还原")
    }

    func testExportedEnvironmentJSONNeverContainsSecretValue() throws {
        let secret = KeyValueItem(key: "apiKey", value: "export-secret", isSecret: true)
        let env = APIEnvironment(name: "E", variables: [secret])
        let (stripped, _) = env.strippingSecrets()
        let exported = String(decoding: try JSONCoding.encode(stripped), as: UTF8.self)
        XCTAssertFalse(exported.contains("export-secret"), "导出 / 分享用的 JSON 不含 secret 明文")
        XCTAssertTrue(exported.contains("isSecret"))
        XCTAssertTrue(exported.contains("apiKey"))
    }

    func testRequestStrippingAndFillingSecrets() {
        let secret = KeyValueItem(key: "token", value: "top-secret", isSecret: true)
        let request = APIRequest(name: "R", url: "https://a", variables: [KeyValueItem(key: "host", value: "a"), secret])
        let (stripped, secrets) = request.strippingSecrets()
        XCTAssertEqual(secrets, [secret.id.uuidString: "top-secret"])
        XCTAssertEqual(stripped.variables?.first { $0.key == "token" }?.value, "")
        XCTAssertEqual(stripped.variables?.first { $0.key == "host" }?.value, "a")
        XCTAssertEqual(request.variables?.first { $0.key == "token" }?.value, "top-secret", "原请求不变")
        XCTAssertEqual(stripped.fillingSecrets(secrets), request)
    }

    func testSecretsPathIsGitignored() throws {
        let (root, store) = try makeProject()
        XCTAssertTrue(ProjectTemplates.gitignoreRules.contains(".trequest/"))
        let gitignore = try text(of: root.appendingPathComponent(".gitignore"))
        XCTAssertTrue(gitignore.contains(".trequest/"))
        let relativeSecrets = store.secretsFileURL.path.replacingOccurrences(of: root.path + "/", with: "")
        XCTAssertEqual(relativeSecrets, ".trequest/secrets.json")
    }
}
