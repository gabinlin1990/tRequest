import XCTest
@testable import TRequestCore

/// 凭证仓库（AES-256-GCM 密文 + 注入的主密钥）单测：全程临时目录 + `InMemoryMasterKeyProvider`，
/// 不碰真实 Keychain、不碰真实 `~/Library/Application Support/tRequest/vault`。
final class CredentialVaultTests: XCTestCase {

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-vault-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func makeVault(
        directory: URL? = nil,
        provider: InMemoryMasterKeyProvider? = nil
    ) -> (vault: CredentialVault, provider: InMemoryMasterKeyProvider, directory: URL) {
        let dir = directory ?? makeTemporaryDirectory()
        let provider = provider ?? InMemoryMasterKeyProvider()
        return (CredentialVault(directoryURL: dir, keyProvider: provider), provider, dir)
    }

    private func readFile(_ vault: CredentialVault) throws -> CredentialVaultFile {
        try JSONCoding.decode(CredentialVaultFile.self, from: Data(contentsOf: vault.fileURL))
    }

    private func writeFile(_ file: CredentialVaultFile, to vault: CredentialVault) throws {
        try JSONCoding.encode(file).write(to: vault.fileURL, options: .atomic)
    }

    private func basic(id: String = "cred-basic", name: String = "Basic 账号") -> StoredCredential {
        StoredCredential(
            id: id,
            name: name,
            kind: .basic,
            secret: .basic(username: "alice", password: "pa55word-明文"),
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    private func bearer(id: String = "cred-bearer", token: String = "tok-明文-12345") -> StoredCredential {
        StoredCredential(
            id: id,
            name: "Bearer 令牌",
            kind: .bearer,
            secret: .bearer(token: token),
            updatedAt: Date(timeIntervalSince1970: 1_800_000_100)
        )
    }

    private func apiKey(
        id: String = "cred-apikey",
        key: String = "key-明文-67890",
        headerName: String? = "X-API-Key",
        queryParamName: String? = nil
    ) -> StoredCredential {
        StoredCredential(
            id: id,
            name: "API Key",
            kind: .apiKey,
            secret: .apiKey(key: key),
            headerName: headerName,
            queryParamName: queryParamName,
            updatedAt: Date(timeIntervalSince1970: 1_800_000_200)
        )
    }

    // MARK: - 加解密往返

    func testSaveAndLoadRoundtripAllKinds() throws {
        let (vault, provider, dir) = makeVault()
        let basicCredential = basic()
        let headerKey = apiKey(id: "cred-header", headerName: "X-Custom-Key")
        let queryKey = apiKey(id: "cred-query", headerName: nil, queryParamName: "api_key")
        let bearerCredential = bearer()

        try vault.save(basicCredential)
        try vault.save(bearerCredential)
        try vault.save(headerKey)
        try vault.save(queryKey)

        // 新开一个 vault 实例（重新读盘）验证持久化。
        let reopened = CredentialVault(directoryURL: dir, keyProvider: InMemoryMasterKeyProvider(key: provider.currentKey))
        XCTAssertEqual(try reopened.loadCredential(id: "cred-basic"), basicCredential)
        XCTAssertEqual(try reopened.loadCredential(id: "cred-bearer"), bearerCredential)
        XCTAssertEqual(try reopened.loadCredential(id: "cred-header"), headerKey)
        XCTAssertEqual(try reopened.loadCredential(id: "cred-query"), queryKey)
        XCTAssertNil(try reopened.loadCredential(id: "cred-不存在"))

        let summaries = reopened.snapshot()
        XCTAssertEqual(summaries.warnings, [])
        XCTAssertEqual(summaries.credentials.map(\.id), ["cred-basic", "cred-bearer", "cred-header", "cred-query"])
        XCTAssertEqual(summaries.credentials.first?.name, "Basic 账号")
        XCTAssertEqual(summaries.credentials.first?.kind, .basic)
        XCTAssertEqual(summaries.credentials.first?.updatedAt, basicCredential.updatedAt)
        XCTAssertEqual(summaries.credentials.last?.queryParamName, "api_key")
    }

    func testVaultFileContainsNoPlaintextSecret() throws {
        let (vault, _, _) = makeVault()
        try vault.save(basic())
        try vault.save(bearer())
        try vault.save(apiKey())

        let text = try String(contentsOf: vault.fileURL, encoding: .utf8)
        XCTAssertFalse(text.contains("pa55word-明文"))
        XCTAssertFalse(text.contains("alice"))
        XCTAssertFalse(text.contains("tok-明文-12345"))
        XCTAssertFalse(text.contains("key-明文-67890"))
        // 元数据是明文（给列表用）：id / 名字 / 类型 / 注入位置。
        XCTAssertTrue(text.contains("cred-basic"))
        XCTAssertTrue(text.contains("Basic 账号"))
        XCTAssertTrue(text.contains("X-API-Key"))
        // 密文字段都在。
        XCTAssertTrue(text.contains("\"nonce\""))
        XCTAssertTrue(text.contains("\"ciphertext\""))
        XCTAssertTrue(text.contains("\"tag\""))
    }

    func testNonceIsRandomPerEncryption() throws {
        let (vault, _, _) = makeVault()
        try vault.save(bearer(id: "cred-1", token: "same-token"))
        let first = try XCTUnwrap(readFile(vault).credentials.first)

        try vault.save(bearer(id: "cred-1", token: "same-token"))
        let second = try XCTUnwrap(readFile(vault).credentials.first)

        XCTAssertNotEqual(first.nonce, second.nonce, "每次加密都要用新的随机 nonce")
        XCTAssertNotEqual(first.ciphertext, second.ciphertext, "nonce 不同，密文也不同")
        XCTAssertEqual(try readFile(vault).credentials.count, 1, "同 id 是更新不是新增")
    }

    func testFileEntryHasBase64NonceAndTagOfExpectedLength() throws {
        let (vault, _, _) = makeVault()
        try vault.save(bearer())
        let entry = try XCTUnwrap(readFile(vault).credentials.first)

        let nonce = try XCTUnwrap(Data(base64Encoded: entry.nonce))
        let tag = try XCTUnwrap(Data(base64Encoded: entry.tag))
        let ciphertext = try XCTUnwrap(Data(base64Encoded: entry.ciphertext))
        XCTAssertEqual(nonce.count, 12)
        XCTAssertEqual(tag.count, 16)
        XCTAssertFalse(ciphertext.isEmpty)
        XCTAssertEqual(entry.kind, "bearer")
        XCTAssertTrue(entry.isStructurallyComplete)
    }

    func testEncryptedPayloadIsNotThePlainSecretBytes() throws {
        let (vault, _, _) = makeVault()
        try vault.save(bearer(token: "tok-plain-visible"))
        let entry = try XCTUnwrap(readFile(vault).credentials.first)
        let ciphertext = try XCTUnwrap(Data(base64Encoded: entry.ciphertext))
        XCTAssertNil(ciphertext.range(of: Data("tok-plain-visible".utf8)))
    }

    // MARK: - 错密钥 / 篡改

    func testWrongMasterKeyFailsDecryptionButMetadataStillListed() throws {
        let dir = makeTemporaryDirectory()
        let rightProvider = InMemoryMasterKeyProvider()
        let vault = CredentialVault(directoryURL: dir, keyProvider: rightProvider)
        try vault.save(bearer())

        let wrongVault = CredentialVault(directoryURL: dir, keyProvider: InMemoryMasterKeyProvider())
        XCTAssertEqual(wrongVault.snapshot().credentials.map(\.id), ["cred-bearer"], "列表只读元数据，不需要主密钥")
        XCTAssertNil(wrongVault.credential(id: "cred-bearer"), "解不开时按缺失处理")
        XCTAssertEqual(wrongVault.allCredentials(), [])
        XCTAssertThrowsError(try wrongVault.loadCredential(id: "cred-bearer")) { error in
            guard case CredentialVaultError.decryptionFailed(let id) = error else {
                return XCTFail("应是 decryptionFailed，实际 \(error)")
            }
            XCTAssertEqual(id, "cred-bearer")
            let text = error.localizedDescription
            XCTAssertTrue(text.contains("无法解密凭证 cred-bearer"))
            XCTAssertFalse(text.contains("tok-明文"))
        }
    }

    func testTamperedTagFailsDecryption() throws {
        let (vault, _, _) = makeVault()
        try vault.save(bearer())
        var file = try readFile(vault)
        var tag = try XCTUnwrap(Data(base64Encoded: file.credentials[0].tag))
        tag[0] ^= 0xFF
        file.credentials[0].tag = tag.base64EncodedString()
        try writeFile(file, to: vault)

        XCTAssertNil(vault.credential(id: "cred-bearer"))
        XCTAssertThrowsError(try vault.loadCredential(id: "cred-bearer")) { error in
            XCTAssertEqual(error as? CredentialVaultError, .decryptionFailed(id: "cred-bearer"))
        }
    }

    func testAssociatedDataPreventsSwappingCiphertextBetweenEntries() throws {
        let (vault, _, _) = makeVault()
        try vault.save(bearer(id: "cred-a", token: "token-a"))
        try vault.save(bearer(id: "cred-b", token: "token-b"))
        var file = try readFile(vault)
        let indexA = try XCTUnwrap(file.credentials.firstIndex { $0.id == "cred-a" })
        let indexB = try XCTUnwrap(file.credentials.firstIndex { $0.id == "cred-b" })
        file.credentials[indexB].nonce = file.credentials[indexA].nonce
        file.credentials[indexB].ciphertext = file.credentials[indexA].ciphertext
        file.credentials[indexB].tag = file.credentials[indexA].tag
        try writeFile(file, to: vault)

        XCTAssertThrowsError(try vault.loadCredential(id: "cred-b")) { error in
            XCTAssertEqual(error as? CredentialVaultError, .decryptionFailed(id: "cred-b"))
        }
        XCTAssertEqual(try vault.loadCredential(id: "cred-a")?.secret, .bearer(token: "token-a"))
    }

    func testAllCredentialsSkipsUndecryptableEntryAndKeepsGoodOnes() throws {
        let (vault, _, _) = makeVault()
        try vault.save(bearer(id: "cred-good", token: "good-token"))
        try vault.save(bearer(id: "cred-bad", token: "bad-token"))
        var file = try readFile(vault)
        let index = try XCTUnwrap(file.credentials.firstIndex { $0.id == "cred-bad" })
        file.credentials[index].ciphertext = Data("garbage".utf8).base64EncodedString()
        try writeFile(file, to: vault)

        let all = vault.allCredentials()
        XCTAssertEqual(all.map(\.id), ["cred-good"])
        XCTAssertEqual(all.first?.secret, .bearer(token: "good-token"))
        XCTAssertEqual(vault.snapshot().credentials.map(\.id), ["cred-good", "cred-bad"], "元数据列表不受解密失败影响")
    }

    // MARK: - 坏文件 / 缺字段 / 未知类型容错

    func testCorruptFileFallsBackToEmptySnapshotWithWarning() throws {
        let (vault, _, dir) = makeVault()
        try Data("{ 这不是 JSON".utf8).write(to: vault.fileURL)

        let snapshot = vault.snapshot()
        XCTAssertEqual(snapshot.credentials, [])
        XCTAssertEqual(snapshot.warnings.count, 1)
        XCTAssertTrue(snapshot.warnings[0].contains("无法解析"))
        XCTAssertNil(vault.credential(id: "anything"))
        XCTAssertEqual(vault.allCredentials(), [])
        XCTAssertThrowsError(try vault.loadCredential(id: "cred-1")) { error in
            guard case CredentialVaultError.corruptFile = error else {
                return XCTFail("应是 corruptFile，实际 \(error)")
            }
        }
        XCTAssertThrowsError(try vault.delete(id: "cred-1")) { error in
            guard case CredentialVaultError.corruptFile = error else {
                return XCTFail("应是 corruptFile，实际 \(error)")
            }
        }

        // 坏文件存在时保存新凭证：原文件先备份成 .bak，新文件只含新凭证。
        try vault.save(bearer())
        let backup = dir.appendingPathComponent("credentials.json.bak")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertEqual(try String(contentsOf: backup, encoding: .utf8), "{ 这不是 JSON")
        XCTAssertEqual(vault.snapshot().credentials.map(\.id), ["cred-bearer"])
        XCTAssertEqual(try vault.loadCredential(id: "cred-bearer")?.secret, .bearer(token: "tok-明文-12345"))
    }

    func testEmptyFileTreatedAsCorrupt() throws {
        let (vault, _, _) = makeVault()
        try Data().write(to: vault.fileURL)
        let snapshot = vault.snapshot()
        XCTAssertEqual(snapshot.credentials, [])
        XCTAssertTrue(snapshot.warnings.joined().contains("无法解析"))
        XCTAssertEqual(vault.allCredentials(), [])
    }

    func testMissingFileIsEmptyVaultWithoutWarnings() throws {
        let (vault, _, _) = makeVault()
        let snapshot = vault.snapshot()
        XCTAssertEqual(snapshot.credentials, [])
        XCTAssertEqual(snapshot.warnings, [])
        XCTAssertNil(try vault.loadCredential(id: "cred-x"))
        XCTAssertNil(vault.credential(id: "cred-x"))
        XCTAssertFalse(try vault.delete(id: "cred-x"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: vault.fileURL.path), "只读操作不该建文件")
    }

    func testMissingFieldsEntrySkippedWithWarning() throws {
        let (vault, _, _) = makeVault()
        try vault.save(bearer(id: "cred-good"))
        var file = try readFile(vault)
        // 手工塞一条没有 tag 的记录 + 一条不是对象的。
        file.credentials.append(VaultCredentialEntry(
            id: "cred-incomplete",
            name: "缺字段",
            kind: "bearer",
            nonce: Data(repeating: 1, count: 12).base64EncodedString(),
            ciphertext: Data("xx".utf8).base64EncodedString(),
            tag: ""
        ))
        try writeFile(file, to: vault)

        let snapshot = vault.snapshot()
        XCTAssertEqual(snapshot.credentials.map(\.id), ["cred-good"])
        XCTAssertTrue(snapshot.warnings.joined().contains("缺少字段"))
        XCTAssertThrowsError(try vault.loadCredential(id: "cred-incomplete")) { error in
            guard case CredentialVaultError.corruptFile = error else {
                return XCTFail("应是 corruptFile，实际 \(error)")
            }
        }
        XCTAssertEqual(vault.allCredentials().map(\.id), ["cred-good"])
    }

    func testUnknownKindEntryKeptOnRewriteAndNotListed() throws {
        let (vault, _, _) = makeVault()
        try vault.save(bearer(id: "cred-bearer"))
        var file = try readFile(vault)
        file.credentials.append(VaultCredentialEntry(
            id: "cred-future",
            name: "未来类型占位",
            kind: "futureKind",
            nonce: Data(repeating: 2, count: 12).base64EncodedString(),
            ciphertext: Data("opaque".utf8).base64EncodedString(),
            tag: Data(repeating: 3, count: 16).base64EncodedString()
        ))
        try writeFile(file, to: vault)

        let snapshot = vault.snapshot()
        XCTAssertEqual(snapshot.credentials.map(\.id), ["cred-bearer"], "不认识的类型不列出来")
        XCTAssertTrue(snapshot.warnings.joined().contains("暂不支持"))
        XCTAssertThrowsError(try vault.loadCredential(id: "cred-future")) { error in
            guard case CredentialVaultError.unsupportedKind(let kind) = error else {
                return XCTFail("应是 unsupportedKind，实际 \(error)")
            }
            XCTAssertEqual(kind, "futureKind")
        }

        // 保存别的凭证后，未知类型的条目原样保留（不丢数据）。
        try vault.save(basic())
        let after = try readFile(vault)
        XCTAssertEqual(after.credentials.map(\.id).sorted(), ["cred-basic", "cred-bearer", "cred-future"])
        XCTAssertEqual(after.credentials.first { $0.id == "cred-future" }?.ciphertext, Data("opaque".utf8).base64EncodedString())
    }

    func testArrayWithNonObjectEntriesTolerated() throws {
        let (vault, _, _) = makeVault()
        try vault.save(bearer())
        var raw = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: vault.fileURL)) as? [String: Any])
        var entries = try XCTUnwrap(raw["credentials"] as? [Any])
        entries.append("not-an-object")
        entries.append(42)
        raw["credentials"] = entries
        let data = try JSONSerialization.data(withJSONObject: raw)
        try data.write(to: vault.fileURL)

