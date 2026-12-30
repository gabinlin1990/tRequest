import Foundation

/// 工作区状态（`git status --porcelain=v2 --branch` 的纯数据模型，Codable / Equatable）。
///
/// 四个路径列表都可能同时非空（例如同一个文件既暂存又再改了一次：`staged` 与 `modified` 都有它）。
/// `conflicted` 非空即「有未解决的合并冲突」。
public struct GitStatus: Codable, Equatable, Sendable {
    /// 当前分支名；detached HEAD 时为 nil；尚无提交（unborn）时仍是分支名。
    public var branch: String?
    /// 上游（如 `origin/main`）；没配上游为 nil。
    public var upstream: String?
    /// 领先上游的提交数；没配上游为 nil。
    public var ahead: Int?
    /// 落后上游的提交数；没配上游为 nil。
    public var behind: Int?
    /// 是否处于 detached HEAD。
    public var detachedHEAD: Bool
    /// 工作区已修改（未暂存）的路径。
    public var modified: [String]
    /// 已暂存（进 index）的路径。
    public var staged: [String]
    /// 未跟踪的路径。
    public var untracked: [String]
    /// 冲突（unmerged）的路径；非空即有冲突。
    public var conflicted: [String]

    /// 工作区是否干净（修改 / 暂存 / 未跟踪 / 冲突全为空；被 `.gitignore` 忽略的不算）。
    public var isClean: Bool {
        modified.isEmpty && staged.isEmpty && untracked.isEmpty && conflicted.isEmpty
    }

    /// 是否有未解决的合并冲突。
    public var hasConflicts: Bool { !conflicted.isEmpty }

    public init(
        branch: String? = nil,
        upstream: String? = nil,
        ahead: Int? = nil,
        behind: Int? = nil,
        detachedHEAD: Bool = false,
        modified: [String] = [],
        staged: [String] = [],
        untracked: [String] = [],
        conflicted: [String] = []
    ) {
        self.branch = branch
        self.upstream = upstream
        self.ahead = ahead
        self.behind = behind
        self.detachedHEAD = detachedHEAD
        self.modified = modified
        self.staged = staged
        self.untracked = untracked
        self.conflicted = conflicted
    }
}

/// 一个分支（本地或远端跟踪分支）。
public struct GitBranch: Codable, Equatable, Sendable {
    /// 本地分支：`main`；远端分支（`includeRemote: true` 时）：`origin/main`。
    public let name: String
    /// 是否当前分支（只有本地分支可能为 true）。
    public let isCurrent: Bool
    /// 是否远端跟踪分支。
    public let isRemote: Bool

    public init(name: String, isCurrent: Bool = false, isRemote: Bool = false) {
        self.name = name
        self.isCurrent = isCurrent
        self.isRemote = isRemote
    }
}

/// 一条提交记录（`recentCommits` 用）。
public struct GitCommit: Codable, Equatable, Sendable {
    /// 完整哈希（40 位 SHA-1 / 64 位 SHA-256）。
    public let hash: String
    /// 短哈希（git 的 `%h`）。
    public let shortHash: String
    /// 作者名。
    public let authorName: String
    /// 作者邮箱。
    public let authorEmail: String
    /// 作者时间（ISO 8601 原文，如 `2026-12-31T02:07:33+08:00`）。
    public let dateISO8601: String
    /// 作者时间解析后的 `Date`（解析失败为 nil，不影响其它字段）。
    public let date: Date?
    /// 标题（第一行，`%s`）。
    public let subject: String

    public init(
        hash: String,
        shortHash: String,
        authorName: String,
        authorEmail: String,
        dateISO8601: String,
        date: Date? = nil,
        subject: String
    ) {
        self.hash = hash
        self.shortHash = shortHash
        self.authorName = authorName
        self.authorEmail = authorEmail
        self.dateISO8601 = dateISO8601
        self.date = date
        self.subject = subject
    }
}

/// 相对上游的领先 / 落后提交数（`rev-list --left-right --count HEAD...@{u}`）。
public struct GitAheadBehind: Codable, Equatable, Sendable {
    public let ahead: Int
    public let behind: Int

    public init(ahead: Int, behind: Int) {
        self.ahead = ahead
        self.behind = behind
    }
}

/// 拉取策略。
public enum GitPullStrategy: String, Codable, Sendable {
    /// 只允许快进（默认，安全）：不能快进就抛 `GitError.fastForwardNotPossible`，**不会进入 merge 状态**。
    case ffOnly = "ff-only"
    /// 允许生成合并提交：出现冲突时停在冲突状态、抛 `GitError.conflict(files:)`，**不自动解决**。
    case merge
}

