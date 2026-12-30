import Foundation

/// 本地数据落盘权限：`.trequest/` 下的目录 **0700**、文件 **0600**（只给当前用户读）。
///
/// 适用范围（M2 / L3 安全加固）：
/// - 项目 `.trequest/`（history、cache、state.json 等，含历史里脱敏后的请求快照、响应缓存）；
/// - 响应体 / 请求体临时文件（`.trequest/cache/` 或系统临时目录的 `tRequest-response-cache/`、
///   `tRequest-request-body-cache/`）。
///
/// 所有函数都是**尽力而为的加固**：文件不存在 / 没权限 / 在只读卷上一律静默跳过，不抛错、不影响主流程。
/// 权限收紧只在「目录/文件已存在」时改，不会跟随符号链接改到别处（`hardenTree` 明确跳过符号链接）。
public enum SecureFilePermissions {
    /// 目录权限（rwx------）。
    public static let directoryMode: Int = 0o700
    /// 文件权限（rw-------）。
    public static let fileMode: Int = 0o600

    /// 把已存在目录的权限收紧到 0700；`createIfNeeded` 为 true 时不存在就按 0700 建出来。
    public static func hardenDirectory(_ url: URL, createIfNeeded: Bool = false) {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        if !fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard createIfNeeded else { return }
            try? fileManager.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: directoryMode]
            )
        }
        try? fileManager.setAttributes([.posixPermissions: directoryMode], ofItemAtPath: url.path)
    }

    /// 把已存在普通文件的权限收紧到 0600（文件不存在时什么都不做）。
    public static func hardenFile(_ url: URL) {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return }
        try? fileManager.setAttributes([.posixPermissions: fileMode], ofItemAtPath: url.path)
    }

    /// 递归收紧一棵目录树：目录 0700、普通文件 0600；符号链接一律跳过（不跟随、不改目标）。
    ///
    /// 用于「第一次 load 时修正已有 `.trequest` 的旧权限」（旧版本按 umask 建出来是 0755 / 0644）。
    /// - Parameters:
    ///   - url: 目录（不存在时什么都不做）。
    ///   - maxDepth: 最多向下几层（防手改成环 / 异常深的目录；`.trequest` 只有两层）。
    public static func hardenTree(_ url: URL, maxDepth: Int = 4) {
        hardenDirectory(url)
        guard maxDepth > 0 else { return }
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) else { return }
        for entry in entries {
            guard let type = (try? fileManager.attributesOfItem(atPath: entry.path))?[.type] as? FileAttributeType else { continue }
            switch type {
            case .typeDirectory:
                hardenDirectory(entry)
                hardenTree(entry, maxDepth: maxDepth - 1)
            case .typeRegular:
                hardenFile(entry)
            default:
                // 符号链接 / 设备 / 套接字：不碰。
                continue
            }
        }
    }

    /// 读取权限位（八进制，如 `0o600`）；读不到返回 nil（单测 / 诊断用）。
    public static func permissions(of url: URL) -> Int? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.posixPermissions] as? NSNumber)?.intValue
    }
}
