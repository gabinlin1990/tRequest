import Darwin
import Foundation
import os
import TRequestCore

/// 主进程 → settings-helper 的 stdin 有序写通道（裸 POSIX fd，不经过 `NSFileHandle`）。
///
/// 和 tShot 的 `HelperWriteChannel` 同一套路（见 `~/Projects/mac/tShot` tShot/Domain/HelperWriteChannel.swift）：
/// - 写端置 `F_SETNOSIGPIPE`：helper 已经退出时写失败（EPIPE）只是丢掉这条，不会把主进程带走（SIGPIPE）；
/// - 写和关排在同一条串行队列：`send` 一定先写完、`close` 才关管道，之后来的 `send` 丢弃；
/// - `deinit` 兜底关掉没关过的 fd。
final class SettingsHelperWriteChannel: @unchecked Sendable {
    private let queue: DispatchQueue
    private var fd: Int32

    init(fd: Int32, queueLabel: String = "tRequest.SettingsHelperClient.write") {
        self.fd = fd
        self.queue = DispatchQueue(label: queueLabel)
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
    }

    /// 排一条消息（FIFO）；关闭之后来的直接丢弃。
    func send(_ data: Data) {
        queue.async { [self] in
            guard fd >= 0 else { return }
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let written = Darwin.write(fd, base + offset, raw.count - offset)
                    if written > 0 {
                        offset += written
                    } else if written < 0, errno == EINTR {
                        continue
                    } else {
                        return
                    }
                }
            }
        }
    }

    /// 关掉 fd（幂等）：前面排队的 `send` 都写完之后才关。`synchronous` = 等关完再返回（进程退出收尾用）。
    func close(synchronous: Bool = false) {
        let work = { [self] in
            guard fd >= 0 else { return }
            Darwin.close(fd)
            fd = -1
        }
        if synchronous {
            queue.sync(execute: work)
        } else {
            queue.async(execute: work)
        }
    }

    deinit {
        if fd >= 0 { Darwin.close(fd) }
    }
}

/// 客户端 stdin 写端：把 `Pipe` 的写端 dup 一份（`CLOEXEC`，防被 helper 继承写端导致关管道后看不到 EOF）
/// 交给 `SettingsHelperWriteChannel`，再关掉 `Pipe` 自带的写端。
final class SettingsHelperStdinChannel: @unchecked Sendable {
    private let lock = NSLock()
    private let pipe = Pipe()
    private var channel: SettingsHelperWriteChannel?
    private var attached = false
    private var closeRequested = false
    private var didCloseFallbackPipe = false

    /// 给 `Process.standardInput` 用的管道（子进程侧从管道读命令行）。
    var inputPipe: Pipe { pipe }

    /// 子进程 `run()` 成功后调用：dup 写端交给写通道，关掉 `Pipe` 自带的写端（幂等）。
    func attach(queueLabel: String = "tRequest.SettingsHelperClient.write") {
        lock.lock()
        defer { lock.unlock() }
        guard !attached else { return }
        attached = true
        let sourceFD = pipe.fileHandleForWriting.fileDescriptor
        let duplicate = dup(sourceFD)
        guard duplicate >= 0 else {
            if closeRequested {
                didCloseFallbackPipe = true
                try? pipe.fileHandleForWriting.close()
            }
            return
        }
        _ = fcntl(duplicate, F_SETFD, FD_CLOEXEC)
        try? pipe.fileHandleForWriting.close()
        let newChannel = SettingsHelperWriteChannel(fd: duplicate, queueLabel: queueLabel)
        channel = newChannel
        if closeRequested { newChannel.close() }
    }

    func send(_ data: Data) {
        lock.lock()
        let channel = self.channel
        lock.unlock()
        channel?.send(data)
    }

