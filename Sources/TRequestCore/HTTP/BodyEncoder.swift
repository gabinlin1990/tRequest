import Foundation
import CryptoKit

/// 请求体编码器错误。
public enum BodyEncoderError: Error, LocalizedError, CustomStringConvertible {
    case fileNotFound(String)
    case fileUnreadable(String, String)
    case invalidBase64
    /// multipart 文件路径本身不合法（为空 / 含 NUL / 指向目录）。`reason` 是中文原因。
    case invalidFilePath(String, String)
    /// 请求体临时文件写失败（磁盘满 / 没权限 / 目录不可写）。
    case outputWriteFailed(String, String)
    /// 二进制请求体文件引用（`.trequest/files/<sha>.bin`）缺失 / 路径不合法 / 没有项目目录可解析。
    case binaryFileUnavailable(String)
    /// 二进制请求体文件内容与记录的 sha256 不符（文件被改坏 / 被替换）。
    case binaryFileCorrupted(String)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .fileNotFound(let path):
            return "multipart 文件不存在：\(path)"
        case .fileUnreadable(let path, let detail):
            return "multipart 文件读取失败：\(path)（\(detail)）"
        case .invalidBase64:
            return "binary 请求体的 base64 内容无法解码"
        case .invalidFilePath(let path, let reason):
            return "multipart 文件路径无效：\(path)（\(reason)）"
        case .outputWriteFailed(let path, let detail):
            return "请求体临时文件写入失败：\(path)（\(detail)）"
        case .binaryFileUnavailable(let path):
            return "二进制请求体文件缺失或路径无效：.trequest/\(path)"
        case .binaryFileCorrupted(let path):
            return "二进制请求体文件校验失败（sha256 不匹配）：.trequest/\(path)"
        }
    }
}

/// 编码后的请求体（内存版，旧 API）。
public struct EncodedBody: Sendable, Equatable {
    public var data: Data
    /// 由编码器决定的 Content-Type；请求里显式写了 Content-Type 头时以请求头为准。
    public var contentType: String?

    public init(data: Data, contentType: String? = nil) {
        self.data = data
        self.contentType = contentType
    }
}

/// 上传用的请求体编码结果：小请求体留在内存，大请求体 / 含文件的 multipart / 大 base64 落盘。
public struct EncodedBodyOutput: Sendable {
    public enum Storage: Sendable {
        /// 小块请求体（仍走 `dataTask` + `httpBody`）。
        case memory(Data)
        /// 落盘的请求体文件（`HTTPClient` 用 `uploadTask(with:fromFile:)` 发）。
        case file(RequestBodyFile)
    }

    public let storage: Storage
    /// 由编码器决定的 Content-Type；请求里显式写了 Content-Type 头时以请求头为准。
    public let contentType: String?

    public init(storage: Storage, contentType: String?) {
        self.storage = storage
        self.contentType = contentType
    }

    /// 请求体字节数（内存长度或文件长度）。
    public var byteCount: Int {
        switch storage {
        case .memory(let data): return data.count
        case .file(let file): return file.byteCount
        }
    }

    public var memoryData: Data? {
        if case .memory(let data) = storage { return data }
        return nil
    }

    public var file: RequestBodyFile? {
        if case .file(let file) = storage { return file }
        return nil
    }
}

/// 把 `RequestBody` 编码成字节。纯函数、无网络、可单测。
///
/// 两条编码路径：
/// - `encode(_:resolver:)`：内存版（全部拼成一个 `Data`），保留给旧调用 / 单测对照用；
/// - `encodeForUpload(_:resolver:directory:)`：上传用。小块请求体仍进内存；下面这些情况**直接流式写到临时文件**，
///   `HTTPClient` 再用 `uploadTask(with:fromFile:)` 发，不把整份请求体读进内存：
///   - multipart 含**文件分片**（文件分片用 `FileHandle` 按 `fileCopyChunkSize` 分块拷贝，从不整块 `Data(contentsOf:)`）；
///   - raw / form / 纯文本 multipart 编码后超过 `streamingThreshold`；
///   - binary base64 估算解码后超过 `streamingThreshold`（按 4 个字符一组分块解码写文件）。
public enum BodyEncoder {
    /// 超过这个字节数的请求体落盘（256 KB）。
    public static let streamingThreshold = 256 * 1024
    /// multipart 文件分片流式拷贝时的分块大小（256 KB）。
    public static let fileCopyChunkSize = 256 * 1024
    /// base64 流式解码时每批处理的字符数（必须是 4 的倍数）。
    static let base64ChunkCharacters = 256 * 1024

