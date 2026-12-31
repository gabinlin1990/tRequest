import Foundation
import os
import AppHelper
import TRequestCore

/// 主进程对一条 helper `event` 的处理结果。
struct SettingsHelperReaction: Equatable {
    /// 要回给 helper 的 `response`（event 带了 requestID 才有）。
    var reply: SettingsHelperMessage? = nil
    /// 非 nil → 再给 helper 推一份新的运行时状态（`state` 命令）。
    var state: SettingsHelperState? = nil

    static let none = SettingsHelperReaction()
}

/// 主进程侧的事件处理（可单测：依赖全是闭包，不碰 AppKit / Process）。
///
/// 收到的 helper 事件 → 调主进程做的事 + 回什么：
/// - `ready` → 推一份 `state`（当前项目 Cookie 数 / 守护状态）；
/// - `closed` → 什么都不做（controller 的进程退出路径负责清状态）；
/// - `settingsChanged(keys)` → `applySettingsChange(keys)`（语言重算等）；
/// - `setWatchdog(enabled)` → `setWatchdogEnabled(enabled)`（主进程的守护控制器 `setEnabled`：登记 / 注销 agent）→ 回 `response` + 推新 `state`；
/// - `clearCookies` → `clearCookies()`（`AppModel.clearCookies()`）→ 回 `response(removedCookies:)` + 推新 `state`；
/// - `checkForUpdates` → `checkForUpdates()`（主进程的更新器；store 变体为 nil）；
/// - `requestQuit` → `requestQuit()`（`NSApp.terminate`，走正常退出：清 watchdog 标记 / 注销 agent）。
@MainActor
final class SettingsHelperCoordinator {
    struct Dependencies {
        /// 当前运行时状态快照（主进程拥有）。
        var state: () -> SettingsHelperState
        /// helper 改了偏好：`keys` = 改动的 UserDefaults 键（见 `SettingsHelperKeys`）。
        var applySettingsChange: ([String]) -> Void
        /// 切进程守护开关（nil = 该变体没有守护，store）。返回是否成功。
        var setWatchdogEnabled: ((Bool) -> Bool)? = nil
        /// 清空当前项目 Cookie，返回清掉多少条。
        var clearCookies: () -> Int
        /// 手动检查更新（nil = store 变体没有更新器）。
        var checkForUpdates: (() -> Void)? = nil
        /// 正常退出主进程（helper 里按了 ⌘Q）。
        var requestQuit: () -> Void
    }

    let dependencies: Dependencies

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    /// 处理一条 helper 事件。没有 `event` 的消息（命令 / 空消息）一律忽略。
    func handle(_ message: SettingsHelperMessage) -> SettingsHelperReaction {
        guard let event = message.event else { return .none }
        switch event {
        case .ready:
            return SettingsHelperReaction(reply: nil, state: dependencies.state())
        case .closed:
            return .none
        case .settingsChanged:
            dependencies.applySettingsChange(message.keys ?? [])
            return .none
        case .setWatchdog:
            guard let handler = dependencies.setWatchdogEnabled else {
                return SettingsHelperReaction(
                    reply: SettingsHelperMessage.response(
                        to: message, ok: false,
                        message: L10n.t("当前构建不支持进程守护", "Process watchdog is not available in this build")
                    ),
                    state: dependencies.state()
                )
            }
            let ok = handler(message.enabled ?? true)
            return SettingsHelperReaction(
                reply: SettingsHelperMessage.response(
                    to: message, ok: ok,
                    message: ok ? nil : L10n.t("进程守护设置失败", "Failed to change the process watchdog setting")
                ),
                state: dependencies.state()
            )
        case .clearCookies:
            let removed = dependencies.clearCookies()
            return SettingsHelperReaction(
                reply: SettingsHelperMessage.response(to: message, ok: true, removedCookies: removed),
                state: dependencies.state()
            )
        case .checkForUpdates:
            dependencies.checkForUpdates?()
            return .none
        case .requestQuit:
            dependencies.requestQuit()
            return .none
        }
    }
}

/// 主进程侧的 settings-helper 客户端（薄封装，骨架全在公共包 AppHelper）：
/// - `HelperProcessClient<SettingsHelperMessage>`：按需拉起子进程（同一个可执行文件 + `--settings-helper` +
///   环境令牌 `TREQUEST_SETTINGS_HELPER=1`）、JSON Lines 收发、退出监测、`stop()` 关 stdin；
/// - `HelperEndpoint` / `HelperLauncher.defaultConfiguration`：入口参数 + 令牌 + 环境继承；
/// - `JSONLineCodec` / `JSONLineBuffer`：编解码 + 增量切行（8 MiB 超长行丢弃）。
///
/// 生命周期（与 #99 自写实现等价）：
/// - 第一次按 ⌘,（`show()`）才拉起（App 激活时不自动拉起）；
/// - 已经在跑再 `show()` → 只发 `show`（helper 把窗口带到前面），**不重复拉起**；
/// - helper 关窗后自己退出 / 崩溃 / 被杀 → `onExit(status)`，客户端回到未启动态，下次 ⌘, 再拉起；
/// - 主进程退出：`shutdown()` → `stop()` 关掉 stdin 写端（排在前面的消息先写完）→ helper 读到 EOF 立即退出（不留孤儿）。
@MainActor
final class SettingsHelperController {
    static let logger = Logger(subsystem: AppVariant.bundleIdentifier, category: "SettingsHelperClient")

