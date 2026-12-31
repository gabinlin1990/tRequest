import Foundation

/// 最近打开过的一个项目（只存在本机 `UserDefaults`，**不写项目目录**）。
struct RecentProject: Codable, Equatable, Identifiable, Hashable {
    /// 项目目录的绝对路径（同时作为去重键 / `id`）。
    var path: String
    /// 打开时记下的项目名（`project.json` 的 `name`，读不到时是目录名）。
    var name: String
    /// 上次打开时间（排序用：新的在前）。
    var lastOpenedAt: Date

    var id: String { path }

    var url: URL { URL(fileURLWithPath: path) }
}

/// 「最近项目」列表的纯逻辑：UserDefaults 里一份 JSON（最多 5 条），读写 / 记录去重排序 / 移除。
///
/// 全 App 层；项目存在性判断只看「目录存在且有 `project.json`」，不读项目内容。
enum RecentProjectsStore {
    /// UserDefaults 键（存 `[RecentProject]` 的 JSON）。
    static let defaultsKey = "recentProjects"
    /// 最多保留条数。
    static let maxCount = 5

    /// 从 UserDefaults 读回（坏 JSON / 非数组 / 未知形状 → 空表，不崩）。
    static func load(from defaults: UserDefaults) -> [RecentProject] {
        guard let data = defaults.data(forKey: defaultsKey) else { return [] }
        guard let decoded = try? JSONDecoder().decode([RecentProject].self, from: data) else { return [] }
        return normalized(decoded)
    }

    /// 写回 UserDefaults（编码失败时清掉旧值，避免留着过期的坏数据）。
    static func save(_ projects: [RecentProject], to defaults: UserDefaults) {
        let trimmed = normalized(projects)
        if let data = try? JSONEncoder().encode(trimmed) {
            defaults.set(data, forKey: defaultsKey)
        } else {
            defaults.removeObject(forKey: defaultsKey)
        }
    }

    /// 归一：按 `path` 去重（保留 `lastOpenedAt` 更新的那条；时间相同保留靠前的）、
    /// 新的在前（时间相同保持原有相对顺序）、截到 `maxCount`。
    static func normalized(_ projects: [RecentProject]) -> [RecentProject] {
        var bestByPath: [(offset: Int, project: RecentProject)] = []
        var indexByPath: [String: Int] = [:]
        for (offset, project) in projects.enumerated() {
            if let existing = indexByPath[project.path] {
                if project.lastOpenedAt > bestByPath[existing].project.lastOpenedAt {
                    bestByPath[existing] = (bestByPath[existing].offset, project)
                }
            } else {
                indexByPath[project.path] = bestByPath.count
                bestByPath.append((offset, project))
            }
        }
        let sorted = bestByPath.sorted { lhs, rhs in
            if lhs.project.lastOpenedAt != rhs.project.lastOpenedAt {
                return lhs.project.lastOpenedAt > rhs.project.lastOpenedAt
            }
            return lhs.offset < rhs.offset
        }
        return Array(sorted.prefix(maxCount).map(\.project))
    }

    /// 记录一次成功打开：同一路径去重（名字更新为最新），置顶，截到 `maxCount`，写回。
    @discardableResult
    static func record(path: String, name: String, at date: Date = Date(), in defaults: UserDefaults) -> [RecentProject] {
        var current = load(from: defaults)
        current.removeAll { $0.path == path }
        current.insert(RecentProject(path: path, name: name, lastOpenedAt: date), at: 0)
        let updated = normalized(current)
        save(updated, to: defaults)
        return updated
    }

    /// 从最近列表移除一个路径。返回移除后的列表。
    @discardableResult
    static func remove(path: String, in defaults: UserDefaults) -> [RecentProject] {
        var current = load(from: defaults)
        current.removeAll { $0.path == path }
        let updated = normalized(current)
        save(updated, to: defaults)
        return updated
    }