    /// `form-urlencoded` 允许原样保留的字符（其余都要百分号编码）。
    private static let formURLEncodedAllowed: CharacterSet = {
        var set = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        set.insert(charactersIn: "-._*~")
        return set
    }()

    /// 返回 nil 表示没有请求体（`.none`）。
    ///
    /// `.binaryFile`（项目 `.trequest/files/<sha>.bin` 引用）需要 `binaryFileBaseDirectory`（= 项目 `.trequest/` 目录）
    /// 才能解析；没传 / 文件缺失抛 `binaryFileUnavailable`，sha256 不符抛 `binaryFileCorrupted`。
    public static func encode(
        _ body: RequestBody,
        resolver: VariableResolver,
        binaryFileBaseDirectory: URL? = nil
    ) throws -> EncodedBody? {
        switch body {
        case .none:
            return nil

        case .raw(let text, let contentType):
            let resolved = resolver.resolve(text)
            let resolvedContentType = contentType.trimmingCharacters(in: .whitespacesAndNewlines)
            return EncodedBody(
                data: Data(resolved.utf8),
                contentType: resolvedContentType.isEmpty ? nil : resolvedContentType
            )

        case .formUrlEncoded(let items):
            let encoded = formURLEncodedString(items: items, resolver: resolver)
            return EncodedBody(
                data: Data(encoded.utf8),
                contentType: "application/x-www-form-urlencoded; charset=utf-8"
            )

        case .multipart(let parts):
            let boundary = makeBoundary()
            let data = try multipartData(parts: parts, boundary: boundary, resolver: resolver)
            return EncodedBody(data: data, contentType: "multipart/form-data; boundary=\(boundary)")

        case .binary(let base64):
            let cleaned = base64.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty {
                return EncodedBody(data: Data(), contentType: "application/octet-stream")
            }
            guard let data = Data(base64Encoded: cleaned, options: [.ignoreUnknownCharacters]) else {
                throw BodyEncoderError.invalidBase64
            }
            return EncodedBody(data: data, contentType: "application/octet-stream")

        case .binaryFile(let path, _, let sha256):
            let url = try validatedBinaryFileURL(path: path, baseDirectory: binaryFileBaseDirectory)
            let data = try readVerifiedBinaryFile(url, path: path, expectedSHA256: sha256)
            return EncodedBody(data: data, contentType: "application/octet-stream")
        }
    }

    // MARK: - 上传用编码（大请求体落盘）

    /// 上传用编码：小块留在内存，大请求体 / 含文件的 multipart / 大 base64 流式写到 `directory` 下的临时文件。
    ///
    /// - Parameter directory: 请求体临时文件目录；调用方（`RequestPreparer`）传项目 `.trequest/cache/`
    ///   或 nil 用系统临时目录 `tRequest-request-body-cache/`。
    /// - Returns: nil 表示没有请求体（`.none`）。
    public static func encodeForUpload(
        _ body: RequestBody,
        resolver: VariableResolver,
        directory: URL = RequestBodyFile.defaultDirectory(),
        binaryFileBaseDirectory: URL? = nil
    ) throws -> EncodedBodyOutput? {
        switch body {
        case .none:
            return nil

        case .raw(let text, let contentType):
            let resolved = resolver.resolve(text)
            let resolvedContentType = contentType.trimmingCharacters(in: .whitespacesAndNewlines)
            let data = Data(resolved.utf8)
            return try spillToFileIfNeeded(
                data,
                contentType: resolvedContentType.isEmpty ? nil : resolvedContentType,
                directory: directory
            )

        case .formUrlEncoded(let items):
            let encoded = formURLEncodedString(items: items, resolver: resolver)
            return try spillToFileIfNeeded(
                Data(encoded.utf8),
                contentType: "application/x-www-form-urlencoded; charset=utf-8",
                directory: directory
            )

        case .multipart(let parts):
            let boundary = makeBoundary()
            let contentType = "multipart/form-data; boundary=\(boundary)"
            let hasFilePart = parts.contains {
                if case .file = $0 { return true }
                return false
            }
            if hasFilePart {
                // 含文件分片：始终流式落盘（哪怕文件很小），文件从不整块进内存。
                let file = try streamMultipartToFile(parts: parts, boundary: boundary, resolver: resolver, directory: directory)
                return EncodedBodyOutput(storage: .file(file), contentType: contentType)
            }
            // 纯文本分片：先按内存拼（通常很小）；超过阈值再落盘。
            let data = try multipartData(parts: parts, boundary: boundary, resolver: resolver)
            return try spillToFileIfNeeded(data, contentType: contentType, directory: directory)

        case .binary(let base64):
            // 估算解码后大小（base64 文本长度 × 3 / 4）；小内容走旧内存路径，行为完全一致。
            guard base64.utf8.count * 3 / 4 > streamingThreshold else {
                guard let legacy = try encode(body, resolver: resolver) else { return nil }
                return EncodedBodyOutput(storage: .memory(legacy.data), contentType: legacy.contentType)
            }
            let file = try streamBase64ToFile(base64, directory: directory)
            return EncodedBodyOutput(storage: .file(file), contentType: "application/octet-stream")

        case .binaryFile(let path, _, let sha256):
            // 项目 `.trequest/files/<sha>.bin`：校验 sha256 后流式复制到请求体临时文件（不整份进内存）。
            let url = try validatedBinaryFileURL(path: path, baseDirectory: binaryFileBaseDirectory)
            let byteCount = try verifiedBinaryFileByteCount(url, path: path, expectedSHA256: sha256)
            let file = try copyBinaryFileToBodyFile(url, byteCount: byteCount, path: path, directory: directory)
            return EncodedBodyOutput(storage: .file(file), contentType: "application/octet-stream")
        }
    }

