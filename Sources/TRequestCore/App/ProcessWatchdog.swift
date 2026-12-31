// store 变体（-D TREQUEST_STORE）：进程守护纯逻辑整块不编译（direct-only；store 二进制里没有守护常量 / 文件 / 标签字符串）。
#if !TREQUEST_STORE
import Foundation

/// 进程守护（direct 变体专用；store 变体在 App 层编译期整块裁剪）的**纯逻辑**：
/// running 标记 / 状态文件读写、异常退出判定、宽限期、退避与崩溃循环上限、设置偏好。
///
/// 机制（照 tShot #135 调研报告结论，详见 `docs/WATCHDOG.md`）：
/// - 主进程启动时写 running 标记（`running.json`，含 pid / startedAt / version），
///   正常退出（`applicationWillTerminate` + `atexit`）时删掉它 → 守护看到「没有标记」= 上次是正常退出，不拉起。
/// - 异常退出（崩溃 / `kill -9` / 任何不走清理路径的退出）→ 标记残留 → 守护宽限期后 `open -g <bundle> --args --watchdog-relaunch`
///   重新冷启动主进程。
/// - 60 秒内异常退出达到 `maxAbnormalExits` 次 → 暂停自动恢复（状态文件 `paused = true`），**下次手动启动清零**并重新启用。
/// - 更新替换：旧版正常退出会清标记（若是裸 `exit(0)` 绕过 `willTerminate`，由 `atexit` 兜底）；
///   新版已在跑时守护看到「同可执行路径的主进程在运行」不拉起；新版启动后按版本重新登记 LaunchAgent。
///
/// 文件位置（direct 非沙盒）：`~/Library/Application Support/tRequest/watchdog/`
///   - `running.json`：running 标记（主进程在跑 / 上次异常退出）
///   - `state.json`：崩溃计数与暂停状态（守护写；主进程手动启动时清除）
///
/// 这里不碰 launchd / 进程表 / 信号，全部可注入时间与目录做单测；IO 与系统调用在
/// `Sources/TRequestApp/WatchdogAgent.swift`（守护循环）与 `WatchdogController.swift`（主进程接线）。
public enum WatchdogConstants {
    /// LaunchAgent 标签（= bundle 内 plist 文件名去掉 `.plist`；`SMAppService.agent(plistName:)` 用）。
    public static let label = "io.github.gabinlin1990.trequest.watchdog"
    /// `Contents/Library/LaunchAgents/<label>.plist` 的 plist 文件名。
    public static let plistName = label + ".plist"
    /// LaunchAgent plist 在 .app bundle 里的相对路径（`SMAppService.agent` 硬性要求的位置）。
    public static let plistRelativePathInBundle = "Contents/Library/LaunchAgents/" + plistName
    /// 仓库里的 plist 源文件（打包脚本拷进 bundle）。
    public static let plistSourcePath = "Config/" + plistName
    /// .app 里主可执行文件的相对路径（plist 的 `BundleProgram`）。
    public static let bundleProgramRelativePath = "Contents/MacOS/tRequest"
    /// LaunchAgent 进入守护（agent）模式的环境变量（plist `EnvironmentVariables` 注入同一个二进制）。
    public static let agentEnvironmentKey = "TREQUEST_WATCHDOG_AGENT"
    public static let agentEnvironmentValue = "1"
    /// 守护拉起主进程时传的命令行参数（`open -g <app> --args <relaunchArgument>`）：
    /// 带这个参数启动 = 是守护拉起的，**不要**清零崩溃计数（否则崩溃循环保护失效）。
    public static let relaunchArgument = "--watchdog-relaunch"
    /// 设置开关的 UserDefaults 键（默认开：缺键 / 非布尔值都按开）。
    public static let enabledDefaultsKey = "crashWatchdogEnabled"
    /// 已登记 LaunchAgent 对应的「登记指纹」= bundle 版本 + 主可执行文件大小 + 修改时间。
    /// 更新替换（版本变）或本地重新构建（同版本但二进制变了）→ 指纹不同 → 先注销再重新登记
    /// （SMAppService 的 LaunchAgent 登记会带上登记时的可执行文件 cdhash 约束，二进制换了旧登记会拉起失败 EX_CONFIG）。
    public static let registeredFingerprintDefaultsKey = "crashWatchdog.registeredBundleFingerprint"

