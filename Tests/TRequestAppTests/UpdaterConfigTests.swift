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
}
