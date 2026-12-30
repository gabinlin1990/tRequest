import XCTest
import TRequestCore
@testable import TRequestApp

/// AppModel 的凭证行为：用户级 vault 读写（临时目录 + 内存主密钥，不碰真实 Keychain / 真实仓库）、
/// 项目 `credentials/refs.json` 同步（只有元数据、无明文）、认证注入接到 `RequestPreparer`、删除凭证后的悬空引用提示。
@MainActor
final class CredentialAppModelTests: XCTestCase {

    private static let testKey = Data((0..<32).map { UInt8($0) })

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-app-cred-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func makeModel(openProject: Bool = true) -> (model: AppModel, projectRoot: URL, vaultDirectory: URL) {
        let projectRoot = makeTemporaryDirectory()
        let vaultDirectory = makeTemporaryDirectory()
        let model = AppModel()
        model.configureCredentialVault(
            directory: vaultDirectory,
            masterKeyProvider: InMemoryMasterKeyProvider(key: Self.testKey)
        )
        if openProject {
            model.openOrCreateProject(at: projectRoot)
        }
        return (model, projectRoot, vaultDirectory)
    }

    private func refsFile(_ root: URL) -> URL {
        root.appendingPathComponent("credentials/refs.json")
    }

    private func vaultFile(_ dir: URL) -> URL {
        dir.appendingPathComponent("credentials.json")
    }