    /// 守护循环的轮询间隔（秒）。
    public static let tickInterval: TimeInterval = 1.0
    /// 发现「主进程不在 + running 标记残留」后等多久再拉起（秒）：
    /// 覆盖启动竞速 / 更新交接（新版正在拉起）——更新时新版比旧版退出早，等宽限期观察同 bundle 新实例。
    public static let relaunchGrace: TimeInterval = 3.0
    /// 崩溃循环上限：`crashWindow` 秒内异常退出达到这个次数 → 暂停自动恢复。
    public static let maxAbnormalExits: Int = 3
    /// 崩溃计数的时间窗口（秒）。
    public static let crashWindow: TimeInterval = 60.0
}

/// running 标记文件的内容（`running.json`；主进程启动时写，正常退出时删）。
public struct WatchdogRunningMarker: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var pid: Int32
    /// 主进程启动时刻（unix 秒）。
    public var startedAt: Double
    /// 主进程版本（诊断用，如 `0.1.0 (1)`）。
    public var version: String

    public init(schemaVersion: Int = 1, pid: Int32, startedAt: Double, version: String) {
        self.schemaVersion = schemaVersion
        self.pid = pid
        self.startedAt = startedAt
        self.version = version
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        pid = (try? container.decodeIfPresent(Int32.self, forKey: .pid)) ?? 0
        startedAt = (try? container.decodeIfPresent(Double.self, forKey: .startedAt)) ?? 0
        version = (try? container.decodeIfPresent(String.self, forKey: .version)) ?? ""
    }
}

/// 守护状态文件（`state.json`；守护写，主进程手动启动时清除）。
public struct WatchdogState: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    /// 窗口内异常退出的发生时刻（unix 秒；升序）。
    public var abnormalExits: [Double]
    /// 是否已因崩溃循环暂停自动恢复（下次手动启动主进程清零）。
    public var paused: Bool
    public var pausedAt: Double?
    public var lastRelaunchAt: Double?
    /// 累计自动拉起次数（诊断用）。
    public var relaunchCount: Int

    public init(
        schemaVersion: Int = 1,
        abnormalExits: [Double] = [],
        paused: Bool = false,
        pausedAt: Double? = nil,
        lastRelaunchAt: Double? = nil,
        relaunchCount: Int = 0
    ) {
        self.schemaVersion = schemaVersion
        self.abnormalExits = abnormalExits
        self.paused = paused
        self.pausedAt = pausedAt
        self.lastRelaunchAt = lastRelaunchAt
        self.relaunchCount = relaunchCount
    }

    /// 容错解码：缺字段 / 类型不对一律回退默认值，未知字段忽略（schemaVersion 未知也不崩）。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        abnormalExits = (try? container.decodeIfPresent([Double].self, forKey: .abnormalExits)) ?? []
        paused = (try? container.decodeIfPresent(Bool.self, forKey: .paused)) ?? false
        pausedAt = try? container.decodeIfPresent(Double.self, forKey: .pausedAt)
        lastRelaunchAt = try? container.decodeIfPresent(Double.self, forKey: .lastRelaunchAt)
        relaunchCount = (try? container.decodeIfPresent(Int.self, forKey: .relaunchCount)) ?? 0
    }
}

