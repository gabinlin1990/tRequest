// store 变体（-D TREQUEST_STORE）：进程守护整块不编译——没有 agent 模式、没有 LaunchAgent、没有设置项。
// （与更新器同等待遇：store 变体只有 App Store 的沙盒 / 无自更新，不注册后台 LaunchAgent。）
#if !TREQUEST_STORE
import Foundation
import Darwin
import os
import TRequestCore

/// 进程守护 agent（direct 变体）：launchd 通过 `SMAppService.agent` 拉起的**同一个二进制**，
/// 环境变量 `TREQUEST_WATCHDOG_AGENT=1` 进入本模式。
///
/// - 入口在 `TRequestLauncher.main()` 最前面（`CLIEntry` / `--self-test` / `AppDataMigration` 之前）：
///   不建 `NSApplication`、不加载 SwiftUI 场景，只跑纯 Foundation 的 1 秒一跳循环。
/// - 判定逻辑全部在 `TRequestCore/App/ProcessWatchdog.swift`（`WatchdogPolicy`，纯函数可单测）；
///   这里只做 IO：查主进程是否在跑（libproc）、读写 running 标记 / 状态文件、用 `open -g` 冷启动主进程。
/// - 只有主进程**异常退出**（running 标记残留）才拉起；正常退出会删标记 = 不拉起。
/// - 60 秒内异常退出达到 3 次 → 暂停自动恢复（状态文件 `paused = true`），下次手动启动清零。
///
/// 机制与文件位置见 `docs/WATCHDOG.md`。
enum WatchdogAgent {
    static let logger = Logger(subsystem: AppVariant.bundleIdentifier, category: "Watchdog")

    /// 是否以守护（agent）模式运行（`SMAppService.agent` 的 plist 里注入的环境变量）。
    ///
    /// 防御：守护用 `open -g <app> --args --watchdog-relaunch` 拉起主进程时已经会从子进程环境里去掉
    /// `TREQUEST_WATCHDOG_AGENT`（见 `WatchdogLoop.relaunchMainApp`），但万一被别的方式带进来，
    /// 带 `--watchdog-relaunch` 参数的进程一定是主进程（不能在守护循环里跑主进程）。
    static func shouldRun(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = CommandLine.arguments
    ) -> Bool {
        guard environment[WatchdogConstants.agentEnvironmentKey] == WatchdogConstants.agentEnvironmentValue else {
            return false
        }
        return !arguments.contains(WatchdogConstants.relaunchArgument)
    }

    /// 跑守护循环（永不返回；进程被 launchd / `unregister` 结束时由系统杀掉）。
    static func runAndExit() -> Never {
        WatchdogLoop().runForever()
    }
}

/// 守护主循环（1 秒一跳）。不依赖 AppKit / SwiftUI。
final class WatchdogLoop {
    private let directory: URL
    private let ownPid: pid_t
    /// 主进程可执行文件路径 = 本进程（同一二进制）自己的可执行路径。
    private let mainExecutablePath: String
    /// 主进程 .app bundle 路径（`open -g` 拉起用）；裸可执行文件（非 .app）时为 nil → 不拉起。
    private let bundlePath: String?
    private let log: (String) -> Void

    init(
        directory: URL = WatchdogStore.defaultDirectory(),
        ownPid: pid_t = getpid(),
        executablePathProvider: (pid_t) -> String? = { WatchdogProcessProbe.executablePath(of: $0) },
        log: @escaping (String) -> Void = { WatchdogAgent.logger.notice("\($0, privacy: .public)") }
    ) {
        self.directory = directory
        self.ownPid = ownPid
        self.log = log
        let selfPath = executablePathProvider(ownPid) ?? ""
        self.mainExecutablePath = selfPath
        self.bundlePath = WatchdogPaths.bundlePath(forExecutablePath: selfPath)
    }

    /// 守护循环主体。`while true` 里每跳：判定 → 更新状态 → 必要时拉起 → 睡到下一跳。
    func runForever() -> Never {
        var absentSince: Double?
        log("watchdog agent 启动 pid=\(ownPid) main=\(mainExecutablePath) bundle=\(bundlePath ?? "nil")")
        while true {
            tick(absentSince: &absentSince)
            usleep(UInt32(WatchdogConstants.tickInterval * 1_000_000))
        }
    }

