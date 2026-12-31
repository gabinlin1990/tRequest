import Foundation
import CryptoKit

/// 项目级的本地版本历史库（`.trequest/versions/`，已随 `.trequest/` 被 `.gitignore` 忽略）。
///
/// 存储布局：
/// - `blobs/<sha256>`：内容寻址的原始文件字节（小写十六进制 sha256 文件名，无扩展名）；
///   同 hash 只存一份（去重）；原子写、文件 0600 / 目录 0700。
/// - `snapshots/<id>.json`：`VersionSnapshot`（`schemaVersion` / `id` / `createdAt` / `updatedAt?` / `action` / `files`）；
///   每条只引用 blob 的 sha256，不嵌文件内容。`id = "<13 位毫秒时间戳>-<8 位随机 hex>"`，字典序即时间序。
///
/// 采集（`capture`）：
/// - 只扫白名单项目文件：`project.json`、`collections|environments|suites` 下的直接 `*.json`、`credentials/refs.json`；
///   `.trequest/`、`README`、`.git/` 等一律不碰；超过 `maxFileBytes`（1 MB）/ 非 UTF-8 / 符号链接跳过；
/// - 与最近一条快照的内容清单完全一致 → 不产生新快照（返回 nil）；
/// - 自动保存类（`coalescable: true`）在 `autosaveCoalesceWindow`（120 秒）内且最近一条快照同名 action →
///   原地更新最近一条的 `files` 与 `updatedAt`（合并，不新增条目）；
/// - 写入后按 `VersionHistoryPolicy` 做保留清理（条数 / 年龄 / blob 总体积）+ 孤儿 blob 回收。
///
/// 查询 / 恢复 / GC 见各方法文档；损坏的 manifest 一律跳过并记 `warnings`，不崩；
/// 有损坏 manifest 时 `pruneOrphanBlobs()` 保守返回（一个 blob 都不删）。
public final class VersionHistoryStore {
    /// `.trequest/` 下的目录名。
    public static let versionsDirectoryName = "versions"
    /// 快照清单目录名。
    public static let snapshotsDirectoryName = "snapshots"
    /// 内容寻址 blob 目录名。
    public static let blobsDirectoryName = "blobs"
    /// 清单 schema 版本。
    public static let currentSchemaVersion = 1

    public let projectRootURL: URL
    public let policy: VersionHistoryPolicy
    private let clock: () -> Date
    /// 读盘 / 写盘过程中积累的告警（坏 manifest、非法路径等）。
    public private(set) var warnings: [String] = []

    public init(
        projectRootURL: URL,
        policy: VersionHistoryPolicy = .default,
        now: @escaping () -> Date = Date.init
    ) {
        self.projectRootURL = projectRootURL
        self.policy = policy
        self.clock = now
    }

    // MARK: - 路径

    public var localDirectoryURL: URL {
        projectRootURL.appendingPathComponent(ProjectTemplates.Directory.local, isDirectory: true)
    }

    public var versionsDirectoryURL: URL {
        localDirectoryURL.appendingPathComponent(Self.versionsDirectoryName, isDirectory: true)
    }

    public var snapshotsDirectoryURL: URL {
        versionsDirectoryURL.appendingPathComponent(Self.snapshotsDirectoryName, isDirectory: true)
    }

    public var blobsDirectoryURL: URL {
        versionsDirectoryURL.appendingPathComponent(Self.blobsDirectoryName, isDirectory: true)
    }

    public func snapshotFileURL(id: String) -> URL {
        snapshotsDirectoryURL.appendingPathComponent("\(id).json")
    }

    public func blobFileURL(sha256: String) -> URL {
        blobsDirectoryURL.appendingPathComponent(sha256)
    }

    /// 小写十六进制 SHA-256。
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 采集

