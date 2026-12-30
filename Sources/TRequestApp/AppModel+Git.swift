import Foundation
import TRequestCore

/// Git 面板的 AppModel 部分（状态定义在 `AppModel.swift` 的「Git」节；纯逻辑与协议在 `GitSupport.swift`，界面在 `GitPanelView.swift`）。
///
/// 线程模型：
/// - 所有 `@Published` 状态只在主线程改（`AppModel` 是 `@MainActor`）；
/// - 每次 Git 调用都在 `Task.detached` 里跑（`GitClient` 同步阻塞，不卡主线程）；
/// - 换项目时 `gitGeneration` +1、`gitService` 重建：迟到的旧项目结果按代次丢弃；
/// - **不轮询、不设定时器**：只在项目打开 / 保存后、面板打开时、操作完成后刷新一次。
///
/// 冲突策略（PRD §3）：拉取（仅快进）不能快进 → 不进入 merge，提示可试「合并并拉取」；
/// 合并拉取出现冲突 → git 停在冲突状态，面板红色 / 橙色提示条列出冲突文件，**不自动解决**，
/// 只提供「中止合并」（`abortMerge()`）。
extension AppModel {

    /// 最近提交列表取的条数。
    nonisolated static let gitCommitLimit = 8

    // MARK: - 项目切换 / 绑定

    /// 换项目时清空 Git 面板的全部状态（`apply(store:)` 开头调；随后会 `bindGitService` + `refreshGitStatus`）。
    func resetGitForProjectChange() {
        gitGeneration += 1
        gitDiffGeneration += 1
        gitRefreshTask?.cancel()
        gitRefreshTask = nil
        gitDiffTask?.cancel()
        gitDiffTask = nil
        gitService = nil
        gitEnabled = false
        gitState = nil
        gitBusy = false
        gitOperationNote = nil
        gitPullMergeHint = false
        gitCommitMessage = ""
        gitSelectedChange = nil
        gitDiff = .none
    }

    /// 按项目目录建 Git 服务（`apply(store:)` 设好 `projectURL` 后调）。没有项目 → nil（不调 git）。
    func bindGitService(for projectRoot: URL?) {
        gitService = projectRoot.flatMap { gitServiceFactory($0) }
    }

    // MARK: - 后台刷新（不轮询）

    /// 后台刷新 Git 状态（项目打开 / 保存后、面板打开时、操作完成后调）。不阻塞主线程。
    func refreshGitStatus() {
        gitRefreshTask?.cancel()
        gitRefreshTask = Task { [weak self] in
            await self?.performGitRefresh()
        }
    }

    /// 真正跑一次刷新的 async 版本（`refreshGitStatus()` 里调；测试可直接 await）。
    func performGitRefresh() async {
        guard let service = gitService, projectURL != nil else {
            gitEnabled = false
            gitState = nil
            return
        }
        let generation = gitGeneration
        if gitState == nil {
            gitState = .loading
        }
        let result: Result<GitSnapshot, Error> = await Task.detached(priority: .userInitiated) {
            Result { try Self.readGitSnapshot(using: service) }
        }.value
        guard generation == gitGeneration, !Task.isCancelled else { return }
        switch result {
        case .success(let snapshot):
            gitEnabled = true
            gitState = .loaded(snapshot.status, branches: snapshot.branches, commits: snapshot.commits)
            reconcileGitSelection(with: snapshot.status)
        case .failure(let error):
            if let git = error as? GitError, case .notARepository = git {
                // 不是 Git 仓库：状态回到 nil（面板显示「当前项目不是 Git 仓库」）。
                gitEnabled = false
                gitState = nil
                gitSelectedChange = nil
                gitDiff = .none
            } else {
                gitEnabled = true
                gitState = .failed(GitErrorText.message(for: error))
            }
        }
    }

    /// 一次刷新要读的三样东西（都在后台线程）。
    struct GitSnapshot: Sendable {
        let status: GitStatus
        let branches: [GitBranch]
        let commits: [GitCommit]
    }

    nonisolated static func readGitSnapshot(using service: any GitServicing) throws -> GitSnapshot {
        let status = try service.status()
        let branches = try service.branches(includeRemote: true)
        let commits = try service.recentCommits(limit: gitCommitLimit)
        return GitSnapshot(status: status, branches: branches, commits: commits)
    }

