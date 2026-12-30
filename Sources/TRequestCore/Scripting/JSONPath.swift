import Foundation

/// JSONPath 求值用的轻量 JSON 值模型（只读）。
///
/// 数字统一按 `Double` 存（与 `JSONSerialization` 一致）；展示 / 比较时整数尽量写成整数形式。
public enum JSONPathValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONPathValue])
    case object([String: JSONPathValue])

    // MARK: - 解析

    /// 解析一段 JSON 文本（允许顶层是标量）；非法 JSON 返回 nil。
    public static func parse(_ text: String) -> JSONPathValue? {
        guard let data = text.data(using: .utf8) else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }
        return JSONPathValue(jsonObject: object)
    }

    /// 由 `JSONSerialization.jsonObject` 的结果构造（容错：认不出的类型当 null）。
    init(jsonObject: Any) {
        switch jsonObject {
        case is NSNull:
            self = .null
        case let string as String:
            self = .string(string)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else {
                self = .number(number.doubleValue)
            }
        case let array as [Any]:
            self = .array(array.map { JSONPathValue(jsonObject: $0) })
        case let dictionary as [String: Any]:
            var mapped: [String: JSONPathValue] = [:]
            for (key, value) in dictionary {
                mapped[key] = JSONPathValue(jsonObject: value)
            }
            self = .object(mapped)
        default:
            self = .null
        }
    }

    // MARK: - 展示 / 转换

    /// 标量转字符串：字符串原样、数字尽量写成整数形式、布尔为 `true` / `false`；`null` 与数组 / 对象返回 nil。
    public var stringValue: String? {
        switch self {
        case .null:
            return nil
        case .bool(let value):
            return value ? "true" : "false"
        case .number(let value):
            return Self.formatNumber(value)
        case .string(let value):
            return value
        case .array, .object:
            return nil
        }
    }

    /// 展示用字符串：标量同 `stringValue`（`null` 显示 `null`），数组 / 对象写成紧凑 JSON（对象 key 排序）。
    public var displayString: String {
        switch self {
        case .null:
            return "null"
        case .string(let value):
            return value
        default:
            return jsonText
        }
    }

    /// 规范 JSON 文本（字符串带引号、对象 key 按字母排序、无多余空白）。
    public var jsonText: String {
        switch self {
        case .null:
            return "null"
        case .bool(let value):
            return value ? "true" : "false"
        case .number(let value):
            return Self.formatNumber(value)
        case .string(let value):
            return Self.quoted(value)
        case .array(let items):
            return "[" + items.map { $0.jsonText }.joined(separator: ",") + "]"
        case .object(let dictionary):
            let parts = dictionary.keys.sorted().map { key in
                Self.quoted(key) + ":" + (dictionary[key]?.jsonText ?? "null")
            }
            return "{" + parts.joined(separator: ",") + "}"
        }
    }

    /// 是否是标量（非数组 / 对象）。
    public var isScalar: Bool {
        switch self {
        case .array, .object:
            return false
        default:
            return true
        }
    }

    static func formatNumber(_ value: Double) -> String {
        if value.isNaN { return "NaN" }
        if value.isInfinite { return value > 0 ? "Infinity" : "-Infinity" }
        if value == value.rounded(), abs(value) < 1e15 {
            return String(Int64(value))
        }
        return String(value)
    }

    static func quoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"":
                out += "\\\""
            case "\\":
                out += "\\\\"
            case "\n":
                out += "\\n"
            case "\r":
                out += "\\r"
            case "\t":
                out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    // MARK: - 断言比较

    /// 断言用比较：同类型做深度比较；类型不同但其中一方是字符串时，按字符串形式比较（例如数字 `200` 与字符串 `"200"` 相等）。
    /// 容器（数组 / 对象）只能与同类型比较，不与字符串互相兜底。
    public func matches(_ expected: JSONPathValue) -> Bool {
        switch (self, expected) {
        case (.null, .null):
            return true
        case (.bool(let lhs), .bool(let rhs)):
            return lhs == rhs
        case (.number(let lhs), .number(let rhs)):
            return lhs == rhs
        case (.string(let lhs), .string(let rhs)):
            return lhs == rhs
        case (.array(let lhs), .array(let rhs)):
            guard lhs.count == rhs.count else { return false }
            return zip(lhs, rhs).allSatisfy { $0.matches($1) }
        case (.object(let lhs), .object(let rhs)):
            guard lhs.count == rhs.count else { return false }
            return lhs.allSatisfy { key, value in
                guard let other = rhs[key] else { return false }
                return value.matches(other)
            }
        case (.string(let lhs), let rhs):
            guard let expectedText = rhs.stringValue else { return false }
            return lhs == expectedText
        case (let lhs, .string(let rhs)):
            guard let actualText = lhs.stringValue else { return false }
            return actualText == rhs
        default:
            return false
        }
    }
}