    // MARK: - 二进制请求体文件引用（`.trequest/files/<sha>.bin`）

    /// 解析 `.binaryFile(path:…)` 对应的磁盘 URL：`baseDirectory` 是项目 `.trequest/` 目录；
    /// 没传 / 路径不合法 / 文件不存在 → `binaryFileUnavailable`。
    static func validatedBinaryFileURL(path: String, baseDirectory: URL?) throws -> URL {
        guard let baseDirectory, BinaryBodyStorage.isValidRelativePath(path) else {
            throw BodyEncoderError.binaryFileUnavailable(path)
        }
        let url = baseDirectory.appendingPathComponent(path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw BodyEncoderError.binaryFileUnavailable(path)
        }
        return url
    }

    /// 流式计算文件 sha256（小写十六进制；256 KB 分块，不整份读进内存）。
    static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw BodyEncoderError.binaryFileUnavailable(url.lastPathComponent)
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data
            do {
                chunk = try handle.read(upToCount: fileCopyChunkSize) ?? Data()
            } catch {
                throw BodyEncoderError.binaryFileUnavailable(url.lastPathComponent)
            }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 校验文件存在 + sha256（有记录时），返回字节数。sha256 不符 → `binaryFileCorrupted`。
    static func verifiedBinaryFileByteCount(_ url: URL, path: String, expectedSHA256: String) throws -> Int {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch {
            throw BodyEncoderError.binaryFileUnavailable(path)
        }
        let byteCount = (attributes[.size] as? NSNumber)?.intValue ?? 0
        if !expectedSHA256.isEmpty {
            let actual = try sha256Hex(ofFileAt: url)
            guard actual == expectedSHA256.lowercased() else {
                throw BodyEncoderError.binaryFileCorrupted(path)
            }
        }
        return byteCount
    }

    /// 读入内存并校验（`encode(_:resolver:)` 内存路径用）。
    static func readVerifiedBinaryFile(_ url: URL, path: String, expectedSHA256: String) throws -> Data {
        _ = try verifiedBinaryFileByteCount(url, path: path, expectedSHA256: expectedSHA256)
        do {
            return try Data(contentsOf: url)
        } catch {
            throw BodyEncoderError.binaryFileUnavailable(path)
        }
    }

