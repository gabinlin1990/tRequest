// 基准测试辅助工具（供 scripts/bench.sh 编译到临时目录调用）。
//
// 子命令：
//   env                         环境信息（芯片/型号/系统/屏幕数/锁屏状态）
//   rusage <pid>                单次采样：footprint / RSS / CPU 秒
//   sample <pid> <ms> <step_ms> 连续采样：峰值 footprint、峰值 RSS、CPU 增量、CPU 峰值%
//   spawn <bin> [K=V ...]       posix_spawn（stdout/stderr 丢 /dev/null），打印 {"pid","ns"}
//   now-ns                      打印单调时钟纳秒
//   wait-window <pid> <timeout_ms> [--since-ns N] [--min-count K]
//                               轮询等窗口出现（AX 窗口数 / CGWindowList 取大者），打印 {"rt_ms",...}
//   windows <pid>               列出该进程屏幕上的窗口（调试）
//   ax-trust                    辅助功能是否已授权
//   ax-dump <pid> [maxDepth]    打印 AX 树（调试）
//   ax-window-titles <pid>      打印窗口标题
//   ax-menu <pid> <子串>        AX 菜单栏里找菜单项（AXMenuItem）并 AXPress
//   ax-press <pid> <文本>       在窗口里找标题/描述/值匹配的元素（任意角色）并 AXPress
//   ax-wait-text <pid> <文本> <timeout_ms> [--since-ns N] [--exact]
//                               轮询等某静态文本出现
//   ax-textarea-len <pid>       返回 AXTextArea 的最大文本长度
//   ax-wait-textarea-change <pid> <初始长度> <timeout_ms> [--since-ns N]
//                               轮询等某 AXTextArea 文本长度变化（Pretty 渲染完成）
//   ax-wait-textarea-count <pid> <count> <timeout_ms> [--since-ns N]
//                               轮询等 AXTextArea 数量等于 count（切到树状视图时 = 0，切回文本时 = 1）
//   ax-virtual-text <pid>       虚拟化响应文本表格（AXTable，identifier=virtual-response-text）的
//                               {count, rows, lines, hash, sig}（AXValue 签名 rows=…;lines=…;hash=…）
//   ax-wait-virtual-text-minrows <pid> <min_rows> <timeout_ms> [--since-ns N]
//                               等虚拟化表格出现且显示行数 ≥ min_rows（200KB Raw 渲染完成）
//   ax-wait-virtual-text-hash-change <pid> <初始 hash> <timeout_ms> [--since-ns N]
//                               等虚拟化表格签名哈希变化（切 Pretty 渲染完成）
//   ax-wait-virtual-text-count <pid> <count> <timeout_ms> [--since-ns N]
//                               等虚拟化表格数量等于 count（切到树状 = 0，切回文本 = 1）
//   ax-select <pid> <文本>      在侧栏（AXRow）里按静态文本选中一行（AXSelected=true；等价点选该请求）
//   ax-close-window <pid> <标题子串>
//                               关闭标题匹配的窗口（AXCloseButton → AXPress）
//   quit <pid> [timeout_ms]     正常退出（NSRunningApplication.terminate → 应用走 ⌘Q 的 applicationWillTerminate
//                               / atexit 清理路径，watchdog 删 running 标记 + 注销 LaunchAgent；SIGTERM 不会）
//   frontmost                   当前前台 App {"pid","bundleID","name"}
//   activate <pid>              把指定 pid 的 App 激活到前台
//
// 只读 + 针对自己启动的进程操作；不点击其它 App。
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

// MARK: - 基础

func nowNS() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

/// 短睡：本机 macOS 上长一点的 usleep 会被合并到 ~200ms，轮询一律用 500µs 自旋直到到点。
func sleepMS(_ ms: Int) {
    let target = nowNS() + UInt64(max(ms, 0)) * 1_000_000
    while nowNS() < target { usleep(500) }
}

func emit(_ obj: [String: Any]) {
    let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
}

func fail(_ msg: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("bench-helper: \(msg)\n".utf8))
    exit(code)
}

func round2(_ x: Double) -> Double { (x * 100).rounded() / 100 }
func round3(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }

// MARK: - 进程统计（proc_pid_rusage：phys_footprint 才是「活动监视器内存」口径）

struct ProcStat {
    let footprintBytes: UInt64
    let rssBytes: UInt64
    let cpuSeconds: Double
}

func procStat(_ pid: pid_t) -> ProcStat? {
    var info = rusage_info_v4()
    let rc = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
            proc_pid_rusage(pid, RUSAGE_INFO_V4, rebound)
        }
    }
    guard rc == 0 else { return nil }
    let cpu = (Double(info.ri_user_time) + Double(info.ri_system_time)) / 1_000_000_000.0
    return ProcStat(
        footprintBytes: UInt64(info.ri_phys_footprint),
        rssBytes: UInt64(info.ri_resident_size),
        cpuSeconds: cpu
    )
}

// MARK: - 窗口