/// 拉取 / 推送的结果摘要。
public struct GitSyncResult: Codable, Equatable, Sendable {
    /// stdout + stderr 合并后的文本（已 trim，供界面展示）。
    public let output: String
    /// pull：HEAD 是否前进；push：是否真的有引用被更新（`Everything up-to-date` 为 false）。
    public let didUpdate: Bool

    public init(output: String, didUpdate: Bool) {
        self.output = output
        self.didUpdate = didUpdate
    }
}

// MARK: - 解析（internal，方便单测直接喂固定输出）

/// `git status --porcelain=v2 --branch -z` 的解析器。
enum GitStatusParser {
    static func parse(porcelainV2 output: String) -> GitStatus {
        var status = GitStatus()
        let tokens = output.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            index += 1
            if token.isEmpty { continue }

            if token.hasPrefix("# ") {
                parseHeader(token, into: &status)
                continue
            }
            if token.hasPrefix("? ") {
                status.untracked.append(String(token.dropFirst(2)))
                continue
            }
            if token.hasPrefix("! ") {
                // 被忽略的条目（只有 --ignored 才会出现）—— 不算改动。
                continue
            }
            if token.hasPrefix("1 ") {
                // 1 <XY> <sub> <mH> <mI> <mW> <hH> <hI> <path>
                let fields = splitFields(token, maxSplits: 8)
                guard fields.count == 9 else { continue }
                applyXY(fields[1], path: fields[8], into: &status)
                continue
            }
            if token.hasPrefix("2 ") {
                // 2 <XY> <sub> <mH> <mI> <mW> <hH> <hI> <Xscore> <path>\0<origPath>
                let fields = splitFields(token, maxSplits: 9)
                // 下一条 token 是原路径（重命名来源），跳过。
                if index < tokens.count { index += 1 }
                guard fields.count == 10 else { continue }
                applyXY(fields[1], path: fields[9], into: &status)
                continue
            }
            if token.hasPrefix("u ") {
                // u <XY> <sub> <m1> <m2> <m3> <mW> <h1> <h2> <h3> <path>
                let fields = splitFields(token, maxSplits: 10)
                guard fields.count == 11 else { continue }
                status.conflicted.append(fields[10])
                continue
            }
        }
        return status
    }

    private static func parseHeader(_ token: String, into status: inout GitStatus) {
        let body = String(token.dropFirst(2))
        if body.hasPrefix("branch.head ") {
            let value = String(body.dropFirst("branch.head ".count))
            if value == "(detached)" {
                status.detachedHEAD = true
                status.branch = nil
            } else if !value.isEmpty {
                status.branch = value
            }
        } else if body.hasPrefix("branch.upstream ") {
            let value = String(body.dropFirst("branch.upstream ".count))
            if !value.isEmpty { status.upstream = value }
        } else if body.hasPrefix("branch.ab ") {
            // # branch.ab +1 -2
            let parts = body.split(separator: " ")
            for part in parts {
                if part.hasPrefix("+"), let value = Int(part.dropFirst()) {
                    status.ahead = value
                } else if part.hasPrefix("-"), let value = Int(part.dropFirst()) {
                    status.behind = value
                }
            }
        }
        // branch.oid 与 branch.stash 不进入模型。
    }

    /// 把 porcelain v2 的 `XY` 拆成暂存（X）与工作区（Y）两侧。
    private static func applyXY(_ xy: String, path: String, into status: inout GitStatus) {
        guard xy.count == 2 else { return }
        let chars = Array(xy)
        let x = chars[0]
        let y = chars[1]
        if x != "." && x != "?" {
            status.staged.append(path)
        }
        if y != "." && y != "?" {
            status.modified.append(path)
        }
    }

    private static func splitFields(_ token: String, maxSplits: Int) -> [String] {
        token.split(separator: " ", maxSplits: maxSplits, omittingEmptySubsequences: false).map(String.init)
    }
}

/// `git log -z --format=%H%x1f%h%x1f%an%x1f%ae%x1f%aI%x1f%s` 的解析器。
enum GitCommitParser {
    private static let fieldSeparator: Character = "\u{1F}"

    static func parse(logOutput output: String) -> [GitCommit] {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        var commits: [GitCommit] = []
        for record in output.split(separator: "\0", omittingEmptySubsequences: true) {
            let fields = record.split(separator: fieldSeparator, maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 6, !fields[0].isEmpty else { continue }
            let dateText = fields[4]
            commits.append(GitCommit(
                hash: fields[0],
                shortHash: fields[1],
                authorName: fields[2],
                authorEmail: fields[3],
                dateISO8601: dateText,
                date: formatter.date(from: dateText),
                subject: fields[5]
            ))
        }
        return commits
    }
}