    /// 关掉写端 → helper 读到 stdin EOF 立即退出（主进程退出 / 主动收尾）。
    /// `synchronous` = 等 fd 真关上再返回（`applicationWillTerminate` 收尾用，保证不等进程退出就发 EOF）。
    func close(synchronous: Bool = false) {
        lock.lock()
        closeRequested = true
        let channel = self.channel
        let needsFallbackClose = attached && channel == nil && !didCloseFallbackPipe
        if needsFallbackClose { didCloseFallbackPipe = true }
        lock.unlock()
        if let channel {
            channel.close(synchronous: synchronous)
        } else if needsFallbackClose {
            try? pipe.fileHandleForWriting.close()
        }
    }

    deinit {
        if let channel {
            channel.close()
        } else if !didCloseFallbackPipe {
            try? pipe.fileHandleForWriting.close()
        }
    }
}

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
/// - `closed` → 什么都不做（controller 的 `terminationHandler` 负责清进程引用）；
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

    /// 处理一条 helper 事件。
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

/// 主进程侧的 settings-helper 客户端：按需拉起子进程（同一个可执行文件 + `--settings-helper` +
/// `TREQUEST_SETTINGS_HELPER=1`），JSON Lines（`SettingsHelperWire`）发命令 / 收事件。
///
/// 生命周期：
/// - 第一次按 ⌘,（`show()`）才拉起（`Package`/App 激活时不自动拉起）；
/// - 已经在跑再 `show()` → 只发 `show` 命令（helper 把窗口带到前面），**不重复拉起**；
/// - helper 关窗后自己退出 → `terminationHandler` 回主线程清进程引用，下次 ⌘, 再拉起；
/// - 主进程退出：`shutdown()` 关掉 stdin 写端 → helper 读到 EOF 立即退出（不留孤儿）；
/// - helper 崩了 / 被杀了：回主线程清理，主进程不受影响，下次 ⌘, 重新拉起。
@MainActor
final class SettingsHelperController {
    static let logger = Logger(subsystem: AppVariant.bundleIdentifier, category: "SettingsHelperClient")

    let coordinator: SettingsHelperCoordinator
    /// 拉起进程的工厂（单测注入假 helper 脚本；默认 = 自家可执行文件 + `--settings-helper`）。
    private let makeProcess: () -> Process

    /// helper 进程退出 / 启动失败（主线程回调；测试用来等退出）。
    var onExit: (() -> Void)?

    private var process: Process?
    private var stdinChannel: SettingsHelperStdinChannel?
    private var outputPipe: Pipe?
    private var shuttingDown = false
    private let readQueue = DispatchQueue(label: "tRequest.SettingsHelperClient.read")
    /// 读队列上增量切行（自带锁的盒子，主线程 / 读队列都可安全访问）。
    private let reader = SettingsHelperLineReader()

    init(coordinator: SettingsHelperCoordinator, makeProcess: (() -> Process)? = nil) {
        self.coordinator = coordinator
        self.makeProcess = makeProcess ?? SettingsHelperController.defaultProcess
    }

    /// helper 是否正跑着（主线程读）。
    var isRunning: Bool { process != nil }

    // MARK: - 命令

    /// 打开设置窗口：没跑就拉起；已在跑就发 `show` 激活（不重复拉起）
    func show() {
        guard !shuttingDown else { return }
        if process != nil {
            send(SettingsHelperMessage(command: .show))
            return
        }
        launch()
    }

    /// 主进程退出收尾：关掉 stdin 写端（helper 读到 EOF 立即退出），之后不再拉起 / 发送。
    func shutdown() {
        shuttingDown = true
        stdinChannel?.close(synchronous: true)
    }

    // MARK: - 私有

    /// 拉起 helper 的参数：只有 `--settings-helper`。
    nonisolated static func processArguments() -> [String] {
        [SettingsHelperProtocol.flag]
    }

    /// 拉起 helper 时的子进程环境：去掉 watchdog 的 agent 标记（防 helper 继承后误进守护模式），
    /// 再加上 helper 自己的环境令牌（`SettingsHelperProtocol.shouldRun` 要求 flag + 令牌都在）。
    nonisolated static func sanitizedEnvironment(_ environment: [String: String]) -> [String: String] {
        var out = environment
        if !WatchdogEnvironment.agentKeyName.isEmpty {
            out.removeValue(forKey: WatchdogEnvironment.agentKeyName)
        }
        out[SettingsHelperProtocol.envKey] = SettingsHelperProtocol.envValue
        return out
    }