struct WindowInfo {
    let width: Double
    let height: Double
    let layer: Int
    let x: Double
    let y: Double
}

func cgWindows(_ pid: pid_t) -> [WindowInfo] {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        return []
    }
    var out: [WindowInfo] = []
    for entry in list {
        guard let owner = entry[kCGWindowOwnerPID as String] as? Int, owner == Int(pid) else { continue }
        let layer = entry[kCGWindowLayer as String] as? Int ?? 0
        guard layer == 0 else { continue }
        var rect = CGRect.zero
        if let dict = entry[kCGWindowBounds as String] as? NSDictionary,
           let parsed = CGRect(dictionaryRepresentation: dict as CFDictionary) {
            rect = parsed
        }
        guard rect.width >= 120, rect.height >= 100 else { continue }
        out.append(WindowInfo(width: Double(rect.width), height: Double(rect.height), layer: layer, x: Double(rect.minX), y: Double(rect.minY)))
    }
    return out
}

// MARK: - AX

func axAttr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(el, name as CFString, &value)
    return err == .success ? value : nil
}

func axString(_ el: AXUIElement, _ name: String) -> String? {
    axAttr(el, name) as? String
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    (axAttr(el, kAXChildrenAttribute as String) as? [AXUIElement]) ?? []
}

func axRole(_ el: AXUIElement) -> String { axString(el, kAXRoleAttribute as String) ?? "" }

func axWindows(_ pid: pid_t) -> [AXUIElement] {
    let app = AXUIElementCreateApplication(pid)
    if let windows = axAttr(app, kAXWindowsAttribute as String) as? [AXUIElement] {
        return windows
    }
    return []
}

func axWindowTitles(_ pid: pid_t) -> [String] {
    axWindows(pid).map { axString($0, kAXTitleAttribute as String) ?? "" }
}

/// 深度优先遍历（限制深度与节点数，防环）。
@discardableResult
func walkAX(_ root: AXUIElement, maxDepth: Int = 14, maxNodes: Int = 6000, _ visit: (AXUIElement, Int) -> Bool) -> Bool {
    var visited = Set<UInt>()
    var count = 0
    func go(_ el: AXUIElement, _ depth: Int) -> Bool {
        if depth > maxDepth || count >= maxNodes { return false }
        let id = CFHash(el)
        if visited.contains(id) { return false }
        visited.insert(id)
        count += 1
        if visit(el, depth) { return true }
        for child in axChildren(el) {
            if go(child, depth + 1) { return true }
        }
        return false
    }
    return go(root, 0)
}

func appRoot(_ pid: pid_t) -> AXUIElement { AXUIElementCreateApplication(pid) }

func performPress(_ el: AXUIElement) -> AXError {
    AXUIElementPerformAction(el, kAXPressAction as CFString)
}

/// 在菜单栏里递归找 AXMenuItem。
func findMenuItem(_ pid: pid_t, match: (String) -> Bool) -> (element: AXUIElement, title: String, enabled: Bool)? {
    let app = appRoot(pid)
    guard let barAny = axAttr(app, kAXMenuBarAttribute as String) else { return nil }
    let bar = barAny as! AXUIElement
    var found: (AXUIElement, String, Bool)?
    walkAX(bar, maxDepth: 10, maxNodes: 4000) { el, _ in
        guard axRole(el) == "AXMenuItem" else { return false }
        let title = axString(el, kAXTitleAttribute as String) ?? ""
        guard !title.isEmpty, match(title) else { return false }
        let enabled = (axAttr(el, kAXEnabledAttribute as String) as? Bool) ?? true
        found = (el, title, enabled)
        return true
    }
    return found
}

func describe(_ el: AXUIElement) -> [String: Any] {
    var out: [String: Any] = ["role": axRole(el)]
    if let t = axString(el, kAXTitleAttribute as String), !t.isEmpty { out["title"] = t }
    if let d = axString(el, kAXDescriptionAttribute as String), !d.isEmpty { out["desc"] = d }
    if let h = axString(el, kAXHelpAttribute as String), !h.isEmpty { out["help"] = String(h.prefix(120)) }
    if let v = axString(el, kAXValueAttribute as String), !v.isEmpty { out["value"] = String(v.prefix(120)) }
    if let id = axString(el, kAXIdentifierAttribute as String), !id.isEmpty { out["identifier"] = id }
    return out
}

