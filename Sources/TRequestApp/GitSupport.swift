import Foundation
import TRequestCore

// MARK: - Git 服务抽象

/// App 层对 Git 的抽象：默认实现直接包 `GitClient(repositoryURL:)`（Core 的 `/usr/bin/git` 封装）。
/// 单测注入 fake 实现，不碰真实 git、不起子进程。
///
/// 所有方法都是同步阻塞的（和 `GitClient` 一致）：AppModel 一律放到 `Task.detached` 里调，不卡主线程。
protocol GitServicing: Sendable {
    /// 目录自己是不是 Git 仓库的工作区根。
    var isRepository: Bool { get }
    func status() throws -> GitStatus
    func branches(includeRemote: Bool) throws -> [GitBranch]
    func checkoutBranch(name: String, create: Bool) throws
    /// `paths` 非 nil 时只算这些仓库内相对路径；nil = 整个工作区 / 暂存区。
    func diff(staged: Bool, maxBytes: Int, paths: [String]?) throws -> String
    func stage(paths: [String]) throws
    func stageAll() throws
    func unstage(paths: [String]) throws
    func unstageAll() throws
    @discardableResult func commit(message: String) throws -> String
    func recentCommits(limit: Int) throws -> [GitCommit]
    @discardableResult func fetch() throws -> String
    func pull(strategy: GitPullStrategy) throws -> GitSyncResult
    func abortMerge() throws
    @discardableResult func push(setUpstream: Bool) throws -> GitSyncResult
    func remotes() throws -> [String]
}

/// `GitClient` 直接满足 `GitServicing`（默认参数不影响协议匹配）。
extension GitClient: GitServicing {}

// MARK: - 面板状态

/// Git 面板的状态机。
///
/// `gitState == nil` 表示「没打开项目」或「当前项目不是 Git 仓库」（此时 `gitEnabled == false`）。
enum GitState: Equatable {
    /// 还没开始读（例如刚绑定服务）。
    case idle
    /// 正在后台读 status / 分支 / 最近提交。
    case loading
    /// 读到了：工作区状态 + 分支列表（本地 + 远端跟踪）+ 最近提交（新的在前）。
    case loaded(GitStatus, branches: [GitBranch], commits: [GitCommit])
    /// 探测或刷新失败（中文提示；例如找不到 git）。
    case failed(String)

    var loadedStatus: GitStatus? {
        if case .loaded(let status, _, _) = self { return status }
        return nil
    }

    var loadedBranches: [GitBranch] {
        if case .loaded(_, let branches, _) = self { return branches }
        return []
    }

    var loadedCommits: [GitCommit] {
        if case .loaded(_, _, let commits) = self { return commits }
        return []
    }
}

/// 选中文件后 diff 区的状态。
enum GitDiffState: Equatable {
    /// 没选文件。
    case none
    /// 不加载 diff 的占位提示（未跟踪文件等）。
    case hint(String)
    /// diff 读取中。
    case loading(path: String, staged: Bool)
    /// diff 读到了（`text` 为空表示没有差异）。
    case loaded(path: String, staged: Bool, text: String)
    /// diff 读取失败。
    case failed(path: String, staged: Bool, message: String)

    /// 当前 diff 区是否正在显示 `path`（暂存 / 工作区侧按 `staged` 区分）的内容。
    func matches(path: String, staged: Bool) -> Bool {
        switch self {
        case .none, .hint:
            return false
        case .loading(let p, let s), .loaded(let p, let s, _), .failed(let p, let s, _):
            return p == path && s == staged
        }
    }
}

// MARK: - 变更文件列表（纯逻辑）

/// 变更列表分区：冲突 / 已暂存 / 已修改 / 未跟踪。
enum GitChangeSection: String, CaseIterable, Equatable, Hashable {
    case conflicted
    case staged
    case modified
    case untracked

    var title: String {
        switch self {
        case .conflicted: return L10n.t("冲突", "Conflict")
        case .staged: return L10n.t("已暂存", "Staged")
        case .modified: return L10n.t("修改", "Modified")
        case .untracked: return L10n.t("未跟踪", "Untracked")
        }
    }

