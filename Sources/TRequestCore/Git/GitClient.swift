import Foundation

/// 本地 Git 操作的 Core 封装（每个实例绑定一个项目目录）。
///
/// 设计要点：
/// - 只调用系统 `/usr/bin/git`（`-C <repo>`），参数是纯 argv 数组，不经 shell；分支名 / 路径在调用前先校验
///   （`GitArgumentValidator`），路径类命令一律带 `--` 与 `--literal-pathspecs`，不会被当成选项 / pathspec 魔法。
/// - **冲突只报告不自动合并**：`pull(.ffOnly)`（默认）不能快进时直接报错、不进入 merge 状态；
///   `pull(.merge)` 冲突时停在冲突状态并抛 `GitError.conflict(files:)`，由用户处理或调用 `abortMerge()`。
/// - **不交互**：`GIT_TERMINAL_PROMPT=0` + `GIT_ASKPASS=/usr/bin/true`，需要凭据时直接失败并报 `GitError.authFailed`。
/// - 所有方法同步阻塞（调用方放后台线程）；超时默认 30 秒。
public struct GitClient: Sendable {
    /// 项目目录（仓库根）。
    public let repositoryURL: URL
    /// 默认 git 可执行文件路径。
    public static let defaultExecutablePath = "/usr/bin/git"
    /// 默认单条命令超时（秒）。
    public static let defaultTimeout: TimeInterval = 30
    /// `diff` 默认的最大字节数（超出截断）。
    public static let defaultDiffMaxBytes = 512 * 1024
    /// `recentCommits` 默认条数。
    public static let defaultCommitLimit = 20

    private let runner: GitRunner

    /// - Parameters:
    ///   - repositoryURL: 仓库根目录（必须自己就是仓库根，不能只是位于别的仓库里）。
    ///   - executablePath: git 可执行文件路径，默认 `/usr/bin/git`。
    ///   - timeout: 单条命令超时秒数，默认 30。
    public init(
        repositoryURL: URL,
        executablePath: String = GitClient.defaultExecutablePath,
        timeout: TimeInterval = GitClient.defaultTimeout
    ) {
        self.repositoryURL = repositoryURL
        self.runner = GitRunner(executablePath: executablePath, defaultTimeout: timeout)
    }

    /// 单测用：注入自定义 runner（例如假的可执行文件 / 更短超时）。
    init(repositoryURL: URL, runner: GitRunner) {
        self.repositoryURL = repositoryURL
        self.runner = runner
    }

    // MARK: - 仓库识别

    /// 这个目录自己是不是一个 Git 仓库的工作区根（有 `.git`，且 `rev-parse --show-toplevel` 就是它自己）。
    ///
    /// 只是位于别的仓库里的子目录 → false（避免误操作外层仓库）；bare 仓库 → false。
    public var isRepository: Bool {
        (try? repositoryRoot()) != nil
    }

    /// 仓库根路径（`git rev-parse --show-toplevel`）；不是仓库返回 nil。
    private func repositoryRoot() throws -> String? {
        let result = try runner.run(["rev-parse", "--show-toplevel"], repository: repositoryURL)
        guard result.exitCode == 0 else { return nil }
        let top = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !top.isEmpty else { return nil }
        guard Self.canonicalPath(URL(fileURLWithPath: top)) == Self.canonicalPath(repositoryURL) else { return nil }
        return top
    }

