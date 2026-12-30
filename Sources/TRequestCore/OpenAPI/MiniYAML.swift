import Foundation

/// YAML 解析结果（失败时给中文原因 + 1-based 行号，不 throw 到调用方）。
public struct MiniYAMLErrorInfo: Hashable, Sendable {
    public let message: String
    public let line: Int

    public init(message: String, line: Int) {
        self.message = message
        self.line = line
    }
}

public struct MiniYAMLParseResult: Sendable {
    public let value: OpenAPIValue?
    public let warnings: [String]
    public let error: MiniYAMLErrorInfo?

    public var isSuccess: Bool { error == nil && value != nil }

    public init(value: OpenAPIValue?, warnings: [String], error: MiniYAMLErrorInfo?) {
        self.value = value
        self.warnings = warnings
        self.error = error
    }
}

/// 够用就好的 YAML 子集解析器（零第三方依赖，OpenAPI 导入用）。
///
/// **支持**
/// - 块映射（`key: value`、嵌套缩进、带引号的键）与块序列（`- item`、`- key: value` 紧凑写法、`- - a` 嵌套、映射下同缩进序列）；
/// - 标量：普通标量、单引号（`''` 转义）、双引号（`\n` `\t` `\r` `\\` `\"` `\/` `\0` `\b` `\f` `\uXXXX` `\UXXXXXXXX` `\xNN` 与 `\` 续行）、
///   `|` / `>` 块标量（`-` / `+` chomp 与显式缩进数字）；
/// - flow 集合 `[...]` / `{...}`（可跨行、尾逗号、字符串键）；
/// - 注释（`#` 前必须是空白或行首；引号 / URL 里的 `#` 不算）、`---` / `...` 文档标记（多文档只读第一个并给 warning）、`%YAML` 指令；
/// - 简单锚点 `&name` / 别名 `*name`（同文档内）与合并键 `<<`（对象或对象数组）；
/// - 常见类型识别：null（`null` / `~` / 空）、布尔（`true` / `false` 大小写变体）、十进制整数 / 浮点 / 科学计数、`0x` 十六进制、`0o` 八进制
///   （十六 / 八进制转成十进制字面量，保证能写出合法 JSON）；其余一律按字符串。
///
/// **不支持（不报错，按字符串兜底或给 warning）**
/// - 多行普通标量折行（`key: 第一行` 下一行缩进续写 → 缩进不一致报错）、复杂键 `? key`、标签（`!!str` 等按普通文本）；
/// - YAML 1.1 布尔（`yes` / `no` / `on` / `off` 一律按字符串）、时间戳（按字符串）、`.inf` / `.nan`（按字符串）；
/// - 锚点可以引用（`*name`），但别名作为映射键不支持。
public enum MiniYAML {

    public static func parse(_ text: String) -> MiniYAMLParseResult {
        var parser = YAMLParser(text: text)
        do {
            let value = try parser.parseDocument()
            return MiniYAMLParseResult(value: value, warnings: parser.warnings, error: nil)
        } catch let failure as YAMLParser.Failure {
            return MiniYAMLParseResult(
                value: nil,
                warnings: parser.warnings,
                error: MiniYAMLErrorInfo(message: failure.message, line: failure.line)
            )
        } catch {
            return MiniYAMLParseResult(
                value: nil,
                warnings: parser.warnings,
                error: MiniYAMLErrorInfo(message: "YAML 解析失败", line: 1)
            )
        }
    }
}

// MARK: - 解析器

struct YAMLParser {

    struct Failure: Error {
        let message: String
        let line: Int
    }

    struct Line {
        var number: Int
        var indent: Int
        var content: String
        var raw: String
    }

    static let maxDepth = 128

    var lines: [Line] = []
    var index = 0
    var warnings: [String] = []
    var anchors: [String: OpenAPIValue] = [:]

    init(text: String) {
        var normalized = text
        if normalized.hasPrefix("\u{FEFF}") { normalized.removeFirst() }
        normalized = normalized.replacingOccurrences(of: "\r\n", with: "\n")
        normalized = normalized.replacingOccurrences(of: "\r", with: "\n")
        let rawLines = normalized.components(separatedBy: "\n")
        var tabWarned = false
        for (offset, raw) in rawLines.enumerated() {
            var indent = 0
            var sawTab = false
            for ch in raw {
                if ch == " " { indent += 1 }
                else if ch == "\t" { indent += 1; sawTab = true }
                else { break }
            }
            if sawTab && !tabWarned {
                tabWarned = true
                warnings.append("YAML 第 \(offset + 1) 行的缩进里有 Tab，已按 1 个空格处理")
            }
            let content = indent > 0 ? String(raw.dropFirst(indent)) : raw
            lines.append(Line(number: offset + 1, indent: indent, content: content, raw: raw))
        }
    }

    // MARK: 文档