    /// 清空最近列表。
    static func clear(in defaults: UserDefaults) {
        defaults.removeObject(forKey: defaultsKey)
    }

    /// 这个路径现在还算不算一个 tRequest 项目：是目录，且里面有 `project.json`（不读内容）。
    static func isProjectDirectory(atPath path: String, fileManager: FileManager = .default) -> Bool {
        guard !path.isEmpty else { return false }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return false
        }
        let manifest = URL(fileURLWithPath: path).appendingPathComponent("project.json").path
        return fileManager.fileExists(atPath: manifest)
    }
}

/// 欢迎页（无项目时的主区域）的数据快照（纯逻辑）：把最近项目分成「还能打开」与「路径已失效」两组。
struct WelcomeRecentsState: Equatable {
    /// 目录存在且有 `project.json`：可点击直达。
    var available: [RecentProject]
    /// 路径已不存在 / 不是项目：灰显 + 可移除。
    var missing: [RecentProject]

    /// 首次使用（没有任何最近项目）→ 欢迎页不显示「最近项目」这一节。
    var isEmpty: Bool { available.isEmpty && missing.isEmpty }
}

/// 欢迎页 / 首次引导的纯逻辑（文案、页数、首启策略）。
enum WelcomeSupport {
    /// 文档链接（用户点击才在浏览器打开，仓库 README）。
    static let documentationURLString = "https://github.com/gabinlin1990/tRequest#readme"

    static var documentationURL: URL? { URL(string: documentationURLString) }

    /// 把最近项目分组成「可用 / 已失效」（保持原顺序，最多各取 5 条源数据）。
    static func recentsState(
        _ recents: [RecentProject],
        isProjectDirectory: (String) -> Bool = { RecentProjectsStore.isProjectDirectory(atPath: $0) }
    ) -> WelcomeRecentsState {
        var available: [RecentProject] = []
        var missing: [RecentProject] = []
        for project in recents {
            if isProjectDirectory(project.path) {
                available.append(project)
            } else {
                missing.append(project)
            }
        }
        return WelcomeRecentsState(available: available, missing: missing)
    }
}

/// 入门引导：首启判断 + UserDefaults 键。
enum OnboardingPolicy {
    /// UserDefaults 键：是否已经看过入门引导（`true` 后不再自动弹；帮助菜单仍可手动打开）。
    static let seenDefaultsKey = "onboardingSeen"

    /// 启动时是否自动弹出：只有「没看过」才弹一次。
    static func shouldPresentOnLaunch(seen: Bool) -> Bool { !seen }
}

/// 入门引导的一页。
struct OnboardingPage: Equatable, Identifiable {
    let id: Int
    /// SF Symbols 名称（页头大图标）。
    let symbol: String
    let title: String
    /// 一句话说明。
    let detail: String
    /// 3–5 条要点。
    let bullets: [String]
    /// 备注（小字，可为 nil）。
    let footnote: String?
}

