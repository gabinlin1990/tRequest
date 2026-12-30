import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// Git 面板 App 接线：`GitServicing` 抽象 + `AppModel` 的 Git 状态 / 操作 / 错误映射 / 冲突流程，
/// 以及纯逻辑（变更列表分区、错误文案、diff 分类、分支切换名、时间文案）。
/// 全部用 `FakeGitService`（不跑真 git、不起子进程、不弹窗口、不启 GUI）。
@MainActor
final class GitAppModelTests: XCTestCase {

    // MARK: - Fake Git 服务

    final class FakeGitService: GitServicing, @unchecked Sendable {
        private let lock = NSLock()
        private func withLock<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }

        // 结果配置
        private var _isRepository = true
        private var _statusResult: Result<GitStatus, Error> = .success(GitStatus())
        private var _branchesResult: Result<[GitBranch], Error> = .success([])
        private var _commitsResult: Result<[GitCommit], Error> = .success([])
        private var _diffResult: Result<String, Error> = .success("")
        private var _commitResult: Result<String, Error> = .success(String(repeating: "a", count: 40))
        private var _pullResult: Result<GitSyncResult, Error> = .success(GitSyncResult(output: "updated", didUpdate: true))
        private var _pushResult: Result<GitSyncResult, Error> = .success(GitSyncResult(output: "updated", didUpdate: true))
        private var _fetchResult: Result<String, Error> = .success("")
        private var _abortError: Error?
        private var _stageError: Error?
        private var _unstageError: Error?
        private var _checkoutError: Error?

        // 记录
        private var _calls: [String] = []
        private var _diffRequests: [(staged: Bool, paths: [String]?, maxBytes: Int)] = []
        private var _stagedPaths: [[String]] = []
        private var _unstagedPaths: [[String]] = []
        private var _commitMessages: [String] = []
        private var _checkouts: [(name: String, create: Bool)] = []
        private var _pullStrategies: [GitPullStrategy] = []
        private var _pushSetUpstream: [Bool] = []
        private var _commitLimits: [Int] = []

        // 配置入口
        func setRepository(_ value: Bool) { withLock { _isRepository = value } }
        func setStatusResult(_ result: Result<GitStatus, Error>) { withLock { _statusResult = result } }
        func setStatus(_ status: GitStatus) { setStatusResult(.success(status)) }
        func setBranches(_ branches: [GitBranch]) { withLock { _branchesResult = .success(branches) } }
        func setCommits(_ commits: [GitCommit]) { withLock { _commitsResult = .success(commits) } }
        func setDiffResult(_ result: Result<String, Error>) { withLock { _diffResult = result } }
        func setCommitResult(_ result: Result<String, Error>) { withLock { _commitResult = result } }
        func setPullResult(_ result: Result<GitSyncResult, Error>) { withLock { _pullResult = result } }
        func setPushResult(_ result: Result<GitSyncResult, Error>) { withLock { _pushResult = result } }
        func setFetchResult(_ result: Result<String, Error>) { withLock { _fetchResult = result } }
        func setAbortError(_ error: Error?) { withLock { _abortError = error } }
        func setStageError(_ error: Error?) { withLock { _stageError = error } }
        func setUnstageError(_ error: Error?) { withLock { _unstageError = error } }
        func setCheckoutError(_ error: Error?) { withLock { _checkoutError = error } }

        // 只读记录
        var calls: [String] { withLock { _calls } }
        var statusCallCount: Int { withLock { _calls.filter { $0 == "status" }.count } }
        var stagedPaths: [[String]] { withLock { _stagedPaths } }
        var unstagedPaths: [[String]] { withLock { _unstagedPaths } }
        var commitMessages: [String] { withLock { _commitMessages } }
        var checkouts: [(name: String, create: Bool)] { withLock { _checkouts } }
        var pullStrategies: [GitPullStrategy] { withLock { _pullStrategies } }
        var pushSetUpstream: [Bool] { withLock { _pushSetUpstream } }
        var commitLimits: [Int] { withLock { _commitLimits } }
        var diffRequests: [(staged: Bool, paths: [String]?, maxBytes: Int)] { withLock { _diffRequests } }

        // GitServicing
        var isRepository: Bool { withLock { _isRepository } }

        func status() throws -> GitStatus {
            let result = withLock { _calls.append("status"); return _statusResult }
            return try result.get()
        }

        func branches(includeRemote: Bool) throws -> [GitBranch] {
            let result = withLock { _calls.append("branches"); return _branchesResult }
            return try result.get()
        }

        func checkoutBranch(name: String, create: Bool) throws {
            let error = withLock {
                _calls.append("checkout")
                _checkouts.append((name, create))
                return _checkoutError
            }
            if let error { throw error }
        }

        func diff(staged: Bool, maxBytes: Int, paths: [String]?) throws -> String {
            let result = withLock {
                _calls.append("diff")
                _diffRequests.append((staged, paths, maxBytes))
                return _diffResult
            }
            return try result.get()
        }