/// JSONPath 语法错误 / 求值错误。
public struct JSONPathError: Error, Equatable, Sendable, LocalizedError {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// 轻量 JSONPath 求值器（断言与字段提取用，不追求 RFC 全量）。
///
/// 支持语法：
/// - 根：`$`（可省略，`$.a.b` 与 `a.b` 等价）；单独的 `$` 返回根节点。
/// - 点号键名：`$.a.b`、`$.data.name`（键名不能含 `.` / `[` / 空白）。
/// - 方括号引号键名：`$['a-b']`、`$["a.b"]`（支持 `\'` `\"` `\\` `\n` `\t` `\r` 转义）。
/// - 数组下标：`$.items[0]`、`$[0].x`、负数下标 `$.items[-1]`（从末尾数）。
/// - 通配：`$.items[*]`、`$.obj.*`、`$[*]`（数组按原顺序；对象的 key 按字母排序，保证结果稳定）。
/// - 递归下降：`$..name`、`$..*`、`$..[0]`（深度优先、对象 key 排序）。
///
/// 不支持：过滤表达式 `[?(@.x > 1)]`、切片 `[0:2]`、并集 `[0,1]`、脚本表达式 —— 这些路径会抛 `JSONPathError`。
public enum JSONPath {

    /// 求值：返回所有匹配的值（按文档顺序；可能为空）。路径非法时抛 `JSONPathError`。
    public static func values(at path: String, in root: JSONPathValue) throws -> [JSONPathValue] {
        let segments = try parse(path)
        var current: [JSONPathValue] = [root]
        for segment in segments {
            var next: [JSONPathValue] = []
            for value in current {
                apply(segment, to: value, into: &next)
            }
            current = next
            if current.isEmpty { break }
        }
        return current
    }

    /// 求值并取第一个匹配值；路径非法或没有匹配都返回 nil。
    public static func firstValue(at path: String, in root: JSONPathValue) -> JSONPathValue? {
        (try? values(at: path, in: root))?.first
    }

    /// 直接从 JSON 文本求值；不是合法 JSON 时抛 `JSONPathError`。
    public static func values(at path: String, inJSONText text: String) throws -> [JSONPathValue] {
        guard let root = JSONPathValue.parse(text) else {
            throw JSONPathError("响应体不是合法 JSON")
        }
        return try values(at: path, in: root)
    }

    /// 校验路径语法；合法返回 nil，非法返回错误。
    public static func validationError(for path: String) -> JSONPathError? {
        do {
            _ = try parse(path)
            return nil
        } catch let error as JSONPathError {
            return error
        } catch {
            return JSONPathError("JSONPath 无效")
        }
    }

    // MARK: - 内部：语法解析

    private indirect enum Segment {
        case key(String)
        case index(Int)
        case wildcard
        case recursive(Segment)
    }

    private static func parse(_ rawPath: String) throws -> [Segment] {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw JSONPathError("JSONPath 不能为空") }
        let characters = Array(trimmed)
        var position = 0
        var segments: [Segment] = []

        func skipWhitespace() {
            while position < characters.count, characters[position].isWhitespace {
                position += 1
            }
        }

        func parseName() throws -> String {
            var name = ""
            while position < characters.count, characters[position] != ".", characters[position] != "[" {
                let character = characters[position]
                if character == "]" {
                    throw JSONPathError("JSONPath 出现多余的「]」")
                }
                if character.isWhitespace {
                    throw JSONPathError("JSONPath 键名含空白，请改写为 ['键名'] 形式")
                }
                if character == "*" {
                    throw JSONPathError("JSONPath 的「*」只能单独作为通配（例如 .* 或 [*]）")
                }
                name.append(character)
                position += 1
            }
            guard !name.isEmpty else {
                throw JSONPathError("JSONPath 的「.」后面缺少键名")
            }
            return name
        }

