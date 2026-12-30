import Foundation

/// 请求历史文件写入错误。
public enum RequestHistoryStoreError: Error, LocalizedError, CustomStringConvertible {
    case writeFailed(URL, String)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .writeFailed(let url, let detail):
            return "写入历史失败：\(url.path)（\(detail)）"
        }
    }
}

/// 历史文件的结构（`{ "schemaVersion": 1, "entries": [...] }`）。
public struct RequestHistoryFile: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var entries: [RequestHistoryEntry]

    public init(schemaVersion: Int = RequestHistoryStore.currentSchemaVersion, entries: [RequestHistoryEntry] = []) {
        self.schemaVersion = schemaVersion
        self.entries = entries
    }
}

/// 请求历史存储：`.trequest/history/history.json`（`.trequest/` 已在 `.gitignore` 里，**不进 Git**）。
///
/// - **格式**：单个 JSON 文件 `{ schemaVersion, entries }`，`entries` 按时间倒序（新 → 旧），
///   JSON 编码沿用 `JSONCoding`（格式化、键排序、ISO8601 日期），方便人看；
/// - **上限**：最多保留最近 `limit`（默认 200）条，追加时超出丢最旧；单条只存请求快照 + ≤ 4096 字符的响应预览，
///   不存完整响应体 / 响应头——所以文件大小有上界（约 200 ×（请求快照 + ~4KB 预览 + 元数据），通常几百 KB 量级），
///   不会随响应体大小无限增长；
/// - **写入**：原子写（同目录临时文件 + 原子替换），沿用 `ProjectStore` 的做法；
/// - **读取容错**：文件缺失 / 损坏 / 结构不对 / 单条记录坏了一律跳过，不抛错（历史是缓存，坏了当没历史）；
/// - **脱敏**（安全审计 M2）：`load()` / `save()` 都过一遍 `HistoryRedaction`——旧版本留下的明文历史
///   读出来就是脱敏后的内存值，下次写盘就被替换掉（磁盘上的旧明文在 `save()` 后消失）；
/// - **权限**：`.trequest/history/` 0700、`history.json` 0600（读写时顺手收紧已有文件的旧权限）。
public struct RequestHistoryStore: Sendable {
    /// 默认保留条数（最近 200 条）。
    public static let defaultLimit = 200
    /// 历史文件名（在 `.trequest/history/` 下）。
    public static let fileName = "history.json"
    /// 当前文件 schema 版本。
    public static let currentSchemaVersion = 1

    /// 历史目录（`.trequest/history/`）。
    public let directoryURL: URL
    /// 最多保留条数（≥ 1）。
    public let limit: Int

    public init(directoryURL: URL, limit: Int = RequestHistoryStore.defaultLimit) {
        self.directoryURL = directoryURL
        self.limit = max(limit, 1)
    }

    /// 按项目根目录定位：`<root>/.trequest/history/`。
    public init(projectRootURL: URL, limit: Int = RequestHistoryStore.defaultLimit) {
        let local = projectRootURL.appendingPathComponent(ProjectTemplates.Directory.local, isDirectory: true)
        let directory = local.appendingPathComponent(ProjectTemplates.Directory.history, isDirectory: true)
        self.init(directoryURL: directory, limit: limit)
    }

    /// 历史文件 URL：`.trequest/history/history.json`。
    public var fileURL: URL { directoryURL.appendingPathComponent(Self.fileName) }

    // MARK: - 读

    /// 读取全部历史（按时间倒序，新 → 旧）。文件缺失 / 损坏 / 结构不对 → 空数组，不抛错。
    ///
    /// 返回的是**脱敏后**的条目（旧版本明文历史也在这一步去掉敏感值）；顺手把旧权限收紧到 0700 / 0600。
    public func load() -> [RequestHistoryEntry] {
        hardenStoragePermissions()
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return Self.decodeEntries(from: data).map(HistoryRedaction.sanitize)
    }

    /// 历史目录（及其父目录 `.trequest`）0700、历史文件 0600；已存在的旧文件一并修正。
    private func hardenStoragePermissions() {
        SecureFilePermissions.hardenDirectory(directoryURL.deletingLastPathComponent(), createIfNeeded: false)
        SecureFilePermissions.hardenDirectory(directoryURL, createIfNeeded: false)
        SecureFilePermissions.hardenFile(fileURL)
    }

    // MARK: - 写

