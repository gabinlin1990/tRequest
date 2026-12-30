import Foundation

/// 各语言字符串字面量转义（纯逻辑，全量单测）。
enum CodeGenEscaping {

    // MARK: - Swift

    /// Swift 字符串字面量（含两端引号）。
    ///
    /// 内容含换行且只含「干净」字符时用 `"""` 多行字面量（闭合分隔符贴第 0 列，内容原样保留、可读性好）；
    /// 其余情况退化为单行转义字面量。反斜杠一律转义（顺带挡住 `\( )` 插值）。
    static func swiftLiteral(_ text: String) -> String {
        if text.contains("\n"), !text.contains("\"\"\""), canUseSwiftMultiline(text) {
            let body = text.replacingOccurrences(of: "\\", with: "\\\\")
            return "\"\"\"\n" + body + "\n\"\"\""
        }
        return "\"\(swiftEscaped(text))\""
    }

    private static func canUseSwiftMultiline(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            if scalar == "\n" || scalar == "\t" { continue }
            if scalar.value < 0x20 || scalar.value == 0x7F { return false }
        }
        return true
    }

    static func swiftEscaped(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\0": out += "\\0"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    out += "\\u{\(String(scalar.value, radix: 16))}"
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }

    // MARK: - Python

    /// Python 单行字符串字面量（双引号，控制字符转义）。
    static func pythonLiteral(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    out += String(format: "\\x%02x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    /// Python 字节串字面量（`b"..."`，不可打印字节写成 `\xNN`）。
    static func pythonBytesLiteral(_ data: Data) -> String {
        var out = "b\""
        for byte in data {
            switch byte {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            default:
                if byte >= 0x20 && byte < 0x7F {
                    out.unicodeScalars.append(Unicode.Scalar(byte))
                } else {
                    out += String(format: "\\x%02x", byte)
                }
            }
        }
        return out + "\""
    }

    /// 合法 JSON 文本 → Python 字面量（dict/list 保序；键 / 字符串转成 Python 字符串字面量）。
    /// 不是合法 JSON 时返回 nil。
    static func pythonJSONLiteral(_ jsonText: String) -> String? {
        guard let node = JSONTools.parseNode(jsonText) else { return nil }
        return pythonLiteral(from: node)
    }

    private static func pythonLiteral(from node: JSONNode) -> String {
        switch node {
        case .scalar(let raw):
            if raw.hasPrefix("\"") {
                return pythonStringFromJSONToken(raw)
            }
            switch raw {
            case "true": return "True"
            case "false": return "False"
            case "null": return "None"
            default: return raw
            }
        case .array(let items):
            return "[" + items.map(pythonLiteral(from:)).joined(separator: ", ") + "]"
        case .object(let members):
            let pairs = members.map { member in
                pythonStringFromJSONToken(member.key) + ": " + pythonLiteral(from: member.value)
            }
            return "{" + pairs.joined(separator: ", ") + "}"
        }
    }

    /// JSON 字符串字面量（含双引号）→ Python 字符串字面量。
    /// JSON 的转义里只有 `\/` 不是 Python 的合法转义，翻译成 `/`；其余（`\"` `\\` `\n` `\t` `\uXXXX` …）两边一致。
    static func pythonStringFromJSONToken(_ raw: String) -> String {
        let scalars = Array(raw.unicodeScalars)
        guard scalars.count >= 2, scalars.first == "\"", scalars.last == "\"" else {
            return pythonLiteral(raw)
        }
        var out = "\""
        var i = 1
        let end = scalars.count - 1
        while i < end {
            let scalar = scalars[i]
            if scalar == "\\", i + 1 < end {
                let next = scalars[i + 1]
                if next == "/" {
                    out.unicodeScalars.append("/")
                } else if next == "\"" {
                    out += "\\\""
                } else {
                    out.append("\\")
                    out.unicodeScalars.append(next)
                }
                i += 2
                continue
            }
            if scalar == "\"" {
                out += "\\\""
            } else {
                out.unicodeScalars.append(scalar)
            }
            i += 1
        }
        return out + "\""
    }

    // MARK: - JavaScript

    /// JS 字符串字面量：内容含换行且「干净」时用模板字符串（反引号），否则双引号转义字面量。
    static func jsLiteral(_ text: String) -> String {
        if text.contains("\n"), canUseJSTemplate(text) {
            let body = text.replacingOccurrences(of: "\\", with: "\\\\")
            return "`" + body + "`"
        }
        return jsQuoted(text)
    }

    private static func canUseJSTemplate(_ text: String) -> Bool {
        // 反引号会截断模板字符串；`${` 会触发插值（已排除）。
        guard !text.contains("`"), !text.contains("${") else { return false }
        for scalar in text.unicodeScalars {
            if scalar == "\n" || scalar == "\t" { continue }
            if scalar.value < 0x20 || scalar.value == 0x7F { return false }
        }
        return true
    }

    static func jsQuoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}
