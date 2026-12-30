import Foundation

/// 轻量 JSON 工具：保序格式化 / 压缩 / 校验 / 内容类型判断。
///
/// 不走 `JSONSerialization`（它会重排或丢弃键序、把数字改写成 `Double` 丢原文），
/// 全部基于自己的词法扫描 + 递归下降解析：
/// - key 顺序原样保留（重复键也保留）；
/// - 字符串转义、`\uXXXX`、数字原文（`1.0` / `1e5` / 超长整数）逐字保留，不重新编码；
/// - `prettyJSON` 缩进 2 空格、`"key": value`、空对象 / 空数组写成 `{}` / `[]`。
public enum JSONTools {

    /// 文本里是否含 `{{...}}` 变量占位符（含 `{{` 就算——JSON 校验肯定过不了，编辑器据此换提示）。
    public static func containsVariablePlaceholders(_ text: String) -> Bool {
        text.contains("{{")
    }

    /// Content-Type 是否像 JSON（`application/json`、`application/problem+json`、`text/json`、带参数等）。
    public static func isJSONContentType(_ contentType: String?) -> Bool {
        guard let contentType else { return false }
        return contentType.lowercased().contains("json")
    }

    // MARK: - 校验

    /// 校验一段文本是不是合法 JSON（整段只能有一个顶层值，前后允许空白）。
    /// 错误给第一处问题的说明 + 1-based 行列（列按 UTF-16 码元算）。
    public static func validateJSON(_ text: String) -> JSONValidationResult {
        let units = Array(text.utf16)
        let tokens = tokenize(text).filter { $0.kind != .whitespace }
        if tokens.isEmpty {
            return .error(message: "内容为空", line: 1, column: 1)
        }
        var parser = JSONNodeParser(tokens: tokens, endOffset: units.count)
        do {
            _ = try parser.parseDocument()
            return .ok
        } catch let failure as JSONParseFailure {
            let position = lineAndColumn(in: units, at: failure.offset)
            return .error(message: failure.message, line: position.line, column: position.column)
        } catch {
            return .error(message: "无效的 JSON", line: 1, column: 1)
        }
    }

    // MARK: - 格式化 / 压缩

    /// 格式化：2 空格缩进、`"key": value`、保持键顺序与所有字面量原文。非法 JSON 返回 nil。
    public static func prettyJSON(_ text: String) -> String? {
        guard let node = parseNode(text) else { return nil }
        var out = ""
        writePretty(node, level: 0, into: &out)
        return out
    }

    /// 压缩成单行：去掉所有结构空白（字符串内部原样保留）。非法 JSON 返回 nil。
    public static func minifyJSON(_ text: String) -> String? {
        guard let node = parseNode(text) else { return nil }
        var out = ""
        writeMinified(node, into: &out)
        return out
    }

    // MARK: - 内部

    static func parseNode(_ text: String) -> JSONNode? {
        let units = Array(text.utf16)
        let tokens = tokenize(text).filter { $0.kind != .whitespace }
        guard !tokens.isEmpty else { return nil }
        var parser = JSONNodeParser(tokens: tokens, endOffset: units.count)
        return try? parser.parseDocument()
    }

    /// 偏移 → 1-based 行列（列按 UTF-16 码元：行首到偏移的距离 + 1）。
    static func lineAndColumn(in units: [UInt16], at offset: Int) -> (line: Int, column: Int) {
        let clamped = min(max(offset, 0), units.count)
        var line = 1
        var lineStart = 0
        var i = 0
        while i < clamped {
            if units[i] == 0x0A {
                line += 1
                lineStart = i + 1
            }
            i += 1
        }
        return (line, clamped - lineStart + 1)
    }

    private static func writePretty(_ node: JSONNode, level: Int, into out: inout String) {
        let pad = String(repeating: "  ", count: level)
        let childPad = String(repeating: "  ", count: level + 1)
        switch node {
        case .scalar(let raw):
            out += raw
        case .array(let items):
            if items.isEmpty {
                out += "[]"
                return
            }
            out += "[\n"
            for (index, item) in items.enumerated() {
                out += childPad
                writePretty(item, level: level + 1, into: &out)
                out += index == items.count - 1 ? "\n" : ",\n"
            }
            out += pad + "]"
        case .object(let members):
            if members.isEmpty {
                out += "{}"
                return
            }
            out += "{\n"
            for (index, member) in members.enumerated() {
                out += childPad
                out += member.key
                out += ": "
                writePretty(member.value, level: level + 1, into: &out)
                out += index == members.count - 1 ? "\n" : ",\n"
            }
            out += pad + "}"
        }
    }