    /// 刷新后让选中行跟着新状态走：路径还在原分区 → 保留（内容变了就重载 diff）；不在了 → 清空选中。
    func reconcileGitSelection(with status: GitStatus) {
        guard let selected = gitSelectedChange else { return }
        let rows = GitChangeList.rows(from: status)
        if let updated = rows.first(where: { $0.id == selected.id }) {
            if updated != selected { gitSelectedChange = updated }
        } else {
            gitSelectedChange = nil
        }
    }

    // MARK: - 选中文件 → diff

    /// 选中行变化后加载 diff（`gitSelectedChange` 的 didSet 调；面板点行也可以直接调）。
    func scheduleGitDiffLoad() {
        gitDiffGeneration += 1
        gitDiffTask?.cancel()
        gitDiffTask = nil
        guard let row = gitSelectedChange else {
            gitDiff = .none
            return
        }
        if row.section == .untracked {
            // `git diff` 看不到未跟踪文件：给占位提示，不调后台。
            gitDiff = .hint(L10n.t("未跟踪文件：还没有纳入 Git，暂存后才会出现在 diff 里。", "Untracked file: not in Git yet — it appears in the diff once staged."))
            return
        }
        let generation = gitDiffGeneration
        gitDiff = .loading(path: row.path, staged: row.staged)
        gitDiffTask = Task { [weak self] in
            await self?.loadGitDiff(for: row, generation: generation)
        }
    }

    /// 读一个文件的 diff（暂存区 / 工作区按 `row.staged`）；迟到的结果按 `gitDiffGeneration` 丢弃。
    func loadGitDiff(for row: GitChangeRow, generation: Int? = nil) async {
        let gen = generation ?? gitDiffGeneration
        guard let service = gitService else { return }
        let staged = row.staged
        let path = row.path
        let result: Result<String, Error> = await Task.detached(priority: .userInitiated) {
            Result { try service.diff(staged: staged, maxBytes: GitClient.defaultDiffMaxBytes, paths: [path]) }
        }.value
        guard gen == gitDiffGeneration, gitSelectedChange?.id == row.id else { return }
        switch result {
        case .success(let text):
            gitDiff = .loaded(path: path, staged: staged, text: text)
        case .failure(let error):
            gitDiff = .failed(path: path, staged: staged, message: GitErrorText.message(for: error))
        }
    }

    // MARK: - 操作（暂存 / 取消暂存 / 提交）

    /// 暂存指定路径（暂存成功后自动刷新状态）。
    @discardableResult
    func gitStage(paths: [String]) async -> Bool {
        guard !paths.isEmpty else {
            setGitOperationNote(L10n.t("没有选中要暂存的文件", "No files selected to stage"))
            return false
        }
        let note = paths.count == 1
            ? L10n.t("已暂存 \(paths[0])", "Staged \(paths[0])")
            : L10n.t("已暂存 \(paths.count) 个文件", "Staged \(paths.count) files")
        return await runGit(note: note, ignorePullHint: true) { service in
            try service.stage(paths: paths)
        }
    }

    /// 暂存整个仓库的改动（`git add -A`）。
    @discardableResult
    func gitStageAll() async -> Bool {
        await runGit(note: L10n.t("已暂存全部改动", "Staged all changes"), ignorePullHint: true) { service in
            try service.stageAll()
        }
    }

    /// 取消暂存指定路径（工作区改动保留）。
    @discardableResult
    func gitUnstage(paths: [String]) async -> Bool {
        guard !paths.isEmpty else {
            setGitOperationNote(L10n.t("没有选中要取消暂存的文件", "No files selected to unstage"))
            return false
        }
        let note = paths.count == 1
            ? L10n.t("已取消暂存 \(paths[0])", "Unstaged \(paths[0])")
            : L10n.t("已取消暂存 \(paths.count) 个文件", "Unstaged \(paths.count) files")
        return await runGit(note: note, ignorePullHint: true) { service in
            try service.unstage(paths: paths)
        }
    }

    /// 取消全部暂存。
    @discardableResult
    func gitUnstageAll() async -> Bool {
        await runGit(note: L10n.t("已取消全部暂存", "Unstaged all changes"), ignorePullHint: true) { service in
            try service.unstageAll()
        }
    }

