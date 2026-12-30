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
    case binary
}

/// 响应体查看器要显示的派生数据：分类、截断后的文本、Pretty 文本。
///
/// 在响应到达时算一次（`AppModel.responseDisplay`），视图渲染时不再重复扫描 / 校验大文本。
public struct ResponseBodyDisplay: Equatable, Sendable {
    /// 展示截断阈值（按 `Character` 计）：超过就只显示前这么多字符。
    /// 200,000 个字符对纯 ASCII 响应约 200 KB。
    public static let defaultCharacterLimit = 200_000

    public let kind: ResponseBodyKind
    /// 工具条上的小标签：JSON / HTML / XML / Text / Binary。
    public let label: String
    /// 原始 Content-Type 头（可能带 charset 等参数；没有就是 nil）。
    public let contentType: String?
    /// 解码后的文本（截断到 `characterLimit`）；二进制响应为 nil。
    public let text: String?
    /// 解码后整段文本的字符数（未截断前）。
    public let totalCharacterCount: Int
    /// 是否因为超过 `characterLimit` 被截断。
    public let isTruncated: Bool
    /// 是否按 JSON 展示（Content-Type 含 json，或内容本身校验通过）。
    public let isJSON: Bool
    /// 只有「是 JSON + 没被截断 + 校验通过」才有：2 空格缩进、保序的格式化文本。
    public let prettyText: String?

    public var isBinary: Bool { kind == .binary }

    /// 从响应原始字节 + Content-Type 派生展示数据。
    ///
    /// 判定顺序：
    /// 1. 能按 UTF-8 解码且没有控制字符（`\t \n \r \f` 除外）→ 文本；否则二进制（`text == nil`，不显示乱码）。
    /// 2. 空 body → 当普通文本（`text == ""`），不算 JSON。
    /// 3. Content-Type 含 `json`，或显示片段本身 `validateJSON` 通过 → JSON。
    /// 4. 其余按 Content-Type 归 HTML / XML / 文本。
    /// 5. Pretty 文本只对「JSON + 未截断 + 校验通过」生成；截断的 JSON 不给 Pretty（前缀一般不是合法 JSON）。
    public static func make(
        contentType: String?,
        body: Data,
        characterLimit: Int = ResponseBodyDisplay.defaultCharacterLimit
    ) -> ResponseBodyDisplay {
        guard let decoded = decodeText(body) else {
            return ResponseBodyDisplay(
                kind: .binary,
                label: "Binary",
                contentType: contentType,
                text: nil,
                totalCharacterCount: 0,
                isTruncated: false,
                isJSON: false,
                prettyText: nil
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
                prettyText: nil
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
            prettyText: pretty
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
        case .binary: return "Binary"
        }
    }
}
