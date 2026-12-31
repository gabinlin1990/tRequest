import Foundation

/// Insomnia 脚本的静态兼容性判定（0.4）：决定一条 Insomnia 脚本（`preRequestScript` / `afterResponseScript`）
/// 能不能照搬进 tRequest 的脚本沙箱。
///
/// 只读源码里的**静态**信息，不执行脚本：
/// - `require('x')` / `require("x")` / ``require(`x`)``（字面量参数，允许 `node:` 前缀）且模块名在
///   `ScriptStdlib.moduleNames` 白名单里 → 照搬（记录用到哪些模块）；
/// - `require(动态)`（参数不是单个字符串字面量：`require(name)`、`require(a + b)`、``require(`crypto-${x}`)``、
///   不是紧跟调用括号的 `require` 引用）→ 不兼容；
/// - `insomnia.*`（任何非属性的 `insomnia` 标识符）、`module.exports`、`__dirname`、`__filename` → 不兼容；
/// - 其它（纯 JS / 不 require）→ 照搬。
///
/// 扫描前先做一遍最小 JS 词法：注释（`//`、`/* */`）、字符串 / 模板字符串、正则字面量里的 `require` /
/// `insomnia` 不算数；标识符按整词匹配（`myrequire(` / `requireX` 不算 `require`）；`foo.require(...)`
/// 这种属性访问也不算。
///
/// 局限（刻意的）：只做静态判定。通过判定的脚本如果还有运行时问题（语法错误、用了 tRequest 沙箱没有的
/// Node 全局如 `process` / `Buffer` / `setTimeout`、依赖宿主对象结构等），导入时看不出来，发送 / 测试时
/// 由 `ScriptEngine` 报错。白名单本身没变（`docs/SECURITY.md`）。
enum InsomniaScriptCompatibility: Equatable {
    /// 可照搬。`modules`：用到的白名单模块（按首次出现顺序去重，已剥掉 `node:` 前缀、规整成白名单里的名字）。
    case importable(modules: [String])
    /// 不兼容，附原因（写进导入 warning）。
    case incompatible(InsomniaScriptIncompatibility)

    var isImportable: Bool {
        if case .importable = self { return true }
        return false
    }

    var modules: [String] {
        if case .importable(let modules) = self { return modules }
        return []
    }

    var incompatibility: InsomniaScriptIncompatibility? {
        if case .incompatible(let reason) = self { return reason }
        return nil
    }
}

/// 脚本不能照搬的原因。
enum InsomniaScriptIncompatibility: Equatable {
    /// Insomnia / Node 宿主 API（脚本沙箱不提供）。
    case hostAPI(HostAPI)
    /// `require('x')` 指向不在白名单里的模块。
    case unsupportedModule(String)
    /// `require` 的参数不是字面量模块名（或 `require` 被当成值用）。
    case dynamicRequire

    enum HostAPI: String {
        case insomnia = "insomnia.*"
        case moduleExports = "module.exports"
        case dirname = "__dirname"
        case filename = "__filename"
    }

    /// 写进导入 warning 括号里的说明。
    var summary: String {
        switch self {
        case .hostAPI(let api):
            return api.rawValue
        case .unsupportedModule(let name):
            return "require('\(name)') 不在沙箱内置模块白名单（\(InsomniaScriptAnalyzer.whitelistText)）"
        case .dynamicRequire:
            return "动态 require：只能 require('模块名') 字面量，且仅限白名单 \(InsomniaScriptAnalyzer.whitelistText)"
        }
    }
}

/// 扫描 Insomnia 脚本：够用的最小 JS 词法 + 只看 `require` / `insomnia` / `module.exports` / `__dirname` /
/// `__filename` 的判定。不做完整 JS 解析（不校验语法、不解析作用域）。
enum InsomniaScriptAnalyzer {

    /// 沙箱 `require` 白名单（与 `ScriptStdlib.moduleNames` 同一份，不另抄）。
    static var whitelist: [String] { ScriptStdlib.moduleNames }
    static var whitelistText: String { whitelist.joined(separator: " / ") }

    static func analyze(_ script: String) -> InsomniaScriptCompatibility {
        let tokens = tokenize(script)
        var modules: [String] = []
        var index = 0
        while index < tokens.count {
            guard case .word(let word) = tokens[index] else {
                index += 1
                continue
            }
            // 属性访问（`foo.require` / `a.module` / `x.insomnia`）不是 Node / Insomnia API；
            // 对象字面量的键名（`{ insomnia: 1 }` / `{ a: 1, require: 2 }`）同样不是。
            let previous = index > 0 ? tokens[index - 1] : nil
            let next = index + 1 < tokens.count ? tokens[index + 1] : nil
            let isProperty = previous == .punct(".")
                || (next == .punct(":") && (previous == .punct("{") || previous == .punct(",")))
            if !isProperty {
                switch word {
                case "insomnia":
                    return .incompatible(.hostAPI(.insomnia))
                case "__dirname":
                    return .incompatible(.hostAPI(.dirname))
                case "__filename":
                    return .incompatible(.hostAPI(.filename))
                case "module":
                    // `module.exports`（`module` 后面不跟 `.exports` 的其它用法不管）。
                    if tokens.count > index + 2,
                       tokens[index + 1] == .punct("."),
                       tokens[index + 2] == .word("exports") {
                        return .incompatible(.hostAPI(.moduleExports))
                    }
                case "require":
                    // 只认 `require('字面量')` 这一种形状；其它一律按动态 require 处理（宁可不导入也不导入个会炸的）。
                    guard tokens.count > index + 3,
                          tokens[index + 1] == .punct("("),
                          case .string(let raw) = tokens[index + 2],
                          tokens[index + 3] == .punct(")") else {
                        return .incompatible(.dynamicRequire)
                    }
                    let trimmed = raw.trimmingCharacters(in: .whitespaces)
                    let normalized = normalizeModuleName(trimmed)
                    guard whitelist.contains(normalized) else {
                        return .incompatible(.unsupportedModule(trimmed))
                    }
                    if !modules.contains(normalized) { modules.append(normalized) }
                default:
                    break
                }
            }
            index += 1
        }
        return .importable(modules: modules)
    }