    mutating func parseDocument() throws -> OpenAPIValue {
        skipIgnorable()
        // %YAML / %TAG 指令：跳过
        while index < lines.count, lines[index].indent == 0, lines[index].content.hasPrefix("%") {
            index += 1
            skipIgnorable()
        }
        if index < lines.count, Self.isDocumentStart(lines[index]) {
            let line = lines[index]
            let tail = line.content.dropFirst(3)
            let stripped = tail.drop(while: { $0 == " " || $0 == "\t" })
            let trimmed = stripped.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                index += 1
            } else {
                // `--- key: value`：把同行的剩余内容当成文档根（列 = 原缩进 + 3 + 空格数）
                let col = line.indent + 3 + (tail.count - stripped.count)
                lines[index].content = String(stripped)
                lines[index].indent = col
            }
        }
        skipIgnorable()
        guard index < lines.count else { return .null }
        if Self.isDocumentEnd(lines[index]) { return .null }

        let first = lines[index]
        let value: OpenAPIValue
        if isBlockScalarHeader(first.content) {
            value = try parseBlockScalar(header: first.content, minIndent: -1, depth: 0)
        } else {
            value = try parseBlock(indent: first.indent, depth: 0)
        }

        skipIgnorable()
        if index < lines.count {
            let leftover = lines[index]
            if Self.isDocumentStart(leftover) {
                warnings.append("YAML 包含多个文档，只读取第一个文档（第 \(leftover.number) 行起的后续文档已忽略）")
            } else if Self.isDocumentEnd(leftover) {
                warnings.append("YAML 第 \(leftover.number) 行之后的文档内容已忽略")
            } else {
                warnings.append("YAML 第 \(leftover.number) 行起的内容未能解析，已忽略")
            }
        }
        return value
    }

    // MARK: 基础判断

    func isIgnorable(_ line: Line) -> Bool {
        let trimmed = line.content.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || trimmed.hasPrefix("#")
    }

    static func isDocumentStart(_ line: Line) -> Bool {
        guard line.indent == 0 else { return false }
        let content = line.content
        return content == "---" || content.hasPrefix("--- ") || content.hasPrefix("---\t")
    }

    static func isDocumentEnd(_ line: Line) -> Bool {
        guard line.indent == 0 else { return false }
        let content = line.content
        return content == "..." || content.hasPrefix("... ")
    }

    func isDocumentMarker(_ line: Line) -> Bool {
        Self.isDocumentStart(line) || Self.isDocumentEnd(line)
    }

    mutating func skipIgnorable() {
        while index < lines.count && isIgnorable(lines[index]) { index += 1 }
    }

    func lineNumber(at idx: Int) -> Int {
        guard idx >= 0, idx < lines.count else { return lines.last?.number ?? 1 }
        return lines[idx].number
    }

    static func isSequenceEntry(_ content: String) -> Bool {
        content == "-" || content.hasPrefix("- ") || content.hasPrefix("-\t")
    }

    func isSequenceEntry(_ content: String) -> Bool { Self.isSequenceEntry(content) }

    /// 值是否以块标量标记开头（`|` / `>`）；标记本身是否合法由 `parseBlockScalar` 校验（非法时报错）。
    static func isBlockScalarHeader(_ content: String) -> Bool {
        let trimmed = content.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first else { return false }
        return first == "|" || first == ">"
    }

    func isBlockScalarHeader(_ content: String) -> Bool { Self.isBlockScalarHeader(content) }

    // MARK: 块解析

    mutating func parseBlock(indent: Int, depth: Int) throws -> OpenAPIValue {
        if depth > Self.maxDepth {
            throw Failure(message: "YAML 嵌套层级过深（超过 \(Self.maxDepth) 层）", line: lineNumber(at: index))
        }
        skipIgnorable()
        guard index < lines.count else { return .null }
        let line = lines[index]
        if isDocumentMarker(line) { return .null }
        if line.indent < indent { return .null }
        if line.indent > indent {
            // 容错：比调用方预期更深 —— 以这一行自己的缩进为准
            return try parseBlock(indent: line.indent, depth: depth + 1)
        }
        if isSequenceEntry(line.content) {
            return try parseSequence(indent: indent, depth: depth)
        }
        if Self.splitMappingEntry(line.content) != nil {
            return try parseMapping(indent: indent, depth: depth)
        }
        if isBlockScalarHeader(line.content) {
            return try parseBlockScalar(header: line.content, minIndent: indent - 1, depth: depth)
        }
        return try parseInlineText(line.content, startLineIndex: index, depth: depth)
    }

    mutating func parseMapping(indent: Int, depth: Int) throws -> OpenAPIValue {
        if depth > Self.maxDepth {
            throw Failure(message: "YAML 嵌套层级过深（超过 \(Self.maxDepth) 层）", line: lineNumber(at: index))
        }
        var members: [OpenAPIObjectMember] = []
        while true {
            skipIgnorable()
            guard index < lines.count else { break }
            let line = lines[index]
            if isDocumentMarker(line) { break }
            if line.indent < indent { break }
            if line.indent > indent {
                throw Failure(
                    message: "YAML 第 \(line.number) 行缩进不一致（预期 \(indent) 个空格）",
                    line: line.number
                )
            }
            if isSequenceEntry(line.content) { break }
            guard let entry = Self.splitMappingEntry(line.content) else {
                throw Failure(
                    message: "YAML 第 \(line.number) 行无法解析：缺少键值分隔的冒号「:」",
                    line: line.number
                )
            }
            let key = entry.key
            var rawValue = Self.stripYAMLComment(entry.value)
            var anchorName: String? = nil
            if rawValue.hasPrefix("&"), let split = splitAnchorPrefix(rawValue) {
                anchorName = split.name
                rawValue = split.rest
            }
            let value: OpenAPIValue
            if rawValue.isEmpty {
                // 嵌套块 / 同缩进序列 / null
                index += 1
                skipIgnorable()
                if index < lines.count, !isDocumentMarker(lines[index]), lines[index].indent > indent {
                    value = try parseBlock(indent: lines[index].indent, depth: depth + 1)
                } else if index < lines.count, !isDocumentMarker(lines[index]),
                          lines[index].indent == indent, isSequenceEntry(lines[index].content) {
                    value = try parseSequence(indent: indent, depth: depth + 1)
                } else {
                    value = .null
                }
            } else if isBlockScalarHeader(rawValue) {
                value = try parseBlockScalar(header: rawValue, minIndent: indent, depth: depth + 1)
            } else {
                value = try parseInlineText(rawValue, startLineIndex: index, depth: depth + 1)
            }
            if let anchorName { anchors[anchorName] = value }
            if key == "<<" {
                Self.mergeMembers(&members, value: value)
            } else {
                Self.setMember(&members, key: key, value: value)
            }
        }
        return .object(members)
    }

    mutating func parseSequence(indent: Int, depth: Int) throws -> OpenAPIValue {
        if depth > Self.maxDepth {
            throw Failure(message: "YAML 嵌套层级过深（超过 \(Self.maxDepth) 层）", line: lineNumber(at: index))
        }
        var items: [OpenAPIValue] = []
        while true {
            skipIgnorable()
            guard index < lines.count else { break }
            let line = lines[index]
            if isDocumentMarker(line) { break }
            if line.indent < indent { break }
            if line.indent > indent {
                throw Failure(
                    message: "YAML 第 \(line.number) 行缩进不一致（序列缩进 \(indent) 个空格）",
                    line: line.number
                )
            }
            if !isSequenceEntry(line.content) { break }
            let afterDash = line.content.dropFirst()
            let leadingSpaces = afterDash.prefix(while: { $0 == " " || $0 == "\t" }).count
            var rest = String(afterDash.dropFirst(leadingSpaces))
            let itemColumn = line.indent + 1 + leadingSpaces

            if rest.trimmingCharacters(in: .whitespaces).isEmpty {
                index += 1
                skipIgnorable()
                if index < lines.count, !isDocumentMarker(lines[index]), lines[index].indent > indent {
                    items.append(try parseBlock(indent: lines[index].indent, depth: depth + 1))
                } else {
                    items.append(.null)
                }
                continue
            }

            rest = Self.stripYAMLComment(rest)
            if rest.isEmpty {
                // 只有注释 → 与空条目相同
                index += 1
                skipIgnorable()
                if index < lines.count, !isDocumentMarker(lines[index]), lines[index].indent > indent {
                    items.append(try parseBlock(indent: lines[index].indent, depth: depth + 1))
                } else {
                    items.append(.null)
                }
                continue
            }

            var anchorName: String? = nil
            if rest.hasPrefix("&"), let split = splitAnchorPrefix(rest) {
                anchorName = split.name
                rest = split.rest
                if rest.isEmpty {
                    index += 1
                    skipIgnorable()
                    let nested: OpenAPIValue
                    if index < lines.count, !isDocumentMarker(lines[index]), lines[index].indent > indent {
                        nested = try parseBlock(indent: lines[index].indent, depth: depth + 1)
                    } else {
                        nested = .null
                    }
                    if let anchorName { anchors[anchorName] = nested }
                    items.append(nested)
                    continue
                }
            }

            if isBlockScalarHeader(rest) {
                let value = try parseBlockScalar(header: rest, minIndent: indent, depth: depth + 1)
                if let anchorName { anchors[anchorName] = value }
                items.append(value)
                continue
            }

            if isSequenceEntry(rest) || Self.splitMappingEntry(rest) != nil {
                // 紧凑嵌套：把当前行改写成 rest（列 = itemColumn），继续按块解析
                lines[index].content = rest
                lines[index].indent = itemColumn
                let value = try parseBlock(indent: itemColumn, depth: depth + 1)
                if let anchorName { anchors[anchorName] = value }
                items.append(value)
                continue
            }

            let value = try parseInlineText(rest, startLineIndex: index, depth: depth + 1)
            if let anchorName { anchors[anchorName] = value }
            items.append(value)
        }
        return .array(items)
    }

    // MARK: 块标量 | >

    mutating func parseBlockScalar(header: String, minIndent: Int, depth: Int) throws -> OpenAPIValue {
        let headerNumber = lineNumber(at: index)
        let chars = Array(header)
        guard let style = chars.first, style == "|" || style == ">" else {
            throw Failure(message: "块标量标记无效：「\(header)」", line: headerNumber)
        }
        var chomp: Character = " "
        var explicitIndent: Int? = nil
        var i = 1
        while i < chars.count {
            let c = chars[i]
            if c == "-" { chomp = "-" }
            else if c == "+" { chomp = "+" }
            else if let digit = c.wholeNumberValue, digit >= 1, digit <= 9, explicitIndent == nil { explicitIndent = digit }
            else if c == " " || c == "\t" { /* 空白 */ }
            else if c == "#" { break }
            else {
                throw Failure(message: "YAML 第 \(headerNumber) 行的块标量标记无效：「\(header)」", line: headerNumber)
            }
            i += 1
        }
        index += 1
        var contentIndent: Int? = explicitIndent.map { max(minIndent, 0) + $0 }
        var collected: [String] = []
        while index < lines.count {
            let line = lines[index]
            let trimmedRaw = line.raw.trimmingCharacters(in: .whitespaces)
            if trimmedRaw.isEmpty {
                collected.append("")
                index += 1
                continue
            }
            if contentIndent == nil {
                if line.indent <= minIndent { break }
                contentIndent = line.indent
            }
            let ci = contentIndent ?? 0
            if line.indent < ci { break }
            collected.append(String(line.raw.dropFirst(min(ci, line.raw.count))))
            index += 1
        }
        var trailingEmpty = 0
        while let last = collected.last, last.isEmpty {
            collected.removeLast()
            trailingEmpty += 1
        }
        let body: String
        if style == ">" {
            body = Self.foldLines(collected)
        } else {
            body = collected.joined(separator: "\n")
        }
        let result: String
        switch chomp {
        case "-":
            result = body
        case "+":
            if body.isEmpty {
                result = String(repeating: "\n", count: trailingEmpty)
            } else {
                result = body + String(repeating: "\n", count: 1 + trailingEmpty)
            }
        default:
            result = body.isEmpty ? "" : body + "\n"
        }
        return .string(result)
    }

    /// `>` 折叠：普通行之间折叠成空格，空行变换行，缩进更深的行原样保留换行。
    static func foldLines(_ lines: [String]) -> String {
        enum Kind { case normal, more }
        var result = ""
        var previous: Kind? = nil
        var blanks = 0
        for line in lines {
            if line.isEmpty {
                blanks += 1
                continue
            }
            let first = line.first
            let kind: Kind = (first == " " || first == "\t") ? .more : .normal
            if let prev = previous {
                switch (prev, kind) {
                case (.normal, .normal):
                    if blanks == 0 {
                        result += " "
                    } else {
                        result += String(repeating: "\n", count: blanks)
                    }
                default:
                    result += String(repeating: "\n", count: (blanks > 0 ? 1 + blanks : 1))
                }
            }
            result += line
            previous = kind
            blanks = 0
        }
        return result
    }

    // MARK: 行内值（标量 / flow / 引号 / 别名）

    mutating func parseInlineText(_ text: String, startLineIndex: Int, depth: Int) throws -> OpenAPIValue {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            index = startLineIndex + 1
            return .null
        }
        if let first = trimmed.first, "[{\"'*".contains(first) {
            // flow 集合 / 引号字符串可能需要跨行拼接
            var combined = trimmed
            var consumed = 1
            while !Self.inlineIsComplete(combined) {
                let next = startLineIndex + consumed
                if next >= lines.count {
                    let reason: String
                    switch first {
                    case "\"": reason = "双引号字符串没有闭合"
                    case "'": reason = "单引号字符串没有闭合"
                    default: reason = "flow 集合没有闭合"
                    }
                    throw Failure(message: "YAML \(reason)", line: lines[startLineIndex].number)
                }
                combined += "\n" + lines[next].content
                consumed += 1
            }
            index = startLineIndex + consumed
            let lineNumber = lines[startLineIndex].number
            let flow = YAMLFlowParser(
                text: combined,
                lineNumber: lineNumber,
                anchors: anchors,
                warnings: warnings,
                depth: depth
            )
            let value = try flow.parseDocument()
            anchors.merge(flow.anchors) { _, new in new }
            if flow.warnings.count > warnings.count {
                warnings = flow.warnings
            }
            return value
        }
        index = startLineIndex + 1
        let plain = Self.stripYAMLComment(trimmed)
        return Self.resolvePlainScalar(plain)
    }

    static func inlineIsComplete(_ text: String) -> Bool {
        let chars = Array(text)
        guard let first = chars.first else { return true }
        if first == "*" { return true }
        var i = 0
        var depth = 0
        var quote: Character? = nil
        var lastSignificant: Character? = nil
        while i < chars.count {
            let c = chars[i]
            if let q = quote {
                if q == "\"" {
                    if c == "\\" { i += 2; continue }
                    if c == "\"" { quote = nil; lastSignificant = "q" }
                } else {
                    if c == "'" {
                        if i + 1 < chars.count && chars[i + 1] == "'" { i += 2; continue }
                        quote = nil
                        lastSignificant = "q"
                    }
                }
                i += 1
                continue
            }
            if (c == "\"" || c == "'") && (lastSignificant == nil || "[{,:".contains(lastSignificant!)) {
                quote = c
                i += 1
                continue
            }
            if c == "[" || c == "{" {
                depth += 1
                lastSignificant = c
                i += 1
                continue
            }
            if c == "]" || c == "}" {
                depth -= 1
                lastSignificant = c
                i += 1
                continue
            }
            if c == "#" && (i == 0 || chars[i - 1] == " " || chars[i - 1] == "\t" || chars[i - 1] == "\n") {
                while i < chars.count && chars[i] != "\n" { i += 1 }
                continue
            }
            if !c.isWhitespace { lastSignificant = c }
            i += 1
        }
        return quote == nil && depth <= 0
    }

    // MARK: 辅助

    func splitAnchorPrefix(_ text: String) -> (name: String, rest: String)? {
        guard text.hasPrefix("&") else { return nil }
        let body = text.dropFirst()
        let nameChars = body.prefix(while: { !$0.isWhitespace && !",[]{}".contains($0) })
        let name = String(nameChars)
        guard !name.isEmpty else { return nil }
        let rest = String(body.dropFirst(nameChars.count)).trimmingCharacters(in: .whitespaces)
        return (name, rest)
    }

    /// 拆 `key: value`：带引号的键支持；普通键找第一个「后跟空白或行尾」的冒号。
    static func splitMappingEntry(_ content: String) -> (key: String, value: String)? {
        let chars = Array(content)
        guard !chars.isEmpty else { return nil }
        if chars[0] == "\"" || chars[0] == "'" {
            guard let close = closingQuoteIndex(chars, from: 0) else { return nil }
            let keyRaw = String(chars[0...close])
            var i = close + 1
            while i < chars.count && (chars[i] == " " || chars[i] == "\t") { i += 1 }
            guard i < chars.count, chars[i] == ":" else { return nil }
            let key = decodeQuotedKey(keyRaw)
            let value = String(chars[(i + 1)...]).trimmingCharacters(in: .whitespaces)
            return (key, value)
        }
        var i = 0
        while i < chars.count {
            if chars[i] == ":" {
                let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
                if next == nil || next == " " || next == "\t" {
                    let key = String(chars[0..<i]).trimmingCharacters(in: .whitespaces)
                    let value = String(chars[(i + 1)...]).trimmingCharacters(in: .whitespaces)
                    return (key, value)
                }
            }
            i += 1
        }
        return nil
    }

    static func closingQuoteIndex(_ chars: [Character], from start: Int) -> Int? {
        let quote = chars[start]
        var i = start + 1
        while i < chars.count {
            let c = chars[i]
            if quote == "\"" {
                if c == "\\" { i += 2; continue }
                if c == "\"" { return i }
            } else {
                if c == "'" {
                    if i + 1 < chars.count && chars[i + 1] == "'" { i += 2; continue }
                    return i
                }
            }
            i += 1
        }
        return nil
    }

    static func decodeQuotedKey(_ raw: String) -> String {
        let flow = YAMLFlowParser(text: raw, lineNumber: 0, anchors: [:], warnings: [], depth: 0)
        if let value = try? flow.parseDocument(), case .string(let string) = value {
            return string
        }
        return raw
    }

    /// 去掉行尾注释：`#` 在行首或前面是空白，且不在引号里才当注释。
    static func stripYAMLComment(_ text: String) -> String {
        let chars = Array(text)
        var quote: Character? = nil
        var lastSignificant: Character? = nil
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if let q = quote {
                if q == "\"" {
                    if c == "\\" { i += 2; continue }
                    if c == "\"" { quote = nil }
                } else {
                    if c == "'" {
                        if i + 1 < chars.count && chars[i + 1] == "'" { i += 2; continue }
                        quote = nil
                    }
                }
                i += 1
                continue
            }
            if (c == "\"" || c == "'") && (i == 0 || "[{,:".contains(chars[i - 1]) || chars[i - 1] == " " || chars[i - 1] == "\t") {
                // 引号只有出现在值开头（或 flow 分隔符之后）才算字符串起始；
                // 普通标量中间的撇号（it's）不算，`foo "bar"` 这种也不算。
                if i == 0 || lastSignificant == nil || "[{,:".contains(lastSignificant!) {
                    quote = c
                    lastSignificant = c
                    i += 1
                    continue
                }
            }
            if c == "#" && (i == 0 || chars[i - 1] == " " || chars[i - 1] == "\t") {
                return String(chars[0..<i]).trimmingCharacters(in: .whitespaces)
            }
            if !c.isWhitespace { lastSignificant = c }
            i += 1
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    static func setMember(_ members: inout [OpenAPIObjectMember], key: String, value: OpenAPIValue) {
        if let existing = members.lastIndex(where: { $0.key == key }) {
            members[existing].value = value
        } else {
            members.append(OpenAPIObjectMember(key: key, value: value))
        }
    }

    static func mergeMembers(_ members: inout [OpenAPIObjectMember], value: OpenAPIValue) {
        switch value {
        case .object(let others):
            for member in others where !members.contains(where: { $0.key == member.key }) {
                members.append(member)
            }
        case .array(let list):
            for item in list {
                if case .object(let others) = item {
                    for member in others where !members.contains(where: { $0.key == member.key }) {
                        members.append(member)
                    }
                }
            }
        default:
            break
        }
    }

    // MARK: 普通标量类型识别

    static func resolvePlainScalar(_ raw: String) -> OpenAPIValue {
        let text = raw.trimmingCharacters(in: .whitespaces)
        if text.isEmpty || text == "~" { return .null }
        switch text {
        case "null", "Null", "NULL": return .null
        case "true", "True", "TRUE": return .bool(true)
        case "false", "False", "FALSE": return .bool(false)
        default: break
        }
        if let number = normalizeNumber(text) {
            return .number(number)
        }
        return .string(text)
    }

    /// 把 YAML 数字字面量归一成合法 JSON 数字（`+5` → `5`、`.5` → `0.5`、`1.` → `1.0`、十六 / 八进制转十进制）；不是数字返回 nil。
    static func normalizeNumber(_ raw: String) -> String? {
        var text = raw
        var negative = false
        if text.hasPrefix("+") { text.removeFirst() }
        else if text.hasPrefix("-") { negative = true; text.removeFirst() }
        guard !text.isEmpty else { return nil }

        // 0x / 0o
        let lower = text.lowercased()
        if lower.hasPrefix("0x") {
            let digits = String(lower.dropFirst(2))
            guard !digits.isEmpty, digits.allSatisfy({ $0.isHexDigit }),
                  let value = Int64(digits, radix: 16) else { return nil }
            return (negative ? "-" : "") + String(value)
        }
        if lower.hasPrefix("0o") {
            let digits = String(lower.dropFirst(2))
            guard !digits.isEmpty, digits.allSatisfy({ $0 >= "0" && $0 <= "7" }),
                  let value = Int64(digits, radix: 8) else { return nil }
            return (negative ? "-" : "") + String(value)
        }

        // 十进制 / 浮点 / 科学计数
        let chars = Array(text)
        var i = 0
        var intDigits = ""
        while i < chars.count, chars[i].isNumber, chars[i].isASCII { intDigits.append(chars[i]); i += 1 }
        var fracDigits: String? = nil
        if i < chars.count, chars[i] == "." {
            i += 1
            var frac = ""
            while i < chars.count, chars[i].isNumber, chars[i].isASCII { frac.append(chars[i]); i += 1 }
            fracDigits = frac
        }
        var expPart: String? = nil
        if i < chars.count, chars[i] == "e" || chars[i] == "E" {
            i += 1
            var sign = ""
            if i < chars.count, chars[i] == "+" || chars[i] == "-" {
                if chars[i] == "-" { sign = "-" }
                i += 1
            }
            var digits = ""
            while i < chars.count, chars[i].isNumber, chars[i].isASCII { digits.append(chars[i]); i += 1 }
            guard !digits.isEmpty else { return nil }
            expPart = "e" + sign + digits
        }
        guard i == chars.count else { return nil }
        guard !intDigits.isEmpty || !(fracDigits ?? "").isEmpty else { return nil }

        // JSON 不允许前导 0（如 007）
        if intDigits.count > 1 && intDigits.hasPrefix("0") {
            intDigits = String(intDigits.drop(while: { $0 == "0" }))
            if intDigits.isEmpty { intDigits = "0" }
        }
        if intDigits.isEmpty { intDigits = "0" }
        var result = intDigits
        if let fracDigits, fracDigits.count > 0 {
            result += "." + fracDigits
        } else if fracDigits != nil && expPart == nil {
            // "1." 末尾的点：补 0 成 1.0（保持浮点语义且合法）
            result += ".0"
        }
        if let expPart { result += expPart }
        return (negative ? "-" : "") + result
    }
}

