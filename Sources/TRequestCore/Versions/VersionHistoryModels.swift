import Foundation

/// 本地版本历史（`.trequest/versions/`）的保留 / 采集策略。
///
/// 默认值（`docs/MEMORY.md` §3.6 / `docs/ARCHITECTURE.md`）：
/// - 最多保留 `maxSnapshots`（200）条快照；
/// - 超过 `maxAgeDays`（30 天）的快照会被清理；
/// - 全部快照引用的 blob 总体积超过 `maxTotalBlobBytes`（100 MB）时从最旧的开始清理；
/// - 单文件超过 `maxFileBytes`（1 MB）、非 UTF-8、非白名单路径一律不进快照；
/// - 自动保存类快照（`coalescable: true`）在 `autosaveCoalesceWindow`（120 秒）窗口内合并进最近一条，不新增条目。
///
/// 保留底线（防止把历史删空）：
/// - `minRetainedSnapshots`（默认 10）：无论按年龄 / 条数 / 体积清理，都不会少于最近这么多条（上限取 `maxSnapshots` 与它的较小值）；
/// - `minRetainedRecentSeconds`（默认 24 小时）：这段时间内创建的快照不会被「按年龄」清理（按条数 / 按体积清理不受它保护）。
public struct VersionHistoryPolicy: Equatable, Sendable {
    /// 最多保留多少条快照（硬上限）。
    public var maxSnapshots: Int
    /// 超过这么多天的快照会被清理（受保留底线保护）。
    public var maxAgeDays: Double
    /// 所有快照引用的 blob 总体积上限（字节）。
    public var maxTotalBlobBytes: Int
    /// 单个项目文件的最大字节数；超出的文件跳过（不记入快照）。
    public var maxFileBytes: Int
    /// 自动保存类快照的合并窗口（秒）：窗口内连续自动保存只更新最近一条，不新增。
    public var autosaveCoalesceWindow: TimeInterval
    /// 至少保留最近多少条快照。
    public var minRetainedSnapshots: Int
    /// 最近这段时间内创建的快照不被「按年龄」清理（秒）。
    public var minRetainedRecentSeconds: TimeInterval

    public init(
        maxSnapshots: Int = 200,
        maxAgeDays: Double = 30,
        maxTotalBlobBytes: Int = 100 * 1024 * 1024,
        maxFileBytes: Int = 1 * 1024 * 1024,
        autosaveCoalesceWindow: TimeInterval = 120,
        minRetainedSnapshots: Int = 10,
        minRetainedRecentSeconds: TimeInterval = 24 * 3600
    ) {
        self.maxSnapshots = maxSnapshots
        self.maxAgeDays = maxAgeDays
        self.maxTotalBlobBytes = maxTotalBlobBytes
        self.maxFileBytes = maxFileBytes
        self.autosaveCoalesceWindow = autosaveCoalesceWindow
        self.minRetainedSnapshots = minRetainedSnapshots
        self.minRetainedRecentSeconds = minRetainedRecentSeconds
    }

    public static let `default` = VersionHistoryPolicy()
}

/// 快照里一个项目文件的引用（只记路径 / 内容哈希 / 字节数，不嵌内容）。
public struct VersionFileEntry: Codable, Equatable, Hashable, Sendable {
    /// 相对项目根的文件路径（白名单：`project.json` / `collections/*.json` / `environments/*.json` / `suites/*.json` / `credentials/refs.json`）。
    public var path: String
    /// 小写十六进制 SHA-256（blob 文件名）。
    public var sha256: String
    /// 原始字节数。
    public var byteCount: Int

    public init(path: String, sha256: String, byteCount: Int) {
        self.path = path
        self.sha256 = sha256
        self.byteCount = byteCount
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = (try? container.decodeIfPresent(String.self, forKey: .path)) ?? ""
        sha256 = (try? container.decodeIfPresent(String.self, forKey: .sha256)) ?? ""
        byteCount = (try? container.decodeIfPresent(Int.self, forKey: .byteCount)) ?? 0
    }
}

/// 一条版本快照（`.trequest/versions/snapshots/<id>.json`）：整项目白名单文件的清单。
public struct VersionSnapshot: Codable, Equatable, Sendable, Identifiable {
    public var schemaVersion: Int
    /// 可排序的 id：`<13 位毫秒时间戳>-<8 位随机十六进制>`（越大越新）。
    public var id: String
    /// 创建时间。
    public var createdAt: Date
    /// 合并更新时的时间（自动保存类快照在 2 分钟窗口内合并时更新；新建时等于 `createdAt`）。
    public var updatedAt: Date?
    /// 生成原因（如「自动保存」「导入 Postman」「恢复前」）。
    public var action: String
    /// 文件清单（按路径排序）。
    public var files: [VersionFileEntry]

