import Foundation

/// 项目存储层错误。
public enum ProjectStoreError: Error, LocalizedError, CustomStringConvertible {
    case notADirectory(URL)
    case projectAlreadyExists(URL)
    case projectNotFound(URL)
    case readFailed(URL, String)
    case writeFailed(URL, String)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .notADirectory(let url):
            return "不是目录：\(url.path)"
        case .projectAlreadyExists(let url):
            return "该目录已有项目：\(url.path)"
        case .projectNotFound(let url):
            return "没有找到 project.json：\(url.path)"
        case .readFailed(let url, let detail):
            return "读取失败：\(url.path)（\(detail)）"
        case .writeFailed(let url, let detail):
            return "写入失败：\(url.path)（\(detail)）"
        }
    }
}

/// 项目目录（一个 git 仓库）的读写入口。
///
/// 目录结构见 `docs/ARCHITECTURE.md` 第 1 节；自动生成内容见 `ProjectTemplates`。
/// 所有写盘都是**原子写入**（临时文件 + 替换），JSON 格式化 + 键排序，方便 Git diff。
public struct ProjectStore {
    /// 项目根目录。
    public let rootURL: URL
    /// 加载/保存过程中积累的告警（未知 schemaVersion、坏文件跳过等）。不写盘。
    public internal(set) var warnings: [String]

    public init(rootURL: URL, warnings: [String] = []) {
        self.rootURL = rootURL
        self.warnings = warnings
    }

    // MARK: - 路径

    public var projectFileURL: URL { rootURL.appendingPathComponent(ProjectTemplates.projectFileName) }
    public var gitignoreFileURL: URL { rootURL.appendingPathComponent(".gitignore") }
    public var collectionsDirectoryURL: URL { rootURL.appendingPathComponent(ProjectTemplates.Directory.collections, isDirectory: true) }
    public var environmentsDirectoryURL: URL { rootURL.appendingPathComponent(ProjectTemplates.Directory.environments, isDirectory: true) }
    public var credentialsDirectoryURL: URL { rootURL.appendingPathComponent(ProjectTemplates.Directory.credentials, isDirectory: true) }
    public var suitesDirectoryURL: URL { rootURL.appendingPathComponent(ProjectTemplates.Directory.suites, isDirectory: true) }
    public var localDirectoryURL: URL { rootURL.appendingPathComponent(ProjectTemplates.Directory.local, isDirectory: true) }
    public var cacheDirectoryURL: URL { localDirectoryURL.appendingPathComponent(ProjectTemplates.Directory.cache, isDirectory: true) }
    public var historyDirectoryURL: URL { localDirectoryURL.appendingPathComponent(ProjectTemplates.Directory.history, isDirectory: true) }
    /// 大二进制请求体文件目录（`.trequest/files/`，`<sha256>.bin`；见 `BinaryBodyStorage`）。
    public var binaryFilesDirectoryURL: URL { localDirectoryURL.appendingPathComponent(ProjectTemplates.Directory.files, isDirectory: true) }
    public var credentialRefsFileURL: URL { credentialsDirectoryURL.appendingPathComponent(ProjectTemplates.credentialRefsFileName) }
    /// 本地状态文件（`.trequest/state.json`，已被 `.gitignore` 排除）。
    public var localStateFileURL: URL { localDirectoryURL.appendingPathComponent(ProjectTemplates.localStateFileName) }
    /// 本机 secret 变量文件（`.trequest/secrets.json`，已被 `.gitignore` 排除；目录 0700 / 文件 0600）。
    public var secretsFileURL: URL { localDirectoryURL.appendingPathComponent(ProjectSecretStore.fileName) }
    /// 项目级 Cookie Jar（`.trequest/cookies.json`，已被 `.gitignore` 排除；目录 0700 / 文件 0600）。
    public var cookieJarFileURL: URL { localDirectoryURL.appendingPathComponent(ProjectTemplates.cookieJarFileName) }
    /// `.trequest/secrets.json` 的读写入口（`ProjectSecrets` 结构见 `ProjectSecrets.swift`）。
    public var secretStore: ProjectSecretStore { ProjectSecretStore(fileURL: secretsFileURL) }

