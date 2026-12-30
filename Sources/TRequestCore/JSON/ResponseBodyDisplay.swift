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

/// 响应体查看器要显示的派生数据：分类、截断后的文本、Pretty 文本。
///
/// 在响应到达时算一次（`AppModel.responseDisplay`），视图渲染时不再重复扫描 / 校验大文本。
public struct ResponseBodyDisplay: Equatable, Sendable {
    /// 展示截断阈值（按 `Character` 计）：超过就只显示前这么多字符。
    /// 200,000 个字符对纯 ASCII 响应约 200 KB。
    public static let defaultCharacterLimit = 200_000

    public let kind: ResponseBodyKind
    /// 工具条上的小标签：JSON / HTML / XML / Text / Binary / 图片（image/png）。
    public let label: String
    /// 原始 Content-Type 头（可能带 charset 等参数；没有就是 nil）。
    public let contentType: String?
    /// 解码后的文本（截断到 `characterLimit`）；图片 / 二进制响应为 nil。
    public let text: String?
    /// 解码后整段文本的字符数（未截断前）。
    public let totalCharacterCount: Int
    /// 是否因为超过 `characterLimit` 被截断。
    public let isTruncated: Bool
    /// 是否按 JSON 展示（Content-Type 含 json，或内容本身校验通过）。
    public let isJSON: Bool
    /// 只有「是 JSON + 没被截断 + 校验通过」才有：2 空格缩进、保序的格式化文本。
    public let prettyText: String?
    /// 图片格式：只有 `.image` 且是已知可预览栅格格式（png/jpeg/gif/webp/heic/heif/tiff/bmp/ico）时有值；
    /// 未知的 `image/x-foo` 仍归 `.image`，但这里为 nil（App 回退「无法解码 / 无法预览」）。
    public let imageFormat: ResponseImageFormat?

    public var isBinary: Bool { kind == .binary }
    public var isImage: Bool { kind == .image }
    /// 是否是可直接交给 `NSImage(data:)` 尝试解码的图片（`.image` + 已知栅格格式）。
    public var isImagePreviewable: Bool { kind == .image && imageFormat != nil }

    /// 图片响应展示用的 MIME：优先响应头声明的 essence，其次由魔数识别的格式推出。
    public var imageMIMEType: String? {
        guard kind == .image else { return nil }
        let essence = Self.mediaEssence(contentType)
        if !essence.isEmpty { return essence }
        return imageFormat?.mimeType
    }

