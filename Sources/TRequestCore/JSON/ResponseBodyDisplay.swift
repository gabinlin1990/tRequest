import Foundation

public extension HTTPResponse {
    /// 按名称大小写不敏感取响应头（没有返回 nil）。
    func headerValue(_ name: String) -> String? {
        if let exact = headers[name] { return exact }
        let lowered = name.lowercased()
        for (key, value) in headers where key.lowercased() == lowered {
            return value
        }
        return nil
    }

    /// 响应头里的 Content-Type（没有就是 nil）。
    var contentType: String? { headerValue("Content-Type") }
}

/// 响应体的类型（决定响应体查看器默认用哪种显示方式）。
public enum ResponseBodyKind: String, Sendable, Equatable {
    case json
    case html
    case xml
    case text
    case image
    case binary
}

/// `Codable`（`ResponseExample.bodyKind` 落盘用）：未知字符串 / 非字符串一律回退 `.text`，不抛错。
extension ResponseBodyKind: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        self = ResponseBodyKind(rawValue: raw) ?? .text
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// 已知可交给 `NSImage` 预览的栅格图片格式（`image/svg+xml` 不算：按 XML 文本处理，不做图片预览）。
public enum ResponseImageFormat: String, Sendable, Equatable, CaseIterable {
    case png
    case jpeg
    case gif
    case webp
    case heic
    case heif
    case tiff
    case bmp
    case ico

    /// 「另存为…」默认扩展名（JPEG 用更常见的 jpg）。
    public var fileExtension: String { self == .jpeg ? "jpg" : rawValue }

    /// 规范 MIME 类型（魔数识别出格式、但响应没声明 Content-Type 时用于标签 / 信息行）。
    public var mimeType: String { "image/" + rawValue }

    /// 从 MIME 子类型（`image/` 之后、已小写）映射；未知子类型返回 nil。
    public init?(mimeSubtype: String) {
        switch mimeSubtype {
        case "png": self = .png
        case "jpeg", "jpg", "pjpeg": self = .jpeg
        case "gif": self = .gif
        case "webp": self = .webp
        case "heic": self = .heic
        case "heif": self = .heif
        case "tiff", "tif": self = .tiff
        case "bmp", "x-ms-bmp", "x-bmp": self = .bmp
        case "x-icon", "vnd.microsoft.icon", "icon": self = .ico
        default: return nil
        }
    }
}

/// 响应体分类结果：只看 Content-Type + 开头几 KB（魔数 / 控制字节），**不解码整段、不解析 JSON**。
///
/// 文本显示 / Pretty 格式化是分开的按需步骤（见 `ResponseTextSlice` 与 `AppModel.loadResponseText`）：
/// 分类不触发 `validateJSON` / `prettyJSON` / `tokenize`（`docs/MEMORY.md` §3.1 R3 / R4）。
public struct ResponseBodyDisplay: Equatable, Sendable {
    /// 展示截断阈值（按 `Character` 计）：超过就只显示前这么多字符。
    /// 200,000 个字符对纯 ASCII 响应约 200 KB。
    public static let defaultCharacterLimit = 200_000
    /// 分类嗅探最多读的字节数（Content-Type 之外只看开头 4 KB）。
    public static let sniffByteLimit = 4096

    public let kind: ResponseBodyKind
    /// 工具条上的小标签：JSON / HTML / XML / Text / Binary / 图片（image/png）。
    public let label: String
    /// 原始 Content-Type 头（可能带 charset 等参数；没有就是 nil）。
    public let contentType: String?
    /// 图片格式：只有 `.image` 且是已知可预览栅格格式时有值；
    /// 未知的 `image/x-foo` 仍归 `.image`，但这里为 nil（App 回退「无法解码 / 无法预览」）。
    public let imageFormat: ResponseImageFormat?