    let coordinator: SettingsHelperCoordinator
    /// 包提供的进程客户端（单测可断言 `isRunning` / 退出状态）。
    let client: HelperProcessClient<SettingsHelperMessage>

    /// helper 进程退出 / 启动失败（主线程回调；测试用来等退出）。
    var onExit: ((HelperExitStatus) -> Void)?
    /// 最近一次退出的状态（`HelperExitStatus`：正常退出 / 信号 / 启动失败 + 是否主动关过）。
    private(set) var lastExitStatus: HelperExitStatus?
    private var shuttingDown = false
    /// 闭包 → self 的中转（`HelperProcessClient` 的 onMessage / onExit 在构造时就要给，不能直接捕获 self）。
    private let relay: Relay

    /// 只持有弱引用的中转对象：回调（主队列）里回到 controller。
    private final class Relay: @unchecked Sendable {
        weak var owner: SettingsHelperController?
    }

    init(coordinator: SettingsHelperCoordinator, launchConfiguration: HelperLaunchConfiguration? = nil) {
        let relay = Relay()
        self.relay = relay
        self.coordinator = coordinator
        let configuration = launchConfiguration ?? SettingsHelperController.defaultLaunchConfiguration()
        var options = HelperProcessClient<SettingsHelperMessage>.Options()
        options.queueLabel = "tRequest.SettingsHelperClient"
        options.deliveryQueue = .main
        options.autoStartOnSend = false
        options.onDroppedLine = { reason in
            SettingsHelperController.logger.debug("忽略坏行（\(String(describing: reason), privacy: .public)）")
        }
        self.client = HelperProcessClient(
            configuration: configuration,
            options: options,
            onMessage: { message in
                MainActor.assumeIsolated { relay.owner?.dispatch(message) }
            },
            onExit: { status in
                MainActor.assumeIsolated { relay.owner?.handleExit(status) }
            }
        )
        relay.owner = self
    }

    /// helper 是否正跑着（主线程读）。
    var isRunning: Bool { client.isRunning }

    // MARK: - 命令

    /// 打开设置窗口：没跑就拉起；已在跑就发 `show` 激活（不重复拉起）。
    func show() {
        guard !shuttingDown else { return }
        if client.isRunning {
            client.send(SettingsHelperMessage(command: .show))
            return
        }
        lastExitStatus = nil
        guard client.start() else {
            // 启动失败：客户端已异步回调 onExit(.launchFailed)，这里不用再做什么。
            return
        }
        client.send(SettingsHelperMessage(command: .show))
    }

    /// 主进程退出收尾：关掉 stdin 写端（helper 读到 EOF 立即退出），之后不再拉起 / 发送。
    func shutdown() {
        shuttingDown = true
        client.stop()
    }

    // MARK: - 启动配置

    /// 拉起 helper 的参数：`--settings-helper`（`HelperEndpoint.launchArguments`）。
    nonisolated static func processArguments() -> [String] {
        SettingsHelperProtocol.endpoint.launchArguments()
    }

    /// 拉起 helper 时的子进程环境：去掉 watchdog 的 agent 标记（防 helper 继承后误进守护模式），
    /// 再打上 helper 自己的环境令牌（`HelperEndpoint.launchingEnvironment`）。
    nonisolated static func sanitizedEnvironment(_ environment: [String: String]) -> [String: String] {
        var out = environment
        let agentKey = WatchdogEnvironment.agentKeyName
        if !agentKey.isEmpty {
            out.removeValue(forKey: agentKey)
        }
        return SettingsHelperProtocol.endpoint.launchingEnvironment(base: out)
    }

    /// 默认启动配置（同二进制 + `--settings-helper` + 令牌；环境继承 ProcessInfo 并剔除守护标记）。
    nonisolated static func defaultLaunchConfiguration(
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> HelperLaunchConfiguration {
        HelperLauncher.defaultConfiguration(
            endpoint: SettingsHelperProtocol.endpoint,
            baseEnvironment: sanitizedEnvironment(baseEnvironment)
        )
    }

    // MARK: - 私有

    /// helper 退出（关窗自己退 / 崩溃 / 被杀 / 启动失败）：包客户端已清掉会话状态，这里只转给上层。
    private func handleExit(_ status: HelperExitStatus) {
        lastExitStatus = status
        onExit?(status)
    }

    private func send(_ message: SettingsHelperMessage) {
        guard !shuttingDown else { return }
        client.send(message)
    }

    /// 把事件交给 coordinator 处理；需要回应 / 推送状态的写回 helper。
    private func dispatch(_ message: SettingsHelperMessage) {
        guard message.event != nil else { return }
        let reaction = coordinator.handle(message)
        if let reply = reaction.reply { send(reply) }
        if let state = reaction.state { send(SettingsHelperMessage(command: .state, state: state)) }
    }
}

/// helper 拉起时要从子进程环境里剔掉的 watchdog agent 标记（direct 变体：`TRequestWatchdog` 在 store 变体被裁掉，
/// 这里包一层）。
///
/// store 变体没有进程守护 → 空串（也不把环境变量名字面量带进 store 二进制：`scripts/build-app.sh` 有断言）。
enum WatchdogEnvironment {
    #if !TREQUEST_STORE
    static let agentKeyName = TRequestWatchdog.configuration.agentEnvironmentKey
    #else
    static let agentKeyName = ""
    #endif
}
