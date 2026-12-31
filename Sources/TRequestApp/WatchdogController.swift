// store 变体（-D TREQUEST_STORE）：进程守护整块不编译——没有主进程接线、没有 SMAppService 登记、没有设置项。
#if !TREQUEST_STORE
import Foundation
import AppKit
import Combine
import ServiceManagement
import os
import TRequestCore

/// 主进程侧的进程守护接线（direct 变体唯一）。
///
/// 生命周期（详见 `docs/WATCHDOG.md`）：
/// - **启动**（`AppDelegate.applicationDidFinishLaunching`）：开关开 → 写 running 标记（`running.json`，pid/startedAt/version）、
///   手动启动时清零崩溃计数与暂停状态、按版本登记 / 刷新 LaunchAgent（`SMAppService.agent`）。
///   开关关 → 注销 agent、删自己的标记。
/// - **正常退出**（`AppDelegate.applicationWillTerminate` + `atexit` 兜底）：删自己的 running 标记（守护看到没有标记 =
///   正常退出，不拉起）；注销 agent。更新替换时新版可能已经在跑（同可执行路径）→ 不注销（交给新版），标记按 pid 只删自己的。
/// - **设置开关**（`setEnabled`）：即时写偏好 + 登记 / 注销。
/// - **异常退出**（崩溃 / `kill -9`）：上面两条都不执行 → 标记残留 → 守护（`WatchdogAgent`）宽限期后冷启动主进程。
///
/// 状态与判定在 `TRequestCore/App/ProcessWatchdog.swift`；测试 runner / 裸可执行文件（非 .app）里
/// `WatchdogAgentRegistration.isSupported == false`，所有 SMAppService 调用都会跳过。
@MainActor
final class WatchdogController: ObservableObject {
    /// 设置页显示的状态。
    enum Status: Equatable {
        /// 当前构建不支持（非 .app / bundle 内无 LaunchAgent plist）。
        case unsupported
        /// 设置里关了。
        case disabled
        /// 已登记并运行中。
        case enabled
        /// 用户在系统设置 → 登录项与扩展 里关了后台运行。
        case requiresApproval
        /// 已打开但还没登记（极少见：登记前/失败后）。
        case notRegistered
        case failed(String)
    }

    static let shared = WatchdogController()

    let directory: URL
    private let defaults: UserDefaults
    private let arguments: [String]
    private let installsAtexitHandler: Bool

    /// 设置开关当前值（默认开：缺键按开，见 `WatchdogPreferences.isEnabled`）。
    @Published private(set) var enabled: Bool
    @Published private(set) var status: Status = .unsupported
    /// 上次会话因连续异常退出被暂停恢复；**本次是手动启动** → 已清零并重新启用（设置页给一句说明）。
    @Published private(set) var pausedRecoveredAtLaunch = false

    var statusText: String { Self.statusText(for: status) }

    init(
        directory: URL = WatchdogStore.defaultDirectory(),
        defaults: UserDefaults = .standard,
        arguments: [String] = CommandLine.arguments,
        installsAtexitHandler: Bool = true
    ) {
        self.directory = directory
        self.defaults = defaults
        self.arguments = arguments
        self.installsAtexitHandler = installsAtexitHandler
        self.enabled = WatchdogPreferences.isEnabled(defaults: defaults)
        self.status = AppVariant.supportsProcessWatchdog ? (enabled ? .notRegistered : .disabled) : .unsupported
    }

    // MARK: - 生命周期

    /// 启动完成（`AppDelegate.applicationDidFinishLaunching`）。
    func applicationDidFinishLaunching() {
        enabled = WatchdogPreferences.isEnabled(defaults: defaults)
        guard AppVariant.supportsProcessWatchdog else {
            status = .unsupported
            return
        }
        guard enabled else {
            // 关着：确保没有残留（上次开着时的 agent / 标记 / 计数）。
            WatchdogAgentRegistration.unregisterQuietly(defaults: defaults)
            WatchdogStore.removeMarkerIfOwned(by: getpid(), in: directory)
            WatchdogStore.clearState(in: directory)
            status = .disabled
            return
        }
        // 是不是守护拉起的：带 `--watchdog-relaunch` = 保留崩溃计数（否则崩溃循环保护失效）；
        // 手动启动（Finder / open / 命令行）= 清零计数与暂停状态。
        if !arguments.contains(WatchdogConstants.relaunchArgument) {
            let previous = WatchdogStore.readState(in: directory)
            pausedRecoveredAtLaunch = previous.paused
            WatchdogStore.clearState(in: directory)
        }
        installAtexitHandlerIfNeeded()
        do {
            try WatchdogStore.writeMarker(
                pid: getpid(),
                startedAt: Date().timeIntervalSince1970,
                version: Self.bundleVersion(),
                in: directory
            )
        } catch {
            WatchdogAgent.logger.error("watchdog: 写 running 标记失败：\(error.localizedDescription, privacy: .public)")
        }
        refreshRegistrationStatus()
    }

