import Foundation
import CryptoKit

/// 大二进制请求体的文件存储（`docs/MEMORY.md` §6.1 P0-E 残留整改）。
///
/// 设计：
/// - **阈值**：解码后 ≥ `inlineThreshold`（16 KB）的 `.binary(base64:)` 在集合保存时外置到
///   `<项目>/.trequest/files/<sha256>.bin`（`.trequest/` 已在自动生成的 `.gitignore` 里，不进 Git）；
///   小于阈值的继续内联 base64（旧项目 / 小图标保持简单、JSON 不膨胀）。
/// - **集合 JSON 形态**：`{ "type": "binary", "binaryFile": "files/<sha256>.bin", "byteCount": N, "sha256": "<hex>" }`
///   （`RequestBody.binaryFile(path:byteCount:sha256:)`；`path` 相对项目 `.trequest/` 目录）。
///   旧形态 `{ "type": "binary", "base64": "…" }` 仍能解码；`schemaVersion` 不变（纯追加字段，旧文件无感）。
/// - **读取**：`listCollections()` 解码后把引用读回 `Data` 并校验 `sha256`（与记录的 `byteCount`），
///   成功则还原成 `.binary(base64:)`（内存 API 与以前完全一致，编码器 / cURL / 代码生成 / OpenAPI / CLI 不用改语义）。
///   文件缺失 / 路径不合法 / sha256 不匹配：**不崩、不抛**，记一条 `ProjectStore.warnings`，保留 `.binaryFile` 引用
///   （再保存不会丢引用；发送时 `BodyEncoder` 报明确错误，不会静默发空 body）。
/// - **迁移**：旧项目（内联 base64）加载正常；下次 `save(collection:)` 时大二进制自动外置成引用。
/// - **去重**：文件名就是内容 sha256，同内容重复保存复用同一个文件（已存在则不再写）。
/// - **原子写 / 权限**：同 `ProjectStore` 风格——临时文件 + 原子替换；`.trequest/files/` 0700、文件 0600。
/// - **孤儿清理**：删除请求 / 改小 body 时不立即删文件；`cleanupOrphanBinaryFiles()`（`ProjectStore` 上）
///   扫描所有 `collections/*.json` 的 `binaryFile` 引用，删掉没被引用的 `*.bin`（有集合文件解析失败时放弃清理）。
public enum BinaryBodyStorage {
    /// 内联 / 外置阈值：解码后 ≥ 16 KB 的二进制请求体外置到 `.trequest/files/`。
    public static let inlineThreshold = 16 * 1024
    /// `.trequest/` 下存放二进制请求体文件的子目录名。
    public static let filesDirectoryName = ProjectTemplates.Directory.files
    /// 文件扩展名。
    public static let fileExtension = "bin"

    /// 小写十六进制 sha256。
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 相对 `.trequest/` 的文件路径：`files/<sha256>.bin`。
    public static func relativePath(sha256: String) -> String {
        "\(filesDirectoryName)/\(sha256).\(fileExtension)"
    }

    /// 引用路径是否安全（相对路径、位于 `files/` 下、无 `..` / 空段 / NUL / 绝对路径）。
    public static func isValidRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard components.count >= 2, components.first == filesDirectoryName else { return false }
        return components.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// 把相对路径解析成磁盘 URL（非法路径返回 nil）。
    static func resolveFileURL(path: String, localDirectory: URL) -> URL? {
        guard isValidRelativePath(path) else { return nil }
        return localDirectory.appendingPathComponent(path)
    }

    // MARK: - 外置（保存时）

