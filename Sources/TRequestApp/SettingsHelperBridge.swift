import AppKit
import Foundation
import TRequestCore

/// 主进程侧 settings-helper 的接线（App 层唯一入口）：
/// - 菜单「tRequest → 设置… ⌘,」调 `show(model:)`：按需拉起 helper / 已在跑则发 `show` 激活；
/// - 把 coordinator 的依赖接到真实的 `AppModel` / `TRequestWatchdogController` / `AppUpdaterSupport` / `NSApp`；
/// - 主进程正常退出（`AppDelegate.applicationWillTerminate`）调 `shutdown()`：关掉 helper 的 stdin，helper 读到 EOF 自己退。
///
/// 主进程**不再创建 / 持有设置窗口**（SwiftUI `Settings` 场景已删）；helper 关窗即退出，内存随进程归还。
@MainActor
final class SettingsHelperBridge {
    static let shared = SettingsHelperBridge()

    /// 拉起 / 通信用的 controller（第一次 `show` 时创建，之后一直复用：helper 退出后它自己清状态）。
    private(set) var controller: SettingsHelperController?
    /// 当前主窗口的 `AppModel`（菜单里 `show(model:)` 时记下；弱引用，不延长它的寿命）。
    weak var model: AppModel?

    init() {}

    /// 打开设置窗口（菜单 ⌘,）。没跑就拉起 helper，已在跑就激活已有窗口（不重复拉起）。
    func show(model: AppModel) {
        self.model = model
        if controller == nil {
            controller = SettingsHelperController(
                coordinator: SettingsHelperCoordinator(dependencies: makeDependencies())
            )
        }
        controller?.show()
    }

    /// 主进程退出：关掉 helper 的 stdin（helper EOF 退出，不留孤儿）。之后不再拉起。
    func shutdown() {
        controller?.shutdown()
    }

    /// coordinator 依赖（真实接线）。
    func makeDependencies() -> SettingsHelperCoordinator.Dependencies {
        SettingsHelperCoordinator.Dependencies(
            state: { [weak self] in self?.currentState() ?? .empty },
            applySettingsChange: { [weak self] keys in self?.applySettingsChange(keys: keys) },
            setWatchdogEnabled: { [weak self] enabled in self?.setWatchdogEnabled(enabled) ?? false },
            clearCookies: { [weak self] in self?.model?.clearCookies() ?? 0 },
            checkForUpdates: {
                #if !TREQUEST_STORE
                AppUpdaterSupport.shared.checkForUpdates()
                #endif
            },
            requestQuit: { NSApp.terminate(nil) }
        )
    }

    /// 当前运行时状态快照（推给 helper 的 `state`）。
    func currentState() -> SettingsHelperState {
        var state = SettingsHelperState()
        state.cookieCount = model?.cookieCount ?? 0
        state.hasProject = model?.projectURL != nil
        #if !TREQUEST_STORE
        let watchdog = TRequestWatchdogController.shared
        state.watchdogEnabled = watchdog.enabled
        state.watchdogStatus = watchdog.wireStatus.rawValue
        state.watchdogDetail = watchdog.wireStatusDetail
        state.watchdogPausedRecovered = watchdog.pausedRecoveredAtLaunch
        #endif
        return state
    }

    /// helper 改了偏好（`settingsChanged(keys:)`）：交给主窗口模型重算语言 + 让视图重读 `@AppStorage`。
    func applySettingsChange(keys: [String]) {
        if let model {
            model.applyExternalSettingsChange(keys: keys)
        } else if SettingsHelperChangeEffects.effects(for: keys).reloadLanguage {
            L10n.externalChangeNotification()
        }
    }

    /// helper 切了进程守护开关：走主进程 `TRequestWatchdogController.setEnabled`（包 `WatchdogController` 登记 / 注销 LaunchAgent、写 / 删 running 标记）。
    func setWatchdogEnabled(_ enabled: Bool) -> Bool {
        #if !TREQUEST_STORE
        TRequestWatchdogController.shared.setEnabled(enabled)
        return TRequestWatchdogController.shared.enabled == enabled
        #else
        return false
        #endif
    }
}