/// 找窗口内可交互元素：title / description / value / help 完全匹配（或包含）。
func findElement(_ pid: pid_t, text: String, exact: Bool = true) -> AXUIElement? {
    var found: AXUIElement?
    for window in axWindows(pid) {
        walkAX(window, maxDepth: 14, maxNodes: 6000) { el, _ in
            let role = axRole(el)
            var candidates = [
                axString(el, kAXTitleAttribute as String),
                axString(el, kAXDescriptionAttribute as String),
                axString(el, kAXHelpAttribute as String),
            ].compactMap { $0 }
            // 大文本区（AXTextArea/AXTextField）的 AXValue 可能几百 KB，按标题找按钮时不要去读它。
            if role != "AXTextArea", role != "AXTextField" {
                if let v = axString(el, kAXValueAttribute as String) { candidates.append(v) }
            }
            let hit = candidates.contains { c in
                exact ? (c == text) : c.contains(text)
            }
            if hit {
                // 优先带 AXPress 动作的元素
                var actions: CFArray?
                if AXUIElementCopyActionNames(el, &actions) == .success,
                   let list = actions as? [String], list.contains("AXPress") {
                    found = el
                    return true
                }
                if found == nil { found = el }
            }
            return false
        }
        if found != nil {
            var actions: CFArray?
            if let f = found, AXUIElementCopyActionNames(f, &actions) == .success,
               let list = actions as? [String], list.contains("AXPress") {
                return f
            }
        }
    }
    return found
}

func textAreaMaxLength(_ pid: pid_t) -> (maxLen: Int, count: Int) {
    var maxLen = 0
    var count = 0
    let app = appRoot(pid)
    walkAX(app, maxDepth: 14, maxNodes: 6000) { el, _ in
        guard axRole(el) == "AXTextArea" else { return false }
        let v = axString(el, kAXValueAttribute as String) ?? ""
        count += 1
        maxLen = max(maxLen, v.utf16.count)
        return false
    }
    return (maxLen, count)
}

/// 最大 AXTextArea 的长度 + 内容 FNV-1a 哈希（用于「文本内容变了」的等待；默认渲染上限下 Raw 与 Pretty 长度相同）。
func textAreaMaxLenAndHash(_ pid: pid_t) -> (maxLen: Int, count: Int, hash: UInt64) {
    var maxLen = 0
    var count = 0
    var hash: UInt64 = 0
    let app = appRoot(pid)
    walkAX(app, maxDepth: 14, maxNodes: 6000) { el, _ in
        guard axRole(el) == "AXTextArea" else { return false }
        let v = axString(el, kAXValueAttribute as String) ?? ""
        count += 1
        let len = v.utf16.count
        if len > maxLen || (len == maxLen && len > 0 && hash == 0) {
            maxLen = len
            var h: UInt64 = 0xcbf29ce484222325
            for u in v.utf16 {
                h = (h ^ UInt64(u)) &* 0x100000001b3
            }
            hash = h
        }
        return false
    }
    return (maxLen, count, hash)
}

/// 虚拟化响应文本表格（`VirtualTextTableView`，AXIdentifier = `virtual-response-text`）的渲染签名：
/// AXValue = `rows=<显示行数>;lines=<逻辑行数>;hash=<FNV-1a>`。
func virtualTextInfo(_ pid: pid_t) -> (count: Int, rows: Int, lines: Int, hash: UInt64, signature: String) {
    var count = 0
    var maxRows = 0
    var maxLines = 0
    var hash: UInt64 = 0
    var signature = ""
    let app = appRoot(pid)
    walkAX(app, maxDepth: 16, maxNodes: 12000) { el, _ in
        guard axString(el, kAXIdentifierAttribute as String) == "virtual-response-text" else { return false }
        let value = axString(el, kAXValueAttribute as String) ?? axString(el, kAXDescriptionAttribute as String) ?? ""
        count += 1
        if signature.isEmpty || value.count > signature.count { signature = value }
        for part in value.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            switch kv[0] {
            case "rows": maxRows = max(maxRows, Int(kv[1]) ?? 0)
            case "lines": maxLines = max(maxLines, Int(kv[1]) ?? 0)
            case "hash": hash = UInt64(kv[1]) ?? hash
            default: break
            }
        }
        return true
    }
    return (count, maxRows, maxLines, hash, signature)
}

