import SwiftUI
import AppKit
import TRequestCore
/// 辅助窗口宿主（历史 / 凭证 / 环境 / 导入 cURL / 帮助）：**关窗即释放**。
///
/// 以前每个窗口都是 `private static var window` + `isReleasedWhenClosed = false`：第一个次打开后，窗口 /
/// hosting controller / SwiftUI 视图 / NSTextView 就常驻内存再也放不掉（`docs/MEMORY.md` §3.4 W1、§6.2 H5）。
/// 现在每个窗口只静态持有这个 host：它当自己的 `NSWindowDelegate`，`windowWillClose` 里清空静态引用 →
/// 窗口连同里面的视图 / 文本存储一起释放，下次 `show()` 重新创建。
///
/// `isReleasedWhenClosed` 仍设 false：窗口由 ARC 在引用清空后释放，别让 AppKit 在 `close()` 里再放一次。
@MainActor
final class AuxiliaryWindowHost: NSObject, NSWindowDelegate {
    let window: NSWindow
    /// 关窗回调（清空持有者的静态引用）。只调一次。
    var onClose: (() -> Void)?

    init(window: NSWindow, onClose: (() -> Void)? = nil) {
        self.window = window
        self.onClose = onClose
        super.init()
        window.delegate = self
    }

    /// 给 `NSWindowDelegate` 用；也可以在没有窗口的测试里直接调来验证「回调只触发一次」。
    func windowWillClose(_ notification: Notification) {
        let action = onClose
        onClose = nil
        action?()
    }
}

/// 帮助 → 键盘快捷键（菜单里打开的小窗口）。
@MainActor
enum HelpWindow {
    static let windowIdentifier = "tRequest.help"
    private static var host: AuxiliaryWindowHost?

    static func show() {
        if let window = host?.window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let hosting = NSHostingController(rootView: HelpView())
        let candidate = NSWindow(contentViewController: hosting)
        candidate.title = L10n.t("键盘快捷键", "Keyboard Shortcuts")
        candidate.identifier = NSUserInterfaceItemIdentifier(windowIdentifier)
        candidate.styleMask = [.titled, .closable]
        candidate.isReleasedWhenClosed = false
        candidate.center()
        host = AuxiliaryWindowHost(window: candidate, onClose: { host = nil })
        candidate.makeKeyAndOrderFront(nil)
    }

    /// 测试 / 关停用：关掉帮助窗口（关窗即释放）。
    static func close() {
        host?.window.close()
    }
}

struct HelpView: View {
    private let items: [(String, String)] = [
        (L10n.t("新建项目", "New Project"), "⇧⌘N"),
        (L10n.t("打开项目", "Open Project"), "⌘O"),
        (L10n.t("新建请求", "New Request"), "⌘N"),
        (L10n.t("新建分组", "New Group"), "⌥⌘N"),
        (L10n.t("新建集合", "New Collection"), L10n.t("仅菜单 / 侧栏项目区 ⋯", "Menu only / sidebar project ⋯")),
        (L10n.t("重命名（选中的请求）", "Rename (selected request)"), L10n.t("Return / 仅菜单", "Return / menu only")),
        (L10n.t("侧栏新建 / 更多操作", "Sidebar new / more actions"), L10n.t("集合 · 分组标题的 + 与 ⋯，请求行的 ⋯", "+ and ⋯ on collection / group headers, ⋯ on request rows")),
        (L10n.t("导入 cURL…", "Import cURL…"), "⇧⌘I"),
        (L10n.t("导入 OpenAPI…", "Import OpenAPI…"), "⇧⌘O"),
        (L10n.t("导入 Postman…", "Import Postman…"), "⇧⌘P"),
        (L10n.t("导入 Insomnia…", "Import Insomnia…"), L10n.t("仅菜单", "Menu only")),
        (L10n.t("导出 OpenAPI…", "Export OpenAPI…"), "⇧⌘E"),
        (L10n.t("版本历史…", "Version History…"), "⇧⌘G"),
        (L10n.t("复制为 cURL", "Copy as cURL"), "⇧⌘C"),
        (L10n.t("复制为代码（cURL / Swift / Python / JS）", "Copy as Code (cURL / Swift / Python / JS)"), L10n.t("编辑器按钮 ▾ / 编辑菜单", "Editor button ▾ / Edit menu")),
        (L10n.t("运行集合…", "Run Collection…"), "⇧⌘R"),
        (L10n.t("显示历史…", "Show History…"), "⇧⌘H"),
        (L10n.t("凭证管理…", "Credentials…"), "⇧⌘K"),
        (L10n.t("复制请求", "Duplicate Request"), "⌘D"),
        (L10n.t("删除请求", "Delete Request"), "⌘⌫"),
        (L10n.t("保存请求", "Save Request"), "⌘S"),
        (L10n.t("发送请求", "Send Request"), "⌘↩"),
        (L10n.t("取消请求", "Cancel Request"), "⌘."),
        (L10n.t("设置", "Settings"), "⌘,"),
        (L10n.t("搜索请求", "Search Requests"), L10n.t("侧栏顶部搜索框", "Search field at the top of the sidebar"))
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("键盘快捷键", "Keyboard Shortcuts"))
                .font(.title3.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 6) {
                ForEach(items, id: \.0) { item in
                    GridRow {
                        Text(item.0)
                        Text(item.1)
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
            Text(L10n.t("请求改动会自动保存到项目目录并记入本地版本历史（.trequest/versions）；凭证只记引用，不写明文。", "Changes are saved automatically to the project folder and recorded in local version history (.trequest/versions). Credentials are stored as references only, never in plain text."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 470, height: 608, alignment: .topLeading)
    }
}
