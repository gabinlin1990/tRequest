import XCTest
@testable import TRequestCore

/// 本地版本历史库（`.trequest/versions/`）：采集 / 合并 / 保留 GC / 孤儿 blob / diff / 恢复 / 路径安全。
final class VersionHistoryStoreTests: XCTestCase {

    private var scratchDirectories: [URL] = []

    override func tearDown() {
        for url in scratchDirectories {
            try? FileManager.default.removeItem(at: url)
        }
        scratchDirectories = []
        super.tearDown()
    }

    // MARK: - 辅助

    private func makeTemporaryDirectory(_ label: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-versions-\(label)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        scratchDirectories.append(url)
        return url
    }

    private func makeProject(_ label: String = "project") throws -> (root: URL, store: ProjectStore) {
        let root = makeTemporaryDirectory(label)
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        return (root, store)
    }

    private func writeText(_ text: String, to url: URL, permissions: Int? = nil) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: .atomic)
        if let permissions {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        }
    }

    private func snapshotFiles(in root: URL) -> [String] {
        let dir = root.appendingPathComponent(".trequest/versions/snapshots")
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    private func blobFiles(in root: URL) -> [String] {
        let dir = root.appendingPathComponent(".trequest/versions/blobs")
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    private func permissions(of url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
    }

    /// 可拨动的测试时钟。
    private final class TestClock {
        var now: Date
        init(_ now: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
            self.now = now
        }
        func advance(_ seconds: TimeInterval) {
            now = now.addingTimeInterval(seconds)
        }
    }

    private func makeStore(
        root: URL,
        policy: VersionHistoryPolicy = .default,
        clock: TestClock? = nil
    ) -> VersionHistoryStore {
        if let clock {
            return VersionHistoryStore(projectRootURL: root, policy: policy, now: { clock.now })
        }
        return VersionHistoryStore(projectRootURL: root, policy: policy)
    }

    private func writeCollection(_ store: ProjectStore, id: UUID, name: String, urlPath: String = "https://example.test/a") throws {
        // 固定请求 id：同 name 的集合文件字节完全确定（便于验证 blob 去重）。
        let requestID = UUID(uuidString: "11111111-1111-1111-1111-111111111111") ?? UUID()
        let request = APIRequest(id: requestID, name: name, method: .get, url: urlPath)
        try store.save(collection: CollectionGroup(id: id, name: name, items: [.request(request)]))
    }

    // MARK: - 采集

    func testCaptureFirstSnapshotWritesManifestAndBlobs() throws {
        let (root, project) = try makeProject()
        let collectionID = UUID()
        try writeCollection(project, id: collectionID, name: "集合一")
        let clock = TestClock()
        let store = makeStore(root: root, clock: clock)

        let snapshot = try XCTUnwrap(store.capture(action: "打开项目"))
        XCTAssertEqual(snapshot.action, "打开项目")
        XCTAssertEqual(snapshot.createdAt, clock.now)
        XCTAssertEqual(snapshot.schemaVersion, VersionHistoryStore.currentSchemaVersion)
        XCTAssertTrue(snapshot.id.hasPrefix("1800000000000-"), snapshot.id)
        let paths = snapshot.files.map(\.path)
        XCTAssertEqual(paths, paths.sorted(), "文件清单按路径排序")
        XCTAssertTrue(paths.contains("project.json"))
        XCTAssertTrue(paths.contains("credentials/refs.json"))
        XCTAssertTrue(paths.contains("collections/\(collectionID.uuidString).json"))

        // 每条 blob 都在、内容与哈希一致
        for entry in snapshot.files {
            let blobURL = root.appendingPathComponent(".trequest/versions/blobs/\(entry.sha256)")
            let data = try Data(contentsOf: blobURL)
            XCTAssertEqual(data.count, entry.byteCount)
            XCTAssertEqual(VersionHistoryStore.sha256Hex(data), entry.sha256)
        }
        // 权限：目录 0700、blob / 清单 0600
        XCTAssertEqual(permissions(of: root.appendingPathComponent(".trequest/versions")), 0o700)
        XCTAssertEqual(permissions(of: root.appendingPathComponent(".trequest/versions/blobs")), 0o700)
        XCTAssertEqual(permissions(of: root.appendingPathComponent(".trequest/versions/snapshots")), 0o700)
        let firstEntry = try XCTUnwrap(snapshot.files.first)
        XCTAssertEqual(permissions(of: root.appendingPathComponent(".trequest/versions/blobs/\(firstEntry.sha256)")), 0o600)
        XCTAssertEqual(permissions(of: root.appendingPathComponent(".trequest/versions/snapshots/\(snapshot.id).json")), 0o600)

        // 清单文件只引用 blob，不嵌文件内容
        let manifest = try String(contentsOf: root.appendingPathComponent(".trequest/versions/snapshots/\(snapshot.id).json"), encoding: .utf8)
        XCTAssertTrue(manifest.contains(entrySHA(snapshot, path: "project.json")))
        XCTAssertFalse(manifest.contains("example.test"), "快照 JSON 不应内嵌项目文件内容")
    }

    private func entrySHA(_ snapshot: VersionSnapshot, path: String) -> String {
        snapshot.files.first(where: { $0.path == path })?.sha256 ?? ""
    }

    func testCaptureWithoutChangesReturnsNil() throws {
        let (root, project) = try makeProject()
        try writeCollection(project, id: UUID(), name: "A")
        let clock = TestClock()
        let store = makeStore(root: root, clock: clock)
        XCTAssertNotNil(store.capture(action: "打开项目"))
        clock.advance(60)
        XCTAssertNil(store.capture(action: "保存请求"), "内容没变不应产生新快照")
        XCTAssertEqual(snapshotFiles(in: root).count, 1)
        XCTAssertEqual(store.listSnapshots().count, 1)
    }

    func testCaptureChangedContentWritesOnlyNewBlobAndDeduplicates() throws {
        let (root, project) = try makeProject()
        let collectionID = UUID()
        try writeCollection(project, id: collectionID, name: "A")
        let clock = TestClock()
        let store = makeStore(root: root, clock: clock)
        let first = try XCTUnwrap(store.capture(action: "打开项目"))
        let blobsAfterFirst = blobFiles(in: root)
        let projectBlob = try XCTUnwrap(first.files.first(where: { $0.path == "project.json" })?.sha256)

        clock.advance(5)
        try writeCollection(project, id: collectionID, name: "B")
        let second = try XCTUnwrap(store.capture(action: "修改请求 登录"))
        let blobsAfterSecond = blobFiles(in: root)
        // 只新增了变化了的集合文件那一个 blob；project.json / refs.json 复用
        XCTAssertEqual(blobsAfterSecond.count, blobsAfterFirst.count + 1)
        XCTAssertTrue(blobsAfterSecond.contains(projectBlob))
        XCTAssertEqual(second.files.first(where: { $0.path == "project.json" })?.sha256, projectBlob)
        let changedPaths = second.files.filter { entry in
            first.files.first(where: { $0.path == entry.path })?.sha256 != entry.sha256
        }.map(\.path)
        XCTAssertEqual(changedPaths, ["collections/\(collectionID.uuidString).json"])

        // 同内容去重：再改回第一次的内容，不新增 blob
        clock.advance(5)
        try writeCollection(project, id: collectionID, name: "A")
        let third = try XCTUnwrap(store.capture(action: "撤销"))
        XCTAssertEqual(blobFiles(in: root).count, blobsAfterSecond.count, "改回旧内容复用已有 blob，不新增")
        XCTAssertEqual(third.files.first(where: { $0.path == "collections/\(collectionID.uuidString).json" })?.sha256,
                       first.files.first(where: { $0.path == "collections/\(collectionID.uuidString).json" })?.sha256)
    }

    func testCaptureNativeContentNotEmbeddedAndCatalogOnlyWhitelistedFiles() throws {
        let (root, project) = try makeProject()
        let collectionID = UUID()
        let marker = "UNIQUE-BODY-MARKER-96f1"
        let request = APIRequest(name: marker, method: .get, url: "https://example.test/marker")
        try project.save(collection: CollectionGroup(id: collectionID, name: "A", items: [.request(request)]))
        // 非白名单 / 超限 / 非 UTF-8 / 嵌套目录文件
        try writeText("readme marker README_MARKER", to: root.appendingPathComponent("README.md"))
        try writeText("local marker", to: root.appendingPathComponent(".trequest/cache/notes.json"))
        try writeText("{}", to: root.appendingPathComponent("collections/nested/deep.json"))
        try Data(repeating: 0x41, count: 1024 * 1024 + 10).write(to: root.appendingPathComponent("collections/big.json"))
        try Data([0xFF, 0xFE, 0xFD, 0x00, 0x80]).write(to: root.appendingPathComponent("environments/bin.json"))
        try writeText("{}", to: root.appendingPathComponent("credentials/other.json"))

        let store = makeStore(root: root)
        let snapshot = try XCTUnwrap(store.capture(action: "打开项目"))
        let paths = snapshot.files.map(\.path)
        XCTAssertTrue(paths.contains("project.json"))
        XCTAssertTrue(paths.contains("collections/\(collectionID.uuidString).json"))
        XCTAssertFalse(paths.contains { $0.hasPrefix(".trequest/") })
        XCTAssertFalse(paths.contains("README.md"))
        XCTAssertFalse(paths.contains(".gitignore"))
        XCTAssertFalse(paths.contains("collections/nested/deep.json"))
        XCTAssertFalse(paths.contains("collections/big.json"))
        XCTAssertFalse(paths.contains("environments/bin.json"))
        XCTAssertFalse(paths.contains("credentials/other.json"))

        let manifest = try String(contentsOf: root.appendingPathComponent(".trequest/versions/snapshots/\(snapshot.id).json"), encoding: .utf8)
        XCTAssertFalse(manifest.contains(marker), "快照清单只记 hash，不含请求内容")
        let blob = try XCTUnwrap(snapshot.files.first(where: { $0.path == "collections/\(collectionID.uuidString).json" }))
        let blobText = try String(contentsOf: root.appendingPathComponent(".trequest/versions/blobs/\(blob.sha256)"), encoding: .utf8)
        XCTAssertTrue(blobText.contains(marker), "blob 里是原始字节")
    }

    func testCaptureRespectsCustomMaxFileBytes() throws {
        let (root, project) = try makeProject()
        try writeCollection(project, id: UUID(), name: "A")
        var policy = VersionHistoryPolicy.default
        policy.maxFileBytes = 10
        let store = makeStore(root: root, policy: policy)
        let snapshot = store.capture(action: "打开项目")
        // 所有白名单文件都超过 10 字节 → 全部跳过 → 不创建空快照
        XCTAssertNil(snapshot, "全部文件都超限时不会创建空快照")
    }

    func testOldProjectWithoutVersionsDirectoryWorksOnFirstCapture() throws {
        let (root, project) = try makeProject()
        let collectionID = UUID()
        try writeCollection(project, id: collectionID, name: "A")
        try FileManager.default.removeItem(at: root.appendingPathComponent(".trequest/versions"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".trequest/versions").path))
        let store = makeStore(root: root)
        let snapshot = try XCTUnwrap(store.capture(action: "打开项目"))
        XCTAssertEqual(snapshot.files.filter { $0.path.hasPrefix("collections/") }.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".trequest/versions/blobs").path))
    }

    func testProjectTemplatesIncludeVersionDirectoriesAndGitignore() {
        XCTAssertTrue(ProjectTemplates.requiredDirectories.contains(".trequest/versions"))
        XCTAssertTrue(ProjectTemplates.requiredDirectories.contains(".trequest/versions/snapshots"))
        XCTAssertTrue(ProjectTemplates.requiredDirectories.contains(".trequest/versions/blobs"))
        XCTAssertTrue(ProjectTemplates.gitignoreRules.contains(".trequest/"))
        XCTAssertTrue(ProjectTemplates.gitignoreContent.contains(".trequest/"))
    }

    // MARK: - action / 时间 / 可排序 id

    func testActionAndInjectedClockOrderSnapshots() throws {
        let (root, project) = try makeProject()
        let collectionID = UUID()
        let clock = TestClock()
        let store = makeStore(root: root, clock: clock)
        try writeCollection(project, id: collectionID, name: "A")
        let s1 = try XCTUnwrap(store.capture(action: "打开项目"))
        clock.advance(10)
        try writeCollection(project, id: collectionID, name: "B")
        let s2 = try XCTUnwrap(store.capture(action: "修改请求 登录"))
        clock.advance(10)
        try writeCollection(project, id: collectionID, name: "C")
        let s3 = try XCTUnwrap(store.capture(action: "导入 Postman"))

        XCTAssertLessThan(s1.id, s2.id)
        XCTAssertLessThan(s2.id, s3.id)
        XCTAssertEqual(s1.createdAt, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(s2.createdAt, Date(timeIntervalSince1970: 1_800_000_010))
        XCTAssertEqual(s3.createdAt, Date(timeIntervalSince1970: 1_800_000_020))
        let listed = store.listSnapshots()
        XCTAssertEqual(listed.map(\.id), [s3.id, s2.id, s1.id], "新快照在前")
        XCTAssertEqual(listed.map(\.action), ["导入 Postman", "修改请求 登录", "打开项目"])
    }

    func testSnapshotIDsAreMonotonicWithinSameMillisecond() throws {
        let (root, project) = try makeProject()
        let collectionID = UUID()
        let clock = TestClock()
        let store = makeStore(root: root, clock: clock)
        try writeCollection(project, id: collectionID, name: "A")
        let s1 = try XCTUnwrap(store.capture(action: "a"))
        try writeCollection(project, id: collectionID, name: "B")
        let s2 = try XCTUnwrap(store.capture(action: "b"))
        XCTAssertEqual(s1.createdAt, s2.createdAt)
        XCTAssertLessThan(s1.id, s2.id, "同一毫秒内连续抓也要严格递增")
    }

    // MARK: - 自动保存合并

    func testAutosaveCoalescesWithinWindowAndGroupsNewAfterWindow() throws {
        let (root, project) = try makeProject()
        let collectionID = UUID()
        let clock = TestClock()
        let store = makeStore(root: root, clock: clock)
        try writeCollection(project, id: collectionID, name: "A")
        let first = try XCTUnwrap(store.capture(action: "自动保存", coalescable: true))
        XCTAssertNil(first.updatedAt)

        clock.advance(30)
        try writeCollection(project, id: collectionID, name: "B")
        let second = try XCTUnwrap(store.capture(action: "自动保存", coalescable: true))
        XCTAssertEqual(second.id, first.id, "2 分钟窗口内合并进最近一条")
        XCTAssertEqual(second.createdAt, first.createdAt)
        XCTAssertEqual(second.updatedAt, clock.now)
        let countAfterCoalesce = store.listSnapshots().count
        XCTAssertEqual(countAfterCoalesce, 1)
        // 合并后清单已更新为最新内容
        let latest = try XCTUnwrap(store.listSnapshots().first)
        XCTAssertNotEqual(latest.files.first(where: { $0.path == "collections/\(collectionID.uuidString).json" })?.sha256,
                          first.files.first(where: { $0.path == "collections/\(collectionID.uuidString).json" })?.sha256)

        // 窗口从 createdAt 起算：超过 120 秒 → 新快照
        clock.advance(95) // 距 createdAt 125 秒
        try writeCollection(project, id: collectionID, name: "C")
        let third = try XCTUnwrap(store.capture(action: "自动保存", coalescable: true))
        XCTAssertNotEqual(third.id, first.id)
        XCTAssertEqual(store.listSnapshots().count, 2)
    }

    func testNonCoalescableOrDifferentActionCreatesNewSnapshot() throws {
        let (root, project) = try makeProject()
        let collectionID = UUID()
        let clock = TestClock()
        let store = makeStore(root: root, clock: clock)
        try writeCollection(project, id: collectionID, name: "A")
        XCTAssertNotNil(store.capture(action: "自动保存", coalescable: true))

        clock.advance(10)
        try writeCollection(project, id: collectionID, name: "B")
        let explicit = try XCTUnwrap(store.capture(action: "保存请求", coalescable: false))
        XCTAssertNotEqual(store.listSnapshots().count, 1)
        XCTAssertEqual(explicit.action, "保存请求")

        clock.advance(10)
        try writeCollection(project, id: collectionID, name: "C")
        let otherAction = try XCTUnwrap(store.capture(action: "导入 Postman", coalescable: true))
        XCTAssertNotEqual(otherAction.id, explicit.id, "action 不同不合并")
        XCTAssertEqual(store.listSnapshots().count, 3)
    }

    // MARK: - 保留 / GC

    func testRetentionMaxSnapshotsKeepsNewestAndPrunesOrphanBlobs() throws {
        let (root, project) = try makeProject()
        let collectionID = UUID()
        let clock = TestClock()
        var policy = VersionHistoryPolicy.default
        policy.maxSnapshots = 3
        policy.minRetainedSnapshots = 10 // 夹到 maxSnapshots = 3
        let store = makeStore(root: root, policy: policy, clock: clock)
        var ids: [String] = []
        for index in 0..<5 {
            try writeCollection(project, id: collectionID, name: "v\(index)")
            clock.advance(1)
            ids.append(try XCTUnwrap(store.capture(action: "动作 \(index)")).id)
        }
        let listed = store.listSnapshots()
        XCTAssertEqual(listed.count, 3, "超过 maxSnapshots 自动清理最旧的")
        XCTAssertEqual(listed.map(\.id), Array(ids.suffix(3).reversed()))
        // 被清理快照独有的 blob 也没了
        let referenced = Set(listed.flatMap { $0.files.map(\.sha256) })
        XCTAssertEqual(Set(blobFiles(in: root)), referenced, "孤儿 blob 已回收")
        XCTAssertEqual(snapshotFiles(in: root).count, 3)
    }

    func testRetentionMaxAgeTrimsOldSnapshotsWithFloor() throws {
        let (root, project) = try makeProject()
        let collectionID = UUID()
        let clock = TestClock()
        var policy = VersionHistoryPolicy.default
        policy.maxSnapshots = 100
        policy.maxAgeDays = 1
        policy.minRetainedSnapshots = 2
        policy.minRetainedRecentSeconds = 0
        let store = makeStore(root: root, policy: policy, clock: clock)

        try writeCollection(project, id: collectionID, name: "day0")
        XCTAssertNotNil(store.capture(action: "day0"))
        clock.advance(2 * 86_400)
        try writeCollection(project, id: collectionID, name: "day2")
        XCTAssertNotNil(store.capture(action: "day2")) // 两条：都没超 floor=2 → 不删
        XCTAssertEqual(store.listSnapshots().count, 2)

        clock.advance(2 * 86_400)
        try writeCollection(project, id: collectionID, name: "day4")
        XCTAssertNotNil(store.capture(action: "day4")) // 3 条，最旧 4 天 > 1 天 → 删到 2 条
        let listed = store.listSnapshots()
        XCTAssertEqual(listed.count, 2)
        XCTAssertEqual(listed.map(\.action), ["day4", "day2"])
    }

    func testRetentionMaxTotalBlobBytesTrimsOldestButKeepsFloor() throws {
        let (root, project) = try makeProject()
        let collectionID = UUID()
        let clock = TestClock()
        let bigName = String(repeating: "大", count: 200)

        // 先量一个快照的 blob 体积：base（project.json + refs）+ 一个集合文件（约 C 字节）
        try writeCollection(project, id: collectionID, name: bigName + "probe")
        let probeStore = makeStore(root: root, policy: .default, clock: clock)
        let probeSnapshot = try XCTUnwrap(probeStore.capture(action: "probe"))
        var blobSizes: [String: Int] = [:]
        for entry in probeSnapshot.files {
            let url = root.appendingPathComponent(".trequest/versions/blobs/\(entry.sha256)")
            blobSizes[entry.path] = (try? Data(contentsOf: url))?.count ?? 0
        }
        let baseBytes = (blobSizes["project.json"] ?? 0) + (blobSizes["credentials/refs.json"] ?? 0)
        let collectionPath = "collections/\(collectionID.uuidString).json"
        let collectionBytes = blobSizes[collectionPath] ?? 0
        XCTAssertGreaterThan(collectionBytes, 100)
        try FileManager.default.removeItem(at: root.appendingPathComponent(".trequest/versions"))

        // 上限 = 刚好装下 2 条快照（base + 2 个不同集合 blob）再多一点；第 3 条起就要清理
        var policy = VersionHistoryPolicy.default
        policy.maxSnapshots = 100
        policy.maxAgeDays = 10_000
        policy.minRetainedSnapshots = 2
        policy.minRetainedRecentSeconds = 0
        policy.maxTotalBlobBytes = baseBytes + collectionBytes * 2 + 64
        let store = makeStore(root: root, policy: policy, clock: clock)
        try writeCollection(project, id: collectionID, name: bigName + "0")
        XCTAssertNotNil(store.capture(action: "0"))
        for index in 1..<6 {
            clock.advance(1)
            try writeCollection(project, id: collectionID, name: bigName + "\(index)")
            XCTAssertNotNil(store.capture(action: "\(index)"))
        }
        let listed = store.listSnapshots()
        XCTAssertEqual(listed.count, 2, "超体积上限从最旧的删，保留底线 2 条")
        XCTAssertEqual(listed.first?.action, "5", "最新的一条永远保留")
        let totalBlobBytes = blobFiles(in: root).reduce(0) { sum, name in
            sum + ((try? Data(contentsOf: root.appendingPathComponent(".trequest/versions/blobs/\(name)")))?.count ?? 0)
        }
        XCTAssertLessThanOrEqual(totalBlobBytes, policy.maxTotalBlobBytes, "清理后 blob 总体积压回上限内")
    }

    func testPruneOrphanBlobsKeepsReferencedAndIsConservativeOnCorruptManifest() throws {
        let (root, project) = try makeProject()
        try writeCollection(project, id: UUID(), name: "A")
        let clock = TestClock()
        let store = makeStore(root: root, clock: clock)
        let snapshot = try XCTUnwrap(store.capture(action: "打开项目"))
        let referenced = snapshot.files.map(\.sha256).sorted()

        // 放一个没被任何快照引用的孤儿 blob
        let orphanName = String(repeating: "ab", count: 32)
        let orphanURL = root.appendingPathComponent(".trequest/versions/blobs/\(orphanName)")
        try Data("orphan".utf8).write(to: orphanURL)
        let report = store.pruneOrphanBlobs()
        XCTAssertEqual(report.removedBlobs, [orphanName])
        XCTAssertEqual(report.removedBlobBytes, 6)
        XCTAssertEqual(blobFiles(in: root), referenced, "被引用的 blob 一个都不能删")

        // 坏 manifest：保守不删任何 blob
        try Data("orphan-2".utf8).write(to: orphanURL)
        let corruptURL = root.appendingPathComponent(".trequest/versions/snapshots/9999999999999-deadbeef.json")
        try Data("{ not json".utf8).write(to: corruptURL)
        let conservative = store.pruneOrphanBlobs()
        XCTAssertTrue(conservative.removedBlobs.isEmpty, "有坏清单时一个 blob 都不删")
        XCTAssertEqual(conservative.skippedCorruptSnapshots, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanURL.path))
        // 损坏清单在 listSnapshots 里被跳过并记告警
        let listed = store.listSnapshots()
        XCTAssertEqual(listed.map(\.id), [snapshot.id])
        XCTAssertTrue(store.warnings.contains { $0.contains("跳过无法解析的版本快照") })
    }

    func testListSnapshotsSkipsCorruptManifest() throws {
        let (root, project) = try makeProject()
        try writeCollection(project, id: UUID(), name: "A")
        let store = makeStore(root: root)
        let snapshot = try XCTUnwrap(store.capture(action: "打开项目"))
        try Data("{}".utf8).write(to: root.appendingPathComponent(".trequest/versions/snapshots/0000000000001-badbadbad.json"))
        let listed = store.listSnapshots()
        XCTAssertEqual(listed.map(\.id), [snapshot.id])
        XCTAssertFalse(store.warnings.isEmpty)
    }

    // MARK: - 变更列表 / 统计

    func testChangesReportAddedModifiedDeletedBetweenSnapshots() throws {
        let (root, project) = try makeProject()
        let collectionID = UUID()
        let environmentID = UUID()
        let clock = TestClock()
        let store = makeStore(root: root, clock: clock)
        try writeCollection(project, id: collectionID, name: "A")
        try project.save(environment: APIEnvironment(id: environmentID, name: "Env", variables: [KeyValueItem(key: "k", value: "v")]))
        let s1 = try XCTUnwrap(store.capture(action: "s1"))

        clock.advance(5)
        try writeCollection(project, id: collectionID, name: "A2") // modified
        try project.delete(environmentID: environmentID) // deleted
        let newCollectionID = UUID()
        try writeCollection(project, id: newCollectionID, name: "New") // added
        let s2 = try XCTUnwrap(store.capture(action: "s2"))

        let changes = store.changes(for: s2.id)
        let byPath = Dictionary(uniqueKeysWithValues: changes.map { ($0.path, $0.kind) })
        XCTAssertEqual(byPath["collections/\(collectionID.uuidString).json"], .modified)
        XCTAssertEqual(byPath["collections/\(newCollectionID.uuidString).json"], .added)
        XCTAssertEqual(byPath["environments/\(environmentID.uuidString).json"], .deleted)
        XCTAssertNil(byPath["project.json"], "未变的文件不出现在变化列表")
        XCTAssertEqual(changes.map(\.path), changes.map(\.path).sorted())

        // 最老的一条：全部算新增
        let oldestChanges = store.changes(for: s1.id)
        XCTAssertTrue(oldestChanges.allSatisfy { $0.kind == .added })
        XCTAssertEqual(Set(oldestChanges.map(\.path)), Set(s1.files.map(\.path)))
    }

    func testStatisticsCountsSnapshotsBlobsBytesAndLatestDate() throws {
        let (root, project) = try makeProject()
        let collectionID = UUID()
        let clock = TestClock()
        let store = makeStore(root: root, clock: clock)
        try writeCollection(project, id: collectionID, name: "A")
        XCTAssertNotNil(store.capture(action: "s1"))
        clock.advance(30)
        try writeCollection(project, id: collectionID, name: "B")
        let s2 = try XCTUnwrap(store.capture(action: "s2"))

        let stats = store.statistics()
        XCTAssertEqual(stats.snapshotCount, 2)
        XCTAssertGreaterThan(stats.blobCount, 0)
        XCTAssertGreaterThan(stats.totalBlobBytes, 0)
        XCTAssertGreaterThan(stats.totalSnapshotBytes, 0)
        XCTAssertEqual(stats.totalBytes, stats.totalBlobBytes + stats.totalSnapshotBytes)
        XCTAssertEqual(stats.latestSnapshotAt, s2.displayDate)
    }

    // MARK: - diff

    func testFileDiffAddedDeletedEmptyAndChinese() throws {
        let (root, project) = try makeProject()
        let clock = TestClock()
        let store = makeStore(root: root, clock: clock)
        let collectionID = UUID()
        let path = "collections/\(collectionID.uuidString).json"
        // 先写一个空文件（空文件可跟踪）
        try Data().write(to: root.appendingPathComponent(path))
        let empty = try XCTUnwrap(store.capture(action: "empty"))
        let emptyDiff = try store.fileDiff(snapshotID: empty.id, path: path, against: .previousSnapshot)
        XCTAssertEqual(emptyDiff.kind, .added)
        XCTAssertTrue(emptyDiff.lines.isEmpty)
        XCTAssertEqual(emptyDiff.addedLineCount, 0)

        clock.advance(2)
        let chinese = """
        {
          "名称": "登录请求",
          "方法": "GET"
        }
        """
        try writeText(chinese + "\n", to: root.appendingPathComponent(path))
        let added = try XCTUnwrap(store.capture(action: "second"))
        let addedDiff = try store.fileDiff(snapshotID: added.id, path: path, against: .previousSnapshot)
        XCTAssertEqual(addedDiff.kind, .modified)
        XCTAssertEqual(addedDiff.removedLineCount, 0)
        XCTAssertEqual(addedDiff.addedLineCount, 4)
        XCTAssertTrue(addedDiff.lines.allSatisfy { $0.kind == .addition })
        XCTAssertTrue(addedDiff.lines.contains { $0.text.contains("登录请求") })

        // 改一行：产生 1 删 1 增 + 上下文
        clock.advance(2)
        let changed = chinese.replacingOccurrences(of: "GET", with: "POST") + "\n"
        try writeText(changed, to: root.appendingPathComponent(path))
        let modified = try XCTUnwrap(store.capture(action: "third"))
        let diff = try store.fileDiff(snapshotID: modified.id, path: moderatePath(path), against: .previousSnapshot)
        XCTAssertEqual(diff.kind, .modified)
        XCTAssertEqual(diff.addedLineCount, 1)
        XCTAssertEqual(diff.removedLineCount, 1)
        let deletions = diff.lines.filter { $0.kind == .deletion }
        let additions = diff.lines.filter { $0.kind == .addition }
        XCTAssertEqual(deletions.map(\.text), ["  \"方法\": \"GET\""])
        XCTAssertEqual(deletions.first?.newLineNumber, nil)
        XCTAssertEqual(additions.map(\.text), ["  \"方法\": \"POST\""])
        XCTAssertEqual(additions.first?.oldLineNumber, nil)
        XCTAssertEqual(diff.lines.filter { $0.kind == .context }.count, 3)

        // 删除文件：kind = deleted，整份内容都是删除行
        try FileManager.default.removeItem(at: root.appendingPathComponent(path))
        let deleted = try XCTUnwrap(store.capture(action: "fourth"))
        let deletedDiff = try store.fileDiff(snapshotID: deleted.id, path: path, against: .previousSnapshot)
        XCTAssertEqual(deletedDiff.kind, .deleted)
        XCTAssertEqual(deletedDiff.removedLineCount, 4)
        XCTAssertEqual(deletedDiff.addedLineCount, 0)
    }

    private func moderatePath(_ path: String) -> String { path }

    func testFileDiffAgainstCurrentProjectState() throws {
        let (root, project) = try makeProject()
        let collectionID = UUID()
        let clock = TestClock()
        let store = makeStore(root: root, clock: clock)
        try writeCollection(project, id: collectionID, name: "A")
        let snapshot = try XCTUnwrap(store.capture(action: "s1"))
        let path = "collections/\(collectionID.uuidString).json"

        // 与当前一致：kind == nil，全是上下文
        let same = try store.fileDiff(snapshotID: snapshot.id, path: path, against: .current)
        XCTAssertNil(same.kind)
        XCTAssertEqual(same.addedLineCount, 0)
        XCTAssertEqual(same.removedLineCount, 0)

        // 当前改了：modified
        try writeCollection(project, id: collectionID, name: "B")
        let changed = try store.fileDiff(snapshotID: snapshot.id, path: path, against: .current)
        XCTAssertEqual(changed.kind, .modified)
        XCTAssertGreaterThan(changed.addedLineCount, 0)
        XCTAssertGreaterThan(changed.removedLineCount, 0)

        // 当前删了：deleted
        try FileManager.default.removeItem(at: root.appendingPathComponent(path))
        let removed = try store.fileDiff(snapshotID: snapshot.id, path: path, against: .current)
        XCTAssertEqual(removed.kind, .deleted)

        // 当前新建了快照里没有的文件：added
        let otherID = UUID()
        try writeCollection(project, id: otherID, name: "New")
        let otherPath = "collections/\(otherID.uuidString).json"
        let added = try store.fileDiff(snapshotID: snapshot.id, path: otherPath, against: .current)
        XCTAssertEqual(added.kind, .added)
    }

    func testFileDiffTruncatesLongOutput() throws {
        let many = (0..<60).map { "line \($0)" }.joined(separator: "\n") + "\n"
        let result = VersionLineDiff.diff(oldText: "", newText: many, maxLines: 10)
        XCTAssertTrue(result.truncated)
        XCTAssertEqual(result.lines.count, 10)
        XCTAssertEqual(result.addedLineCount, 60)
        XCTAssertEqual(result.lines.first?.newLineNumber, 1)
    }

    func testLineDiffLargeInputFallsBackWithoutBlowingUp() {
        let old = (0..<1500).map { "old \($0)" }.joined(separator: "\n")
        let new = (0..<1500).map { "new \($0)" }.joined(separator: "\n")
        let result = VersionLineDiff.diff(oldText: old, newText: new)
        XCTAssertEqual(result.removedLineCount, 1500)
        XCTAssertEqual(result.addedLineCount, 1500)
        XCTAssertEqual(result.lines.count, 3000)
    }

    // MARK: - 恢复

    func testRestoreSingleFileRevertsOnlyThatFileAndCapturesPreRestore() throws {
        let (root, project) = try makeProject()
        let collectionA = UUID()
        let collectionB = UUID()
        let clock = TestClock()
        let store = makeStore(root: root, clock: clock)
        try writeCollection(project, id: collectionA, name: "A1")
        try writeCollection(project, id: collectionB, name: "B1")
        let snapshot = try XCTUnwrap(store.capture(action: "s1"))

        clock.advance(10)
        try writeCollection(project, id: collectionA, name: "A2")
        try writeCollection(project, id: collectionB, name: "B2")

        let pathA = "collections/\(collectionA.uuidString).json"
        let pathB = "collections/\(collectionB.uuidString).json"
        let report = try store.restore(snapshotID: snapshot.id, paths: [pathA])
        XCTAssertEqual(report.restoredFiles, [pathA])
        XCTAssertTrue(report.removedFiles.isEmpty)
        let pre = try XCTUnwrap(report.preRestoreSnapshotID)
        XCTAssertEqual(store.snapshot(id: pre)?.action, "恢复前")

        // 重新读盘：A 回到 A1，B 保持 B2
        var reloaded = ProjectStore(rootURL: root)
        let collections = reloaded.listCollections()
        XCTAssertEqual(collections.first(where: { $0.id == collectionA })?.name, "A1")
        XCTAssertEqual(collections.first(where: { $0.id == collectionB })?.name, "B2")

        // 恢复前的快照记录的是恢复前状态（A2 / B2）
        let preSnapshot = try XCTUnwrap(store.snapshot(id: pre))
        let preChanges = store.changes(for: pre)
        let modifiedPaths = Set(preChanges.filter { $0.kind == .modified }.map(\.path))
        XCTAssertEqual(modifiedPaths, [pathA, pathB])
        XCTAssertTrue(preSnapshot.files.contains { $0.path == pathA })
    }

    func testRestoreWholeProjectRemovesFilesAddedAfterSnapshot() throws {
        let (root, project) = try makeProject()
        let collectionA = UUID()
        let clock = TestClock()
        let store = makeStore(root: root, clock: clock)
        try writeCollection(project, id: collectionA, name: "A1")
        let snapshot = try XCTUnwrap(store.capture(action: "s1"))

        clock.advance(10)
        try writeCollection(project, id: collectionA, name: "A2")
        let extraCollection = UUID()
        try writeCollection(project, id: extraCollection, name: "Extra")
        let extraEnvironment = UUID()
        try project.save(environment: APIEnvironment(id: extraEnvironment, name: "ExtraEnv", variables: []))

        let report = try store.restore(snapshotID: snapshot.id)
        XCTAssertEqual(report.restoredFiles, snapshot.files.map(\.path).sorted())
        let removedExpected = [
            "collections/\(extraCollection.uuidString).json",
            "environments/\(extraEnvironment.uuidString).json"
        ].sorted()
        XCTAssertEqual(report.removedFiles, removedExpected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("collections/\(extraCollection.uuidString).json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("environments/\(extraEnvironment.uuidString).json").path))

        var reloaded = ProjectStore(rootURL: root)
        let collections = reloaded.listCollections()
        XCTAssertEqual(collections.map(\.name), ["A1"])

        // 非白名单文件不受影响
        try writeText("keep", to: root.appendingPathComponent("README.md"))
        _ = try store.restore(snapshotID: snapshot.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("README.md").path))
    }

    func testRestoreWithUnchangedProjectDoesNotDuplicatePreRestoreSnapshot() throws {
        let (root, project) = try makeProject()
        try writeCollection(project, id: UUID(), name: "A")
        let clock = TestClock()
        let store = makeStore(root: root, clock: clock)
        let snapshot = try XCTUnwrap(store.capture(action: "s1"))
        let report = try store.restore(snapshotID: snapshot.id)
        XCTAssertNil(report.preRestoreSnapshotID, "当前状态与最近快照一致 → 不重复抓「恢复前」")
        XCTAssertEqual(store.listSnapshots().count, 1)
    }

    func testRestoreMissingBlobThrowsWithoutTouchingProject() throws {
        let (root, project) = try makeProject()
        let collectionID = UUID()
        let clock = TestClock()
        let store = makeStore(root: root, clock: clock)
        try writeCollection(project, id: collectionID, name: "A1")
        let snapshot = try XCTUnwrap(store.capture(action: "s1"))
        clock.advance(10)
        try writeCollection(project, id: collectionID, name: "A2")

        let path = "collections/\(collectionID.uuidString).json"
        let entry = try XCTUnwrap(snapshot.files.first(where: { $0.path == path }))
        try FileManager.default.removeItem(at: root.appendingPathComponent(".trequest/versions/blobs/\(entry.sha256)"))

        XCTAssertThrowsError(try store.restore(snapshotID: snapshot.id)) { error in
            guard case VersionHistoryError.missingBlob(let missingPath, let sha) = error else {
                return XCTFail("期望 missingBlob，实际：\(error)")
            }
            XCTAssertEqual(missingPath, path)
            XCTAssertEqual(sha, entry.sha256)
        }
        // 项目文件没被动，也没有多抓一条恢复前快照
        var reloaded = ProjectStore(rootURL: root)
        XCTAssertEqual(reloaded.listCollections().first?.name, "A2")
        XCTAssertEqual(store.listSnapshots().count, 1)
    }

    func testRestoreCorruptedBlobThrowsAndBlobDataDetectsMismatch() throws {
        let (root, project) = try makeProject()
        let collectionID = UUID()
        let store = makeStore(root: root)
        try writeCollection(project, id: collectionID, name: "A1")
        let snapshot = try XCTUnwrap(store.capture(action: "s1"))
        let path = "collections/\(collectionID.uuidString).json"
        let entry = try XCTUnwrap(snapshot.files.first(where: { $0.path == path }))
        let blobURL = root.appendingPathComponent(".trequest/versions/blobs/\(entry.sha256)")
        let original = try Data(contentsOf: blobURL)
        var tampered = original
        tampered[0] = tampered[0] ^ 0xFF
        try tampered.write(to: blobURL)

        XCTAssertThrowsError(try store.blobData(sha256: entry.sha256)) { error in
            guard case VersionHistoryError.blobCorrupted = error else { return XCTFail("期望 blobCorrupted，实际：\(error)") }
        }
        XCTAssertThrowsError(try store.fileContent(snapshotID: snapshot.id, path: path)) { error in
            guard case VersionHistoryError.blobCorrupted(let p, _) = error else { return XCTFail("期望 blobCorrupted，实际：\(error)") }
            XCTAssertEqual(p, path)
        }
        XCTAssertThrowsError(try store.restore(snapshotID: snapshot.id, paths: [path])) { error in
            guard case VersionHistoryError.blobCorrupted = error else { return XCTFail("期望 blobCorrupted，实际：\(error)") }
        }
    }

    func testRestoreRejectsMaliciousManifestPathAndUnknownSnapshot() throws {
        let (root, project) = try makeProject()
        let store = makeStore(root: root)
        // 手工造一条带 `../` 路径的快照清单
        let payload = Data("evil".utf8)
        let sha = VersionHistoryStore.sha256Hex(payload)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".trequest/versions/blobs"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".trequest/versions/snapshots"), withIntermediateDirectories: true)
        try payload.write(to: root.appendingPathComponent(".trequest/versions/blobs/\(sha)"))
        let evil = VersionSnapshot(
            id: "1800000000500-evil0001",
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            action: "恶意",
            files: [VersionFileEntry(path: "../evil.json", sha256: sha, byteCount: payload.count)]
        )
        try JSONCoding.encode(evil).write(to: root.appendingPathComponent(".trequest/versions/snapshots/\(evil.id).json"))

        XCTAssertThrowsError(try store.restore(snapshotID: evil.id)) { error in
            guard case VersionHistoryError.invalidPath(let path) = error else { return XCTFail("期望 invalidPath，实际：\(error)") }
            XCTAssertEqual(path, "../evil.json")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.deletingLastPathComponent().appendingPathComponent("evil.json").path))
        XCTAssertThrowsError(try store.fileContent(snapshotID: evil.id, path: "../evil.json")) { error in
            guard case VersionHistoryError.invalidPath = error else { return XCTFail("期望 invalidPath，实际：\(error)") }
        }
        XCTAssertThrowsError(try store.restore(snapshotID: "no-such-snapshot")) { error in
            guard case VersionHistoryError.snapshotNotFound = error else { return XCTFail("期望 snapshotNotFound，实际：\(error)") }
        }
        XCTAssertThrowsError(try store.restore(snapshotID: evil.id, paths: ["collections/\(UUID().uuidString).json"])) { error in
            guard case VersionHistoryError.pathNotInSnapshot = error else { return XCTFail("期望 pathNotInSnapshot，实际：\(error)") }
        }
        XCTAssertThrowsError(try store.restore(snapshotID: evil.id, paths: ["../outside.json"])) { error in
            guard case VersionHistoryError.invalidPath = error else { return XCTFail("期望 invalidPath，实际：\(error)") }
        }
        XCTAssertNil(store.snapshot(id: "../evil"))
        XCTAssertThrowsError(try store.fileDiff(snapshotID: evil.id, path: "collections/\(UUID().uuidString).json", against: .previousSnapshot))
    }

    func testFileContentReturnsTextAndRejectsMissingPath() throws {
        let (root, project) = try makeProject()
        let collectionID = UUID()
        let store = makeStore(root: root)
        try writeCollection(project, id: collectionID, name: "回读测试")
        let snapshot = try XCTUnwrap(store.capture(action: "s1"))
        let path = "collections/\(collectionID.uuidString).json"
        let content = try store.fileContent(snapshotID: snapshot.id, path: path)
        XCTAssertTrue(content.contains("回读测试"))
        XCTAssertEqual(content, try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8))
        XCTAssertThrowsError(try store.fileContent(snapshotID: snapshot.id, path: "collections/\(UUID().uuidString).json")) { error in
            guard case VersionHistoryError.pathNotInSnapshot = error else { return XCTFail("期望 pathNotInSnapshot，实际：\(error)") }
        }
    }

    func testTrackedPathWhitelist() {
        XCTAssertTrue(VersionTrackedPaths.isTracked("project.json"))
        XCTAssertTrue(VersionTrackedPaths.isTracked("credentials/refs.json"))
        XCTAssertTrue(VersionTrackedPaths.isTracked("collections/\(UUID().uuidString).json"))
        XCTAssertTrue(VersionTrackedPaths.isTracked("environments/a.json"))
        XCTAssertTrue(VersionTrackedPaths.isTracked("suites/a.json"))
        XCTAssertFalse(VersionTrackedPaths.isTracked(".trequest/state.json"))
        XCTAssertFalse(VersionTrackedPaths.isTracked("README.md"))
        XCTAssertFalse(VersionTrackedPaths.isTracked("collections/../project.json"))
        XCTAssertFalse(VersionTrackedPaths.isTracked("/etc/passwd"))
        XCTAssertFalse(VersionTrackedPaths.isTracked("collections/.hidden.json"))
        XCTAssertFalse(VersionTrackedPaths.isTracked("collections/sub/a.json"))
        XCTAssertFalse(VersionTrackedPaths.isTracked("collections/a.json.bak"))
        XCTAssertFalse(VersionTrackedPaths.isTracked("credentials/secret.json"))
    }
}