    /// 默认进程配置：自家可执行文件 + `--settings-helper` + 环境标记。
    nonisolated static func defaultProcess() -> Process {
        let child = Process()
        child.executableURL = Bundle.main.executableURL
        child.arguments = processArguments()
        child.environment = sanitizedEnvironment(ProcessInfo.processInfo.environment)
        return child
    }

    /// 拉起一份新的 helper（主线程调用）。
    private func launch() {
        let child = makeProcess()
        let input = SettingsHelperStdinChannel()
        let output = Pipe()
        child.standardInput = input.inputPipe
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async { self?.handleTermination(finished) }
        }
        do {
            try child.run()
        } catch {
            Self.logger.error("settings-helper 启动失败：\(error.localizedDescription, privacy: .public)")
            input.close()
            DispatchQueue.main.async { [weak self] in self?.notifyExit() }
            return
        }
        input.attach()
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                // EOF：剩下的交给 terminationHandler
                handle.readabilityHandler = nil
                return
            }
            self?.consume(data)
        }
        process = child
        stdinChannel = input
        outputPipe = output
        send(SettingsHelperMessage(command: .show))
    }

    /// helper 退出（关窗自己退 / 崩溃 / 被杀 / 启动失败）：清掉这一代的引用，下次按 ⌘, 重新拉起。
    private func handleTermination(_ finished: Process) {
        guard finished === process else { return }
        cleanUp()
        notifyExit()
    }

    private func notifyExit() {
        onExit?()
    }

    private func cleanUp() {
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        stdinChannel?.close()
        process = nil
        stdinChannel = nil
        outputPipe = nil
        reader.reset()
    }

    private func send(_ message: SettingsHelperMessage) {
        guard !shuttingDown else { return }
        stdinChannel?.send(SettingsHelperWire.encode(message))
    }

    /// 从 stdout 读到的字节（读队列）：切行 → 逐条送主线程（`DispatchQueue.main.async` 保证回到主线程，
    /// 所以在那里 `MainActor.assumeIsolated` 调 `dispatch`）。
    private nonisolated func consume(_ data: Data) {
        let reader = self.reader
        readQueue.async { [weak self] in
            let messages = reader.append(data)
            guard !messages.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                MainActor.assumeIsolated {
                    for message in messages {
                        self.dispatch(message)
                    }
                }
            }
        }
    }

    /// 把事件交给 coordinator 处理；需要回应 / 推送状态的写回 helper。
    private func dispatch(_ message: SettingsHelperMessage) {
        guard message.event != nil else { return }
        let reaction = coordinator.handle(message)
        if let reply = reaction.reply { send(reply) }
        if let state = reaction.state { send(SettingsHelperMessage(command: .state, state: state)) }
    }

    deinit {
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        stdinChannel?.close()
    }
}

/// 线程安全的行缓冲盒子：`append` 喂字节、返回凑出的完整消息（`reset` 清空）。
/// `SettingsHelperLineBuffer` 本身是值类型；包装成引用类型后主进程读队列与主线程可安全共用。
final class SettingsHelperLineReader: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = SettingsHelperLineBuffer()

    func append(_ data: Data) -> [SettingsHelperMessage] {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(data)
        var messages: [SettingsHelperMessage] = []
        while let message = buffer.nextMessage() {
            messages.append(message)
        }
        return messages
    }

    func reset() {
        lock.lock()
        buffer = SettingsHelperLineBuffer()
        lock.unlock()
    }
}

/// helper 拉起时要从子进程环境里剔掉的 watchdog agent 标记（direct 变体：`WatchdogConstants` 在 store 变体被裁掉，
/// 这里包一层）。
///
/// store 变体没有进程守护 → 空串（也不把环境变量名字面量带进 store 二进制：`scripts/build-app.sh` 有断言）。
enum WatchdogEnvironment {
    #if !TREQUEST_STORE
    static let agentKeyName = WatchdogConstants.agentEnvironmentKey
    #else
    static let agentKeyName = ""
    #endif
}
