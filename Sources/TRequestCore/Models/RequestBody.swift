import Foundation

/// multipart/form-data 的一个分片。
public enum MultipartPart: Codable, Hashable, Sendable {
    case text(name: String, value: String)
    case file(name: String, path: String, contentType: String?)

    public var name: String {
        switch self {
        case .text(let name, _), .file(let name, _, _):
            return name
        }
    }

    enum CodingKeys: String, CodingKey {
        case type, name, value, path, contentType
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = ((try? container.decodeIfPresent(String.self, forKey: .type)) ?? "text").lowercased()
        let name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? ""
        switch type {
        case "file":
            let path = (try? container.decodeIfPresent(String.self, forKey: .path)) ?? ""
            let contentType = try? container.decodeIfPresent(String.self, forKey: .contentType)
            self = .file(name: name, path: path, contentType: contentType)
        default:
            let value = (try? container.decodeIfPresent(String.self, forKey: .value)) ?? ""
            self = .text(name: name, value: value)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let name, let value):
            try container.encode("text", forKey: .type)
            try container.encode(name, forKey: .name)
            try container.encode(value, forKey: .value)
        case .file(let name, let path, let contentType):
            try container.encode("file", forKey: .type)
            try container.encode(name, forKey: .name)
            try container.encode(path, forKey: .path)
            try container.encodeIfPresent(contentType, forKey: .contentType)
        }
    }
}

/// 请求体。全部枚举 case 都可 Codable，JSON 用 `type` 判别字段。
public enum RequestBody: Codable, Hashable, Sendable {
    /// 无请求体。
    case none
    /// 原始文本：JSON / XML / 纯文本都走这里，contentType 决定编码。
    case raw(text: String, contentType: String)
    /// application/x-www-form-urlencoded。
    case formUrlEncoded([KeyValueItem])
    /// multipart/form-data。
    case multipart([MultipartPart])
    /// 二进制（base64 存放，避免 JSON 里放裸字节）。
    /// 小内容（< `BinaryBodyStorage.inlineThreshold`）与旧项目用这种内联形态。
    case binary(base64: String)
    /// 大二进制请求体的文件引用（P0-E）：数据落在项目 `.trequest/<path>`（`files/<sha256>.bin`），
    /// 集合 JSON 只写引用（`path` 相对 `.trequest/`、`byteCount`、`sha256`）。
    /// `ProjectStore` 保存时把 ≥ 16 KB 的 `.binary(base64:)` 自动外置成这个 case，加载时校验并读回成 `.binary(base64:)`；
    /// 只有文件缺失 / 校验失败时才会留在内存里（发送时 `BodyEncoder` 给明确错误，不静默发空 body）。
    case binaryFile(path: String, byteCount: Int, sha256: String)

    // MARK: - 便利构造

    public static func rawJSON(_ text: String) -> RequestBody { .raw(text: text, contentType: "application/json") }
    public static func rawXML(_ text: String) -> RequestBody { .raw(text: text, contentType: "application/xml") }
    public static func rawText(_ text: String) -> RequestBody { .raw(text: text, contentType: "text/plain") }
    public static func binary(data: Data) -> RequestBody { .binary(base64: data.base64EncodedString()) }

    /// 是否真的空（`.none`，或 raw 文本为空且没有文件分片）。
    public var isEmpty: Bool {
        switch self {
        case .none:
            return true
        case .raw(let text, _):
            return text.isEmpty
        case .formUrlEncoded(let items):
            return !items.contains { $0.isUsable }
        case .multipart(let parts):
            return parts.isEmpty
        case .binary(let base64):
            return base64.isEmpty
        case .binaryFile(_, let byteCount, _):
            return byteCount <= 0
        }
    }

    /// 界面展示用类型名。
    public var kindName: String {
        switch self {
        case .none: return "none"
        case .raw: return "raw"
        case .formUrlEncoded: return "form-urlencoded"
        case .multipart: return "multipart"
        case .binary, .binaryFile: return "binary"
        }
    }

