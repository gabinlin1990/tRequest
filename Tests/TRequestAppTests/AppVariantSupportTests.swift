import XCTest
@testable import TRequestApp
@testable import TRequestCore

/// 双变体（direct 非沙盒直发 / store App Store 沙盒）一致性校验：
/// - `AppVariant` 纯逻辑（编译条件映射、更新器开关、entitlements 路径）；
/// - 两套 entitlements（store = 沙盒 + 网络 + 用户选择 + 书签；direct = 空 dict、无 app-sandbox）；
/// - 发版 / 打包 / CI 脚本里的变体开关与断言；
/// - 源码编译裁剪（`UpdateSupport.swift` 与所有更新器入口包在 `#if !TREQUEST_STORE`）；
/// - `AppDataMigration` 接线（注入临时目录 + 独立 defaults suite）。
@MainActor
final class AppVariantSupportTests: XCTestCase {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func readRepoFile(_ relativePath: String) throws -> String {
        try String(contentsOf: Self.repoRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }

    private func repoExists(_ relativePath: String) -> Bool {
        FileManager.default.fileExists(atPath: Self.repoRoot.appendingPathComponent(relativePath).path)
    }

    private func plistDict(_ relativePath: String) -> [String: Any]? {
        guard let data = try? Data(contentsOf: Self.repoRoot.appendingPathComponent(relativePath)),
              let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else {
            return nil
        }
        return object as? [String: Any]
    }

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    // MARK: - 1) AppVariant 纯逻辑

    func testVariantEnumAndCurrentBuildDefaultsToDirect() {
        XCTAssertEqual(AppVariant.allCases, [.direct, .store])
        XCTAssertEqual(AppVariant.direct.rawValue, "direct")
        XCTAssertEqual(AppVariant.store.rawValue, "store")
        // 测试构建不带 -DTREQUEST_STORE → direct
        XCTAssertEqual(AppVariant.current, .direct)
        XCTAssertTrue(AppVariant.isDirect)
        XCTAssertFalse(AppVariant.isStore)
        XCTAssertEqual(AppVariant.bundleIdentifier, "io.github.gabinlin1990.trequest")
        XCTAssertEqual(AppVariant.storeCompilationCondition, "TREQUEST_STORE")
    }

    func testUpdaterEnabledOnlyForDirect() {
        XCTAssertTrue(AppVariant.updaterEnabled(for: .direct))
        XCTAssertFalse(AppVariant.updaterEnabled(for: .store))
        XCTAssertTrue(AppVariant.updaterEnabled)
        XCTAssertEqual(AppVariant.direct.entitlementsPath, "Config/tRequest.direct.entitlements")
        XCTAssertEqual(AppVariant.store.entitlementsPath, "tRequest.entitlements")
    }

    // MARK: - 2) entitlements

    func testStoreEntitlementsAreSandboxPlusNetworkEtc() throws {
        XCTAssertTrue(repoExists("tRequest.entitlements"))
        let store = try XCTUnwrap(plistDict("tRequest.entitlements"))
        XCTAssertEqual(store["com.apple.security.app-sandbox"] as? Bool, true)
        XCTAssertEqual(store["com.apple.security.network.client"] as? Bool, true)
        XCTAssertEqual(store["com.apple.security.files.user-selected.read-write"] as? Bool, true)
        XCTAssertEqual(store["com.apple.security.files.bookmarks.app-scope"] as? Bool, true)
        XCTAssertEqual(store.count, 4, "store entitlements 只保留这 4 项（不额外开权限）")
    }

    func testDirectEntitlementsHaveNoSandbox() throws {
        XCTAssertTrue(repoExists("Config/tRequest.direct.entitlements"))
        let direct = try XCTUnwrap(plistDict("Config/tRequest.direct.entitlements"))
        XCTAssertNil(direct["com.apple.security.app-sandbox"], "direct 变体不得带 app-sandbox")
        for sandboxKey in [
            "com.apple.security.network.client",
            "com.apple.security.files.user-selected.read-write",
            "com.apple.security.files.bookmarks.app-scope",
        ] {
            XCTAssertNil(direct[sandboxKey], "direct 不应带沙盒专属键 \(sandboxKey)")
        }
        XCTAssertEqual(direct.count, 0, "direct entitlements 为空 dict（Hardened Runtime 由签名负责）")
    }

    func testInfoPlistKeepsSharedBundleIDAndVersionSource() throws {
        let info = try XCTUnwrap(plistDict("Config/Info.plist"))
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, AppVariant.bundleIdentifier)
        XCTAssertEqual(info["CFBundleExecutable"] as? String, "tRequest")
        XCTAssertNil(info["TRequestVariant"], "变体标记由打包脚本写进产物 Info.plist，不写死在共享的 Config/Info.plist")
    }

    // MARK: - 3) build-app.sh

