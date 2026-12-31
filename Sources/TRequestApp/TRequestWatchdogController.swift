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
/// - **启动**：分成两段（2026-12-31 r5：把同步 XPC 挪出启动关键路径）——
///   第一段在 `applicationDidFinishLaunching` 同步只写 running 标记（`~/Library/Application Support/tRequest/watchdog/running.json`）；
///   第二段在首帧之后（主窗口变成 key 或 0.5 s 保底，`WatchdogRegistrationDeferral`）跑包控制器的完整启动：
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

    /// 完整启动（写 running 标记 + 清崩溃状态 + 按指纹登记 / 刷新 LaunchAgent + 更新 `status`）。
    /// 冷启路径上拆成两段调（见下 `writeRunningMarkerBeforeFirstFrame` / `finishLaunchingRegistration`）：
    /// 这里保留完整版本（单测 / 其它入口直接调）。
    func applicationDidFinishLaunching() { controller.applicationDidFinishLaunching() }
    func applicationWillTerminate() { controller.applicationWillTerminate() }
    func setEnabled(_ newValue: Bool) { controller.setEnabled(newValue) }
    func refreshRegistrationStatus() { controller.refreshRegistrationStatus() }

    // MARK: - 启动两段（先标记、登记延后）

    /// 启动关键路径第一段（`AppDelegate.applicationDidFinishLaunching` 里**同步**调，不碰 SMAppService）：
    /// 只写 running 标记（一次原子文件写，~1 ms）。这样窗口还没出现进程就被 kill -9 / 崩溃时，
    /// 守护照样凭标记恢复。
    ///
    /// 开关关 / 非打包 .app（unsupported）→ 什么都不做（返回 false）。
    /// 崩溃计数 / 暂停状态这里不碰（清零在第二段，等包控制器的完整逻辑判「手动启动 / 守护拉起」）。
    @discardableResult
    func writeRunningMarkerBeforeFirstFrame() -> Bool {
        guard controller.enabled, controller.isSupported else { return false }
        do {
            try WatchdogStore.writeMarker(
                pid: getpid(),
                startedAt: Date().timeIntervalSince1970,
                version: AppWatchdog.WatchdogController.bundleVersion(),
                in: controller.directory
            )
            return true
        } catch {
            TRequestWatchdog.logger.error("watchdog: 写 running 标记失败：\(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// 启动关键路径第二段（首帧之后、空闲时调；调度见 `WatchdogRegistrationDeferral`）：
    /// 走包控制器的完整 `applicationDidFinishLaunching()` —— 读 / 清崩溃状态（手动启动清零、记
    /// `pausedRecoveredAtLaunch`）、写标记（幂等）、按指纹登记 / 刷新 LaunchAgent（同步 XPC，实测 20–45 ms，
    /// 重建后首次登记 ~45 ms）、更新 `status`。
    ///
    /// 为什么延后：`SMAppService.agent` 登记 / 状态刷新会挡住 `applicationDidFinishLaunching` 返回、直接加在
    /// 「冷启 → 窗口出现」的 RT 上（2026-12-31 r5 打点）；登记不参与首帧绘制，挪到窗口出现之后对功能无影响
    ///（标记第一段已经写了，守护恢复语义不变）。
    func finishLaunchingRegistration() { controller.applicationDidFinishLaunching() }
}

/// 启动时把守护登记（`SMAppService` XPC）从关键路径挪到「首帧之后」的调度器（纯逻辑，可单测）。
///
/// 两个触发源谁先到谁触发、**只触发一次**：
/// - 主窗口变成 key（`windowDidBecomeKey()`，首帧已在屏幕上）；
/// - 保底计时器到点（`fallbackTimerFired()`，主窗口没变成 key 时——例如后台启动 / 无窗口）。
@MainActor
final class WatchdogRegistrationDeferral {
    private var action: (() -> Void)?
    /// 动作已执行过（幂等保护）。
    private(set) var hasRun = false

    init(_ action: @escaping () -> Void) { self.action = action }

    func windowDidBecomeKey() { runIfNeeded() }
    func fallbackTimerFired() { runIfNeeded() }

    private func runIfNeeded() {
        guard !hasRun else { return }
        hasRun = true
        let action = self.action
        self.action = nil
        action?()
    }
}
#endif
