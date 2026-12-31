// store 变体（-D TREQUEST_STORE）：进程守护整块不编译——没有主进程接线、没有 SMAppService 登记、没有设置项。
#if !TREQUEST_STORE
import Foundation
import AppWatchdog
import TRequestCore

/// tRequest 主进程侧的进程守护接线（direct 变体唯一入口）。
///
/// 生命周期 / 状态机 / 文件 IO / LaunchAgent 登记全部在公共包 AppWatchdog 的 `WatchdogController` 里
///（https://github.com/gabinlin1990/AppWatchdog）；本类只是 tRequest 的薄包装：
/// - 用 `TRequestWatchdog.configuration` + 排除 settings-helper 的进程探测构造包控制器；
/// - 把包的 `Status` 映射成 tRequest 的双语文案与 settings-helper 的线上形态（`SettingsWatchdogStatus`）。
///
/// 生命周期（与 #91 等价，见包文档与 `docs/WATCHDOG.md`）：
/// - **启动**：开关开 → 写 running 标记（`~/Library/Application Support/tRequest/watchdog/running.json`）、
///   手动启动清零崩溃计数 / 暂停状态、按登记指纹登记 / 刷新 LaunchAgent；开关关 → 注销 agent、删自己的标记、清状态。
/// - **正常退出**（`applicationWillTerminate` + 包内 `atexit` 兜底）：删自己的标记、清状态、注销 agent；
///   更新替换交接（标记里是另一个主进程 pid 且它在跑）时不注销。
/// - **设置开关**（`setEnabled`）：写偏好 + 即时登记 / 注销 + 写 / 删标记。
/// - **异常退出**（崩溃 / `kill -9`）：走不到清理 → 标记残留 → 守护宽限 3 秒后冷启动主进程。
@MainActor
final class TRequestWatchdogController {
    static let shared = TRequestWatchdogController()

    /// 包控制器（单测可直接断言其状态 / 注入目录与偏好 suite）。
    let controller: AppWatchdog.WatchdogController

    init(
        directory: URL? = nil,
        defaults: UserDefaults = .standard,
        arguments: [String] = CommandLine.arguments,
        installsAtexitHandler: Bool = true,
        registration: WatchdogAgentRegistration? = nil
    ) {
        self.controller = AppWatchdog.WatchdogController(
            configuration: TRequestWatchdog.configuration,
            directory: directory,
            defaults: defaults,
            arguments: arguments,
            installsAtexitHandler: installsAtexitHandler,
            probe: TRequestWatchdog.probe,
            registration: registration
        )
    }

    // MARK: - 状态

    /// 设置开关当前值（默认开）。
    var enabled: Bool { controller.enabled }
    var status: AppWatchdog.WatchdogController.Status { controller.status }
    /// 上次会话因连续异常退出被暂停恢复；本次手动启动 → 已清零并重新启用。
    var pausedRecoveredAtLaunch: Bool { controller.pausedRecoveredAtLaunch }
    var statusText: String { TRequestWatchdog.statusText(for: controller.status) }

    /// 设置窗（`--settings-helper` 子进程）用的线上形态。
    var wireStatus: SettingsWatchdogStatus { TRequestWatchdog.wireStatus(for: controller.status) }
    var wireStatusDetail: String? { TRequestWatchdog.wireStatusDetail(for: controller.status) }

    // MARK: - 生命周期

    func applicationDidFinishLaunching() { controller.applicationDidFinishLaunching() }
    func applicationWillTerminate() { controller.applicationWillTerminate() }
    func setEnabled(_ newValue: Bool) { controller.setEnabled(newValue) }
    func refreshRegistrationStatus() { controller.refreshRegistrationStatus() }
}
#endif
