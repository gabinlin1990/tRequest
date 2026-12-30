import Foundation

// MARK: - 字符分类（按 UTF-16 码元）

func isJSONWhitespaceUnit(_ u: UInt16) -> Bool {
    u == 0x20 || u == 0x09 || u == 0x0A || u == 0x0D
}

func isDigitUnit(_ u: UInt16) -> Bool { u >= 0x30 && u <= 0x39 }

func isNonZeroDigitUnit(_ u: UInt16) -> Bool { u >= 0x31 && u <= 0x39 }

func isHexUnit(_ u: UInt16) -> Bool {
    (u >= 0x30 && u <= 0x39) || (u >= 0x41 && u <= 0x46) || (u >= 0x61 && u <= 0x66)
}

func isLetterUnit(_ u: UInt16) -> Bool {
    (u >= 0x41 && u <= 0x5A) || (u >= 0x61 && u <= 0x7A)
}

func isWordStartUnit(_ u: UInt16) -> Bool { isLetterUnit(u) || u == 0x5F }

func isWordUnit(_ u: UInt16) -> Bool { isLetterUnit(u) || isDigitUnit(u) || u == 0x5F }

func isJSONPunctuationUnit(_ u: UInt16) -> Bool {
    u == 0x7B || u == 0x7D || u == 0x5B || u == 0x5D || u == 0x3A || u == 0x2C
}

// MARK: - 词法扫描

/// UTF-16 码元的只读视图：直接读 `NSString.character(at:)`，不把整段文本复制成 `[UInt16]`
/// （200k 字符就是 400 KB 的临时数组，见 `docs/MEMORY.md` §6.2 H1）。
struct UTF16Units {
    private let ns: NSString
    let count: Int

    init(_ text: String) {
        let ns = text as NSString
        self.ns = ns
        self.count = ns.length
    }

    init(_ ns: NSString) {
        self.ns = ns
        self.count = ns.length
    }

    subscript(index: Int) -> UInt16 { ns.character(at: index) }
}

/// 一个高亮用的 token：只记类型和范围，**不造 String**（`JSONToken.text` 在高亮路径上没人用）。
public struct JSONTokenRange: Equatable, Sendable {
    public let kind: JSONTokenKind
    /// 在源文本里的 UTF-16 码元范围（和 `NSRange` / `NSAttributedString` 的偏移一致）。
    public let range: NSRange

    public init(kind: JSONTokenKind, range: NSRange) {
        self.kind = kind
        self.range = range
    }
}

extension JSONTools {

    /// 把文本切成高亮用的 token（只给类型 + 范围，不分配字符串）。
    ///
    /// 容错优先：不完整 / 非法 JSON（编辑器里正在输入的内容）也返回已有 token，不抛错、不崩。
    /// 所有 token 首尾相接、不重叠，恰好覆盖整个输入（`ranges.map(\.range).reduce(0) { $0 + $1.length } == 文本长度`）。
    /// 高亮路径用这个；需要 token 原文（报错文案等）用 `tokenize(_:)` 或自己按 `range` 取。
    public static func tokenizeRanges(_ text: String) -> [JSONTokenRange] {
        tokenizeRanges(UTF16Units(text))
    }

    static func tokenizeRanges(_ units: UTF16Units) -> [JSONTokenRange] {
        let count = units.count
        var tokens: [JSONTokenRange] = []
        tokens.reserveCapacity(max(8, count / 3))
        var i = 0

        func emit(_ kind: JSONTokenKind, _ start: Int, _ end: Int) {
            tokens.append(JSONTokenRange(kind: kind, range: NSRange(location: start, length: end - start)))
        }

        while i < count {
            let unit = units[i]
            if isJSONWhitespaceUnit(unit) {
                let start = i
                while i < count, isJSONWhitespaceUnit(units[i]) { i += 1 }
                emit(.whitespace, start, i)
            } else if unit == 0x22 { // "
                let start = i
                let scan = scanStringLiteral(units, from: i)
                i = scan.end
                if scan.valid {
                    // 字符串后面（跳过空白）紧跟冒号 → 对象的键
                    var j = i
                    while j < count, isJSONWhitespaceUnit(units[j]) { j += 1 }
                    let isKey = j < count && units[j] == 0x3A // :
                    emit(isKey ? .key : .string, start, i)
                } else {
                    emit(.invalid, start, i)
                }
            } else if unit == 0x2D || isDigitUnit(unit) { // - 或数字
                let start = i
                let scan = scanNumberLiteral(units, from: i)
                i = scan.end
                emit(scan.valid ? .number : .invalid, start, i)
            } else if isWordStartUnit(unit) { // 字母 / _
                let start = i
                while i < count, isWordUnit(units[i]) { i += 1 }
                emit(wordKind(units, from: start, to: i), start, i)
            } else if isJSONPunctuationUnit(unit) {
                emit(.punctuation, i, i + 1)
                i += 1
            } else {
                let start = i
                i += 1
                // 代理对（emoji 等）算一个整体，别把一个字符劈成两个 token
                if unit >= 0xD800, unit <= 0xDBFF, i < count, units[i] >= 0xDC00, units[i] <= 0xDFFF {
                    i += 1
                }
                emit(.invalid, start, i)
            }
        }
        return tokens
    }

