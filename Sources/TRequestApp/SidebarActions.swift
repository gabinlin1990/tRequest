import Foundation

/// 侧栏里的一类对象：项目（顶部项目区）、集合标题、分组标题、请求行。
/// 决定行尾显示哪些小按钮、⋯ 菜单列哪些动作（纯逻辑，单测在 `SidebarActionTests`）。
enum SidebarItemKind: Equatable, Sendable {
    case project
    case collection
    case group
    case request
}

/// 侧栏一行上可见的快捷按钮（集合 / 分组标题常显；请求行 hover 或选中时显示）。
struct SidebarRowAccessories: Equatable, Sendable {
    /// 行尾「+」按钮的形态：`button` = 直接新建请求；`menu` = 弹菜单（新建请求 / 新建子分组）。
    enum Plus: Equatable, Sendable {
        case button
        case menu
    }

    let plus: Plus?
    let more: Bool

    static let none = SidebarRowAccessories(plus: nil, more: false)
}

/// 侧栏 / 文件菜单动作的落点。
enum SidebarActionTarget: Equatable, Sendable {
    case project
    case collection(UUID)
    case group(UUID, collectionID: UUID)
    case request(UUID)
}

/// 侧栏操作（按钮、⋯ 菜单、「文件」菜单共用一套名字与标题）。
enum SidebarAction: String, CaseIterable, Equatable, Sendable {
    case newRequest
    case newGroup
    case newCollection
    case rename
    case duplicate
    case delete
    case settings
    case runCollection
    case revealInFinder
    case exportOpenAPI
    case copyAsCurl
    case copyAsCode
    case moveToGroup
    case toggleCollapse
    case revealProject
    case copyProjectPath
    /// 删除整个集合（带确认弹窗；走 applyCollectionChange 可撤销 + 版本快照保险 + 删集合文件）。
    case deleteCollection
    /// 删除一个分组及其子分组（带确认弹窗；走 applyCollectionChange 可撤销 + 版本快照保险）。
    case deleteGroup
}

/// 删除集合 / 分组前的确认弹窗内容（纯逻辑、双语；AppModel 生成、SidebarView 展示）。
struct SidebarDeleteConfirmation: Equatable {
    /// 被删对象（只可能是 `.collection` 或 `.group`）。
    let target: SidebarActionTarget
    let title: String
    let message: String
    let confirmTitle: String
    let cancelTitle: String
}

/// 侧栏按钮 / 菜单的纯逻辑：哪种行显示哪些按钮、菜单里按什么顺序列哪些动作、动作标题与快捷键提示。
enum SidebarActions {

    // MARK: - 行尾按钮

    /// 集合标题：常显「+」（直接新建请求）与「⋯」。
    /// 分组标题：常显「+」（菜单：新建请求 / 新建子分组）与「⋯」。
    /// 请求行：只有「⋯」（hover 或选中时显示）。项目区：不放行尾按钮（顶部区自己有按钮）。
    static func accessories(for kind: SidebarItemKind) -> SidebarRowAccessories {
        switch kind {
        case .project:
            return .none
        case .collection:
            return SidebarRowAccessories(plus: .button, more: true)
        case .group:
            return SidebarRowAccessories(plus: .menu, more: true)
        case .request:
            return SidebarRowAccessories(plus: nil, more: true)
        }
    }

    /// 行尾按钮什么时候可见：集合 / 分组标题常显（不用先发现 hover）；请求行悬停或选中时才显示。
    static func showsAccessories(kind: SidebarItemKind, hovered: Bool, selected: Bool) -> Bool {
        switch kind {
        case .project:
            return false
        case .collection, .group:
            return true
        case .request:
            return hovered || selected
        }
    }

    // MARK: - ⋯ 菜单 / 项目菜单

    /// 「⋯」菜单（以及右键菜单）里的动作，按显示顺序排列。
    static func moreMenuActions(for kind: SidebarItemKind) -> [SidebarAction] {
        switch kind {
        case .project:
            return [.newRequest, .newGroup, .newCollection, .revealProject, .copyProjectPath]
        case .collection:
            return [.newRequest, .newGroup, .rename, .settings, .runCollection, .revealInFinder, .exportOpenAPI, .toggleCollapse, .deleteCollection]
        case .group:
            return [.newRequest, .newGroup, .rename, .settings, .deleteGroup]
        case .request:
            return [.newGroup, .moveToGroup, .duplicate, .rename, .copyAsCurl, .copyAsCode, .revealInFinder, .delete]
        }
    }

    /// 菜单里该动作前面要不要加分隔线（把「新建」和「管理」、删除等分组隔开）。
    static func showsDivider(before action: SidebarAction, in kind: SidebarItemKind) -> Bool {
        switch kind {
        case .project:
            return action == .revealProject
        case .collection:
            return action == .rename || action == .toggleCollapse || action == .deleteCollection
        case .group:
            return action == .rename || action == .deleteGroup
        case .request:
            return action == .delete
        }
    }

    // MARK: - 标题 / 快捷键提示