    /// 从响应原始字节 + Content-Type 派生展示数据。
    ///
    /// 判定顺序：
    /// 1. Content-Type 的 essence 是 `image/*` 且不是 SVG（`image/svg+xml` 按 XML 文本处理）→ 图片：
    ///    `text == nil`（不生成乱码），标签「图片（<essence>）」。
    /// 2. 否则按 UTF-8 解码：能解码且没有控制字符（`\t \n \r \f` 除外）→ 文本；
    ///    不能解码时若字节是 PNG / JPEG / GIF / WebP 魔数 → 图片（按魔数识别格式）；
    ///    否则二进制（`text == nil`，不显示乱码）。
    /// 3. 空 body → 当普通文本（`text == ""`），不算 JSON。
    /// 4. Content-Type 含 `json`，或显示片段本身 `validateJSON` 通过 → JSON。
    /// 5. 其余按 Content-Type 归 HTML / XML / 文本。
    /// 6. Pretty 文本只对「JSON + 未截断 + 校验通过」生成；截断的 JSON 不给 Pretty（前缀一般不是合法 JSON）。
    public static func make(
        contentType: String?,
        body: Data,
        characterLimit: Int = ResponseBodyDisplay.defaultCharacterLimit
    ) -> ResponseBodyDisplay {
        let essence = mediaEssence(contentType)

        // 1. 响应头声明是图片（排除 SVG：它当 XML 文本）
        if isImageEssence(essence) {
            let subtype = String(essence.dropFirst("image/".count))
            return makeImage(essence: essence, format: ResponseImageFormat(mimeSubtype: subtype), contentType: contentType)
        }

        guard let decoded = decodeText(body) else {
            // 2. 非文本：能认出图片魔数就归图片，否则二进制
            if let format = sniffImageFormat(body) {
                return makeImage(essence: nil, format: format, contentType: contentType)
            }
            return ResponseBodyDisplay(
                kind: .binary,
                label: "Binary",
                contentType: contentType,
                text: nil,
                totalCharacterCount: 0,
                isTruncated: false,
                isJSON: false,
                prettyText: nil,
                imageFormat: nil
            )
        }

        let limit = max(characterLimit, 0)
        let total = decoded.count
        let truncated = total > limit
        let shown = truncated ? String(decoded.prefix(limit)) : decoded
        let trimmed = shown.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty {
            // 空 body / 纯空白：当普通文本，不做 JSON 判定
            return ResponseBodyDisplay(
                kind: .text,
                label: "Text",
                contentType: contentType,
                text: shown,
                totalCharacterCount: total,
                isTruncated: truncated,
                isJSON: false,
                prettyText: nil,
                imageFormat: nil
            )
        }

        let declaredJSON = JSONTools.isJSONContentType(contentType)
        let validates = JSONTools.validateJSON(shown).isValid
        let isJSON = declaredJSON || validates
        let kind: ResponseBodyKind
        if isJSON {
            kind = .json
        } else {
            kind = mediaKind(contentType)
        }
        var pretty: String?
        if kind == .json, !truncated, validates {
            pretty = JSONTools.prettyJSON(shown)
        }
        return ResponseBodyDisplay(
            kind: kind,
            label: label(for: kind),
            contentType: contentType,
            text: shown,
            totalCharacterCount: total,
            isTruncated: truncated,
            isJSON: kind == .json,
            prettyText: pretty,
            imageFormat: nil
        )
    }

    /// 图片展示数据：不产出文本（即使字节碰巧是合法 UTF-8），标签「图片（<MIME>）」。
    private static func makeImage(essence: String?, format: ResponseImageFormat?, contentType: String?) -> ResponseBodyDisplay {
        let mime = essence.flatMap { $0.isEmpty ? nil : $0 } ?? format?.mimeType ?? "image"
        return ResponseBodyDisplay(
            kind: .image,
            label: "图片（\(mime)）",
            contentType: contentType,
            text: nil,
            totalCharacterCount: 0,
            isTruncated: false,
            isJSON: false,
            prettyText: nil,
            imageFormat: format
        )
    }

    private static func decodeText(_ body: Data) -> String? {
        if body.isEmpty { return "" }
        // 二进制特征：NUL / 控制字符（保留 \t 0x09、\n 0x0A、\f 0x0C、\r 0x0D）
        for byte in body {
            if byte < 0x09 || (byte > 0x0D && byte < 0x20) || byte == 0x7F {
                return nil
            }
        }
        return String(data: body, encoding: .utf8)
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

    /// 按字节魔数识别 PNG / JPEG / GIF / WebP（仅在按文本解码失败时作为兜底）。
    static func sniffImageFormat(_ body: Data) -> ResponseImageFormat? {
        let bytes = [UInt8](body.prefix(12))
        if bytes.count >= 8,
           bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47,
           bytes[4] == 0x0D, bytes[5] == 0x0A, bytes[6] == 0x1A, bytes[7] == 0x0A {
            return .png
        }
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return .jpeg
        }
        if bytes.count >= 6 {
            let header = Array(bytes[0..<6])
            if header == Array("GIF87a".utf8) || header == Array("GIF89a".utf8) {
                return .gif
            }
        }
        if bytes.count >= 12,
           Array(bytes[0..<4]) == Array("RIFF".utf8),
           Array(bytes[8..<12]) == Array("WEBP".utf8) {
            return .webp
        }
        return nil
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