    /// 抓一条快照。
    ///
    /// - Parameters:
    ///   - action: 生成原因（如「自动保存」「导入 Postman」「恢复前」），原样存进快照并在时间线显示。
    ///   - coalescable: 自动保存类：与最近一条快照同名 action 且在 `autosaveCoalesceWindow` 内时合并更新它（不新增条目）。
    ///   - date: 注入时钟（默认取 `clock`）。
    /// - Returns: 新建或合并更新后的快照；内容与最近一条快照完全一致时返回 `nil`（不产生快照）。
    @discardableResult
    public func capture(action: String, coalescable: Bool = false, now date: Date? = nil) -> VersionSnapshot? {
        let now = date ?? clock()
        let entries = Self.scanProject(projectRootURL: projectRootURL, policy: policy)
        let latest = latestSnapshot()
        if let latest {
            // 清单一致：没变化（README 等非白名单文件的变化不算）。
            if latest.files == entries { return nil }
        } else if entries.isEmpty {
            // 项目里没有任何白名单文件，也没有历史：不建空快照。
            return nil
        }

        let shouldCoalesce: Bool = {
            guard coalescable, let latest, latest.action == action else { return false }
            let elapsed = now.timeIntervalSince(latest.createdAt)
            return elapsed >= 0 && elapsed < policy.autosaveCoalesceWindow
        }()

        do {
            try ensureDirectories()
            for entry in entries {
                try writeBlobIfNeeded(entry: entry)
            }
            let snapshot: VersionSnapshot
            if shouldCoalesce, let latest {
                snapshot = VersionSnapshot(
                    schemaVersion: Self.currentSchemaVersion,
                    id: latest.id,
                    createdAt: latest.createdAt,
                    updatedAt: now,
                    action: latest.action,
                    files: entries
                )
                try writeLocalJSON(snapshot, to: snapshotFileURL(id: snapshot.id))
            } else {
                let id = makeSnapshotID(now: now, newerThan: latest?.id)
                snapshot = VersionSnapshot(
                    schemaVersion: Self.currentSchemaVersion,
                    id: id,
                    createdAt: now,
                    updatedAt: nil,
                    action: action,
                    files: entries
                )
                try writeLocalJSON(snapshot, to: snapshotFileURL(id: snapshot.id))
            }
            if needsGarbageCollection(now: now) {
                _ = gc(now: now)
            }
            return snapshot
        } catch {
            warnings.append("写入版本快照失败：\(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - 查询

    /// 列出全部有效快照（新的在前 = `id` 降序）。损坏的清单跳过并记 `warnings`。
    public func listSnapshots() -> [VersionSnapshot] {
        var result: [VersionSnapshot] = []
        for url in snapshotFileURLs() {
            do {
                result.append(try decodeSnapshot(at: url))
            } catch {
                warnings.append("跳过无法解析的版本快照 \(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        return result.sorted { $0.id > $1.id }
    }

    /// 读一条快照（不存在 / 损坏返回 nil）。
    public func snapshot(id: String) -> VersionSnapshot? {
        guard isValidSnapshotID(id) else { return nil }
        let url = snapshotFileURL(id: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try? decodeSnapshot(at: url)
    }

    /// 某条快照相对**上一条（更早一条）快照**的文件级变化（added / modified / deleted，按路径排序）。
    /// 最老的那条与「空项目」比（全部算 added）。
    public func changes(for snapshotID: String) -> [VersionFileChange] {
        let snapshots = listSnapshots()
        guard let index = snapshots.firstIndex(where: { $0.id == snapshotID }) else { return [] }
        let current = snapshots[index]
        let previous: VersionSnapshot? = index + 1 < snapshots.count ? snapshots[index + 1] : nil
        return Self.changes(from: previous, to: current)
    }

    /// 两条快照清单之间的变化：`from == nil` 视为空项目。
    public static func changes(from older: VersionSnapshot?, to newer: VersionSnapshot) -> [VersionFileChange] {
        var before: [String: VersionFileEntry] = [:]
        for entry in older?.files ?? [] { before[entry.path] = entry }
        var after: [String: VersionFileEntry] = [:]
        for entry in newer.files { after[entry.path] = entry }
        let paths = Set(before.keys).union(after.keys).sorted()
        var changes: [VersionFileChange] = []
        for path in paths {
            let old = before[path]
            let new = after[path]
            switch (old, new) {
            case (nil, let new?):
                changes.append(VersionFileChange(kind: .added, path: path, before: nil, after: new))
            case (let old?, nil):
                changes.append(VersionFileChange(kind: .deleted, path: path, before: old, after: nil))
            case (let old?, let new?):
                if old.sha256 != new.sha256 || old.byteCount != new.byteCount {
                    changes.append(VersionFileChange(kind: .modified, path: path, before: old, after: new))
                }
            case (nil, nil):
                break
            }
        }
        return changes
    }

    /// 统计：快照数 / blob 数 / 占用字节 / 最新快照时间（只读目录与最新一条清单，不解析全部）。
    public func statistics() -> VersionHistoryStatistics {
        let fileManager = FileManager.default
        let files = snapshotFileURLs()
        var snapshotBytes = 0
        for url in files {
            snapshotBytes += Self.fileSize(url)
        }
        var blobCount = 0
        var blobBytes = 0
        let blobs = (try? fileManager.contentsOfDirectory(
            at: blobsDirectoryURL,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: []
        )) ?? []
        for url in blobs {
            blobCount += 1
            blobBytes += Self.fileSize(url)
        }
        var latestDate: Date?
        if let latestURL = files.last {
            latestDate = (try? decodeSnapshot(at: latestURL))?.displayDate
        }
        return VersionHistoryStatistics(
            snapshotCount: files.count,
            blobCount: blobCount,
            totalBlobBytes: blobBytes,
            totalSnapshotBytes: snapshotBytes,
            latestSnapshotAt: latestDate
        )
    }

    // MARK: - blob / 文件内容

    /// 读 blob 原始字节并校验 sha256（缺失 → `missingBlob`，哈希不匹配 → `blobCorrupted`）。
    public func blobData(sha256: String) throws -> Data {
        try loadBlob(sha256: sha256, path: "")
    }

    /// 快照里某个文件的文本内容（UTF-8）。路径非法 → `invalidPath`；快照里没有 → `pathNotInSnapshot`。
    public func fileContent(snapshotID: String, path: String) throws -> String {
        guard VersionTrackedPaths.isSafeRelativePath(path) else { throw VersionHistoryError.invalidPath(path) }
        guard let snapshot = snapshot(id: snapshotID) else { throw VersionHistoryError.snapshotNotFound(snapshotID) }
        guard let entry = snapshot.files.first(where: { $0.path == path }) else {
            throw VersionHistoryError.pathNotInSnapshot(path)
        }
        let data = try loadBlob(sha256: entry.sha256, path: path)
        return Self.decodeText(data)
    }

    /// 单个文件的行级 diff。
    ///
    /// - `.previousSnapshot`：快照 vs 它的上一条（`kind == nil` = 未变；文件只在上一条里 → `.deleted`；只在本条里 → `.added`）。
    /// - `.current`：快照 vs 当前项目磁盘上的同名文件（当前不存在 → `.deleted`；快照里没有但当前有 → `.added`）。
    public func fileDiff(snapshotID: String, path: String, against baseline: VersionDiffBaseline) throws -> VersionFileDiff {
        guard VersionTrackedPaths.isSafeRelativePath(path) else { throw VersionHistoryError.invalidPath(path) }
        let snapshots = listSnapshots()
        guard let index = snapshots.firstIndex(where: { $0.id == snapshotID }) else {
            throw VersionHistoryError.snapshotNotFound(snapshotID)
        }
        let snapshot = snapshots[index]
        let snapshotEntry = snapshot.files.first(where: { $0.path == path })

        let oldEntry: VersionFileEntry?
        let newEntry: VersionFileEntry?
        let newData: Data?
        switch baseline {
        case .previousSnapshot:
            let previous: VersionSnapshot? = index + 1 < snapshots.count ? snapshots[index + 1] : nil
            oldEntry = previous?.files.first(where: { $0.path == path })
            newEntry = snapshotEntry
            newData = nil
            if oldEntry == nil && newEntry == nil { throw VersionHistoryError.pathNotInSnapshot(path) }
        case .current:
            guard VersionTrackedPaths.isTracked(path) else { throw VersionHistoryError.invalidPath(path) }
            oldEntry = snapshotEntry
            let currentData = Self.readTrackedData(projectRootURL: projectRootURL, path: path)
            if let currentData, currentData.count <= max(policy.maxFileBytes, 0) {
                newEntry = VersionFileEntry(
                    path: path,
                    sha256: Self.sha256Hex(currentData),
                    byteCount: currentData.count
                )
                newData = currentData
            } else {
                newEntry = nil
                newData = nil
            }
            if oldEntry == nil && newEntry == nil { throw VersionHistoryError.pathNotInSnapshot(path) }
        }

        let oldData: Data? = try oldEntry.map { try loadBlob(sha256: $0.sha256, path: path) }
        let resolvedNewData: Data?
        if let newData {
            resolvedNewData = newData
        } else {
            resolvedNewData = try newEntry.map { try loadBlob(sha256: $0.sha256, path: path) }
        }

        let kind: VersionChangeKind?
        switch (oldEntry, newEntry) {
        case (nil, .some):
            kind = .added
        case (.some, nil):
            kind = .deleted
        case (.some(let old), .some(let new)):
            kind = (old.sha256 == new.sha256 && old.byteCount == new.byteCount) ? nil : .modified
        case (nil, nil):
            kind = nil
        }

        let oldText = oldData.map(Self.decodeText)
        let newText = resolvedNewData.map(Self.decodeText)
        let result = VersionLineDiff.diff(oldText: oldText ?? "", newText: newText ?? "")
        return VersionFileDiff(
            path: path,
            kind: kind,
            oldText: oldText,
            newText: newText,
            lines: result.lines,
            truncated: result.truncated,
            addedLineCount: result.addedLineCount,
            removedLineCount: result.removedLineCount
        )
    }

    /// 两个文本的纯行级 diff（给界面 / 单测直接调）。
    public static func lineDiff(oldText: String, newText: String) -> VersionLineDiff.Result {
        VersionLineDiff.diff(oldText: oldText, newText: newText)
    }

    // MARK: - 恢复

    /// 从快照恢复项目文件。
    ///
    /// - 先把要写的 blob 全部预检（缺失 / sha 不匹配直接抛错，**不动任何项目文件**）；
    /// - 预检通过后先把当前状态抓一条 `preRestoreAction`（默认「恢复前」）快照；
    /// - `paths == nil`：整项目恢复——写回快照里的全部文件，并删除「当前有、快照里没有」的白名单项目文件；
    /// - `paths` 非空：只恢复这些文件（必须都在快照里），其它文件保持不动；
    /// - 写文件走原子写（临时文件 + 替换，默认 umask 权限），不碰 `.trequest/` 与白名单之外的文件。
    @discardableResult
    public func restore(
        snapshotID: String,
        paths: [String]? = nil,
        preRestoreAction: String = "恢复前",
        now date: Date? = nil
    ) throws -> VersionRestoreReport {
        guard let snapshot = snapshot(id: snapshotID) else {
            throw VersionHistoryError.snapshotNotFound(snapshotID)
        }

        // 1) 确定目标文件清单。
        let targets: [VersionFileEntry]
        if let paths {
            var seen = Set<String>()
            var resolved: [VersionFileEntry] = []
            for path in paths {
                guard VersionTrackedPaths.isSafeRelativePath(path), VersionTrackedPaths.isTracked(path) else {
                    throw VersionHistoryError.invalidPath(path)
                }
                guard let entry = snapshot.files.first(where: { $0.path == path }) else {
                    throw VersionHistoryError.pathNotInSnapshot(path)
                }
                if seen.insert(path).inserted { resolved.append(entry) }
            }
            targets = resolved
        } else {
            for entry in snapshot.files {
                guard VersionTrackedPaths.isSafeRelativePath(entry.path), VersionTrackedPaths.isTracked(entry.path) else {
                    throw VersionHistoryError.invalidPath(entry.path)
                }
            }
            targets = snapshot.files
        }

        // 2) 预检全部 blob：先读出来校验，再动磁盘。
        var payloads: [(entry: VersionFileEntry, data: Data)] = []
        for entry in targets {
            let data = try loadBlob(sha256: entry.sha256, path: entry.path)
            payloads.append((entry, data))
        }

        // 3) 恢复前抓一条（内容与最近一条一致时不会重复建）。
        let preRestore = capture(action: preRestoreAction, coalescable: false, now: date)

        // 4) 写回文件。
        var restored: [String] = []
        for (entry, data) in payloads {
            let url = projectRootURL.appendingPathComponent(entry.path)
            do {
                try writeProjectFile(data, to: url)
            } catch {
                throw VersionHistoryError.writeFailed(path: entry.path, error.localizedDescription)
            }
            restored.append(entry.path)
        }

        // 5) 整项目恢复：删除当前有、快照没有的白名单文件。
        var removed: [String] = []
        if paths == nil {
            let snapshotPaths = Set(snapshot.files.map(\.path))
            for entry in Self.scanProject(projectRootURL: projectRootURL, policy: policy) where !snapshotPaths.contains(entry.path) {
                let url = projectRootURL.appendingPathComponent(entry.path)
                do {
                    try FileManager.default.removeItem(at: url)
                    removed.append(entry.path)
                } catch {
                    throw VersionHistoryError.writeFailed(path: entry.path, error.localizedDescription)
                }
            }
        }

        return VersionRestoreReport(
            snapshotID: snapshotID,
            restoredFiles: restored.sorted(),
            removedFiles: removed.sorted(),
            preRestoreSnapshotID: preRestore?.id
        )
    }

    // MARK: - 保留 / GC

    /// 按策略清理旧快照，并回收没有引用的孤儿 blob。
    @discardableResult
    public func gc(now date: Date? = nil) -> VersionGCReport {
        let now = date ?? clock()
        var remaining = listSnapshots() // 新的在前
        var removedSnapshots: [String] = []

        let snapshotLimit = max(1, policy.maxSnapshots)
        let floor = max(1, min(policy.minRetainedSnapshots, snapshotLimit))

        // 1) 按年龄：超龄且不在「最近 N 条 / 最近 24h 保护」里的最旧快照。
        while remaining.count > floor, let oldest = remaining.last {
            let age = now.timeIntervalSince(oldest.createdAt)
            let withinRecentProtection = age < policy.minRetainedRecentSeconds
            if age > policy.maxAgeDays * 86_400, !withinRecentProtection {
                if removeSnapshotFile(id: oldest.id) {
                    removedSnapshots.append(oldest.id)
                }
                remaining.removeLast()
            } else {
                break
            }
        }

        // 2) 按条数。
        while remaining.count > snapshotLimit {
            let oldest = remaining.removeLast()
            if removeSnapshotFile(id: oldest.id) {
                removedSnapshots.append(oldest.id)
            }
        }

        // 3) 按 blob 总体积：从最旧的删，保留底线 floor。
        if policy.maxTotalBlobBytes > 0, remaining.count > floor {
            var blobSizes: [String: Int] = [:]
            for url in (try? FileManager.default.contentsOfDirectory(
                at: blobsDirectoryURL,
                includingPropertiesForKeys: nil,
                options: []
            )) ?? [] {
                blobSizes[url.lastPathComponent] = Self.fileSize(url)
            }
            var refCounts: [String: Int] = [:]
            for snapshot in remaining {
                for entry in snapshot.files {
                    refCounts[entry.sha256, default: 0] += 1
                }
            }
            var total = 0
            for (sha, count) in refCounts where count > 0 {
                total += blobSizes[sha] ?? 0
            }
            while total > policy.maxTotalBlobBytes, remaining.count > floor, let oldest = remaining.last {
                for entry in oldest.files {
                    let count = refCounts[entry.sha256] ?? 0
                    if count <= 1 {
                        refCounts[entry.sha256] = 0
                        total -= blobSizes[entry.sha256] ?? 0
                    } else {
                        refCounts[entry.sha256] = count - 1
                    }
                }
                remaining.removeLast()
                if removeSnapshotFile(id: oldest.id) {
                    removedSnapshots.append(oldest.id)
                }
            }
        }

        let prune = pruneOrphanBlobs()
        return VersionGCReport(
            removedSnapshots: removedSnapshots.sorted(),
            removedBlobs: prune.removedBlobs,
            removedBlobBytes: prune.removedBlobBytes,
            skippedCorruptSnapshots: prune.skippedCorruptSnapshots
        )
    }

    /// 删掉 `.trequest/versions/blobs/` 里没被任何快照清单引用的 blob。
    /// 只要有一个快照清单解析失败就**一个都不删**（保守：不知道它引用了什么），返回报告带 `skippedCorruptSnapshots`。
    @discardableResult
    public func pruneOrphanBlobs() -> VersionGCReport {
        var report = VersionGCReport()
        let snapshotFiles = snapshotFileURLs()
        var referenced = Set<String>()
        for url in snapshotFiles {
            do {
                let snapshot = try decodeSnapshot(at: url)
                for entry in snapshot.files {
                    referenced.insert(entry.sha256)
                }
            } catch {
                report.skippedCorruptSnapshots += 1
                warnings.append("跳过无法解析的版本快照 \(url.lastPathComponent)：\(error.localizedDescription)")
                return report
            }
        }
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: blobsDirectoryURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ) else {
            return report
        }
        for url in entries where !referenced.contains(url.lastPathComponent) {
            let size = Self.fileSize(url)
            if (try? fileManager.removeItem(at: url)) != nil {
                report.removedBlobs.append(url.lastPathComponent)
                report.removedBlobBytes += size
            }
        }
        report.removedBlobs.sort()
        return report
    }

    // MARK: - 项目文件扫描（白名单）

    /// 扫描白名单项目文件（按路径排序）；跳过 > `maxFileBytes`、非 UTF-8、符号链接 / 非常规文件。
    public static func scanProject(projectRootURL: URL, policy: VersionHistoryPolicy) -> [VersionFileEntry] {
        var entries: [VersionFileEntry] = []
        var paths: [String] = []
        if FileManager.default.fileExists(atPath: projectRootURL.appendingPathComponent(VersionTrackedPaths.projectFile).path) {
            paths.append(VersionTrackedPaths.projectFile)
        }
        paths.append(VersionTrackedPaths.credentialRefs)
        let fileManager = FileManager.default
        for directory in VersionTrackedPaths.trackedDirectories {
            let dirURL = projectRootURL.appendingPathComponent(directory, isDirectory: true)
            guard let children = try? fileManager.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil, options: []) else { continue }
            for child in children {
                let name = child.lastPathComponent
                guard name.hasSuffix(".json"), !name.hasPrefix(".") else { continue }
                paths.append("\(directory)/\(name)")
            }
        }
        for path in paths.sorted() where VersionTrackedPaths.isTracked(path) {
            let url = projectRootURL.appendingPathComponent(path)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true else { continue }
            if let size = values.fileSize, size > policy.maxFileBytes { continue }
            guard let data = readTrackedData(projectRootURL: projectRootURL, path: path) else { continue }
            guard data.count <= policy.maxFileBytes else { continue }
            guard String(data: data, encoding: .utf8) != nil else { continue }
            entries.append(VersionFileEntry(path: path, sha256: sha256Hex(data), byteCount: data.count))
        }
        return entries
    }

    /// 读项目根下的白名单文件（不存在 / 非 UTF-8 / 超限 / 非常规文件返回 nil）。
    static func readTrackedData(projectRootURL: URL, path: String) -> Data? {
        guard VersionTrackedPaths.isTracked(path) else { return nil }
        let url = projectRootURL.appendingPathComponent(path)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true,
              values.isSymbolicLink != true else { return nil }
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { return nil }
        guard String(data: data, encoding: .utf8) != nil else { return nil }
        return data
    }

    // MARK: - 内部

    private static func decodeText(_ data: Data) -> String {
        String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
    }

    private func snapshotFileURLs() -> [URL] {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: snapshotsDirectoryURL,
            includingPropertiesForKeys: nil,
            options: []
        ) else { return [] }
        return entries
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func decodeSnapshot(at url: URL) throws -> VersionSnapshot {
        let data = try Data(contentsOf: url)
        let snapshot = try JSONCoding.decode(VersionSnapshot.self, from: data)
        guard !snapshot.id.isEmpty else {
            throw VersionHistoryError.writeFailed(path: url.lastPathComponent, "快照缺少 id")
        }
        return snapshot
    }

    /// 只读最新（字典序最大）那条有效快照（跳过损坏的）。
    private func latestSnapshot() -> VersionSnapshot? {
        let urls = snapshotFileURLs()
        for url in urls.reversed() {
            if let snapshot = try? decodeSnapshot(at: url) {
                return snapshot
            }
        }
        return nil
    }

    private static func fileSize(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    private func isValidSnapshotID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 64 else { return false }
        return id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// 生成可排序的 id：`<13 位毫秒>-<8 位随机 hex>`；保证比上一条大（同一毫秒内递增毫秒）。
    private func makeSnapshotID(now: Date, newerThan latestID: String?) -> String {
        var millis = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
        if let latestID, let dash = latestID.firstIndex(of: "-"),
           let latestMillis = Int64(latestID[latestID.startIndex..<dash]), millis <= latestMillis {
            millis = latestMillis + 1
        }
        let suffix = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        return String(format: "%013lld-%@", millis, suffix)
    }

    private func ensureDirectories() throws {
        let fileManager = FileManager.default
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: SecureFilePermissions.directoryMode]
        for directory in [localDirectoryURL, versionsDirectoryURL, snapshotsDirectoryURL, blobsDirectoryURL] {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
            SecureFilePermissions.hardenDirectory(directory)
        }
    }

    private func writeBlobIfNeeded(entry: VersionFileEntry) throws {
        let url = blobFileURL(sha256: entry.sha256)
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: url.path) { return }
        guard let data = Self.readTrackedData(projectRootURL: projectRootURL, path: entry.path) else {
            throw VersionHistoryError.missingBlob(path: entry.path, sha256: entry.sha256)
        }
        let tempURL = blobsDirectoryURL.appendingPathComponent(".\(entry.sha256).\(UUID().uuidString).tmp")
        do {
            try data.write(to: tempURL, options: .atomic)
            SecureFilePermissions.hardenFile(tempURL)
            if fileManager.fileExists(atPath: url.path) {
                try? fileManager.removeItem(at: tempURL)
            } else {
                try fileManager.moveItem(at: tempURL, to: url)
            }
            SecureFilePermissions.hardenFile(url)
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw VersionHistoryError.writeFailed(path: "blobs/\(entry.sha256)", error.localizedDescription)
        }
    }

    private func writeLocalJSON(_ snapshot: VersionSnapshot, to url: URL) throws {
        let data: Data
        do {
            data = try JSONCoding.encode(snapshot)
        } catch {
            throw VersionHistoryError.writeFailed(path: url.lastPathComponent, error.localizedDescription)
        }
        try ensureDirectories()
        SecureFilePermissions.hardenDirectory(url.deletingLastPathComponent())
        do {
            try data.write(to: url, options: .atomic)
            SecureFilePermissions.hardenFile(url)
        } catch {
            throw VersionHistoryError.writeFailed(path: url.lastPathComponent, error.localizedDescription)
        }
    }

    private func writeProjectFile(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private func loadBlob(sha256: String, path: String) throws -> Data {
        guard isValidBlobName(sha256) else {
            throw VersionHistoryError.invalidPath("blobs/\(sha256)")
        }
        let url = blobFileURL(sha256: sha256)
        guard let data = try? Data(contentsOf: url) else {
            throw VersionHistoryError.missingBlob(path: path, sha256: sha256)
        }
        guard Self.sha256Hex(data) == sha256 else {
            throw VersionHistoryError.blobCorrupted(path: path, sha256: sha256)
        }
        return data
    }

    private func isValidBlobName(_ sha: String) -> Bool {
        guard sha.count == 64 else { return false }
        return sha.allSatisfy { $0.isNumber || ("a"..."f").contains($0) }
    }

    @discardableResult
    private func removeSnapshotFile(id: String) -> Bool {
        let url = snapshotFileURL(id: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        return (try? FileManager.default.removeItem(at: url)) != nil
    }

    /// 轻量判断要不要跑 GC（不解析全部快照）。
    private func needsGarbageCollection(now: Date) -> Bool {
        let files = snapshotFileURLs()
        if files.count > max(1, policy.maxSnapshots) { return true }
        if let oldestURL = files.first, let oldest = try? decodeSnapshot(at: oldestURL) {
            let age = now.timeIntervalSince(oldest.createdAt)
            let floor = max(1, min(policy.minRetainedSnapshots, max(1, policy.maxSnapshots)))
            if files.count > floor, age > policy.maxAgeDays * 86_400, age >= policy.minRetainedRecentSeconds {
                return true
            }
        }
        if policy.maxTotalBlobBytes > 0 {
            let fileManager = FileManager.default
            let floor = max(1, min(policy.minRetainedSnapshots, max(1, policy.maxSnapshots)))
            if files.count > floor,
               let blobs = try? fileManager.contentsOfDirectory(at: blobsDirectoryURL, includingPropertiesForKeys: nil, options: []) {
                var total = 0
                for url in blobs { total += Self.fileSize(url) }
                if total > policy.maxTotalBlobBytes { return true }
            }
        }
        return false
    }
}