    public init(
        schemaVersion: Int = 1,
        id: String,
        createdAt: Date,
        updatedAt: Date? = nil,
        action: String,
        files: [VersionFileEntry]
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.action = action
        self.files = files
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        id = (try? container.decodeIfPresent(String.self, forKey: .id)) ?? ""
        createdAt = (try? container.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date(timeIntervalSince1970: 0)
        updatedAt = try? container.decodeIfPresent(Date.self, forKey: .updatedAt)
        action = (try? container.decodeIfPresent(String.self, forKey: .action)) ?? ""
        files = (try? container.decodeIfPresent([VersionFileEntry].self, forKey: .files)) ?? []
    }

    /// 界面显示 / 排序用的时间（合并更新过就用 `updatedAt`）。
    public var displayDate: Date { updatedAt ?? createdAt }
}

/// 文件相对上一快照的变化类型。
public enum VersionChangeKind: String, Codable, Sendable {
    case added
    case modified
    case deleted
}

/// 一条文件级变化（快照 vs 上一快照）。
public struct VersionFileChange: Equatable, Hashable, Sendable, Identifiable {
    public var kind: VersionChangeKind
    public var path: String
    public var before: VersionFileEntry?
    public var after: VersionFileEntry?

    public var id: String { "\(kind.rawValue):\(path)" }

    public init(kind: VersionChangeKind, path: String, before: VersionFileEntry?, after: VersionFileEntry?) {
        self.kind = kind
        self.path = path
        self.before = before
        self.after = after
    }
}

/// 行级 diff 的一行。
public struct VersionDiffLine: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case context
        case addition
        case deletion
    }

    public var kind: Kind
    public var text: String
    /// 旧文件里的行号（新增行为 nil）。
    public var oldLineNumber: Int?
    /// 新文件里的行号（删除行为 nil）。
    public var newLineNumber: Int?

    public init(kind: Kind, text: String, oldLineNumber: Int?, newLineNumber: Int?) {
        self.kind = kind
        self.text = text
        self.oldLineNumber = oldLineNumber
        self.newLineNumber = newLineNumber
    }
}

/// diff 的对照基准。
public enum VersionDiffBaseline: Equatable, Sendable {
    /// 与上一快照比（「这一条快照改了什么」）。
    case previousSnapshot
    /// 与当前项目磁盘内容比（「现在和快照比差了什么」）。
    case current
}

/// 一个文件的行级 diff 结果（`kind == nil` 表示内容一致）。
public struct VersionFileDiff: Equatable, Sendable {
    public var path: String
    public var kind: VersionChangeKind?
    public var oldText: String?
    public var newText: String?
    public var lines: [VersionDiffLine]
    public var truncated: Bool
    public var addedLineCount: Int
    public var removedLineCount: Int

    public init(
        path: String,
        kind: VersionChangeKind?,
        oldText: String?,
        newText: String?,
        lines: [VersionDiffLine],
        truncated: Bool,
        addedLineCount: Int,
        removedLineCount: Int
    ) {
        self.path = path
        self.kind = kind
        self.oldText = oldText
        self.newText = newText
        self.lines = lines
        self.truncated = truncated
        self.addedLineCount = addedLineCount
        self.removedLineCount = removedLineCount
    }
}

/// 恢复结果报告。
public struct VersionRestoreReport: Equatable, Sendable {
    public var snapshotID: String
    /// 从快照写回项目的文件路径（排序）。
    public var restoredFiles: [String]
    /// 整项目恢复时被删掉的「当前有、快照没有」的项目文件路径（排序）。
    public var removedFiles: [String]
    /// 恢复前自动抓的那条快照 id（内容与上一快照一致时为 nil，不重复抓）。
    public var preRestoreSnapshotID: String?

    public init(snapshotID: String, restoredFiles: [String], removedFiles: [String], preRestoreSnapshotID: String?) {
        self.snapshotID = snapshotID
        self.restoredFiles = restoredFiles
        self.removedFiles = removedFiles
        self.preRestoreSnapshotID = preRestoreSnapshotID
    }
}