    /// 提交已暂存的改动。提交信息 trim 后为空 → 前端直接拦下（不调 git）。成功后清空输入并刷新。
    @discardableResult
    func gitCommit(message text: String? = nil) async -> Bool {
        let raw = (text ?? gitCommitMessage).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            setGitOperationNote(L10n.t("提交信息不能为空", "Commit message cannot be empty"))
            return false
        }
        guard let service = gitService, projectURL != nil else {
            setGitOperationNote(L10n.t("请先打开项目", "Open a project first"))
            return false
        }
        let generation = gitGeneration
        gitBusy = true
        defer { if generation == gitGeneration { gitBusy = false } }
        let result: Result<String, Error> = await Task.detached(priority: .userInitiated) {
            Result { try service.commit(message: raw) }
        }.value
        guard generation == gitGeneration else { return false }
        gitPullMergeHint = false
        await performGitRefresh()
        switch result {
        case .success(let hash):
            gitCommitMessage = ""
            let short = hash.count > 7 ? String(hash.prefix(7)) : hash
            setGitOperationNote(short.isEmpty ? L10n.t("已提交", "Committed") : L10n.t("已提交 \(short)", "Committed \(short)"))
            return true
        case .failure(let error):
            reportGitFailure(error)
            return false
        }
    }

    // MARK: - 远端：拉取 / 推送 / 获取 / 中止合并

    /// 拉取当前分支上游。默认「仅快进」；不能快进 → `gitPullMergeHint = true`（面板提示可改「合并并拉取」）。
    /// 「合并并拉取」冲突 → git 停在冲突状态，`GitError.conflict` 映射成中文提示，状态刷新后冲突文件列在面板里，**不自动解决**。
    @discardableResult
    func gitPull(strategy: GitPullStrategy = .ffOnly) async -> Bool {
        guard let service = gitService, projectURL != nil else {
            setGitOperationNote(L10n.t("请先打开项目", "Open a project first"))
            return false
        }
        let generation = gitGeneration
        gitBusy = true
        defer { if generation == gitGeneration { gitBusy = false } }
        let result: Result<GitSyncResult, Error> = await Task.detached(priority: .userInitiated) {
            Result { try service.pull(strategy: strategy) }
        }.value
        guard generation == gitGeneration else { return false }
        switch result {
        case .success(let sync):
            gitPullMergeHint = false
            await performGitRefresh()
            let updatedNote = strategy == .merge
                ? L10n.t("已合并更新", "Pulled with merge")
                : L10n.t("已快进更新", "Pulled with fast-forward")
            setGitOperationNote(sync.didUpdate
                ? updatedNote
                : L10n.t("已是最新，没有需要拉取的内容", "Already up to date — nothing to pull"))
            return true
        case .failure(let error):
            await performGitRefresh()
            reportGitFailure(error)
            return false
        }
    }

    /// 中止进行中的合并（`git merge --abort`），工作区恢复到合并前。
    @discardableResult
    func gitAbortMerge() async -> Bool {
        guard let service = gitService, projectURL != nil else {
            setGitOperationNote(L10n.t("请先打开项目", "Open a project first"))
            return false
        }
        let generation = gitGeneration
        gitBusy = true
        defer { if generation == gitGeneration { gitBusy = false } }
        let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
            Result { try service.abortMerge() }
        }.value
        guard generation == gitGeneration else { return false }
        switch result {
        case .success:
            gitPullMergeHint = false
            await performGitRefresh()
            setGitOperationNote(L10n.t("已中止合并，工作区已恢复", "Merge aborted — your working tree is restored"))
            return true
        case .failure(let error):
            await performGitRefresh()
            reportGitFailure(error)
            return false
        }
    }

    /// 抓取远端更新（不改工作区）。
    @discardableResult
    func gitFetch() async -> Bool {
        guard let service = gitService, projectURL != nil else {
            setGitOperationNote(L10n.t("请先打开项目", "Open a project first"))
            return false
        }
        let generation = gitGeneration
        gitBusy = true
        defer { if generation == gitGeneration { gitBusy = false } }
        let result: Result<String, Error> = await Task.detached(priority: .userInitiated) {
            Result { try service.fetch() }
        }.value
        guard generation == gitGeneration else { return false }
        switch result {
        case .success:
            await performGitRefresh()
            setGitOperationNote(L10n.t("已获取远端更新", "Fetched remote updates"))
            return true
        case .failure(let error):
            await performGitRefresh()
            reportGitFailure(error)
            return false
        }
    }

    /// 推送当前分支。`setUpstream: true` → `git push --set-upstream <remote> <branch>`（无上游时首次推送用）。
    @discardableResult
    func gitPush(setUpstream: Bool = false) async -> Bool {
        guard let service = gitService, projectURL != nil else {
            setGitOperationNote(L10n.t("请先打开项目", "Open a project first"))
            return false
        }
        let generation = gitGeneration
        gitBusy = true
        defer { if generation == gitGeneration { gitBusy = false } }
        let result: Result<GitSyncResult, Error> = await Task.detached(priority: .userInitiated) {
            Result { try service.push(setUpstream: setUpstream) }
        }.value
        guard generation == gitGeneration else { return false }
        switch result {
        case .success(let sync):
            await performGitRefresh()
            if !sync.didUpdate {
                setGitOperationNote(L10n.t("远端已是最新，没有需要推送的提交", "Remote is already up to date — nothing to push"))
            } else {
                setGitOperationNote(setUpstream
                    ? L10n.t("已推送并设置上游", "Pushed and set upstream")
                    : L10n.t("已推送", "Pushed"))
            }
            return true
        case .failure(let error):
            await performGitRefresh()
            reportGitFailure(error)
            return false
        }
    }

    /// 面板「推送」按钮：已配置上游走 `git push`；没有上游时首次自动走 `git push --set-upstream`。
    @discardableResult
    func gitPushFromPanel() async -> Bool {
        let hasUpstream = gitState?.loadedStatus?.upstream != nil
        return await gitPush(setUpstream: !hasUpstream)
    }

    // MARK: - 分支

    /// 切换到一个本地分支（分支名交给 `GitClient` 校验，失败按 `GitError` 映射中文提示；失败不清面板数据）。
    @discardableResult
    func gitCheckoutBranch(name: String) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            setGitOperationNote(L10n.t("分支名不能为空", "Branch name cannot be empty"))
            return false
        }
        // 切换失败（例如会被未提交改动覆盖）：runGit 已刷新状态（保留原有数据），只给错误提示。
        return await runGit(note: L10n.t("已切换到分支 \(trimmed)", "Switched to branch \(trimmed)"), ignorePullHint: true) { service in
            try service.checkoutBranch(name: trimmed, create: false)
        }
    }

    /// 新建分支并立即切换（`git switch --create`）。
    @discardableResult
    func gitCreateBranch(name: String) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            setGitOperationNote(L10n.t("分支名不能为空", "Branch name cannot be empty"))
            return false
        }
        return await runGit(note: L10n.t("已新建并切换到分支 \(trimmed)", "Created and switched to branch \(trimmed)"), ignorePullHint: true) { service in
            try service.checkoutBranch(name: trimmed, create: true)
        }
    }

    /// 切到列表里选中的分支：本地分支原样；远端跟踪分支去掉远端前缀（`git switch` 会 DWIM 建本地跟踪分支）。
    @discardableResult
    func gitSwitch(to branch: GitBranch) async -> Bool {
        await gitCheckoutBranch(name: GitBranchSupport.checkoutName(for: branch))
    }

    // MARK: - 内部辅助

    /// 结果提示的清理：关闭「可合并拉取」引导提示。
    func dismissGitPullMergeHint() {
        gitPullMergeHint = false
    }

    /// 设置面板操作提示（同时写全局 `message`，主窗口底部也看得到）。
    func setGitOperationNote(_ note: String?) {
        gitOperationNote = note
        if let note { message = note }
    }

    /// 把失败映射成中文提示；`fastForwardNotPossible` 额外打开「合并并拉取」引导。
    func reportGitFailure(_ error: Error) {
        if let git = error as? GitError, git == .fastForwardNotPossible {
            gitPullMergeHint = true
        }
        let text = GitErrorText.message(for: error)
        gitOperationNote = text
        message = text
    }

    /// 跑一次「成功后有固定提示、完成后刷新」的 Git 操作（暂存 / 取消暂存 / 切换分支）。
    @discardableResult
    private func runGit(note: String, ignorePullHint: Bool, _ work: @escaping @Sendable (any GitServicing) throws -> Void) async -> Bool {
        guard let service = gitService, projectURL != nil else {
            setGitOperationNote(L10n.t("请先打开项目", "Open a project first"))
            return false
        }
        let generation = gitGeneration
        gitBusy = true
        defer { if generation == gitGeneration { gitBusy = false } }
        let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
            Result { try work(service) }
        }.value
        guard generation == gitGeneration else { return false }
        switch result {
        case .success:
            if ignorePullHint { gitPullMergeHint = false }
            await performGitRefresh()
            setGitOperationNote(note)
            return true
        case .failure(let error):
            await performGitRefresh()
            reportGitFailure(error)
            return false
        }
    }
}