    public var isBinary: Bool { kind == .binary }
    public var isImage: Bool { kind == .image }
    /// 是否按 JSON 展示（Content-Type 含 json，或开头像 JSON；不看校验结果）。
    public var isJSON: Bool { kind == .json }
    /// 是否是可直接解码预览的图片（`.image` + 已知栅格格式）。
    public var isImagePreviewable: Bool { kind == .image && imageFormat != nil }

    /// 图片响应展示用的 MIME：优先响应头声明的 essence，其次由魔数识别的格式推出。
    public var imageMIMEType: String? {
        guard kind == .image else { return nil }
        let essence = Self.mediaEssence(contentType)
        if !essence.isEmpty { return essence }
        return imageFormat?.mimeType
    }

    /// 从响应体文件分类：最多读前 `sniffByteLimit` 字节（不解码整份、不解析 JSON）。
    public static func classify(contentType: String?, body: ResponseBody) -> ResponseBodyDisplay {
        let prefix = (try? body.readPrefix(maxBytes: sniffByteLimit)) ?? Data()
        return classify(contentType: contentType, prefix: prefix, byteCount: body.byteCount)
    }

    /// 用开头一段字节分类（调用方已读了前缀时用；不读文件）。
    ///
    /// 判定顺序：
    /// 1. Content-Type 的 essence 是 `image/*` 且不是 SVG（`image/svg+xml` 按 XML 文本处理）→ 图片；
    /// 2. 前缀含 NUL / 控制字符或不是合法 UTF-8（允许末尾切在多字节字符中间）→
    ///    若魔数是 PNG / JPEG / GIF / WebP → 图片，否则二进制；
    /// 3. 空 / 纯空白 → 文本；
    /// 4. Content-Type 含 `json`，或（不是 html/xml 声明且）前缀去空白后以 `{` 或 `[` 开头 → JSON（不校验）；
    /// 5. 其余按 Content-Type 归 HTML / XML / 文本。
    public static func classify(contentType: String?, prefix: Data, byteCount: Int? = nil) -> ResponseBodyDisplay {
        let essence = mediaEssence(contentType)

        if isImageEssence(essence) {
            let subtype = String(essence.dropFirst("image/".count))
            return makeImage(essence: essence, format: ResponseImageFormat(mimeSubtype: subtype), contentType: contentType)
        }

        guard let decoded = decodeTextPrefix(prefix) else {
            if let format = sniffImageFormat(prefix) {
                return makeImage(essence: nil, format: format, contentType: contentType)
            }
            return ResponseBodyDisplay(kind: .binary, label: "Binary", contentType: contentType, imageFormat: nil)
        }

        let trimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        let totalBytes = byteCount ?? prefix.count
        if trimmed.isEmpty, totalBytes <= prefix.count {
            // 空 body / 纯空白：当普通文本，不做 JSON 判定
            return ResponseBodyDisplay(kind: .text, label: "Text", contentType: contentType, imageFormat: nil)
        }

        let declaredJSON = JSONTools.isJSONContentType(contentType)
        let declaredMarkup = isMarkupEssence(essence)
        let kind: ResponseBodyKind
        if declaredJSON || (!declaredMarkup && looksLikeJSON(trimmed)) {
            kind = .json
        } else {
            kind = mediaKind(contentType)
        }
        return ResponseBodyDisplay(kind: kind, label: label(for: kind), contentType: contentType, imageFormat: nil)
    }

    /// 魔数嗅探（读前 12 字节即可）。
    static func sniffImageFormat(_ bytes: Data) -> ResponseImageFormat? {
        let head = [UInt8](bytes.prefix(12))
        if head.count >= 8,
           head[0] == 0x89, head[1] == 0x50, head[2] == 0x4E, head[3] == 0x47,
           head[4] == 0x0D, head[5] == 0x0A, head[6] == 0x1A, head[7] == 0x0A {
            return .png
        }
        if head.count >= 3, head[0] == 0xFF, head[1] == 0xD8, head[2] == 0xFF {
            return .jpeg
        }
        if head.count >= 6 {
            let header = Array(head[0..<6])
            if header == Array("GIF87a".utf8) || header == Array("GIF89a".utf8) {
                return .gif
            }
        }
        if head.count >= 12,
           Array(head[0..<4]) == Array("RIFF".utf8),
           Array(head[8..<12]) == Array("WEBP".utf8) {
            return .webp
        }
        return nil
    }

