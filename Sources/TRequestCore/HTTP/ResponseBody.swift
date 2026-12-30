import Foundation

/// 响应体：落盘文件 + 字节数，按需读取（前缀 / 范围）。
///
/// 设计约束（见 `docs/MEMORY.md` §3.1 R1 / R2 / R8）：
/// - 响应体不常驻内存：`HTTPClient` 流式写到一个临时文件，这里只持「文件 URL + 字节数」；
/// - 读取按需：查看器 / 历史预览 / 分类都只读需要的字节范围（`readPrefix` / `readRange`）；
/// - 生命周期：默认 `ownsFile = true`，`deinit` 时删除临时文件；`HTTPResponse` 被新响应替换后自动清理旧文件；
/// - 清理策略（三层）：
///   1. 每个响应独占一个文件（`response-<uuid>.body`），对象释放即删；
///   2. 每次使用缓存目录时扫一遍，删掉超过 `staleFileMaxAge`（24 小时）的遗留文件（上次崩溃 / 强退残留）；
///   3. 取消 / 超时 / 网络错误 / 写盘失败时 `HTTPClient` 立即删除写了一半的文件。
public final class ResponseBody: @unchecked Sendable {
    /// 系统临时目录下的默认缓存目录名（没有项目目录时用）。
    public static let defaultCacheDirectoryName = "tRequest-response-cache"
    /// 遗留文件的最长保留时间（秒）。
    public static let staleFileMaxAge: TimeInterval = 24 * 60 * 60

    private static let directoryLock = NSLock()
    private static var preparedDirectories: Set<String> = []

    /// 落盘文件位置。
    public let fileURL: URL
    /// 响应体字节数（完整文件长度）。
    public let byteCount: Int
    /// 是否由本对象负责删除文件（从外部已有文件构造时可设 false）。
    private let ownsFile: Bool

    private let stateLock = NSLock()
    private var deleted = false
    private var bytesRead = 0

    /// 用已有文件构造；`byteCount` 为 nil 时读文件属性。
    public init(fileURL: URL, byteCount: Int? = nil, ownsFile: Bool = true) {
        self.fileURL = fileURL
        if let byteCount {
            self.byteCount = max(byteCount, 0)
        } else {
            let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
            self.byteCount = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        }
        self.ownsFile = ownsFile
    }

    /// 把一段字节写到临时文件（测试 / 小响应内部用）。文件归这个对象所有，释放即删。
    public convenience init(data: Data, directory: URL? = nil) throws {
        let dir = directory ?? ResponseBody.defaultDirectory()
        ResponseBody.prepareCacheDirectory(dir)
        let url = ResponseBody.makeTemporaryFileURL(in: dir)
        try data.write(to: url, options: .atomic)
        // L3：响应体可能含 token / 隐私数据：文件 0600。
        SecureFilePermissions.hardenFile(url)
        self.init(fileURL: url, byteCount: data.count, ownsFile: true)
    }

    deinit {
        if ownsFile { deleteFile() }
    }

    // MARK: - 目录与清理

    /// 系统临时目录下的默认缓存目录。
    public static func defaultDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(defaultCacheDirectoryName, isDirectory: true)
    }

    /// 生成一个唯一的响应体临时文件路径（不创建文件）。
    public static func makeTemporaryFileURL(in directory: URL, prefix: String = "response") -> URL {
        directory.appendingPathComponent("\(prefix)-\(UUID().uuidString).body")
    }

    /// 确保缓存目录存在（**0700**，L3：响应体 / 请求体缓存只给当前用户读）+ 清理过期遗留文件（每个目录每进程只扫一次）。
    public static func prepareCacheDirectory(_ directory: URL) {
        let path = directory.standardizedFileURL.path
        directoryLock.lock()
        let alreadyPrepared = preparedDirectories.contains(path)
        if !alreadyPrepared { preparedDirectories.insert(path) }
        directoryLock.unlock()

        let fm = FileManager.default
        if !alreadyPrepared {
            SecureFilePermissions.hardenDirectory(directory, createIfNeeded: true)
            sweepStaleFiles(in: directory)
        } else if !fm.fileExists(atPath: path) {
            SecureFilePermissions.hardenDirectory(directory, createIfNeeded: true)
        } else {
            // 目录被别的东西重建回 0755 时也顺手收紧（幂等、廉价）。
            SecureFilePermissions.hardenDirectory(directory)
        }
    }

    /// 删掉目录里超过 `maxAge` 没改过的遗留文件。
    public static func sweepStaleFiles(in directory: URL, maxAge: TimeInterval = staleFileMaxAge, now: Date = Date()) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for item in items {
            guard let values = try? item.resourceValues(forKeys: [.contentModificationDateKey]),
                  let modified = values.contentModificationDate else { continue }
            if now.timeIntervalSince(modified) > maxAge {
                try? fm.removeItem(at: item)
            }
        }
    }

    // MARK: - 生命周期

    /// 立即删除落盘文件（幂等）。`deinit` 会调用它。
    public func deleteFile() {
        stateLock.lock()
        if deleted {
            stateLock.unlock()
            return
        }
        deleted = true
        stateLock.unlock()
        try? FileManager.default.removeItem(at: fileURL)
    }

    public var fileExists: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    /// 诊断用：这个响应体累计读了多少字节（单测据此断言「只读前缀、不读全文」）。
    public var totalBytesRead: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return bytesRead
    }

    // MARK: - 按需读取

    /// 读前 `maxBytes` 字节（不超过文件长度）。
    public func readPrefix(maxBytes: Int) throws -> Data {
        guard maxBytes > 0, byteCount > 0 else { return Data() }
        return try readRange(offset: 0, length: min(maxBytes, byteCount))
    }

    /// 按字节范围读。
    public func read(range: Range<Int64>) throws -> Data {
        let lower = max(0, min(range.lowerBound, Int64(byteCount)))
        let upper = max(lower, min(range.upperBound, Int64(byteCount)))
        return try readRange(offset: lower, length: Int(upper - lower))
    }

    /// 从 `offset` 读 `length` 字节。
    public func readRange(offset: Int64, length: Int) throws -> Data {
        guard length > 0, offset >= 0, offset < Int64(byteCount) else { return Data() }
        let toRead = Int(min(Int64(length), Int64(byteCount) - offset))
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        let data = try handle.read(upToCount: toRead) ?? Data()
        stateLock.lock()
        bytesRead += data.count
        stateLock.unlock()
        return data
    }

    /// 整份读取（只给小响应 / 自检 / 用户导出等场景；界面展示不要用）。
    public func readAll() throws -> Data {
        try readRange(offset: 0, length: byteCount)
    }
}
