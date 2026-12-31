import AppKit
import Foundation
import SwiftUI
import os
import AppHelper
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
/// IPC 骨架由公共包 AppHelper 提供：
/// - `HelperHost<SettingsHelperMessage>`：stdin 增量切行（`LineSplitter` / `JSONLineBuffer`）、坏行跳过、
///   消息投到主队列（AppKit 只在主线程碰）、`send` 走串行写通道（stdout，EPIPE 不炸 SIGPIPE）；
///   **stdin EOF（主进程退出 / 关了管道）默认在读队列直接 `exit(0)`**（不留孤儿，哪怕主线程卡在模态面板里）；
/// - 业务留在本文件：窗口开 / 关、主菜单、语言变化、`SettingsWindowModel`。
///
/// 生命周期（与 #99 自写实现等价，见 `docs/SETTINGS-HELPER.md`）：
/// - 启动后等主进程的 `show` 命令 → 建窗口（`state` 可能先到：先记下，建窗口时模型里已经有值）；
/// - 已开窗再收到 `show` → 把窗口带到前面（`NSApp.activate(ignoringOtherApps: true)`）；
/// - **窗口关闭 → 发 `closed`（flush 写完）→ 退出**；
/// - `quit` 命令 → 发 `closed`（写完）→ 退出。
final class SettingsHelperServer: NSObject, NSWindowDelegate, @unchecked Sendable {
    /// 窗口标识（与主进程窗口列表核对用）。
    static let windowIdentifier = "tRequest.settings"

    let model: SettingsWindowModel
    private(set) var window: NSWindow?
    /// 包提供的 stdin/stdout 宿主（启动后一直读 stdin）。
    let host: HelperHost<SettingsHelperMessage>

    private var observers: [NSObjectProtocol] = []
    private var quitMenuItem: NSMenuItem?

    /// 闭包 → self 的中转（`HelperHost` 的 onMessage 在构造时就要给，不能直接捕获尚未初始化的 self）。
    private final class Relay: @unchecked Sendable {
        weak var owner: SettingsHelperServer?
    }
    private let relay: Relay

    override init() {
        let model = MainActor.assumeIsolated { SettingsWindowModel() }
        self.model = model
        let relay = Relay()
        self.relay = relay
        var configuration = HelperHost<SettingsHelperMessage>.Configuration()
        configuration.queueLabel = "tRequest.SettingsHelper"
        configuration.deliveryQueue = .main
        configuration.onDroppedLine = { reason in
            SettingsHelper.logger.debug("忽略坏行（\(String(describing: reason), privacy: .public)）")
        }
        self.host = HelperHost(configuration: configuration, onMessage: { message in
            // 投递队列是主队列（见 configuration.deliveryQueue）→ 主线程序列处理 AppKit / 模型。
            MainActor.assumeIsolated { relay.owner?.handle(message) }
        })
        super.init()
        relay.owner = self
        MainActor.assumeIsolated {
            model.send = { [weak self] message in self?.send(message) }
            setupMainMenu()
            observeLanguageChanges()
        }
        host.start()
    }

    deinit {
        host.stop()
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

    // MARK: - stdout（写回主进程）

    /// 发一条消息给主进程（JSON Lines，包 `HelperHost` 串行写通道）。
    /// `synchronous` = 等这条（以及之前排队的写）写完再返回（关窗 `closed` / `quit` 退出前用）。
    func send(_ message: SettingsHelperMessage, synchronous: Bool = false) {
        host.send(message)
        if synchronous {
            host.flush()
        }
    }
}
