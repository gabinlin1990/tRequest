// store 变体（-D TREQUEST_STORE）：进程守护整块不编译（探测只在 direct 的守护 / 主进程退出判断里用）。
#if !TREQUEST_STORE
import Darwin
import Foundation
import AppWatchdog

/// 主进程探测里「排除 settings-helper 子进程」的那部分（direct 变体）。
///
/// 包（AppWatchdog）的 `WatchdogProcessProbe.isRunning` 只按可执行路径判「主进程在跑」；
/// tRequest 的 `--settings-helper` 子进程与主进程**同一个二进制、同一个可执行路径**（#99）——
/// 不排除它的话，「主进程崩了但设置窗还开着」会被误判成主进程还在、守护不拉起。
///
/// 这里保留 tRequest 原有的过滤逻辑（`sysctl KERN_PROCARGS2` 读命令行参数），
/// 包装进包可注入的 `WatchdogProcessProbing`（见 `TRequestWatchdog.probe`）。
enum TRequestWatchdogProbe {
    /// 候选进程是不是「主进程」：可执行路径相同，且命令行参数里**没有** helper 标志
    /// （`--settings-helper` 的进程是 settings-helper 子进程，不算主进程）。
    ///
    /// `arguments` 读不到（nil）时按主进程算（保守：宁可这次不拉起，也不在 helper 刚起的瞬间重复拉起）。
    static func isMainProcessCandidate(
        path: String?,
        expectedPath: String,
        arguments: [String]?,
        ignoringArgumentsContaining helperFlag: String?
    ) -> Bool {
        guard !expectedPath.isEmpty, path == expectedPath else { return false }
        if let helperFlag, let arguments, arguments.contains(helperFlag) { return false }
        return true
    }

    /// 进程的命令行参数（`sysctl KERN_PROCARGS2`）：同用户进程可读；读不到返回 nil。
    static func arguments(of pid: Int32) -> [String]? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size >= 4 else { return nil }
        var argc: Int32 = 0
        memcpy(&argc, buffer, 4)
        var index = 4
        // 跳过可执行路径（以 NUL 结尾），再跳过多余的 NUL。
        while index < size && buffer[index] != 0 { index += 1 }
        while index < size && buffer[index] == 0 { index += 1 }
        var out: [String] = []
        let count = Int(argc)
        guard count > 0, count < 4096 else { return out }
        for _ in 0..<count {
            let start = index
            while index < size && buffer[index] != 0 { index += 1 }
            if start < index, let arg = String(bytes: buffer[start..<index], encoding: .utf8) {
                out.append(arg)
            }
            index += 1
        }
        return out
    }

    /// 是否有另一个「同可执行路径」的**主进程**在跑（守护循环 / 主进程退出判断用）。
    /// 守护与主进程是同一个二进制、同一个路径 → 必须排除自己（`excludedPid`）；
    /// 调用方要判「另一个**主进程**」时用 `hintPid`（running 标记里的主进程 pid，先查那一个）。
    /// `hintPid` 让绝大多数跳只做 1 次 `proc_pidpath` 就能确认，避免每秒扫全进程表。
    ///
    /// `helperFlag`：命令行参数含这个字符串的进程不算主进程（`--settings-helper` 子进程）。
    static func isMainProcessRunning(
        executablePath: String,
        excluding excludedPid: Int32,
        hintPid: Int32? = nil,
        helperFlag: String
    ) -> Bool {
        guard !executablePath.isEmpty else { return false }
        if let hintPid, hintPid > 0, hintPid != excludedPid,
           AppWatchdog.WatchdogProcessProbe.executablePath(of: hintPid) == executablePath {
            let hintArguments = arguments(of: hintPid)
            if isMainProcessCandidate(path: executablePath, expectedPath: executablePath,
                                      arguments: hintArguments, ignoringArgumentsContaining: helperFlag) {
                return true
            }
        }
        var capacity = 1024
        while capacity <= 65_536 {
            var pids = [pid_t](repeating: 0, count: capacity)
            let returned = proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size))
            guard returned > 0 else { return false }
            for pid in pids where pid > 0 && pid != excludedPid {
                let path = AppWatchdog.WatchdogProcessProbe.executablePath(of: pid)
                guard path == executablePath else { continue }
                if isMainProcessCandidate(path: path, expectedPath: executablePath,
                                          arguments: arguments(of: pid),
                                          ignoringArgumentsContaining: helperFlag) {
                    return true
                }
            }
            // 返回值等于缓冲容量 → 可能被截断，翻倍重扫。
            if returned < capacity { return false }
            capacity *= 2
        }
        return false
    }
}
#endif