    private func bearer(
        id: String = "cred-bearer",
        name: String = "Bearer 令牌",
        token: String = "tok-secret-123"
    ) -> StoredCredential {
        StoredCredential(
            id: id,
            name: name,
            kind: .bearer,
            secret: .bearer(token: token),
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    private func basic(
        id: String = "cred-basic",
        name: String = "Basic 账号",
        username: String = "alice",
        password: String = "pw-明文-123"
    ) -> StoredCredential {
        StoredCredential(
            id: id,
            name: name,
            kind: .basic,
            secret: .basic(username: username, password: password),
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    // MARK: - 保存 / 读回

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    func testSaveCredentialWritesVaultAndProjectRefsWithoutSecrets() throws {
        let (model, root, vaultDir) = makeModel()
        XCTAssertTrue(model.saveCredential(bearer()))
        XCTAssertTrue(FileManager.default.fileExists(atPath: vaultFile(vaultDir).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: refsFile(root).path))

        // 项目 refs.json：只有元数据，绝不含明文。
        let refsText = try String(contentsOf: refsFile(root), encoding: .utf8)
        XCTAssertFalse(refsText.contains("tok-secret-123"))
        XCTAssertTrue(refsText.contains("cred-bearer"))
        XCTAssertTrue(refsText.contains("Bearer 令牌"))
        let refsFileDecoded = try JSONCoding.decode(CredentialRefsFile.self, from: Data(contentsOf: refsFile(root)))
        XCTAssertEqual(refsFileDecoded.refs.map(\.id), ["cred-bearer"])
        XCTAssertEqual(refsFileDecoded.refs.first?.kind, .bearer)
        XCTAssertEqual(refsFileDecoded.refs.first?.name, "Bearer 令牌")

        // vault 文件：密文，无明文。
        let vaultText = try String(contentsOf: vaultFile(vaultDir), encoding: .utf8)
        XCTAssertFalse(vaultText.contains("tok-secret-123"))
        XCTAssertTrue(vaultText.contains("\"ciphertext\""))

        // 发布状态。
        XCTAssertEqual(model.credentialRefs.map(\.id), ["cred-bearer"])
        XCTAssertEqual(model.credentialSummaries.map(\.id), ["cred-bearer"])
        XCTAssertEqual(model.credentialSummaries.first?.kind, .bearer)
        XCTAssertTrue(model.hasCredential(id: "cred-bearer"))
        XCTAssertEqual(model.credentialForEditing(id: "cred-bearer")?.secret, .bearer(token: "tok-secret-123"))
        XCTAssertEqual(model.message, "已保存凭证「Bearer 令牌」")
    }

    func testSaveCredentialRoundTripsAcrossReopen() throws {
        let (model, root, vaultDir) = makeModel()
        let credential = basic()
        XCTAssertTrue(model.saveCredential(credential))

        let reopened = AppModel()
        reopened.configureCredentialVault(
            directory: vaultDir,
            masterKeyProvider: InMemoryMasterKeyProvider(key: Self.testKey)
        )
        reopened.openOrCreateProject(at: root)

        XCTAssertEqual(reopened.credentialRefs.map(\.id), ["cred-basic"])
        XCTAssertEqual(reopened.credentialSummaries.map(\.id), ["cred-basic"])
        XCTAssertEqual(reopened.credentialForEditing(id: "cred-basic"), credential)
        XCTAssertEqual(reopened.credentialWarnings, [])
    }

    func testSaveCredentialUpdatesRefMetadataOnRenameKeepingSingleRef() throws {
        let (model, root, _) = makeModel()
        XCTAssertTrue(model.saveCredential(bearer(name: "旧名字", token: "t1")))
        XCTAssertTrue(model.saveCredential(bearer(name: "新名字", token: "t2")))

        XCTAssertEqual(model.credentialRefs.count, 1)
        XCTAssertEqual(model.credentialRefs.first?.name, "新名字")
        XCTAssertEqual(model.credentialSummaries.count, 1)
        let refs = try JSONCoding.decode(CredentialRefsFile.self, from: Data(contentsOf: refsFile(root)))
        XCTAssertEqual(refs.refs.map(\.name), ["新名字"])
        XCTAssertEqual(model.credentialForEditing(id: "cred-bearer")?.secret, .bearer(token: "t2"))
    }

    func testSaveCredentialWithoutProjectWritesOnlyVault() throws {
        let (model, projectRoot, vaultDir) = makeModel(openProject: false)
        XCTAssertNil(model.projectURL)
        XCTAssertTrue(model.saveCredential(bearer()))

        XCTAssertTrue(FileManager.default.fileExists(atPath: vaultFile(vaultDir).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: refsFile(projectRoot).path), "没打开项目就不写 refs.json")
        XCTAssertEqual(model.credentialSummaries.map(\.id), ["cred-bearer"])
        XCTAssertEqual(model.credentialRefs, [])
        XCTAssertEqual(model.message, "已保存凭证「Bearer 令牌」")
    }

    func testSaveInvalidCredentialFailsWithReadableMessage() {
        let (model, root, _) = makeModel()
        let oauth = StoredCredential(id: "cred-oauth", name: "OAuth", kind: .oauth2, secret: .bearer(token: "t"))
        XCTAssertFalse(model.saveCredential(oauth))
        XCTAssertTrue(model.message?.contains("保存凭证失败") == true)
        XCTAssertTrue(model.message?.contains("对不上") == true)
        XCTAssertEqual(model.credentialSummaries, [])
        XCTAssertEqual(model.credentialRefs, [])
        let refsText = (try? String(contentsOf: refsFile(root), encoding: .utf8)) ?? ""
        XCTAssertFalse(refsText.contains("cred-oauth"))
    }

    func testRefsFileStaysCleanAfterRotation() throws {
        let (model, root, vaultDir) = makeModel()
        XCTAssertTrue(model.saveCredential(bearer(name: "第一版", token: "first-secret-token")))
        XCTAssertTrue(model.saveCredential(bearer(name: "第二版", token: "second-secret-token")))

        let refsText = try String(contentsOf: refsFile(root), encoding: .utf8)
        let vaultText = try String(contentsOf: vaultFile(vaultDir), encoding: .utf8)
        for text in [refsText, vaultText] {
            XCTAssertFalse(text.contains("first-secret-token"))
            XCTAssertFalse(text.contains("second-secret-token"))
        }
        XCTAssertTrue(refsText.contains("第二版"))
        XCTAssertEqual(model.credentialForEditing(id: "cred-bearer")?.secret, .bearer(token: "second-secret-token"))
    }

    // MARK: - 发送准备（认证注入 + 占位符）

    func testPreparedDraftInjectsBearerAuthAndResolvesPlaceholder() throws {
        let (model, _, _) = makeModel()
        XCTAssertTrue(model.saveCredential(bearer(token: "tok-abc")))
        model.draftURL = "https://api.test/me"
        model.draftHeaders = [KeyValueItem(key: "X-Copy", value: "{{cred:cred-bearer}}")]
        model.draftAuth = .credentialRef("cred-bearer")

        let preparation = try model.preparedDraft()
        XCTAssertEqual(preparation.headerValue(for: "Authorization"), "Bearer tok-abc")
        XCTAssertEqual(preparation.headerValue(for: "X-Copy"), "tok-abc")
        XCTAssertTrue(preparation.unresolved.isEmpty)
        model.refreshVariableHintNow()
        XCTAssertNil(model.draftVariableHint)
    }

    func testPreparedDraftInjectsAPIKeyQueryParameter() throws {
        let (model, _, _) = makeModel()
        let credential = StoredCredential(
            id: "cred-query",
            name: "Query Key",
            kind: .apiKey,
            secret: .apiKey(key: "secret-key"),
            queryParamName: "api_key"
        )
        XCTAssertTrue(model.saveCredential(credential))
        model.draftURL = "https://api.test/search?q=1"
        model.draftAuth = .credentialRef("cred-query")

        let preparation = try model.preparedDraft()
        let components = try XCTUnwrap(URLComponents(url: preparation.url, resolvingAgainstBaseURL: false))
        let names = (components.queryItems ?? []).map(\.name)
        XCTAssertEqual(names, ["q", "api_key"])
        XCTAssertEqual(components.queryItems?.last?.value, "secret-key")
        XCTAssertNil(preparation.headerValue(for: "Authorization"))
    }

    func testExplicitAuthorizationHeaderWinsThroughAppModel() throws {
        let (model, _, _) = makeModel()
        XCTAssertTrue(model.saveCredential(bearer(token: "from-vault")))
        model.draftURL = "https://api.test/me"
        model.draftHeaders = [KeyValueItem(key: "Authorization", value: "Bearer manual")]
        model.draftAuth = .credentialRef("cred-bearer")

        let preparation = try model.preparedDraft()
        XCTAssertEqual(preparation.headerValue(for: "Authorization"), "Bearer manual")
        XCTAssertEqual(preparation.notes.count, 1)
        XCTAssertTrue(preparation.notes[0].contains("手写优先"))
    }

    func testPreparedDraftWithMissingCredentialStillPreparesAndReportsUnresolved() throws {
        let (model, _, _) = makeModel()
        model.draftURL = "https://api.test/me"
        model.draftAuth = .credentialRef("cred-missing")

        let preparation = try model.preparedDraft()
        XCTAssertEqual(preparation.unresolvedCredentials, ["cred-missing"])
        XCTAssertNil(preparation.headerValue(for: "Authorization"))
        XCTAssertEqual(preparation.url.absoluteString, "https://api.test/me")
        model.refreshVariableHintNow()
        XCTAssertEqual(model.draftVariableHint, "未解析凭证：cred-missing")
    }

    func testDraftVariableHintTracksDeletedCredential() {
        let (model, _, _) = makeModel()
        model.draftURL = "https://api.test/me"
        model.draftAuth = .credentialRef("cred-later")
        model.refreshVariableHintNow()
        XCTAssertEqual(model.draftVariableHint, "未解析凭证：cred-later")

        XCTAssertTrue(model.saveCredential(bearer(id: "cred-later", token: "t")))
        model.refreshVariableHintNow()
        XCTAssertNil(model.draftVariableHint)

        XCTAssertTrue(model.deleteCredential(id: "cred-later"))
        model.refreshVariableHintNow()
        XCTAssertEqual(model.draftVariableHint, "未解析凭证：cred-later")
    }

    // MARK: - 提示用存在性表，不触发 vault 解密（Q2 / N3）

    func testDraftVariableHintRefreshNeverDecryptsVault() throws {
        let projectRoot = makeTemporaryDirectory()
        let vaultDirectory = makeTemporaryDirectory()
        let provider = InMemoryMasterKeyProvider(key: Self.testKey)
        let model = AppModel()
        model.configureCredentialVault(directory: vaultDirectory, masterKeyProvider: provider)
        model.openOrCreateProject(at: projectRoot)
        XCTAssertTrue(model.saveCredential(bearer(id: "cred-hint", token: "tok-secret-123")))
        model.newRequest()
        model.draftURL = "https://api.test/me"
        // 同一凭证三种引用都出现：占位符 ×2 + 认证注入
        model.draftHeaders = [
            KeyValueItem(key: "X-Copy", value: "{{cred:cred-hint}}"),
            KeyValueItem(key: "Authorization", value: "Bearer {{cred:cred-hint}}")
        ]
        model.draftAuth = .credentialRef("cred-hint")

        let decryptionsBefore = provider.callCount
        model.refreshVariableHintNow()
        XCTAssertNil(model.draftVariableHint, "凭证存在 → 没有未解析提示")
        XCTAssertEqual(provider.callCount, decryptionsBefore, "变量提示只看存在性，不该动主密钥 / 不解密")

        // 删掉凭证后再算：提示改成「未解析凭证」，同样不解密
        XCTAssertTrue(model.deleteCredential(id: "cred-hint"))
        let decryptionsAfterDelete = provider.callCount
        model.refreshVariableHintNow()
        XCTAssertEqual(model.draftVariableHint, "未解析凭证：cred-hint")
        XCTAssertEqual(provider.callCount, decryptionsAfterDelete, "缺失凭证的提示也不解密")
    }

    // MARK: - 删除凭证

    func testDeleteCredentialRemovesVaultAndRefsAndKeepsRequestReference() throws {
        let (model, root, vaultDir) = makeModel()
        let credential = basic()
        XCTAssertTrue(model.saveCredential(credential))

        model.newRequest()
        XCTAssertTrue(model.draftIsPersisted)
        model.draftAuth = .credentialRef(credential.id)
        model.saveDraft()

        XCTAssertTrue(model.deleteCredential(id: credential.id))
        XCTAssertEqual(model.credentialRefs, [])
        XCTAssertEqual(model.credentialSummaries, [])
        XCTAssertFalse(model.hasCredential(id: credential.id))
        XCTAssertNil(model.credentialForEditing(id: credential.id))
        let refsText = try String(contentsOf: refsFile(root), encoding: .utf8)
        XCTAssertFalse(refsText.contains(credential.id))
        let vaultText = try String(contentsOf: vaultFile(vaultDir), encoding: .utf8)
        XCTAssertFalse(vaultText.contains(credential.id), "vault 里密文也删掉了")

        // 请求里的引用保留原 id，提示「未解析凭证」；可改选别的。
        XCTAssertEqual(model.draftAuth, .credentialRef(credential.id))
        XCTAssertEqual(try model.preparedDraft().unresolvedCredentials, [credential.id])
        model.refreshVariableHintNow()
        XCTAssertEqual(model.draftVariableHint, "未解析凭证：cred-basic")
        model.draftAuth = .none
        model.refreshVariableHintNow()
        XCTAssertNil(model.draftVariableHint)

        // 删掉的凭证不会因为项目还开着又冒出来。
        let reopened = AppModel()
        reopened.configureCredentialVault(
            directory: vaultDir,
            masterKeyProvider: InMemoryMasterKeyProvider(key: Self.testKey)
        )
        reopened.openOrCreateProject(at: root)
        XCTAssertEqual(reopened.credentialSummaries, [])
        XCTAssertEqual(reopened.credentialRefs, [])
    }

    func testDeleteUnknownCredentialStillCleansStaleProjectRef() throws {
        let (model, _, _) = makeModel()
        XCTAssertTrue(model.saveCredential(bearer()))
        // 模拟另一台机器上凭证仓库里没有这条（只剩项目里的 ref）。
        let freshVault = makeTemporaryDirectory()
        model.configureCredentialVault(
            directory: freshVault,
            masterKeyProvider: InMemoryMasterKeyProvider(key: Self.testKey)
        )
        XCTAssertEqual(model.credentialSummaries, [])
        XCTAssertEqual(model.credentialRefs.map(\.id), ["cred-bearer"], "项目里的 ref 还在")
        XCTAssertFalse(model.hasCredential(id: "cred-bearer"))

        XCTAssertTrue(model.deleteCredential(id: "cred-bearer"))
        XCTAssertEqual(model.credentialRefs, [])
    }
}
