import Foundation

/// 流式构建出来的请求体文件（multipart 文件分片 / 大 binary base64 / 超阈值请求体）。
///
/// 设计约束（`docs/MEMORY.md` §6.1 P0-E 发送侧）：
/// - 请求体不再把大文件整块读进内存再拼成一个大 `Data`：`BodyEncoder.encodeForUpload` 直接把字节写到磁盘；
/// - `HTTPClient` 用 `uploadTask(with:fromFile:)` 从这里读，不经过内存里的 `Data`；
/// - 生命周期：默认 `ownsFile = true`，最后一个引用释放（`deinit`）时删除临时文件；
///   `HTTPClient.send` 结束（成功 / 失败 / 取消）时也会显式 `deleteFile()`，上传完即删；
/// - 目录与清理策略沿用 `ResponseBody`：默认系统临时目录下 `tRequest-request-body-cache/`，
///   和响应体缓存一样每个目录每进程首次使用时清掉超过 24 小时的遗留文件。
public final class RequestBodyFile: @unchecked Sendable, Equatable {
    /// 系统临时目录下的默认请求体缓存目录名（没有项目目录可用时）。
    public static let defaultCacheDirectoryName = "tRequest-request-body-cache"

    /// 文件位置。
    public let fileURL: URL
    /// 字节数（完整文件长度）。
    public let byteCount: Int
    /// 是否由本对象负责删除文件（引用外部已有文件时可设 false）。
    private let ownsFile: Bool

    private let stateLock = NSLock()
    private var deleted = false

    public init(fileURL: URL, byteCount: Int, ownsFile: Bool = true) {
        self.fileURL = fileURL
        self.byteCount = max(byteCount, 0)
        self.ownsFile = ownsFile
    }

    deinit {
        if ownsFile { deleteFile() }
    }

    /// 引用同一份文件才算相等（请求体文件是按身份比较的）。
    public static func == (lhs: RequestBodyFile, rhs: RequestBodyFile) -> Bool {
        lhs === rhs
    }

    // MARK: - 目录与清理

    /// 系统临时目录下的默认请求体缓存目录。
    public static func defaultDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(defaultCacheDirectoryName, isDirectory: true)
    }

    /// 生成一个唯一的请求体临时文件路径（不创建文件）。
    public static func makeTemporaryFileURL(in directory: URL) -> URL {
        directory.appendingPathComponent("request-body-\(UUID().uuidString).body")
    }

    /// 确保目录存在 + 清理过期遗留文件（复用 `ResponseBody` 的目录准备与 24 小时清理策略）。
    public static func prepareCacheDirectory(_ directory: URL) {
        ResponseBody.prepareCacheDirectory(directory)
    }

    // MARK: - 生命周期

    /// 立即删除落盘文件（幂等）。`deinit` 与 `HTTPClient` 上传结束时都会调用。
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

    // MARK: - 读取（诊断 / cURL 生成 / 测试用）

    /// 整份读出（只给小文件 / 测试；上传路径不要用——上传走 `uploadTask(with:fromFile:)`）。
    public func readAll() throws -> Data {
        try Data(contentsOf: fileURL, options: .mappedIfSafe)
    }

    /// 读前 `maxBytes` 字节。
    public func readPrefix(maxBytes: Int) throws -> Data {
        guard maxBytes > 0, byteCount > 0 else { return Data() }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        return try handle.read(upToCount: min(maxBytes, byteCount)) ?? Data()
    }
}
