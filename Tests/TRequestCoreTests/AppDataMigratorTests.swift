import XCTest
@testable import TRequestCore

/// direct（非沙盒）首次启动迁移旧沙盒容器数据（`AppDataMigrator`）：
/// 偏好 plist → 当前 UserDefaults（不覆盖已有新值）、容器 vault → 非沙盒 vault（只补缺失文件）、幂等、失败不崩。
final class AppDataMigratorTests: XCTestCase {
    private var tempRoot: URL!
    private var home: URL!
    private var appSupport: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("tr-migrator-\(UUID().uuidString)", isDirectory: true)
        home = tempRoot.appendingPathComponent("home", isDirectory: true)
        appSupport = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        suiteName = "tRequest.migrator.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDownWithError() throws {
        if let suiteName { defaults?.removePersistentDomain(forName: suiteName) }
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        try super.tearDownWithError()
    }

    // MARK: - helpers

    private var containerData: URL {
        home.appendingPathComponent(AppVariant.sandboxContainerDataRelativePath, isDirectory: true)
    }

    private var oldPreferencesURL: URL {
        containerData.appendingPathComponent(AppVariant.sandboxPreferencesRelativePath)
    }

    private var oldVaultURL: URL {
        containerData.appendingPathComponent(AppVariant.sandboxApplicationSupportRelativePath, isDirectory: true)
            .appendingPathComponent("vault", isDirectory: true)
    }

    private var newVaultURL: URL {
        appSupport.appendingPathComponent(AppVariant.directApplicationSupportSubdirectory, isDirectory: true)
            .appendingPathComponent("vault", isDirectory: true)
    }

    private func writeOldPreferences(_ dictionary: [String: Any]) throws {
        try FileManager.default.createDirectory(at: oldPreferencesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: dictionary, format: .binary, options: 0)
        try data.write(to: oldPreferencesURL)
    }

    private func writeVaultFile(_ relativePath: String, content: String, in vault: URL? = nil) throws {
        let base = vault ?? oldVaultURL
        let url = base.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }

    private func runMigration() -> AppDataMigrator.Outcome {
        AppDataMigrator.migrateIfNeeded(
            homeDirectory: home,
            applicationSupportDirectory: appSupport,
            defaults: defaults,
            fileManager: .default
        )
    }

    // MARK: - tests

    func testMigratesPreferencesAndVaultFromSandboxContainer() throws {
        let recent = Data("[{\"path\":\"/tmp/p\",\"name\":\"p\"}]".utf8)
        let network = Data("{\"proxy\":\"system\"}".utf8)
        try writeOldPreferences([
            "appLanguage": "zh-Hans",
            "recentProjects": recent,
            "onboardingSeen": true,
            "cookieJarEnabled": false,
            "editorFontSize": 14.0,
            "showLineNumbers": false,
            "requestTimeoutSeconds": 30.0,
            "networkSettings.v1": network,
            "tRequest.update.preferences.v1": Data("{}".utf8),
        ])
        try writeVaultFile("credentials.json", content: "{\"schemaVersion\":1,\"credentials\":[]}")

        let outcome = runMigration()

        XCTAssertEqual(outcome, .migrated(preferencesCopied: 9, vaultFilesCopied: 1))
        XCTAssertEqual(defaults.string(forKey: "appLanguage"), "zh-Hans")
        XCTAssertEqual(defaults.data(forKey: "recentProjects"), recent)
        XCTAssertTrue(defaults.bool(forKey: "onboardingSeen"))
        XCTAssertFalse(defaults.bool(forKey: "cookieJarEnabled"))
        XCTAssertEqual(defaults.double(forKey: "editorFontSize"), 14.0)
        XCTAssertEqual(defaults.double(forKey: "requestTimeoutSeconds"), 30.0)
        XCTAssertEqual(defaults.data(forKey: "networkSettings.v1"), network)
        XCTAssertTrue(defaults.bool(forKey: AppDataMigrator.markerKey))
        let migratedVault = newVaultURL.appendingPathComponent("credentials.json")
        XCTAssertEqual(try String(contentsOf: migratedVault, encoding: .utf8), "{\"schemaVersion\":1,\"credentials\":[]}")
        // 旧容器原样保留（只读迁移，不删用户旧数据）
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldPreferencesURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldVaultURL.appendingPathComponent("credentials.json").path))
    }

    func testDoesNotOverwriteExistingNewPreferencesOrVaultFiles() throws {
        defaults.set("en", forKey: "appLanguage")
        defaults.set(true, forKey: "onboardingSeen")
        try writeOldPreferences([
            "appLanguage": "zh-Hans",
            "onboardingSeen": false,
            "recentProjects": Data("[\"old\"]".utf8),
        ])
        try writeVaultFile("credentials.json", content: "old-vault")
        try writeVaultFile("extra.json", content: "extra")
        try FileManager.default.createDirectory(at: newVaultURL, withIntermediateDirectories: true)
        try Data("new-vault".utf8).write(to: newVaultURL.appendingPathComponent("credentials.json"))

        let outcome = runMigration()

        // appLanguage / onboardingSeen 已有新值 → 保留；只有 recentProjects 补进来；vault 只补 extra.json
        XCTAssertEqual(outcome, .migrated(preferencesCopied: 1, vaultFilesCopied: 1))
        XCTAssertEqual(defaults.string(forKey: "appLanguage"), "en")
        XCTAssertTrue(defaults.bool(forKey: "onboardingSeen"))
        XCTAssertEqual(defaults.data(forKey: "recentProjects"), Data("[\"old\"]".utf8))
        XCTAssertEqual(try String(contentsOf: newVaultURL.appendingPathComponent("credentials.json"), encoding: .utf8), "new-vault")
        XCTAssertEqual(try String(contentsOf: newVaultURL.appendingPathComponent("extra.json"), encoding: .utf8), "extra")
    }

    func testSecondRunIsIdempotent() throws {
        try writeOldPreferences(["appLanguage": "zh-Hans"])
        try writeVaultFile("credentials.json", content: "v1")

        XCTAssertEqual(runMigration(), .migrated(preferencesCopied: 1, vaultFilesCopied: 1))
        XCTAssertEqual(runMigration(), .alreadyDone)
        // 第二次不再改动（即使旧容器里又出现新键）
        try writeOldPreferences(["appLanguage": "zh-Hans", "lateKey": "late"])
        XCTAssertEqual(runMigration(), .alreadyDone)
        XCTAssertNil(defaults.object(forKey: "lateKey"))
    }

    func testMissingContainerMarksDoneWithoutError() {
        let outcome = runMigration()
        XCTAssertEqual(outcome, .nothingToMigrate)
        XCTAssertTrue(defaults.bool(forKey: AppDataMigrator.markerKey))
        XCTAssertEqual(runMigration(), .alreadyDone)
        XCTAssertFalse(FileManager.default.fileExists(atPath: newVaultURL.path))
    }

    func testContainerWithoutPreferencesOrVaultIsNothingToMigrate() throws {
        try FileManager.default.createDirectory(at: containerData, withIntermediateDirectories: true)
        let outcome = runMigration()
        XCTAssertEqual(outcome, .nothingToMigrate)
        XCTAssertTrue(defaults.bool(forKey: AppDataMigrator.markerKey))
    }

    func testCorruptedPreferencesFailsWithoutCrashAndRetriesNextLaunch() throws {
        try FileManager.default.createDirectory(at: oldPreferencesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a plist".utf8).write(to: oldPreferencesURL)
        try writeVaultFile("credentials.json", content: "keep")

        let outcome = runMigration()
        guard case .failed(let reason) = outcome else {
            return XCTFail("损坏的 plist 应返回 .failed，实际 \(outcome)")
        }
        XCTAssertFalse(reason.isEmpty)
        // 未写标记 → 下次启动重试；vault（没坏）已搬过去，不重复搬
        XCTAssertFalse(defaults.bool(forKey: AppDataMigrator.markerKey))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newVaultURL.appendingPathComponent("credentials.json").path))

        // 修好 plist → 重试成功
        try writeOldPreferences(["appLanguage": "en"])
        let retry = runMigration()
        XCTAssertEqual(retry, .migrated(preferencesCopied: 1, vaultFilesCopied: 0))
        XCTAssertEqual(defaults.string(forKey: "appLanguage"), "en")
        XCTAssertTrue(defaults.bool(forKey: AppDataMigrator.markerKey))
    }

    func testOnlyVaultIsCopiedFromApplicationSupportAndCachesIgnored() throws {
        // 容器 Application Support 里除了 vault 还有别的东西 + 容器 Caches / 偏好目录无关文件 → 都不搬
        let containerAppSupport = containerData.appendingPathComponent("Library/Application Support", isDirectory: true)
        let trequestDir = containerAppSupport.appendingPathComponent("tRequest", isDirectory: true)
        try FileManager.default.createDirectory(at: trequestDir, withIntermediateDirectories: true)
        try Data("junk".utf8).write(to: trequestDir.appendingPathComponent("unrelated.json"))
        try writeVaultFile("credentials.json", content: "cred")
        let cacheFile = containerData.appendingPathComponent("Library/Caches/browser-cache.db")
        try FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("cache".utf8).write(to: cacheFile)

        let outcome = runMigration()
        XCTAssertEqual(outcome, .migrated(preferencesCopied: 0, vaultFilesCopied: 1))
        let dest = appSupport.appendingPathComponent("tRequest")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.appendingPathComponent("vault/credentials.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.appendingPathComponent("unrelated.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.appendingPathComponent("vault/browser-cache.db").path))
    }

    func testVaultNestedSubdirectoriesAreCopied() throws {
        try writeVaultFile("credentials.json", content: "a")
        try writeVaultFile("nested/dir/secret.bin", content: "b")

        let outcome = runMigration()
        XCTAssertEqual(outcome, .migrated(preferencesCopied: 0, vaultFilesCopied: 2))
        XCTAssertEqual(try String(contentsOf: newVaultURL.appendingPathComponent("nested/dir/secret.bin"), encoding: .utf8), "b")
    }

    func testPreferencesOnlyContainerMigratesWithoutCreatingVault() throws {
        try writeOldPreferences(["onboardingSeen": true])
        let outcome = runMigration()
        XCTAssertEqual(outcome, .migrated(preferencesCopied: 1, vaultFilesCopied: 0))
        XCTAssertTrue(defaults.bool(forKey: "onboardingSeen"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: newVaultURL.path))
    }

    func testVariantConstantsMatchContainerLayout() {
        XCTAssertEqual(AppVariant.sandboxContainerDataRelativePath,
                       "Library/Containers/io.github.gabinlin1990.trequest/Data")
        XCTAssertEqual(AppVariant.sandboxPreferencesRelativePath,
                       "Library/Preferences/io.github.gabinlin1990.trequest.plist")
        XCTAssertEqual(AppVariant.sandboxApplicationSupportRelativePath, "Library/Application Support/tRequest")
        XCTAssertEqual(AppVariant.directApplicationSupportSubdirectory, "tRequest")
        XCTAssertEqual(AppDataMigrator.markerKey, "appDataMigration.directFromSandbox.v1")
    }
}