/// 守护循环每个 tick 的判定结果。
public struct WatchdogEvaluation: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        /// 主进程在跑 / 没有 running 标记（上次正常退出）/ 已暂停 → 什么都不做。
        case idle
        /// 刚发现主进程不在，还在宽限期内观察。
        case wait
        /// 现在拉起主进程（先删 running 标记）。
        case relaunch
        /// 窗口内异常退出达到上限 → 写 `paused = true` 并暂停自动恢复。
        case pause
    }

    public var action: Action
    /// 更新后的状态（`action == .idle/.wait` 时等于输入状态）。
    public var state: WatchdogState
    /// 守护应把「发现主进程不在」的起始时刻记在内存里，下一个 tick 原样传回。
    public var absentSince: Double?
    /// 拉起前是否要删掉残留的 running 标记。
    public var removeMarker: Bool

    public init(action: Action, state: WatchdogState, absentSince: Double?, removeMarker: Bool) {
        self.action = action
        self.state = state
        self.absentSince = absentSince
        self.removeMarker = removeMarker
    }
}

/// 异常退出判定（纯函数）：给定「当前时刻 / 主进程是否在跑 / running 标记 / 状态 / 宽限期起点」，决定下一步动作。
public enum WatchdogPolicy {
    /// 单个 tick 的判定。`absentSince` 由调用方（守护循环）保存并在下一个 tick 传回；
    /// 主进程在跑 / 没有标记时返回 `nil`（宽限期重新计时）。
    public static func evaluate(
        now: Double,
        mainRunning: Bool,
        marker: WatchdogRunningMarker?,
        state: WatchdogState,
        absentSince: Double?
    ) -> WatchdogEvaluation {
        func idle(_ since: Double? = nil) -> WatchdogEvaluation {
            WatchdogEvaluation(action: .idle, state: state, absentSince: since, removeMarker: false)
        }

        // 主进程在跑：没事。宽限期起点清掉。
        if mainRunning { return idle() }
        // 没有 running 标记 = 上次正常退出（或从未启动）→ 不拉起。
        guard let marker else { return idle() }
        // 已因崩溃循环暂停：什么都不做，等用户手动启动主进程（启动时清零状态）。
        if state.paused { return idle() }

        // 宽限期：从第一次发现「主进程不在 + 标记残留」开始算；标记刚写（闪现启动）也至少等满宽限期。
        let since = absentSince ?? max(now, marker.startedAt)
        if now - since < WatchdogConstants.relaunchGrace {
            return WatchdogEvaluation(action: .wait, state: state, absentSince: since, removeMarker: false)
        }

        // 窗口内异常退出次数（包含这一次）。
        let recent = state.abnormalExits.filter { now - $0 <= WatchdogConstants.crashWindow }
        let exits = recent + [now]
        var next = state
        if exits.count >= WatchdogConstants.maxAbnormalExits {
            next.abnormalExits = Array(exits.suffix(WatchdogConstants.maxAbnormalExits))
            next.paused = true
            next.pausedAt = now
            return WatchdogEvaluation(action: .pause, state: next, absentSince: nil, removeMarker: false)
        }
        next.abnormalExits = exits
        next.lastRelaunchAt = now
        next.relaunchCount += 1
        return WatchdogEvaluation(action: .relaunch, state: next, absentSince: nil, removeMarker: true)
    }

    /// 主进程正常退出时：running 标记是不是**另一个**主进程写的（= 更新替换交接中，新版已经在跑）。
    /// 是 → 旧版退出不要注销 LaunchAgent（交给新版接管）；否（标记是自己的 / 已被自己删掉 / 没有标记）→ 照常注销。
    public static func isHandoffToAnotherInstance(ownPid: Int32, marker: WatchdogRunningMarker?) -> Bool {
        guard let marker else { return false }
        return marker.pid != ownPid && marker.pid > 0
    }
}

/// 路径推导（纯函数，可单测）。
public enum WatchdogPaths {
    /// 由可执行文件路径推出所在 .app bundle：`/x/tRequest.app/Contents/MacOS/tRequest` → `/x/tRequest.app`。
    /// 不符合 `<任意>.app/Contents/MacOS/<exe>` 结构（例如裸 SwiftPM 可执行文件）→ `nil`（守护不启用）。
    public static func bundlePath(forExecutablePath executablePath: String) -> String? {
        let url = URL(fileURLWithPath: executablePath)
        let executableDirectory = url.deletingLastPathComponent()          // Contents/MacOS
        let contentsDirectory = executableDirectory.deletingLastPathComponent() // Contents
        let bundle = contentsDirectory.deletingLastPathComponent()         // X.app
        guard executableDirectory.lastPathComponent == "MacOS",
              contentsDirectory.lastPathComponent == "Contents",
              bundle.pathExtension == "app" else { return nil }
        return bundle.path
    }
}

