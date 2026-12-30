import Foundation

// MARK: - 运行上下文（输出 / 可注入依赖）

/// 命令行运行上下文：stdout / stderr 的输出出口 + 可注入的依赖（测试用）。
///
/// - 输出闭包各收一行（不含换行符）；`stdout(_:)` / `stderr(_:)` 由内部锁串行化，
///   运行器的进度回调在后台线程里也是线程安全的。
/// - `credentialProvider` 为 nil 时用真实用户级凭证仓库（`CredentialVault.defaultDirectoryURL` +
///   `KeychainMasterKeyProvider`，只在真正查询某个凭证时才碰钥匙串）；单测一律注入内存 vault。
/// - `httpClientFactory` 为 nil 时用默认 `HTTPClient(storageDirectory: 本轮临时目录)`。
public final class CLIContext: @unchecked Sendable {
    private let lock = NSLock()
    private let stdoutHandler: @Sendable (String) -> Void
    private let stderrHandler: @Sendable (String) -> Void

    /// 输出是否是终端（决定默认是否上色）。
    public let isTTY: Bool
    /// 是否安装 SIGINT / SIGTERM 处理（取消运行并返回退出码 1）。只给真正的可执行入口用；单测保持 false。
    public var installSignalHandlers: Bool
    /// 自定义凭证来源（nil = 真实凭证仓库）。
    public var credentialProvider: (@Sendable () -> CredentialProviding)?
    /// 自定义 HTTP 客户端工厂（参数是本轮临时工作目录）。
    public var httpClientFactory: (@Sendable (URL) -> HTTPClient)?

    public init(
        emitStdout: @escaping @Sendable (String) -> Void,
        emitStderr: @escaping @Sendable (String) -> Void,
        isTTY: Bool = false,
        installSignalHandlers: Bool = false,
        credentialProvider: (@Sendable () -> CredentialProviding)? = nil,
        httpClientFactory: (@Sendable (URL) -> HTTPClient)? = nil
    ) {
        self.stdoutHandler = emitStdout
        self.stderrHandler = emitStderr
        self.isTTY = isTTY
        self.installSignalHandlers = installSignalHandlers
        self.credentialProvider = credentialProvider
        self.httpClientFactory = httpClientFactory
    }

    /// 标准输出 / 标准错误（每行直接写出去，不经过缓冲）。
    public static func standard(isTTY: Bool, installSignalHandlers: Bool) -> CLIContext {
        CLIContext(
            emitStdout: { line in
                FileHandle.standardOutput.write(Data((line + "\n").utf8))
            },
            emitStderr: { line in
                FileHandle.standardError.write(Data((line + "\n").utf8))
            },
            isTTY: isTTY,
            installSignalHandlers: installSignalHandlers
        )
    }

    public func stdout(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        stdoutHandler(line)
    }

    public func stderr(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        stderrHandler(line)
    }
}

// MARK: - 运行器

/// 命令行批量运行器（`trequest run`）。
///
/// 流程：参数解析 → 校验 → 打开项目 → 选集合 / 请求 → 环境 → 数据源 → `Runner.execute`
/// → 汇总输出 → 写 JUnit / JSON 报告 → 退出码。
///
/// 约定（写死，测试按这个验）：
/// - **无状态**：默认不带 Cookie Jar（不读也不写 `.trequest/cookies.json`）；
///   除 `--junit` / `--json` 指定的文件外不写任何文件（响应临时文件放本轮临时目录，结束即删）。
/// - **环境**：`--no-env` → 无环境；`--env X` → 名称或 id 精确匹配（找不到 → 退出码 2）；
///   都没给 → 用 `.trequest/state.json` 里 `selectedEnvironmentID` 指向的环境（已不存在 → 无环境）。
///   初始上下文变量取 `.trequest/state.json` 的 `contextVariables`（与图形界面恢复的一致）。
/// - **选择**：集合 / 请求保持集合树顺序；`--request` 按「请求名 / 完整路径名（分组 / 请求）/ 请求 id」匹配；
///   没有任何匹配 → 退出码 2。
/// - **数据源**：`--data` 按扩展名 `.json` / `.csv` 解析（其它扩展名看首个非空白字符是不是 `[` 来判别）；
///   文件 > 4 MB、不可读、解析失败、没有数据行 → 退出码 2。
/// - **退出码**：失败或取消的项 > 0（或整次运行被取消）→ 1；只有跳过项 → 0；参数 / 环境错误 → 2；
///   项目打开失败 / 报告写出失败 → 3。
public enum CLIRunner {