        func stage(paths: [String]) throws {
            let error = withLock {
                _calls.append("stage")
                _stagedPaths.append(paths)
                return _stageError
            }
            if let error { throw error }
        }

        func stageAll() throws {
            let error = withLock { _calls.append("stageAll"); return _stageError }
            if let error { throw error }
        }

        func unstage(paths: [String]) throws {
            let error = withLock {
                _calls.append("unstage")
                _unstagedPaths.append(paths)
                return _unstageError
            }
            if let error { throw error }
        }

        func unstageAll() throws {
            let error = withLock { _calls.append("unstageAll"); return _unstageError }
            if let error { throw error }
        }

        func commit(message: String) throws -> String {
            let result = withLock {
                _calls.append("commit")
                _commitMessages.append(message)
                return _commitResult
            }
            return try result.get()
        }

        func recentCommits(limit: Int) throws -> [GitCommit] {
            let result = withLock {
                _calls.append("recentCommits")
                _commitLimits.append(limit)
                return _commitsResult
            }
            return try result.get()
        }

        func fetch() throws -> String {
            let result = withLock { _calls.append("fetch"); return _fetchResult }
            return try result.get()
        }

        func pull(strategy: GitPullStrategy) throws -> GitSyncResult {
            let result = withLock {
                _calls.append("pull")
                _pullStrategies.append(strategy)
                return _pullResult
            }
            return try result.get()
        }

        func abortMerge() throws {
            let error = withLock { _calls.append("abortMerge"); return _abortError }
            if let error { throw error }
        }

        func push(setUpstream: Bool) throws -> GitSyncResult {
            let result = withLock {
                _calls.append("push")
                _pushSetUpstream.append(setUpstream)
                return _pushResult
            }
            return try result.get()
        }