    /// 状态徽标字母：U 冲突 / S 已暂存 / M 已修改 / ? 未跟踪。
    ///
    /// `GitStatus` 只给四个路径列表、没有逐文件 XY 码，所以已暂存统一显示 `S`（不区分 A/M/D）。
    var badge: String {
        switch self {
        case .conflicted: return "U"
        case .staged: return "S"
        case .modified: return "M"
        case .untracked: return "?"
        }
    }

    /// 对应 diff 是否看暂存区（`git diff --cached`）。
    var isStaged: Bool { self == .staged }

    /// 这一区的文件能不能在面板里直接「暂存」（冲突文件必须手动解决，不提供一键暂存）。
    var canStage: Bool { self == .modified || self == .untracked }

    /// 这一区的文件能不能「取消暂存」。
    var canUnstage: Bool { self == .staged }
}

/// 变更文件列表的一行（按分区区分；同一路径可以同时在「已暂存」和「修改」各出现一次）。
struct GitChangeRow: Identifiable, Equatable, Hashable {
    let section: GitChangeSection
    let path: String

    var id: String { "\(section.rawValue):\(path)" }
    var staged: Bool { section.isStaged }
}

enum GitChangeList {
    /// 从 `GitStatus` 展平成有序行：冲突 → 已暂存 → 修改 → 未跟踪，区内按路径排序。
    static func rows(from status: GitStatus) -> [GitChangeRow] {
        var result: [GitChangeRow] = []
        for path in status.conflicted.sorted() { result.append(GitChangeRow(section: .conflicted, path: path)) }
        for path in status.staged.sorted() { result.append(GitChangeRow(section: .staged, path: path)) }
        for path in status.modified.sorted() { result.append(GitChangeRow(section: .modified, path: path)) }
        for path in status.untracked.sorted() { result.append(GitChangeRow(section: .untracked, path: path)) }
        return result
    }

    static func rows(in section: GitChangeSection, from status: GitStatus) -> [GitChangeRow] {
        rows(from: status).filter { $0.section == section }
    }

    /// 面板里能点的「全部暂存」有没有可暂存的（修改 / 未跟踪 / 冲突外，其实 `git add -A` 也含已删除）。
    static func hasStageableChanges(_ status: GitStatus) -> Bool {
        !status.modified.isEmpty || !status.untracked.isEmpty
    }
}

// MARK: - 分支（纯逻辑）

enum GitBranchSupport {
    /// 「切换」时要传给 `git switch` 的分支名：
    /// - 本地分支原样；
    /// - 远端跟踪分支 `origin/feature/x` → 去掉第一段远端名 → `feature/x`
    ///   （`git switch feature/x` 在只有该远端有同名分支时会按 DWIM 建本地跟踪分支；已有本地同名分支就直接切过去）。
    static func checkoutName(for branch: GitBranch) -> String {
        guard branch.isRemote else { return branch.name }
        guard let slash = branch.name.firstIndex(of: "/") else { return branch.name }
        let short = String(branch.name[branch.name.index(after: slash)...])
        return short.isEmpty ? branch.name : short
    }
}

// MARK: - 错误 → 中文提示

enum GitErrorText {
    /// 文件列表摘要：最多列 4 个，其余写「等 N 个」。
    static func fileList(_ files: [String], limit: Int = 4) -> String {
        guard !files.isEmpty else { return "" }
        let shown = files.prefix(limit).joined(separator: L10n.t("、", ", "))
        return files.count > limit
            ? L10n.t("\(shown) 等 \(files.count) 个", "\(shown) and \(files.count - limit) more")
            : shown
    }