    // MARK: 同步入口

    /// 同步跑完一次 CLI 调用并返回退出码（可执行文件入口用）。
    ///
    /// `context.installSignalHandlers == true` 时：忽略默认 SIGINT / SIGTERM 行为，收到信号取消承载
    /// `Runner.execute` 的 Task（运行器把未完成项记为 cancelled、返回报告），退出码为 1；结束后恢复默认处理。
    public static func runSync(arguments: [String], context: CLIContext) -> Int32 {
        let box = CLIResultBox()
        let semaphore = DispatchSemaphore(value: 0)
        let task = Task.detached(priority: .userInitiated) {
            let code = await run(arguments: arguments, context: context)
            box.set(code)
            semaphore.signal()
        }

        var signalSources: [DispatchSourceSignal] = []
        if context.installSignalHandlers {
            for sig in [SIGINT, SIGTERM] {
                signal(sig, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
                source.setEventHandler { task.cancel() }
                source.resume()
                signalSources.append(source)
            }
        }

        semaphore.wait()

        if context.installSignalHandlers {
            for source in signalSources { source.cancel() }
            for sig in [SIGINT, SIGTERM] { signal(sig, SIG_DFL) }
        }
        return box.value
    }

    // MARK: 异步入口（单测直接 await）

    /// 跑一次 CLI 调用（`arguments` 不含可执行文件路径）。
    public static func run(arguments: [String], context: CLIContext) async -> Int32 {
        let command: CLIParsedCommand
        do {
            command = try CLIArgumentParser.parse(arguments: arguments)
        } catch let error as CLIUsageError {
            context.stderr(error.message)
            return CLIExitCode.usage.rawValue
        } catch {
            context.stderr("参数解析失败：\(describe(error))")
            return CLIExitCode.usage.rawValue
        }

        switch command {
        case .version:
            context.stdout(CLIVersionInfo.currentText())
            return CLIExitCode.success.rawValue
        case .help(let topic):
            for line in CLIArgumentParser.helpLines(topic) {
                context.stdout(line)
            }
            return CLIExitCode.success.rawValue
        case .run(let options):
            return await execute(options, context: context)
        }
    }

    // MARK: 校验 / 选择（internal：单测可直接验）

    /// 展开 `~` 并转绝对路径。
    static func expandPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = (trimmed as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return expanded }
        return FileManager.default.currentDirectoryPath + "/" + expanded
    }