    /// 动作标题（双语）。同一个动作在集合 / 分组 / 请求下叫法可能不同（新建分组 / 新建子分组、集合设置… / 分组设置…）。
    static func title(for action: SidebarAction, kind: SidebarItemKind) -> String {
        switch action {
        case .newRequest:
            return L10n.t("新建请求", "New Request")
        case .newGroup:
            return kind == .group ? L10n.t("新建子分组", "New Subgroup") : L10n.t("新建分组", "New Group")
        case .newCollection:
            return L10n.t("新建集合", "New Collection")
        case .rename:
            return L10n.t("重命名", "Rename")
        case .duplicate:
            return L10n.t("制作副本", "Duplicate")
        case .delete:
            return L10n.t("删除", "Delete")
        case .settings:
            return kind == .group ? L10n.t("分组设置…", "Group Settings…") : L10n.t("集合设置…", "Collection Settings…")
        case .runCollection:
            return L10n.t("运行集合…", "Run Collection…")
        case .revealInFinder:
            return kind == .collection
                ? L10n.t("在 Finder 中显示集合文件", "Reveal Collection File in Finder")
                : L10n.t("在 Finder 中显示", "Reveal in Finder")
        case .exportOpenAPI:
            return L10n.t("导出为 OpenAPI…", "Export as OpenAPI…")
        case .copyAsCurl:
            return L10n.t("复制为 cURL", "Copy as cURL")
        case .copyAsCode:
            return L10n.t("复制为代码", "Copy as Code")
        case .moveToGroup:
            return L10n.t("移动到分组", "Move to Group")
        case .toggleCollapse:
            return L10n.t("折叠 / 展开", "Collapse / Expand")
        case .revealProject:
            return L10n.t("在 Finder 中显示项目", "Reveal Project in Finder")
        case .copyProjectPath:
            return L10n.t("复制路径", "Copy Path")
        case .deleteCollection:
            return L10n.t("删除集合…", "Delete Collection…")
        case .deleteGroup:
            return L10n.t("删除分组…", "Delete Group…")
        }
    }

    // MARK: - 删除集合 / 分组的确认文案

    /// 删除集合确认：写清集合名、会删掉多少请求 / 子分组，以及可撤销 + 删除前会存版本快照。
    static func deleteCollectionConfirmation(
        collectionID: UUID,
        name: String,
        requestCount: Int,
        groupCount: Int
    ) -> SidebarDeleteConfirmation {
        SidebarDeleteConfirmation(
            target: .collection(collectionID),
            title: L10n.t("删除集合「\(name)」？", "Delete Collection “\(name)”?"),
            message: L10n.t(
                "将删除集合「\(name)」及其中的 \(requestCount) 个请求、\(groupCount) 个子分组（集合文件从项目里移除）。可以立即用「撤销」恢复，删除前的状态也会自动保存为版本快照。",
                "This will delete collection “\(name)” with \(requestCount) request(s) and \(groupCount) subgroup(s), removing its file from the project. You can undo right away, and the state before deletion is also saved as a version snapshot."
            ),
            confirmTitle: L10n.t("删除", "Delete"),
            cancelTitle: L10n.t("取消", "Cancel")
        )
    }

    /// 删除分组确认：写清分组名、会删掉多少请求 / 子分组，以及可撤销 + 删除前会存版本快照。
    static func deleteGroupConfirmation(
        groupID: UUID,
        collectionID: UUID,
        name: String,
        requestCount: Int,
        groupCount: Int
    ) -> SidebarDeleteConfirmation {
        SidebarDeleteConfirmation(
            target: .group(groupID, collectionID: collectionID),
            title: L10n.t("删除分组「\(name)」？", "Delete Group “\(name)”?"),
            message: L10n.t(
                "将删除分组「\(name)」及其中的 \(requestCount) 个请求、\(groupCount) 个子分组。可以立即用「撤销」恢复，删除前的状态也会自动保存为版本快照。",
                "This will delete group “\(name)” with \(requestCount) request(s) and \(groupCount) subgroup(s). You can undo right away, and the state before deletion is also saved as a version snapshot."
            ),
            confirmTitle: L10n.t("删除", "Delete"),
            cancelTitle: L10n.t("取消", "Cancel")
        )
    }

    /// 菜单项标题后面的快捷键提示（只是文字提示；真正的快捷键注册在「文件」等主菜单里）。
    /// 「重命名」在侧栏里是选中后按 Return，不写进菜单项；没有快捷键的返回 nil。
    static func shortcutHint(for action: SidebarAction) -> String? {
        switch action {
        case .newRequest: return "⌘N"
        case .newGroup: return "⌥⌘N"
        case .duplicate: return "⌘D"
        case .delete: return "⌘⌫"
        default: return nil
        }
    }

    /// 菜单项完整标题：标题 + 两空格 + 快捷键提示（有提示时）。
    static func menuTitle(for action: SidebarAction, kind: SidebarItemKind) -> String {
        let base = title(for: action, kind: kind)
        guard let hint = shortcutHint(for: action) else { return base }
        return "\(base)  \(hint)"
    }
}