    /// 单个 tick（抽出来便于对照单测 / 调试）。
    ///
    /// 状态文件**每跳都从磁盘重读**：主进程手动启动时会把 `state.json` 删掉（清零暂停 / 崩溃计数），
    /// 守护不能靠内存里的旧 `paused = true` 一直不拉起。
    func tick(now: Double = Date().timeIntervalSince1970, absentSince: inout Double?) {
        let state = WatchdogStore.readState(in: directory)
        let marker = WatchdogStore.readMarker(in: directory)
        let mainRunning = WatchdogProcessProbe.isRunning(
            executablePath: mainExecutablePath,
            excluding: ownPid,
            hintPid: marker?.pid
        )
        let evaluation = WatchdogPolicy.evaluate(
            now: now,
            mainRunning: mainRunning,
            marker: marker,
            state: state,
            absentSince: absentSince
        )
        absentSince = evaluation.absentSince
        if evaluation.state != state {
            do {
                try WatchdogStore.writeState(evaluation.state, in: directory)
            } catch {
                log("watchdog 写状态文件失败：\(error.localizedDescription)")
            }
        }
        switch evaluation.action {
        case .idle, .wait:
            break
        case .pause:
            log("watchdog: \(Int(WatchdogConstants.crashWindow)) 秒内异常退出 \(evaluation.state.abnormalExits.count) 次，暂停自动恢复（下次手动启动清零）")
        case .relaunch:
            if evaluation.removeMarker { WatchdogStore.removeMarker(in: directory) }
            if relaunchMainApp() {
                log("watchdog: 主进程异常退出（pid \(marker?.pid ?? 0)），已重新拉起（最近窗口内第 \(evaluation.state.abnormalExits.count) 次）")
            } else {
                // 拉起命令失败：把刚才的标记写回去，下一轮（宽限期后）重试（计入异常退出次数，达到上限同样会暂停）。
                if let marker {
                    _ = try? WatchdogStore.writeMarker(
                        pid: marker.pid,
                        startedAt: marker.startedAt,
                        version: marker.version,
                        in: directory
                    )
                }
                log("watchdog: 重新拉起主进程失败（open 非 0），稍后重试")
            }
        }
    }

    /// 用 LaunchServices（`open -g`，不抢焦点）冷启动主进程；传 `--watchdog-relaunch` 让新实例知道
    /// 自己是守护拉起的（不清零崩溃计数）。不走 shell 字符串拼接：`Process` 直接传参数数组。
    func relaunchMainApp() -> Bool {
        guard let bundlePath else {
            log("watchdog: 非 .app 包（\(mainExecutablePath)），不拉起")
            return false
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-g", bundlePath, "--args", WatchdogConstants.relaunchArgument]
        // `open` 会把调用方环境传给被拉起的 app：必须去掉守护自己的环境变量，
        // 否则新主进程会继承 `TREQUEST_WATCHDOG_AGENT=1` 又进守护模式（不建窗口、不写标记）。
        process.environment = ProcessInfo.processInfo.environment.filter {
            $0.key != WatchdogConstants.agentEnvironmentKey
        }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}

/// 进程探测（libproc）：查可执行路径、找同可执行路径的主进程。
enum WatchdogProcessProbe {
    /// `proc_pidpath`：进程可执行文件的真实路径（失败返回 nil）。
    static func executablePath(of pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    /// 是否有另一个「同可执行路径」的进程在跑（= 主进程自己的另一个实例）。
    /// 守护与主进程是同一个二进制、同一个路径 → 必须排除自己（`excludedPid`）；
    /// 调用方要判「另一个**主进程**」时用 `hintPid`（running 标记里的主进程 pid，先查那一个）——
    /// 见 `WatchdogController.applicationWillTerminate` 的更新交接判断。
    /// `hintPid` 让绝大多数跳只做 1 次 `proc_pidpath` 就能确认，避免每秒扫全进程表。
    static func isRunning(executablePath: String, excluding excludedPid: pid_t, hintPid: Int32? = nil) -> Bool {
        guard !executablePath.isEmpty else { return false }
        if let hintPid, hintPid > 0, hintPid != excludedPid, Self.executablePath(of: hintPid) == executablePath {
            return true
        }
        var capacity = 1024
        while capacity <= 65_536 {
            var pids = [pid_t](repeating: 0, count: capacity)
            let returned = proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size))
            guard returned > 0 else { return false }
            for pid in pids where pid > 0 && pid != excludedPid {
                if Self.executablePath(of: pid) == executablePath { return true }
            }
            // 返回值等于缓冲容量 → 可能被截断，翻倍重扫。
            if returned < capacity { return false }
            capacity *= 2
        }
        return false
    }
}
#endif
