import Foundation

/// 响应体的文本显示片段：从落盘文件按需读取前缀并解码，**不做 JSON 解析 / 校验**。
///
/// 读取策略（`docs/MEMORY.md` §3.1 R2 / T4）：
/// - 先按 `characterLimit × 4` 字节（UTF-8 单字符上界）读前缀，不整份读进内存；
/// - 末尾切在多字节字符中间时去掉不完整尾部再解码；
/// - 解出的字符数超过上限 → 按 `Character` 截断并标记 `isTruncated`；
/// - 上限内字符但文件还有剩余（例如多字节 / 复杂字形）→ 逐步扩大读取窗口直到够上限或读完。
///
/// 不缓存：调用方（`AppModel`）只在显示当前文本时持有一份。
public struct ResponseTextSlice: Equatable, Sendable {
    public let text: String
    /// 响应体完整字节数。
    public let totalByteCount: Int
    public let characterLimit: Int
    /// 是否因为超过字符上限（或文件比读取窗口大）只拿到了前缀。
    public let isTruncated: Bool

    public init(text: String, totalByteCount: Int, characterLimit: Int, isTruncated: Bool) {
        self.text = text
        self.totalByteCount = totalByteCount
        self.characterLimit = characterLimit
        self.isTruncated = isTruncated
    }

    public var isEmpty: Bool { text.isEmpty }

    /// 从响应体文件读一段用于显示的文本前缀。
    public static func read(
        from body: ResponseBody,
        characterLimit: Int = ResponseBodyDisplay.defaultCharacterLimit
    ) -> ResponseTextSlice {
        let limit = max(characterLimit, 0)
        let total = body.byteCount
        guard total > 0, limit > 0 else {
            return ResponseTextSlice(text: "", totalByteCount: total, characterLimit: limit, isTruncated: total > 0)
        }

        // UTF-8 每个 Unicode 标量最多 4 字节；先按这个上界读（200k 字符 ≈ 最多 800 KB）。
        var byteBudget = min(total, max(limit * 4, 64))
        while true {
            let data = (try? body.readRange(offset: 0, length: byteBudget)) ?? Data()
            let reachedEnd = byteBudget >= total
            let decoded = ResponseBodyDisplay.decodeUTF8Prefix(data)

            if let decoded {
                if decoded.count > limit {
                    return ResponseTextSlice(
                        text: String(decoded.prefix(limit)),
                        totalByteCount: total,
                        characterLimit: limit,
                        isTruncated: true
                    )
                }
                if reachedEnd {
                    return ResponseTextSlice(
                        text: decoded,
                        totalByteCount: total,
                        characterLimit: limit,
                        isTruncated: false
                    )
                }
                if decoded.count == limit {
                    // 已够上限且文件后面还有内容 → 被截断
                    return ResponseTextSlice(
                        text: decoded,
                        totalByteCount: total,
                        characterLimit: limit,
                        isTruncated: true
                    )
                }
            }

            if reachedEnd {
                // 读完仍解不出（非法 UTF-8）→ 按空文本处理
                return ResponseTextSlice(
                    text: "",
                    totalByteCount: total,
                    characterLimit: limit,
                    isTruncated: decoded == nil
                )
            }
            let next = byteBudget <= total / 2 ? byteBudget * 2 : total
            if next <= byteBudget { break }
            byteBudget = next
        }
        return ResponseTextSlice(text: "", totalByteCount: total, characterLimit: limit, isTruncated: true)
    }
}