// MARK: - flow 集合 / 引号字符串解析器

final class YAMLFlowParser {

    static let maxDepth = 128

    let chars: [Character]
    var pos = 0
    let lineNumber: Int
    var anchors: [String: OpenAPIValue]
    var warnings: [String]
    let depth: Int
    var nesting = 0

    init(text: String, lineNumber: Int, anchors: [String: OpenAPIValue], warnings: [String], depth: Int) {
        self.chars = Array(text)
        self.lineNumber = lineNumber
        self.anchors = anchors
        self.warnings = warnings
        self.depth = depth
    }

    func parseDocument() throws -> OpenAPIValue {
        if depth > YAMLParser.maxDepth {
            throw YAMLParser.Failure(message: "YAML 嵌套层级过深（超过 \(YAMLParser.maxDepth) 层）", line: lineNumber)
        }
        skipWhitespace()
        let value = try parseValue()
        skipWhitespace()
        if pos < chars.count {
            let rest = String(chars[pos...]).trimmingCharacters(in: .whitespacesAndNewlines)
            throw YAMLParser.Failure(
                message: "YAML 第 \(lineNumber) 行有无法解析的多余内容：「\(String(rest.prefix(24)))」",
                line: lineNumber
            )
        }
        return value
    }

    // MARK: 跳过空白 / 注释