    /// 正常退出（`AppDelegate.applicationWillTerminate`）。异常退出（崩溃 / kill -9）走不到这里 → 标记残留 → 被拉起。
    func applicationWillTerminate() {
        guard AppVariant.supportsProcessWatchdog, enabled else { return }
        // 只删自己的标记：更新替换时新版可能已经把自己的 pid 写进同一个标记文件。
        WatchdogStore.removeMarkerIfOwned(by: getpid(), in: directory)
        // 正常退出清掉崩溃计数 / 暂停状态（上次异常退出已经是过去式；下次启动从头算）。
        WatchdogStore.clearState(in: directory)
        // 更新替换：新版已经在跑并接管了 agent → 旧版退出别注销掉它。
        // 判据 = 标记文件里是**另一个**主进程的 pid（新版启动时会把它的 pid 写进同一个标记文件）且那个进程确实在跑
        // （同可执行路径校验）。不能直接扫「同路径的别的进程」——守护（agent）本身就是同路径的进程，会被误当成新版。
        let remaining = WatchdogStore.readMarker(in: directory)
        if WatchdogPolicy.isHandoffToAnotherInstance(ownPid: getpid(), marker: remaining) {
            let selfPath = WatchdogProcessProbe.executablePath(of: getpid()) ?? ""
            if !selfPath.isEmpty,
               WatchdogProcessProbe.isRunning(executablePath: selfPath, excluding: getpid(), hintPid: remaining?.pid) {
                return
            }
        }
        WatchdogAgentRegistration.unregisterQuietly(defaults: defaults)
    }

    // MARK: - 设置开关

    /// 设置页开关切换（写偏好 + 即时登记 / 注销）。
    func setEnabled(_ newValue: Bool) {
        guard newValue != enabled else { return }
        enabled = newValue
        WatchdogPreferences.setEnabled(newValue, defaults: defaults)
        guard AppVariant.supportsProcessWatchdog else {
            status = .unsupported
            return
        }
        if newValue {
            pausedRecoveredAtLaunch = false
            installAtexitHandlerIfNeeded()
            do {
                try WatchdogStore.writeMarker(
                    pid: getpid(),
                    startedAt: Date().timeIntervalSince1970,
                    version: Self.bundleVersion(),
                    in: directory
                )
            } catch {
                WatchdogAgent.logger.error("watchdog: 写 running 标记失败：\(error.localizedDescription, privacy: .public)")
            }
        } else {
            WatchdogAgentRegistration.unregisterQuietly(defaults: defaults)
            WatchdogStore.removeMarkerIfOwned(by: getpid(), in: directory)
            WatchdogStore.clearState(in: directory)
            pausedRecoveredAtLaunch = false
        }
        refreshRegistrationStatus()
    }

    /// 按当前开关与登记状态刷新 `status`（登记 / 版本变化时重新登记）。
    func refreshRegistrationStatus() {
        guard AppVariant.supportsProcessWatchdog else {
            status = .unsupported
            return
        }
        guard enabled else {
            status = .disabled
            return
        }
        guard WatchdogAgentRegistration.isSupported else {
            status = .unsupported
            return
        }
        switch WatchdogAgentRegistration.ensureRegistered(fingerprint: Self.registrationFingerprint(), defaults: defaults) {
        case .registered, .alreadyRegistered:
            status = .enabled
        case .requiresApproval:
            status = .requiresApproval
        case .unsupported:
            status = .unsupported
        case .failed(let message):
            status = .failed(message)
        }
    }

    // MARK: - 文案

