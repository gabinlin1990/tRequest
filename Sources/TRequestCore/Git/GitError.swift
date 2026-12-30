import Foundation

/// Git 集成错误（Core 纯逻辑）。
///
/// 约定：
/// - 参数类问题（分支名 / 路径 / 提交信息不合法）在**调用 git 之前**就抛 `invalidArgument`，不会把可疑参数交给 git；
/// - `commandFailed` 只带**摘要**（stderr 折叠空白后截到 ≤ 500 字符），不把整段输出塞进错误里；
/// - 冲突、需要凭据、缺身份配置、无法快进等有专门 case，方便界面给出明确文案 / 引导。
public enum GitError: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
    /// 找不到 git 可执行文件。
    case gitNotFound(path: String)
    /// 目录不是 Git 仓库（根目录没有 `.git`，或只是位于别的仓库里面）。
    case notARepository(path: String)
    /// 参数不合法（分支名 / 路径 / 提交信息 / 上限等），已拒绝执行。
    case invalidArgument(String)
    /// 命令超时，子进程已被终止。
    case timeout(command: String, seconds: TimeInterval)
    /// 命令退出码非 0（且没有更具体的分类）。
    case commandFailed(command: String, exitCode: Int32, stderrSummary: String)
    /// 合并 / 拉取停在冲突状态（**不自动解决**，等用户处理或 `abortMerge()`）。
    case conflict(files: [String])
    /// 仓库没有可用的远端（一个远端都没有；或没有 `origin` 且有多个远端无法确定默认远端）。
    case noRemote
    /// 当前分支没有配置上游（upstream）。
    case noUpstream(branch: String)
    /// 需要凭据但非交互模式下拿不到（git 无法询问用户名 / 密码）。
    case authFailed(stderrSummary: String)
    /// 提交需要 `user.name` / `user.email`，但仓库与全局都没配置。
    case identityMissing(stderrSummary: String)
    /// 没有可提交的改动（工作区干净，或改动都没暂存）。
    case nothingToCommit
    /// `pull(.ffOnly)` 时本地与远端已分叉，无法快进（没有进入 merge 状态）。
    case fastForwardNotPossible
    /// 目标分支不存在。
    case branchNotFound(String)
    /// 当前处于 detached HEAD。
    case detachedHEAD
    /// 当前没有进行中的合并（`abortMerge()` 时）。
    case noMergeInProgress

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .gitNotFound(let path):
            return "找不到 git（\(path)）"
        case .notARepository(let path):
            return "不是 Git 仓库：\(path)"
        case .invalidArgument(let message):
            return "参数不合法：\(message)"
        case .timeout(let command, let seconds):
            return "Git 命令超时（\(command)，\(GitError.formatSeconds(seconds)) 秒），已终止"
        case .commandFailed(let command, let exitCode, let stderrSummary):
            if stderrSummary.isEmpty {
                return "Git 命令失败（\(command)，退出码 \(exitCode)）"
            }
            return "Git 命令失败（\(command)，退出码 \(exitCode)）：\(stderrSummary)"
        case .conflict(let files):
            let list = files.joined(separator: "、")
            return "合并冲突（\(files.count) 个文件），未自动解决：\(list)"
        case .noRemote:
            return "仓库没有配置远端（remote）"
        case .noUpstream(let branch):
            return "分支 \(branch) 没有上游分支（upstream）"
        case .authFailed(let stderrSummary):
            return "需要 Git 凭据（已禁用交互式提示）：\(stderrSummary)"
        case .identityMissing(let stderrSummary):
            return "提交需要先配置 user.name 与 user.email：\(stderrSummary)"
        case .nothingToCommit:
            return "没有可提交的改动（请先暂存要提交的文件）"
        case .fastForwardNotPossible:
            return "无法快进合并：本地与远端已分叉，需要合并，请手动处理"
        case .branchNotFound(let name):
            return "分支不存在：\(name)"
        case .detachedHEAD:
            return "当前处于 detached HEAD，无法确定要操作的分支"
        case .noMergeInProgress:
            return "当前没有进行中的合并"
        }
    }

    private static func formatSeconds(_ seconds: TimeInterval) -> String {
        if seconds == seconds.rounded() { return String(Int(seconds)) }
        return String(format: "%.1f", seconds)
    }
}

/// 从 git 的 stdout / stderr 文本里识别常见失败原因（internal，方便单测直接喂真实 stderr 文案）。
enum GitFailureClassifier {

    /// 需要凭据（HTTPS 401 / 用户名密码缺失 / SSH 公钥被拒）。
    static func isAuthFailure(_ text: String) -> Bool {
        let lower = text.lowercased()
        let needles = [
            "authentication failed",
            "authorization failed",
            "could not read username",
            "could not read password",
            "terminal prompts disabled",
            "invalid username or password",
            "permission denied (publickey)",
            "http basic: access denied",
            "the requested url returned error: 401",
            "the requested url returned error: 403"
        ]
        return needles.contains { lower.contains($0) }
    }

    /// 缺 user.name / user.email（提交失败）。
    static func isIdentityMissing(_ text: String) -> Bool {
        let lower = text.lowercased()
        let needles = [
            "author identity unknown",
            "unable to auto-detect email address",
            "please tell me who you are",
            "empty ident name",
            "unable to auto-detect name"
        ]
        return needles.contains { lower.contains($0) }
    }

    /// 没有可提交的改动。
    static func isNothingToCommit(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("nothing to commit") || lower.contains("no changes added to commit")
    }

    /// `pull --ff-only` 无法快进。
    static func isFastForwardNotPossible(_ text: String) -> Bool {
        text.lowercased().contains("not possible to fast-forward")
    }

    /// 分支不存在（`git switch` 的报错）。
    static func isBranchNotFound(_ text: String) -> Bool {
        text.lowercased().contains("invalid reference:")
    }

    /// 没有进行中的合并。
    static func isNoMergeInProgress(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("there is no merge to abort") || lower.contains("merge_head missing")
    }
}

/// 错误摘要：折叠连续空白（含换行）成单个空格、去掉首尾空白、最多 `limit` 个字符（超出加省略号）。
enum GitErrorSummarizer {
    static let defaultLimit = 500

    static func summarize(_ text: String, limit: Int = defaultLimit) -> String {
        let collapsed = text
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }
}
