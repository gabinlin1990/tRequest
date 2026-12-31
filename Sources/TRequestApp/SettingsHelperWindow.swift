import AppKit
import Darwin
import Foundation
import SwiftUI
import os
import TRequestCore

/// settings-helper 子进程入口：`TRequestLauncher.main()` 在 watchdog / CLI / `--self-test` 之前拦截
/// （同一个可执行文件 + `--settings-helper` + 环境变量 `TREQUEST_SETTINGS_HELPER=1`；见 `SettingsHelperProtocol`）。
///
/// - 自己起一个 **accessory** 的 `NSApplication`（不留 Dock 图标 / 菜单栏），不建 `AppDelegate`、
///   不跑 CLI / 自检 / 迁移 / watchdog（**helper 不做进程守护**：不写 running 标记、不被守护）。
/// - 一个窗口：`NSWindow` + `NSHostingController(rootView: SettingsView(settings:))`，标题「设置」/ Settings，
///   尺寸沿用原 SwiftUI `Settings` 场景（480×720），⌘W 关闭。
/// - 窗口关闭 → 发 `closed` → 退出（内存全部随进程归还）；主进程退出 → stdin EOF → 退出（防孤儿）。
enum SettingsHelper {
    static let logger = Logger(subsystem: AppVariant.bundleIdentifier, category: "SettingsHelper")

    /// 是否作为 settings-helper 启动（`TRequestLauncher.main()` 最前面调用）。
    static func shouldRun(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        SettingsHelperProtocol.shouldRun(arguments: arguments, environment: environment)
    }

    /// 子进程入口（不返回）。
    @MainActor
    static func runAsHelperAndExit() -> Never {
        let app = NSApplication.shared
        // 不留 Dock 图标 / 菜单栏，只当窗口宿主（与 tShot 的 --ui-helper 一致）。
        app.setActivationPolicy(.accessory)
        let server = SettingsHelperServer()
        // 强引用保活到 app.run() 返回（ARC 可能提前放掉只用过一次的局部变量）。
        withExtendedLifetime(server) {
            app.run()
        }
        exit(0)
    }
}

/// helper 侧服务端：读主进程命令（stdin）→ 开 / 关设置窗；窗口动作 / 偏好改动以 `event` 写回 stdout。
///
/// 生命周期（见 `docs/SETTINGS-HELPER.md`）：
/// - 启动后等主进程的 `show` 命令 → 建窗口（`state` 可能先到：先记下，建窗口时模型里已经有值）；
/// - 已开窗再收到 `show` → 把窗口带到前面（`NSApp.activate(ignoringOtherApps: true)`）；
/// - **窗口关闭 → 发 `closed`（同步写完）→ 退出**；
/// - **stdin EOF（主进程退出 / 关了管道）→ 立即退出**（哪怕主线程卡在模态面板里：直接从读队列 `exit(0)`）；
/// - `quit` 命令 → 关窗退出。
///
/// 不是 `@MainActor` 类（与 tShot `UIHelperServer` 一致）：stdin 读在 `readQueue`，其余（窗口 / 模型）全在主线程，
/// 碰主线程对象的入口都显式 `MainActor.assumeIsolated`。
/// `@unchecked Sendable`：手动保证线程约定 —— AppKit / 模型只在主线程碰，`lineBuffer` 只在 `readQueue` 上碰。
final class SettingsHelperServer: NSObject, NSWindowDelegate, @unchecked Sendable {
    /// 窗口标识（与主进程窗口列表核对用）。
    static let windowIdentifier = "tRequest.settings"

    let model: SettingsWindowModel
    private(set) var window: NSWindow?

