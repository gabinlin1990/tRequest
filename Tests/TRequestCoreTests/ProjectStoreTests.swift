import XCTest
@testable import TRequestCore

final class ProjectStoreTests: XCTestCase {

    private var temporaryDirectories: [URL] = []

    override func tearDown() {
        let fileManager = FileManager.default
        for url in temporaryDirectories {
            try? fileManager.removeItem(at: url)
        }
        temporaryDirectories = []
        super.tearDown()
    }

    // MARK: - 辅助

    private func makeTemporaryDirectory(_ name: String = "trequest-tests") -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        temporaryDirectories.append(url)
        return url
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    // MARK: - 创建项目

    func testCreateProjectWritesExpectedLayout() throws {
        let root = makeTemporaryDirectory()
        var store = try ProjectStore.createProject(at: root, name: "演示项目", initGit: false)

        // 目录
        for relative in ["collections", "environments", "credentials", "suites", ".trequest/cache", ".trequest/history"] {
            var isDirectory: ObjCBool = false
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: root.appendingPathComponent(relative).path, isDirectory: &isDirectory),
                "缺少目录 \(relative)"
            )
            XCTAssertTrue(isDirectory.boolValue, "\(relative) 应该是目录")
        }

        // project.json
        let meta = try store.loadMeta()
        XCTAssertEqual(meta.schemaVersion, ProjectTemplates.currentSchemaVersion)
        XCTAssertEqual(meta.name, "演示项目")
        XCTAssertEqual(meta.id.uuidString.count, 36)

        let projectJSON = try String(contentsOf: root.appendingPathComponent("project.json"), encoding: .utf8)
        XCTAssertTrue(projectJSON.contains("\"schemaVersion\""))
        XCTAssertTrue(projectJSON.contains("\"name\" : \"演示项目\""), "JSON 应为格式化输出：\(projectJSON)")

        // credentials/refs.json（只有引用，无明文）
        let refsFile = root.appendingPathComponent("credentials/refs.json")
        XCTAssertTrue(exists(refsFile))
        let refsText = try String(contentsOf: refsFile, encoding: .utf8)
        XCTAssertTrue(refsText.contains("\"refs\""))
        XCTAssertTrue(refsText.contains("\"schemaVersion\""))
        XCTAssertFalse(refsText.lowercased().contains("password"))

        // .gitignore
        let gitignore = try String(contentsOf: root.appendingPathComponent(".gitignore"), encoding: .utf8)
        XCTAssertEqual(gitignore, ".trequest/\n*.tresponse\n.DS_Store\n")
        XCTAssertEqual(ProjectTemplates.gitignoreContent, gitignore)

        // 非 git 目录不应被误建 .git
        XCTAssertFalse(exists(root.appendingPathComponent(".git")))
    }

    func testCreateProjectRejectsExistingProjectAndUsesDirectoryName() throws {
        let root = makeTemporaryDirectory("my-cool-project")
        var store = try ProjectStore.createProject(at: root, name: nil, initGit: false)
        XCTAssertEqual(try store.loadMeta().name, root.lastPathComponent)

        XCTAssertThrowsError(try ProjectStore.createProject(at: root, name: "again", initGit: false)) { error in
            guard case ProjectStoreError.projectAlreadyExists = error else {
                return XCTFail("应为 projectAlreadyExists，实际 \(error)")
            }
        }
    }

    func testCreateProjectFailsWhenPathIsAFile() throws {
        let root = makeTemporaryDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("plainfile")
        try Data("x".utf8).write(to: file)
        XCTAssertThrowsError(try ProjectStore.createProject(at: file, name: nil, initGit: false)) { error in
            guard case ProjectStoreError.notADirectory = error else {
                return XCTFail("应为 notADirectory，实际 \(error)")
            }
        }
    }

    // MARK: - .gitignore 幂等

    func testEnsureGitignoreIsIdempotent() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        let gitignore = root.appendingPathComponent(".gitignore")

        // createProject 已经写对了，再调一次不应变化。
        XCTAssertFalse(try store.ensureGitignore())
        XCTAssertEqual(try String(contentsOf: gitignore, encoding: .utf8), ProjectTemplates.gitignoreContent)

        // 反复调用依然稳定。
        for _ in 0..<3 {
            XCTAssertFalse(try store.ensureGitignore())
        }
        XCTAssertEqual(try String(contentsOf: gitignore, encoding: .utf8), ProjectTemplates.gitignoreContent)
    }

    func testEnsureGitignoreAppendsOnlyMissingRules() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        let gitignore = root.appendingPathComponent(".gitignore")

        // 已有自定义规则 + 若干已存在的规则。
        let existing = """
        # 我自己的规则
        build/
        .trequest/
        *.xcconfig
        .DS_Store
        """
        try existing.write(to: gitignore, atomically: true, encoding: .utf8)

        XCTAssertTrue(try store.ensureGitignore(), "缺 *.tresponse，应该写盘")
        let merged = try String(contentsOf: gitignore, encoding: .utf8)

        XCTAssertTrue(merged.contains("# 我自己的规则"))
        XCTAssertTrue(merged.contains("build/"))
        XCTAssertTrue(merged.contains("*.xcconfig"))
        XCTAssertEqual(merged.components(separatedBy: ".trequest/").count - 1, 1, ".trequest/ 不应重复")
        XCTAssertEqual(merged.components(separatedBy: ".DS_Store").count - 1, 1, ".DS_Store 不应重复")
        XCTAssertEqual(merged.components(separatedBy: "*.tresponse").count - 1, 1, "*.tresponse 应被补上且只出现一次")

        // 再调一次：幂等。
        XCTAssertFalse(try store.ensureGitignore())
        XCTAssertEqual(try String(contentsOf: gitignore, encoding: .utf8), merged)
    }

    func testMergingGitignoreHandlesEmptyAndCRLF() {
        XCTAssertEqual(ProjectTemplates.mergingGitignore(existing: nil), ProjectTemplates.gitignoreContent)
        XCTAssertEqual(ProjectTemplates.mergingGitignore(existing: ""), ProjectTemplates.gitignoreContent)
        XCTAssertEqual(
            ProjectTemplates.mergingGitignore(existing: ".trequest/\r\n.DS_Store\r\n*.tresponse\r\n"),
            ".trequest/\n.DS_Store\n*.tresponse\n",
            "CRLF 统一成 LF，规则齐全时不重复、不改顺序"
        )
    }

    // MARK: - 集合 / 环境读写

    func testSaveAndListCollections() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)

        let request = APIRequest(name: "获取用户", method: .get, url: "https://example.com/users")
        let collection = CollectionGroup(name: "用户接口", items: [.request(request)])
        try store.save(collection: collection)

        XCTAssertTrue(exists(root.appendingPathComponent("collections/\(collection.id.uuidString).json")))

        var loading = store
        let listed = loading.listCollections()
        XCTAssertEqual(listed, [collection])
        XCTAssertTrue(loading.warnings.isEmpty)

        // 覆盖保存（同 id）
        var edited = collection
        edited.name = "用户接口 v2"
        try store.save(collection: edited)
        var reloading = store
        XCTAssertEqual(reloading.listCollections().map { $0.name }, ["用户接口 v2"])

        // 删除
        try store.delete(collectionID: collection.id)
        var afterDelete = store
        XCTAssertTrue(afterDelete.listCollections().isEmpty)
    }

    func testSaveAndListEnvironments() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)

        let environment = APIEnvironment(
            name: "Staging",
            variables: [KeyValueItem(key: "baseUrl", value: "https://staging.example.com")]
        )
        try store.save(environment: environment)

        var loading = store
        XCTAssertEqual(loading.listEnvironments(), [environment])
        XCTAssertEqual(loading.listEnvironments().first?.variableContext["baseUrl"], "https://staging.example.com")
    }

    func testCredentialRefsFileRoundtripThroughStore() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)

        let refs = [
            CredentialRef(id: "cred-a", name: "A", kind: .bearer, headerName: "Authorization"),
            CredentialRef(id: "cred-b", name: "B", kind: .customHTTP, endpoint: "http://127.0.0.1:9000/token", jsonPath: "$.token")
        ]
        try store.save(credentialRefs: refs)

        var loading = store
        XCTAssertEqual(loading.loadCredentialRefs(), refs)
    }

    // MARK: - 容忍加载

    func testLoadProjectWithUnknownSchemaVersionAndExtraFields() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)

        let messy = """
        {
          "schemaVersion": 99,
          "name": "未来版本项目",
          "futureField": { "deep": [1, 2, 3] }
        }
        """
        try messy.write(to: store.projectFileURL, atomically: true, encoding: .utf8)

        var loading = try ProjectStore.loadProject(at: root)
        XCTAssertEqual(loading.warnings.count, 1, "未知 schemaVersion 应该记告警而不是崩")
        XCTAssertTrue(loading.warnings[0].contains("99"), "告警应带上版本号：\(loading.warnings)")

        let meta = try loading.loadMeta()
        XCTAssertEqual(meta.name, "未来版本项目")
        XCTAssertEqual(meta.schemaVersion, 99)
    }

    func testListCollectionsSkipsBrokenFileWithWarning() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)

        let good = CollectionGroup(name: "好的集合")
        try store.save(collection: good)
        try Data("{ this is not json".utf8)
            .write(to: root.appendingPathComponent("collections/broken.json"))

        var loading = store
        let collections = loading.listCollections()
        XCTAssertEqual(collections.map { $0.name }, ["好的集合"])
        XCTAssertEqual(loading.warnings.count, 1)
        XCTAssertTrue(loading.warnings[0].contains("broken.json"))
    }

    func testCollectionWithMissingFieldsStillLoads() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        let json = """
        { "name": "极简集合", "items": [ { "type": "request", "request": { "url": "https://x" } } ], "extra": true }
        """
        try Data(json.utf8).write(to: root.appendingPathComponent("collections/minimal.json"))

        var loading = store
        let collections = loading.listCollections()
        XCTAssertEqual(collections.count, 1)
        XCTAssertEqual(collections.first?.name, "极简集合")
        XCTAssertEqual(collections.first?.items.first?.request?.url, "https://x")
        XCTAssertEqual(collections.first?.items.first?.request?.method, .get)
        XCTAssertTrue(loading.warnings.isEmpty, "字段缺失是容忍的，不该有告警：\(loading.warnings)")
    }

    func testLoadProjectThrowsWhenMissing() {
        let root = makeTemporaryDirectory()
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        XCTAssertThrowsError(try ProjectStore.loadProject(at: root)) { error in
            guard case ProjectStoreError.projectNotFound = error else {
                return XCTFail("应为 projectNotFound，实际 \(error)")
            }
        }
    }

    func testWriteIsAtomicAndLeavesNoTempFiles() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        try store.save(collection: CollectionGroup(name: "C"))

        let entries = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("collections").path)
        XCTAssertEqual(entries.count, 1)
        XCTAssertTrue(entries.allSatisfy { $0.hasSuffix(".json") }, "不应残留临时文件：\(entries)")
    }

    // MARK: - git init

    func testCreateProjectWithGitInitCreatesRepository() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/git") else {
            throw XCTSkip("环境里没有 /usr/bin/git")
        }
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "git 项目", initGit: true)
        XCTAssertTrue(exists(root.appendingPathComponent(".git")), "应创建 .git 目录")
        XCTAssertTrue(store.warnings.isEmpty, "git init 不应产生告警：\(store.warnings)")
    }

    func testCreateProjectInsideExistingGitRepositoryDoesNotNestRepository() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/git") else {
            throw XCTSkip("环境里没有 /usr/bin/git")
        }
        let outer = makeTemporaryDirectory("outer-repo")
        try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: true)
        // 外层仓库：真实 git init
        let initProcess = Process()
        initProcess.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        initProcess.arguments = ["-C", outer.path, "init", "--quiet"]
        try initProcess.run()
        initProcess.waitUntilExit()
        XCTAssertEqual(initProcess.terminationStatus, 0)
        XCTAssertTrue(exists(outer.appendingPathComponent(".git")))

        let projectRoot = outer.appendingPathComponent("nested/deeper/项目", isDirectory: true)
        let store = try ProjectStore.createProject(at: projectRoot, name: "嵌套项目", initGit: true)
        XCTAssertFalse(exists(projectRoot.appendingPathComponent(".git")), "祖先目录已是 Git 仓库时不应再建嵌套仓库")
        XCTAssertTrue(
            store.warnings.contains { $0.contains("已有 Git 仓库") && $0.contains("跳过 git init") },
            "应在 warnings 里说明跳过 git init：\(store.warnings)"
        )
    }

    func testCreateProjectInsideGitWorktreeFileDoesNotNestRepository() throws {
        let outer = makeTemporaryDirectory("outer-worktree")
        let projectRoot = outer.appendingPathComponent("sub/project", isDirectory: true)
        try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: true)
        // 子模块 / worktree 的 .git 是一个文件（gitdir: …），也算祖先仓库
        try Data("gitdir: /tmp/fake-git-dir\n".utf8).write(to: outer.appendingPathComponent(".git"))

        let store = try ProjectStore.createProject(at: projectRoot, name: "子模块里的项目", initGit: true)
        XCTAssertFalse(exists(projectRoot.appendingPathComponent(".git")))
        XCTAssertTrue(
            store.warnings.contains { $0.contains("已有 Git 仓库") },
            "应识别 .git 文件（worktree / 子模块）并跳过 git init：\(store.warnings)"
        )
    }

    func testEnclosingGitRepositoryFindsNearestAncestor() throws {
        let outer = makeTemporaryDirectory("enclosing")
        let inner = outer.appendingPathComponent("a/b/c", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        XCTAssertNil(ProjectStore.enclosingGitRepository(for: inner), "没有 .git 祖先时应为 nil")
        try FileManager.default.createDirectory(at: outer.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let found = try XCTUnwrap(ProjectStore.enclosingGitRepository(for: inner))
        XCTAssertEqual(found.resolvingSymlinksInPath().path, outer.resolvingSymlinksInPath().path)
    }

    // MARK: - runGit / runProcess（管道并发读取，不大输出死锁）

    func testRunGitReportsVersion() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/git") else {
            throw XCTSkip("环境里没有 /usr/bin/git")
        }
        XCTAssertNil(ProjectStore.runGit(arguments: ["--version"]), "git --version 应成功（返回 nil）")
    }

    func testRunProcessHandlesLargeStdoutAndStderrWithoutDeadlock() {
        // stdout 200 KB + stderr 200 KB，都远超管道缓冲区（~64 KB）：
        // 旧实现（共用一根 Pipe 且 waitUntilExit 之后才读）会死锁；新实现必须正常返回「退出码 4：…」。
        let script = "yes out | head -c 200000; yes err | head -c 200000 >&2; exit 4"
        let done = expectation(description: "runProcess 读完长输出并返回")
        let box = SyncBox<String?>()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = ProjectStore.runProcess(executable: "/bin/sh", arguments: ["-c", script])
            box.set(result)
            done.fulfill()
        }
        wait(for: [done], timeout: 15)

        guard let result = box.value, let result else {
            XCTFail("应返回非 nil 的错误描述（退出码 4）")
            return
        }
        XCTAssertTrue(result.hasPrefix("退出码 4："), "错误描述应带退出码：\(result.prefix(40))")
        XCTAssertTrue(result.contains("err"), "错误描述应包含 stderr 输出")
        XCTAssertTrue(result.contains("out"), "错误描述应包含 stdout 输出")
        XCTAssertGreaterThan(result.count, 350_000, "两路输出都应被完整读回（实际 \(result.count) 字符）")
    }

    func testRunProcessSuccessIgnoresOutputStreams() {
        let result = ProjectStore.runProcess(executable: "/bin/sh", arguments: ["-c", "yes x | head -c 200000; exit 0"])
        XCTAssertNil(result, "退出码 0 时返回 nil（大输出也不应死锁）")
    }

    func testRunProcessMissingExecutable() {
        let result = ProjectStore.runProcess(executable: "/definitely/not/here/\(UUID().uuidString)", arguments: [])
        XCTAssertNotNil(result)
    }

    // MARK: - delete(collectionID:)（删除集合文件）

    func testDeleteCollectionRemovesOnlyThatFileAndKeepsOthers() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        let a = CollectionGroup(name: "A", items: [.request(APIRequest(name: "a", method: .get, url: "https://example.test/a"))])
        let b = CollectionGroup(name: "B", items: [.request(APIRequest(name: "b", method: .get, url: "https://example.test/b"))])
        try store.save(collection: a)
        try store.save(collection: b)
        let fileA = store.collectionFileURL(id: a.id)
        let fileB = store.collectionFileURL(id: b.id)
        let bBytesBefore = try Data(contentsOf: fileB)

        try store.delete(collectionID: a.id)
        XCTAssertFalse(exists(fileA), "被删集合文件没了")
        XCTAssertTrue(exists(fileB), "其它集合文件不动")
        XCTAssertEqual(try Data(contentsOf: fileB), bBytesBefore, "其它集合文件字节不变")

        var loading = store
        XCTAssertEqual(loading.listCollections().map(\.name), ["B"])
        XCTAssertTrue(loading.warnings.isEmpty)
        // 目录里只有 B 的 JSON（不残留临时文件 / 备份）
        let files = try FileManager.default.contentsOfDirectory(atPath: store.collectionsDirectoryURL.path)
        XCTAssertEqual(files, ["\(b.id.uuidString).json"])
        // 删过的项目重新打开仍能正常加载
        let reopened = try ProjectStore.loadProject(at: root)
        var reloading = reopened
        XCTAssertEqual(reloading.listCollections().map(\.name), ["B"])
    }

    func testDeleteCollectionTwiceAndUnknownIDAreTolerant() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        let c = CollectionGroup(name: "C")
        try store.save(collection: c)
        try store.delete(collectionID: c.id)
        XCTAssertNoThrow(try store.delete(collectionID: c.id), "已删过再删一次不报错")
        XCTAssertNoThrow(try store.delete(collectionID: UUID()), "不存在的集合 id 不报错、不动目录")
        let files = try FileManager.default.contentsOfDirectory(atPath: store.collectionsDirectoryURL.path)
        XCTAssertTrue(files.filter { $0.hasSuffix(".json") }.isEmpty)
        var loading = store
        XCTAssertTrue(loading.listCollections().isEmpty)
    }

    func testDeleteCollectionAlsoRemovesItsSecretScopeOnly() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        let secretA = KeyValueItem(key: "apiKey", value: "secret-a", isSecret: true)
        let secretB = KeyValueItem(key: "apiKey", value: "secret-b", isSecret: true)
        let a = CollectionGroup(name: "A", items: [], variables: [secretA])
        let b = CollectionGroup(name: "B", items: [], variables: [secretB])
        try store.save(collection: a)
        try store.save(collection: b)

        try store.delete(collectionID: a.id)
        let secrets = store.secretStore.load()
        XCTAssertNil(secrets.secret(scope: a.id, itemID: secretA.id), "被删集合的 secret 作用域清掉")
        XCTAssertEqual(secrets.secret(scope: b.id, itemID: secretB.id), "secret-b", "其它集合的 secret 保留")
    }

    func testDeleteCollectionThenSaveAnotherCollectionLeavesNoTempFiles() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        let a = CollectionGroup(name: "A")
        let b = CollectionGroup(name: "B")
        try store.save(collection: a)
        try store.save(collection: b)
        try store.delete(collectionID: a.id)
        var edited = b
        edited.name = "B2"
        try store.save(collection: edited)
        let files = try FileManager.default.contentsOfDirectory(atPath: store.collectionsDirectoryURL.path)
        XCTAssertFalse(files.contains { $0.hasSuffix(".tmp") || $0.hasPrefix(".") }, "原子写不残留临时文件：\(files)")
        XCTAssertEqual(files, ["\(b.id.uuidString).json"])
    }
}

/// 测试用的简单线程安全盒子（后台队列放结果，主线程在 expectation 之后读）。
private final class SyncBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value?

    var value: Value? {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set(_ value: Value) {
        lock.lock()
        storage = value
        lock.unlock()
    }
}