    /// 把文本切成带原文的 token（校验器 / 报错文案 / 测试用）。
    ///
    /// 高亮路径别用这个：每个 token 都会 `substring` 出一份 `String`（H1）；用 `tokenizeRanges(_:)`。
    /// 每个 token 的 `range` 是 UTF-16 码元偏移；所有 token 首尾相接、不重叠，恰好覆盖整个输入
    /// （`tokens.map(\.text).joined() == 原文本`）。
    public static func tokenize(_ text: String) -> [JSONToken] {
        let ns = text as NSString
        return tokenizeRanges(UTF16Units(ns)).map { token in
            JSONToken(kind: token.kind, range: token.range, text: ns.substring(with: token.range))
        }
    }

    /// 关键字（`true` / `false` / `null`）判定：按码元直接比，不造字符串。
    private static func wordKind(_ units: UTF16Units, from start: Int, to end: Int) -> JSONTokenKind {
        switch end - start {
        case 4:
            if units[start] == 0x74, units[start + 1] == 0x72, units[start + 2] == 0x75, units[start + 3] == 0x65 {
                return .bool // true
            }
            if units[start] == 0x6E, units[start + 1] == 0x75, units[start + 2] == 0x6C, units[start + 3] == 0x6C {
                return .null // null
            }
            return .invalid
        case 5:
            if units[start] == 0x66, units[start + 1] == 0x61, units[start + 2] == 0x6C,
               units[start + 3] == 0x73, units[start + 4] == 0x65 {
                return .bool // false
            }
            return .invalid
        default:
            return .invalid
        }
    }
}

// MARK: - 字符串 / 数字扫描

/// 扫一个字符串字面量（`units[start] == '"'`）。
/// 返回结束位置（不包含）和是否合法：必须闭合、转义合法、不能有裸控制字符（含换行）。
/// 不合法时也尽量只消费到「出问题的地方」为止（遇到裸换行就停，让后面几行还能正常高亮）。
func scanStringLiteral(_ units: UTF16Units, from start: Int) -> (end: Int, valid: Bool) {
    let n = units.count
    var i = start + 1
    var valid = true
    while i < n {
        let u = units[i]
        if u == 0x22 { // 结束引号
            return (i + 1, valid)
        }
        if u == 0x5C { // 反斜杠
            i += 1
            guard i < n else { return (n, false) }
            let escape = units[i]
            switch escape {
            case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                i += 1
            case 0x75: // \uXXXX
                var ok = i + 4 < n
                if ok {
                    for k in (i + 1)...(i + 4) where !isHexUnit(units[k]) {
                        ok = false
                        break
                    }
                }
                if ok {
                    i += 5
                } else {
                    valid = false
                    i += 1
                }
            default:
                valid = false
                i += 1
            }
            continue
        }
        if u < 0x20 {
            // 未转义的换行 / 控制字符：字符串到这里断掉（把这个字符也并进非法 token，方便报错时说明原因）
            return (i + 1, false)
        }
        i += 1
    }
    return (n, false)
}

/// 扫一个数字字面量（`units[start]` 是 `-` 或数字）。
/// 严格的 JSON 数字文法：`-?(0|[1-9]\d*)(\.\d+)?([eE][+-]?\d+)?`。
/// 不合法时把后面黏着的数字 / 字母 / 点一起吞掉标成一个 invalid token。
func scanNumberLiteral(_ units: UTF16Units, from start: Int) -> (end: Int, valid: Bool) {
    let n = units.count
    var i = start
    var valid = true

    if i < n, units[i] == 0x2D { i += 1 } // -

    // 整数部分
    if i < n, units[i] == 0x30 {
        i += 1
        if i < n, isDigitUnit(units[i]) { valid = false } // 前导零（如 01）
    } else if i < n, isNonZeroDigitUnit(units[i]) {
        while i < n, isDigitUnit(units[i]) { i += 1 }
    } else {
        valid = false
    }

    // 小数部分
    if valid, i < n, units[i] == 0x2E { // .
        i += 1
        if i < n, isDigitUnit(units[i]) {
            while i < n, isDigitUnit(units[i]) { i += 1 }
        } else {
            valid = false
        }
    }

    // 指数部分
    if valid, i < n, units[i] == 0x65 || units[i] == 0x45 { // e / E
        i += 1
        if i < n, units[i] == 0x2B || units[i] == 0x2D { i += 1 }
        if i < n, isDigitUnit(units[i]) {
            while i < n, isDigitUnit(units[i]) { i += 1 }
        } else {
            valid = false
        }
    }

    // 后面还黏着数字 / 字母 / 点 → 整个不是合法数字（1.2.3、1e、123abc、1.）
    if i < n, isDigitUnit(units[i]) || isWordUnit(units[i]) || units[i] == 0x2E {
        valid = false
    }
    if !valid {
        while i < n, isDigitUnit(units[i]) || isWordUnit(units[i]) || units[i] == 0x2E { i += 1 }
    }
    return (i, valid)
}