    /// 读数据源文件（按扩展名 / 内容判别 CSV 还是 JSON）。
    static func loadDataSource(path: String) throws -> RunnerDataSource {
        let url = URL(fileURLWithPath: expandPath(path))
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw CLIUsageError("数据源文件不存在：\(url.path)")
        }
        guard !isDirectory.boolValue else {
            throw CLIUsageError("数据源路径是一个目录，不是文件：\(url.path)")
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attributes?[.size] as? NSNumber)?.intValue ?? -1
        guard fileSize >= 0 else {
            throw CLIUsageError("无法读取数据源文件信息：\(url.path)")
        }
        guard fileSize <= RunnerDataSource.maxBytes else {
            throw CLIUsageError("数据源太大（\(fileSize) 字节，上限 \(RunnerDataSource.maxBytes) 字节）：\(url.path)")
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw CLIUsageError("读取数据源失败：\(describe(error))")
        }
        let ext = url.pathExtension.lowercased()
        let looksLikeJSON = firstNonWhitespaceByte(in: data) == UInt8(ascii: "[")
        do {
            switch ext {
            case "json":
                return try RunnerDataSource.parseJSON(data)
            case "csv":
                return try RunnerDataSource.parseCSV(data: data)
            default:
                if looksLikeJSON {
                    return try RunnerDataSource.parseJSON(data)
                }
                return try RunnerDataSource.parseCSV(data: data)
            }
        } catch {
            throw CLIUsageError("数据源解析失败：\(describe(error))")
        }
    }

    /// 跳 UTF-8 BOM 与空白后的第一个字节（空文件返回 nil）。
    static func firstNonWhitespaceByte(in data: Data) -> UInt8? {
        var index = data.startIndex
        if data.count >= 3, data[data.startIndex] == 0xEF, data[data.startIndex + 1] == 0xBB, data[data.startIndex + 2] == 0xBF {
            index += 3
        }
        while index < data.endIndex {
            let byte = data[index]
            if byte != 0x20, byte != 0x09, byte != 0x0A, byte != 0x0D {
                return byte
            }
            index += 1
        }
        return nil
    }

    /// 写报告文件（自动建父目录，原子写）。失败抛错，调用方转成退出码 3。
    static func writeReportData(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    static func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let message = localized.errorDescription, !message.isEmpty {
            return message
        }
        return error.localizedDescription
    }

    // MARK: 执行

    static func execute(_ options: CLIRunOptions, context: CLIContext) async -> Int32 {
        let fileManager = FileManager.default

        // 1) 项目目录
        let projectURL = URL(fileURLWithPath: expandPath(options.projectPath), isDirectory: true)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: projectURL.path, isDirectory: &isDirectory) else {
            context.stderr("项目目录不存在：\(projectURL.path)")
            return CLIExitCode.usage.rawValue
        }
        guard isDirectory.boolValue else {
            context.stderr("项目路径不是目录：\(projectURL.path)")
            return CLIExitCode.usage.rawValue
        }
        guard fileManager.fileExists(atPath: projectURL.appendingPathComponent(ProjectTemplates.projectFileName).path) else {
            context.stderr("不是 tRequest 项目（找不到 project.json）：\(projectURL.path)")
            return CLIExitCode.usage.rawValue
        }

        var store: ProjectStore
        do {
            store = try ProjectStore.loadProject(at: projectURL)
        } catch {
            context.stderr("打开项目失败：\(describe(error))")
            return CLIExitCode.internalError.rawValue
        }

        let collections = store.listCollections()
        let environments = store.listEnvironments()
        for warning in store.warnings {
            context.stderr("提示：\(warning)")
        }

        // 2) 集合
        let selectedCollections: [CollectionGroup]
        if let filter = options.collectionFilter {
            let lowered = filter.lowercased()
            let matches = collections.filter { $0.name == filter || $0.id.uuidString.lowercased() == lowered }
            guard !matches.isEmpty else {
                context.stderr("找不到集合：\(filter)")
                return CLIExitCode.usage.rawValue
            }
            selectedCollections = matches
        } else {
            selectedCollections = collections
        }

        // 3) 请求（按集合树顺序展平 + 过滤）
        struct Entry {
            let item: RunnerRequest
            let collection: CollectionGroup
        }
        var entries: [Entry] = []
        for collection in selectedCollections {
            for item in RunnerRequest.flatten(collection) {
                entries.append(Entry(item: item, collection: collection))
            }
        }
        if !options.requestFilters.isEmpty {
            let filters = options.requestFilters
            let loweredFilters = Set(filters.map { $0.lowercased() })
            entries = entries.filter { entry in
                filters.contains(entry.item.request.name)
                    || filters.contains(entry.item.name)
                    || loweredFilters.contains(entry.item.id.uuidString.lowercased())
            }
            guard !entries.isEmpty else {
                context.stderr("没有匹配的请求：\(filters.joined(separator: "、"))")
                return CLIExitCode.usage.rawValue
            }
        } else if entries.isEmpty {
            context.stderr("没有可运行的请求（选中的集合为空）：\(projectURL.path)")
            return CLIExitCode.usage.rawValue
        }

        // 4) 环境 + 本地状态
        let localState = store.loadLocalState()
        var environment: APIEnvironment?
        if options.noEnvironment {
            environment = nil
        } else if let name = options.environmentName {
            let lowered = name.lowercased()
            guard let match = environments.first(where: { $0.name == name || $0.id.uuidString.lowercased() == lowered }) else {
                context.stderr("找不到环境：\(name)")
                return CLIExitCode.usage.rawValue
            }
            environment = match
        } else if let selectedID = localState.selectedEnvironmentID {
            environment = environments.first { $0.id == selectedID }
        }

        // 5) 数据源
        var dataSource: RunnerDataSource?
        if let dataPath = options.dataPath {
            do {
                let source = try loadDataSource(path: dataPath)
                guard !source.rows.isEmpty else {
                    context.stderr("数据源没有数据行（只有表头 / 空数组）：\(expandPath(dataPath))")
                    return CLIExitCode.usage.rawValue
                }
                dataSource = source
            } catch let error as CLIUsageError {
                context.stderr(error.message)
                return CLIExitCode.usage.rawValue
            } catch {
                context.stderr("读取数据源失败：\(describe(error))")
                return CLIExitCode.usage.rawValue
            }
        }

        // 6) 配置
        let configuration = RunnerConfiguration(
            concurrency: options.concurrency,
            perRequestTimeout: options.timeout ?? defaultPerRequestTimeout,
            stopOnFirstFailure: options.stopOnFirstFailure
        )

        // 7) 凭证 + 客户端 + 临时目录
        let credentialsCache: CredentialCache
        if let provider = context.credentialProvider {
            let provided = provider()
            credentialsCache = (provided as? CredentialCache) ?? CredentialCache(provided)
        } else {
            let vault = CredentialVault(
                directoryURL: CredentialVault.defaultDirectoryURL,
                keyProvider: KeychainMasterKeyProvider()
            )
            credentialsCache = CredentialCache(vault, tokenService: CredentialTokenService(store: vault))
        }

        let workDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("trequest-cli-\(UUID().uuidString)", isDirectory: true)
        do {
            try fileManager.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        } catch {
            context.stderr("创建临时目录失败：\(describe(error))")
            return CLIExitCode.internalError.rawValue
        }
        defer { try? fileManager.removeItem(at: workDirectory) }

        let client = context.httpClientFactory?(workDirectory) ?? HTTPClient(storageDirectory: workDirectory)

        let requests = entries.map(\.item)
        var inheritances: [UUID: RequestInheritance] = [:]
        for entry in entries {
            if let inheritance = entry.collection.inheritance(forRequestID: entry.item.id) {
                inheritances[entry.item.id] = inheritance
            }
        }

        // 8) 运行（命令行无状态：不带 Cookie Jar；初始上下文取项目本地状态里的运行时变量）
        let useColor = context.isTTY && !options.noColor
        let verbose = options.verbose
        let progressHandler: (@Sendable (RunnerProgress) -> Void)?
        if options.quiet {
            progressHandler = nil
        } else {
            progressHandler = { (progress: RunnerProgress) in
                for line in CLIProgressFormatter.lines(progress: progress, verbose: verbose, useColor: useColor) {
                    context.stdout(line)
                }
            }
        }

        let credentialIDs = Array(Set(requests.flatMap { CredentialReferenceScanner.credentialIDs(in: $0.request) }))
        if !credentialIDs.isEmpty {
            await credentialsCache.refreshTokens(for: credentialIDs)
        }

        let report = await Runner.execute(
            requests: requests,
            environment: environment,
            configuration: configuration,
            dataSource: dataSource,
            initialContext: localState.contextVariables,
            inheritances: inheritances,
            credentials: credentialsCache,
            scriptCredentialProvider: { id in credentialsCache.credential(id: id)?.secretValue },
            client: client,
            projectDirectory: projectURL,
            bodyStorageDirectory: workDirectory,
            cookieJar: nil,
            progress: progressHandler
        )

        // 9) 汇总
        for line in CLISummary.lines(report: report) {
            context.stdout(line)
        }

        // 10) 报告导出（写失败 → 退出码 3）
        var exportFailed = false
        if let junitPath = options.junitPath {
            let url = URL(fileURLWithPath: expandPath(junitPath))
            do {
                try writeReportData(Data(JUnitReportExporter.export(report).utf8), to: url)
                if !options.quiet {
                    context.stdout("JUnit 报告已写入：\(url.path)")
                }
            } catch {
                context.stderr("写入 JUnit 报告失败：\(describe(error))（\(url.path)）")
                exportFailed = true
            }
        }
        if let jsonPath = options.jsonPath {
            let url = URL(fileURLWithPath: expandPath(jsonPath))
            do {
                let data = try RunnerJSONExporter.export(report)
                try writeReportData(data, to: url)
                if !options.quiet {
                    context.stdout("JSON 报告已写入：\(url.path)")
                }
            } catch {
                context.stderr("写入 JSON 报告失败：\(describe(error))（\(url.path)）")
                exportFailed = true
            }
        }

        if exportFailed { return CLIExitCode.internalError.rawValue }

        let stats = report.stats
        if report.cancelled || stats.failed > 0 || stats.cancelled > 0 {
            return CLIExitCode.failures.rawValue
        }
        return CLIExitCode.success.rawValue
    }

    /// `--timeout` 缺省值（秒），与 `RunnerConfiguration` 默认一致。
    static let defaultPerRequestTimeout: TimeInterval = 60
}

/// 跨线程传退出码的小盒子。
private final class CLIResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int32 = 0

    func set(_ value: Int32) {
        lock.lock()
        stored = value
        lock.unlock()
    }

    var value: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}