    /// 串行写 stdout（窗口动作在主线程、stdin 命令处理也在主线程，统一排队写整行）。
    private let writeQueue = DispatchQueue(label: "tRequest.SettingsHelper.write")
    /// 串行读 stdin（增量切行的缓冲区只在这条队列上动）。
    private let readQueue = DispatchQueue(label: "tRequest.SettingsHelper.read")
    private var lineBuffer = SettingsHelperLineBuffer()
    private let readBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64 * 1024)
    /// stdin 读源（必须强引用保留：局部变量出了函数作用域就会被释放 / 取消，读事件再也不来）。
    private var readSource: DispatchSourceRead?
    private var observers: [NSObjectProtocol] = []
    private var quitMenuItem: NSMenuItem?

    override init() {
        self.model = MainActor.assumeIsolated { SettingsWindowModel() }
        super.init()
        MainActor.assumeIsolated {
            model.send = { [weak self] message in self?.send(message) }
            setupMainMenu()
            observeLanguageChanges()
        }
        startReadingStdin()
    }

    deinit {
        readBuffer.deallocate()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - 主进程命令

    private func handle(_ message: SettingsHelperMessage) {
        MainActor.assumeIsolated {
            if let command = message.command {
                switch command {
                case .show:
                    showWindow()
                case .state:
                    model.apply(state: message.state ?? .empty)
                case .quit:
                    send(SettingsHelperMessage(event: .closed), synchronous: true)
                    exit(0)
                case .response:
                    // 回应只做诊断：权威状态随后由 `state` 命令推送。
                    break
                }
            }
            if let event = message.event {
                // helper 不发 event 给自己；收到（对端搞错）就忽略。
                SettingsHelper.logger.debug("忽略意外的 event：\(String(describing: event), privacy: .public)")
            }
        }
    }

    // MARK: - 窗口

    @MainActor
    private func showWindow() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let hosting = NSHostingController(rootView: SettingsView(settings: model))
        let candidate = NSWindow(contentViewController: hosting)
        candidate.title = L10n.t("设置", "Settings")
        candidate.identifier = NSUserInterfaceItemIdentifier(Self.windowIdentifier)
        candidate.styleMask = [.titled, .closable]
        candidate.isReleasedWhenClosed = false
        candidate.delegate = self
        candidate.center()
        window = candidate
        candidate.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // 窗口建好 → 告诉主进程（主进程据此推一份 `state`：Cookie 数 / 守护状态）。
        send(SettingsHelperMessage(event: .ready, pid: getpid()))
    }

    /// 窗口关闭 → 告诉主进程 + 退出（设置窗口的生命周期 = 这次 helper 的生命周期）。
    ///
    /// 和原先 `NetworkSettingsSection.onDisappear` 一样：关窗时把合法的网络设置改动顺手落盘（不弹提示）。
    func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated {
            _ = model.networkModel.save(announce: false)
        }
        send(SettingsHelperMessage(event: .closed), synchronous: true)
        // 等这次 runloop 把关闭流程收完再退（进程退出即全部归还）。
        DispatchQueue.main.async {
            exit(0)
        }
    }

    // MARK: - 主菜单（accessory App 没有菜单栏，但窗口激活时 ⌘Q / ⌘W / 编辑快捷键靠 NSApp.mainMenu 生效）

    @MainActor
    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu(title: "tRequest")
        let quit = NSMenuItem(title: L10n.t("退出 tRequest", "Quit tRequest"),
                              action: #selector(quitApplication(_:)), keyEquivalent: "q")
        quit.target = self
        appMenu.addItem(quit)
        appMenuItem.submenu = appMenu
        quitMenuItem = quit

        // 编辑菜单：让设置窗里的文本框（超时 / 代理主机 / 指纹白名单等）支持 ⌘C / ⌘V / ⌘X / ⌘A。
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: L10n.t("编辑", "Edit"))
        editMenu.addItem(withTitle: L10n.t("剪切", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: L10n.t("复制", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: L10n.t("粘贴", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: L10n.t("全选", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        // 窗口菜单：⌘W = 关闭窗口（红点 / ⌘W 都会走 windowWillClose → 退出）。
        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: L10n.t("窗口", "Window"))
        windowMenu.addItem(withTitle: L10n.t("关闭", "Close"),
                           action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenuItem.submenu = windowMenu
        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    /// helper 窗口里按 ⌘Q：转给主进程走正常退出（helper 自己随主进程关 stdin 读到 EOF 退出）。
    @objc private func quitApplication(_ sender: Any?) {
        send(SettingsHelperMessage(event: .requestQuit))
    }

    // MARK: - 语言变化（helper 自己切语言时：窗口标题 / 菜单文案跟着刷新）

    @MainActor
    private func observeLanguageChanges() {
        let token = NotificationCenter.default.addObserver(
            forName: L10n.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.window?.title = L10n.t("设置", "Settings")
                    self.quitMenuItem?.title = L10n.t("退出 tRequest", "Quit tRequest")
                }
            }
        }
        observers.append(token)
    }

    // MARK: - stdin（主进程命令）

    /// 从 stdin 读命令；**读到 EOF（主进程退出 / 主动关管道）直接 exit(0)**，绝不留孤儿进程。
    ///
    /// 事件处理跑在 `readQueue` 上：切行用的 `lineBuffer` 只在这条队列上动。
    private func startReadingStdin() {
        let source = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: readQueue)
        source.setEventHandler { [weak self] in
            guard let self else { exit(0) }
            let count = Darwin.read(STDIN_FILENO, self.readBuffer, 64 * 1024)
            if count > 0 {
                let data = Data(bytes: self.readBuffer, count: count)
                self.consume(data)
            } else if count == 0 {
                SettingsHelper.logger.info("stdin EOF，settings-helper 退出")
                exit(0)
            } else if errno != EINTR && errno != EAGAIN {
                SettingsHelper.logger.error("读 stdin 失败（errno \(errno, privacy: .public)），settings-helper 退出")
                exit(0)
            }
        }
        source.resume()
        readSource = source
    }

    /// 切行（在 `readQueue` 上）→ 逐条丢回主线程处理（`handle` 只碰 AppKit / 模型，全在主线程）。
    private func consume(_ data: Data) {
        lineBuffer.append(data)
        var messages: [SettingsHelperMessage] = []
        while let message = lineBuffer.nextMessage() {
            messages.append(message)
        }
        guard !messages.isEmpty else { return }
        for message in messages {
            DispatchQueue.main.async { [weak self] in
                self?.handle(message)
            }
        }
    }

    // MARK: - stdout（写回主进程）

    /// 发一条消息给主进程（JSON Lines）。`synchronous` = 退出前必须写完（关窗 `closed`）。
    func send(_ message: SettingsHelperMessage, synchronous: Bool = false) {
        let data = SettingsHelperWire.encode(message)
        let write = { () -> Void in
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let written = Darwin.write(STDOUT_FILENO, base + offset, raw.count - offset)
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
        if synchronous {
            writeQueue.sync(execute: write)
        } else {
            writeQueue.async(execute: write)
        }
    }
}