/// GC / 清理报告。
public struct VersionGCReport: Equatable, Sendable {
    /// 被删掉的快照 id（排序）。
    public var removedSnapshots: [String]
    /// 被删掉的孤儿 blob 文件名（排序）。
    public var removedBlobs: [String]
    /// 被删掉的 blob 总字节数。
    public var removedBlobBytes: Int
    /// 清单损坏 / 解析失败而跳过的快照数（> 0 时不会删任何 blob，保守处理）。
    public var skippedCorruptSnapshots: Int

    public init(
        removedSnapshots: [String] = [],
        removedBlobs: [String] = [],
        removedBlobBytes: Int = 0,
        skippedCorruptSnapshots: Int = 0
    ) {
        self.removedSnapshots = removedSnapshots
        self.removedBlobs = removedBlobs
        self.removedBlobBytes = removedBlobBytes
        self.skippedCorruptSnapshots = skippedCorruptSnapshots
    }

    public var isEmpty: Bool {
        removedSnapshots.isEmpty && removedBlobs.isEmpty
    }
}

/// 版本历史统计（顶部「快照数 / 占用大小」用）。
public struct VersionHistoryStatistics: Equatable, Sendable {
    public var snapshotCount: Int
    public var blobCount: Int
    public var totalBlobBytes: Int
    public var totalSnapshotBytes: Int
    public var latestSnapshotAt: Date?

    public init(
        snapshotCount: Int = 0,
        blobCount: Int = 0,
        totalBlobBytes: Int = 0,
        totalSnapshotBytes: Int = 0,
        latestSnapshotAt: Date? = nil
    ) {
        self.snapshotCount = snapshotCount
        self.blobCount = blobCount
        self.totalBlobBytes = totalBlobBytes
        self.totalSnapshotBytes = totalSnapshotBytes
        self.latestSnapshotAt = latestSnapshotAt
    }

    public var totalBytes: Int { totalBlobBytes + totalSnapshotBytes }
}

/// 版本历史相关错误。
public enum VersionHistoryError: Error, LocalizedError, CustomStringConvertible, Equatable {
    case snapshotNotFound(String)
    case invalidPath(String)
    case pathNotInSnapshot(String)
    case missingBlob(path: String, sha256: String)
    case blobCorrupted(path: String, sha256: String)
    case writeFailed(path: String, String)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .snapshotNotFound(let id):
            return "找不到版本快照：\(id)"
        case .invalidPath(let path):
            return "非法的项目文件路径：\(path)"
        case .pathNotInSnapshot(let path):
            return "快照里没有这个文件：\(path)"
        case .missingBlob(let path, let sha256):
            return path.isEmpty
                ? "版本数据缺失（sha256 \(sha256)）"
                : "版本数据缺失：\(path)（sha256 \(sha256)）"
        case .blobCorrupted(let path, let sha256):
            return path.isEmpty
                ? "版本数据校验失败（sha256 \(sha256)）"
                : "版本数据校验失败：\(path)（sha256 \(sha256)）"
        case .writeFailed(let path, let detail):
            return "写入失败：\(path)（\(detail)）"
        }
    }
}

/// 哪些项目文件参与本地版本历史（白名单）与路径安全校验。
public enum VersionTrackedPaths {
    /// `project.json`。
    public static let projectFile = ProjectTemplates.projectFileName
    /// `credentials/refs.json`（只有引用元数据，无明文）。
    public static let credentialRefs = "\(ProjectTemplates.Directory.credentials)/\(ProjectTemplates.credentialRefsFileName)"
    /// 允许跟踪的目录（只跟踪这些目录下直接的 `*.json`）。
    public static let trackedDirectories: [String] = [
        ProjectTemplates.Directory.collections,
        ProjectTemplates.Directory.environments,
        ProjectTemplates.Directory.suites
    ]

    /// 路径必须是不含 `.` / `..` / 空段 / NUL / 反斜杠 / 开头斜杠的相对路径。
    public static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"), !path.contains("\\") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty else { return false }
        return components.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// 是否白名单内的项目文件（`project.json`、`credentials/refs.json`、`collections|environments|suites/<name>.json`）。
    public static func isTracked(_ path: String) -> Bool {
        guard isSafeRelativePath(path) else { return false }
        if path == projectFile || path == credentialRefs { return true }
        let components = path.split(separator: "/").map(String.init)
        guard components.count == 2, trackedDirectories.contains(components[0]) else { return false }
        let name = components[1]
        guard name.hasSuffix(".json"), !name.hasPrefix("."), name.count > ".json".count else { return false }
        return true
    }
}