    func testBuildAppScriptSupportsBothVariants() throws {
        let script = try readRepoFile("scripts/build-app.sh")
        XCTAssertTrue(script.contains("--variant"))
        XCTAssertTrue(script.contains("VARIANT=\"direct\""), "build-app.sh 默认 direct")
        XCTAssertTrue(script.contains("Config/tRequest.direct.entitlements"))
        XCTAssertTrue(script.contains("tRequest.entitlements"))
        XCTAssertTrue(script.contains("-DTREQUEST_STORE"))
        XCTAssertTrue(script.contains("build/${APP_NAME}-store.app"), "store 产物路径 build/tRequest-store.app")
        XCTAssertTrue(script.contains("build/${APP_NAME}.app"))
        XCTAssertTrue(script.contains("TRequestVariant"))
        XCTAssertTrue(script.contains("AppUpdaterSupport"), "store 开发包也断言无更新器符号")
        XCTAssertTrue(script.contains("tRequest-appcast-v1"), "store 开发包也断言无更新源字符串")
        XCTAssertTrue(script.contains("com.apple.security.app-sandbox"))
        XCTAssertTrue(script.contains("com.apple.security.network.client"))
    }

    // MARK: - 4) make-release.sh / release.sh / release.conf / CI

    func testMakeReleaseScriptSupportsBothVariantsAndAsserts() throws {
        let script = try readRepoFile("scripts/make-release.sh")
        XCTAssertTrue(script.contains("--variant"))
        XCTAssertTrue(script.contains("VARIANT=\"${VARIANT:-direct}\""), "make-release.sh 默认 direct（兼容现有发版）")
        XCTAssertTrue(script.contains("Config/tRequest.direct.entitlements"))
        XCTAssertTrue(script.contains("tRequest.entitlements"))
        XCTAssertTrue(script.contains("-DTREQUEST_STORE"))
        XCTAssertTrue(script.contains("OUT_DIR=\"build/store-release\""))
        XCTAssertTrue(script.contains("ZIP_SUFFIX=\"-store\""))
        XCTAssertTrue(script.contains("com.apple.security.app-sandbox"))
        XCTAssertTrue(script.contains("com.apple.security.network.client"))
        XCTAssertTrue(script.contains("grep -E 'AppUpdaterSupport'"), "store 断言二进制无更新器符号")
        XCTAssertTrue(script.contains("tRequest-appcast-v1|gabinlin1990/tRequest/releases"), "store 断言二进制无更新源字符串")
        XCTAssertTrue(script.contains("store 版不生成 appcast"))
        XCTAssertTrue(script.contains("TREQUEST_STORE_SIGN_IDENTITY"))
        XCTAssertTrue(script.contains("TRequestVariant"))
    }

    func testReleaseConfigAndScriptRouteByVariant() throws {
        let conf = try readRepoFile("scripts/release.conf")
        XCTAssertTrue(conf.contains("VARIANT=\"${VARIANT:-direct}\""))
        XCTAssertTrue(conf.contains("--variant direct"))
        XCTAssertTrue(conf.contains("--variant store"))
        XCTAssertTrue(conf.contains("build/store-release/${PROJECT_NAME}-{version}-store.zip"))
        XCTAssertTrue(conf.contains("build/release/${PROJECT_NAME}-{version}.zip"))

        let release = try readRepoFile("scripts/release.sh")
        XCTAssertTrue(release.contains("--variant)"))
        XCTAssertTrue(release.contains("--variant=*)"))
        XCTAssertTrue(release.contains("export VARIANT"))
        XCTAssertTrue(release.contains("SKIP_PUBLISH=1"), "store 变体强制跳过发布")
        XCTAssertTrue(release.contains("未知变体"))
        XCTAssertTrue(release.contains("变体：${VARIANT}"))
    }

    func testCIScriptBuildsStoreVariantAndChecksEntitlements() throws {
        let ci = try readRepoFile(".github/workflows/ci.yml")
        XCTAssertTrue(ci.contains("build-app.sh --variant store"), "CI app-build job 额外构建 store 变体")
        XCTAssertTrue(ci.contains("tRequest-store.app"))
        XCTAssertTrue(ci.contains("com.apple.security.app-sandbox"))
        XCTAssertTrue(ci.contains("TRequestVariant"))
    }

    // MARK: - 5) 源码编译裁剪（store 下更新器入口全部关掉）

    func testUpdateSupportIsWrappedInStoreGuard() throws {
        let source = try readRepoFile("Sources/TRequestApp/UpdateSupport.swift")
        XCTAssertTrue(source.hasPrefix("// store 变体（-D TREQUEST_STORE）"), "UpdateSupport.swift 顶部写明 store 裁剪")
        XCTAssertTrue(source.contains("#if !TREQUEST_STORE\nimport Foundation"))
        XCTAssertTrue(source.hasSuffix("#endif\n"), "UpdateSupport.swift 以 #endif 收尾")
        let test = try readRepoFile("Tests/TRequestAppTests/UpdaterConfigTests.swift")
        XCTAssertTrue(test.contains("#if !TREQUEST_STORE"), "UpdaterConfigTests 在 store 构建下整体跳过")
    }

