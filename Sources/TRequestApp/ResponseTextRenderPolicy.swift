import Foundation

/// 响应体文本区（Raw / Pretty / Text）的**渲染上限**：超过默认上限时只渲染前缀，顶部给提示条 +「显示全部」按钮。
///
/// 背景（`docs/bench/REPORT-20261231.md` §4.3）：响应文本走只读 `NSTextView`（TextKit 1）+ 行号尺，
/// 200 KB 紧凑 JSON（195,894 字符单行）实测让 footprint 比基线多约 +46 MB（B+45.6），
/// 切 Pretty（290,914 字符）涨到 B+70.35 —— 主要花在文本视图的布局 / 绘制，不在解析
/// （Core `prettyJSON` 30 ms、峰值几 MB）。所以默认只渲染前 `defaultCharacterLimit` 个字符
/// （实测约 +7–8 MB），大文本要看全部点「显示全部」；换响应 / 换显示方式自动回到默认上限。
///
/// 小响应（≤ 上限）行为完全不变：没有提示条、没有按钮、仍然 Raw 默认不解析 JSON。
enum ResponseTextRenderPolicy {
    /// 默认渲染上限（按 `String.count` 的 `Character` 计）。32,000 字符 ≈ 800 行格式化 JSON。
    static let defaultCharacterLimit = 32_000

    /// 「显示全部」大约多占多少内存的估算系数（字节 / 字符）。实测 195,894 字符单行 ≈ +46 MB、
    /// 290,914 字符格式化 ≈ +72 MB，取 220 B/字符 做提示用的粗估（不是精确计量）。
    static let estimatedBytesPerCharacter = 220

    /// 渲染计划：交给 `CodeTextEditor` 的文本 + 提示条状态。
    struct Plan: Equatable {
        /// 实际交给文本视图渲染的文本（`showAll == false` 时最多 `limit` 个字符）。
        let renderedText: String
        /// 当前模式的完整文本字符数（`state.text` 的字符数）。
        let totalCharacterCount: Int
        /// 被默认渲染上限截断（`showAll == false` 且总长超过上限）。
        let isCapped: Bool
        /// 处于「显示全部」展开状态（`showAll == true` 且总长超过上限）。
        let isExpanded: Bool
        /// 渲染上限（提示文案用）。
        let limit: Int
    }

    /// 纯函数：按当前文本 / 是否展开算渲染计划。
    static func plan(
        for text: String,
        showAll: Bool,
        limit: Int = defaultCharacterLimit
    ) -> Plan {
        let limit = max(limit, 0)
        let total = text.count
        guard total > limit else {
            return Plan(renderedText: text, totalCharacterCount: total, isCapped: false, isExpanded: false, limit: limit)
        }
        if showAll {
            return Plan(renderedText: text, totalCharacterCount: total, isCapped: false, isExpanded: true, limit: limit)
        }
        return Plan(
            renderedText: String(text.prefix(limit)),
            totalCharacterCount: total,
            isCapped: true,
            isExpanded: false,
            limit: limit
        )
    }

    /// 「显示全部」大约会多占多少 MB（四舍五入，至少 1；只做提示）。
    static func estimatedExtraMegabytes(totalCharacterCount: Int, limit: Int = defaultCharacterLimit) -> Int {
        let extra = max(totalCharacterCount - max(limit, 0), 0)
        guard extra > 0 else { return 0 }
        let megabytes = Double(extra) * Double(estimatedBytesPerCharacter) / (1024.0 * 1024.0)
        return max(1, Int(megabytes.rounded()))
    }

    /// 千分位数字（32,000 / 195,894），不依赖 `NumberFormatter`（那个每次调用要新建 JSON 对象，贵）。
    static func groupedNumber(_ value: Int) -> String {
        let digits = String(abs(value))
        var groups: [String] = []
        var index = digits.endIndex
        while index > digits.startIndex {
            let start = digits.index(index, offsetBy: -3, limitedBy: digits.startIndex) ?? digits.startIndex
            groups.append(String(digits[start..<index]))
            index = start
        }
        let joined = groups.reversed().joined(separator: ",")
        return value < 0 ? "-" + joined : joined
    }
}
