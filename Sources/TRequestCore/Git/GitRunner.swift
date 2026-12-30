import Foundation

/// 一次 git 子进程调用的结果（`exitCode == 0` 表示成功）。
///
/// `GitRunner` 只负责把进程跑完、把输出收集回来：**退出码非 0 不抛错**，由 `GitClient` 按命令分类成具体 `GitError`。
public struct GitCommandResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    /// 仅当调用方给了 `stdoutLimit` 且 stdout 超过上限时为 true（超出部分已丢弃，但管道仍被读空）。
    public let stdoutTruncated: Bool

    public var succeeded: Bool { exitCode == 0 }

    public init(exitCode: Int32, stdout: String, stderr: String, stdoutTruncated: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.stdoutTruncated = stdoutTruncated
    }
}

/// 调用 `/usr/bin/git` 的薄封装（internal，只给 `GitClient` 与单测用）。
///
/// - **纯 argv**：参数数组直接交给 `Process`，**不经 shell**（没有字符串拼接、没有 `sh -c`）；
///   仓库定位靠 `-C <path>`，所以路径含空格 / Unicode 都安全。
/// - **并发读管道**：stdout / stderr 各一根 `Pipe`，在子进程退出前各自在后台队列读到 EOF，
///   避免任一管道写满（约 64 KB）导致子进程阻塞、父进程等退出的死锁。
/// - **超时**：到点先 `terminate()`（SIGTERM），2 秒不退再 SIGKILL，然后抛 `GitError.timeout`。
/// - **环境隔离**：继承用户的 git 配置（user.name / credential helper / GIT_SSH_COMMAND 都照旧），
///   但覆盖 `GIT_TERMINAL_PROMPT=0` / `GIT_ASKPASS=/usr/bin/true` 等禁用一切交互式提示，固定英文输出（`LC_ALL=C`）。
struct GitRunner: Sendable {
    static let defaultExecutablePath = GitClient.defaultExecutablePath
    static let defaultTimeout: TimeInterval = GitClient.defaultTimeout

    let executablePath: String
    let defaultTimeout: TimeInterval
    /// 额外覆盖 / 追加的环境变量（默认空；测试用）。
    let environmentOverrides: [String: String]
    /// 子进程当前工作目录（默认 nil = 继承本进程；定位仓库靠 `-C`）。
    let workingDirectory: URL?

    init(
        executablePath: String = GitRunner.defaultExecutablePath,
        defaultTimeout: TimeInterval = GitRunner.defaultTimeout,
        environmentOverrides: [String: String] = [:],
        workingDirectory: URL? = nil
    ) {
        self.executablePath = executablePath
        self.defaultTimeout = defaultTimeout
        self.environmentOverrides = environmentOverrides
        self.workingDirectory = workingDirectory
    }

