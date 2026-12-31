// store 变体（-D TREQUEST_STORE）：更新器整块不参与编译——不 import AppUpdater，二进制里没有更新入口
// （菜单「检查更新…」/ 启动自动检查 / 设置「更新」区都不存在，见 TRequestApp.swift / AppWindows.swift 的 `#if !TREQUEST_STORE`）。
#if !TREQUEST_STORE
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
    /// 启动后延迟多久做自动检查（秒，仅当用户打开了「自动检查更新」才会排这一枪）；
    /// 「24 小时内最多自动查一次」由 AppUpdater 的时间戳 / 偏好管。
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
        // AppUpdater 0.2.0：更新替换前停掉目标 App 的进程守护（AppWatchdog 的 WatchdogMaintenance：
        // best-effort `launchctl bootout` + 清旧主进程的 running 标记，state.json 不碰）——与 install.sh 语义一致。
        configuration.preparesWatchdogForReplacement = true
        // 安装 / 替换失败（含自动回滚成功、旧版继续运行）后重新登记守护 + 刷新状态。
        configuration.restoreWatchdogAfterFailedReplacement = {
            Task { @MainActor in
                TRequestWatchdogController.shared.refreshRegistrationStatus()
            }
        }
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

    /// 启动时是否该自动检查更新（**默认关**，见 `prepareAutoCheckPreference`）。
    ///
    /// 为什么默认关（2026-12-31 基准 `93a9800`，docs/bench/REPORT-20261231.md §4.1）：
    /// 启动后 1.5 s 的自动检查会让进程第一次初始化 CFNetwork / URLSession，带来约 **+30 MB**
    /// 的驻留（实测冷启 43 MB → 74 MB，且请求走系统代理时会挂住十几秒不回落），冷启空载直接超 70 MB 硬线；
    /// 而这只是一次检查更新的后台动作，不该由「启动」替用户发起。
    ///
    /// 现在改为**首次运行默认写入「不再提醒（= 不做自动检查）」偏好**、启动路径完全不联网；
    /// 用户在设置里打开「自动检查更新」后照旧（延迟 `autoCheckDelay` 秒、24 小时内最多一次），
    /// 菜单「检查更新…」随时可手动查。AppUpdater 每次抓取结束都会 `finishTasksAndInvalidate()`，
    /// 这里不用再补 invalidate；CFNetwork 的 ~30 MB 是进程首次用网络的固定成本，延迟/收尾都还不回去。
    ///
    /// 返回值只给单测用：返回「确保默认偏好之后，是否允许启动自动检查」。
    @discardableResult
    static func prepareAutoCheckPreference(defaults: UserDefaults = .standard) -> Bool {
        let configuration = makeConfiguration(defaults: defaults)
        // 偏好快照还没落盘 = 首次运行 / 老版本升级上来 → 默认关闭自动检查。
        if defaults.data(forKey: configuration.preferencesKey) == nil {
            var preferences = UpdatePreferencesStore.load(defaults: defaults, key: configuration.preferencesKey)
            preferences.autoRemindersDisabled = true
            UpdatePreferencesStore.save(preferences, defaults: defaults, key: configuration.preferencesKey)
        }
        return !UpdatePreferencesStore.load(defaults: defaults, key: configuration.preferencesKey).autoRemindersDisabled
    }

    /// 设置页开关的当前值（= 自动检查更新是否打开；与 `prepareAutoCheckPreference` 同一份偏好）。
    static func isAutoCheckEnabled(defaults: UserDefaults = .standard) -> Bool {
        let configuration = makeConfiguration(defaults: defaults)
        return !UpdatePreferencesStore.load(defaults: defaults, key: configuration.preferencesKey).autoRemindersDisabled
    }

    /// 设置页开关写入（同时更新 AppUpdater 的偏好：关掉 = 「不再提醒」，手动「检查更新…」仍可用）。
    static func setAutoCheckEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        let configuration = makeConfiguration(defaults: defaults)
        var preferences = UpdatePreferencesStore.load(defaults: defaults, key: configuration.preferencesKey)
        preferences.autoRemindersDisabled = !enabled
        UpdatePreferencesStore.save(preferences, defaults: defaults, key: configuration.preferencesKey)
    }

    /// 自动检查开关在 UserDefaults 里的键（`settings-helper` 改完后随 `settingsChanged` 报给主进程）。
    static func autoCheckPreferencesKey(defaults: UserDefaults = .standard) -> String {
        makeConfiguration(defaults: defaults).preferencesKey
    }

    /// 设置页「更新」区的文案与版本文案（与原先 `UpdaterSettingsModel` 显示的一致）。
    ///
    /// `settings-helper` 子进程不能创建 `UpdaterController`（更新面板属于主进程）→ 只取纯文案 / 纯格式化：
    /// 文案跟随 app 内语言（`L10n.isChinese`）：中文用 `UpdaterStrings()`，英文用 `UpdaterStrings.english`；
    /// 版本号读 `makeConfiguration()` 的当前版本 + Info.plist 构建号。
    static var settingsStrings: UpdaterStrings { L10n.isChinese ? UpdaterStrings() : .english }
    static var settingsAutoCheckLabel: String { settingsStrings.settingsAutoCheckLabel }
    static var settingsCheckNowTitle: String { settingsStrings.settingsCheckNowButton }

    static func settingsVersionText(bundle: Bundle = .main) -> String {
        let strings = settingsStrings
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-"
        return strings.format(strings.settingsVersionFormat, [makeConfiguration().currentVersionProvider(), build])
    }

    /// 启动后延迟 `autoCheckDelay` 秒自动检查更新：仅当用户在设置里打开了「自动检查更新」才排这一枪
    /// （默认关 → 冷启不联网，见 `prepareAutoCheckPreference`）。距上次检查不足 24h、点过「不再提醒」
    /// 都由 AppUpdater 的 `autoCheckIfDue()` 再判一次；没新版 / 失败都静默。手动「检查更新…」不受影响。
    static func scheduleAutoCheckAfterLaunch() {
        let enabled = prepareAutoCheckPreference()
        guard enabled else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(autoCheckDelay * 1_000_000_000))
            guard isAutoCheckEnabled() else { return }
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
#endif