    func testUpdaterEntryPointsAreGuarded() throws {
        let app = try readRepoFile("Sources/TRequestApp/TRequestApp.swift")
        XCTAssertTrue(app.contains("#if !TREQUEST_STORE\n        CommandGroup(after: .appInfo)"))
        XCTAssertTrue(app.contains("#if !TREQUEST_STORE\n        AppUpdaterSupport.scheduleAutoCheckAfterLaunch()"))
        XCTAssertTrue(app.contains("#if !TREQUEST_STORE"))
        XCTAssertTrue(app.contains("AppDataMigration.runIfNeeded()"))

        // 设置窗（⌘,）已迁到 `--settings-helper` 子进程：更新区在 SettingsView.swift（设置视图）+
        // SettingsWindowModel.swift（开关 / 版本文案 / 检查更新走 IPC），两处都只在 direct 编译。
        let windows = try readRepoFile("Sources/TRequestApp/AppWindows.swift")
        XCTAssertFalse(windows.contains("import AppUpdaterUI"), "主进程不再持有设置窗口（更新区不在 AppWindows.swift）")
        XCTAssertFalse(windows.contains("UpdaterSettingsModel"))
        let settingsView = try readRepoFile("Sources/TRequestApp/SettingsView.swift")
        XCTAssertTrue(settingsView.contains("#if !TREQUEST_STORE\n    /// 进程守护区（direct 变体）"))
        XCTAssertTrue(settingsView.contains("/// 更新区（direct 变体）"))
        XCTAssertTrue(settingsView.contains("Section(L10n.t(\"更新\", \"Updates\"))"))
        XCTAssertTrue(settingsView.contains("settings.checkForUpdates()"))
        let settingsModel = try readRepoFile("Sources/TRequestApp/SettingsWindowModel.swift")
        XCTAssertTrue(settingsModel.contains("#if !TREQUEST_STORE\nimport AppUpdaterCore"))
        XCTAssertTrue(settingsModel.contains("send?(SettingsHelperMessage(event: .checkForUpdates))"),
                      "helper 不创建更新器：检查更新回主进程")
        let bridge = try readRepoFile("Sources/TRequestApp/SettingsHelperBridge.swift")
        XCTAssertTrue(bridge.contains("#if !TREQUEST_STORE\n                AppUpdaterSupport.shared.checkForUpdates()"))
    }

    func testEveryAppSourceReferencingUpdaterIsGuarded() throws {
        let appDir = Self.repoRoot.appendingPathComponent("Sources/TRequestApp")
        let files = (try FileManager.default.contentsOfDirectory(at: appDir, includingPropertiesForKeys: nil))
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 20)
        var unguarded: [String] = []
        for url in files {
            let name = url.lastPathComponent
            if name == "UpdateSupport.swift" { continue }
            let contents = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let referencesUpdater = contents.contains("AppUpdaterSupport")
                || contents.contains("UpdaterSettingsModel")
                || contents.contains("AppUpdaterUI")
                || contents.contains("UpdaterController")
            if referencesUpdater && !contents.contains("#if !TREQUEST_STORE") {
                unguarded.append(name)
            }
        }
        XCTAssertTrue(unguarded.isEmpty, "引用更新器的 App 源码都必须带 #if !TREQUEST_STORE：\(unguarded)")
    }

    // MARK: - 6) AppDataMigration 接线（注入临时目录 + 独立 defaults suite）

    func testRunIfNeededMigratesInjectedHomeAndSupport() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tr-app-migration-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let support = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)

        let containerData = home.appendingPathComponent(AppVariant.sandboxContainerDataRelativePath, isDirectory: true)
        let prefsURL = containerData.appendingPathComponent(AppVariant.sandboxPreferencesRelativePath)
        try FileManager.default.createDirectory(at: prefsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plistData = try PropertyListSerialization.data(fromPropertyList: ["appLanguage": "en"] as [String: Any], format: .binary, options: 0)
        try plistData.write(to: prefsURL)
        let oldVault = containerData.appendingPathComponent(AppVariant.sandboxApplicationSupportRelativePath, isDirectory: true)
            .appendingPathComponent("vault", isDirectory: true)
        try FileManager.default.createDirectory(at: oldVault, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: oldVault.appendingPathComponent("credentials.json"))

        let suiteName = "tRequest.appMigration.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let first = AppDataMigration.runIfNeeded(homeDirectory: home, applicationSupportDirectory: support, defaults: defaults)
        XCTAssertEqual(first, .migrated(preferencesCopied: 1, vaultFilesCopied: 1))
        XCTAssertEqual(defaults.string(forKey: "appLanguage"), "en")
        let newVaultFile = support.appendingPathComponent("tRequest/vault/credentials.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: newVaultFile.path))

        let second = AppDataMigration.runIfNeeded(homeDirectory: home, applicationSupportDirectory: support, defaults: defaults)
        XCTAssertEqual(second, .alreadyDone)
    }
}
