import Foundation

/// JSON 词法 token 的类型（给编辑器 / 响应体高亮用）。
public enum JSONTokenKind: Equatable, Sendable {
    /// 对象的键（后面紧跟冒号的字符串）。
    case key
    /// 普通字符串（值）。
    case string
    /// 数字字面量（原文保留，`1.0` / `1e5` / 大整数都不改写法）。
    case number
    /// `true` / `false`。
    case bool
    /// `null`。
    case null
    /// 结构符号：`{` `}` `[` `]` `:` `,`。
    case punctuation
    /// 空白（空格 / 制表 / 换行 / 回车）。
    case whitespace
    /// 非法片段：没闭合的字符串、坏转义、无效数字、不认识的字符等。
    /// 扫描器对非法输入仍然继续产出 token，不抛错、不崩。
    case invalid
}

/// 一个词法 token。
public struct JSONToken: Equatable, Sendable {
    public let kind: JSONTokenKind
    /// 在源文本里的 UTF-16 码元范围（和 `NSRange` / `NSAttributedString` 的偏移一致）。
    public let range: NSRange
    /// token 的原文切片。
    public let text: String

    public init(kind: JSONTokenKind, range: NSRange, text: String) {
        self.kind = kind
        self.range = range
        self.text = text
    }
}

/// `validateJSON` 的结果：合法，或第一处错误的说明（行列 1-based）。
public enum JSONValidationResult: Equatable, Sendable {
    case ok
    case error(message: String, line: Int, column: Int)

    public var isValid: Bool {
        if case .ok = self { return true }
        return false
    }

    /// 错误说明（合法时为 nil）。
    public var errorMessage: String? {
        if case .error(let message, _, _) = self { return message }
        return nil
    }

    /// 错误所在行（1-based，合法时为 nil）。
    public var errorLine: Int? {
        if case .error(_, let line, _) = self { return line }
        return nil
    }

    /// 错误所在列（1-based，按 UTF-16 码元计，合法时为 nil）。
    public var errorColumn: Int? {
        if case .error(_, _, let column) = self { return column }
        return nil
    }
}
