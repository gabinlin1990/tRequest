import Foundation

/// OpenAPI 文档 / YAML 的通用数据树（JSON 与 YAML 解析结果都落到这里）。
///
/// 和 `JSONNode` 的区别：
/// - 公开类型，把标量解成具体值（字符串 / 数字字面量 / 布尔 / null），对象保留键序、数组保留顺序；
/// - 数字用字面量字符串保存（`1.0` / `1e5` 这类原文不会被改写成 `Double`）。
public struct OpenAPIObjectMember: Hashable, Sendable {
    public var key: String
    public var value: OpenAPIValue

    public init(key: String, value: OpenAPIValue) {
        self.key = key
        self.value = value
    }
}

public indirect enum OpenAPIValue: Hashable, Sendable {
    case null
    case bool(Bool)
    /// 数字字面量（保证是合法 JSON 数字：`-12`、`0.5`、`1e5`…）。
    case number(String)
    case string(String)
    case array([OpenAPIValue])
    case object([OpenAPIObjectMember])
}

// MARK: - 读取便利

extension OpenAPIValue {
    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    /// 数字字面量原文。
    public var numberValue: String? {
        if case .number(let value) = self { return value }
        return nil
    }

    public var arrayValue: [OpenAPIValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectMembers: [OpenAPIObjectMember]? {
        if case .object(let value) = self { return value }
        return nil
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    /// 对象里指定键的值（重复键取最后一个）。
    public func member(_ key: String) -> OpenAPIValue? {
        guard case .object(let members) = self else { return nil }
        return members.last(where: { $0.key == key })?.value
    }

    public func string(_ key: String) -> String? { member(key)?.stringValue }
    public func array(_ key: String) -> [OpenAPIValue]? { member(key)?.arrayValue }
    public func object(_ key: String) -> [OpenAPIObjectMember]? { member(key)?.objectMembers }
    public func bool(_ key: String) -> Bool? { member(key)?.boolValue }

    /// 示例值 / 参数值的字符串形态（query、header、表单字段用）。
    ///
    /// 字符串原样返回；数字返回字面量；布尔返回 `true` / `false`；null 返回 nil；数组 / 对象返回压缩 JSON。
    public var exampleText: String? {
        switch self {
        case .string(let value): return value
        case .number(let value): return value
        case .bool(let value): return value ? "true" : "false"
        case .null: return nil
        case .array, .object: return jsonString(pretty: false)
        }
    }

    /// 对象 / 数组 / 标量的压缩 / 格式化 JSON。
    public func jsonString(pretty: Bool = true) -> String {
        var out = ""
        writeJSON(into: &out, pretty: pretty, level: 0)
        return out
    }

    private func writeJSON(into out: inout String, pretty: Bool, level: Int) {
        switch self {
        case .null:
            out += "null"
        case .bool(let value):
            out += value ? "true" : "false"
        case .number(let literal):
            if Self.isValidJSONNumber(literal) {
                out += literal
            } else {
                // 防御：不是合法 JSON 数字时按字符串写出，绝不产出坏 JSON。
                out += Self.escapedJSONString(literal)
            }
        case .string(let value):
            out += Self.escapedJSONString(value)
        case .array(let items):
            if items.isEmpty {
                out += "[]"
                return
            }
            out += "["
            for (index, item) in items.enumerated() {
                if index > 0 { out += "," }
                if pretty {
                    out += "\n" + String(repeating: "  ", count: level + 1)
                }
                item.writeJSON(into: &out, pretty: pretty, level: level + 1)
            }
            if pretty {
                out += "\n" + String(repeating: "  ", count: level)
            }
            out += "]"
        case .object(let members):
            if members.isEmpty {
                out += "{}"
                return
            }
            out += "{"
            for (index, member) in members.enumerated() {
                if index > 0 { out += "," }
                if pretty {
                    out += "\n" + String(repeating: "  ", count: level + 1)
                }
                out += Self.escapedJSONString(member.key)
                out += pretty ? ": " : ":"
                member.value.writeJSON(into: &out, pretty: pretty, level: level + 1)
            }
            if pretty {
                out += "\n" + String(repeating: "  ", count: level)
            }
            out += "}"
        }
    }

    /// JSON 字符串转义（`"` `\` 与所有控制字符；中文等非 ASCII 原样保留）。
    static func escapedJSONString(_ string: String) -> String {
        var out = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }

    /// 字面量是不是一个合法的 JSON 数字（RFC 8259 语法）。
    static func isValidJSONNumber(_ literal: String) -> Bool {
        let chars = Array(literal.utf8)
        guard !chars.isEmpty else { return false }
        var i = 0
        if chars[i] == UInt8(ascii: "-") { i += 1 }
        guard i < chars.count else { return false }
        if chars[i] == UInt8(ascii: "0") {
            i += 1
        } else if chars[i] >= UInt8(ascii: "1") && chars[i] <= UInt8(ascii: "9") {
            while i < chars.count && chars[i] >= UInt8(ascii: "0") && chars[i] <= UInt8(ascii: "9") { i += 1 }
        } else {
            return false
        }
        if i < chars.count && chars[i] == UInt8(ascii: ".") {
            i += 1
            let start = i
            while i < chars.count && chars[i] >= UInt8(ascii: "0") && chars[i] <= UInt8(ascii: "9") { i += 1 }
            guard i > start else { return false }
        }
        if i < chars.count && (chars[i] == UInt8(ascii: "e") || chars[i] == UInt8(ascii: "E")) {
            i += 1
            if i < chars.count && (chars[i] == UInt8(ascii: "+") || chars[i] == UInt8(ascii: "-")) { i += 1 }
            let start = i
            while i < chars.count && chars[i] >= UInt8(ascii: "0") && chars[i] <= UInt8(ascii: "9") { i += 1 }
            guard i > start else { return false }
        }
        return i == chars.count
    }
}

// MARK: - JSON → OpenAPIValue

/// 把 JSON 文本解析成 `OpenAPIValue`（复用 `JSONTools` 的扫描器，保序、保留数字原文）。
public enum OpenAPIJSON {

    public struct ParseResult: Sendable {
        public let value: OpenAPIValue?
        public let error: String?

        public var isSuccess: Bool { value != nil && error == nil }
    }

    public static func parse(_ text: String) -> ParseResult {
        if let node = JSONTools.parseNode(text) {
            return ParseResult(value: value(from: node), error: nil)
        }
        if case .error(let message, let line, let column) = JSONTools.validateJSON(text) {
            return ParseResult(value: nil, error: "第 \(line) 行第 \(column) 列：\(message)")
        }
        return ParseResult(value: nil, error: "无效的 JSON")
    }

    static func value(from node: JSONNode) -> OpenAPIValue {
        switch node {
        case .scalar(let raw):
            if raw.hasPrefix("\"") {
                return .string(decodeJSONString(raw) ?? "")
            }
            if raw == "true" { return .bool(true) }
            if raw == "false" { return .bool(false) }
            if raw == "null" { return .null }
            return .number(raw)
        case .array(let items):
            return .array(items.map { value(from: $0) })
        case .object(let members):
            // `JSONNode` 的对象键保留字面量原文（含双引号），这里解成字符串
            return .object(members.map { member in
                let key = decodeJSONString(member.key) ?? member.key
                return OpenAPIObjectMember(key: key, value: value(from: member.value))
            })
        }
    }

    /// 解码一个带引号的 JSON 字符串字面量（含 `\uXXXX` 代理对）。
    static func decodeJSONString(_ raw: String) -> String? {
        let units = Array(raw.utf16)
        guard units.count >= 2, units.first == 0x22, units.last == 0x22 else { return nil }
        var out: [UInt16] = []
        out.reserveCapacity(units.count)
        var i = 1
        let end = units.count - 1
        while i < end {
            let unit = units[i]
            if unit == 0x5C { // backslash
                i += 1
                guard i < end else { return nil }
                let escape = units[i]
                switch escape {
                case 0x22: out.append(0x22); i += 1
                case 0x5C: out.append(0x5C); i += 1
                case 0x2F: out.append(0x2F); i += 1
                case 0x62: out.append(0x08); i += 1
                case 0x66: out.append(0x0C); i += 1
                case 0x6E: out.append(0x0A); i += 1
                case 0x72: out.append(0x0D); i += 1
                case 0x74: out.append(0x09); i += 1
                case 0x75:
                    guard i + 4 < end else { return nil }
                    var value: UInt16 = 0
                    for k in 1...4 {
                        guard let digit = hexValue(units[i + k]) else { return nil }
                        value = value << 4 | digit
                    }
                    out.append(value)
                    i += 5
                default:
                    return nil
                }
            } else {
                out.append(unit)
                i += 1
            }
        }
        return String(decoding: out, as: UTF16.self)
    }

    private static func hexValue(_ unit: UInt16) -> UInt16? {
        switch unit {
        case 0x30...0x39: return unit - 0x30
        case 0x41...0x46: return unit - 0x41 + 10
        case 0x61...0x66: return unit - 0x61 + 10
        default: return nil
        }
    }
}