    /// 把集合里 ≥ 阈值的 `.binary(base64:)` 外置成 `.trequest/files/<sha>.bin` + `.binaryFile` 引用。
    /// 小二进制 / 其它类型 / 已是 `.binaryFile` 的原样保留。写文件失败抛 `ProjectStoreError.writeFailed`。
    public static func externalizing(_ collection: CollectionGroup, localDirectory: URL) throws -> CollectionGroup {
        var copy = collection
        try mapRequests(&copy) { original in
            var request = original
            guard case .binary(let base64) = request.body else { return request }
            let cleaned = base64.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return request }
            guard let data = Data(base64Encoded: cleaned, options: [.ignoreUnknownCharacters]),
                  data.count >= inlineThreshold else { return request }
            let sha = sha256Hex(data)
            let path = relativePath(sha256: sha)
            try writeFileIfNeeded(data, relativePath: path, localDirectory: localDirectory)
            request.body = .binaryFile(path: path, byteCount: data.count, sha256: sha)
            return request
        }
        return copy
    }

    /// 写二进制文件（同 sha 文件已存在则复用，不重写）。目录 0700 / 文件 0600，原子写。
    static func writeFileIfNeeded(_ data: Data, relativePath path: String, localDirectory: URL) throws {
        guard isValidRelativePath(path), let url = resolveFileURL(path: path, localDirectory: localDirectory) else {
            throw ProjectStoreError.writeFailed(localDirectory, "非法的二进制文件引用路径：\(path)")
        }
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: url.path) { return }
        let directory = url.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: SecureFilePermissions.directoryMode]
            )
        } catch {
            throw ProjectStoreError.writeFailed(directory, error.localizedDescription)
        }
        SecureFilePermissions.hardenDirectory(localDirectory)
        SecureFilePermissions.hardenDirectory(directory)
        let tempURL = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: tempURL, options: .atomic)
            SecureFilePermissions.hardenFile(tempURL)
            if fileManager.fileExists(atPath: url.path) {
                // 并发写同一 sha：对方已经写好了，直接丢掉自己的临时文件（同内容）。
                try? fileManager.removeItem(at: tempURL)
            } else {
                try fileManager.moveItem(at: tempURL, to: url)
            }
            SecureFilePermissions.hardenFile(url)
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw ProjectStoreError.writeFailed(url, error.localizedDescription)
        }
    }

    // MARK: - 读回（加载时）

    /// 把集合里的 `.binaryFile` 引用读回成 `.binary(base64:)`（校验 sha256）。
    /// 文件缺失 / 路径非法 / sha256 不匹配：记告警、保留 `.binaryFile` 引用（不崩、不抛）。
    public static func hydrating(
        _ collection: CollectionGroup,
        localDirectory: URL,
        warnings: inout [String]
    ) -> CollectionGroup {
        var copy = collection
        mapRequests(&copy) { original in
            var request = original
            guard case .binaryFile(let path, let byteCount, let sha256) = request.body else { return request }
            guard let url = resolveFileURL(path: path, localDirectory: localDirectory) else {
                warnings.append("请求「\(request.name)」的二进制请求体引用路径不合法：\(path)")
                return request
            }
            guard let data = try? Data(contentsOf: url) else {
                warnings.append("请求「\(request.name)」的二进制请求体文件缺失：.trequest/\(path)")
                return request
            }
            if !sha256.isEmpty {
                let actual = sha256Hex(data)
                guard actual == sha256 else {
                    warnings.append("请求「\(request.name)」的二进制请求体文件校验失败（sha256 不匹配）：.trequest/\(path)")
                    return request
                }
            } else if byteCount > 0, data.count != byteCount {
                warnings.append("请求「\(request.name)」的二进制请求体文件大小不符：.trequest/\(path)（记录 \(byteCount) 字节，实际 \(data.count) 字节）")
                return request
            }
            request.body = .binary(base64: data.base64EncodedString())
            return request
        }
        return copy
    }

    // MARK: - 孤儿清理

    /// 删掉 `.trequest/files/` 里没被任何集合 JSON 的 `binaryFile` 引用的 `*.bin`；返回被删的文件名（排序）。
    /// 任何集合文件读不了 / 解析失败 → 放弃清理（返回空），宁可不删也不误删。
    public static func cleanupOrphanFiles(localDirectory: URL, collectionFiles: [URL]) -> [String] {
        let fileManager = FileManager.default
        let filesDirectory = localDirectory.appendingPathComponent(filesDirectoryName, isDirectory: true)
        guard let entries = try? fileManager.contentsOfDirectory(at: filesDirectory, includingPropertiesForKeys: nil) else {
            return []
        }
        let binFiles = entries.filter { $0.pathExtension.lowercased() == fileExtension }
        guard !binFiles.isEmpty else { return [] }

        var referenced = Set<String>()
        for file in collectionFiles {
            guard let data = try? Data(contentsOf: file),
                  let root = try? JSONSerialization.jsonObject(with: data) else {
                return []
            }
            var paths: [String] = []
            collectBinaryFilePaths(root, into: &paths)
            for path in paths {
                referenced.insert(URL(fileURLWithPath: path).lastPathComponent)
            }
        }

        var removed: [String] = []
        for file in binFiles where !referenced.contains(file.lastPathComponent) {
            if (try? fileManager.removeItem(at: file)) != nil {
                removed.append(file.lastPathComponent)
            }
        }
        return removed.sorted()
    }

    /// 从任意 JSON 对象树里收集所有 `"binaryFile": "<path>"` 字符串。
    private static func collectBinaryFilePaths(_ value: Any, into paths: inout [String]) {
        if let dict = value as? [String: Any] {
            if let path = dict["binaryFile"] as? String, !path.isEmpty {
                paths.append(path)
            }
            for child in dict.values {
                collectBinaryFilePaths(child, into: &paths)
            }
        } else if let array = value as? [Any] {
            for child in array {
                collectBinaryFilePaths(child, into: &paths)
            }
        }
    }

    // MARK: - 集合树遍历

    /// 深度优先改写集合树里每个请求（递归分组）。
    static func mapRequests(_ group: inout CollectionGroup, _ transform: (APIRequest) throws -> APIRequest) rethrows {
        for index in group.items.indices {
            switch group.items[index] {
            case .request(let request):
                group.items[index] = .request(try transform(request))
            case .group(var nested):
                try mapRequests(&nested, transform)
                group.items[index] = .group(nested)
            }
        }
    }
}
