import SwiftUI
import AppKit

/// 主窗口尺寸常量（`TRequestApp` 的 `.frame(minWidth:minHeight:)` / `.defaultSize`、侧栏列宽、工具栏宽度预算共用）。
enum MainWindowLayout {
    static let minWidth: CGFloat = 900
    static let minHeight: CGFloat = 560
    static let defaultWidth: CGFloat = 1100
    static let defaultHeight: CGFloat = 720

    static let sidebarMinWidth: CGFloat = 220
    static let sidebarIdealWidth: CGFloat = 260
    static let sidebarMaxWidth: CGFloat = 360
}

/// 主工具栏「方法 + URL + 发送 / 取消」的宽度预算（纯常量 + 纯函数，单测在 `SidebarActionTests`）。
///
/// 发送 / 取消（SSE / WebSocket 时是连接 / 停止）按钮永远可见：
/// - 方法下拉与发送按钮是固定宽，**URL 输入框是唯一可压缩的那一段**（`.layoutPriority(0)`，发送按钮 `.fixedSize()` + `.layoutPriority(1)`）；
/// - 项目路径已挪出工具栏（窗口标题只留项目名，路径在侧栏项目区），标题区不再吃主工具栏的宽度；
/// - 窗口最窄（`MainWindowLayout.minWidth`）时 URL 仍 ≥ `urlMinWidth`，发送按钮不被挤掉。
enum RequestToolbarLayout {
    static let spacing: CGFloat = 8

    static let methodWidth: CGFloat = 88
    static let urlMinWidth: CGFloat = 96
    static let urlIdealWidth: CGFloat = 300
    static let urlMaxWidth: CGFloat = 560
    /// 发送 / 取消 / 连接 / 停止按钮的固定宽（图标 + 文案；按最长的「取消 / Cancel」留足）。
    static let sendWidth: CGFloat = 84
    static let environmentPickerWidth: CGFloat = 150

    /// 工具栏里除「方法 + URL + 发送」之外的估算占用：侧栏开关 + 标题（项目名）+ 环境下拉 + 两侧留白。
    static let sidebarToggleAllowance: CGFloat = 40
    static let titleAllowance: CGFloat = 140
    static let windowPaddingAllowance: CGFloat = 24
    static var chromeAllowance: CGFloat {
        sidebarToggleAllowance + titleAllowance + environmentPickerWidth + windowPaddingAllowance
    }

    struct Budget: Equatable {
        let methodWidth: CGFloat
        let urlWidth: CGFloat
        let sendWidth: CGFloat

        var totalWidth: CGFloat { methodWidth + urlWidth + sendWidth + RequestToolbarLayout.spacing * 2 }
    }

    /// 给定主工具栏可用宽度 → 三段列宽：方法固定、发送固定，剩下的给 URL 并夹在 `[urlMinWidth, urlMaxWidth]`。
    /// 可用宽度再小，返回的 `sendWidth` 也保持 `RequestToolbarLayout.sendWidth`（发送按钮的宽度始终保留）。
    static func budget(availableWidth: CGFloat) -> Budget {
        let remaining = availableWidth - methodWidth - sendWidth - spacing * 2
        let url = min(urlMaxWidth, max(urlMinWidth, remaining))
        return Budget(methodWidth: methodWidth, urlWidth: url, sendWidth: sendWidth)
    }

    /// 最小窗口宽度下主工具栏的可用宽度（扣掉最窄侧栏和其他 chrome）。
    static func availableWidth(windowWidth: CGFloat) -> CGFloat {
        max(0, windowWidth - MainWindowLayout.sidebarMinWidth - chromeAllowance)
    }

    /// 放下「方法 + 最小 URL + 发送」+ 其余工具栏内容，整窗至少需要的宽度。
    static var minimumWindowWidth: CGFloat {
        let toolbar = methodWidth + urlMinWidth + sendWidth + spacing * 2
        return toolbar + MainWindowLayout.sidebarMinWidth + chromeAllowance
    }

    /// 当前 `MainWindowLayout.minWidth` 是否够放下整条主工具栏（够 → 最窄窗口也不会挤掉发送按钮）。
    static func fitsAtMinimumWindowWidth() -> Bool {
        minimumWindowWidth <= MainWindowLayout.minWidth
    }
}

/// 项目路径的展示规则（窗口标题 / 侧栏项目区 / 复制路径共用）。
enum ProjectPathPresentation {
    /// 侧栏项目区显示的路径：用户主目录前缀缩成 `~`（过长的中间部分由视图的 `.truncationMode(.middle)` 截断）。
    static func abbreviated(_ path: String, homeDirectory: String = NSHomeDirectory()) -> String {
        guard !path.isEmpty else { return "" }
        let home = homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
        guard !home.isEmpty else { return path }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    /// 悬停提示 / 复制路径用的完整路径文本（没打开项目为空串）。
    static func fullPath(for url: URL?) -> String {
        url?.path ?? ""
    }

    /// 窗口标题：打开项目时是项目名，没打开项目是 tRequest（与 `navigationTitle` 一致）。
    static func windowTitle(projectName: String, hasProject: Bool) -> String {
        hasProject ? projectName : "tRequest"
    }

    /// 窗口代理图标（标题栏文件夹小图标，⌘ 点可看路径层级）用的 URL：没打开项目为 nil。
    static func representedURL(for url: URL?) -> URL? {
        url?.standardizedFileURL
    }
}

/// 把项目目录挂到窗口的 `representedURL` 上：标题栏出现文件夹代理图标（拖动 / ⌘ 点标题可看路径），
/// 路径不再占用工具栏宽度。只设 `representedURL`，窗口标题仍由 `navigationTitle` 管。
struct ProjectWindowAccessor: NSViewRepresentable {
    let representedURL: URL?

    func makeNSView(context: Context) -> AccessorView {
        let view = AccessorView()
        view.representedURL = representedURL
        return view
    }

    func updateNSView(_ nsView: AccessorView, context: Context) {
        nsView.representedURL = representedURL
    }

    final class AccessorView: NSView {
        var representedURL: URL? {
            didSet { apply() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        private func apply() {
            guard let window else { return }
            if window.representedURL != representedURL {
                window.representedURL = representedURL
            }
        }
    }
}