    /// 把项目里的二进制文件按块复制到请求体临时文件（上传路径；`HTTPClient` 用 `uploadTask(with:fromFile:)` 发）。
    static func copyBinaryFileToBodyFile(_ sourceURL: URL, byteCount: Int, path: String, directory: URL) throws -> RequestBodyFile {
        RequestBodyFile.prepareCacheDirectory(directory)
        let destinationURL = RequestBodyFile.makeTemporaryFileURL(in: directory)
        guard FileManager.default.createFile(atPath: destinationURL.path, contents: nil) else {
            throw BodyEncoderError.outputWriteFailed(destinationURL.path, "无法创建请求体临时文件")
        }
        SecureFilePermissions.hardenFile(destinationURL)
        let source: FileHandle
        do {
            source = try FileHandle(forReadingFrom: sourceURL)
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            throw BodyEncoderError.binaryFileUnavailable(path)
        }
        defer { try? source.close() }
        let destination: FileHandle
        do {
            destination = try FileHandle(forWritingTo: destinationURL)
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            throw BodyEncoderError.outputWriteFailed(destinationURL.path, error.localizedDescription)
        }
        var written = 0
        do {
            while true {
                let chunk = try source.read(upToCount: fileCopyChunkSize) ?? Data()
                if chunk.isEmpty { break }
                try destination.write(contentsOf: chunk)
                written += chunk.count
            }
            try destination.close()
        } catch {
            try? destination.close()
            try? FileManager.default.removeItem(at: destinationURL)
            throw BodyEncoderError.outputWriteFailed(destinationURL.path, error.localizedDescription)
        }
        return RequestBodyFile(fileURL: destinationURL, byteCount: written > 0 ? written : byteCount, ownsFile: true)
    }

    // MARK: - form-urlencoded

    /// `application/x-www-form-urlencoded` 字符串（空格编码成 `%20`，不引入 `+` 的歧义）。
    /// 只编码启用的、key 非空的条目；解析后 key 变成空串的条目也跳过（与 `RequestPreparer` 一致，不发 `=value`）。
    public static func formURLEncodedString(items: [KeyValueItem], resolver: VariableResolver = VariableResolver()) -> String {
        var parts: [String] = []
        for item in items where item.isUsable {
            let resolvedKey = resolver.resolve(item.key)
            guard !resolvedKey.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let key = percentEncode(resolvedKey)
            let value = percentEncode(resolver.resolve(item.value))
            parts.append("\(key)=\(value)")
        }
        return parts.joined(separator: "&")
    }