/// 入门引导 4 页的内容（计算属性：界面语言切换后重新取值；全部 `L10n.t` 双语）。
enum OnboardingContent {
    static var pages: [OnboardingPage] {
        [
            OnboardingPage(
                id: 0,
                symbol: "lock.shield",
                title: L10n.t("本地优先", "Local First"),
                detail: L10n.t(
                    "请求、凭证、脚本与断言全部在这台 Mac 上执行，不经任何服务器中转。",
                    "Requests, credentials, scripts and assertions all run on this Mac — nothing is relayed through a server."
                ),
                bullets: [
                    L10n.t("零第三方运行时依赖：网络走系统 URLSession，脚本走 JavaScriptCore", "Zero third-party runtime dependencies: networking uses URLSession, scripting uses JavaScriptCore"),
                    L10n.t("凭证真值只在本机密钥库（Keychain 主密钥 + AES-GCM 加密）", "Credential secrets live only in the local vault (Keychain master key + AES-GCM)"),
                    L10n.t("无遥测、无云同步、不收集任何使用数据", "No telemetry, no cloud sync, no usage data collected")
                ],
                footnote: nil
            ),
            OnboardingPage(
                id: 1,
                symbol: "folder",
                title: L10n.t("项目就是一个文件夹", "A Project Is Just a Folder"),
                detail: L10n.t(
                    "每个项目是一个 Git 仓库：集合、环境、请求都是可读的 JSON 文件，方便版本管理与团队共享。",
                    "Every project is a Git repository: collections, environments and requests are plain JSON files, easy to version and share."
                ),
                bullets: [
                    L10n.t("集合 / 分组 / 请求 / 环境以 JSON 存盘，带 schemaVersion，随 Git 同步", "Collections, folders, requests and environments are stored as JSON with a schemaVersion and synced through Git"),
                    L10n.t("项目里只有凭证引用 ID，明文凭证永远不进项目目录", "Projects store credential reference IDs only — plaintext secrets never enter the project folder"),
                    L10n.t("响应缓存、历史、Cookie 放在 .trequest/，自动写进 .gitignore", "Response cache, history and cookies stay in .trequest/, automatically listed in .gitignore")
                ],
                footnote: nil
            ),
            OnboardingPage(
                id: 2,
                symbol: "keyboard",
                title: L10n.t("30 秒上手", "Up and Running in 30 Seconds"),
                detail: L10n.t(
                    "新建或打开项目 → 在左侧选一个请求 → 按 ⌘↩ 发送 → 在下方看响应。",
                    "Create or open a project → pick a request on the left → press ⌘↩ to send → read the response below."
                ),
                bullets: [
                    L10n.t("⇧⌘N 新建项目 · ⌘O 打开项目 · ⌘N 新建请求", "⇧⌘N New Project · ⌘O Open Project · ⌘N New Request"),
                    L10n.t("⌘↩ 发送请求 · ⌘. 取消 · ⌘S 保存请求", "⌘↩ Send · ⌘. Cancel · ⌘S Save Request"),
                    L10n.t("⇧⌘G 版本历史 · ⇧⌘H 历史 · ⇧⌘K 凭证管理 · ⌘, 设置", "⇧⌘G Version History · ⇧⌘H History · ⇧⌘K Credentials · ⌘, Settings"),
                    L10n.t("搜索请求：用侧栏顶部的搜索框（⌘F 是编辑器内查找）", "Search requests: use the search field at the top of the sidebar (⌘F finds inside the editor)")
                ],
                footnote: L10n.t("完整快捷键表见「帮助 → 键盘快捷键…」", "See Help → Keyboard Shortcuts… for the full list")
            ),
            OnboardingPage(
                id: 3,
                symbol: "sparkles",
                title: L10n.t("还能做什么", "What Else You Can Do"),
                detail: L10n.t(
                    "除了普通 REST 请求，tRequest 还能处理这些日常工作：",
                    "Beyond plain REST requests, tRequest also handles these everyday jobs:"
                ),
                bullets: [
                    L10n.t("GraphQL、SSE 流、WebSocket 双向消息", "GraphQL, SSE streams and two-way WebSocket messages"),
                    L10n.t("批量运行 Runner（⇧⌘R）与命令行 tRequest run", "Collection Runner (⇧⌘R) and the tRequest run command-line runner"),
                    L10n.t("导入 OpenAPI / Postman / Insomnia，导出 OpenAPI", "Import OpenAPI / Postman / Insomnia, export OpenAPI"),
                    L10n.t("复制为 cURL 或代码（Swift / Python / JavaScript）", "Copy as cURL or code (Swift / Python / JavaScript)"),
                    L10n.t("保存响应示例，随项目进 Git", "Save response examples that travel with the project in Git")
                ],
                footnote: nil
            )
        ]
    }

    static var pageCount: Int { pages.count }
}