    func skipWhitespace() {
        while pos < chars.count {
            let c = chars[pos]
            if c == " " || c == "\t" || c == "\n" || c == "\r" {
                pos += 1
                continue
            }
            if c == "#" {
                while pos < chars.count && chars[pos] != "\n" { pos += 1 }
                continue
            }
            break
        }
    }

    // MARK: 值

    func parseValue() throws -> OpenAPIValue {
        skipWhitespace()
        guard pos < chars.count else {
            throw YAMLParser.Failure(message: "YAML 第 \(lineNumber) 行这里缺少值", line: lineNumber)
        }
        let c = chars[pos]
        switch c {
        case "&":
            pos += 1
            let name = readAnchorName()
            skipWhitespace()
            let value: OpenAPIValue
            if pos >= chars.count || ",]}".contains(chars[pos]) {
                value = .null
            } else {
                value = try parseValue()
            }
            if !name.isEmpty { anchors[name] = value }
            return value
        case "*":
            pos += 1
            let name = readAnchorName()
            if let value = anchors[name] { return value }
            warnings.append("YAML 引用了未知的锚点「*\(name)」，已按 null 处理")
            return .null
        case "[":
            return try parseFlowSequence()
        case "{":
            return try parseFlowMapping()
        case "\"":
            return .string(try parseDoubleQuoted())
        case "'":
            return .string(try parseSingleQuoted())
        default:
            return parsePlainFlowScalar()
        }
    }