    /// 运行 git。`repository` 非 nil 时自动在最前面加 `-C <path>`。
    ///
    /// 只有找不到 git / 超时 / 子进程起不来才抛 `GitError`；其余情况（含退出码非 0）都返回 `GitCommandResult`。
    func run(
        _ arguments: [String],
        repository: URL? = nil,
        timeout: TimeInterval? = nil,
        stdoutLimit: Int? = nil
    ) throws -> GitCommandResult {
        guard FileManager.default.isExecutableFile(atPath: executablePath) else {
            throw GitError.gitNotFound(path: executablePath)
        }
        var argv: [String] = []
        if let repository {
            argv.append("-C")
            argv.append(repository.path)
        }
        argv.append(contentsOf: arguments)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = argv
        process.environment = makeEnvironment()
        if let workingDirectory {
            process.currentDirectoryURL = workingDirectory
        }
        // 标准输入接 /dev/null：任何意外的读 stdin 立刻得到 EOF，不会挂住。
        process.standardInput = FileHandle.nullDevice
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdoutBox = LockedBox<Data>(Data())
        let stderrBox = LockedBox<Data>(Data())
        let truncatedBox = LockedBox<Bool>(false)
        let readers = DispatchGroup()

        readers.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let (data, truncated) = Self.readAll(from: stdoutPipe.fileHandleForReading, limit: stdoutLimit)
            stdoutBox.set(data)
            truncatedBox.set(truncated)
            readers.leave()
        }
        readers.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let (data, _) = Self.readAll(from: stderrPipe.fileHandleForReading, limit: nil)
            stderrBox.set(data)
            readers.leave()
        }

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        let command = Self.commandName(for: arguments)
        let effectiveTimeout = max(timeout ?? defaultTimeout, 0.001)

        do {
            try process.run()
        } catch {
            // 子进程没起来：关掉写端让读取线程读到 EOF 退出。
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            readers.wait()
            throw GitError.commandFailed(
                command: command,
                exitCode: -1,
                stderrSummary: GitErrorSummarizer.summarize("无法启动 git：\(error.localizedDescription)")
            )
        }

        var timedOut = false
        if exited.wait(timeout: .now() + effectiveTimeout) == .timedOut {
            timedOut = true
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 1)
            }
        }
        // 子进程已退出（或被杀），写端关闭，读取线程会读到 EOF；等它们把剩余数据收完。
        _ = readers.wait(timeout: .now() + 5)

        let stdout = String(decoding: stdoutBox.get(), as: UTF8.self)
        let stderr = String(decoding: stderrBox.get(), as: UTF8.self)
        if timedOut {
            throw GitError.timeout(command: command, seconds: effectiveTimeout)
        }
        return GitCommandResult(
            exitCode: process.terminationStatus,
            stdout: stdout,
            stderr: stderr,
            stdoutTruncated: truncatedBox.get()
        )
    }

    // MARK: - 环境

    /// 子进程环境：继承当前环境 + 用户 git 配置，但禁用交互、固定英文输出、清掉可能指错仓库的继承变量。
    func makeEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        // 如果本进程是从 git hook / 别的 git 子进程里启动的，这些变量会把 `-C` 指到别的仓库：清掉。
        for key in [
            "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR",
            "GIT_PREFIX", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES"
        ] {
            environment.removeValue(forKey: key)
        }
        // 禁用一切交互式提示：没有终端可以问用户名 / 密码 / 编辑器 / pager。
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_ASKPASS"] = "/usr/bin/true"
        environment["SSH_ASKPASS"] = "/usr/bin/true"
        environment["GIT_EDITOR"] = "true"
        environment["GIT_SEQUENCE_EDITOR"] = "true"
        environment["GIT_PAGER"] = "cat"
        environment["PAGER"] = "cat"
        // 只读命令（status / diff）不抢 index.lock（GIT_OPTIONAL_LOCKS=0 只跳过可选锁）。
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        // 固定英文输出，stderr 关键词识别（凭据 / 身份 / 无法快进）才可靠。
        environment["LC_ALL"] = "C"
        environment["LANG"] = "C"
        // 不覆盖 GIT_SSH_COMMAND / GIT_SSH：用户自己的 SSH 配置照旧生效。
        for (key, value) in environmentOverrides {
            environment[key] = value
        }
        return environment
    }

    // MARK: - 辅助

    /// 从参数里取子命令名，拼成 `git <subcommand>` 用于错误文案（跳过选项与 `-C` 之类的值）。
    static func commandName(for arguments: [String]) -> String {
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "-C" || argument == "-c" || argument == "--git-dir"
                || argument == "--work-tree" || argument == "--namespace" {
                index += 2
                continue
            }
            if argument.hasPrefix("-") {
                index += 1
                continue
            }
            return "git \(argument)"
        }
        return "git"
    }

    /// 把一根管道读到底；给了 `limit` 时只保留前 `limit` 字节，剩余数据继续读掉（不保留）以免子进程卡在写管道上。
    static func readAll(from handle: FileHandle, limit: Int?) -> (data: Data, truncated: Bool) {
        var collected = Data()
        var truncated = false
        let chunkSize = 64 * 1024
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: chunkSize)
            } catch {
                break
            }
            guard let chunk, !chunk.isEmpty else { break }
            if let limit {
                let remaining = limit - collected.count
                if remaining > 0 {
                    collected.append(chunk.prefix(remaining))
                }
                if chunk.count > max(remaining, 0) {
                    truncated = true
                }
            } else {
                collected.append(chunk)
            }
        }
        return (collected, truncated)
    }
}

/// 线程安全的小盒子（后台读取线程写，主线程在等待结束后读）。
private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    func get() -> Value {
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
