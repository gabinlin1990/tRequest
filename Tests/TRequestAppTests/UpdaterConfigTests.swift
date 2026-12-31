// store 变体（-D TREQUEST_STORE）：UpdateSupport.swift 整块不编译，这个文件（校验更新器配置）也整体跳过。
#if !TREQUEST_STORE
import XCTest
import CryptoKit
import AppUpdaterCore
@testable import TRequestApp

/// 校验更新器配置（`Sources/TRequestApp/UpdateSupport.swift`）与发版脚本里的值一致。
/// 只要有人改了 appcast 公钥 / 签名域标签 / 仓库名而忘了改另一边，这里就会红。
@MainActor
final class UpdaterConfigTests: XCTestCase {

    /// 从测试文件位置往上找仓库根（`Tests/TRequestAppTests/UpdaterConfigTests.swift` → 上两级）
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func readRepoFile(_ relativePath: String) throws -> String {
        let url = Self.repoRoot.appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    func testConfigurationValues() {
        let configuration = AppUpdaterSupport.makeConfiguration()
        XCTAssertEqual(configuration.appName, "tRequest")
        XCTAssertEqual(configuration.bundleIdentifier, "io.github.gabinlin1990.trequest")
        XCTAssertEqual(configuration.signingTag, "tRequest-appcast-v1")
        XCTAssertEqual(configuration.publicKeyBase64, "/KUX5CRzkScizdF1GwI97SQ7nJrfpiuXbDhSz2CbqMQ=")
        XCTAssertEqual(configuration.expectedTeamIdentifier, "47P7D42GZW")
        // 默认前缀派生：tRequest.update（lastCheckedAt / installFolderBookmark / preferences.v1）
        XCTAssertEqual(configuration.defaultsKeyPrefix, "tRequest.update")
        XCTAssertEqual(configuration.lastCheckedAtKey, "tRequest.update.lastCheckedAt")
        XCTAssertEqual(configuration.preferencesKey, "tRequest.update.preferences.v1")
        // 发布构建不允许 ad-hoc / http 覆盖
        XCTAssertFalse(configuration.allowInsecureHTTP)
        #if !DEBUG
        XCTAssertFalse(configuration.allowAdHocInstall)
        XCTAssertNil(configuration.debugAppcastOverrideURL)
        XCTAssertNil(configuration.debugReleasesPageOverrideURL)
        #endif
        // AppUpdater 0.2.0：更新替换前停守护（AppWatchdog 的 WatchdogMaintenance：bootout + 清旧主进程标记），
        // 安装 / 回滚失败后回调宿主刷新守护登记状态。
        XCTAssertTrue(configuration.preparesWatchdogForReplacement)
        XCTAssertNotNil(configuration.restoreWatchdogAfterFailedReplacement)
    }

    func testUpdaterConfigurationDefaultsForWatchdogReplacement() {
        // 包默认：preparesWatchdogForReplacement = true；restore 回调默认 nil（tRequest 显式接上）
        let bare = AppUpdaterConfiguration(
            appName: "tRequest",
            bundleIdentifier: "io.github.gabinlin1990.trequest",
            sources: [],
            publicKeyBase64: AppUpdaterSupport.publicKeyBase64
        )
        XCTAssertTrue(bare.preparesWatchdogForReplacement)
        XCTAssertNil(bare.restoreWatchdogAfterFailedReplacement)
        // AppUpdater 0.2.0 的 Package.resolved 锁定（版本 0.2.0 / revision 8e89002…）
        let resolved = try? String(contentsOf: Self.repoRoot.appendingPathComponent("Package.resolved"), encoding: .utf8)
        XCTAssertTrue(resolved?.contains("\"version\" : \"0.2.0\"") ?? false, "AppUpdater 锁到 0.2.0")
        XCTAssertTrue(resolved?.contains("8e890023077140b2d2ec58f52c884bc4c334bde9") ?? false, "AppUpdater 0.2.0 = 8e89002")
    }

    func testSourcesPointToGitHubRepo() {
        let sources = AppUpdaterSupport.makeConfiguration().sources
        XCTAssertEqual(sources, [.github(owner: "gabinlin1990", repo: "tRequest")])
        XCTAssertEqual(sources.first?.kind,
                       .appcast(URL(string: "https://github.com/gabinlin1990/tRequest/releases/latest/download/appcast.json")!))
        XCTAssertEqual(sources.first?.releasesPageURL,
                       URL(string: "https://github.com/gabinlin1990/tRequest/releases/latest")!)
    }

    func testPublicKeyMatchesReleaseScriptAndIsValidEd25519Key() throws {
        let keyFile = try readRepoFile("scripts/appcast-public-key.txt")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(keyFile, AppUpdaterSupport.publicKeyBase64)
        let raw = try XCTUnwrap(Data(base64Encoded: AppUpdaterSupport.publicKeyBase64))
        XCTAssertEqual(raw.count, 32)
        XCTAssertNoThrow(try Curve25519.Signing.PublicKey(rawRepresentation: raw))
    }

    func testSigningTagMatchesReleaseScript() throws {
        let makeRelease = try readRepoFile("scripts/make-release.sh")
        XCTAssertTrue(makeRelease.contains("APPCAST_SIGNING_TAG=\"\(AppUpdaterSupport.signingTag)\""),
                      "scripts/make-release.sh 的 APPCAST_SIGNING_TAG 必须与 AppUpdaterSupport.signingTag 一致")
    }

    func testRepoMatchesReleaseConfig() throws {
        let releaseConf = try readRepoFile("scripts/release.conf")
        let repo = "\(AppUpdaterSupport.githubOwner)/\(AppUpdaterSupport.githubRepo)"
        XCTAssertTrue(releaseConf.contains("REPO=\"\(repo)\""),
                      "scripts/release.conf 的 REPO 必须与更新源 GitHub 仓库一致")
        XCTAssertTrue(releaseConf.contains("GITEE_REPO=\"\""),
                      "当前 Gitee 源未启用（GITEE_REPO 留空）；启用时同步更新 AppUpdaterSupport.sources")
    }

    func testAutoCheckIsDueRespectsPreferences() {
        // 用独立 suite，不碰真实 UserDefaults
        let suiteName = "tRequest.update.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let configuration = AppUpdaterSupport.makeConfiguration(defaults: defaults)
        let session = UpdateSession(configuration: configuration)

        // 默认：偏好未落盘 → 自动提醒开、从未检查过 → 该检查
        XCTAssertFalse(session.loadPreferences().autoRemindersDisabled)
        XCTAssertTrue(session.isAutoCheckDue())
        // 记一次检查 → 24h 内不该再查
        let now = Date()
        session.markChecked(at: now)
        XCTAssertFalse(session.isAutoCheckDue(now: now.addingTimeInterval(3600)))
        XCTAssertTrue(session.isAutoCheckDue(now: now.addingTimeInterval(25 * 3600)))
    }

    /// 启动自动检查更新**默认关**（冷启不联网、不拉起 CFNetwork ~30 MB 驻留）：
    /// 首次运行（偏好快照还没落盘）→ `prepareAutoCheckPreference` 写入「不再提醒 / 不自动检查」并返回 false；
    /// 之后用户在设置里打开 → 偏好落盘 `autoRemindersDisabled = false` → 返回 true，且不再被覆盖。
    func testAutoCheckDefaultsOffOnFirstRunAndRespectsUserChoice() {
        let suiteName = "tRequest.update.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 首次运行：没快照 → 默认关 + 写快照
        XCTAssertFalse(AppUpdaterSupport.prepareAutoCheckPreference(defaults: defaults))
        XCTAssertFalse(AppUpdaterSupport.isAutoCheckEnabled(defaults: defaults))
        let configuration = AppUpdaterSupport.makeConfiguration(defaults: defaults)
        XCTAssertNotNil(defaults.data(forKey: configuration.preferencesKey), "首次运行应落盘默认偏好快照")

        // 再跑一次仍是关，不会反复写
        XCTAssertFalse(AppUpdaterSupport.prepareAutoCheckPreference(defaults: defaults))

        // 用户打开「自动检查更新」→ 下次启动照常自动检查
        AppUpdaterSupport.setAutoCheckEnabled(true, defaults: defaults)
        XCTAssertTrue(AppUpdaterSupport.isAutoCheckEnabled(defaults: defaults))
        XCTAssertTrue(AppUpdaterSupport.prepareAutoCheckPreference(defaults: defaults))

        // 用户关掉 → 又回到不自动检查
        AppUpdaterSupport.setAutoCheckEnabled(false, defaults: defaults)
        XCTAssertFalse(AppUpdaterSupport.isAutoCheckEnabled(defaults: defaults))
        XCTAssertFalse(AppUpdaterSupport.prepareAutoCheckPreference(defaults: defaults))
    }

    /// 用户之前已经打开了自动检查（旧版本留下的偏好快照 `autoRemindersDisabled = false`）→ 不会被默认关覆盖。
    func testAutoCheckExistingUserPreferenceIsPreserved() {
        let suiteName = "tRequest.update.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        AppUpdaterSupport.setAutoCheckEnabled(true, defaults: defaults)
        XCTAssertTrue(AppUpdaterSupport.prepareAutoCheckPreference(defaults: defaults))
        XCTAssertTrue(AppUpdaterSupport.isAutoCheckEnabled(defaults: defaults))
    }

    /// 设置页「更新」区的文案跟随 app 内语言（#111 QA 第三轮：English 下不再残留「自动检查更新 / 检查更新… / 版本」）。
    func testSettingsUpdaterStringsFollowAppLanguage() {
        defer { L10n.setLanguageOverride(.simplifiedChinese) }
        L10n.setLanguageOverride(.simplifiedChinese)
        XCTAssertEqual(AppUpdaterSupport.settingsAutoCheckLabel, "自动检查更新")
        XCTAssertEqual(AppUpdaterSupport.settingsCheckNowTitle, "检查更新…")
        XCTAssertTrue(AppUpdaterSupport.settingsVersionText().hasPrefix("版本 "))

        L10n.setLanguageOverride(.english)
        let english = UpdaterStrings.english
        XCTAssertEqual(AppUpdaterSupport.settingsAutoCheckLabel, english.settingsAutoCheckLabel)
        XCTAssertEqual(AppUpdaterSupport.settingsCheckNowTitle, english.settingsCheckNowButton)
        XCTAssertTrue(AppUpdaterSupport.settingsVersionText().hasPrefix("Version "))
        for text in [AppUpdaterSupport.settingsAutoCheckLabel, AppUpdaterSupport.settingsCheckNowTitle, AppUpdaterSupport.settingsVersionText()] {
            XCTAssertFalse(text.contains("更新") || text.contains("版本"), "英文界面不应残留中文：\(text)")
        }
    }
}
#endif