    func readAnchorName() -> String {
        var name = ""
        while pos < chars.count {
            let c = chars[pos]
            if c.isWhitespace || ",[]{}:".contains(c) { break }
            name.append(c)
            pos += 1
        }
        return name
    }

    func parseFlowSequence() throws -> OpenAPIValue {
        nesting += 1
        defer { nesting -= 1 }
        if nesting > Self.maxDepth {
            throw YAMLParser.Failure(message: "YAML 嵌套层级过深（超过 \(Self.maxDepth) 层）", line: lineNumber)
        }
        pos += 1 // [
        var items: [OpenAPIValue] = []
        skipWhitespace()
        if pos < chars.count, chars[pos] == "]" {
            pos += 1
            return .array(items)
        }
        while true {
            skipWhitespace()
            if pos >= chars.count {
                throw YAMLParser.Failure(message: "YAML flow 数组没有闭合（缺少 ]）", line: lineNumber)
            }
            if chars[pos] == "]" {
                pos += 1
                break
            }
            items.append(try parseValue())
            skipWhitespace()
            if pos >= chars.count {
                throw YAMLParser.Failure(message: "YAML flow 数组没有闭合（缺少 ]）", line: lineNumber)
            }
            if chars[pos] == "," {
                pos += 1
                skipWhitespace()
                if pos < chars.count, chars[pos] == "]" {
                    pos += 1
                    break
                }
                continue
            }
            if chars[pos] == "]" {
                pos += 1
                break
            }
            throw YAMLParser.Failure(message: "YAML flow 数组元素之间缺少逗号（或缺少 ]）", line: lineNumber)
        }
        return .array(items)
    }

