import XCTest
@testable import TRequestCore

/// Git 集成 Core：`GitRunner` / `GitClient` / 参数校验 / 错误分类。
///
/// 全部在临时目录里用真 `/usr/bin/git` 建仓库（本地 bare repo 当 remote），不联网；
/// 每个用例结束（`tearDown`）删掉自己的临时目录。
final class GitClientTests: XCTestCase {

    private var tempDirectories: [URL] = []

    /// 夹具与默认测试 client 都隔离用户全局 git 配置（不读 ~/.gitconfig 与系统配置），结果可复现。
    private let isolatedEnv = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]

    private lazy var fixtureRunner = GitRunner(environmentOverrides: isolatedEnv)

    override func tearDown() {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories = []
        super.tearDown()
    }

    // MARK: - 夹具

    private func makeTempDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-git-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectories.append(directory)
        return directory
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL) -> GitCommandResult {
        do {
            return try fixtureRunner.run(arguments, repository: directory)
        } catch {
            XCTFail("夹具 git \(arguments) 执行失败：\(error)")
            return GitCommandResult(exitCode: -1, stdout: "", stderr: "\(error)")
        }
    }

    private func gitOK(_ arguments: [String], in directory: URL, file: StaticString = #filePath, line: UInt = #line) {
        let result = git(arguments, in: directory)
        XCTAssertEqual(result.exitCode, 0, "git \(arguments) 失败：\(result.stderr)", file: file, line: line)
    }

    private func makeRepo(
        named name: String = "repo",
        configureIdentity: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> URL {
        let repo = makeTempDirectory().appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        gitOK(["init", "-q", "-b", "main"], in: repo, file: file, line: line)
        if configureIdentity {
            gitOK(["config", "user.name", "Test User"], in: repo, file: file, line: line)
            gitOK(["config", "user.email", "tester@example.com"], in: repo, file: file, line: line)
        }
        return repo
    }

    private func makeClient(_ repo: URL, timeout: TimeInterval = 30) -> GitClient {
        GitClient(repositoryURL: repo, runner: GitRunner(defaultTimeout: timeout, environmentOverrides: isolatedEnv))
    }

    private func write(_ content: String, to relativePath: String, in repo: URL) {
        let url = repo.appendingPathComponent(relativePath)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(content.utf8).write(to: url)
    }

    private func read(_ relativePath: String, in repo: URL) -> String {
        (try? String(contentsOf: repo.appendingPathComponent(relativePath), encoding: .utf8)) ?? ""
    }

    private func commitAll(_ message: String, in repo: URL) {
        gitOK(["add", "-A"], in: repo)
        gitOK(["commit", "-q", "-m", message], in: repo)
    }

    private func makeBareRemote(named name: String = "remote.git") -> URL {
        let remote = makeTempDirectory().appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
        gitOK(["init", "-q", "--bare", "-b", "main"], in: remote)
        return remote
    }

    private func addRemote(_ repo: URL, name: String = "origin", url: URL) {
        gitOK(["remote", "add", name, url.path], in: repo)
    }

    private func clone(_ remote: URL, name: String = "other") -> URL {
        let parent = makeTempDirectory()
        let target = parent.appendingPathComponent(name, isDirectory: true)
        gitOK(["clone", "-q", remote.path, target.path], in: parent)
        gitOK(["config", "user.name", "Other User"], in: target)
        gitOK(["config", "user.email", "other@example.com"], in: target)
        return target
    }

    /// 本地仓库 + 裸远端 + 首次推送（main 已配好上游）。
    private func makeRepoWithRemote() -> (repo: URL, remote: URL, client: GitClient) {
        let remote = makeBareRemote()
        let repo = makeRepo(named: "work")
        write("line1\nline2\n", to: "f.txt", in: repo)
        commitAll("base", in: repo)
        addRemote(repo, url: remote)
        gitOK(["push", "-q", "-u", "origin", "main"], in: repo)
        return (repo, remote, makeClient(repo))
    }

    private func assertGitError(
        _ expression: @autoclosure () throws -> Any,
        _ expected: GitError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try expression(), file: file, line: line) { error in
            XCTAssertEqual(error as? GitError, expected, "实际错误：\(error)", file: file, line: line)
        }
    }

    // MARK: - 仓库识别

    func testIsRepositoryPlainDirectoryAndMissingPath() throws {
        let plain = makeTempDirectory()
        let client = makeClient(plain)
        XCTAssertFalse(client.isRepository)
        assertGitError(try client.status(), .notARepository(path: plain.path))
        assertGitError(try client.branches(), .notARepository(path: plain.path))
        assertGitError(try client.commit(message: "x"), .notARepository(path: plain.path))

        let missing = plain.appendingPathComponent("does-not-exist")
        let missingClient = makeClient(missing)
        XCTAssertFalse(missingClient.isRepository)
        assertGitError(try missingClient.status(), .notARepository(path: missing.path))
    }

    func testIsRepositoryRepoSubdirectoryAndBare() throws {
        let repo = makeRepo()
        XCTAssertTrue(makeClient(repo).isRepository)

        // 仓库里的子目录：不是仓库根，不能当仓库操作（避免误操作外层仓库）。
        let subdirectory = repo.appendingPathComponent("sub/dir", isDirectory: true)
        try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: true)
        let subClient = makeClient(subdirectory)
        XCTAssertFalse(subClient.isRepository)
        assertGitError(try subClient.status(), .notARepository(path: subdirectory.path))

        // bare 仓库没有工作区：不算（不提供工作区操作）。
        let bare = makeBareRemote()
        XCTAssertFalse(makeClient(bare).isRepository)
    }

    func testRepositoryPathWithSpacesAndUnicode() throws {
        let parent = makeTempDirectory()
        let repo = parent.appendingPathComponent("我的 项目 目录", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        gitOK(["init", "-q", "-b", "main"], in: repo)
        gitOK(["config", "user.name", "T"], in: repo)
        gitOK(["config", "user.email", "t@example.com"], in: repo)

        let client = makeClient(repo)
        XCTAssertTrue(client.isRepository)
        write("hello", to: "中文 文件.txt", in: repo)
        let status = try client.status()
        XCTAssertEqual(status.untracked, ["中文 文件.txt"])
        try client.stage(paths: ["中文 文件.txt"])
        XCTAssertEqual(try client.status().staged, ["中文 文件.txt"])
        let hash = try client.commit(message: "初始 提交")
        XCTAssertEqual(hash.count, 40)
        XCTAssertEqual(try client.recentCommits().first?.subject, "初始 提交")
    }

    func testGitNotFound() throws {
        let repo = makeRepo()
        let client = GitClient(repositoryURL: repo, executablePath: "/nonexistent/path/to/git")
        XCTAssertFalse(client.isRepository)
        assertGitError(try client.status(), .gitNotFound(path: "/nonexistent/path/to/git"))
        assertGitError(try client.branches(), .gitNotFound(path: "/nonexistent/path/to/git"))
    }

    func testStatusUnbornRepository() throws {
        let repo = makeRepo()
        let client = makeClient(repo)
        let status = try client.status()
        XCTAssertEqual(status.branch, "main")
        XCTAssertNil(status.upstream)
        XCTAssertNil(status.ahead)
        XCTAssertNil(status.behind)
        XCTAssertFalse(status.detachedHEAD)
        XCTAssertTrue(status.isClean)
        XCTAssertFalse(status.hasConflicts)
        XCTAssertEqual(try client.currentBranch(), "main")
        XCTAssertEqual(try client.recentCommits(), [])
        XCTAssertEqual(try client.branches().map(\.name), ["main"])
    }

    // MARK: - 状态

    func testStatusCleanAndDirtyStates() throws {
        let repo = makeRepo()
        write("v1\n", to: "tracked.txt", in: repo)
        commitAll("base", in: repo)
        let client = makeClient(repo)

        var status = try client.status()
        XCTAssertTrue(status.isClean)
        XCTAssertEqual(status.branch, "main")
        XCTAssertEqual(status.modified, [])
        XCTAssertEqual(status.staged, [])
        XCTAssertEqual(status.untracked, [])
        XCTAssertEqual(status.conflicted, [])

        write("v2\n", to: "tracked.txt", in: repo)
        write("new\n", to: "staged.txt", in: repo)
        write("un\n", to: "untracked.txt", in: repo)
        gitOK(["add", "staged.txt"], in: repo)

        status = try client.status()
        XCTAssertFalse(status.isClean)
        XCTAssertEqual(status.modified, ["tracked.txt"])
        XCTAssertEqual(status.staged, ["staged.txt"])
        XCTAssertEqual(status.untracked, ["untracked.txt"])
        XCTAssertFalse(status.hasConflicts)
    }

    func testStatusUnicodeAndSpacePaths() throws {
        let repo = makeRepo()
        let client = makeClient(repo)
        write("a", to: "中文 文件.txt", in: repo)
        write("b", to: "with space.txt", in: repo)
        write("c", to: "目录 名/子 文件.txt", in: repo)

        let status = try client.status()
        XCTAssertEqual(Set(status.untracked), Set(["中文 文件.txt", "with space.txt", "目录 名/子 文件.txt"]))

        try client.stage(paths: ["目录 名/子 文件.txt"])
        let afterStage = try client.status()
        XCTAssertEqual(afterStage.staged, ["目录 名/子 文件.txt"])
        XCTAssertEqual(Set(afterStage.untracked), Set(["中文 文件.txt", "with space.txt"]))
    }

    func testStatusSameFileStagedAndModified() throws {
        let repo = makeRepo()
        write("v1\n", to: "f.txt", in: repo)
        commitAll("base", in: repo)
        let client = makeClient(repo)

        write("v2\n", to: "f.txt", in: repo)
        try client.stage(paths: ["f.txt"])
        write("v3\n", to: "f.txt", in: repo)

        let status = try client.status()
        XCTAssertEqual(status.staged, ["f.txt"])
        XCTAssertEqual(status.modified, ["f.txt"])
        XCTAssertFalse(status.isClean)
    }

    func testStatusDetachedHEAD() throws {
        let repo = makeRepo()
        write("v1\n", to: "f.txt", in: repo)
        commitAll("base", in: repo)
        gitOK(["switch", "-q", "--detach", "HEAD"], in: repo)

        let client = makeClient(repo)
        let status = try client.status()
        XCTAssertTrue(status.detachedHEAD)
        XCTAssertNil(status.branch)
        XCTAssertNil(try client.currentBranch())
        // branches() 不把 detached 的伪条目当分支。
        XCTAssertEqual(try client.branches().map(\.name), ["main"])
        XCTAssertFalse(try client.branches().contains { $0.isCurrent })
        assertGitError(try client.push(), .detachedHEAD)
        assertGitError(try client.pull(), .detachedHEAD)
        assertGitError(try client.aheadBehind(), .detachedHEAD)
    }

    func testStatusParserEdgeCases() {
        // 重命名（2 记录带原路径 token）、忽略（!）、冲突（u 记录，路径含空格）、detached、branch.ab。
        let output = [
            "# branch.oid 1111111111111111111111111111111111111111",
            "# branch.head (detached)",
            "# branch.upstream origin/main",
            "# branch.ab +3 -2",
            "1 M. N... 100644 100644 100644 aaa bbb staged only.txt",
            "1 .M N... 100644 100644 100644 aaa aaa work tree.txt",
            "1 MM N... 100644 100644 100644 aaa bbb both.txt",
            "2 R. N... 100644 100644 100644 aaa bbb R100 renamed new.txt",
            "renamed old.txt",
            "u UU N... 100644 100644 100644 100644 aaa bbb ccc conflict file.txt",
            "? untracked 中文.txt",
            "! ignored.txt",
            ""
        ].joined(separator: "\0")

        let status = GitStatusParser.parse(porcelainV2: output)
        XCTAssertTrue(status.detachedHEAD)
        XCTAssertNil(status.branch)
        XCTAssertEqual(status.upstream, "origin/main")
        XCTAssertEqual(status.ahead, 3)
        XCTAssertEqual(status.behind, 2)
        XCTAssertEqual(status.staged, ["staged only.txt", "both.txt", "renamed new.txt"])
        XCTAssertEqual(status.modified, ["work tree.txt", "both.txt"])
        XCTAssertEqual(status.conflicted, ["conflict file.txt"])
        XCTAssertEqual(status.untracked, ["untracked 中文.txt"])
        XCTAssertFalse(status.isClean)
        XCTAssertTrue(status.hasConflicts)
    }

    // MARK: - 分支

    func testBranchesListAndCurrent() throws {
        let repo = makeRepo()
        write("v1\n", to: "f.txt", in: repo)
        commitAll("base", in: repo)
        gitOK(["branch", "feature/a"], in: repo)
        gitOK(["branch", "修复"], in: repo)
        gitOK(["switch", "-q", "feature/a"], in: repo)

        let branches = try makeClient(repo).branches()
        XCTAssertEqual(Set(branches.map(\.name)), Set(["main", "feature/a", "修复"]))
        XCTAssertEqual(branches.filter(\.isCurrent).map(\.name), ["feature/a"])
        XCTAssertTrue(branches.allSatisfy { !$0.isRemote })
    }

    func testBranchesIncludeRemoteSkipsOriginHEAD() throws {
        let (repo, remote, client) = makeRepoWithRemote()
        _ = repo
        let other = clone(remote)
        // clone 会建 refs/remotes/origin/HEAD 符号引用；不该出现在分支列表里。
        gitOK(["symbolic-ref", "refs/remotes/origin/HEAD"], in: other)
        let otherClient = makeClient(other)

        let localOnly = try otherClient.branches()
        XCTAssertEqual(localOnly.map(\.name), ["main"])
        XCTAssertFalse(localOnly.contains { $0.isRemote })

        let withRemote = try otherClient.branches(includeRemote: true)
        XCTAssertTrue(withRemote.contains(GitBranch(name: "origin/main", isCurrent: false, isRemote: true)))
        XCTAssertFalse(withRemote.contains { $0.name.hasSuffix("/HEAD") })
        XCTAssertEqual(withRemote.filter(\.isCurrent).map(\.name), ["main"])
        // bare 远端不是工作区仓库：不提供工作区操作。
        assertGitError(try makeClient(remote).remotes(), .notARepository(path: remote.path))
        XCTAssertEqual(try client.remotes(), ["origin"])
    }

    func testCheckoutCreateAndSwitchBack() throws {
        let repo = makeRepo()
        write("v1\n", to: "f.txt", in: repo)
        commitAll("base", in: repo)
        let client = makeClient(repo)

        try client.checkoutBranch(name: "feature/x", create: true)
        XCTAssertEqual(try client.currentBranch(), "feature/x")
        XCTAssertEqual(try client.branches().filter(\.isCurrent).map(\.name), ["feature/x"])

        try client.checkoutBranch(name: "main")
        XCTAssertEqual(try client.currentBranch(), "main")

        // 中文分支名也可以。
        try client.checkoutBranch(name: "修复/登录", create: true)
        XCTAssertEqual(try client.currentBranch(), "修复/登录")
    }

    func testCheckoutMissingAndExistingBranchErrors() throws {
        let repo = makeRepo()
        write("v1\n", to: "f.txt", in: repo)
        commitAll("base", in: repo)
        let client = makeClient(repo)

        assertGitError(try client.checkoutBranch(name: "no-such-branch"), .branchNotFound("no-such-branch"))
        XCTAssertEqual(try client.currentBranch(), "main")

        XCTAssertThrowsError(try client.checkoutBranch(name: "main", create: true)) { error in
            guard case GitError.commandFailed(let command, _, let summary) = error else {
                return XCTFail("预期 commandFailed，实际：\(error)")
            }
            XCTAssertEqual(command, "git switch")
            XCTAssertTrue(summary.lowercased().contains("already exists"), "摘要：\(summary)")
        }
        XCTAssertEqual(try client.currentBranch(), "main")
    }

    func testCheckoutRefusesToOverwriteLocalChanges() throws {
        let repo = makeRepo()
        write("base\n", to: "f.txt", in: repo)
        commitAll("base", in: repo)
        gitOK(["switch", "-q", "-c", "feature"], in: repo)
        write("feature\n", to: "f.txt", in: repo)
        commitAll("feature change", in: repo)
        gitOK(["switch", "-q", "main"], in: repo)

        // main 上未提交的改动会被 feature 的 checkout 覆盖 → git 必须拒绝，数据不能丢。
        write("local edit\n", to: "f.txt", in: repo)
        let client = makeClient(repo)
        XCTAssertThrowsError(try client.checkoutBranch(name: "feature")) { error in
            guard case GitError.commandFailed = error else { return XCTFail("预期 commandFailed，实际：\(error)") }
        }
        XCTAssertEqual(try client.currentBranch(), "main")
        XCTAssertEqual(read("f.txt", in: repo), "local edit\n")
        XCTAssertEqual(try client.status().modified, ["f.txt"])
    }

    // MARK: - diff

    func testDiffUnstagedAndStaged() throws {
        let repo = makeRepo()
        write("line1\nline2\n", to: "f.txt", in: repo)
        commitAll("base", in: repo)
        let client = makeClient(repo)

        XCTAssertEqual(try client.diff(staged: false), "")
        XCTAssertEqual(try client.diff(staged: true), "")

        write("line1\nline2-changed\n", to: "f.txt", in: repo)
        let unstaged = try client.diff(staged: false)
        XCTAssertTrue(unstaged.contains("-line2"))
        XCTAssertTrue(unstaged.contains("+line2-changed"))
        XCTAssertEqual(try client.diff(staged: true), "")

        try client.stage(paths: ["f.txt"])
        let staged = try client.diff(staged: true)
        XCTAssertTrue(staged.contains("-line2"))
        XCTAssertTrue(staged.contains("+line2-changed"))
        XCTAssertEqual(try client.diff(staged: false), "")

        try client.commit(message: "change")
        XCTAssertEqual(try client.diff(staged: false), "")
        XCTAssertEqual(try client.diff(staged: true), "")
    }

    func testDiffTruncatesAtMaxBytes() throws {
        let repo = makeRepo()
        let oldLines = (0..<400).map { "old line \($0) ........................................" }.joined(separator: "\n")
        let newLines = (0..<400).map { "new line \($0) ........................................" }.joined(separator: "\n")
        write(oldLines + "\n", to: "big.txt", in: repo)
        commitAll("base", in: repo)
        write(newLines + "\n", to: "big.txt", in: repo)
        let client = makeClient(repo)

        let full = try client.diff(maxBytes: GitClient.defaultDiffMaxBytes)
        XCTAssertGreaterThan(full.utf8.count, 10_000)
        XCTAssertFalse(full.contains("已截断"))
        XCTAssertTrue(full.contains("new line 399"))

        let maxBytes = 400
        let truncated = try client.diff(maxBytes: maxBytes)
        XCTAssertTrue(truncated.contains("已截断"))
        XCTAssertLessThanOrEqual(truncated.utf8.count, maxBytes + 120)
        XCTAssertLessThan(truncated.utf8.count, full.utf8.count)
        XCTAssertFalse(truncated.contains("new line 399"))
    }

    func testDiffRejectsNonPositiveMaxBytes() throws {
        let repo = makeRepo()
        let client = makeClient(repo)
        assertGitError(try client.diff(maxBytes: 0), .invalidArgument("maxBytes 必须大于 0"))
        assertGitError(try client.diff(maxBytes: -10), .invalidArgument("maxBytes 必须大于 0"))
    }

    func testDiffLimitedToPaths() throws {
        let repo = makeRepo()
        write("a1\n", to: "a.txt", in: repo)
        write("b1\n", to: "b.txt", in: repo)
        commitAll("base", in: repo)
        write("a2\n", to: "a.txt", in: repo)
        write("b2\n", to: "b.txt", in: repo)
        let client = makeClient(repo)

        let onlyA = try client.diff(staged: false, paths: ["a.txt"])
        XCTAssertTrue(onlyA.contains("+a2"), "\(onlyA)")
        XCTAssertTrue(onlyA.contains("a.txt"))
        XCTAssertFalse(onlyA.contains("b.txt"), "只应包含 a.txt：\(onlyA)")
        XCTAssertFalse(onlyA.contains("+b2"))

        // 暂存侧同样按路径过滤
        try client.stageAll()
        let stagedB = try client.diff(staged: true, paths: ["b.txt"])
        XCTAssertTrue(stagedB.contains("+b2"), "\(stagedB)")
        XCTAssertFalse(stagedB.contains("a.txt"), "只应包含 b.txt：\(stagedB)")

        // 空路径列表 → 参数不合法（不调用 git）；相对路径校验也复用 GitArgumentValidator
        assertGitError(try client.diff(paths: []), .invalidArgument("paths 不能为空"))
        XCTAssertThrowsError(try client.diff(paths: ["../escape.txt"])) { error in
            guard case GitError.invalidArgument = error else {
                return XCTFail("期望 invalidArgument，实际：\(error)")
            }
        }
    }

    // MARK: - 暂存 / 取消暂存

    func testStageUnstagePathsAndAll() throws {
        let repo = makeRepo()
        write("a1\n", to: "a.txt", in: repo)
        write("b1\n", to: "b.txt", in: repo)
        commitAll("base", in: repo)
        write("a2\n", to: "a.txt", in: repo)
        write("b2\n", to: "b.txt", in: repo)
        let client = makeClient(repo)

        try client.stage(paths: ["a.txt"])
        var status = try client.status()
        XCTAssertEqual(status.staged, ["a.txt"])
        XCTAssertEqual(status.modified, ["b.txt"])

        try client.unstage(paths: ["a.txt"])
        status = try client.status()
        XCTAssertEqual(status.staged, [])
        XCTAssertEqual(Set(status.modified), Set(["a.txt", "b.txt"]))
        // 取消暂存不丢工作区改动。
        XCTAssertEqual(read("a.txt", in: repo), "a2\n")

        try client.stageAll()
        status = try client.status()
        XCTAssertEqual(Set(status.staged), Set(["a.txt", "b.txt"]))
        XCTAssertEqual(status.modified, [])

        try client.unstageAll()
        status = try client.status()
        XCTAssertEqual(status.staged, [])
        XCTAssertEqual(Set(status.modified), Set(["a.txt", "b.txt"]))

        try client.stageAll()
        try client.commit(message: "update both")
        XCTAssertTrue(try client.status().isClean)

        // 删除也算改动。
        try? FileManager.default.removeItem(at: repo.appendingPathComponent("a.txt"))
        status = try client.status()
        XCTAssertEqual(status.modified, ["a.txt"])
        try client.stage(paths: ["a.txt"])
        XCTAssertEqual(try client.status().staged, ["a.txt"])
        try client.commit(message: "delete a")
        XCTAssertTrue(try client.status().isClean)
    }

    func testStageRejectsInvalidPaths() throws {
        let repo = makeRepo()
        let client = makeClient(repo)
        let badPaths = ["", "/etc/passwd", "../outside", "a/../b", "..", "line\nbreak", "tab\there", "nul\0byte", "ctrl\u{7F}"]
        for path in badPaths {
            XCTAssertThrowsError(try client.stage(paths: [path]), "应拒绝 \(path.debugDescription)") { error in
                guard case GitError.invalidArgument = error else {
                    return XCTFail("\(path.debugDescription) → \(error)")
                }
            }
            XCTAssertThrowsError(try client.unstage(paths: [path]), "应拒绝 \(path.debugDescription)") { error in
                guard case GitError.invalidArgument = error else {
                    return XCTFail("\(path.debugDescription) → \(error)")
                }
            }
        }
        assertGitError(try client.stage(paths: []), .invalidArgument("paths 不能为空"))
        assertGitError(try client.unstage(paths: []), .invalidArgument("paths 不能为空"))
    }

    func testStageDashAndPathspecMagicNamesTreatedLiterally() throws {
        let repo = makeRepo()
        write("base\n", to: "keep.txt", in: repo)
        commitAll("base", in: repo)
        write("dash\n", to: "-dash.txt", in: repo)
        write("magic\n", to: ":(glob)star", in: repo)
        write("other\n", to: "other.txt", in: repo)
        let client = makeClient(repo)

        // 以 - 开头 / 带 pathspec 魔法的文件名：被当普通文件，不是选项也不是通配。
        try client.stage(paths: ["-dash.txt", ":(glob)star"])
        let status = try client.status()
        XCTAssertEqual(Set(status.staged), Set(["-dash.txt", ":(glob)star"]))
        XCTAssertEqual(status.untracked, ["other.txt"])

        try client.unstage(paths: ["-dash.txt", ":(glob)star"])
        let afterUnstage = try client.status()
        XCTAssertEqual(afterUnstage.staged, [])
        XCTAssertEqual(Set(afterUnstage.untracked), Set(["-dash.txt", ":(glob)star", "other.txt"]))
    }

    // MARK: - 提交 / 历史

    func testCommitValidationAndSuccess() throws {
        let repo = makeRepo()
        write("v1\n", to: "f.txt", in: repo)
        let client = makeClient(repo)

        assertGitError(try client.commit(message: ""), .invalidArgument("提交信息不能为空"))
        assertGitError(try client.commit(message: "   \n\t  "), .invalidArgument("提交信息不能为空"))
        assertGitError(try client.commit(message: "bad\0message"), .invalidArgument("提交信息不能包含 NUL 字符"))
        XCTAssertEqual(try client.recentCommits(), [])

        try client.stageAll()
        let hash = try client.commit(message: "  feat: 第一次提交  \n")
        XCTAssertEqual(hash.count, 40)
        XCTAssertTrue(hash.allSatisfy { $0.isHexDigit })

        let commits = try client.recentCommits()
        XCTAssertEqual(commits.count, 1)
        XCTAssertEqual(commits[0].hash, hash)
        XCTAssertEqual(commits[0].subject, "feat: 第一次提交")
        XCTAssertEqual(commits[0].authorName, "Test User")
        XCTAssertEqual(commits[0].authorEmail, "tester@example.com")
        XCTAssertTrue(try client.status().isClean)

        // 多行提交信息：subject 取第一行，正文保留在 git 里。
        write("v2\n", to: "f.txt", in: repo)
        try client.stageAll()
        let multiline = try client.commit(message: "标题行\n\n正文第一段")
        XCTAssertEqual(try client.recentCommits().first?.hash, multiline)
        XCTAssertEqual(try client.recentCommits().first?.subject, "标题行")
        XCTAssertTrue(git(["log", "-1", "--format=%B"], in: repo).stdout.contains("正文第一段"))
    }

    func testCommitNothingToCommit() throws {
        let repo = makeRepo()
        write("v1\n", to: "f.txt", in: repo)
        commitAll("base", in: repo)
        let client = makeClient(repo)

        assertGitError(try client.commit(message: "nothing"), .nothingToCommit)

        // 有改动但没暂存 → 也是 nothingToCommit。
        write("v2\n", to: "f.txt", in: repo)
        assertGitError(try client.commit(message: "unstaged"), .nothingToCommit)
        XCTAssertEqual(try client.recentCommits().count, 1)
    }

    func testCommitIdentityMissing() throws {
        let repo = makeRepo(configureIdentity: false)
        // macOS 上 git 会从系统用户 / 主机名自动猜出身份；useConfigOnly=true 让 git 只认配置，
        // 这样「没配 user.name / user.email」才会像在无法自动识别的环境里一样报错。
        gitOK(["config", "user.useConfigOnly", "true"], in: repo)
        write("v1\n", to: "f.txt", in: repo)
        let client = makeClient(repo)
        try client.stageAll()

        XCTAssertThrowsError(try client.commit(message: "first")) { error in
            guard case GitError.identityMissing(let summary) = error else {
                return XCTFail("预期 identityMissing，实际：\(error)")
            }
            XCTAssertFalse(summary.isEmpty)
            XCTAssertTrue(summary.lowercased().contains("user.name") || summary.lowercased().contains("who you are")
                || summary.lowercased().contains("identity"), "摘要：\(summary)")
        }
        // 没崩、没产生提交。
        XCTAssertEqual(try client.recentCommits(), [])
        XCTAssertEqual(try client.status().staged, ["f.txt"])
    }

    func testCommitDashMessageNotTreatedAsOption() throws {
        let repo = makeRepo()
        write("v1\n", to: "f.txt", in: repo)
        commitAll("base", in: repo)
        let client = makeClient(repo)
        write("v2\n", to: "f.txt", in: repo)
        try client.stageAll()

        // `--amend` 只作为 -m 的值，不是选项：产生新提交，不改写 base。
        let hash = try client.commit(message: "--amend")
        let commits = try client.recentCommits()
        XCTAssertEqual(commits.count, 2)
        XCTAssertEqual(commits[0].hash, hash)
        XCTAssertEqual(commits[0].subject, "--amend")
        XCTAssertEqual(commits[1].subject, "base")
    }

    func testRecentCommitsFieldsAndLimit() throws {
        let repo = makeRepo()
        write("1\n", to: "f.txt", in: repo)
        commitAll("第一个", in: repo)
        gitOK(["config", "user.name", "Bob"], in: repo)
        gitOK(["config", "user.email", "bob@example.com"], in: repo)
        write("2\n", to: "f.txt", in: repo)
        commitAll("第二个", in: repo)
        gitOK(["config", "user.name", "Test User"], in: repo)
        gitOK(["config", "user.email", "tester@example.com"], in: repo)
        write("3\n", to: "f.txt", in: repo)
        commitAll("第三个", in: repo)
        let client = makeClient(repo)

        let two = try client.recentCommits(limit: 2)
        XCTAssertEqual(two.map(\.subject), ["第三个", "第二个"])
        XCTAssertEqual(two[0].authorName, "Test User")
        XCTAssertEqual(two[1].authorName, "Bob")
        XCTAssertEqual(two[1].authorEmail, "bob@example.com")
        for commit in two {
            XCTAssertEqual(commit.hash.count, 40)
            XCTAssertTrue(commit.hash.hasPrefix(commit.shortHash))
            XCTAssertTrue(commit.dateISO8601.contains("T"))
            let date = try XCTUnwrap(commit.date)
            XCTAssertLessThan(abs(date.timeIntervalSinceNow), 3600)
        }
        XCTAssertEqual(try client.recentCommits().count, 3)
        XCTAssertEqual(try client.recentCommits(limit: 0), [])
        assertGitError(try client.recentCommits(limit: -1), .invalidArgument("limit 超出范围（0–500）：-1"))
        assertGitError(try client.recentCommits(limit: 501), .invalidArgument("limit 超出范围（0–500）：501"))
    }

    func testProjectGitignoreExcludesTrequestDirectory() throws {
        // 用项目模板生成的 .gitignore（`.trequest/` 等）：.trequest 下的本地数据不能进 git。
        let projectURL = makeTempDirectory().appendingPathComponent("project", isDirectory: true)
        _ = try ProjectStore.createProject(at: projectURL, name: "demo", initGit: true)
        // 提交身份写仓库本地：夹具不读 ~/.gitconfig（isolatedEnv），别指望 git 按 hostname 自动识别
        // （hostname 是 `bogon` 这类没有域名的主机时 git 自动识别失败，这里就会挂在 commit 上）。
        gitOK(["config", "user.name", "Test User"], in: projectURL)
        gitOK(["config", "user.email", "tester@example.com"], in: projectURL)
        write("{}", to: ".trequest/history/history.json", in: projectURL)
        write("{}", to: ".trequest/state.json", in: projectURL)
        write("{}", to: "collections/collection.json", in: projectURL)

        let client = GitClient(repositoryURL: projectURL, runner: GitRunner(environmentOverrides: isolatedEnv))
        XCTAssertTrue(client.isRepository)
        let status = try client.status()
        XCTAssertTrue(status.untracked.contains("project.json"))
        XCTAssertTrue(status.untracked.contains("collections/collection.json"))
        XCTAssertFalse(status.untracked.contains { $0.hasPrefix(".trequest") }, "未跟踪：\(status.untracked)")
        XCTAssertFalse(status.untracked.contains { $0.contains("history.json") || $0.contains("state.json") })

        try client.stageAll()
        let staged = try client.status().staged
        XCTAssertFalse(staged.contains { $0.hasPrefix(".trequest") }, "已暂存：\(staged)")
        XCTAssertTrue(staged.contains(".gitignore"))
        try client.commit(message: "init project")
        XCTAssertTrue(try client.status().isClean)
        let tracked = git(["ls-files"], in: projectURL).stdout
        XCTAssertFalse(tracked.contains(".trequest"))
        XCTAssertTrue(tracked.contains("project.json"))
    }

    // MARK: - 远端：push / pull / fetch / aheadBehind

    func testPushWithoutRemote() throws {
        let repo = makeRepo()
        write("v1\n", to: "f.txt", in: repo)
        commitAll("base", in: repo)
        let client = makeClient(repo)

        assertGitError(try client.push(), .noRemote)
        assertGitError(try client.push(setUpstream: true), .noRemote)
        assertGitError(try client.fetch(), .noRemote)
        assertGitError(try client.pull(), .noRemote)
        XCTAssertEqual(try client.remotes(), [])
    }

    func testPushWithoutUpstream() throws {
        let remote = makeBareRemote()
        let repo = makeRepo()
        write("v1\n", to: "f.txt", in: repo)
        commitAll("base", in: repo)
        addRemote(repo, url: remote)
        let client = makeClient(repo)

        assertGitError(try client.push(), .noUpstream(branch: "main"))
        assertGitError(try client.pull(), .noUpstream(branch: "main"))
        assertGitError(try client.aheadBehind(), .noUpstream(branch: "main"))
        // 没 push 之前远端没有 main。
        XCTAssertNotEqual(git(["rev-parse", "--verify", "--quiet", "refs/heads/main"], in: remote).exitCode, 0)
    }

    func testPushSetUpstreamAndUpToDate() throws {
        let remote = makeBareRemote()
        let repo = makeRepo()
        write("v1\n", to: "f.txt", in: repo)
        commitAll("base", in: repo)
        addRemote(repo, url: remote)
        let client = makeClient(repo)

        let first = try client.push(setUpstream: true)
        XCTAssertTrue(first.didUpdate)
        XCTAssertEqual(git(["rev-parse", "refs/heads/main"], in: remote).exitCode, 0)
        let localHead = git(["rev-parse", "HEAD"], in: repo).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let remoteHead = git(["rev-parse", "refs/heads/main"], in: remote).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(remoteHead, localHead)

        let status = try client.status()
        XCTAssertEqual(status.upstream, "origin/main")
        XCTAssertEqual(status.ahead, 0)
        XCTAssertEqual(status.behind, 0)

        // 再推一次：已是最新。
        let second = try client.push()
        XCTAssertFalse(second.didUpdate)
        XCTAssertTrue(second.output.lowercased().contains("up-to-date"), "输出：\(second.output)")

        // 本地新提交 → 领先 1 → 再 push（已配上游，不用再 -u）。
        write("v2\n", to: "f.txt", in: repo)
        commitAll("second", in: repo)
        XCTAssertEqual(try client.status().ahead, 1)
        let third = try client.push()
        XCTAssertTrue(third.didUpdate)
        XCTAssertEqual(try client.status().ahead, 0)
        XCTAssertEqual(
            git(["rev-parse", "refs/heads/main"], in: remote).stdout.trimmingCharacters(in: .whitespacesAndNewlines),
            git(["rev-parse", "HEAD"], in: repo).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    func testPushNonFastForwardRejectedWithoutForce() throws {
        let (repo, remote, client) = makeRepoWithRemote()
        let other = clone(remote)
        write("other\n", to: "f.txt", in: other)
        commitAll("other change", in: other)
        gitOK(["push", "-q"], in: other)
        let otherHead = git(["rev-parse", "HEAD"], in: other).stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        write("local\n", to: "g.txt", in: repo)
        commitAll("local change", in: repo)

        XCTAssertThrowsError(try client.push()) { error in
            guard case GitError.commandFailed(let command, _, let summary) = error else {
                return XCTFail("预期 commandFailed，实际：\(error)")
            }
            XCTAssertEqual(command, "git push")
            let lower = summary.lowercased()
            XCTAssertTrue(lower.contains("non-fast-forward") || lower.contains("fetch first") || lower.contains("rejected"),
                          "摘要：\(summary)")
        }
        // 远端没被改写（没有 --force）。
        XCTAssertEqual(
            git(["rev-parse", "refs/heads/main"], in: remote).stdout.trimmingCharacters(in: .whitespacesAndNewlines),
            otherHead
        )
    }

    func testAheadBehindAndFetch() throws {
        let (repo, remote, client) = makeRepoWithRemote()
        let other = clone(remote)
        write("other\n", to: "f.txt", in: other)
        commitAll("from other", in: other)
        gitOK(["push", "-q"], in: other)

        let fetchOutput = try client.fetch()
        XCTAssertTrue(fetchOutput.contains("main") || fetchOutput.isEmpty || fetchOutput.contains("From"), "输出：\(fetchOutput)")

        var status = try client.status()
        XCTAssertEqual(status.behind, 1)
        XCTAssertEqual(status.ahead, 0)
        XCTAssertEqual(try client.aheadBehind(), GitAheadBehind(ahead: 0, behind: 1))

        write("local\n", to: "g.txt", in: repo)
        commitAll("local", in: repo)
        status = try client.status()
        XCTAssertEqual(status.ahead, 1)
        XCTAssertEqual(status.behind, 1)
        XCTAssertEqual(try client.aheadBehind(), GitAheadBehind(ahead: 1, behind: 1))
    }

    func testPullFFOnlyFastForward() throws {
        let (repo, remote, client) = makeRepoWithRemote()
        let other = clone(remote)
        write("line1\nline2-from-other\n", to: "f.txt", in: other)
        commitAll("from other", in: other)
        gitOK(["push", "-q"], in: other)

        try client.fetch()
        XCTAssertEqual(try client.status().behind, 1)

        let result = try client.pull()  // 默认 .ffOnly
        XCTAssertTrue(result.didUpdate)
        XCTAssertEqual(read("f.txt", in: repo), "line1\nline2-from-other\n")
        XCTAssertEqual(try client.recentCommits().first?.subject, "from other")
        let status = try client.status()
        XCTAssertEqual(status.ahead, 0)
        XCTAssertEqual(status.behind, 0)
        XCTAssertTrue(status.isClean)
        XCTAssertEqual(
            git(["rev-parse", "HEAD"], in: repo).stdout.trimmingCharacters(in: .whitespacesAndNewlines),
            git(["rev-parse", "refs/heads/main"], in: remote).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        )

        // 再拉一次：没更新。
        let again = try client.pull(strategy: .ffOnly)
        XCTAssertFalse(again.didUpdate)
    }

    func testPullFFOnlyDivergedDoesNotEnterMerge() throws {
        let (repo, remote, client) = makeRepoWithRemote()
        let other = clone(remote)
        write("line1\nline2-other\n", to: "f.txt", in: other)
        commitAll("other change", in: other)
        gitOK(["push", "-q"], in: other)

        write("line1\nline2-local\n", to: "f.txt", in: repo)
        commitAll("local change", in: repo)
        let localHead = git(["rev-parse", "HEAD"], in: repo).stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        assertGitError(try client.pull(strategy: .ffOnly), .fastForwardNotPossible)
        assertGitError(try client.pull(), .fastForwardNotPossible)

        // 没有进入 merge 状态：无冲突、无 MERGE_HEAD、HEAD 与工作区都没动。
        let status = try client.status()
        XCTAssertEqual(status.conflicted, [])
        XCTAssertTrue(status.isClean)
        XCTAssertEqual(status.branch, "main")
        XCTAssertNotEqual(git(["rev-parse", "--verify", "--quiet", "MERGE_HEAD"], in: repo).exitCode, 0)
        XCTAssertEqual(
            git(["rev-parse", "HEAD"], in: repo).stdout.trimmingCharacters(in: .whitespacesAndNewlines),
            localHead
        )
        XCTAssertEqual(read("f.txt", in: repo), "line1\nline2-local\n")
    }

    func testPullMergeConflictReportsAndAbortRestores() throws {
        let (repo, remote, client) = makeRepoWithRemote()
        let other = clone(remote)
        write("line1\nline2-other\n", to: "f.txt", in: other)
        commitAll("other change", in: other)
        gitOK(["push", "-q"], in: other)

        write("line1\nline2-local\n", to: "f.txt", in: repo)
        commitAll("local change", in: repo)
        let localHead = git(["rev-parse", "HEAD"], in: repo).stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        XCTAssertThrowsError(try client.pull(strategy: .merge)) { error in
            guard case GitError.conflict(let files) = error else {
                return XCTFail("预期 conflict，实际：\(error)")
            }
            XCTAssertEqual(files, ["f.txt"])
        }

        // 停在冲突状态：status().conflicted 有该文件，工作区文件带冲突标记，不自动解决。
        let status = try client.status()
        XCTAssertEqual(status.conflicted, ["f.txt"])
        XCTAssertTrue(status.hasConflicts)
        XCTAssertFalse(status.isClean)
        let conflictedText = read("f.txt", in: repo)
        XCTAssertTrue(conflictedText.contains("<<<<<<<"))
        XCTAssertTrue(conflictedText.contains("======="))
        XCTAssertTrue(conflictedText.contains(">>>>>>>"))
        XCTAssertTrue(conflictedText.contains("line2-local"))
        XCTAssertTrue(conflictedText.contains("line2-other"))
        XCTAssertEqual(git(["rev-parse", "--verify", "--quiet", "MERGE_HEAD"], in: repo).exitCode, 0)

        // 中止合并 → 恢复到合并前。
        try client.abortMerge()
        let restored = try client.status()
        XCTAssertEqual(restored.conflicted, [])
        XCTAssertTrue(restored.isClean)
        XCTAssertEqual(read("f.txt", in: repo), "line1\nline2-local\n")
        XCTAssertEqual(
            git(["rev-parse", "HEAD"], in: repo).stdout.trimmingCharacters(in: .whitespacesAndNewlines),
            localHead
        )
        XCTAssertEqual(try client.recentCommits().first?.subject, "local change")
        XCTAssertNotEqual(git(["rev-parse", "--verify", "--quiet", "MERGE_HEAD"], in: repo).exitCode, 0)

        // 没有合并时再 abort → 明确错误。
        assertGitError(try client.abortMerge(), .noMergeInProgress)
        _ = remote
    }

    func testPullMergeCleanMerge() throws {
        let (repo, remote, client) = makeRepoWithRemote()
        let other = clone(remote)
        write("other\n", to: "g.txt", in: other)
        commitAll("add g", in: other)
        gitOK(["push", "-q"], in: other)

        write("local\n", to: "h.txt", in: repo)
        commitAll("add h", in: repo)

        let result = try client.pull(strategy: .merge)
        XCTAssertTrue(result.didUpdate)
        let status = try client.status()
        XCTAssertTrue(status.isClean)
        XCTAssertEqual(status.conflicted, [])
        XCTAssertEqual(read("g.txt", in: repo), "other\n")
        XCTAssertEqual(read("h.txt", in: repo), "local\n")
        let head = try XCTUnwrap(try client.recentCommits().first)
        XCTAssertTrue(head.subject.hasPrefix("Merge"), "首条提交：\(head.subject)")
        XCTAssertEqual(try client.aheadBehind(), GitAheadBehind(ahead: 2, behind: 0))
        _ = remote
    }

    func testFetchWithoutRemoteAndAuthFailure() throws {
        let repo = makeRepo()
        write("v1\n", to: "f.txt", in: repo)
        commitAll("base", in: repo)
        let client = makeClient(repo)
        assertGitError(try client.fetch(), .noRemote)

        // 本地回环 HTTP 服务返回 401：git 在 GIT_TERMINAL_PROMPT=0 下不交互，直接报需要凭据。
        let server = try LocalHTTPTestServer { _ in
            LocalHTTPTestServer.Response(
                status: 401,
                headers: ["WWW-Authenticate": "Basic realm=\"git\"", "Content-Type": "text/plain"],
                body: Data("Unauthorized".utf8)
            )
        }
        server.start()
        defer { server.stop() }
        gitOK(["remote", "add", "origin", "\(server.baseURL)/repo.git"], in: repo)

        let authClient = makeClient(repo, timeout: 15)
        XCTAssertThrowsError(try authClient.fetch()) { error in
            guard case GitError.authFailed(let summary) = error else {
                return XCTFail("预期 authFailed，实际：\(error)")
            }
            XCTAssertFalse(summary.isEmpty)
        }
    }

    // MARK: - GitRunner

    func testRunnerNonZeroExitReturnsResultWithoutThrowing() throws {
        let plain = makeTempDirectory()
        let runner = GitRunner(environmentOverrides: isolatedEnv)
        let result = try runner.run(["status"], repository: plain)
        XCTAssertNotEqual(result.exitCode, 0)
        XCTAssertFalse(result.succeeded)
        XCTAssertTrue(result.stderr.lowercased().contains("not a git repository"), "stderr：\(result.stderr)")
        XCTAssertFalse(result.stdoutTruncated)
    }

    func testRunnerTimeoutTerminatesProcess() {
        let runner = GitRunner(executablePath: "/bin/sleep", defaultTimeout: 0.3)
        let start = Date()
        XCTAssertThrowsError(try runner.run(["10"])) { error in
            guard case GitError.timeout(let command, let seconds) = error else {
                return XCTFail("预期 timeout，实际：\(error)")
            }
            XCTAssertEqual(seconds, 0.3, accuracy: 0.0001)
            XCTAssertTrue(command.hasPrefix("git"), "command：\(command)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "超时后应很快返回")
    }

    func testRunnerLargeOutputDoesNotDeadlock() throws {
        let repo = makeRepo()
        // 1 MB 文件：git show 的 stdout 远超管道缓冲（约 64 KB），不并发读就会死锁。
        let content = String(repeating: "abcdefghij", count: 100_000)
        write(content, to: "big.txt", in: repo)
        commitAll("big file", in: repo)

        let runner = GitRunner(defaultTimeout: 20, environmentOverrides: isolatedEnv)
        let start = Date()
        let result = try runner.run(["show", "HEAD:big.txt"], repository: repo)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout.utf8.count, 1_000_000)
        XCTAssertFalse(result.stdoutTruncated)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    func testRunnerStdoutLimitTruncatesButDrains() throws {
        let repo = makeRepo()
        write(String(repeating: "0123456789", count: 50_000), to: "big.txt", in: repo)
        commitAll("big file", in: repo)

        let runner = GitRunner(defaultTimeout: 20, environmentOverrides: isolatedEnv)
        let result = try runner.run(["show", "HEAD:big.txt"], repository: repo, stdoutLimit: 128)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(result.stdoutTruncated)
        XCTAssertEqual(result.stdout.utf8.count, 128)
        XCTAssertEqual(result.stdout, String(repeating: "0123456789", count: 12) + "01234567")
    }

    func testRunnerCommandName() {
        XCTAssertEqual(GitRunner.commandName(for: ["--literal-pathspecs", "add", "-A", "--", "x"]), "git add")
        XCTAssertEqual(GitRunner.commandName(for: ["status", "--porcelain=v2", "--branch", "-z"]), "git status")
        XCTAssertEqual(GitRunner.commandName(for: ["-C", "/tmp/repo", "push"]), "git push")
        XCTAssertEqual(GitRunner.commandName(for: []), "git")
    }

    func testRunnerEnvironmentIsolation() {
        let runner = GitRunner(environmentOverrides: ["GIT_SSH_COMMAND": "ssh -i /tmp/test-key"])
        let env = runner.makeEnvironment()
        XCTAssertEqual(env["GIT_TERMINAL_PROMPT"], "0")
        XCTAssertEqual(env["GIT_ASKPASS"], "/usr/bin/true")
        XCTAssertEqual(env["SSH_ASKPASS"], "/usr/bin/true")
        XCTAssertEqual(env["GIT_EDITOR"], "true")
        XCTAssertEqual(env["GIT_PAGER"], "cat")
        XCTAssertEqual(env["GIT_OPTIONAL_LOCKS"], "0")
        XCTAssertEqual(env["LC_ALL"], "C")
        XCTAssertNil(env["GIT_DIR"])
        XCTAssertNil(env["GIT_WORK_TREE"])
        XCTAssertNil(env["GIT_INDEX_FILE"])
        // 显式传入的覆盖生效。
        XCTAssertEqual(env["GIT_SSH_COMMAND"], "ssh -i /tmp/test-key")
        // 默认不覆盖用户的 GIT_SSH_COMMAND。
        let defaultEnv = GitRunner().makeEnvironment()
        XCTAssertEqual(defaultEnv["GIT_SSH_COMMAND"], ProcessInfo.processInfo.environment["GIT_SSH_COMMAND"])
    }

    // MARK: - 参数校验 / 错误分类

    func testBranchNameValidationRejectsUnsafeNames() {
        let bad = [
            "", "--force", "-x", "-", "a b", "a\tb", "a\nb", "a..b", "a@{0}", "a~1", "a^b", "a:b", "a?b",
            "a*b", "a[b", "a\\b", "/abs", "trail/", "a//b", ".hidden", "a/.b", "a.lock", "a/b.lock", "@", "HEAD", "a."
        ]
        for name in bad {
            XCTAssertThrowsError(try GitArgumentValidator.validateBranchName(name), "应拒绝 \(name.debugDescription)") { error in
                guard case GitError.invalidArgument = error else {
                    return XCTFail("\(name.debugDescription) → \(error)")
                }
            }
        }
        let good = ["main", "feature/x-1_2", "修复/中文分支", "release-1.0", "a/b/c"]
        for name in good {
            XCTAssertEqual(try? GitArgumentValidator.validateBranchName(name), name)
        }
    }

    func testCheckoutInvalidBranchNameDoesNotTouchRepo() throws {
        let repo = makeRepo()
        write("v1\n", to: "f.txt", in: repo)
        commitAll("base", in: repo)
        let client = makeClient(repo)
        let before = try client.branches()

        for name in ["--force", "-x", "bad name", "bad\nname", "a..b", "HEAD"] {
            XCTAssertThrowsError(try client.checkoutBranch(name: name, create: true), "应拒绝 \(name.debugDescription)") { error in
                guard case GitError.invalidArgument = error else {
                    return XCTFail("\(name.debugDescription) → \(error)")
                }
            }
        }
        XCTAssertEqual(try client.branches(), before)
        XCTAssertEqual(try client.currentBranch(), "main")
    }

    func testPathValidationRejectsUnsafePaths() {
        let bad = ["", "/etc/passwd", "../outside", "a/../b", "..", "line\nbreak", "tab\there", "nul\0byte", "ctrl\u{7F}"]
        for path in bad {
            XCTAssertThrowsError(try GitArgumentValidator.validateRelativePath(path), "应拒绝 \(path.debugDescription)") { error in
                guard case GitError.invalidArgument = error else {
                    return XCTFail("\(path.debugDescription) → \(error)")
                }
            }
        }
        let good = ["a.txt", "dir/sub/file.txt", "中文 文件.txt", "-dash.txt", ":(glob)star", "./a.txt", "a/./b"]
        for path in good {
            XCTAssertEqual(try? GitArgumentValidator.validateRelativePath(path), path)
        }
    }

    func testFailureClassifierRecognizesRealMessages() {
        let authSamples = [
            "fatal: Authentication failed for 'https://github.com/foo/bar.git/'",
            "fatal: could not read Username for 'https://github.com': terminal prompts disabled",
            "fatal: could not read Password for 'https://user@github.com': terminal prompts disabled",
            "git@github.com: Permission denied (publickey).\nfatal: Could not read from remote repository.",
            "remote: Invalid username or password.\nfatal: Authentication failed for 'https://example.com/a.git/'",
            "fatal: unable to access 'https://example.com/a.git/': The requested URL returned error: 401"
        ]
        for sample in authSamples {
            XCTAssertTrue(GitFailureClassifier.isAuthFailure(sample), sample)
        }
        XCTAssertFalse(GitFailureClassifier.isAuthFailure("fatal: repository '/tmp/x' does not exist"))

        let identitySamples = [
            "Author identity unknown\n\n*** Please tell me who you are.\n\nRun\n\n  git config --global user.email \"you@example.com\"",
            "fatal: unable to auto-detect email address (got 'x@host.(none)')"
        ]
        for sample in identitySamples {
            XCTAssertTrue(GitFailureClassifier.isIdentityMissing(sample), sample)
        }

        XCTAssertTrue(GitFailureClassifier.isNothingToCommit("On branch main\nnothing to commit, working tree clean"))
        XCTAssertTrue(GitFailureClassifier.isNothingToCommit("no changes added to commit (use \"git add\")"))
        XCTAssertTrue(GitFailureClassifier.isFastForwardNotPossible("fatal: Not possible to fast-forward, aborting."))
        XCTAssertTrue(GitFailureClassifier.isBranchNotFound("fatal: invalid reference: nosuch"))
        XCTAssertTrue(GitFailureClassifier.isNoMergeInProgress("fatal: There is no merge to abort (MERGE_HEAD missing)."))
    }

    func testClassifyFailureMapsAuthIdentityNothingAndTruncatesSummary() throws {
        let client = GitClient(repositoryURL: URL(fileURLWithPath: "/tmp"))

        let auth = client.classifyFailure(
            GitCommandResult(exitCode: 128, stdout: "", stderr: "fatal: Authentication failed for 'https://x/a.git/'"),
            arguments: ["fetch"]
        )
        XCTAssertEqual(auth, .authFailed(stderrSummary: "fatal: Authentication failed for 'https://x/a.git/'"))

        let identity = client.classifyFailure(
            GitCommandResult(exitCode: 128, stdout: "", stderr: "Author identity unknown\n*** Please tell me who you are."),
            arguments: ["commit", "-m", "x"]
        )
        guard case GitError.identityMissing(let identitySummary) = identity else {
            return XCTFail("预期 identityMissing，实际：\(identity)")
        }
        XCTAssertTrue(identitySummary.contains("Please tell me who you are"))

        // commit 的 "nothing to commit" 在 stdout 上，也要能识别。
        let nothing = client.classifyFailure(
            GitCommandResult(exitCode: 1, stdout: "no changes added to commit (use \"git add\")", stderr: ""),
            arguments: ["commit", "-m", "x"]
        )
        XCTAssertEqual(nothing, .nothingToCommit)

        let longStderr = "fatal: " + String(repeating: "x", count: 2000)
        let failed = client.classifyFailure(
            GitCommandResult(exitCode: 1, stdout: "", stderr: longStderr),
            arguments: ["--literal-pathspecs", "push"]
        )
        guard case GitError.commandFailed(let command, let exitCode, let summary) = failed else {
            return XCTFail("预期 commandFailed，实际：\(failed)")
        }
        XCTAssertEqual(command, "git push")
        XCTAssertEqual(exitCode, 1)
        XCTAssertEqual(summary.count, GitErrorSummarizer.defaultLimit + 1)
        XCTAssertTrue(summary.hasSuffix("…"))

        XCTAssertEqual(GitErrorSummarizer.summarize("line1\n\n  line2\tline3  "), "line1 line2 line3")
        XCTAssertEqual(GitErrorSummarizer.summarize(""), "")
    }

    func testErrorDescriptionsAreNonEmpty() {
        let errors: [GitError] = [
            .gitNotFound(path: "/usr/bin/git"),
            .notARepository(path: "/tmp/x"),
            .invalidArgument("bad"),
            .timeout(command: "git push", seconds: 30),
            .commandFailed(command: "git push", exitCode: 1, stderrSummary: "boom"),
            .conflict(files: ["a.txt"]),
            .noRemote,
            .noUpstream(branch: "main"),
            .authFailed(stderrSummary: "auth"),
            .identityMissing(stderrSummary: "who"),
            .nothingToCommit,
            .fastForwardNotPossible,
            .branchNotFound("x"),
            .detachedHEAD,
            .noMergeInProgress
        ]
        for error in errors {
            XCTAssertFalse(error.description.isEmpty)
            XCTAssertEqual(error.errorDescription, error.description)
        }
        XCTAssertTrue(GitError.conflict(files: ["a.txt", "b.txt"]).description.contains("a.txt"))
        XCTAssertTrue(GitError.fastForwardNotPossible.description.contains("手动处理"))
    }
}