    static func statusText(for status: Status) -> String {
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
    var wireStatus: SettingsWatchdogStatus {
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
    var wireStatusDetail: String? {
        if case .failed(let message) = status { return message }
        return nil
    }

    static func bundleVersion(bundle: Bundle = .main) -> String {
        let short = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return "\(short) (\(build))"
    }

    /// 登记指纹：bundle 版本 + 主可执行文件大小 + 修改时间（秒）。
    /// 更新替换（版本变）或本地重新构建（版本没变但二进制变了）都会让指纹变 → LaunchAgent 重新登记。
    static func registrationFingerprint(bundle: Bundle = .main) -> String {
        let executable = bundle.executableURL
        let attributes = executable.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path) }
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let modified = Int((attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        return "\(bundleVersion(bundle: bundle))|\(size)|\(modified)"
    }

    // MARK: - atexit 兜底

    /// `atexit` 只接受无捕获的 C 函数指针：清理需要的信息放文件级全局（只在主线程启动时写一次）。
    private func installAtexitHandlerIfNeeded() {
        guard installsAtexitHandler, watchdogAtexitDirectoryPath == nil else { return }
        watchdogAtexitDirectoryPath = directory.path
        watchdogAtexitOwnPid = getpid()
        atexit(watchdogAtexitCleanup)
    }
}

/// `atexit` 回调：删自己的 running 标记（覆盖不走 `applicationWillTerminate` 的裸 `exit(0)` 退出路径，
/// 例如更新器在 AppTranslocation 只读副本里退出——不删标记的话守护会误判为异常退出）。
private nonisolated(unsafe) var watchdogAtexitDirectoryPath: String?
private nonisolated(unsafe) var watchdogAtexitOwnPid: Int32 = 0

private func watchdogAtexitCleanup() {
    guard let path = watchdogAtexitDirectoryPath else { return }
    WatchdogStore.removeMarkerIfOwned(by: watchdogAtexitOwnPid, in: URL(fileURLWithPath: path, isDirectory: true))
}

/// `SMAppService.agent` 封装：bundle 内 LaunchAgent 的登记 / 注销 / 版本变化重登记。
///
/// Apple 文档：app 更新了 plist 或可执行文件后必须重新登记（建议先注销再登记），否则 agent 可能不再启动 →
/// 这里按 `WatchdogConstants.registeredFingerprintDefaultsKey` 记的登记指纹判断（版本 + 可执行文件大小 / 修改时间），
/// 指纹变了就 `unregister → register`（也覆盖本地重新构建同版本二进制的情况；
/// 实测 ad-hoc 包二进制一换旧登记就拉起失败 `EX_CONFIG 78`）。
enum WatchdogAgentRegistration {
    enum Outcome: Equatable {
        case registered
        case alreadyRegistered
        case requiresApproval
        case unsupported
        case failed(String)
    }

    /// 只有打包成 .app 且 bundle 内有 `Contents/Library/LaunchAgents/<label>.plist` 才可能登记
    /// （`SMAppService.agent` 硬性要求；测试 runner / 裸可执行文件 / store 变体都返回 false）。
    static var isSupported: Bool {
        guard AppVariant.supportsProcessWatchdog else { return false }
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app" else { return false }
        return FileManager.default.fileExists(
            atPath: bundleURL.appendingPathComponent(WatchdogConstants.plistRelativePathInBundle).path
        )
    }

    /// 确保 agent 已按当前版本登记；已登记且版本一致 → 不重复登记（`.alreadyRegistered`）。
    static func ensureRegistered(fingerprint: String, defaults: UserDefaults = .standard) -> Outcome {
        guard isSupported else { return .unsupported }
        let service = SMAppService.agent(plistName: WatchdogConstants.plistName)
        let recordedFingerprint = defaults.string(forKey: WatchdogConstants.registeredFingerprintDefaultsKey)
        switch service.status {
        case .enabled:
            if recordedFingerprint == fingerprint { return .alreadyRegistered }
            // 更新替换 / 重新构建后 bundle 内 plist 或可执行文件变了：先注销再重新登记，否则 launchd 可能还指着旧二进制。
            try? service.unregister()
            return register(service, fingerprint: fingerprint, defaults: defaults)
        case .notRegistered, .notFound:
            return register(service, fingerprint: fingerprint, defaults: defaults)
        case .requiresApproval:
            return .requiresApproval
        @unknown default:
            return .requiresApproval
        }
    }

    /// 注销 agent（正在运行会被系统停掉）；不抛错。同时清掉记录的登记版本。
    static func unregisterQuietly(defaults: UserDefaults = .standard) {
        guard isSupported else { return }
        let service = SMAppService.agent(plistName: WatchdogConstants.plistName)
        if service.status != .notRegistered {
            try? service.unregister()
        }
        defaults.removeObject(forKey: WatchdogConstants.registeredFingerprintDefaultsKey)
    }

    private static func register(_ service: SMAppService, fingerprint: String, defaults: UserDefaults) -> Outcome {
        do {
            try service.register()
            defaults.set(fingerprint, forKey: WatchdogConstants.registeredFingerprintDefaultsKey)
            return .registered
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
#endif