/// running 标记 / 状态文件的读写（容错：坏文件当不存在 / 默认状态）。
public enum WatchdogStore {
    public static let directoryName = "watchdog"
    public static let runningMarkerFileName = "running.json"
    public static let stateFileName = "state.json"

    /// 非沙盒（direct）的根目录：`~/Library/Application Support/tRequest/watchdog/`。
    public static func defaultDirectory(applicationSupportDirectory: URL? = nil) -> URL {
        let support = applicationSupportDirectory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return support
            .appendingPathComponent(AppVariant.directApplicationSupportSubdirectory, isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    public static func runningMarkerURL(in directory: URL) -> URL {
        directory.appendingPathComponent(runningMarkerFileName)
    }

    public static func stateURL(in directory: URL) -> URL {
        directory.appendingPathComponent(stateFileName)
    }

    // MARK: - running 标记

    public static func readMarker(in directory: URL, fileManager: FileManager = .default) -> WatchdogRunningMarker? {
        let url = runningMarkerURL(in: directory)
        guard let data = try? Data(contentsOf: url),
              let marker = try? JSONDecoder().decode(WatchdogRunningMarker.self, from: data),
              marker.pid > 0 else { return nil }
        return marker
    }

    @discardableResult
    public static func writeMarker(
        pid: Int32,
        startedAt: Double,
        version: String,
        in directory: URL,
        fileManager: FileManager = .default
    ) throws -> WatchdogRunningMarker {
        let marker = WatchdogRunningMarker(pid: pid, startedAt: startedAt, version: version)
        try ensureDirectory(directory, fileManager: fileManager)
        let data = try JSONEncoder().encode(marker)
        try writePrivate(data, to: runningMarkerURL(in: directory))
        return marker
    }

    /// 只有标记里的 pid 是自己才删（更新替换时新版可能已经改写标记，旧版退出不能删新版的）。
    public static func removeMarkerIfOwned(by pid: Int32, in directory: URL, fileManager: FileManager = .default) {
        guard let marker = readMarker(in: directory, fileManager: fileManager), marker.pid == pid else { return }
        try? fileManager.removeItem(at: runningMarkerURL(in: directory))
    }

    public static func removeMarker(in directory: URL, fileManager: FileManager = .default) {
        try? fileManager.removeItem(at: runningMarkerURL(in: directory))
    }

    // MARK: - 状态（崩溃计数 / 暂停）

    public static func readState(in directory: URL, fileManager: FileManager = .default) -> WatchdogState {
        let url = stateURL(in: directory)
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(WatchdogState.self, from: data) else {
            return WatchdogState()
        }
        return state
    }

    public static func writeState(_ state: WatchdogState, in directory: URL, fileManager: FileManager = .default) throws {
        try ensureDirectory(directory, fileManager: fileManager)
        let data = try JSONEncoder().encode(state)
        try writePrivate(data, to: stateURL(in: directory))
    }

    /// 手动启动主进程 / 关闭守护时清零（删掉文件，下次读回默认状态）。
    public static func clearState(in directory: URL, fileManager: FileManager = .default) {
        try? fileManager.removeItem(at: stateURL(in: directory))
    }

    // MARK: - 私有

    private static func ensureDirectory(_ directory: URL, fileManager: FileManager) throws {
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    private static func writePrivate(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// 设置开关（UserDefaults，默认开）与变体门控。
public enum WatchdogPreferences {
    /// 是否开启进程守护：缺键 / 存的值不是 Bool → **默认 true**（全局规范：默认开启，设置里可关）。
    public static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        (defaults.object(forKey: WatchdogConstants.enabledDefaultsKey) as? Bool) ?? true
    }

    public static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: WatchdogConstants.enabledDefaultsKey)
    }
}
#endif