        func parseBracket() throws -> Segment {
            // characters[position] == "["
            position += 1
            skipWhitespace()
            guard position < characters.count else {
                throw JSONPathError("JSONPath 的「[」没有闭合")
            }
            let first = characters[position]
            if first == "'" || first == "\"" {
                let quote = first
                position += 1
                var key = ""
                var closed = false
                while position < characters.count {
                    let character = characters[position]
                    if character == "\\", position + 1 < characters.count {
                        let next = characters[position + 1]
                        switch next {
                        case "n": key.append("\n")
                        case "t": key.append("\t")
                        case "r": key.append("\r")
                        case "\\": key.append("\\")
                        case "'": key.append("'")
                        case "\"": key.append("\"")
                        default: key.append(next)
                        }
                        position += 2
                        continue
                    }
                    if character == quote {
                        closed = true
                        position += 1
                        break
                    }
                    key.append(character)
                    position += 1
                }
                guard closed else { throw JSONPathError("JSONPath 的引号没有闭合") }
                skipWhitespace()
                guard position < characters.count, characters[position] == "]" else {
                    throw JSONPathError("JSONPath 的引号键名后面缺少「]」")
                }
                position += 1
                return .key(key)
            }

            var inner = ""
            while position < characters.count, characters[position] != "]" {
                inner.append(characters[position])
                position += 1
            }
            guard position < characters.count else {
                throw JSONPathError("JSONPath 的「[」没有闭合")
            }
            position += 1
            let token = inner.trimmingCharacters(in: .whitespaces)
            if token.isEmpty {
                throw JSONPathError("JSONPath 的「[]」里没有内容")
            }
            if token == "*" {
                return .wildcard
            }
            if token.hasPrefix("?") {
                throw JSONPathError("暂不支持 JSONPath 过滤表达式「[\(token)]」")
            }
            if token.contains(":") {
                throw JSONPathError("暂不支持 JSONPath 切片「[\(token)]」")
            }
            if token.contains(",") {
                throw JSONPathError("暂不支持 JSONPath 并集「[\(token)]」")
            }
            if let index = Int(token) {
                return .index(index)
            }
            throw JSONPathError("无法识别的 JSONPath 片段「[\(token)]」")
        }

        if characters[position] == "$" {
            position += 1
        }
        skipWhitespace()

        // 省略 `$` 的开头键名：`a.b`、`data[0]`。
        if position < characters.count, characters[position] != ".", characters[position] != "[" {
            let name = try parseName()
            segments.append(.key(name))
        }

        while position < characters.count {
            let character = characters[position]
            if character == "." {
                if position + 1 < characters.count, characters[position + 1] == "." {
                    position += 2
                    guard position < characters.count else {
                        throw JSONPathError("JSONPath 的「..」后面缺少内容")
                    }
                    let inner: Segment
                    if characters[position] == "*" {
                        position += 1
                        inner = .wildcard
                    } else if characters[position] == "[" {
                        inner = try parseBracket()
                    } else {
                        inner = .key(try parseName())
                    }
                    segments.append(.recursive(inner))
                } else {
                    position += 1
                    if position < characters.count, characters[position] == "*" {
                        position += 1
                        segments.append(.wildcard)
                    } else {
                        segments.append(.key(try parseName()))
                    }
                }
            } else if character == "[" {
                segments.append(try parseBracket())
            } else if character.isWhitespace {
                position += 1
            } else {
                throw JSONPathError("JSONPath 出现无法识别的内容「\(character)」")
            }
        }

        return segments
    }

    // MARK: - 内部：求值

    private static func apply(_ segment: Segment, to value: JSONPathValue, into out: inout [JSONPathValue]) {
        switch segment {
        case .key(let name):
            if case .object(let dictionary) = value, let child = dictionary[name] {
                out.append(child)
            }
        case .index(let index):
            if case .array(let items) = value {
                let resolved = index >= 0 ? index : items.count + index
                if resolved >= 0, resolved < items.count {
                    out.append(items[resolved])
                }
            }
        case .wildcard:
            switch value {
            case .object(let dictionary):
                for key in dictionary.keys.sorted() {
                    if let child = dictionary[key] { out.append(child) }
                }
            case .array(let items):
                out.append(contentsOf: items)
            default:
                break
            }
        case .recursive(let inner):
            apply(inner, to: value, into: &out)
            switch value {
            case .object(let dictionary):
                for key in dictionary.keys.sorted() {
                    if let child = dictionary[key] {
                        apply(.recursive(inner), to: child, into: &out)
                    }
                }
            case .array(let items):
                for item in items {
                    apply(.recursive(inner), to: item, into: &out)
                }
            default:
                break
            }
        }
    }
}