    private static func writeMinified(_ node: JSONNode, into out: inout String) {
        switch node {
        case .scalar(let raw):
            out += raw
        case .array(let items):
            out += "["
            for (index, item) in items.enumerated() {
                if index > 0 { out += "," }
                writeMinified(item, into: &out)
            }
            out += "]"
        case .object(let members):
            out += "{"
            for (index, member) in members.enumerated() {
                if index > 0 { out += "," }
                out += member.key
                out += ":"
                writeMinified(member.value, into: &out)
            }
            out += "}"
        }
    }
}

// MARK: - 轻量语法树（保留字面量原文）

/// 解析出来的 JSON 节点：标量保留原文切片（含引号 / 原样数字），容器保留键序。
indirect enum JSONNode {
    case scalar(String)
    case array([JSONNode])
    case object([(key: String, value: JSONNode)])
}

/// 解析失败（带第一处问题的 UTF-16 偏移）。
struct JSONParseFailure: Error {
    let message: String
    let offset: Int
}

/// 递归下降解析器（输入 = 已去掉空白 token 的 token 序列）。
struct JSONNodeParser {
    let tokens: [JSONToken]
    let endOffset: Int
    private(set) var index = 0

    /// 嵌套上限：防止病态输入（几万个 `[`）把递归栈打爆。
    static let maxDepth = 256

    init(tokens: [JSONToken], endOffset: Int) {
        self.tokens = tokens
        self.endOffset = endOffset
    }

    mutating func parseDocument() throws -> JSONNode {
        guard !tokens.isEmpty else {
            throw JSONParseFailure(message: "内容为空", offset: 0)
        }
        let value = try parseValue(depth: 0)
        if index < tokens.count {
            throw JSONParseFailure(message: "文档末尾有多余内容", offset: tokens[index].range.location)
        }
        return value
    }

    private mutating func parseValue(depth: Int) throws -> JSONNode {
        guard index < tokens.count else {
            throw JSONParseFailure(message: "内容不完整，这里缺少 JSON 值", offset: endOffset)
        }
        let token = tokens[index]
        switch token.kind {
        case .string, .key, .number, .bool, .null:
            index += 1
            return .scalar(token.text)
        case .punctuation:
            switch token.text {
            case "{":
                return try parseObject(depth: depth)
            case "[":
                return try parseArray(depth: depth)
            default:
                throw JSONParseFailure(
                    message: "意外的字符「\(token.text)」，这里应该是一个 JSON 值",
                    offset: token.range.location
                )
            }
        case .invalid:
            throw JSONParseFailure(message: invalidTokenMessage(token), offset: token.range.location)
        case .whitespace:
            index += 1
            return try parseValue(depth: depth)
        }
    }

    private mutating func parseObject(depth: Int) throws -> JSONNode {
        guard depth < JSONNodeParser.maxDepth else {
            throw JSONParseFailure(message: "嵌套层级过深（超过 \(JSONNodeParser.maxDepth) 层）", offset: tokens[index].range.location)
        }
        index += 1 // 吃 {
        var members: [(key: String, value: JSONNode)] = []
        if index < tokens.count, tokens[index].kind == .punctuation, tokens[index].text == "}" {
            index += 1
            return .object(members)
        }
        while true {
            guard index < tokens.count else {
                throw JSONParseFailure(message: "对象没有闭合，缺少「}」", offset: endOffset)
            }
            let keyToken = tokens[index]
            if keyToken.kind == .punctuation, keyToken.text == "}" {
                // 只有前面刚吃过逗号才会走到这里
                throw JSONParseFailure(message: "结尾多了一个逗号", offset: keyToken.range.location)
            }
            guard keyToken.kind == .key || keyToken.kind == .string else {
                throw JSONParseFailure(message: objectKeyErrorMessage(keyToken), offset: keyToken.range.location)
            }
            index += 1
            guard index < tokens.count else {
                throw JSONParseFailure(message: "键后面缺少冒号「:」", offset: endOffset)
            }
            let colon = tokens[index]
            guard colon.kind == .punctuation, colon.text == ":" else {
                throw JSONParseFailure(message: "键后面缺少冒号「:」", offset: colon.range.location)
            }
            index += 1
            let value = try parseValue(depth: depth + 1)
            members.append((key: keyToken.text, value: value))

            guard index < tokens.count else {
                throw JSONParseFailure(message: "对象没有闭合，缺少「}」", offset: endOffset)
            }
            let separator = tokens[index]
            if separator.kind == .punctuation, separator.text == "," {
                index += 1
                if index < tokens.count, tokens[index].kind == .punctuation, tokens[index].text == "}" {
                    throw JSONParseFailure(message: "结尾多了一个逗号", offset: tokens[index].range.location)
                }
                continue
            }
            if separator.kind == .punctuation, separator.text == "}" {
                index += 1
                return .object(members)
            }
            throw JSONParseFailure(
                message: "对象成员之间缺少逗号（或对象缺少结束的「}」）",
                offset: separator.range.location
            )
        }
    }

