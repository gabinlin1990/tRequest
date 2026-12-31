// store 变体（-D TREQUEST_STORE）：进程守护整块不编译——没有 agent 模式、没有 LaunchAgent、没有设置项。
// （与更新器同等待遇：store 变体只有 App Store 的沙盒 / 无自更新，不注册后台 LaunchAgent。）
#if !TREQUEST_STORE
import Foundation
import os
import AppWatchdog
import TRequestCore

/// tRequest 的进程守护配置与包接线（direct 变体）。
///
/// 守护的判定 / 状态文件 / LaunchAgent 登记 / 同二进制 watchdog 循环都在公共包
/// [AppWatchdog](https://github.com/gabinlin1990/AppWatchdog) 里；这里只放 tRequest 自己的值：
/// - 配置（`WatchdogConfiguration`）：bundle id / 可执行名 / 沿用旧目录名 `tRequest` / 恒定 3 秒宽限（`backoffSequence: []`，
///   与 #91 行为等价）→ 派生 label `io.github.gabinlin1990.trequest.watchdog`、plist 名、
///   环境变量键 `TREQUEST_WATCHDOG_AGENT`、偏好键 `crashWatchdogEnabled` /
///   `crashWatchdog.registeredBundleFingerprint`（与 #91 / install.sh 完全一致）；
/// - 进程探测（`probe`）：排除 `--settings-helper` 子进程（它与主进程同二进制同路径）；
/// - 守护入口（`agentShouldRun` / `runAgentAndExit`）：`TRequestLauncher.main()` 最前面拦截；
/// - 状态文案与设置 helper 的线上形态（`SettingsWatchdogStatus`）。
enum TRequestWatchdog {
    /// 守护配置值（全部派生字段走包默认规则，只在必要时显式传）。
    static let configuration = WatchdogConfiguration(
        bundleIdentifier: AppVariant.bundleIdentifier,
        executableName: "tRequest",
        applicationSupportSubdirectory: AppVariant.directApplicationSupportSubdirectory,
        relaunchGrace: 3.0,
        backoffSequence: []
    )

    static var label: String { configuration.label }
    static var plistName: String { configuration.plistName }
    static var plistRelativePathInBundle: String { configuration.plistRelativePathInBundle }
    /// 仓库里的 plist 源文件（由 AppWatchdog 的 `Scripts/render-watchdog-plist.sh` 渲染，打包脚本拷进 bundle）。
    static var plistSourcePath: String { "Config/\(configuration.plistName)" }
    static var bundleProgramRelativePath: String { configuration.bundleProgramRelativePath }
    static var agentEnvironmentKey: String { configuration.agentEnvironmentKey }
    static var agentEnvironmentValue: String { configuration.agentEnvironmentValue }
    static var relaunchArgument: String { configuration.relaunchArgument }
    static var enabledDefaultsKey: String { configuration.enabledDefaultsKey }
    static var registeredFingerprintDefaultsKey: String { configuration.registeredFingerprintDefaultsKey }

    static let logger = Logger(subsystem: configuration.bundleIdentifier, category: configuration.logCategory)

    /// 守护循环 / 主进程退出判断共用的进程探测：主进程同路径的 `--settings-helper` 子进程不算主进程在跑。
    static let probe = WatchdogProcessProbing(
        executablePath: { AppWatchdog.WatchdogProcessProbe.executablePath(of: $0) },
        isRunning: { path, excludedPid, hintPid in
            TRequestWatchdogProbe.isMainProcessRunning(
                executablePath: path,
                excluding: excludedPid,
                hintPid: hintPid,
                helperFlag: SettingsHelperProtocol.flag
            )
        },
        isAlive: { AppWatchdog.WatchdogProcessProbe.isAlive(pid: $0) }
    )

    /// 是否以守护（agent）模式运行（`SMAppService.agent` 的 plist 里注入的环境变量 + 不带拉起参数）。
    static func agentShouldRun(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = CommandLine.arguments
    ) -> Bool {
        WatchdogAgent.shouldRun(configuration: configuration, environment: environment, arguments: arguments)
    }

    /// 跑守护循环（永不返回；进程被 launchd / `unregister` / `launchctl bootout` 结束时由系统杀掉）。
    /// 用包的 `WatchdogLoop`，钩子注入 tRequest 的进程探测（排除 settings-helper）与统一日志。
    static func runAgentAndExit() -> Never {
        let hooks = WatchdogLoopHooks(
            probe: probe,
            log: { message in logger.notice("\(message, privacy: .public)") }
        )
        WatchdogAgent(configuration: configuration).makeLoop(hooks: hooks).runForever()
    }

    // MARK: - 状态文案（包内不带文案，全部归宿主）

    /// 设置页 / 诊断用状态文案（双语）。
    static func statusText(for status: AppWatchdog.WatchdogController.Status) -> String {
        switch status {
        case .unsupported:
            return L10n.t("当前构建不支持（需为打包后的 .app）", "Not available in this build (needs a packaged .app)")
        case .disabled:
            return L10n.t("已关闭", "Off")
        case .enabled:
            return L10n.t("运行中（系统后台已登记）", "Active (registered with the system)")
        case .requiresApproval:
            return L10n.t(
                "需在「系统设置 → 通用 → 登录项与扩展」允许 tRequest 在后台运行",
                "Allow tRequest to run in the background in System Settings → General → Login Items & Extensions"
            )
        case .notRegistered:
            return L10n.t("未登记", "Not registered")
        case .failed(let message):
            return L10n.t("登记失败：\(message)", "Registration failed: \(message)")
        }
    }

    /// 设置窗（跑在 `--settings-helper` 子进程里）用的线上形态。
    static func wireStatus(for status: AppWatchdog.WatchdogController.Status) -> SettingsWatchdogStatus {
        switch status {
        case .unsupported: return .unsupported
        case .disabled: return .disabled
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .notRegistered
        case .failed: return .failed
        }
    }

    /// `.failed` 的失败详情（其它状态 nil）。
    static func wireStatusDetail(for status: AppWatchdog.WatchdogController.Status) -> String? {
        if case .failed(let message) = status { return message }
        return nil
    }
}
#endif
