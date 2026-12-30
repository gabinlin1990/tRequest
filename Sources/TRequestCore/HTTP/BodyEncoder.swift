import Foundation

/// 请求体编码器错误。
public enum BodyEncoderError: Error, LocalizedError, CustomStringConvertible {
    case fileNotFound(String)
    case fileUnreadable(String, String)
    case invalidBase64

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .fileNotFound(let path):
            return "multipart 文件不存在：\(path)"
        case .fileUnreadable(let path, let detail):
            return "multipart 文件读取失败：\(path)（\(detail)）"
        case .invalidBase64:
            return "binary 请求体的 base64 内容无法解码"
        }
    }
}

/// 编码后的请求体。
public struct EncodedBody: Sendable, Equatable {
    public var data: Data
    /// 由编码器决定的 Content-Type；请求里显式写了 Content-Type 头时以请求头为准。
    public var contentType: String?

    public init(data: Data, contentType: String? = nil) {
        self.data = data
        self.contentType = contentType
    }
}

/// 把 `RequestBody` 编码成字节。纯函数、无网络、可单测。
public enum BodyEncoder {
    /// `form-urlencoded` 允许原样保留的字符（其余都要百分号编码）。
    private static let formURLEncodedAllowed: CharacterSet = {
        var set = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        set.insert(charactersIn: "-._*~")
        return set
    }()

    /// 返回 nil 表示没有请求体（`.none`）。
    public static func encode(_ body: RequestBody, resolver: VariableResolver) throws -> EncodedBody? {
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
        }
    }

    // MARK: - form-urlencoded

    /// `application/x-www-form-urlencoded` 字符串（空格编码成 `%20`，不引入 `+` 的歧义）。
    /// 只编码启用的、key 非空的条目。
    public static func formURLEncodedString(items: [KeyValueItem], resolver: VariableResolver = VariableResolver()) -> String {
        var parts: [String] = []
        for item in items where item.isUsable {
            let key = percentEncode(resolver.resolve(item.key))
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

    /// 组装 `multipart/form-data` 字节。
    ///
    /// - text 分片写 `Content-Disposition: form-data; name="…"`；
    /// - file 分片从磁盘读取，带上 `filename` 与 `Content-Type`（默认 `application/octet-stream`）。
    public static func multipartData(parts: [MultipartPart], boundary: String, resolver: VariableResolver = VariableResolver()) throws -> Data {
        var data = Data()
        let crlf = "\r\n"

        for part in parts {
            switch part {
            case .text(let name, let value):
                let resolvedName = escapeHeaderValue(resolver.resolve(name))
                let resolvedValue = resolver.resolve(value)
                data.append(Data("--\(boundary)\(crlf)".utf8))
                data.append(Data("Content-Disposition: form-data; name=\"\(resolvedName)\"\(crlf)\(crlf)".utf8))
                data.append(Data(resolvedValue.utf8))
                data.append(Data(crlf.utf8))

            case .file(let name, let path, let contentType):
                let resolvedName = escapeHeaderValue(resolver.resolve(name))
                let resolvedPath = resolver.resolve(path)
                let fileURL = URL(fileURLWithPath: resolvedPath)
                guard FileManager.default.fileExists(atPath: fileURL.path) else {
                    throw BodyEncoderError.fileNotFound(resolvedPath)
                }
                let fileData: Data
                do {
                    fileData = try Data(contentsOf: fileURL)
                } catch {
                    throw BodyEncoderError.fileUnreadable(resolvedPath, error.localizedDescription)
                }
                let resolvedContentType = contentType?.trimmingCharacters(in: .whitespacesAndNewlines)
                let effectiveContentType = (resolvedContentType?.isEmpty == false)
                    ? resolvedContentType!
                    : (defaultContentType(forExtension: fileURL.pathExtension) ?? "application/octet-stream")
                data.append(Data("--\(boundary)\(crlf)".utf8))
                data.append(Data("Content-Disposition: form-data; name=\"\(resolvedName)\"; filename=\"\(escapeHeaderValue(fileURL.lastPathComponent))\"\(crlf)".utf8))
                data.append(Data("Content-Type: \(effectiveContentType)\(crlf)\(crlf)".utf8))
                data.append(fileData)
                data.append(Data(crlf.utf8))
            }
        }
        data.append(Data("--\(boundary)--\(crlf)".utf8))
        return data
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

    /// 头部参数里的引号要转义，避免破坏 multipart 结构。
    static func escapeHeaderValue(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
    }
}