    func parseFlowMapping() throws -> OpenAPIValue {
        nesting += 1
        defer { nesting -= 1 }
        if nesting > Self.maxDepth {
            throw YAMLParser.Failure(message: "YAML 嵌套层级过深（超过 \(Self.maxDepth) 层）", line: lineNumber)
        }
        pos += 1 // {
        var members: [OpenAPIObjectMember] = []
        skipWhitespace()
        if pos < chars.count, chars[pos] == "}" {
            pos += 1
            return .object(members)
        }
        while true {
            skipWhitespace()
            if pos >= chars.count {
                throw YAMLParser.Failure(message: "YAML flow 对象没有闭合（缺少 }）", line: lineNumber)
            }
            if chars[pos] == "}" {
                pos += 1
                break
            }
            let key: String
            let c = chars[pos]
            if c == "\"" {
                key = try parseDoubleQuoted()
            } else if c == "'" {
                key = try parseSingleQuoted()
            } else {
                let start = pos
                while pos < chars.count {
                    let ch = chars[pos]
                    if ch == ":" || ch == "," || ch == "}" || ch == "]" || ch == "\n" { break }
                    pos += 1
                }
                key = String(chars[start..<pos]).trimmingCharacters(in: .whitespaces)
            }
            skipWhitespace()
            var value: OpenAPIValue = .null
            if pos < chars.count, chars[pos] == ":" {
                pos += 1
                skipWhitespace()
                if pos < chars.count, chars[pos] == "," || chars[pos] == "}" {
                    value = .null
                } else if pos < chars.count {
                    value = try parseValue()
                }
            }
            if key == "<<" {
                YAMLParser.mergeMembers(&members, value: value)
            } else {
                YAMLParser.setMember(&members, key: key, value: value)
            }
            skipWhitespace()
            if pos >= chars.count {
                throw YAMLParser.Failure(message: "YAML flow 对象没有闭合（缺少 }）", line: lineNumber)
            }
            if chars[pos] == "," {
                pos += 1
                skipWhitespace()
                if pos < chars.count, chars[pos] == "}" {
                    pos += 1
                    break
                }
                continue
            }
            if chars[pos] == "}" {
                pos += 1
                break
            }
            throw YAMLParser.Failure(message: "YAML flow 对象成员之间缺少逗号（或缺少 }）", line: lineNumber)
        }
        return .object(members)
    }

