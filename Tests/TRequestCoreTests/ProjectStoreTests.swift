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
}