    // MARK: - 文本判定工具（ResponseTextSlice / RequestHistoryPreview 共用）

    /// 是否含二进制控制字节（NUL / 除 `\t \n \f \r` 外的控制字符 / DEL）。
    static func containsBinaryControlBytes(_ data: Data) -> Bool {
        for byte in data {
            if byte < 0x09 || (byte > 0x0D && byte < 0x20) || byte == 0x7F {
                return true
            }
        }
        return false
    }

    /// 解码一段字节前缀为文本（不看控制字符）。
    /// 允许末尾切在 UTF-8 多字节字符中间：把不完整的尾部字节去掉再解；不是合法 UTF-8 返回 nil。
    static func decodeUTF8Prefix(_ data: Data) -> String? {
        if data.isEmpty { return "" }
        if let text = String(data: data, encoding: .utf8) { return text }
        guard let trimmed = droppingIncompleteTrailingUTF8(data) else { return nil }
        return String(data: trimmed, encoding: .utf8)
    }

    /// 分类用：先看控制字节，再解码 UTF-8 前缀。
    static func decodeTextPrefix(_ data: Data) -> String? {
        if containsBinaryControlBytes(data) { return nil }
        return decodeUTF8Prefix(data)
    }

    /// 末尾若是不完整的 UTF-8 多字节序列，返回去掉它之后的字节；否则 nil。
    private static func droppingIncompleteTrailingUTF8(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { return data }
        var index = bytes.count - 1
        var continuationCount = 0
        while index >= 0, continuationCount < 3, (bytes[index] & 0xC0) == 0x80 {
            index -= 1
            continuationCount += 1
        }
        guard index >= 0 else { return nil }
        let lead = bytes[index]
        let expected: Int
        switch lead {
        case 0x00...0x7F: expected = 1
        case 0xC2...0xDF: expected = 2
        case 0xE0...0xEF: expected = 3
        case 0xF0...0xF4: expected = 4
        default: return nil
        }
        let actual = bytes.count - index
        if expected > actual {
            return data.prefix(index)
        }
        return nil
    }

    // MARK: - 内部

    private static func makeImage(essence: String?, format: ResponseImageFormat?, contentType: String?) -> ResponseBodyDisplay {
        let mime = essence.flatMap { $0.isEmpty ? nil : $0 } ?? format?.mimeType ?? "image"
        return ResponseBodyDisplay(
            kind: .image,
            label: "图片（\(mime)）",
            contentType: contentType,
            imageFormat: format
        )
    }

    private static func looksLikeJSON(_ trimmed: String) -> Bool {
        guard let first = trimmed.first else { return false }
        return first == "{" || first == "["
    }

    private static func isMarkupEssence(_ essence: String) -> Bool {
        essence.contains("html") || essence.contains("xml")
    }

    private static func mediaEssence(_ contentType: String?) -> String {
        guard let contentType else { return "" }
        let essence = contentType.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return essence.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// `image/*` 且不是 SVG（`image/svg+xml` 当 XML 文本）。
    private static func isImageEssence(_ essence: String) -> Bool {
        essence.hasPrefix("image/") && !essence.contains("svg")
    }

    private static func mediaKind(_ contentType: String?) -> ResponseBodyKind {
        let essence = mediaEssence(contentType)
        if essence.contains("html") { return .html }
        if essence.contains("xml") { return .xml }
        return .text
    }

    private static func label(for kind: ResponseBodyKind) -> String {
        switch kind {
        case .json: return "JSON"
        case .html: return "HTML"
        case .xml: return "XML"
        case .text: return "Text"
        case .image: return "图片"
        case .binary: return "Binary"
        }
    }
}