    /// 把 `GitError`（或任意错误）映射成界面用的中文提示。
    static func message(for error: Error) -> String {
        guard let git = error as? GitError else {
            return L10n.t(
                "Git 操作失败：\(error.localizedDescription)",
                "Git operation failed: \(error.localizedDescription)"
            )
        }
        switch git {
        case .gitNotFound(let path):
            return L10n.t(
                "找不到 git（\(path)）：请先安装 Xcode 命令行工具（xcode-select --install）",
                "Git not found at \(path). Install the Xcode Command Line Tools (xcode-select --install) first."
            )
        case .notARepository(let path):
            return L10n.t(
                "当前项目不是 Git 仓库：\(path)",
                "The current project isn't a Git repository: \(path)"
            )
        case .invalidArgument(let message):
            return L10n.t("Git 参数不合法：\(message)", "Invalid Git argument: \(message)")
        case .timeout(let command, let seconds):
            return L10n.t(
                "Git 命令超时（\(command)，\(formatSeconds(seconds)) 秒），已终止",
                "Git command timed out (\(command), \(formatSeconds(seconds))s) and was terminated"
            )
        case .commandFailed(let command, let exitCode, let stderrSummary):
            if stderrSummary.isEmpty {
                return L10n.t(
                    "Git 命令失败（\(command)，退出码 \(exitCode)）",
                    "Git command failed (\(command), exit code \(exitCode))"
                )
            }
            return L10n.t(
                "Git 命令失败（\(command)，退出码 \(exitCode)）：\(stderrSummary)",
                "Git command failed (\(command), exit code \(exitCode)): \(stderrSummary)"
            )
        case .conflict(let files):
            let fileCountText = files.count == 1 ? "1 file" : "\(files.count) files"
            return L10n.t(
                "合并冲突（\(files.count) 个文件）：\(fileList(files))。已保留冲突标记、未自动解决——请手动编辑解决后用终端 / git 收尾，或点「中止合并」。",
                "Merge conflict (\(fileCountText)): \(fileList(files)). Conflict markers were left in place and nothing was resolved automatically — resolve them by hand, then finish in a terminal or with git, or click “Abort Merge”."
            )
        case .noRemote:
            return L10n.t(
                "仓库没有配置远端（remote）：先在终端添加远端（git remote add origin <url>）再拉取 / 推送。",
                "This repository has no remote configured: add one in a terminal (git remote add origin <url>) before pulling or pushing."
            )
        case .noUpstream(let branch):
            return L10n.t(
                "分支 \(branch) 没有上游分支：首次推送请用「推送并设上游」（git push -u）。",
                "Branch \(branch) has no upstream branch: for the first push use “Push and Set Upstream” (git push -u)."
            )
        case .authFailed(let stderrSummary):
            let detail = stderrSummary.isEmpty ? "" : L10n.t("（\(stderrSummary)）", " (\(stderrSummary))")
            return L10n.t(
                "需要 Git 凭据 / 账号：tRequest 不会弹交互输入，请先在终端配置 SSH key 或 credential helper 并确认能访问远端\(detail)",
                "Git credentials are required: tRequest never prompts interactively — configure an SSH key or a credential helper in a terminal and make sure the remote is reachable\(detail)"
            )
        case .identityMissing(let stderrSummary):
            let detail = stderrSummary.isEmpty ? "" : L10n.t("（\(stderrSummary)）", " (\(stderrSummary))")
            return L10n.t(
                "未配置 git user.name / user.email：请先 `git config --global user.name` 与 `user.email` 再提交\(detail)",
                "git user.name / user.email isn't configured: run `git config --global user.name` and `user.email` before committing\(detail)"
            )
        case .nothingToCommit:
            return L10n.t(
                "没有可提交的改动：请先暂存要提交的文件。",
                "Nothing to commit: stage the files you want to commit first."
            )
        case .fastForwardNotPossible:
            return L10n.t(
                "无法快进拉取：本地与远端已分叉（没有进入合并状态）。可改用「合并并拉取」——冲突只提示，不会自动合并。",
                "Can't fast-forward: the local and remote branches have diverged (no merge was started). Use “Merge and Pull” instead — conflicts are reported, never merged automatically."
            )
        case .branchNotFound(let name):
            return L10n.t("分支不存在：\(name)", "Branch not found: \(name)")
        case .detachedHEAD:
            return L10n.t(
                "当前处于 detached HEAD：无法确定要操作的分支，请先切到一个本地分支。",
                "You're on a detached HEAD: there's no branch to work on — switch to a local branch first."
            )
        case .noMergeInProgress:
            return L10n.t("当前没有进行中的合并。", "There's no merge in progress.")
        }
    }