    /// 追加一条：插到最前、裁剪到上限、原子写盘；返回写入后的完整列表（新 → 旧）。同 id 的旧记录会被替换。
    @discardableResult
    public func append(_ entry: RequestHistoryEntry) throws -> [RequestHistoryEntry] {
        var entries = load()
        entries.removeAll { $0.id == entry.id }
        entries.insert(entry, at: 0)
        if entries.count > limit {
            entries.removeLast(entries.count - limit)
        }
        try save(entries)
        return entries
    }

    /// 删除一条；返回删除后的列表（找不到也不报错，仍会把当前列表写回）。
    @discardableResult
    public func remove(id: UUID) throws -> [RequestHistoryEntry] {
        var entries = load()
        let before = entries.count
        entries.removeAll { $0.id == id }
        if entries.count != before {
            try save(entries)
        }
        return entries
    }

    /// 清空历史（删除历史文件）。文件本来就不存在时静默成功。
    public func clear() throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        do {
            try fileManager.removeItem(at: fileURL)
        } catch {
            throw RequestHistoryStoreError.writeFailed(fileURL, error.localizedDescription)
        }
    }

    /// 把完整列表（按传入顺序，新 → 旧）裁剪到上限后原子写入。
    /// 空列表也会写一个 `{ schemaVersion, entries: [] }`，而不是删文件（调用方想删文件用 `clear()`）。
    public func save(_ entries: [RequestHistoryEntry]) throws {
        let trimmed = (entries.count > limit ? Array(entries.prefix(limit)) : entries).map(HistoryRedaction.sanitize)
        let file = RequestHistoryFile(schemaVersion: Self.currentSchemaVersion, entries: trimmed)
        let data: Data
        do {
            data = try JSONCoding.encode(file)
        } catch {
            throw RequestHistoryStoreError.writeFailed(fileURL, "编码失败：\(error.localizedDescription)")
        }
        try writeAtomically(data, to: fileURL)
    }

    // MARK: - 解码（容错）

    /// 容忍解码：
    /// - 标准结构 `{ schemaVersion, entries: [...] }` 或裸数组 `[...]` 都认；
    /// - 逐条解码，坏掉的 / 不是对象的一条跳过，不影响其它条目；
    /// - 解析不出 JSON → 空数组。
    static func decodeEntries(from data: Data) -> [RequestHistoryEntry] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let rawEntries: [Any]
        if let object = root as? [String: Any] {
            // entries 字段不是数组 → 空
            guard let array = object["entries"] as? [Any] else { return [] }
            rawEntries = array
        } else if let array = root as? [Any] {
            rawEntries = array
        } else {
            return []
        }
        var entries: [RequestHistoryEntry] = []
        let decoder = JSONCoding.decoder()
        for element in rawEntries {
            // 只认 JSON 对象（数组 / 字符串 / 数字 / null 都跳过；也避免 JSONSerialization 对非容器顶层抛异常）
            guard let object = element as? [String: Any],
                  let elementData = try? JSONSerialization.data(withJSONObject: object) else { continue }
            if let entry = try? decoder.decode(RequestHistoryEntry.self, from: elementData) {
                entries.append(entry)
            }
        }
        // 文件里可能被手改乱了顺序：统一按时间倒序（时间相同保持文件顺序）
        return sortedNewestFirst(entries)
    }

    /// 按时间倒序（时间相同保持原顺序）。
    static func sortedNewestFirst(_ entries: [RequestHistoryEntry]) -> [RequestHistoryEntry] {
        entries.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.timestamp != rhs.element.timestamp {
                    return lhs.element.timestamp > rhs.element.timestamp
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    // MARK: - 原子写

    /// 原子写入：先写同目录临时文件，再替换目标文件（同 `ProjectStore.writeAtomically`）。
    /// 目录 0700、临时文件与最终文件 0600（`replaceItemAt` / `moveItem` 后都再收紧一次）。
    private func writeAtomically(_ data: Data, to url: URL) throws {
        let fileManager = FileManager.default
        let directory = url.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: SecureFilePermissions.directoryMode]
            )
        } catch {
            throw RequestHistoryStoreError.writeFailed(url, error.localizedDescription)
        }
        SecureFilePermissions.hardenDirectory(directory.deletingLastPathComponent())
        SecureFilePermissions.hardenDirectory(directory)
        let tempURL = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: tempURL, options: .atomic)
            SecureFilePermissions.hardenFile(tempURL)
            if fileManager.fileExists(atPath: url.path) {
                _ = try fileManager.replaceItemAt(url, withItemAt: tempURL)
            } else {
                try fileManager.moveItem(at: tempURL, to: url)
            }
            SecureFilePermissions.hardenFile(url)
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw RequestHistoryStoreError.writeFailed(url, error.localizedDescription)
        }
    }
}