    /// 模块名规整：去首尾空白 + 剥 `node:` 前缀（与 `ScriptStdlib` 的 `requireModule` 一致）。
    static func normalizeModuleName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("node:") {
            return String(trimmed.dropFirst("node:".count)).trimmingCharacters(in: .whitespaces)
        }
        return trimmed
    }

    // MARK: - 最小 JS 词法

    enum Token: Equatable {
        /// 标识符 / 关键字 / 数字（按字符类划出来的「整词」）。
        case word(String)
        /// 字符串 / 无插值的模板字符串字面量（已去引号、已处理转义）。
        case string(String)
        /// 带 `${…}` 插值的模板字符串（不可当作静态字面量）或没闭合的字符串。
        case dynamicString
        /// 操作数位置的东西（正则字面量、数字等），不参与判定。
        case operand
        /// 单字符标点（多字符运算符拆成逐个标点）。
        case punct(Character)
    }

    /// 正则字面量可以出现在哪些「前一个 token」后面（粗略的 JS 语法启发式）。
    private static let regexPrefixKeywords: Set<String> = [
        "return", "typeof", "instanceof", "in", "of", "new", "delete", "void",
        "throw", "case", "do", "else", "yield", "await"
    ]

    static func tokenize(_ source: String) -> [Token] {
        var tokens: [Token] = []
        let chars = Array(source)
        let count = chars.count
        var i = 0

        func isWordStart(_ c: Character) -> Bool { c == "_" || c == "$" || c.isLetter }
        func isWordPart(_ c: Character) -> Bool { isWordStart(c) || c.isNumber }

        func regexAllowed() -> Bool {
            guard let previous = tokens.last else { return true }
            switch previous {
            case .word(let word): return regexPrefixKeywords.contains(word)
            case .punct(let p): return p != ")" && p != "]" && p != "}"
            default: return false
            }
        }

        while i < count {
            let c = chars[i]

            if c.isWhitespace {
                i += 1
                continue
            }

            // 行注释
            if c == "/", i + 1 < count, chars[i + 1] == "/" {
                i += 2
                while i < count, chars[i] != "\n", chars[i] != "\r" { i += 1 }
                continue
            }
            // 块注释
            if c == "/", i + 1 < count, chars[i + 1] == "*" {
                i += 2
                while i + 1 < count, !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i = min(i + 2, count)
                continue
            }

            // 字符串字面量
            if c == "'" || c == "\"" {
                var value = ""
                var j = i + 1
                var closed = false
                while j < count {
                    let d = chars[j]
                    if d == "\\" {
                        if j + 1 < count { value.append(chars[j + 1]) }
                        j += 2
                        continue
                    }
                    if d == c { closed = true; j += 1; break }
                    if d == "\n" || d == "\r" { break }
                    value.append(d)
                    j += 1
                }
                tokens.append(closed ? .string(value) : .dynamicString)
                i = min(j, count)
                continue
            }

            // 模板字符串
            if c == "`" {
                var value = ""
                var j = i + 1
                var hasInterpolation = false
                var closed = false
                while j < count {
                    let d = chars[j]
                    if d == "\\" {
                        if j + 1 < count { value.append(chars[j + 1]) }
                        j += 2
                        continue
                    }
                    if d == "$", j + 1 < count, chars[j + 1] == "{" {
                        hasInterpolation = true
                        j += 2
                        continue
                    }
                    if d == "`" { closed = true; j += 1; break }
                    value.append(d)
                    j += 1
                }
                if closed && !hasInterpolation {
                    tokens.append(.string(value))
                } else {
                    tokens.append(.dynamicString)
                }
                i = min(j, count)
                continue
            }

            // 正则字面量（按前一个 token 判断 `/` 是除号还是正则开头）
            if c == "/", regexAllowed() {
                var j = i + 1
                var inClass = false
                var closed = false
                while j < count {
                    let d = chars[j]
                    if d == "\\" { j += 2; continue }
                    if d == "\n" || d == "\r" { break }
                    if d == "[" { inClass = true; j += 1; continue }
                    if d == "]" { inClass = false; j += 1; continue }
                    if d == "/", !inClass { closed = true; j += 1; break }
                    j += 1
                }
                if closed {
                    while j < count, chars[j].isLetter { j += 1 } // 标志位 gimsuy
                    tokens.append(.operand)
                } else {
                    tokens.append(.punct("/"))
                    j = i + 1
                }
                i = min(j, count)
                continue
            }

            // 整词（标识符 / 关键字 / 数字）
            if isWordPart(c) {
                var j = i
                var text = ""
                while j < count, isWordPart(chars[j]) {
                    text.append(chars[j])
                    j += 1
                }
                tokens.append(.word(text))
                i = j
                continue
            }

            tokens.append(.punct(c))
            i += 1
        }
        return tokens
    }
}
