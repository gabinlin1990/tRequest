import Foundation
import AppKit
import AppUpdaterCore
import AppUpdaterUI

/// AppUpdater 在 tRequest 里的唯一接入点：配置、全局控制器、启动后的自动检查。
///
/// 更新逻辑与弹窗都在 AppUpdater 包里（https://github.com/gabinlin1990/AppUpdater），这里只放 tRequest 自己的配置值。
/// 这些值必须和发版脚本保持一致（`Tests/TRequestAppTests/UpdaterConfigTests.swift` 会对照脚本文件校验）：
/// - 签名域标签 `tRequest-appcast-v1`：`scripts/make-release.sh` 的 `APPCAST_SIGNING_TAG`
/// - Ed25519 公钥：`scripts/appcast-public-key.txt`（私钥只在发版机 `~/.config/trequest/appcast-signing-key`）
/// - 更新源：GitHub `gabinlin1990/tRequest`（`scripts/release.conf` 的 `REPO`）；Gitee 镜像暂不启用（`GITEE_REPO` 留空）
/// - 签名 Team `47P7D42GZW`：发布包用 Apple Development 签名（`scripts/make-release.sh`）
@MainActor
enum AppUpdaterSupport {
    static let appName = "tRequest"
    static let bundleIdentifier = "io.github.gabinlin1990.trequest"
    static let signingTag = "tRequest-appcast-v1"
    static let publicKeyBase64 = "/KUX5CRzkScizdF1GwI97SQ7nJrfpiuXbDhSz2CbqMQ="
    static let expectedTeamIdentifier = "47P7D42GZW"
    static let githubOwner = "gabinlin1990"
    static let githubRepo = "tRequest"
    /// 启动后延迟多久做自动检查（秒）；「24 小时内最多自动查一次」由 AppUpdater 的时间戳 / 偏好管。
    static let autoCheckDelay: TimeInterval = 1.5

    /// 更新检查源：GitHub Releases（`releases/latest/download/appcast.json`）。Gitee 修复留待有镜像后再加。
    static var sources: [UpdateCheckSource] {
        [.github(owner: githubOwner, repo: githubRepo)]
    }

    /// 纯配置（单测可直接调；不创建控制器、不联网、不弹窗）。
    static func makeConfiguration(defaults: UserDefaults = .standard) -> AppUpdaterConfiguration {
        var configuration = AppUpdaterConfiguration(
            appName: appName,
            bundleIdentifier: bundleIdentifier,
            sources: sources,
            publicKeyBase64: publicKeyBase64,
            signingTag: signingTag,
            defaults: defaults,
            expectedTeamIdentifier: expectedTeamIdentifier
        )
        #if DEBUG
        // 仅本地调试构建（build-app.sh 出来的 ad-hoc 包没有 Team ID）：允许安装同样 ad-hoc 的新包
        // （仍要求签名有效 + bundle id 一致）。Release 保持默认 false（fail-closed）。
        configuration.allowAdHocInstall = true
        // 仅 DEBUG：可用 `-TREQUESTAppcastURL http://127.0.0.1:.../appcast.json` 指到本机假更新源
        //（只认回环地址）；Release 里这两个键连读都不读。
        configuration.debugAppcastOverrideURL = loopbackOverrideURL(key: "TREQUESTAppcastURL")
        configuration.debugReleasesPageOverrideURL = loopbackOverrideURL(key: "TREQUESTReleasesPageURL")
        #endif
        return configuration
    }

    /// 全局唯一的更新器（菜单「检查更新…」、设置页、启动自动检查共用同一个实例）。
    /// 懒加载：`--self-test` 在 App 启动前就 exit，不会碰到这里。
    static let shared: UpdaterController = UpdaterController(configuration: makeConfiguration())

    /// 启动后延迟 1.5 秒自动检查（照 tShot）：距上次检查不足 24h 不查；设置里关了「自动检查更新」
    /// 或点过「不再提醒」时跳过；没新版 / 失败都静默。手动「检查更新…」不受影响。
    static func scheduleAutoCheckAfterLaunch() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(autoCheckDelay * 1_000_000_000))
            shared.autoCheckIfDue()
        }
    }

    #if DEBUG
    /// 只认回环地址 + http(s)（与 tShot 的调试覆盖同一限制）。
    private static func loopbackOverrideURL(key: String) -> URL? {
        guard let raw = UserDefaults.standard.string(forKey: key)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty, let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost" || host == "::1" else { return nil }
        return url
    }
    #endif
}
