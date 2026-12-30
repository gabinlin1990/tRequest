import XCTest
@testable import TRequestCore

/// 安全审计 M2（`.trequest` 目录 0700 / 文件 0600）与 L3（响应体 / 请求体临时文件 0700 / 0600）。
final class FilePermissionsTests: XCTestCase {

    private func makeTemporaryDirectory(_ label: String = "perms") -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-tests-\(label)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func mode(_ url: URL) -> Int? {
        SecureFilePermissions.permissions(of: url)
    }

    // MARK: - ProjectStore

    func testCreateProjectHardensLocalDirectory() throws {
        let root = makeTemporaryDirectory("create").appendingPathComponent("proj", isDirectory: true)
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)

        XCTAssertEqual(mode(store.localDirectoryURL), 0o700)
        XCTAssertEqual(mode(store.cacheDirectoryURL), 0o700)
        XCTAssertEqual(mode(store.historyDirectoryURL), 0o700)
    }

    func testLocalStateFileIs0600() throws {
        let root = makeTemporaryDirectory("state")
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        try store.saveLocalState(ProjectLocalState(selectedEnvironmentID: UUID()))

        XCTAssertEqual(mode(store.localStateFileURL), 0o600)
        XCTAssertEqual(mode(store.localDirectoryURL), 0o700)
    }

    func testGitTrackedFilesKeepDefaultPermissions() throws {
        let root = makeTemporaryDirectory("tracked")
        _ = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        // 可进 Git 的文件（project.json / refs.json）不强制 0600（保持 umask 默认，方便共享）
        let attributes = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("project.json").path)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertNotEqual(permissions & 0o077, 0, "project.json 不应被改成 0600（它要进 Git）")
    }

    func testLoadProjectFixesLegacyLocalPermissions() throws {
        let root = makeTemporaryDirectory("legacy")
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        try store.saveLocalState(ProjectLocalState())
        // 模拟旧版本按 umask 022 建出来的权限
        for dir in [store.localDirectoryURL, store.cacheDirectoryURL, store.historyDirectoryURL] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.localStateFileURL.path)
        try Data("{}".utf8).write(to: store.historyDirectoryURL.appendingPathComponent("old.tmp"))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.historyDirectoryURL.appendingPathComponent("old.tmp").path)

        let reopened = try ProjectStore.loadProject(at: root)

        XCTAssertEqual(mode(reopened.localDirectoryURL), 0o700)
        XCTAssertEqual(mode(reopened.cacheDirectoryURL), 0o700)
        XCTAssertEqual(mode(reopened.historyDirectoryURL), 0o700)
        XCTAssertEqual(mode(reopened.localStateFileURL), 0o600)
        XCTAssertEqual(mode(reopened.historyDirectoryURL.appendingPathComponent("old.tmp")), 0o600)
    }

    func testHardenTreeSkipsSymlinks() throws {
        let root = makeTemporaryDirectory("symlink")
        let outside = root.appendingPathComponent("outside.txt")
        try Data("x".utf8).write(to: outside)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: outside.path)
        let tree = root.appendingPathComponent("tree", isDirectory: true)
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        let link = tree.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        SecureFilePermissions.hardenTree(tree)

        XCTAssertEqual(mode(tree), 0o700)
        XCTAssertEqual(mode(outside), 0o644, "符号链接的目标不能被改权限")
    }

    // MARK: - 响应体缓存

    func testResponseBodyCacheDirectoryAndFilePermissions() throws {
        let dir = makeTemporaryDirectory("resp-cache").appendingPathComponent("cache", isDirectory: true)
        ResponseBody.prepareCacheDirectory(dir)
        XCTAssertEqual(mode(dir), 0o700)

        let body = try ResponseBody(data: Data("hello".utf8), directory: dir)
        XCTAssertEqual(mode(body.fileURL), 0o600, "响应体临时文件必须 0600")
        XCTAssertEqual(mode(dir), 0o700)
    }

    func testHTTPClientWritesResponseBodyWith0600() async throws {
        MockURLProtocol.reset(stub: .init(statusCode: 200, headers: ["Content-Type": "text/plain"], body: Data("ok".utf8)))
        let dir = makeTemporaryDirectory("http-resp").appendingPathComponent("cache", isDirectory: true)
        let client = HTTPClient(configuration: MockURLProtocol.makeConfiguration(), storageDirectory: dir)
        let response = try await client.send(APIRequest(method: .get, url: "https://api.test/x"), timeout: 10)

        XCTAssertEqual(mode(response.body.fileURL), 0o600)
        XCTAssertEqual(mode(dir), 0o700)
    }

    // MARK: - 请求体落盘文件

    func testStreamedMultipartRequestBodyFileIs0600() throws {
        let dir = makeTemporaryDirectory("req-multipart").appendingPathComponent("cache", isDirectory: true)
        let source = makeTemporaryDirectory("req-multipart-src").appendingPathComponent("a.bin")
        try Data(repeating: 0x41, count: 200_000).write(to: source)

        let output = try XCTUnwrap(BodyEncoder.encodeForUpload(
            .multipart([.text(name: "n", value: "v"), .file(name: "f", path: source.path, contentType: nil)]),
            resolver: VariableResolver(),
            directory: dir
        ))
        guard case .file(let file) = output.storage else {
            return XCTFail("含文件的 multipart 应落盘")
        }
        XCTAssertEqual(mode(file.fileURL), 0o600)
        XCTAssertEqual(mode(dir), 0o700)
    }

    func testSpilledRawRequestBodyFileIs0600() throws {
        let dir = makeTemporaryDirectory("req-spill").appendingPathComponent("cache", isDirectory: true)
        let output = try XCTUnwrap(BodyEncoder.encodeForUpload(
            .raw(text: String(repeating: "a", count: BodyEncoder.streamingThreshold + 10), contentType: "text/plain"),
            resolver: VariableResolver(),
            directory: dir
        ))
        guard case .file(let file) = output.storage else {
            return XCTFail("超过阈值的 raw 请求体应落盘")
        }
        XCTAssertEqual(mode(file.fileURL), 0o600)
        XCTAssertEqual(mode(dir), 0o700)
    }
}