    private static func formatSeconds(_ seconds: TimeInterval) -> String {
        seconds == seconds.rounded() ? String(Int(seconds)) : String(format: "%.1f", seconds)
    }
}

// MARK: - diff 文本分类

enum GitDiffLineKind: Equatable {
    /// `+` 新增行。
    case addition
    /// `-` 删除行。
    case deletion
    /// `@@ -a,b +c,d @@` 区块头。
    case hunk
    /// `diff --git` / `index` / `---` / `+++` / `new file` 等文件级头。
    case fileHeader
    /// `\ No newline at end of file` 之类。
    case meta
    /// 上下文行。
    case context
}

struct GitDiffLine: Equatable {
    let text: String
    let kind: GitDiffLineKind
}

enum GitDiffSupport {
    /// 把 diff 文本按行分类（纯逻辑；着色在 `GitPanelView.swift` 里做）。
    static func lines(from diff: String) -> [GitDiffLine] {
        var raw = diff.components(separatedBy: "\n")
        // 文本以换行结尾时，split 会多出一个空串：去掉它（不为空则不动）。
        if raw.last == "" { raw.removeLast() }
        return raw.map { GitDiffLine(text: $0, kind: kind(of: $0)) }
    }

    static func kind(of line: String) -> GitDiffLineKind {
        if line.hasPrefix("diff --git") || line.hasPrefix("index ") || line.hasPrefix("--- ")
            || line.hasPrefix("+++ ") || line.hasPrefix("new file") || line.hasPrefix("deleted file")
            || line.hasPrefix("old mode") || line.hasPrefix("new mode") || line.hasPrefix("similarity ")
            || line.hasPrefix("rename ") || line.hasPrefix("Binary files") || line.hasPrefix("GIT binary patch") {
            return .fileHeader
        }
        if line.hasPrefix("@@") { return .hunk }
        if line.hasPrefix("\\") { return .meta }
        if line.hasPrefix("+") { return .addition }
        if line.hasPrefix("-") { return .deletion }
        return .context
    }
}

// MARK: - 时间与 ahead/behind 文案

enum GitTimeFormat {
    /// 相对时间：「刚刚 / N 分钟前 / N 小时前 / N 天前」，超过 30 天给绝对日期（`yyyy-MM-dd`）。
    static func relative(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "" }
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return L10n.t("刚刚", "Just now") }
        if seconds < 3600 {
            let minutes = Int(seconds / 60)
            return L10n.t("\(minutes) 分钟前", minutes == 1 ? "1 minute ago" : "\(minutes) minutes ago")
        }
        if seconds < 86_400 {
            let hours = Int(seconds / 3600)
            return L10n.t("\(hours) 小时前", hours == 1 ? "1 hour ago" : "\(hours) hours ago")
        }
        if seconds < 86_400 * 30 {
            let days = Int(seconds / 86_400)
            return L10n.t("\(days) 天前", days == 1 ? "1 day ago" : "\(days) days ago")
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// 顶栏的领先 / 落后文案：`↑2 ↓1`；没有上游返回空串；都 0 写「已同步」。
    static func aheadBehind(ahead: Int?, behind: Int?, hasUpstream: Bool) -> String {
        guard hasUpstream else { return "" }
        var parts: [String] = []
        if let ahead, ahead > 0 { parts.append("↑\(ahead)") }
        if let behind, behind > 0 { parts.append("↓\(behind)") }
        return parts.isEmpty ? L10n.t("已同步", "Up to date") : parts.joined(separator: " ")
    }
}