    private func ensureRepository() throws {
        // repositoryRoot 会抛 gitNotFound / timeout 这类环境错误；只有「确实不是仓库」才转成 notARepository。
        if try repositoryRoot() == nil {
            throw GitError.notARepository(path: repositoryURL.path)
        }
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    // MARK: - 状态

    /// 工作区状态：当前分支 / 上游 / ahead-behind / 修改 / 暂存 / 未跟踪 / 冲突。
    public func status() throws -> GitStatus {
        try ensureRepository()
        // --untracked-files=all：未跟踪目录展开成具体文件（否则新目录只显示 `dir/`，界面没法逐文件暂存）。
        let result = try runChecked(["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all"])
        return GitStatusParser.parse(porcelainV2: result.stdout)
    }

    /// 当前分支名；detached HEAD 返回 nil。
    public func currentBranch() throws -> String? {
        try ensureRepository()
        let result = try runner.run(["symbolic-ref", "--quiet", "--short", "HEAD"], repository: repositoryURL)
        guard result.exitCode == 0 else { return nil }
        let name = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    // MARK: - 分支

    /// 分支列表：本地分支（按名字排序，带 isCurrent），可选附加远端跟踪分支（`origin/main` 这种，跳过 `origin/HEAD` 符号引用）。
    public func branches(includeRemote: Bool = false) throws -> [GitBranch] {
        try ensureRepository()
        let current = try currentBranch()
        var branches: [GitBranch] = []
        let local = try runChecked(["for-each-ref", "--format=%(refname:short)", "refs/heads"])
        var localNames = Self.lines(local.stdout)
        // 尚无提交（unborn）时 refs/heads 里还没有当前分支的引用，但 HEAD 已指向它：补进列表，界面才看得到当前分支。
        if let current, !localNames.contains(current) {
            localNames.append(current)
            localNames.sort()
        }
        for name in localNames {
            branches.append(GitBranch(name: name, isCurrent: name == current, isRemote: false))
        }
        if includeRemote {
            let remote = try runChecked(["for-each-ref", "--format=%(refname:short)%00%(symref)", "refs/remotes"])
            for line in Self.lines(remote.stdout) {
                let parts = line.split(separator: "\0", maxSplits: 1, omittingEmptySubsequences: false)
                let name = String(parts[0])
                let symref = parts.count > 1 ? String(parts[1]) : ""
                if name.isEmpty || name.hasSuffix("/HEAD") || !symref.isEmpty { continue }
                branches.append(GitBranch(name: name, isCurrent: false, isRemote: true))
            }
        }
        return branches
    }

    /// 切换分支（`create: true` 时新建并切换）。
    ///
    /// 工作区有会被覆盖的未提交改动时 git 会拒绝切换并报错（`commandFailed`），**不会丢数据**。
    /// 分支不存在 → `GitError.branchNotFound`；新建时同名分支已存在 → `commandFailed`。
    public func checkoutBranch(name: String, create: Bool = false) throws {
        let branch = try GitArgumentValidator.validateBranchName(name)
        try ensureRepository()
        // 用 `git switch`（而不是 `checkout`）：只切分支，不会把同名文件当成路径。
        let arguments = create ? ["switch", "--create", branch] : ["switch", branch]
        let result = try runner.run(arguments, repository: repositoryURL)
        guard result.exitCode == 0 else {
            if !create, GitFailureClassifier.isBranchNotFound(result.stderr) {
                throw GitError.branchNotFound(branch)
            }
            throw classifyFailure(result, arguments: arguments)
        }
    }

    // MARK: - diff

    /// 工作区改动文本（`staged: true` 看暂存区 vs HEAD，`false` 看工作区 vs 暂存区）。
    ///
    /// 输出超过 `maxBytes` 字节时只保留前 `maxBytes` 字节并追加截断提示行。
    /// 关掉外部 diff 驱动与 textconv（`--no-ext-diff --no-textconv`），不执行仓库配置里的外部命令。
    /// `paths` 非 nil 时只算这些仓库内相对路径（`--literal-pathspecs` + `--` 分隔，按字面路径处理）；
    /// `nil` 时与旧行为一致（整个工作区 / 整个暂存区）。
    public func diff(
        staged: Bool = false,
        maxBytes: Int = GitClient.defaultDiffMaxBytes,
        paths: [String]? = nil
    ) throws -> String {
        guard maxBytes > 0 else {
            throw GitError.invalidArgument("maxBytes 必须大于 0")
        }
        try ensureRepository()
        var arguments = ["diff", "--no-color", "--no-ext-diff", "--no-textconv"]
        if staged {
            arguments.append("--cached")
        }
        if let paths {
            let validated = try GitArgumentValidator.validatePaths(paths)
            arguments = ["--literal-pathspecs"] + arguments + ["--"] + validated
        }
        let result = try runner.run(arguments, repository: repositoryURL, stdoutLimit: maxBytes)
        guard result.exitCode == 0 else {
            throw classifyFailure(result, arguments: arguments)
        }
        if result.stdoutTruncated {
            return result.stdout + "\n…（diff 过大，已截断，仅显示前 \(maxBytes) 字节）\n"
        }
        return result.stdout
    }

    // MARK: - 暂存 / 提交

    /// 暂存指定路径（相对仓库根的路径；含修改、新增、删除）。
    public func stage(paths: [String]) throws {
        let validated = try GitArgumentValidator.validatePaths(paths)
        try ensureRepository()
        try runChecked(["--literal-pathspecs", "add", "-A", "--"] + validated)
    }

    /// 暂存整个仓库的改动（`git add -A`；`.trequest/` 等被 `.gitignore` 忽略的不会进来）。
    public func stageAll() throws {
        try ensureRepository()
        try runChecked(["--literal-pathspecs", "add", "-A"])
    }

    /// 取消暂存指定路径（保留工作区改动）。
    public func unstage(paths: [String]) throws {
        let validated = try GitArgumentValidator.validatePaths(paths)
        try ensureRepository()
        try runChecked(["--literal-pathspecs", "reset", "-q", "HEAD", "--"] + validated)
    }

    /// 取消全部暂存（`git reset -q`，工作区改动保留；尚无提交的仓库也可用）。
    public func unstageAll() throws {
        try ensureRepository()
        try runChecked(["reset", "-q"])
    }

    /// 提交已暂存的改动，返回新提交的完整哈希。
    ///
    /// - 提交信息 trim 后为空 → `GitError.invalidArgument`（不会调用 git）；
    /// - 没配置 `user.name` / `user.email` → `GitError.identityMissing`；
    /// - 没有可提交的改动 → `GitError.nothingToCommit`；
    /// - 不传 `--no-verify`（仓库自己的 hooks 照常生效）。
    @discardableResult
    public func commit(message: String) throws -> String {
        let trimmed = try GitArgumentValidator.validateCommitMessage(message)
        try ensureRepository()
        let arguments = ["commit", "-m", trimmed]
        let result = try runner.run(arguments, repository: repositoryURL)
        guard result.exitCode == 0 else {
            throw classifyFailure(result, arguments: arguments)
        }
        let head = try runChecked(["rev-parse", "HEAD"])
        return head.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 最近提交（新的在前）：完整 / 短哈希、作者名 / 邮箱、ISO 时间、标题。空仓库（尚无提交）返回空数组。
    public func recentCommits(limit: Int = GitClient.defaultCommitLimit) throws -> [GitCommit] {
        let count = try GitArgumentValidator.validateLimit(limit)
        try ensureRepository()
        guard count > 0 else { return [] }
        let headCheck = try runner.run(["rev-parse", "--verify", "--quiet", "HEAD"], repository: repositoryURL)
        guard headCheck.exitCode == 0 else { return [] }
        let format = "%H%x1f%h%x1f%an%x1f%ae%x1f%aI%x1f%s"
        let result = try runChecked(["log", "-n", String(count), "-z", "--format=\(format)"])
        return GitCommitParser.parse(logOutput: result.stdout)
    }

    // MARK: - 远端：fetch / pull / push

    /// 仓库配置的远端名（`git remote`）。
    public func remotes() throws -> [String] {
        try ensureRepository()
        let result = try runChecked(["remote"])
        return Self.lines(result.stdout)
    }

    /// 抓取远端更新（不改工作区）。
    @discardableResult
    public func fetch() throws -> String {
        try ensureRepository()
        guard defaultRemote(from: try remotes()) != nil else { throw GitError.noRemote }
        let result = try runner.run(["fetch"], repository: repositoryURL)
        guard result.exitCode == 0 else {
            throw classifyFailure(result, arguments: ["fetch"])
        }
        return Self.combinedOutput(result)
    }

    /// 拉取当前分支的上游。
    ///
    /// - `.ffOnly`（默认）：`git pull --ff-only`。本地与远端分叉时抛 `GitError.fastForwardNotPossible`，
    ///   **不进入 merge 状态**、不改工作区。
    /// - `.merge`：`git pull --ff --no-rebase --no-edit`。出现冲突时 git 停在冲突状态（工作区文件带冲突标记、
    ///   `status().conflicted` 非空），抛 `GitError.conflict(files:)`，**不自动解决**；用户处理后可 `abortMerge()`。
    /// - 没有远端 → `noRemote`；当前分支没有上游 → `noUpstream`；detached HEAD → `detachedHEAD`；需要凭据 → `authFailed`。
    public func pull(strategy: GitPullStrategy = .ffOnly) throws -> GitSyncResult {
        try ensureRepository()
        guard let branch = try currentBranch() else { throw GitError.detachedHEAD }
        guard defaultRemote(from: try remotes()) != nil else { throw GitError.noRemote }
        guard try upstreamName() != nil else { throw GitError.noUpstream(branch: branch) }

        let before = try headOID()
        let arguments: [String]
        switch strategy {
        case .ffOnly:
            arguments = ["pull", "--ff-only", "--no-rebase", "--no-edit"]
        case .merge:
            arguments = ["pull", "--ff", "--no-rebase", "--no-edit"]
        }
        let result = try runner.run(arguments, repository: repositoryURL)
        if result.exitCode != 0 {
            let combined = result.stderr + "\n" + result.stdout
            if GitFailureClassifier.isFastForwardNotPossible(combined) {
                throw GitError.fastForwardNotPossible
            }
            if strategy == .merge, !GitFailureClassifier.isAuthFailure(combined) {
                // 冲突：git 已停在冲突状态（MERGE_HEAD 存在、工作区带冲突标记），这里只报告，不解决。
                let conflicted = (try? status())?.conflicted ?? []
                if !conflicted.isEmpty {
                    throw GitError.conflict(files: conflicted)
                }
            }
            throw classifyFailure(result, arguments: arguments)
        }
        let after = try headOID()
        return GitSyncResult(output: Self.combinedOutput(result), didUpdate: before != after)
    }

    /// 中止进行中的合并（`git merge --abort`），工作区恢复到合并前。
    /// 当前没有合并 → `GitError.noMergeInProgress`。
    public func abortMerge() throws {
        try ensureRepository()
        let arguments = ["merge", "--abort"]
        let result = try runner.run(arguments, repository: repositoryURL)
        guard result.exitCode == 0 else {
            if GitFailureClassifier.isNoMergeInProgress(result.stderr + result.stdout) {
                throw GitError.noMergeInProgress
            }
            throw classifyFailure(result, arguments: arguments)
        }
    }

    /// 推送当前分支。
    ///
    /// - 已配置上游：`git push`（推到上游分支）；
    /// - `setUpstream: true`：`git push --set-upstream <remote> <branch>`（首次推送并建立上游；默认远端见 `defaultRemote`）；
    /// - 未配置上游且 `setUpstream == false` → `GitError.noUpstream(branch:)`；
    /// - 没有远端 → `noRemote`；detached HEAD → `detachedHEAD`；需要凭据 → `authFailed`。
    /// - **不提供 `--force`**（不强制推送）；非快进被拒 → `commandFailed`（stderr 摘要含 `non-fast-forward` / `fetch first`）。
    public func push(setUpstream: Bool = false) throws -> GitSyncResult {
        try ensureRepository()
        guard let branch = try currentBranch() else { throw GitError.detachedHEAD }
        guard let remote = defaultRemote(from: try remotes()) else { throw GitError.noRemote }
        let arguments: [String]
        if setUpstream {
            arguments = ["push", "--set-upstream", remote, branch]
        } else if try upstreamName() != nil {
            arguments = ["push"]
        } else {
            throw GitError.noUpstream(branch: branch)
        }
        let result = try runner.run(arguments, repository: repositoryURL)
        guard result.exitCode == 0 else {
            throw classifyFailure(result, arguments: arguments)
        }
        let output = Self.combinedOutput(result)
        let updated = output.contains("->") && !output.contains("Everything up-to-date")
        return GitSyncResult(output: output, didUpdate: updated)
    }

    /// 相对上游的领先 / 落后提交数（`git rev-list --left-right --count HEAD...@{u}`）。
    public func aheadBehind() throws -> GitAheadBehind {
        try ensureRepository()
        guard let branch = try currentBranch() else { throw GitError.detachedHEAD }
        guard try upstreamName() != nil else { throw GitError.noUpstream(branch: branch) }
        let arguments = ["rev-list", "--left-right", "--count", "HEAD...@{u}"]
        let result = try runChecked(arguments)
        let parts = result.stdout.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" })
        guard parts.count >= 2, let ahead = Int(parts[0]), let behind = Int(parts[1]) else {
            throw GitError.commandFailed(command: "git rev-list", exitCode: result.exitCode, stderrSummary: "无法解析 ahead/behind 输出")
        }
        return GitAheadBehind(ahead: ahead, behind: behind)
    }

    // MARK: - 内部辅助

    /// 当前分支的上游全名（如 `origin/main`）；没配上游返回 nil。
    func upstreamName() throws -> String? {
        let result = try runner.run(
            ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"],
            repository: repositoryURL
        )
        guard result.exitCode == 0 else { return nil }
        let name = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// HEAD 的完整哈希；尚无提交返回 nil。
    private func headOID() throws -> String? {
        let result = try runner.run(["rev-parse", "--verify", "--quiet", "HEAD"], repository: repositoryURL)
        guard result.exitCode == 0 else { return nil }
        let oid = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return oid.isEmpty ? nil : oid
    }

    /// 默认远端：优先 `origin`；没有 `origin` 但只有一个远端时用那个；否则 nil。
    func defaultRemote(from remotes: [String]) -> String? {
        if remotes.contains("origin") { return "origin" }
        if remotes.count == 1 { return remotes[0] }
        return nil
    }

    @discardableResult
    private func runChecked(_ arguments: [String]) throws -> GitCommandResult {
        let result = try runner.run(arguments, repository: repositoryURL)
        guard result.exitCode == 0 else {
            throw classifyFailure(result, arguments: arguments)
        }
        return result
    }

    /// 把退出码非 0 的结果分类成具体 `GitError`。
    func classifyFailure(_ result: GitCommandResult, arguments: [String]) -> GitError {
        let command = GitRunner.commandName(for: arguments)
        let combined = result.stderr + "\n" + result.stdout
        let summarySource = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? result.stdout : result.stderr
        let summary = GitErrorSummarizer.summarize(summarySource)
        if GitFailureClassifier.isAuthFailure(combined) {
            return .authFailed(stderrSummary: summary)
        }
        if GitFailureClassifier.isIdentityMissing(combined) {
            return .identityMissing(stderrSummary: summary)
        }
        if GitFailureClassifier.isNothingToCommit(combined) {
            return .nothingToCommit
        }
        if GitFailureClassifier.isFastForwardNotPossible(combined) {
            return .fastForwardNotPossible
        }
        return .commandFailed(command: command, exitCode: result.exitCode, stderrSummary: summary)
    }

    private static func lines(_ output: String) -> [String] {
        output
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private static func combinedOutput(_ result: GitCommandResult) -> String {
        [result.stdout, result.stderr]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }
}