        let snapshot = vault.snapshot()
        XCTAssertEqual(snapshot.credentials.map(\.id), ["cred-bearer"])
        XCTAssertEqual(try vault.loadCredential(id: "cred-bearer")?.secret, .bearer(token: "tok-明文-12345"))
    }

    // MARK: - 写校验

    func testSaveRejectsKindMismatchForNewKinds() throws {
        let (vault, _, _) = makeVault()
        let oauth = StoredCredential(id: "cred-oauth", name: "OAuth", kind: .oauth2, secret: .bearer(token: "x"))
        XCTAssertThrowsError(try vault.save(oauth)) { error in
            XCTAssertEqual(error as? CredentialVaultError, .secretKindMismatch(kind: "oauth2", secret: "bearer"))
        }
        let custom = StoredCredential(id: "cred-custom", name: "Custom", kind: .customHTTP, secret: .bearer(token: "x"))
        XCTAssertThrowsError(try vault.save(custom)) { error in
            XCTAssertEqual(error as? CredentialVaultError, .secretKindMismatch(kind: "customHTTP", secret: "bearer"))
        }
        XCTAssertEqual(vault.snapshot().credentials, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: vault.fileURL.path), "被拒绝的保存不写盘")
    }

    func testSaveRejectsSecretKindMismatch() throws {
        let (vault, _, _) = makeVault()
        let mismatch = StoredCredential(id: "cred-x", name: "错配", kind: .basic, secret: .bearer(token: "t"))
        XCTAssertThrowsError(try vault.save(mismatch)) { error in
            XCTAssertEqual(error as? CredentialVaultError, .secretKindMismatch(kind: "basic", secret: "bearer"))
        }
        let mismatch2 = StoredCredential(id: "cred-y", name: "错配", kind: .apiKey, secret: .basic(username: "u", password: "p"))
        XCTAssertThrowsError(try vault.save(mismatch2)) { error in
            XCTAssertEqual(error as? CredentialVaultError, .secretKindMismatch(kind: "apiKey", secret: "basic"))
        }
        XCTAssertEqual(vault.snapshot().credentials, [])
    }

    func testSaveRejectsEmptyID() throws {
        let (vault, _, _) = makeVault()
        let credential = StoredCredential(id: "   ", name: "空 ID", kind: .bearer, secret: .bearer(token: "t"))
        XCTAssertThrowsError(try vault.save(credential)) { error in
            XCTAssertEqual(error as? CredentialVaultError, .invalidCredentialID)
        }
    }

    func testUpdateExistingCredentialReplacesInPlaceAndKeepsSingleEntry() throws {
        let (vault, _, _) = makeVault()
        try vault.save(basic())
        try vault.save(bearer())
        var updated = bearer(id: "cred-bearer", token: "new-token")
        updated.name = "改过名的 Bearer"
        updated.updatedAt = Date(timeIntervalSince1970: 1_900_000_000)
        try vault.save(updated)

        let file = try readFile(vault)
        XCTAssertEqual(file.credentials.map(\.id), ["cred-basic", "cred-bearer"], "更新不新增、不打乱顺序")
        XCTAssertEqual(vault.snapshot().credentials.count, 2)
        XCTAssertEqual(vault.snapshot().credentials.last?.name, "改过名的 Bearer")
        XCTAssertEqual(try vault.loadCredential(id: "cred-bearer")?.secret, .bearer(token: "new-token"))
        XCTAssertEqual(vault.snapshot().credentials.last?.updatedAt, Date(timeIntervalSince1970: 1_900_000_000))
    }

    func testDeleteRemovesCredentialPersistently() throws {
        let (vault, provider, dir) = makeVault()
        try vault.save(basic())
        try vault.save(bearer())

        XCTAssertTrue(try vault.delete(id: "cred-basic"))
        XCTAssertFalse(try vault.delete(id: "cred-basic"), "再删一次是 false，不报错")
        XCTAssertFalse(try vault.delete(id: "  "))

        let reopened = CredentialVault(directoryURL: dir, keyProvider: InMemoryMasterKeyProvider(key: provider.currentKey))
        XCTAssertEqual(reopened.snapshot().credentials.map(\.id), ["cred-bearer"])
        XCTAssertNil(try reopened.loadCredential(id: "cred-basic"))
        XCTAssertEqual(try reopened.loadCredential(id: "cred-bearer")?.secret, .bearer(token: "tok-明文-12345"))
    }

    // MARK: - 主密钥

    func testMasterKeyProviderFailureSurfacesReadableError() throws {
        let dir = makeTemporaryDirectory()
        let failing = InMemoryMasterKeyProvider(failure: .keychainFailure(status: -25308, operation: "读取主密钥"))
        let vault = CredentialVault(directoryURL: dir, keyProvider: failing)

        XCTAssertThrowsError(try vault.save(bearer())) { error in
            guard case CredentialVaultError.masterKeyUnavailable(let detail) = error else {
                return XCTFail("应是 masterKeyUnavailable，实际 \(error)")
            }
            XCTAssertTrue(detail.contains("钥匙串读取主密钥失败"))
            XCTAssertTrue(detail.contains("-25308"))
            XCTAssertFalse(error.localizedDescription.contains("tok-明文"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: vault.fileURL.path))
        XCTAssertEqual(vault.allCredentials(), [])
    }

    func testInvalidMasterKeyLengthRejected() throws {
        let dir = makeTemporaryDirectory()
        let shortKey = InMemoryMasterKeyProvider(key: Data(repeating: 7, count: 16))
        let vault = CredentialVault(directoryURL: dir, keyProvider: shortKey)
        XCTAssertThrowsError(try vault.save(bearer())) { error in
            guard case CredentialVaultError.masterKeyUnavailable(let detail) = error else {
                return XCTFail("应是 masterKeyUnavailable，实际 \(error)")
            }
            XCTAssertTrue(detail.contains("32"))
        }
        // 已存在的密文遇到长度不对的主密钥：读也报同样的人话错误。
        let (goodVault, _, goodDir) = makeVault()
        try goodVault.save(bearer())
        let badReader = CredentialVault(directoryURL: goodDir, keyProvider: shortKey)
        XCTAssertThrowsError(try badReader.loadCredential(id: "cred-bearer")) { error in
            guard case CredentialVaultError.masterKeyUnavailable = error else {
                return XCTFail("应是 masterKeyUnavailable，实际 \(error)")
            }
        }
    }

    func testInMemoryMasterKeyProviderStableAndGenerates32Bytes() throws {
        let generated = InMemoryMasterKeyProvider()
        XCTAssertEqual(generated.currentKey.count, 32)
        XCTAssertEqual(try generated.masterKey(), try generated.masterKey())
        XCTAssertEqual(generated.callCount, 2)

        let fixed = Data((0..<32).map { UInt8($0) })
        let explicit = InMemoryMasterKeyProvider(key: fixed)
        XCTAssertEqual(try explicit.masterKey(), fixed)

        let failing = InMemoryMasterKeyProvider(failure: .invalidKeyLength(3))
        XCTAssertThrowsError(try failing.masterKey()) { error in
            XCTAssertEqual(error as? MasterKeyError, .invalidKeyLength(3))
        }
    }

    func testReplacingKeyMakesOldCiphertextUndecryptable() throws {
        let dir = makeTemporaryDirectory()
        let provider = InMemoryMasterKeyProvider()
        let vault = CredentialVault(directoryURL: dir, keyProvider: provider)
        try vault.save(bearer())
        provider.replaceKey(InMemoryMasterKeyProvider.generateKey())
        XCTAssertNil(vault.credential(id: "cred-bearer"))
        XCTAssertEqual(vault.snapshot().credentials.count, 1, "元数据还在，只是解不开")
        // 用新密钥覆盖保存后能再次解开。
        try vault.save(bearer(token: "new-token"))
        XCTAssertEqual(try vault.loadCredential(id: "cred-bearer")?.secret, .bearer(token: "new-token"))
    }

    func testMasterKeyErrorDescriptionsAreHumanReadable() {
        XCTAssertEqual(
            MasterKeyError.invalidKeyLength(16).errorDescription,
            "主密钥长度不对（应为 32 字节，实际 16 字节）"
        )
        let failure = MasterKeyError.keychainFailure(status: -25308, operation: "读取主密钥")
        XCTAssertEqual(failure.errorDescription, "钥匙串读取主密钥失败：钥匙串当前不可访问（已锁定或交互被禁止）（OSStatus -25308）")
        XCTAssertTrue(MasterKeyError.describe(-34018).contains("缺少钥匙串访问权限"))
        XCTAssertTrue(MasterKeyError.describe(-128).contains("用户取消"))
        XCTAssertTrue(MasterKeyError.describe(12345).contains("系统错误"))
    }

    // MARK: - 值规则 / 元数据

    func testSecretValueRules() {
        XCTAssertEqual(
            StoredCredential(kind: .basic, secret: .basic(username: "user", password: "pä:ss")).secretValue,
            Data("user:pä:ss".utf8).base64EncodedString()
        )
        XCTAssertEqual(StoredCredential(kind: .bearer, secret: .bearer(token: "tok")).secretValue, "tok")
        XCTAssertEqual(StoredCredential(kind: .apiKey, secret: .apiKey(key: "k-1")).secretValue, "k-1")
        XCTAssertEqual(
            Data(base64Encoded: StoredCredential(kind: .basic, secret: .basic(username: "u", password: "p")).secretValue),
            Data("u:p".utf8)
        )
    }

    func testSecretMatchesKindAndAPIKeyDefaults() {
        XCTAssertTrue(StoredCredential(kind: .basic, secret: .basic(username: "", password: "")).secretMatchesKind)
        XCTAssertFalse(StoredCredential(kind: .basic, secret: .apiKey(key: "k")).secretMatchesKind)
        XCTAssertFalse(StoredCredential(kind: .bearer, secret: .basic(username: "", password: "")).secretMatchesKind)
        XCTAssertFalse(StoredCredential(kind: .apiKey, secret: .bearer(token: "t")).secretMatchesKind)

        let defaultHeader = StoredCredential(kind: .apiKey, secret: .apiKey(key: "k"))
        XCTAssertEqual(defaultHeader.apiKeyLocation, .header)
        XCTAssertEqual(defaultHeader.resolvedAPIKeyHeaderName, "X-API-Key")
        XCTAssertNil(defaultHeader.resolvedAPIKeyQueryName)

        let customHeader = StoredCredential(kind: .apiKey, secret: .apiKey(key: "k"), headerName: "  X-Key  ")
        XCTAssertEqual(customHeader.resolvedAPIKeyHeaderName, "X-Key")

        let query = StoredCredential(kind: .apiKey, secret: .apiKey(key: "k"), headerName: "X-Key", queryParamName: " api_key ")
        XCTAssertEqual(query.apiKeyLocation, .query)
        XCTAssertEqual(query.resolvedAPIKeyQueryName, "api_key")
    }

    func testRefMetadataHasNoSecretAndRoundtrips() throws {
        let credential = StoredCredential(
            id: "cred-1",
            name: "生产 API Key",
            kind: .apiKey,
            secret: .apiKey(key: "SUPER-SECRET-KEY"),
            headerName: "X-Api-Key",
            queryParamName: nil,
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let ref = credential.ref
        XCTAssertEqual(ref.id, "cred-1")
        XCTAssertEqual(ref.name, "生产 API Key")
        XCTAssertEqual(ref.kind, .apiKey)
        XCTAssertEqual(ref.headerName, "X-Api-Key")
        XCTAssertNil(ref.queryParamName)

        let file = CredentialRefsFile(schemaVersion: 1, refs: [ref])
        let data = try JSONCoding.encode(file)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("SUPER-SECRET-KEY"))
        let decoded = try JSONCoding.decode(CredentialRefsFile.self, from: data)
        XCTAssertEqual(decoded.refs, [ref])
    }

    func testVaultFilePermissionsAreOwnerOnly() throws {
        let (vault, _, _) = makeVault()
        try vault.save(bearer())
        let attributes = try FileManager.default.attributesOfItem(atPath: vault.fileURL.path)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(permissions, 0o600, "密文文件只给当前用户读写")
        let dirAttributes = try FileManager.default.attributesOfItem(atPath: vault.directoryURL.path)
        let dirPermissions = (dirAttributes[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(dirPermissions, 0o700)
    }

    func testRenamingCredentialKeepsIDSoReferencesKeepWorking() throws {
        let (vault, _, _) = makeVault()
        try vault.save(bearer(id: "cred-shared", token: "old-token"))
        var renamed = bearer(id: "cred-shared", token: "rotated-token")
        renamed.name = "轮换后的 Token"
        try vault.save(renamed)

        XCTAssertEqual(vault.credential(id: "cred-shared")?.name, "轮换后的 Token")
        XCTAssertEqual(vault.credential(id: "cred-shared")?.secretValue, "rotated-token")
        XCTAssertEqual(vault.snapshot().credentials.count, 1)
    }
}