    public func collectionFileURL(id: UUID) -> URL {
        collectionsDirectoryURL.appendingPathComponent("\(id.uuidString).json")
    }

    public func environmentFileURL(id: UUID) -> URL {
        environmentsDirectoryURL.appendingPathComponent("\(id.uuidString).json")
    }

    // MARK: - 创建

    /// 新建项目目录结构。
    ///
    /// - Parameters:
    ///   - url: 项目根目录（不存在会自动创建）。
    ///   - name: 项目名，默认用目录名。
    ///   - initGit: 目录不是 git 仓库时是否执行 `/usr/bin/git init`。失败只记告警，不抛错。
    @discardableResult
    public static func createProject(at url: URL, name: String? = nil, initGit: Bool = true) throws -> ProjectStore {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw ProjectStoreError.notADirectory(url)
            }
        } else {
            do {
                try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            } catch {
                throw ProjectStoreError.writeFailed(url, error.localizedDescription)
            }
        }

        let projectFile = url.appendingPathComponent(ProjectTemplates.projectFileName)
        if fileManager.fileExists(atPath: projectFile.path) {
            throw ProjectStoreError.projectAlreadyExists(url)
        }

        var store = ProjectStore(rootURL: url)
        try store.prepareDirectories()

        let meta = ProjectMeta(
            schemaVersion: ProjectTemplates.currentSchemaVersion,
            id: UUID(),
            name: (name?.isEmpty == false ? name! : url.lastPathComponent)
        )
        try store.writeJSON(meta, to: projectFile)
        try store.writeJSON(CredentialRefsFile(schemaVersion: ProjectTemplates.currentSchemaVersion, refs: []), to: store.credentialRefsFileURL)
        try store.ensureGitignore()

        if initGit {
            try store.initGitIfNeeded()
        }
        return store
    }

    /// 创建/补齐目录结构（幂等）。
    ///
    /// `.trequest/` 及其子目录（cache / history）建出来就是 **0700**（安全审计 M2 / L3：里面是历史、
    /// 响应缓存、本地状态，只给当前用户读）；同时把已存在 `.trequest` 树里的旧权限收紧（旧版本按 umask 是 0755/0644）。
    public func prepareDirectories() throws {
        let fileManager = FileManager.default
        for relative in ProjectTemplates.requiredDirectories {
            let dir = rootURL.appendingPathComponent(relative, isDirectory: true)
            do {
                try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                throw ProjectStoreError.writeFailed(dir, error.localizedDescription)
            }
        }
        SecureFilePermissions.hardenDirectory(localDirectoryURL, createIfNeeded: true)
        SecureFilePermissions.hardenTree(localDirectoryURL)
    }

    /// 把已有项目 `.trequest/` 下的目录 / 文件权限收紧到 0700 / 0600（第一次打开项目时调，幂等）。
    public func hardenLocalDirectoryPermissions() {
        guard FileManager.default.fileExists(atPath: localDirectoryURL.path) else { return }
        SecureFilePermissions.hardenTree(localDirectoryURL)
    }

    /// 目录不是 git 仓库时执行 `git init`（失败只记告警）。
    ///
    /// 如果**祖先目录**已经是 git 仓库（向上找到 `.git` 目录或文件，兼容子模块 / worktree），
    /// 就不再 `git init`——否则会在已有仓库里套出一个嵌套仓库。这种情况在 `warnings` 里记一条说明。
    public mutating func initGitIfNeeded() throws {
        let gitEntry = rootURL.appendingPathComponent(".git")
        if FileManager.default.fileExists(atPath: gitEntry.path) { return }
        if let enclosing = ProjectStore.enclosingGitRepository(for: rootURL) {
            warnings.append("目录位于已有 Git 仓库（\(enclosing.path)）内，跳过 git init，避免嵌套仓库")
            return
        }
        if let warning = ProjectStore.runGit(arguments: ["-C", rootURL.path, "init", "--quiet"]) {
            warnings.append("git init 未完成：\(warning)")
        }
    }

    /// 从 `url` 的父目录开始向上找包含 `.git`（目录或文件）的祖先；找不到返回 nil。
    ///
    /// 不检查 `url` 自己（自己目录有没有 `.git` 由调用方判断）；符号链接先解析成真实路径再向上走。
    static func enclosingGitRepository(for url: URL) -> URL? {
        var current = url.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent()
        let fileManager = FileManager.default
        while true {
            if fileManager.fileExists(atPath: current.appendingPathComponent(".git").path) {
                return current
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path || current.path == "/" { return nil }
            current = parent
        }
    }

    // MARK: - 加载

    /// 打开已有项目（校验 `project.json` 存在且可解析）。
    /// 解析过程中的告警记在返回值的 `warnings` 里。
    public static func loadProject(at url: URL) throws -> ProjectStore {
        var store = ProjectStore(rootURL: url)
        _ = try store.loadMeta()
        // 第一次 load 时修正已有 `.trequest/` 的旧权限（0700 / 0600）；目录不存在时什么都不做。
        store.hardenLocalDirectoryPermissions()
        return store
    }

    /// 读取 `project.json`。未知 schemaVersion 时记告警但仍然返回。
    public mutating func loadMeta() throws -> ProjectMeta {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: projectFileURL.path) else {
            throw ProjectStoreError.projectNotFound(rootURL)
        }
        let meta: ProjectMeta
        do {
            let data = try Data(contentsOf: projectFileURL)
            meta = try JSONCoding.decode(ProjectMeta.self, from: data)
        } catch {
            throw ProjectStoreError.readFailed(projectFileURL, error.localizedDescription)
        }
        if meta.schemaVersion != ProjectTemplates.currentSchemaVersion {
            warnings.append("project.json 的 schemaVersion 为 \(meta.schemaVersion)，当前支持 \(ProjectTemplates.currentSchemaVersion)，按兼容模式加载")
        }
        return meta
    }

    /// 判断项目在磁盘上是否存在。
    public var existsOnDisk: Bool {
        FileManager.default.fileExists(atPath: projectFileURL.path)
    }

    // MARK: - 集合

    /// 列出全部集合（按名称排序）。坏文件跳过并记告警，不抛错。
    ///
    /// 集合树里 secret 变量（`KeyValueItem.isSecret`）的真值从本机 `.trequest/secrets.json` 按条目 id 合并回来。
    public mutating func listCollections() -> [CollectionGroup] {
        var results: [CollectionGroup] = []
        var localWarnings: [String] = []
        let secrets = secretStore.load()
        for url in jsonFiles(in: collectionsDirectoryURL) {
            do {
                let data = try Data(contentsOf: url)
                let decoded = try JSONCoding.decode(CollectionGroup.self, from: data)
                if decoded.schemaVersion != ProjectTemplates.currentSchemaVersion {
                    localWarnings.append("\(url.lastPathComponent) 的 schemaVersion 为 \(decoded.schemaVersion)，按兼容模式加载")
                }
                let collection = decoded.fillingSecrets(secrets.scopeValues(decoded.id))
                // 大二进制请求体文件引用（`binaryFile`）：校验 sha256 后读回成 `.binary(base64:)`；
                // 文件缺失 / 校验失败记告警并保留引用（不崩；发送时 BodyEncoder 报明确错误）。
                results.append(BinaryBodyStorage.hydrating(collection, localDirectory: localDirectoryURL, warnings: &localWarnings))
            } catch {
                localWarnings.append("跳过无法解析的集合文件 \(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        if !localWarnings.isEmpty {
            warnings.append(contentsOf: localWarnings)
        }
        return results.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 保存一个集合到 `collections/<id>.json`（原子写入）。
    ///
    /// secret 变量（`KeyValueItem.isSecret`）的值**不写进集合文件**：条目 value 写空串，
    /// 真值写进本机 `.trequest/secrets.json`（0600，不进 Git），作用域 = 集合 id。
    ///
    /// 大二进制请求体（≥ 16 KB，见 `BinaryBodyStorage`）外置到 `.trequest/files/<sha256>.bin`，
    /// 集合 JSON 只写文件引用（`binaryFile` / `byteCount` / `sha256`），不再内嵌 base64。
    public func save(collection: CollectionGroup) throws {
        let (sanitized, secrets) = collection.strippingSecrets()
        let externalized = try BinaryBodyStorage.externalizing(sanitized, localDirectory: localDirectoryURL)
        try replaceSecrets(scope: collection.id, with: secrets)
        try writeJSON(externalized, to: collectionFileURL(id: collection.id))
    }

    /// 清理 `.trequest/files/` 里没被任何集合引用的孤儿二进制文件（返回被删的文件名，排序）。
    ///
    /// 删除请求 / 把二进制 body 改小 / 删集合都不会立即删文件（去重文件可能被别的集合共享）；
    /// 需要回收磁盘时调这个：扫描所有 `collections/*.json` 里的 `binaryFile` 引用，删掉没人引用的 `*.bin`。
    /// 任何一个集合文件读不了 / 解析失败就放弃清理（返回空），宁可不删也不误删。
    @discardableResult
    public func cleanupOrphanBinaryFiles() -> [String] {
        BinaryBodyStorage.cleanupOrphanFiles(
            localDirectory: localDirectoryURL,
            collectionFiles: jsonFiles(in: collectionsDirectoryURL)
        )
    }

    /// 删除一个集合文件（连同 `.trequest/secrets.json` 里该集合作用域）。
    public func delete(collectionID: UUID) throws {
        let url = collectionFileURL(id: collectionID)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw ProjectStoreError.writeFailed(url, error.localizedDescription)
        }
        removeSecrets(scope: collectionID)
    }

    // MARK: - 环境

    /// 列出全部环境（按名称排序）。坏文件跳过并记告警，不抛错。
    ///
    /// secret 变量（`KeyValueItem.isSecret`）的真值从本机 `.trequest/secrets.json` 按条目 id 合并回来。
    public mutating func listEnvironments() -> [APIEnvironment] {
        var results: [APIEnvironment] = []
        var localWarnings: [String] = []
        let secrets = secretStore.load()
        for url in jsonFiles(in: environmentsDirectoryURL) {
            do {
                let data = try Data(contentsOf: url)
                let decoded = try JSONCoding.decode(APIEnvironment.self, from: data)
                if decoded.schemaVersion != ProjectTemplates.currentSchemaVersion {
                    localWarnings.append("\(url.lastPathComponent) 的 schemaVersion 为 \(decoded.schemaVersion)，按兼容模式加载")
                }
                let environment = decoded.fillingSecrets(secrets.scopeValues(decoded.id))
                results.append(environment)
            } catch {
                localWarnings.append("跳过无法解析的环境文件 \(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        if !localWarnings.isEmpty {
            warnings.append(contentsOf: localWarnings)
        }
        return results.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 保存一个环境到 `environments/<id>.json`（原子写入）。id 不变就是覆盖同一个文件（改名不会换文件）。
    ///
    /// secret 变量（`KeyValueItem.isSecret`）的值**不写进环境文件**：条目 value 写空串，
    /// 真值写进本机 `.trequest/secrets.json`（0600，不进 Git），作用域 = 环境 id。
    public func save(environment: APIEnvironment) throws {
        let (sanitized, secrets) = environment.strippingSecrets()
        try replaceSecrets(scope: environment.id, with: secrets)
        try writeJSON(sanitized, to: environmentFileURL(id: environment.id))
    }

    /// 删除一个环境文件（不存在时静默返回；连同 `.trequest/secrets.json` 里该环境作用域一起清掉）。
    public func delete(environmentID: UUID) throws {
        let url = environmentFileURL(id: environmentID)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw ProjectStoreError.writeFailed(url, error.localizedDescription)
        }
        removeSecrets(scope: environmentID)
    }

    // MARK: - 本机 secret 变量（.trequest/secrets.json）

    /// 用给定映射替换某个作用域（环境 / 集合 id）的 secret；没有 secret 且原来也没有时不建文件。
    private func replaceSecrets(scope: UUID, with values: [String: String]) throws {
        let store = secretStore
        var secrets = store.load()
        let hadScope = secrets.hasScope(scope)
        secrets.replaceScope(scope, with: values)
        let hasValues = !(secrets.scopeValues(scope).isEmpty)
        guard hadScope || hasValues else { return }
        try store.save(secrets)
    }

    /// 删除某个作用域的 secret（文件里没有该作用域时什么都不做）。
    private func removeSecrets(scope: UUID) {
        let store = secretStore
        var secrets = store.load()
        guard secrets.hasScope(scope) else { return }
        secrets.removeScope(scope)
        try? store.save(secrets)
    }

    // MARK: - 本地状态（.trequest/state.json，不进 Git）

    /// 读取本地状态。文件缺失、损坏、字段不合法一律回退默认值（不抛错、不记告警）。
    public func loadLocalState() -> ProjectLocalState {
        guard let data = try? Data(contentsOf: localStateFileURL) else { return ProjectLocalState() }
        return (try? JSONCoding.decode(ProjectLocalState.self, from: data)) ?? ProjectLocalState()
    }

    /// 写入本地状态（原子写入 `.trequest/state.json`；目录不在会自动建）。
    public func saveLocalState(_ state: ProjectLocalState) throws {
        try writeJSON(state, to: localStateFileURL)
    }

    // MARK: - 凭证引用（只有元数据，绝无明文）

    /// 读取 `credentials/refs.json`。缺文件返回空列表。
    public mutating func loadCredentialRefs() -> [CredentialRef] {
        guard FileManager.default.fileExists(atPath: credentialRefsFileURL.path) else { return [] }
        do {
            let data = try Data(contentsOf: credentialRefsFileURL)
            return try JSONCoding.decode(CredentialRefsFile.self, from: data).refs
        } catch {
            warnings.append("跳过无法解析的凭证引用文件：\(error.localizedDescription)")
            return []
        }
    }

    /// 写入 `credentials/refs.json`（原子写入）。
    public func save(credentialRefs: [CredentialRef]) throws {
        let file = CredentialRefsFile(schemaVersion: ProjectTemplates.currentSchemaVersion, refs: credentialRefs)
        try writeJSON(file, to: credentialRefsFileURL)
    }

    // MARK: - .gitignore

    /// 补齐 `.gitignore`（规则来自 `ProjectTemplates.gitignoreRules`）。
    /// 幂等：内容没变化时返回 `false` 且不写盘。
    @discardableResult
    public func ensureGitignore() throws -> Bool {
        let fileManager = FileManager.default
        let existing: String?
        if fileManager.fileExists(atPath: gitignoreFileURL.path) {
            existing = try? String(contentsOf: gitignoreFileURL, encoding: .utf8)
        } else {
            existing = nil
        }
        let merged = ProjectTemplates.mergingGitignore(existing: existing)
        if let existing, existing == merged { return false }
        guard let data = merged.data(using: .utf8) else { return false }
        do {
            try data.write(to: gitignoreFileURL, options: .atomic)
        } catch {
            throw ProjectStoreError.writeFailed(gitignoreFileURL, error.localizedDescription)
        }
        return true
    }

    // MARK: - 底层读写

    private func jsonFiles(in directory: URL) -> [URL] {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return []
        }
        return entries
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let data: Data
        do {
            data = try JSONCoding.encode(value)
        } catch {
            throw ProjectStoreError.writeFailed(url, "编码失败：\(error.localizedDescription)")
        }
        try writeAtomically(data, to: url)
    }

    /// 原子写入：先写同目录临时文件，再替换目标文件。
    ///
    /// `.trequest/` 目录下的文件（`state.json` 等）固定 **0600**（目录 0700）；项目里可进 Git 的文件
    ///（`project.json` / `collections/` / `environments/` / `credentials/refs.json`）保持默认 umask，方便共享。
    private func writeAtomically(_ data: Data, to url: URL) throws {
        let fileManager = FileManager.default
        let directory = url.deletingLastPathComponent()
        let isLocal = url.standardizedFileURL.path.hasPrefix(localDirectoryURL.standardizedFileURL.path + "/")
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw ProjectStoreError.writeFailed(url, error.localizedDescription)
        }
        let tempURL = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: tempURL, options: .atomic)
            if isLocal {
                SecureFilePermissions.hardenDirectory(localDirectoryURL)
                SecureFilePermissions.hardenDirectory(directory)
                SecureFilePermissions.hardenFile(tempURL)
            }
            if fileManager.fileExists(atPath: url.path) {
                _ = try fileManager.replaceItemAt(url, withItemAt: tempURL)
            } else {
                try fileManager.moveItem(at: tempURL, to: url)
            }
            if isLocal {
                SecureFilePermissions.hardenFile(url)
            }
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw ProjectStoreError.writeFailed(url, error.localizedDescription)
        }
    }

    /// 执行 git 子命令；返回 nil 表示成功，否则返回错误描述。
    ///
    /// internal（不是 private）是为了单测能直接调；实现在 `runProcess` 里。
    static func runGit(arguments: [String]) -> String? {
        runProcess(executable: "/usr/bin/git", arguments: arguments, missingMessage: "找不到 /usr/bin/git")
    }

    /// 执行外部命令并收集输出；返回 nil 表示退出码 0，否则返回「退出码 N：输出」。
    ///
    /// stdout / stderr 分开两根 `Pipe`，并且**在 `waitUntilExit()` 之前**各自在后台队列上读到底：
    /// 管道缓冲区（约 64 KB）写满时子进程会阻塞在 write 上，如果先等退出再读输出就会互相等死。
    /// 退出后用 `DispatchGroup.wait()` 等两根管道的读取线程收尾，再把 stderr / stdout 拼进错误描述。
    static func runProcess(executable: String, arguments: [String], missingMessage: String? = nil) -> String? {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            return missingMessage ?? "找不到可执行文件 \(executable)"
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdoutBox = DataBox()
        let stderrBox = DataBox()
        let readers = DispatchGroup()
        readers.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stdoutBox.set(stdoutPipe.fileHandleForReading.readDataToEndOfFile())
            readers.leave()
        }
        readers.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stderrBox.set(stderrPipe.fileHandleForReading.readDataToEndOfFile())
            readers.leave()
        }

        do {
            try process.run()
        } catch {
            // 子进程没起来：关掉写端让读取线程读到 EOF 退出，避免组一直等下去。
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            readers.wait()
            return error.localizedDescription
        }
        process.waitUntilExit()
        // 子进程退出后写端关闭，读取线程读到 EOF 返回；这里等它们把剩余数据读完。
        readers.wait()
        guard process.terminationStatus == 0 else {
            let stderrText = String(data: stderrBox.value, encoding: .utf8) ?? ""
            let stdoutText = String(data: stdoutBox.value, encoding: .utf8) ?? ""
            let combined = [stderrText, stdoutText]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            return "退出码 \(process.terminationStatus)：\(combined)"
        }
        return nil
    }
}

/// 线程安全的小数据盒子（`runProcess` 的后台读取线程往里放数据，主线程在 `readers.wait()` 之后读）。
private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    var value: Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set(_ data: Data) {
        lock.lock()
        storage = data
        lock.unlock()
    }
}