func parseOption(_ args: [String], _ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

// MARK: - 主入口

let argv = Array(CommandLine.arguments.dropFirst())
guard let command = argv.first else { fail("missing command") }
let rest = Array(argv.dropFirst())

switch command {
case "now-ns":
    print(nowNS())

case "env":
    func sysctlString(_ key: String) -> String {
        var size = 0
        if sysctlbyname(key, nil, &size, nil, 0) != 0 || size == 0 { return "" }
        var buf = [CChar](repeating: 0, count: size)
        if sysctlbyname(key, &buf, &size, nil, 0) != 0 { return "" }
        return String(cString: buf)
    }
    let os = ProcessInfo.processInfo.operatingSystemVersion
    var locked = false
    if let dict = CGSessionCopyCurrentDictionary() as? [String: Any] {
        locked = (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }
    emit([
        "chip": sysctlString("machdep.cpu.brand_string"),
        "model": sysctlString("hw.model"),
        "osVersion": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
        "arch": sysctlString("hw.machine"),
        "screens": NSScreen.screens.count,
        "screenSizes": NSScreen.screens.map { "\(Int($0.frame.width))x\(Int($0.frame.height))" },
        "screenLocked": locked,
        "axTrusted": AXIsProcessTrusted(),
        "memoryBytes": ProcessInfo.processInfo.physicalMemory,
    ])

case "rusage":
    guard let pid = rest.first.flatMap({ Int32($0) }) else { fail("usage: rusage <pid>") }
    guard let stat = procStat(pid) else { fail("proc_pid_rusage failed for \(pid)") }
    emit([
        "footprint_bytes": stat.footprintBytes,
        "rss_bytes": stat.rssBytes,
        "cpu_s": round3(stat.cpuSeconds),
    ])

case "sample":
    guard rest.count >= 3, let pid = Int32(rest[0]), let durationMs = Int(rest[1]), let stepMs = Int(rest[2]) else {
        fail("usage: sample <pid> <ms> <step_ms>")
    }
    let start = nowNS()
    let deadline = start + UInt64(durationMs) * 1_000_000
    var samples: [[String: Any]] = []
    var peakFootprint: UInt64 = 0
    var peakRSS: UInt64 = 0
    var firstFootprint: UInt64 = 0
    var lastFootprint: UInt64 = 0
    var peakCPUPct = 0.0
    var firstCPU: Double?
    var lastCPU: Double?
    var prevCPU: Double?
    var prevNS: UInt64 = start
    while true {
        let t = nowNS()
        guard let stat = procStat(pid) else { break }
        if firstCPU == nil { firstCPU = stat.cpuSeconds }
        if firstFootprint == 0 { firstFootprint = stat.footprintBytes }
        lastFootprint = stat.footprintBytes
        lastCPU = stat.cpuSeconds
        peakFootprint = max(peakFootprint, stat.footprintBytes)
        peakRSS = max(peakRSS, stat.rssBytes)
        if let pc = prevCPU {
            let dt = Double(t - prevNS) / 1_000_000_000.0
            if dt > 0 {
                let pct = (stat.cpuSeconds - pc) / dt * 100.0
                if pct > peakCPUPct { peakCPUPct = pct }
            }
        }
        prevCPU = stat.cpuSeconds
        prevNS = t
        let tMs = Double(t - start) / 1_000_000.0
        samples.append([
            "t_ms": Int(tMs.rounded()),
            "footprint_mb": round2(Double(stat.footprintBytes) / 1_048_576.0),
            "rss_mb": round2(Double(stat.rssBytes) / 1_048_576.0),
            "cpu_s": round3(stat.cpuSeconds),
        ])
        if t >= deadline { break }
        let sleepNS = UInt64(stepMs) * 1_000_000
        let target = t + sleepNS
        while nowNS() < target { usleep(500) }
    }
    let cpuDelta = (firstCPU != nil && lastCPU != nil) ? (lastCPU! - firstCPU!) : 0
    emit([
        "n": samples.count,
        "duration_ms": Int(Double(nowNS() - start) / 1_000_000.0),
        "peak_footprint_bytes": peakFootprint,
        "peak_rss_bytes": peakRSS,
        "first_footprint_bytes": firstFootprint,
        "last_footprint_bytes": lastFootprint,
        "peak_footprint_mb": round2(Double(peakFootprint) / 1_048_576.0),
        "peak_rss_mb": round2(Double(peakRSS) / 1_048_576.0),
        "cpu_delta_s": round3(cpuDelta),
        "cpu_peak_pct": round2(peakCPUPct),
        "samples": samples,
    ])

case "spawn":
    guard let binary = rest.first else { fail("usage: spawn <binary> [argv ...] [--env KEY=VALUE ...]") }
    var environment = ProcessInfo.processInfo.environment
    environment.removeValue(forKey: "TREQUEST_PROJECT_PATH")
    var childArgs: [String] = [binary]
    var i = 1
    while i < rest.count {
        let token = rest[i]
        if token == "--env" {
            if i + 1 < rest.count {
                let kv = rest[i + 1]
                if let eq = kv.firstIndex(of: "=") {
                    environment[String(kv[..<eq])] = String(kv[kv.index(after: eq)...])
                }
                i += 2
                continue
            }
            i += 1
            continue
        }
        childArgs.append(token)
        i += 1
    }
    let envStrings = environment.map { "\($0.key)=\($0.value)" }
    let cEnv = envStrings.map { strdup($0) } + [nil]
    let cArgv = childArgs.map { strdup($0) } + [nil]
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
    var pid: pid_t = 0
    let startNS = nowNS()
    let rc = posix_spawn(&pid, binary, &actions, nil, cArgv, cEnv)
    posix_spawn_file_actions_destroy(&actions)
    if rc != 0 { fail("posix_spawn failed: \(rc)") }
    emit(["pid": Int(pid), "ns": String(startNS)])

case "run-timed":
    // 短命进程计时：run-timed <stdout_file> <step_ms> <timeout_ms> <binary> [argv ...]
    // 子进程 stdout/stderr 写到 stdout_file；主循环轮询探测 footprint/RSS/CPU，退出即返回精确墙钟。
    guard rest.count >= 4, let stepMs = Int(rest[1]), let timeoutMs = Int(rest[2]) else {
        fail("usage: run-timed <stdout_file> <step_ms> <timeout_ms> <binary> [argv ...]")
    }
    let outPath = rest[0]
    let childArgs = Array(rest[3...])
    let cArgv = childArgs.map { strdup($0) } + [nil]
    let envStrings = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
    let cEnv = envStrings.map { strdup($0) } + [nil]
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawn_file_actions_addopen(&actions, 1, outPath, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    posix_spawn_file_actions_addopen(&actions, 2, outPath, O_WRONLY | O_CREAT | O_APPEND, 0o644)
    var pid: pid_t = 0
    let start = nowNS()
    let rc = posix_spawn(&pid, childArgs[0], &actions, nil, cArgv, cEnv)
    posix_spawn_file_actions_destroy(&actions)
    if rc != 0 { fail("posix_spawn failed: \(rc)") }
    var trace: [[String: Any]] = []
    var peakFootprint: UInt64 = 0
    var peakRSS: UInt64 = 0
    var firstCPU: Double?
    var lastCPU: Double?
    var status: Int32 = 0
    var exitCode: Int32 = -1
    var timedOut = false
    var endNS = start
    while true {
        let w = waitpid(pid, &status, WNOHANG)
        if w == pid {
            endNS = nowNS()
            if (status & 0x7f) == 0 { exitCode = (status >> 8) & 0xff } else { exitCode = -((status & 0x7f)) }
            break
        }
        let t = nowNS()
        if let stat = procStat(pid) {
            if firstCPU == nil { firstCPU = stat.cpuSeconds }
            lastCPU = stat.cpuSeconds
            peakFootprint = max(peakFootprint, stat.footprintBytes)
            peakRSS = max(peakRSS, stat.rssBytes)
            trace.append([
                "t_ms": Int(Double(t - start) / 1_000_000.0),
                "footprint_mb": round2(Double(stat.footprintBytes) / 1_048_576.0),
                "rss_mb": round2(Double(stat.rssBytes) / 1_048_576.0),
            ])
        }
        if t - start > UInt64(timeoutMs) * 1_000_000 {
            timedOut = true
            kill(pid, SIGKILL)
            _ = waitpid(pid, &status, 0)
            endNS = nowNS()
            exitCode = -9
            break
        }
        sleepMS(stepMs)
    }
    let cpuDelta = (firstCPU != nil && lastCPU != nil) ? (lastCPU! - firstCPU!) : 0
    emit([
        "exit_code": Int(exitCode),
        "timed_out": timedOut,
        "rt_ms": Int((Double(endNS - start) / 1_000_000.0).rounded()),
        "peak_footprint_bytes": peakFootprint,
        "peak_footprint_mb": round2(Double(peakFootprint) / 1_048_576.0),
        "peak_rss_mb": round2(Double(peakRSS) / 1_048_576.0),
        "cpu_delta_s": round3(cpuDelta),
        "n_samples": trace.count,
        "trace": trace,
    ])

case "wait-window":
    guard rest.count >= 2, let pid = Int32(rest[0]), let timeoutMs = Int(rest[1]) else {
        fail("usage: wait-window <pid> <timeout_ms> [--since-ns N] [--min-count K]")
    }
    let sinceNS = UInt64(parseOption(rest, "--since-ns") ?? "") ?? nowNS()
    let minCount = Int(parseOption(rest, "--min-count") ?? "") ?? 1
    let deadline = nowNS() + UInt64(timeoutMs) * 1_000_000
    var matched = false
    var axCount = 0
    var cgCount = 0
    while nowNS() < deadline {
        axCount = axWindows(pid).count
        cgCount = cgWindows(pid).count
        if max(axCount, cgCount) >= minCount { matched = true; break }
        sleepMS(10)
    }
    let elapsed = Double(nowNS() - sinceNS) / 1_000_000.0
    emit([
        "matched": matched,
        "rt_ms": Int(elapsed.rounded()),
        "ax_windows": axCount,
        "cg_windows": cgCount,
        "titles": axWindowTitles(pid),
    ])

case "windows":
    guard let pid = rest.first.flatMap({ Int32($0) }) else { fail("usage: windows <pid>") }
    let cg = cgWindows(pid).map { ["w": $0.width, "h": $0.height, "x": $0.x, "y": $0.y] as [String: Any] }
    emit(["cg": cg, "titles": axWindowTitles(pid)])

case "ax-trust":
    print(AXIsProcessTrusted() ? "true" : "false")

case "ax-dump":
    guard let pid = rest.first.flatMap({ Int32($0) }) else { fail("usage: ax-dump <pid> [maxDepth]") }
    let maxDepth = rest.count > 1 ? (Int(rest[1]) ?? 10) : 10
    let app = appRoot(pid)
    for window in axWindows(pid) {
        walkAX(window, maxDepth: maxDepth, maxNodes: 4000) { el, depth in
            let indent = String(repeating: "  ", count: depth)
            let info = describe(el)
            let parts = info.keys.sorted().map { "\($0)=\(info[$0]!)" }.joined(separator: " | ")
            print("\(indent)\(parts)")
            return false
        }
    }

case "ax-window-titles":
    guard let pid = rest.first.flatMap({ Int32($0) }) else { fail("usage: ax-window-titles <pid>") }
    emit(["titles": axWindowTitles(pid)])

case "ax-menu":
    guard rest.count >= 2, let pid = Int32(rest[0]) else { fail("usage: ax-menu <pid> <title substring>") }
    let target = rest[1]
    guard let hit = findMenuItem(pid, match: { $0 == target }) ?? findMenuItem(pid, match: { $0.contains(target) }) else {
        var available: [String] = []
        let app = appRoot(pid)
        if let barAny = axAttr(app, kAXMenuBarAttribute as String) {
            let bar = barAny as! AXUIElement
            walkAX(bar, maxDepth: 10, maxNodes: 4000) { el, _ in
                if axRole(el) == "AXMenuItem", let t = axString(el, kAXTitleAttribute as String), !t.isEmpty { available.append(t) }
                return false
            }
        }
        fail("menu item not found: \(target). available: \(available.prefix(60).joined(separator: " / "))")
    }
    let pressedNS = nowNS()
    let err = performPress(hit.element)
    emit(["found": true, "pressed": err == .success, "error": Int(err.rawValue), "title": hit.title, "enabled": hit.enabled, "pressed_ns": String(pressedNS)])

case "ax-press":
    guard rest.count >= 2, let pid = Int32(rest[0]) else { fail("usage: ax-press <pid> <text> [--contains]") }
    let target = rest[1]
    let exact = !rest.contains("--contains")
    guard let el = findElement(pid, text: target, exact: exact) else {
        fail("element not found: \(target)")
    }
    let pressedNS = nowNS()
    let err = performPress(el)
    var info = describe(el)
    info["pressed"] = err == .success
    info["error"] = Int(err.rawValue)
    info["pressed_ns"] = String(pressedNS)
    emit(info)

case "ax-wait-text":
    guard rest.count >= 3, let pid = Int32(rest[0]), let timeoutMs = Int(rest[2]) else {
        fail("usage: ax-wait-text <pid> <text> <timeout_ms> [--exact] [--since-ns N]")
    }
    let target = rest[1]
    let exact = rest.contains("--exact")
    let sinceNS = UInt64(parseOption(rest, "--since-ns") ?? "") ?? nowNS()
    let deadline = nowNS() + UInt64(timeoutMs) * 1_000_000
    var matched = false
    while nowNS() < deadline {
        for window in axWindows(pid) {
            walkAX(window, maxDepth: 14, maxNodes: 6000) { el, _ in
                guard axRole(el) == "AXStaticText" else { return false }
                let v = axString(el, kAXValueAttribute as String) ?? axString(el, kAXTitleAttribute as String) ?? ""
                if exact ? (v == target) : v.contains(target) { matched = true; return true }
                return false
            }
            if matched { break }
        }
        if matched { break }
        sleepMS(20)
    }
    emit(["matched": matched, "rt_ms": Int((Double(nowNS() - sinceNS) / 1_000_000.0).rounded())])

case "ax-textarea-len":
    guard let pid = rest.first.flatMap({ Int32($0) }) else { fail("usage: ax-textarea-len <pid>") }
    let r = textAreaMaxLength(pid)
    emit(["max_len": r.maxLen, "count": r.count])

case "ax-wait-textarea-change":
    guard rest.count >= 3, let pid = Int32(rest[0]), let initialLen = Int(rest[1]), let timeoutMs = Int(rest[2]) else {
        fail("usage: ax-wait-textarea-change <pid> <initial_len> <timeout_ms> [--since-ns N]")
    }
    let sinceNS = UInt64(parseOption(rest, "--since-ns") ?? "") ?? nowNS()
    let deadline = nowNS() + UInt64(timeoutMs) * 1_000_000
    var matched = false
    var newLen = initialLen
    while nowNS() < deadline {
        let r = textAreaMaxLength(pid)
        newLen = r.maxLen
        if newLen != initialLen && newLen > 0 { matched = true; break }
        sleepMS(30)
    }
    emit(["matched": matched, "rt_ms": Int((Double(nowNS() - sinceNS) / 1_000_000.0).rounded()), "new_len": newLen])

case "ax-textarea-hash":
    guard let pid = rest.first.flatMap({ Int32($0) }) else { fail("usage: ax-textarea-hash <pid>") }
    let r = textAreaMaxLenAndHash(pid)
    emit(["hash": String(r.hash), "max_len": r.maxLen, "count": r.count])

case "ax-wait-textarea-hash-change":
    guard rest.count >= 4, let pid = Int32(rest[0]), let initialHash = UInt64(rest[1]), let timeoutMs = Int(rest[3]) else {
        fail("usage: ax-wait-textarea-hash-change <pid> <initial_hash> <try_len_unused> <timeout_ms> [--since-ns N]")
    }
    let sinceNS = UInt64(parseOption(rest, "--since-ns") ?? "") ?? nowNS()
    let deadline = nowNS() + UInt64(timeoutMs) * 1_000_000
    var matched = false
    var newLen = 0
    var newHash: UInt64 = initialHash
    while nowNS() < deadline {
        let r = textAreaMaxLenAndHash(pid)
        newLen = r.maxLen
        newHash = r.hash
        if newHash != initialHash && newLen > 0 { matched = true; break }
        sleepMS(30)
    }
    emit(["matched": matched, "rt_ms": Int((Double(nowNS() - sinceNS) / 1_000_000.0).rounded()),
          "new_len": newLen, "new_hash": String(newHash)])

case "ax-wait-textarea-minlen":
    guard rest.count >= 3, let pid = Int32(rest[0]), let minLen = Int(rest[1]), let timeoutMs = Int(rest[2]) else {
        fail("usage: ax-wait-textarea-minlen <pid> <min_len> <timeout_ms> [--since-ns N]")
    }
    let sinceNS = UInt64(parseOption(rest, "--since-ns") ?? "") ?? nowNS()
    let deadline = nowNS() + UInt64(timeoutMs) * 1_000_000
    var matched = false
    var newLen = 0
    while nowNS() < deadline {
        let r = textAreaMaxLength(pid)
        newLen = r.maxLen
        if newLen >= minLen { matched = true; break }
        sleepMS(50)
    }
    emit(["matched": matched, "rt_ms": Int((Double(nowNS() - sinceNS) / 1_000_000.0).rounded()), "max_len": newLen])

case "ax-wait-textarea-count":
    // 等窗口里 AXTextArea 的数量等于 count（树状视图没有 AXTextArea → 0；切回 Raw / Pretty → 1）。
    guard rest.count >= 3, let pid = Int32(rest[0]), let expected = Int(rest[1]), let timeoutMs = Int(rest[2]) else {
        fail("usage: ax-wait-textarea-count <pid> <count> <timeout_ms> [--since-ns N]")
    }
    let sinceNS = UInt64(parseOption(rest, "--since-ns") ?? "") ?? nowNS()
    let deadline = nowNS() + UInt64(timeoutMs) * 1_000_000
    var matched = false
    var current = 0
    while nowNS() < deadline {
        current = textAreaMaxLength(pid).count
        if current == expected { matched = true; break }
        sleepMS(30)
    }
    emit(["matched": matched, "rt_ms": Int((Double(nowNS() - sinceNS) / 1_000_000.0).rounded()), "count": current])

case "ax-virtual-text":
    guard let pid = rest.first.flatMap({ Int32($0) }) else { fail("usage: ax-virtual-text <pid>") }
    let info = virtualTextInfo(pid)
    emit(["count": info.count, "rows": info.rows, "lines": info.lines, "hash": String(info.hash), "sig": info.signature])

case "ax-wait-virtual-text-minrows":
    guard rest.count >= 3, let pid = Int32(rest[0]), let minRows = Int(rest[1]), let timeoutMs = Int(rest[2]) else {
        fail("usage: ax-wait-virtual-text-minrows <pid> <min_rows> <timeout_ms> [--since-ns N]")
    }
    let sinceNS = UInt64(parseOption(rest, "--since-ns") ?? "") ?? nowNS()
    let deadline = nowNS() + UInt64(timeoutMs) * 1_000_000
    var matched = false
    var rows = 0
    var hash: UInt64 = 0
    var count = 0
    while nowNS() < deadline {
        let info = virtualTextInfo(pid)
        count = info.count
        rows = info.rows
        hash = info.hash
        if info.count >= 1, info.rows >= minRows { matched = true; break }
        sleepMS(30)
    }
    emit(["matched": matched, "rt_ms": Int((Double(nowNS() - sinceNS) / 1_000_000.0).rounded()), "count": count, "rows": rows, "hash": String(hash)])

case "ax-wait-virtual-text-hash-change":
    guard rest.count >= 4, let pid = Int32(rest[0]), let initialHash = UInt64(rest[1]), let timeoutMs = Int(rest[3]) else {
        fail("usage: ax-wait-virtual-text-hash-change <pid> <initial_hash> <unused> <timeout_ms> [--since-ns N]")
    }
    let sinceNS = UInt64(parseOption(rest, "--since-ns") ?? "") ?? nowNS()
    let deadline = nowNS() + UInt64(timeoutMs) * 1_000_000
    var matched = false
    var newRows = 0
    var newHash: UInt64 = 0
    var count = 0
    while nowNS() < deadline {
        let info = virtualTextInfo(pid)
        count = info.count
        newRows = info.rows
        newHash = info.hash
        if info.count >= 1, info.hash != 0, info.hash != initialHash { matched = true; break }
        sleepMS(30)
    }
    emit(["matched": matched, "rt_ms": Int((Double(nowNS() - sinceNS) / 1_000_000.0).rounded()), "count": count, "new_rows": newRows, "new_hash": String(newHash)])

case "ax-wait-virtual-text-count":
    guard rest.count >= 3, let pid = Int32(rest[0]), let expected = Int(rest[1]), let timeoutMs = Int(rest[2]) else {
        fail("usage: ax-wait-virtual-text-count <pid> <count> <timeout_ms> [--since-ns N]")
    }
    let sinceNS = UInt64(parseOption(rest, "--since-ns") ?? "") ?? nowNS()
    let deadline = nowNS() + UInt64(timeoutMs) * 1_000_000
    var matched = false
    var current = 0
    while nowNS() < deadline {
        current = virtualTextInfo(pid).count
        if current == expected { matched = true; break }
        sleepMS(30)
    }
    emit(["matched": matched, "rt_ms": Int((Double(nowNS() - sinceNS) / 1_000_000.0).rounded()), "count": current])

case "ax-select":
    // 侧栏 List 的行是 AXRow；把某一行的 AXSelected 设为 true 等价于点击选中该行（AppModel 走同一套选区回调：
    // 载入草稿、清掉当前响应）。只用于 bench 自己启动的实例。
    guard rest.count >= 2, let pid = Int32(rest[0]) else { fail("usage: ax-select <pid> <text>") }
    let target = rest[1]
    var found: (row: AXUIElement, texts: [String])?
    walkAX(appRoot(pid), maxDepth: 16, maxNodes: 12000) { el, _ in
        guard axRole(el) == "AXRow" else { return false }
        var texts: [String] = []
        walkAX(el, maxDepth: 6, maxNodes: 200) { child, _ in
            if axRole(child) == "AXStaticText", let v = axString(child, kAXValueAttribute as String) {
                texts.append(v)
            }
            return false
        }
        if texts.contains(target) {
            found = (el, texts)
            return true
        }
        return false
    }
    guard let hit = found else { fail("row not found: \(target)") }
    let err = AXUIElementSetAttributeValue(hit.row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
    let nowSelected = (axAttr(hit.row, kAXSelectedAttribute as String) as? Bool) ?? false
    emit([
        "selected": err == .success,
        "error": Int(err.rawValue),
        "now_selected": nowSelected,
        "texts": hit.texts,
    ])

case "ax-wait-window-count":
    guard rest.count >= 3, let pid = Int32(rest[0]), let expected = Int(rest[1]), let timeoutMs = Int(rest[2]) else {
        fail("usage: ax-wait-window-count <pid> <count> <timeout_ms>")
    }
    let deadline = nowNS() + UInt64(timeoutMs) * 1_000_000
    var matched = false
    var current = 0
    while nowNS() < deadline {
        current = axWindows(pid).count
        if current == expected { matched = true; break }
        sleepMS(30)
    }
    emit(["matched": matched, "count": current, "titles": axWindowTitles(pid)])

case "ax-close-window":
    guard rest.count >= 2, let pid = Int32(rest[0]) else { fail("usage: ax-close-window <pid> <title substring>") }
    let target = rest[1]
    let windows = axWindows(pid)
    guard let win = windows.first(where: { (axString($0, kAXTitleAttribute as String) ?? "").contains(target) }) else {
        fail("window not found: \(target); titles: \(axWindowTitles(pid))")
    }
    guard let closeAny = axAttr(win, kAXCloseButtonAttribute as String) else {
        fail("no AXCloseButton on window \(target)")
    }
    let err = performPress(closeAny as! AXUIElement)
    emit(["closed": err == .success, "error": Int(err.rawValue)])

case "quit":
    // 正常退出（等价用户点 ⌘Q / 菜单退出）：terminate() 发 quit Apple Event → applicationWillTerminate + atexit。
    // 不要用 SIGTERM 收 bench 的 app：SIGTERM 不跑 willTerminate / atexit，direct 变体的 watchdog 会看到
    // running 标记残留并把 app 在 3 秒后重新拉起（还会把 SIGTERM 计成异常退出）。
    guard rest.count >= 1, let pid = Int32(rest[0]) else { fail("usage: quit <pid> [timeout_ms]") }
    let timeoutMs = rest.count >= 2 ? (Int(rest[1]) ?? 5000) : 5000
    let start = nowNS()
    guard let running = NSRunningApplication(processIdentifier: pid) else {
        fail("no NSRunningApplication for pid \(pid)")
    }
    let sent = running.terminate()
    let deadline = start + UInt64(timeoutMs) * 1_000_000
    var gone = false
    while nowNS() < deadline {
        if kill(pid, 0) != 0 { gone = true; break }
        sleepMS(20)
    }
    emit([
        "sent": sent,
        "gone": gone,
        "still_running": !gone,
        "rt_ms": Int((Double(nowNS() - start) / 1_000_000.0).rounded()),
    ])

case "frontmost":
    let app = NSWorkspace.shared.frontmostApplication
    emit([
        "pid": Int(app?.processIdentifier ?? -1),
        "bundleID": app?.bundleIdentifier ?? "",
        "name": app?.localizedName ?? "",
    ])

case "activate":
    guard let pid = rest.first.flatMap({ Int32($0) }) else { fail("usage: activate <pid>") }
    let ok = NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateIgnoringOtherApps]) ?? false
    emit(["ok": ok])

default:
    fail("unknown command: \(command)")
}