    /// 二进制请求体的字节数（`.binary` 用 base64 估算 / 解码；`.binaryFile` 直接取记录的字节数；其它类型 nil）。
    public var binaryByteCount: Int? {
        switch self {
        case .binary(let base64):
            if let data = Data(base64Encoded: base64, options: [.ignoreUnknownCharacters]) {
                return data.count
            }
            return base64.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : base64.count / 4 * 3
        case .binaryFile(_, let byteCount, _):
            return byteCount
        default:
            return nil
        }
    }

    // MARK: - Codable

    enum CodingKeys: String, CodingKey {
        case type, text, contentType, items, parts, base64
        case binaryFile, byteCount, sha256
    }

    public init(from decoder: Decoder) throws {
        // 兼容直接写 null / 缺字段：视为 none。
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = ((try? container.decodeIfPresent(String.self, forKey: .type)) ?? "none").lowercased()
        switch type {
        case "rawjson", "rawxml", "rawtext", "rawjsonstring":
            // 老式/手写配置：只有 text 没有 contentType，按类型补默认值。
            let text = (try? container.decodeIfPresent(String.self, forKey: .text)) ?? ""
            let fallback: String
            switch type {
            case "rawjson", "rawjsonstring": fallback = "application/json"
            case "rawxml": fallback = "application/xml"
            default: fallback = "text/plain"
            }
            let contentType = (try? container.decodeIfPresent(String.self, forKey: .contentType)) ?? fallback
            self = .raw(text: text, contentType: contentType)
        case "raw":
            let text = (try? container.decodeIfPresent(String.self, forKey: .text)) ?? ""
            let contentType = (try? container.decodeIfPresent(String.self, forKey: .contentType)) ?? "text/plain"
            self = .raw(text: text, contentType: contentType)
        case "formurlencoded", "form", "urlencoded":
            let items = (try? container.decodeIfPresent([KeyValueItem].self, forKey: .items)) ?? []
            self = .formUrlEncoded(items)
        case "multipart":
            let parts = (try? container.decodeIfPresent([MultipartPart].self, forKey: .parts)) ?? []
            self = .multipart(parts)
        case "binary":
            // 新形态：文件引用（`binaryFile` 相对项目 `.trequest/`）；旧形态：内联 `base64`。两种都认。
            if let path = try? container.decodeIfPresent(String.self, forKey: .binaryFile), !path.isEmpty {
                let byteCount = (try? container.decodeIfPresent(Int.self, forKey: .byteCount)) ?? 0
                let sha256 = (try? container.decodeIfPresent(String.self, forKey: .sha256)) ?? ""
                self = .binaryFile(path: path, byteCount: max(byteCount, 0), sha256: sha256)
            } else {
                let base64 = (try? container.decodeIfPresent(String.self, forKey: .base64)) ?? ""
                self = .binary(base64: base64)
            }
        default:
            self = .none
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .none:
            try container.encode("none", forKey: .type)
        case .raw(let text, let contentType):
            try container.encode("raw", forKey: .type)
            try container.encode(text, forKey: .text)
            try container.encode(contentType, forKey: .contentType)
        case .formUrlEncoded(let items):
            try container.encode("formUrlEncoded", forKey: .type)
            try container.encode(items, forKey: .items)
        case .multipart(let parts):
            try container.encode("multipart", forKey: .type)
            try container.encode(parts, forKey: .parts)
        case .binary(let base64):
            try container.encode("binary", forKey: .type)
            try container.encode(base64, forKey: .base64)
        case .binaryFile(let path, let byteCount, let sha256):
            try container.encode("binary", forKey: .type)
            try container.encode(path, forKey: .binaryFile)
            try container.encode(byteCount, forKey: .byteCount)
            if !sha256.isEmpty {
                try container.encode(sha256, forKey: .sha256)
            }
        }
    }
}