    private mutating func parseArray(depth: Int) throws -> JSONNode {
        guard depth < JSONNodeParser.maxDepth else {
            throw JSONParseFailure(message: "嵌套层级过深（超过 \(JSONNodeParser.maxDepth) 层）", offset: tokens[index].range.location)
        }
        index += 1 // 吃 [
        var items: [JSONNode] = []
        if index < tokens.count, tokens[index].kind == .punctuation, tokens[index].text == "]" {
            index += 1
            return .array(items)
        }
        while true {
            guard index < tokens.count else {
                throw JSONParseFailure(message: "数组没有闭合，缺少「]」", offset: endOffset)
            }
            if tokens[index].kind == .punctuation, tokens[index].text == "]" {
                // 只有前面刚吃过逗号才会走到这里
                throw JSONParseFailure(message: "结尾多了一个逗号", offset: tokens[index].range.location)
            }
            let value = try parseValue(depth: depth + 1)
            items.append(value)
            guard index < tokens.count else {
                throw JSONParseFailure(message: "数组没有闭合，缺少「]」", offset: endOffset)
            }
            let separator = tokens[index]
            if separator.kind == .punctuation, separator.text == "," {
                index += 1
                if index < tokens.count, tokens[index].kind == .punctuation, tokens[index].text == "]" {
                    throw JSONParseFailure(message: "结尾多了一个逗号", offset: tokens[index].range.location)
                }
                continue
            }
            if separator.kind == .punctuation, separator.text == "]" {
                index += 1
                return .array(items)
            }
            throw JSONParseFailure(
                message: "数组元素之间缺少逗号（或数组缺少结束的「]」）",
                offset: separator.range.location
            )
        }
    }

    // MARK: 错误文案

    private func objectKeyErrorMessage(_ token: JSONToken) -> String {
        switch token.kind {
        case .invalid:
            return invalidTokenMessage(token)
        case .punctuation where token.text == "]":
            return "对象里出现了「]」，这里应该是键或「}」"
        default:
            return "对象的键必须是双引号字符串"
        }
    }

    private func invalidTokenMessage(_ token: JSONToken) -> String {
        let text = token.text
        if text.hasPrefix("\"") {
            return JSONNodeParser.stringIssueMessage(text)
        }
        if let first = text.unicodeScalars.first, CharacterSet.decimalDigits.contains(first) || first == "-" {
            return "无效的数字「\(JSONNodeParser.shortened(text))」"
        }
        if let first = text.unicodeScalars.first, CharacterSet.letters.contains(first) || first == "_" {
            if text == "True" || text == "False" || text == "Null" || text == "NULL" || text == "nil" {
                return "无效的字面量「\(text)」（JSON 只有小写的 true / false / null）"
            }
            return "无效的字面量「\(JSONNodeParser.shortened(text))」（应为 true / false / null）"
        }
        return "意外的字符「\(JSONNodeParser.shortened(text))」"
    }

    static func shortened(_ text: String, limit: Int = 16) -> String {
        if text.count <= limit { return text }
        return String(text.prefix(limit)) + "…"
    }

    /// 对一个被标成 invalid 的字符串片段重现扫描，给出具体原因。
    static func stringIssueMessage(_ text: String) -> String {
        let units = Array(text.utf16)
        guard units.first == 0x22 else { return "字符串格式错误" }
        var i = 1
        while i < units.count {
            let u = units[i]
            if u == 0x22 {
                // 能正常收尾却还被判非法 → 只可能是里面的转义有问题（或闭合后又跟了怪东西）
                return "字符串里有无效的转义序列（合法写法：\\\" \\\\ \\/ \\b \\f \\n \\r \\t \\uXXXX）"
            }
            if u == 0x5C {
                i += 1
                guard i < units.count else {
                    return "字符串没有闭合（缺少结束的双引号）"
                }
                let escape = units[i]
                switch escape {
                case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                    i += 1
                case 0x75:
                    var ok = i + 4 < units.count
                    if ok {
                        for k in (i + 1)...(i + 4) where !isHexUnit(units[k]) {
                            ok = false
                            break
                        }
                    }
                    if ok {
                        i += 5
                    } else {
                        return "字符串里有无效的 \\u 转义（后面要跟 4 位十六进制数）"
                    }
                default:
                    let printable = escape >= 0x20 && escape <= 0x7E
                        ? String(UnicodeScalar(UInt8(escape)))
                        : "x"
                    return "字符串里有无效的转义序列「\\\(printable)」"
                }
                continue
            }
            if u < 0x20 {
                return "字符串里不能直接出现换行或控制字符（要写成 \\n 这类转义）"
            }
            i += 1
        }
        return "字符串没有闭合（缺少结束的双引号）"
    }
}