        func remotes() throws -> [String] {
            withLock { _calls.append("remotes") }
            return ["origin"]
        }
    }

    // MARK: - 夹具

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-app-git-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    /// 建一个已打开临时项目的 AppModel；Git 服务走注入的 fake（`gitServiceFactory`）。
    private func makeModel(root: URL, service: FakeGitService) -> AppModel {
        let model = AppModel()
        model.gitServiceFactory = { _ in service }
        model.openOrCreateProject(at: root)
        return model
    }

    private func waitUntil(timeout: TimeInterval = 4, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private func sampleCommits() -> [GitCommit] {
        [
            GitCommit(
                hash: String(repeating: "b", count: 40),
                shortHash: "bbbbbbb",
                authorName: "Tester",
                authorEmail: "tester@example.com",
                dateISO8601: "2026-12-31T01:00:00+08:00",
                date: Date(timeIntervalSince1970: 1_798_102_800),
                subject: "feat: git panel"
            )
        ]
    }

    private func sampleBranches() -> [GitBranch] {
        [
            GitBranch(name: "main", isCurrent: true, isRemote: false),
            GitBranch(name: "feature/x", isCurrent: false, isRemote: false),
            GitBranch(name: "origin/main", isCurrent: false, isRemote: true)
        ]
    }

    // MARK: - 无项目 / 探测

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    func testNoProjectDoesNotTouchGit() async {
        let service = FakeGitService()
        let model = AppModel()
        model.gitServiceFactory = { _ in service }

        XCTAssertNil(model.gitState)
        XCTAssertFalse(model.gitEnabled)
        XCTAssertNil(model.gitService)

        model.refreshGitStatus()
        await model.performGitRefresh()
        XCTAssertNil(model.gitState)
        XCTAssertFalse(model.gitEnabled)
        XCTAssertTrue(service.calls.isEmpty, "没打开项目不应调用 git：\(service.calls)")

        let staged = await model.gitStage(paths: ["a.txt"])
        XCTAssertFalse(staged)
        let committed = await model.gitCommit(message: "msg")
        XCTAssertFalse(committed)
        let pulled = await model.gitPull(strategy: .ffOnly)
        XCTAssertFalse(pulled)
        let pushed = await model.gitPush(setUpstream: false)
        XCTAssertFalse(pushed)
        XCTAssertTrue(service.calls.isEmpty, "没打开项目不应调用 git：\(service.calls)")
        XCTAssertEqual(model.gitOperationNote, "请先打开项目")
        XCTAssertNil(model.gitState)
    }

    func testProjectProbeLoadsStatusBranchesAndCommits() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        let status = GitStatus(branch: "main", upstream: "origin/main", ahead: 2, behind: 1, modified: ["a.txt"])
        service.setStatus(status)
        service.setBranches(sampleBranches())
        service.setCommits(sampleCommits())

        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()
        // 打开项目时排的后台刷新（`refreshGitStatus`）和这里直接 await 的刷新各读一次；
        // 等它真的跑完再断言（不然是时序竞争：慢机器 / 快机器表现不同，Q25）。
        _ = await waitUntil { service.commitLimits.count >= 2 }

        XCTAssertTrue(model.gitEnabled)
        XCTAssertEqual(model.gitState, .loaded(status, branches: sampleBranches(), commits: sampleCommits()))
        XCTAssertEqual(service.commitLimits, [AppModel.gitCommitLimit, AppModel.gitCommitLimit])
        XCTAssertTrue(service.calls.contains("branches"))
        XCTAssertTrue(service.calls.contains("recentCommits"))
        XCTAssertEqual(model.gitState?.loadedStatus, status)
        XCTAssertEqual(model.gitState?.loadedBranches.count, 3)
        XCTAssertEqual(model.gitState?.loadedCommits.first?.shortHash, "bbbbbbb")
    }

    func testNonRepositoryProjectLeavesGitStateNil() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        service.setStatusResult(.failure(GitError.notARepository(path: root.path)))

        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()

        XCTAssertFalse(model.gitEnabled)
        XCTAssertNil(model.gitState)
        XCTAssertNil(model.gitSelectedChange)
        XCTAssertEqual(model.gitDiff, .none)
    }

    func testGitUnavailableShowsFailedState() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        service.setStatusResult(.failure(GitError.gitNotFound(path: "/usr/bin/git")))

        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()

        XCTAssertTrue(model.gitEnabled)
        guard case .failed(let text) = model.gitState else {
            return XCTFail("期望 failed，实际：\(String(describing: model.gitState))")
        }
        XCTAssertTrue(text.contains("找不到 git"), text)
    }

    // MARK: - 暂存 / 取消暂存 / 提交

    func testStagePathsRefreshesStatusAndNotes() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        service.setStatus(GitStatus(branch: "main", modified: ["a.txt"]))
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()

        service.setStatus(GitStatus(branch: "main", staged: ["a.txt"]))
        let ok = await model.gitStage(paths: ["a.txt"])
        XCTAssertTrue(ok)
        XCTAssertEqual(service.stagedPaths, [["a.txt"]])
        XCTAssertEqual(model.gitOperationNote, "已暂存 a.txt")
        XCTAssertEqual(model.message, "已暂存 a.txt")
        XCTAssertEqual(model.gitState?.loadedStatus?.staged, ["a.txt"])
        XCTAssertEqual(model.gitState?.loadedStatus?.modified, [])
        XCTAssertFalse(model.gitBusy)
    }

    func testStageAllAndUnstagePaths() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()

        let stageAllOK = await model.gitStageAll()
        XCTAssertTrue(stageAllOK)
        XCTAssertTrue(service.calls.contains("stageAll"))
        XCTAssertEqual(model.gitOperationNote, "已暂存全部改动")

        service.setStatus(GitStatus(branch: "main", staged: ["a.txt"]))
        service.setStageError(GitError.authFailed(stderrSummary: "Authentication failed"))
        let failed = await model.gitStage(paths: ["b.txt"])
        XCTAssertFalse(failed)
        XCTAssertTrue(model.gitOperationNote?.contains("需要 Git 凭据") == true, "\(model.gitOperationNote ?? "")")
        service.setStageError(nil)

        let unstageOK = await model.gitUnstage(paths: ["a.txt", "b.txt"])
        XCTAssertTrue(unstageOK)
        XCTAssertEqual(service.unstagedPaths, [["a.txt", "b.txt"]])
        XCTAssertEqual(model.gitOperationNote, "已取消暂存 2 个文件")

        let unstageAllOK = await model.gitUnstageAll()
        XCTAssertTrue(unstageAllOK)
        XCTAssertTrue(service.calls.contains("unstageAll"))
        XCTAssertEqual(model.gitOperationNote, "已取消全部暂存")
    }

    func testCommitEmptyMessageBlockedBeforeCallingGit() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()
        model.gitCommitMessage = "  \n\t "

        let ok = await model.gitCommit()
        XCTAssertFalse(ok)
        XCTAssertTrue(service.commitMessages.isEmpty, "空提交信息不应调用 git commit")
        XCTAssertEqual(model.gitOperationNote, "提交信息不能为空")
    }

    func testCommitSuccessTrimsClearsInputAndRefreshes() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        service.setStatus(GitStatus(branch: "main", staged: ["a.txt"]))
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()
        let before = service.statusCallCount
        model.gitCommitMessage = "  feat: add git panel\n\nbody  "
        service.setCommitResult(.success("1234567890abcdef1234567890abcdef12345678"))

        let ok = await model.gitCommit()
        XCTAssertTrue(ok)
        XCTAssertEqual(service.commitMessages, ["feat: add git panel\n\nbody"], "提交信息 trim 首尾空白后传给 git（多行正文保留）")
        XCTAssertEqual(model.gitCommitMessage, "", "成功后清空输入")
        XCTAssertEqual(model.gitOperationNote, "已提交 1234567")
        XCTAssertGreaterThan(service.statusCallCount, before, "提交成功后要刷新状态")
    }

    func testCommitIdentityMissingShowsGuidanceAndKeepsInput() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        service.setCommitResult(.failure(GitError.identityMissing(stderrSummary: "Author identity unknown")))
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()
        model.gitCommitMessage = "msg"

        let ok = await model.gitCommit()
        XCTAssertFalse(ok)
        XCTAssertEqual(model.gitCommitMessage, "msg", "失败不清空输入")
        let note = model.gitOperationNote ?? ""
        XCTAssertTrue(note.contains("未配置 git user.name / user.email"), note)
        XCTAssertEqual(model.message, note)
    }

    func testCommitNothingToCommitMapsMessage() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        service.setCommitResult(.failure(GitError.nothingToCommit))
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()

        let ok = await model.gitCommit(message: "msg")
        XCTAssertFalse(ok)
        XCTAssertTrue(model.gitOperationNote?.contains("没有可提交的改动") == true, "\(model.gitOperationNote ?? "")")
    }

    // MARK: - 拉取 / 冲突 / 中止合并

    func testPullFFOnlyFailureSuggestsMergeAndKeepsState() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        let status = GitStatus(branch: "main", upstream: "origin/main", ahead: 1, behind: 2)
        service.setStatus(status)
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()
        service.setPullResult(.failure(GitError.fastForwardNotPossible))

        let ok = await model.gitPull(strategy: .ffOnly)
        XCTAssertFalse(ok)
        XCTAssertEqual(service.pullStrategies, [.ffOnly])
        XCTAssertTrue(model.gitPullMergeHint, "仅快进失败后应显示「合并并拉取」引导")
        let note = model.gitOperationNote ?? ""
        XCTAssertTrue(note.contains("合并并拉取"), note)
        XCTAssertFalse(note.contains("合并冲突"), "ffOnly 失败不应进入冲突状态：\(note)")
        XCTAssertEqual(model.gitState?.loadedStatus, status, "ffOnly 失败不丢已有状态")
        XCTAssertNil(model.gitSelectedChange)
    }

    func testPullMergeConflictListsFilesWithoutAutoResolve() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        service.setStatus(GitStatus(branch: "main", upstream: "origin/main", ahead: 1, behind: 2))
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()

        let conflicted = GitStatus(branch: "main", upstream: "origin/main", conflicted: ["a.txt", "b.txt"])
        service.setStatus(conflicted)
        service.setPullResult(.failure(GitError.conflict(files: ["a.txt", "b.txt"])))

        let ok = await model.gitPull(strategy: .merge)
        XCTAssertFalse(ok)
        XCTAssertEqual(service.pullStrategies, [.merge])
        XCTAssertTrue(service.calls.filter { $0 == "abortMerge" }.isEmpty, "冲突不得自动 abort / 解决")
        XCTAssertFalse(model.gitPullMergeHint, "进入 merge 冲突后不再显示 ffOnly 引导")
        guard case .loaded(let status, _, _) = model.gitState else {
            return XCTFail("冲突后应刷新出冲突状态，实际：\(String(describing: model.gitState))")
        }
        XCTAssertEqual(status.conflicted, ["a.txt", "b.txt"])
        XCTAssertTrue(status.hasConflicts)
        let note = model.gitOperationNote ?? ""
        XCTAssertTrue(note.contains("合并冲突（2 个文件）"), note)
        XCTAssertTrue(note.contains("a.txt、b.txt"), note)
        XCTAssertTrue(note.contains("未自动解决"), note)
        let rows = GitChangeList.rows(from: status)
        XCTAssertEqual(rows.map(\.section), [.conflicted, .conflicted])
        XCTAssertEqual(rows.map(\.section.badge), ["U", "U"])
    }

    func testAbortMergeRestoresWorkspaceState() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        service.setStatus(GitStatus(branch: "main", conflicted: ["a.txt"]))
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()

        service.setStatus(GitStatus(branch: "main", modified: ["a.txt"]))
        let ok = await model.gitAbortMerge()
        XCTAssertTrue(ok)
        XCTAssertEqual(service.calls.filter { $0 == "abortMerge" }.count, 1)
        XCTAssertEqual(model.gitState?.loadedStatus?.conflicted, [])
        XCTAssertEqual(model.gitState?.loadedStatus?.modified, ["a.txt"])
        XCTAssertEqual(model.gitOperationNote, "已中止合并，工作区已恢复")
        XCTAssertFalse(model.gitPullMergeHint)
    }

    func testAbortMergeWithoutMergeMapsMessage() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()
        service.setAbortError(GitError.noMergeInProgress)

        let ok = await model.gitAbortMerge()
        XCTAssertFalse(ok)
        XCTAssertEqual(model.gitOperationNote, "当前没有进行中的合并。")
    }

    // MARK: - 推送 / 获取

    func testPushWithoutUpstreamUsesSetUpstream() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        service.setStatus(GitStatus(branch: "feature/x", upstream: nil))
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()

        let ok = await model.gitPushFromPanel()
        XCTAssertTrue(ok)
        XCTAssertEqual(service.pushSetUpstream, [true], "无上游时「推送」按钮要走 git push --set-upstream")
        XCTAssertEqual(model.gitOperationNote, "已推送并设置上游")
    }

    func testPushWithUpstreamUsesPlainPush() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        service.setStatus(GitStatus(branch: "main", upstream: "origin/main"))
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()

        service.setPushResult(.success(GitSyncResult(output: "Everything up-to-date", didUpdate: false)))
        let ok = await model.gitPushFromPanel()
        XCTAssertTrue(ok)
        XCTAssertEqual(service.pushSetUpstream, [false])
        XCTAssertEqual(model.gitOperationNote, "远端已是最新，没有需要推送的提交")

        service.setPushResult(.success(GitSyncResult(output: "abc..def  main -> main", didUpdate: true)))
        let ok2 = await model.gitPush(setUpstream: false)
        XCTAssertTrue(ok2)
        XCTAssertEqual(model.gitOperationNote, "已推送")
    }

    func testPushNoUpstreamAndAuthFailuresMapMessages() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()

        service.setPushResult(.failure(GitError.noUpstream(branch: "main")))
        let first = await model.gitPush(setUpstream: false)
        XCTAssertFalse(first)
        let noUpstreamNote = model.gitOperationNote ?? ""
        XCTAssertTrue(noUpstreamNote.contains("没有上游分支"), noUpstreamNote)
        XCTAssertTrue(noUpstreamNote.contains("推送并设上游"), noUpstreamNote)

        service.setPushResult(.failure(GitError.authFailed(stderrSummary: "fatal: could not read Username")))
        let second = await model.gitPush(setUpstream: true)
        XCTAssertFalse(second)
        let authNote = model.gitOperationNote ?? ""
        XCTAssertTrue(authNote.contains("需要 Git 凭据"), authNote)
        XCTAssertTrue(authNote.contains("credential helper"), authNote)
    }

    func testFetchSuccessAndNoRemoteFailure() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()

        let ok = await model.gitFetch()
        XCTAssertTrue(ok)
        XCTAssertEqual(model.gitOperationNote, "已获取远端更新")

        service.setFetchResult(.failure(GitError.noRemote))
        let failed = await model.gitFetch()
        XCTAssertFalse(failed)
        let note = model.gitOperationNote ?? ""
        XCTAssertTrue(note.contains("没有配置远端"), note)
        XCTAssertTrue(model.gitState?.loadedStatus != nil, "fetch 失败不清已有状态")
    }

    // MARK: - 分支

    func testCheckoutBranchSuccessAndFailureKeepsData() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        let status = GitStatus(branch: "main", modified: ["a.txt"])
        service.setStatus(status)
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()

        let ok = await model.gitCheckoutBranch(name: "  feature/x  ")
        XCTAssertTrue(ok)
        XCTAssertEqual(service.checkouts.count, 1)
        XCTAssertEqual(service.checkouts.first?.name, "feature/x", "分支名 trim 后传给 git")
        XCTAssertEqual(service.checkouts.first?.create, false)
        XCTAssertEqual(model.gitOperationNote, "已切换到分支 feature/x")

        // 有会被覆盖的未提交改动：git switch 拒绝 → commandFailed；面板数据保留
        service.setCheckoutError(GitError.commandFailed(
            command: "git switch",
            exitCode: 1,
            stderrSummary: "error: Your local changes to the following files would be overwritten by checkout: a.txt"
        ))
        let failed = await model.gitCheckoutBranch(name: "other")
        XCTAssertFalse(failed)
        let note = model.gitOperationNote ?? ""
        XCTAssertTrue(note.contains("Git 命令失败"), note)
        XCTAssertTrue(note.contains("would be overwritten"), note)
        XCTAssertEqual(model.gitState?.loadedStatus, status, "切换失败不清面板数据")

        // 空名字前端拦下，不调 git
        let before = service.checkouts.count
        let empty = await model.gitCheckoutBranch(name: "   ")
        XCTAssertFalse(empty)
        XCTAssertEqual(service.checkouts.count, before)
        XCTAssertEqual(model.gitOperationNote, "分支名不能为空")
    }

    func testCreateBranchUsesCreateTrue() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()

        let ok = await model.gitCreateBranch(name: "feat/git-panel")
        XCTAssertTrue(ok)
        XCTAssertEqual(service.checkouts.count, 1)
        XCTAssertEqual(service.checkouts.first?.name, "feat/git-panel")
        XCTAssertEqual(service.checkouts.first?.create, true)
        XCTAssertEqual(model.gitOperationNote, "已新建并切换到分支 feat/git-panel")

        service.setCheckoutError(GitError.branchNotFound("x"))
        let empty = await model.gitCreateBranch(name: "")
        XCTAssertFalse(empty)
        XCTAssertEqual(service.checkouts.count, 1)
    }

    func testSwitchToRemoteBranchStripsRemotePrefix() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()

        let remote = GitBranch(name: "origin/feature/y", isCurrent: false, isRemote: true)
        let ok = await model.gitSwitch(to: remote)
        XCTAssertTrue(ok)
        XCTAssertEqual(service.checkouts.last?.name, "feature/y", "远端分支去掉远端前缀交给 git switch（DWIM 建本地跟踪分支）")
        XCTAssertEqual(service.checkouts.last?.create, false)

        let local = GitBranch(name: "main", isCurrent: true, isRemote: false)
        let ok2 = await model.gitSwitch(to: local)
        XCTAssertTrue(ok2)
        XCTAssertEqual(service.checkouts.last?.name, "main")
        XCTAssertEqual(GitBranchSupport.checkoutName(for: remote), "feature/y")
        XCTAssertEqual(GitBranchSupport.checkoutName(for: local), "main")
        XCTAssertEqual(GitBranchSupport.checkoutName(for: GitBranch(name: "solo", isRemote: true)), "solo")
    }

    // MARK: - diff

    func testSelectingChangeLoadsDiffAndSwitchesBetweenStagedAndWorkingSide() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        let status = GitStatus(branch: "main", modified: ["a.txt"], staged: ["a.txt"], untracked: ["new.txt"])
        service.setStatus(status)
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()

        let rows = GitChangeList.rows(from: status)
        XCTAssertEqual(rows.map(\.section), [.staged, .modified, .untracked])
        XCTAssertEqual(rows.map(\.path), ["a.txt", "a.txt", "new.txt"])

        // 选「修改」行 → 工作区 diff（staged: false，只算这个路径）
        service.setDiffResult(.success("diff --git a/a.txt b/a.txt\n-old\n+new\n"))
        let modifiedRow = rows[1]
        model.gitSelectedChange = modifiedRow
        let loadedWorking = await waitUntil {
            if case .loaded(let path, let staged, _) = model.gitDiff { return path == "a.txt" && staged == false }
            return false
        }
        XCTAssertTrue(loadedWorking, "\(String(describing: model.gitDiff))")
        XCTAssertEqual(model.gitDiff, .loaded(path: "a.txt", staged: false, text: "diff --git a/a.txt b/a.txt\n-old\n+new\n"))
        XCTAssertEqual(service.diffRequests.last?.staged, false)
        XCTAssertEqual(service.diffRequests.last?.paths, ["a.txt"])
        XCTAssertEqual(service.diffRequests.last?.maxBytes, GitClient.defaultDiffMaxBytes)

        // 选「已暂存」行 → 暂存区 diff（staged: true）
        service.setDiffResult(.success("diff --git a/a.txt b/a.txt\n-index\n+staged\n"))
        let stagedRow = rows[0]
        model.gitSelectedChange = stagedRow
        let loadedStaged = await waitUntil {
            if case .loaded(let path, let staged, let text) = model.gitDiff {
                return path == "a.txt" && staged == true && text.contains("+staged")
            }
            return false
        }
        XCTAssertTrue(loadedStaged, "\(String(describing: model.gitDiff))")
        XCTAssertEqual(service.diffRequests.last?.staged, true)
        XCTAssertEqual(service.diffRequests.last?.paths, ["a.txt"])

        // 选「未跟踪」行 → 占位提示，不调 diff
        let beforeDiffCalls = service.diffRequests.count
        let untrackedRow = rows[2]
        model.gitSelectedChange = untrackedRow
        XCTAssertEqual(model.gitDiff, .hint("未跟踪文件：还没有纳入 Git，暂存后才会出现在 diff 里。"))
        XCTAssertEqual(service.diffRequests.count, beforeDiffCalls)

        // 取消选中 → diff 清空
        model.gitSelectedChange = nil
        XCTAssertEqual(model.gitDiff, .none)
    }

    func testDiffFailureMapsMessage() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        let status = GitStatus(branch: "main", modified: ["a.txt"])
        service.setStatus(status)
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()

        service.setDiffResult(.failure(GitError.timeout(command: "git diff", seconds: 30)))
        model.gitSelectedChange = GitChangeRow(section: .modified, path: "a.txt")
        let failed = await waitUntil {
            if case .failed(let path, let staged, let message) = model.gitDiff {
                return path == "a.txt" && staged == false && message.contains("Git 命令超时")
            }
            return false
        }
        XCTAssertTrue(failed, "\(String(describing: model.gitDiff))")
    }

    func testStagingSelectedFileClearsSelectionAndDiff() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        service.setStatus(GitStatus(branch: "main", modified: ["a.txt"]))
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()
        service.setDiffResult(.success("+x\n"))
        model.gitSelectedChange = GitChangeRow(section: .modified, path: "a.txt")
        _ = await waitUntil {
            if case .loaded = model.gitDiff { return true }
            return false
        }

        // 暂存后文件从「修改」区挪到「已暂存」区：原来选中的行不在了 → 选中与 diff 一起清掉
        service.setStatus(GitStatus(branch: "main", staged: ["a.txt"]))
        _ = await model.gitStage(paths: ["a.txt"])
        XCTAssertNil(model.gitSelectedChange)
        XCTAssertEqual(model.gitDiff, .none)
    }

    // MARK: - 换项目 / 保存

    func testProjectSwitchClearsGitStateAndUsesNewService() async {
        let rootA = makeTemporaryDirectory()
        let rootB = makeTemporaryDirectory()
        let serviceA = FakeGitService()
        serviceA.setStatus(GitStatus(branch: "main", modified: ["a.txt"]))
        let serviceB = FakeGitService()
        serviceB.setStatus(GitStatus(branch: "develop", untracked: ["b.txt"]))
        let model = AppModel()
        model.gitServiceFactory = { url in url.lastPathComponent == rootB.lastPathComponent ? serviceB : serviceA }
        model.openOrCreateProject(at: rootA)
        await model.performGitRefresh()
        XCTAssertTrue(model.gitEnabled)
        serviceA.setDiffResult(.success("+a\n"))
        model.gitSelectedChange = GitChangeRow(section: .modified, path: "a.txt")
        _ = await waitUntil {
            if case .loaded = model.gitDiff { return true }
            return false
        }
        model.gitCommitMessage = "draft message"

        model.openOrCreateProject(at: rootB)
        // 换项目瞬间同步清空（后台刷新还没回来）
        XCTAssertNil(model.gitState)
        XCTAssertNil(model.gitSelectedChange)
        XCTAssertEqual(model.gitDiff, .none)
        XCTAssertEqual(model.gitCommitMessage, "")
        XCTAssertNil(model.gitOperationNote)

        await model.performGitRefresh()
        XCTAssertEqual(model.gitState?.loadedStatus?.branch, "develop")
        XCTAssertEqual(model.gitState?.loadedStatus?.untracked, ["b.txt"])
        XCTAssertEqual(try? model.gitService?.status().branch, "develop")
    }

    func testSaveDraftRefreshesGitStatus() async {
        let root = makeTemporaryDirectory()
        let service = FakeGitService()
        let model = makeModel(root: root, service: service)
        await model.performGitRefresh()
        model.newRequest()
        let before = service.statusCallCount
        model.saveDraft()
        let refreshed = await waitUntil { service.statusCallCount > before }
        XCTAssertTrue(refreshed, "保存请求后应刷新 Git 状态（现在 \(service.statusCallCount) 次，之前 \(before) 次）")
    }

    // MARK: - 错误映射（纯逻辑）

    func testGitErrorMessagesCoverAllCases() {
        let cases: [(GitError, [String])] = [
            (.gitNotFound(path: "/usr/bin/git"), ["找不到 git", "/usr/bin/git", "xcode-select"]),
            (.notARepository(path: "/tmp/x"), ["不是 Git 仓库", "/tmp/x"]),
            (.invalidArgument("分支名不能为空"), ["参数不合法", "分支名不能为空"]),
            (.timeout(command: "git push", seconds: 30), ["超时", "git push", "30"]),
            (.commandFailed(command: "git status", exitCode: 128, stderrSummary: "fatal: bad"), ["Git 命令失败", "git status", "128", "fatal: bad"]),
            (.commandFailed(command: "git status", exitCode: 2, stderrSummary: ""), ["Git 命令失败", "2"]),
            (.conflict(files: ["a.txt", "b.txt"]), ["合并冲突（2 个文件）", "a.txt、b.txt", "未自动解决", "中止合并"]),
            (.noRemote, ["没有配置远端", "git remote add"]),
            (.noUpstream(branch: "main"), ["main", "没有上游分支", "推送并设上游"]),
            (.authFailed(stderrSummary: "Authentication failed"), ["需要 Git 凭据", "credential helper", "Authentication failed"]),
            (.identityMissing(stderrSummary: "Author identity unknown"), ["未配置 git user.name / user.email", "Author identity unknown"]),
            (.nothingToCommit, ["没有可提交的改动"]),
            (.fastForwardNotPossible, ["无法快进", "合并并拉取"]),
            (.branchNotFound("nope"), ["分支不存在", "nope"]),
            (.detachedHEAD, ["detached HEAD"]),
            (.noMergeInProgress, ["没有进行中的合并"])
        ]
        for (error, needles) in cases {
            let text = GitErrorText.message(for: error)
            for needle in needles {
                XCTAssertTrue(text.contains(needle), "「\(text)」缺少「\(needle)」（\(error)）")
            }
        }
        XCTAssertTrue(GitErrorText.message(for: NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: "boom"])).contains("boom"))
    }

    func testConflictMessageCapsFileList() {
        let files = (1...7).map { "file\($0).txt" }
        let text = GitErrorText.message(for: GitError.conflict(files: files))
        XCTAssertTrue(text.contains("合并冲突（7 个文件）"), text)
        XCTAssertTrue(text.contains("file1.txt、file2.txt、file3.txt、file4.txt 等 7 个"), text)
        XCTAssertFalse(text.contains("file7.txt"), text)
        XCTAssertEqual(GitErrorText.fileList([]), "")
    }

    // MARK: - 纯逻辑（GitSupport）

    func testChangeListRowsOrderingBadgesAndCounts() {
        let status = GitStatus(
            branch: "main",
            modified: ["z.txt", "a.txt"],
            staged: ["s.txt"],
            untracked: ["u.txt", "n.txt"],
            conflicted: ["c.txt"]
        )
        let rows = GitChangeList.rows(from: status)
        XCTAssertEqual(rows.map(\.path), ["c.txt", "s.txt", "a.txt", "z.txt", "n.txt", "u.txt"])
        XCTAssertEqual(rows.map(\.section), [.conflicted, .staged, .modified, .modified, .untracked, .untracked])
        XCTAssertEqual(rows.map(\.section.badge), ["U", "S", "M", "M", "?", "?"])
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count, "同一路径在不同分区 id 不同")
        XCTAssertEqual(GitChangeList.rows(in: .staged, from: status).map(\.path), ["s.txt"])
        XCTAssertTrue(GitChangeList.hasStageableChanges(status))
        XCTAssertFalse(GitChangeList.hasStageableChanges(GitStatus(branch: "main", staged: ["a.txt"])))
        XCTAssertTrue(GitChangeList.rows(from: GitStatus()).isEmpty)
        XCTAssertEqual(GitChangeRow(section: .staged, path: "a.txt").staged, true)
        XCTAssertEqual(GitChangeRow(section: .modified, path: "a.txt").staged, false)
        XCTAssertEqual(GitChangeSection.staged.title, "已暂存")
        XCTAssertFalse(GitChangeSection.conflicted.canStage)
        XCTAssertFalse(GitChangeSection.conflicted.canUnstage)
        XCTAssertTrue(GitChangeSection.untracked.canStage)
        XCTAssertTrue(GitChangeSection.staged.canUnstage)
    }

    func testDiffLineClassification() {
        let diff = """
        diff --git a/a.txt b/a.txt
        index 111..222 100644
        --- a/a.txt
        +++ b/a.txt
        @@ -1,2 +1,2 @@
         context line
        -removed
        +added
        \\ No newline at end of file
        """
        let lines = GitDiffSupport.lines(from: diff)
        XCTAssertEqual(lines.count, 9)
        XCTAssertEqual(lines[0].kind, .fileHeader)
        XCTAssertEqual(lines[1].kind, .fileHeader)
        XCTAssertEqual(lines[2].kind, .fileHeader)
        XCTAssertEqual(lines[3].kind, .fileHeader)
        XCTAssertEqual(lines[4].kind, .hunk)
        XCTAssertEqual(lines[5].kind, .context)
        XCTAssertEqual(lines[6].kind, .deletion)
        XCTAssertEqual(lines[7].kind, .addition)
        XCTAssertEqual(lines[8].kind, .meta)
        XCTAssertTrue(lines[7].text.hasPrefix("+added"))
        XCTAssertTrue(GitDiffSupport.lines(from: "").isEmpty)
    }

    func testRelativeTimeAndAheadBehindText() {
        let now = Date(timeIntervalSince1970: 1_798_102_800)
        XCTAssertEqual(GitTimeFormat.relative(now.addingTimeInterval(-10), now: now), "刚刚")
        XCTAssertEqual(GitTimeFormat.relative(now.addingTimeInterval(-5 * 60), now: now), "5 分钟前")
        XCTAssertEqual(GitTimeFormat.relative(now.addingTimeInterval(-3 * 3600), now: now), "3 小时前")
        XCTAssertEqual(GitTimeFormat.relative(now.addingTimeInterval(-2 * 86_400), now: now), "2 天前")
        XCTAssertEqual(GitTimeFormat.relative(nil, now: now), "")
        XCTAssertTrue(GitTimeFormat.relative(now.addingTimeInterval(-40 * 86_400), now: now).hasPrefix("20"))

        XCTAssertEqual(GitTimeFormat.aheadBehind(ahead: 2, behind: 1, hasUpstream: true), "↑2 ↓1")
        XCTAssertEqual(GitTimeFormat.aheadBehind(ahead: 3, behind: 0, hasUpstream: true), "↑3")
        XCTAssertEqual(GitTimeFormat.aheadBehind(ahead: 0, behind: 4, hasUpstream: true), "↓4")
        XCTAssertEqual(GitTimeFormat.aheadBehind(ahead: 0, behind: 0, hasUpstream: true), "已同步")
        XCTAssertEqual(GitTimeFormat.aheadBehind(ahead: 2, behind: 1, hasUpstream: false), "")
        XCTAssertEqual(GitTimeFormat.aheadBehind(ahead: nil, behind: nil, hasUpstream: true), "已同步")
    }

    func testDiffStateMatchingAndBranchCheckoutName() {
        XCTAssertFalse(GitDiffState.none.matches(path: "a", staged: false))
        XCTAssertFalse(GitDiffState.hint("x").matches(path: "a", staged: false))
        XCTAssertTrue(GitDiffState.loading(path: "a", staged: true).matches(path: "a", staged: true))
        XCTAssertFalse(GitDiffState.loading(path: "a", staged: true).matches(path: "a", staged: false))
        XCTAssertTrue(GitDiffState.loaded(path: "a", staged: false, text: "").matches(path: "a", staged: false))
        XCTAssertTrue(GitDiffState.failed(path: "a", staged: false, message: "x").matches(path: "a", staged: false))

        XCTAssertEqual(GitState.loading.loadedStatus, nil)
        XCTAssertEqual(GitState.failed("x").loadedBranches, [])
        XCTAssertEqual(GitState.failed("x").loadedCommits, [])
    }
}