    static func percentEncode(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: formURLEncodedAllowed) ?? text
    }

    // MARK: - multipart

    /// 生成 multipart 边界（`----tRequestBoundary<hex>`）。
    public static func makeBoundary() -> String {
        "----tRequestBoundary\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24))"
    }

    /// 组装 `multipart/form-data` 字节（内存版，整份返回一个 `Data`；旧 API 保留给测试对照 / 小请求体）。
    ///
    /// - text 分片写 `Content-Disposition: form-data; name="…"`；
    /// - file 分片从磁盘读取，带上 `filename` 与 `Content-Type`（默认 `application/octet-stream`）。
    public static func multipartData(parts: [MultipartPart], boundary: String, resolver: VariableResolver = VariableResolver()) throws -> Data {
        var sink = DataMultipartSink()
        try emitMultipart(parts: parts, boundary: boundary, resolver: resolver, sink: &sink)
        return sink.data
    }

    /// 流式把 multipart 写到临时文件：字节布局与 `multipartData` 完全一致，只是文件分片按 `fileCopyChunkSize` 分块拷贝。
    ///
    /// - Returns: 请求体文件 + 文件分片一共拷贝了多少个分块（单测据此断言确实分块读写）。
    static func streamMultipart(
        parts: [MultipartPart],
        boundary: String,
        resolver: VariableResolver,
        directory: URL
    ) throws -> (file: RequestBodyFile, chunkCount: Int) {
        RequestBodyFile.prepareCacheDirectory(directory)
        let url = RequestBodyFile.makeTemporaryFileURL(in: directory)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw BodyEncoderError.outputWriteFailed(url.path, "无法创建请求体临时文件")
        }
        // 请求体里可能有上传的文件内容 / 大文本：落盘即收紧到 0600（只给当前用户读）。
        SecureFilePermissions.hardenFile(url)
        do {
            let handle: FileHandle
            do {
                handle = try FileHandle(forWritingTo: url)
            } catch {
                throw BodyEncoderError.outputWriteFailed(url.path, error.localizedDescription)
            }
            var sink = FileMultipartSink(handle: handle, chunkSize: fileCopyChunkSize, outputPath: url.path)
            do {
                try emitMultipart(parts: parts, boundary: boundary, resolver: resolver, sink: &sink)
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            let file = RequestBodyFile(fileURL: url, byteCount: sink.bytesWritten, ownsFile: true)
            return (file, sink.chunkCount)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// `streamMultipart` 的简单包装（只要文件）。
    static func streamMultipartToFile(
        parts: [MultipartPart],
        boundary: String,
        resolver: VariableResolver,
        directory: URL
    ) throws -> RequestBodyFile {
        try streamMultipart(parts: parts, boundary: boundary, resolver: resolver, directory: directory).file
    }

    /// 按 `multipartData` 的字节布局写进 `sink`（内存 `Data` 和磁盘文件两条路共用这一份布局逻辑）。
    private static func emitMultipart<S: MultipartSink>(
        parts: [MultipartPart],
        boundary: String,
        resolver: VariableResolver,
        sink: inout S
    ) throws {
        let crlf = "\r\n"

        for part in parts {
            switch part {
            case .text(let name, let value):
                let resolvedName = escapeHeaderValue(resolver.resolve(name))
                let resolvedValue = resolver.resolve(value)
                try sink.write(Data("--\(boundary)\(crlf)".utf8))
                try sink.write(Data("Content-Disposition: form-data; name=\"\(resolvedName)\"\(crlf)\(crlf)".utf8))
                try sink.write(Data(resolvedValue.utf8))
                try sink.write(Data(crlf.utf8))

            case .file(let name, let path, let contentType):
                let resolvedName = escapeHeaderValue(resolver.resolve(name))
                let resolvedPath = resolver.resolve(path)
                // M3：路径为空 / 含 NUL / 指向目录 → 清晰报错（不是 fileNotFound）。
                let fileURL = try validatedFileURL(resolvedPath: resolvedPath)
                // L1：Content-Type 也净化（只保留第一个 CR/LF 之前、去掉控制字符），防 multipart 体内注入伪造分片头。
                let effectiveContentType = sanitizeContentTypeHeader(contentType)
                    ?? (defaultContentType(forExtension: fileURL.pathExtension) ?? "application/octet-stream")
                try sink.write(Data("--\(boundary)\(crlf)".utf8))
                try sink.write(Data("Content-Disposition: form-data; name=\"\(resolvedName)\"; filename=\"\(escapeHeaderValue(fileURL.lastPathComponent))\"\(crlf)".utf8))
                try sink.write(Data("Content-Type: \(effectiveContentType)\(crlf)\(crlf)".utf8))
                try sink.copyFile(at: fileURL, displayPath: resolvedPath)
                try sink.write(Data(crlf.utf8))
            }
        }
        try sink.write(Data("--\(boundary)--\(crlf)".utf8))
    }

    /// 常见的几个扩展名猜个 Content-Type，其余走 octet-stream。
    static func defaultContentType(forExtension pathExtension: String) -> String? {
        switch pathExtension.lowercased() {
        case "json": return "application/json"
        case "xml": return "application/xml"
        case "txt", "log", "csv": return "text/plain"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "pdf": return "application/pdf"
        default: return nil
        }
    }

    /// 头部参数（字段名 / 文件名）净化：引号与反斜杠转义，CR / LF / NUL / 其它控制字符直接去掉，避免破坏 multipart 结构。
    static func escapeHeaderValue(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x5C: out += "\\\\"
            case 0x22: out += "\\\""
            case 0x00..<0x20, 0x7F: continue
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// multipart `Content-Type` 头值净化（L1）：只保留第一个 CR / LF 之前的内容、去掉其它控制字符并 trim；
    /// 结果为空返回 nil（调用方回退默认类型）。策略是「替换成安全值」而不是报错——与 name / filename 的净化一致。
    static func sanitizeContentTypeHeader(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var scalars = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            if scalar.value == 0x0A || scalar.value == 0x0D { break }
            if scalar.value < 0x20 || scalar.value == 0x7F { continue }
            scalars.append(scalar)
        }
        let cleaned = String(scalars).trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// 校验 multipart 文件路径：空串 / 含 NUL → `invalidFilePath`；目录 → `invalidFilePath`；不存在 → `fileNotFound`。
    static func validatedFileURL(resolvedPath: String) throws -> URL {
        if resolvedPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw BodyEncoderError.invalidFilePath(resolvedPath, "路径为空")
        }
        if resolvedPath.unicodeScalars.contains(where: { $0.value == 0x00 }) {
            throw BodyEncoderError.invalidFilePath(HTTPHeaderValidation.safeDisplay(resolvedPath), "路径包含空字节（NUL）")
        }
        let fileURL = URL(fileURLWithPath: resolvedPath)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory) else {
            throw BodyEncoderError.fileNotFound(resolvedPath)
        }
        if isDirectory.boolValue {
            throw BodyEncoderError.invalidFilePath(resolvedPath, "路径指向目录，multipart 文件片段只能是普通文件")
        }
        return fileURL
    }

    // MARK: - multipart 文件引用（M3：项目目录外文件提示用）

    /// multipart 文件分片的引用信息：解析后的字段名、规范化后的真实路径、文件大小。
    struct MultipartFileReference: Equatable, Sendable {
        let fieldName: String
        let resolvedURL: URL
        let byteCount: Int?
    }

    /// 列出 multipart 里所有文件分片（变量已解析、路径已 `standardizedFileURL` + `resolvingSymlinksInPath`）。
    /// 空路径 / 含 NUL 的条目跳过（编码时由 `validatedFileURL` 报错），不在这里抛。
    static func multipartFileReferences(parts: [MultipartPart], resolver: VariableResolver) -> [MultipartFileReference] {
        var references: [MultipartFileReference] = []
        for part in parts {
            guard case .file(let name, let path, _) = part else { continue }
            let resolvedPath = resolver.resolve(path)
            guard !resolvedPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            guard !resolvedPath.unicodeScalars.contains(where: { $0.value == 0x00 }) else { continue }
            let url = URL(fileURLWithPath: resolvedPath).standardizedFileURL.resolvingSymlinksInPath()
            var byteCount: Int?
            if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
               (attributes[.type] as? FileAttributeType) == .typeRegular {
                byteCount = (attributes[.size] as? NSNumber)?.intValue
            }
            references.append(MultipartFileReference(
                fieldName: resolver.resolve(name),
                resolvedURL: url,
                byteCount: byteCount
            ))
        }
        return references
    }

    // MARK: - binary base64（流式解码）

    /// 把 base64 文本流式解码写到临时文件（按 4 个字符一组、每批最多 `base64ChunkCharacters` 个字符）。
    ///
    /// 忽略空白（空格 / 换行 / 制表符）；遇到 `=` 补位后忽略剩余内容（与 `Data(base64Encoded:options: .ignoreUnknownCharacters)` 一致）；
    /// 其它非法字符或无法解码的尾巴抛 `invalidBase64`。
    static func streamBase64ToFile(_ base64: String, directory: URL) throws -> RequestBodyFile {
        RequestBodyFile.prepareCacheDirectory(directory)
        let url = RequestBodyFile.makeTemporaryFileURL(in: directory)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw BodyEncoderError.outputWriteFailed(url.path, "无法创建请求体临时文件")
        }
        SecureFilePermissions.hardenFile(url)
        do {
            let handle: FileHandle
            do {
                handle = try FileHandle(forWritingTo: url)
            } catch {
                throw BodyEncoderError.outputWriteFailed(url.path, error.localizedDescription)
            }
            var written = 0
            do {
                written = try decodeBase64Stream(base64) { chunk in
                    do {
                        try handle.write(contentsOf: chunk)
                    } catch {
                        throw BodyEncoderError.outputWriteFailed(url.path, error.localizedDescription)
                    }
                }
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            return RequestBodyFile(fileURL: url, byteCount: written, ownsFile: true)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// 流式 base64 解码：逐字符扫描（不复制整串），凑够 `base64ChunkCharacters` 个字符就按 4 的倍数解码一批写给 `write`。
    /// 返回写出的总字节数。
    static func decodeBase64Stream(_ base64: String, write: (Data) throws -> Void) throws -> Int {
        var pending: [UInt8] = []
        pending.reserveCapacity(base64ChunkCharacters + 4)
        var written = 0
        var sawPadding = false

        func flush(upTo length: Int) throws {
            guard length > 0 else { return }
            let piece = Data(pending[0..<length])
            pending.removeFirst(length)
            guard let decoded = Data(base64Encoded: piece) else {
                throw BodyEncoderError.invalidBase64
            }
            if !decoded.isEmpty {
                try write(decoded)
                written += decoded.count
            }
        }

        for byte in base64.utf8 {
            if sawPadding {
                // 补位后只再收一个 '='（最多两个补位，凑满最后一组），其它字符一律忽略（与 ignoreUnknownCharacters 一致）。
                if byte == 0x3D, pending.count % 4 != 0 {
                    pending.append(byte)
                }
                continue
            }
            switch byte {
            case 0x20, 0x0A, 0x0D, 0x09:
                continue
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2B, 0x2F:
                pending.append(byte)
            case 0x3D: // '='
                pending.append(byte)
                sawPadding = true
            default:
                throw BodyEncoderError.invalidBase64
            }
            if !sawPadding, pending.count >= base64ChunkCharacters {
                // base64ChunkCharacters 是 4 的倍数，这里整批解码不会劈开编码组。
                try flush(upTo: base64ChunkCharacters)
            }
        }
        if !pending.isEmpty {
            // 尾部：凑满整组的先按组解，剩下的带补位交给 Foundation（容忍省略补位之外的任何尾巴都算非法）。
            let tail = Data(pending)
            guard let decoded = Data(base64Encoded: tail, options: [.ignoreUnknownCharacters]) else {
                throw BodyEncoderError.invalidBase64
            }
            if !decoded.isEmpty {
                try write(decoded)
                written += decoded.count
            }
        }
        return written
    }

    // MARK: - 落盘辅助

    /// 内存编码结果超过 `streamingThreshold` 时写到临时文件，否则保持内存。
    private static func spillToFileIfNeeded(_ data: Data, contentType: String?, directory: URL) throws -> EncodedBodyOutput {
        guard data.count > streamingThreshold else {
            return EncodedBodyOutput(storage: .memory(data), contentType: contentType)
        }
        RequestBodyFile.prepareCacheDirectory(directory)
        let url = RequestBodyFile.makeTemporaryFileURL(in: directory)
        do {
            try data.write(to: url)
            SecureFilePermissions.hardenFile(url)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw BodyEncoderError.outputWriteFailed(url.path, error.localizedDescription)
        }
        let file = RequestBodyFile(fileURL: url, byteCount: data.count, ownsFile: true)
        return EncodedBodyOutput(storage: .file(file), contentType: contentType)
    }
}

// MARK: - multipart 输出端

/// multipart 字节流的出口：内存 `Data`（旧 API）或磁盘文件（流式）。
private protocol MultipartSink {
    mutating func write(_ data: Data) throws
    /// 把磁盘上的文件内容追加进来（不计入片段边界字节）。
    mutating func copyFile(at url: URL, displayPath: String) throws
}

private struct DataMultipartSink: MultipartSink {
    var data = Data()

    mutating func write(_ data: Data) throws {
        self.data.append(data)
    }

    mutating func copyFile(at url: URL, displayPath: String) throws {
        let fileData: Data
        do {
            fileData = try Data(contentsOf: url)
        } catch {
            throw BodyEncoderError.fileUnreadable(displayPath, error.localizedDescription)
        }
        data.append(fileData)
    }
}

/// 流式文件出口：`FileHandle` 写；文件分片按 `chunkSize` 分块读、分块写，从不把整个文件读进内存。
private struct FileMultipartSink: MultipartSink {
    let handle: FileHandle
    let chunkSize: Int
    let outputPath: String
    private(set) var bytesWritten = 0
    private(set) var chunkCount = 0

    mutating func write(_ data: Data) throws {
        do {
            try handle.write(contentsOf: data)
        } catch {
            throw BodyEncoderError.outputWriteFailed(outputPath, error.localizedDescription)
        }
        bytesWritten += data.count
    }

    mutating func copyFile(at url: URL, displayPath: String) throws {
        let source: FileHandle
        do {
            source = try FileHandle(forReadingFrom: url)
        } catch {
            throw BodyEncoderError.fileUnreadable(displayPath, error.localizedDescription)
        }
        defer { try? source.close() }
        while true {
            // 每块单独包一层 autoreleasepool：Foundation 的 FileHandle 读写可能留下自动释放对象，
            // 大文件（几千块）不包会把它们攒到外层 runloop 才释放。
            let chunk: Data?
            do {
                chunk = try autoreleasepool {
                    try source.read(upToCount: chunkSize)
                }
            } catch {
                throw BodyEncoderError.fileUnreadable(displayPath, error.localizedDescription)
            }
            guard let chunk, !chunk.isEmpty else { break }
            do {
                try autoreleasepool {
                    try handle.write(contentsOf: chunk)
                }
            } catch {
                throw BodyEncoderError.outputWriteFailed(outputPath, error.localizedDescription)
            }
            bytesWritten += chunk.count
            chunkCount += 1
        }
    }
}