    func parsePlainFlowScalar() -> OpenAPIValue {
        let start = pos
        while pos < chars.count {
            let c = chars[pos]
            if c == "," || c == "]" || c == "}" || c == "\n" { break }
            if c == ":" {
                let next: Character? = pos + 1 < chars.count ? chars[pos + 1] : nil
                if next == nil || next == " " || next == "\t" || next == "\n" || next == "," || next == "]" || next == "}" {
                    break
                }
            }
            if c == "#" && pos > start && (chars[pos - 1] == " " || chars[pos - 1] == "\t") { break }
            pos += 1
        }
        let raw = String(chars[start..<pos])
        return YAMLParser.resolvePlainScalar(raw)
    }

    // MARK: 引号字符串

    func parseDoubleQuoted() throws -> String {
        pos += 1 // opening "
        var result = ""
        while pos < chars.count {
            let c = chars[pos]
            if c == "\"" {
                pos += 1
                return result
            }
            if c == "\\" {
                pos += 1
                guard pos < chars.count else { break }
                let escape = chars[pos]
                pos += 1
                switch escape {
                case "n": result.append("\n")
                case "t": result.append("\t")
                case "r": result.append("\r")
                case "\\": result.append("\\")
                case "\"": result.append("\"")
                case "/": result.append("/")
                case "0": result.append("\0")
                case "a": result.append("\u{07}")
                case "b": result.append("\u{08}")
                case "f": result.append("\u{0C}")
                case "v": result.append("\u{0B}")
                case "e": result.append("\u{1B}")
                case " ": result.append(" ")
                case "x":
                    if let scalar = takeHexScalar(2) { result.unicodeScalars.append(scalar) } else { result.append("x") }
                case "u":
                    if let scalar = takeHexScalar(4) { result.unicodeScalars.append(scalar) } else { result.append("u") }
                case "U":
                    if let scalar = takeHexScalar(8) { result.unicodeScalars.append(scalar) } else { result.append("U") }
                case "\n":
                    // 续行：吞掉下一行行首空白
                    while pos < chars.count, chars[pos] == " " || chars[pos] == "\t" { pos += 1 }
                default:
                    result.append(escape)
                }
                continue
            }
            result.append(c)
            pos += 1
        }
        throw YAMLParser.Failure(message: "YAML 双引号字符串没有闭合", line: lineNumber)
    }

    func takeHexScalar(_ count: Int) -> Unicode.Scalar? {
        guard pos + count <= chars.count else { return nil }
        var value: UInt32 = 0
        for offset in 0..<count {
            let ch = chars[pos + offset]
            guard let digit = ch.hexDigitValue else { return nil }
            value = value << 4 | UInt32(digit)
        }
        pos += count
        return Unicode.Scalar(value)
    }

    func parseSingleQuoted() throws -> String {
        pos += 1 // opening '
        var result = ""
        while pos < chars.count {
            let c = chars[pos]
            if c == "'" {
                if pos + 1 < chars.count, chars[pos + 1] == "'" {
                    result.append("'")
                    pos += 2
                    continue
                }
                pos += 1
                return result
            }
            result.append(c)
            pos += 1
        }
        throw YAMLParser.Failure(message: "YAML 单引号字符串没有闭合", line: lineNumber)
    }
}
