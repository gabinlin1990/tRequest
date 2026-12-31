import Foundation
import Combine
import TRequestCore

// MARK: - 限制（写死，配 docs/MEMORY.md 内存规则）

/// JSON 树视图的硬上限。全部集中在这里，便于测试与文档对照。
enum JSONTreeLimits {
    /// 响应体原始字节上限：超过就不做树状解析（提示过大，改用 Pretty / Raw）。
    static let maxSourceBytes = 2 * 1024 * 1024
    /// 源 JSON 文本字符上限（沿用响应显示前缀上限 200,000 字符）。
    static let maxSourceCharacters = ResponseBodyDisplay.defaultCharacterLimit
    /// 树上最多保留的节点数（含容器与叶子；超出的子节点截断并计数）。
    static let maxNodes = 50_000
    /// 展开数组时默认先显示多少项（其余收在「…还有 N 项」行里）。
    static let arrayPageSize = 50
    /// 标量字符串预览最多字符数（按解码后的字符数算）。
    static let stringPreviewLimit = 200
    /// 搜索结果上限（超过就截断并提示）。
    static let searchMatchLimit = 2_000
    /// 嵌套层级上限（防病态输入把递归栈打爆；与 RFC 8259 实现建议一致取 512）。
    static let maxDepth = 512
    /// 默认展开规则：根对象 / 数组的直接子项不超过这么多时，才把第一层容器也默认展开。
    static let defaultExpandRootChildLimit = 20
}

// MARK: - 树值模型（保键序 + 数字原文）

enum JSONTreeValueKind: String, Equatable, Sendable {
    case object, array, string, number, bool, null

    var isContainer: Bool { self == .object || self == .array }
}

/// 对象成员（键是解码后的原文，保留重复键与原始顺序）。
struct JSONTreeMember: Equatable {
    let key: String
    let value: JSONTreeValue
}

/// 解析出来的 JSON 值（不可变；`omittedChildren` = 因节点上限被省略的直接子节点数）。
struct JSONTreeValue {
    let kind: JSONTreeValueKind
    /// 标量文本：字符串 = 解码后的值；数字 = 原始字面量（大整数 / 1.0 / 1e5 不重写）；bool = "true"/"false"；null = "null"。容器为 nil。
    let scalar: String?
    let members: [JSONTreeMember]
    let items: [JSONTreeValue]
    let omittedChildren: Int

    init(
        kind: JSONTreeValueKind,
        scalar: String? = nil,
        members: [JSONTreeMember] = [],
        items: [JSONTreeValue] = [],
        omittedChildren: Int = 0
    ) {
        self.kind = kind
        self.scalar = scalar
        self.members = members
        self.items = items
        self.omittedChildren = omittedChildren
    }

    static func object(_ members: [JSONTreeMember], omittedChildren: Int = 0) -> JSONTreeValue {
        JSONTreeValue(kind: .object, members: members, omittedChildren: omittedChildren)
    }

    static func array(_ items: [JSONTreeValue], omittedChildren: Int = 0) -> JSONTreeValue {
        JSONTreeValue(kind: .array, items: items, omittedChildren: omittedChildren)
    }

    static func string(_ value: String) -> JSONTreeValue {
        JSONTreeValue(kind: .string, scalar: value)
    }

    static func number(_ raw: String) -> JSONTreeValue {
        JSONTreeValue(kind: .number, scalar: raw)
    }

    static func bool(_ value: Bool) -> JSONTreeValue {
        JSONTreeValue(kind: .bool, scalar: value ? "true" : "false")
    }

    static let null = JSONTreeValue(kind: .null, scalar: "null")

    var isContainer: Bool { kind.isContainer }

    /// 直接子节点数（不含被省略的）。
    var childCount: Int {
        switch kind {
        case .object: return members.count
        case .array: return items.count
        default: return 0
        }
    }

    /// 是否还有可展开的内容（有子节点，或子节点被节点上限省略）。
    var hasExpandableContent: Bool {
        isContainer && (childCount > 0 || omittedChildren > 0)
    }
}

extension JSONTreeValue: Equatable {
    static func == (lhs: JSONTreeValue, rhs: JSONTreeValue) -> Bool {
        lhs.kind == rhs.kind
            && lhs.scalar == rhs.scalar
            && lhs.members == rhs.members
            && lhs.items == rhs.items
            && lhs.omittedChildren == rhs.omittedChildren
    }
}

/// 一棵解析好的 JSON 树（有界）。
struct JSONTreeDocument: Equatable {
    let root: JSONTreeValue
    /// 树里的节点总数（含根；≤ `JSONTreeLimits.maxNodes`）。
    let nodeCount: Int
    /// 因节点上限被省略的节点总数（0 = 完整）。
    let omittedNodeCount: Int
    /// 是否走了宽松预处理（去注释 / 去尾随逗号）才解析成功。
    let isLenient: Bool

    var isTruncated: Bool { omittedNodeCount > 0 }
}

// MARK: - 解析错误 / 结果

struct JSONTreeParseError: Equatable {
    /// 中文错误说明（沿用 `JSONTools.validateJSON` 的文案风格；界面层按语言决定怎么展示）。
    let message: String
    /// 1-based 行号。
    let line: Int
    /// 1-based 列号（按 UTF-16 码元算）。
    let column: Int
}

enum JSONTreeParseOutcome: Equatable {
    case success(JSONTreeDocument)
    case failure(JSONTreeParseError)
}

// MARK: - 解析器（严格 RFC 8259；失败时宽松预处理回退）

/// 自写 JSON 解析器：
/// - **严格按 RFC 8259**（不依赖 `JSONSerialization`，避免它重排键序 / 改写数字）；
/// - 键序、重复键、数字原文（`1.0` / `1e5` / 超长整数）、字符串转义（`\uXXXX` 与代理对）逐字保留 / 正确解码；
/// - 允许 UTF-8 BOM（RFC 8259 §8.1 建议忽略）与前后空白；
/// - 嵌套上限 512 层（超出报错，不爆栈）；
/// - 严格解析失败时尝试 **宽松预处理**（去 `//` 与 `/* */` 注释、去对象 / 数组尾随逗号；
///   换行保留，行列号不变；单引号字符串 / 无引号键不支持）再严格解析一次，成功则 `isLenient == true`。
enum JSONTreeParser {

    static func parse(_ text: String) -> JSONTreeParseOutcome {
        switch parseStrict(text, maxNodes: JSONTreeLimits.maxNodes, isLenient: false) {
        case .success(let document):
            return .success(document)
        case .failure(let strictError):
            // 严格解析失败 → 宽松预处理（去注释 / 尾随逗号）再试一次；仍失败就报宽松解析的位置
            //（换行保留，行列号仍对得上原文；没有可做的改动就返回原始严格错误）。
            guard let relaxed = JSONTreeLenientPreprocessor.preprocess(text) else {
                return .failure(strictError)
            }
            switch parseStrict(relaxed, maxNodes: JSONTreeLimits.maxNodes, isLenient: true) {
            case .success(let document):
                return .success(document)
            case .failure(let relaxedError):
                return .failure(relaxedError)
            }
        }
    }

    /// 只跑严格解析（宽松预处理之后的第二次解析也走这里）。
    static func parseStrict(_ text: String, maxNodes: Int = JSONTreeLimits.maxNodes, isLenient: Bool = false) -> JSONTreeParseOutcome {
        var scanner = JSONTreeScanner(text: text, maxNodes: maxNodes, isLenient: isLenient)
        do {
            let document = try scanner.parseDocument()
            return .success(document)
        } catch let failure as JSONTreeScanFailure {
            return .failure(JSONTreeParseError(message: failure.message, line: failure.line, column: failure.column))
        } catch {
            return .failure(JSONTreeParseError(message: "无效的 JSON", line: 1, column: 1))
        }
    }
}

/// 宽松预处理（只在严格解析失败后调用）：把 `//` / `/* */` 注释和 obj / array 里的尾随逗号换成空格。
/// 字符串字面量里的内容原样保留；换行不动，所以第二次解析报错的行列号仍对得上原文。
enum JSONTreeLenientPreprocessor {

    /// 返回预处理后的文本；没有需要处理的改动时返回 nil。
    static func preprocess(_ text: String) -> String? {
        let bytes = Array(text.utf8)
        var out = bytes
        var changed = false
        var i = 0
        var inString = false
        let count = bytes.count

        while i < count {
            let b = bytes[i]
            if inString {
                if b == 0x5C { // 反斜杠：跳过下一个字节（\" 不结束字符串）
                    i += 2
                    continue
                }
                if b == 0x22 { inString = false }
                i += 1
                continue
            }
            if b == 0x22 {
                inString = true
                i += 1
                continue
            }
            // 注释
            if b == 0x2F, i + 1 < count {
                let next = bytes[i + 1]
                if next == 0x2F { // //
                    changed = true
                    var j = i
                    while j < count, bytes[j] != 0x0A {
                        if bytes[j] != 0x0A { out[j] = 0x20 }
                        j += 1
                    }
                    i = j
                    continue
                }
                if next == 0x2A { // /*
                    changed = true
                    out[i] = 0x20
                    out[i + 1] = 0x20
                    var j = i + 2
                    while j < count {
                        if bytes[j] == 0x2A, j + 1 < count, bytes[j + 1] == 0x2F {
                            out[j] = 0x20
                            out[j + 1] = 0x20
                            j += 2
                            break
                        }
                        if bytes[j] != 0x0A { out[j] = 0x20 }
                        j += 1
                    }
                    i = j
                    continue
                }
            }
            // 尾随逗号：逗号后面（跳过空白与注释）紧跟 } 或 ] 就换成空格
            if b == 0x2C {
                var j = i + 1
                while j < count {
                    let c = bytes[j]
                    if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D {
                        j += 1
                        continue
                    }
                    if c == 0x2F, j + 1 < count, bytes[j + 1] == 0x2F {
                        j += 2
                        while j < count, bytes[j] != 0x0A { j += 1 }
                        continue
                    }
                    if c == 0x2F, j + 1 < count, bytes[j + 1] == 0x2A {
                        j += 2
                        while j + 1 < count, !(bytes[j] == 0x2A && bytes[j + 1] == 0x2F) { j += 1 }
                        j = min(j + 2, count)
                        continue
                    }
                    break
                }
                if j < count, bytes[j] == 0x7D || bytes[j] == 0x5D {
                    out[i] = 0x20
                    changed = true
                    i += 1
                    continue
                }
            }
            i += 1
        }
        guard changed else { return nil }
        return String(decoding: out, as: UTF8.self)
    }
}

/// 扫描失败（带 1-based 行列）。
struct JSONTreeScanFailure: Error {
    let message: String
    let line: Int
    let column: Int
}

/// 字节级扫描器：严格 RFC 8259 语法 + 节点预算（超预算只做语法检查、计数省略节点）。
private struct JSONTreeScanner {
    let bytes: [UInt8]
    var index = 0
    let maxNodes: Int
    let isLenient: Bool
    var nodeCount = 0
    var omittedNodes = 0

    init(text: String, maxNodes: Int, isLenient: Bool) {
        self.bytes = Array(text.utf8)
        self.maxNodes = maxNodes
        self.isLenient = isLenient
    }

    mutating func parseDocument() throws -> JSONTreeDocument {
        // UTF-8 BOM（EF BB BF）忽略
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            index = 3
        }
        skipWhitespace()
        guard index < bytes.count else {
            throw failure("内容为空", at: index)
        }
        guard let root = try parseValue(depth: 0) else {
            throw failure("内容为空", at: index)
        }
        skipWhitespace()
        if index < bytes.count {
            throw failure("文档末尾有多余内容", at: index)
        }
        return JSONTreeDocument(
            root: root,
            nodeCount: nodeCount,
            omittedNodeCount: omittedNodes,
            isLenient: isLenient
        )
    }

    // MARK: 值

    private mutating func parseValue(depth: Int) throws -> JSONTreeValue? {
        skipWhitespace()
        guard index < bytes.count else {
            throw failure("内容不完整，这里缺少 JSON 值", at: index)
        }
        // 节点预算用完：只做语法检查、不建节点（计入 omittedNodes）
        if nodeCount >= maxNodes {
            try skipValue(depth: depth)
            return nil
        }
        nodeCount += 1
        let b = bytes[index]
        switch b {
        case 0x7B: // {
            return try parseObject(depth: depth)
        case 0x5B: // [
            return try parseArray(depth: depth)
        case 0x22: // "
            return .string(try parseString())
        case 0x74: // t
            try expectLiteral("true")
            return .bool(true)
        case 0x66: // f
            try expectLiteral("false")
            return .bool(false)
        case 0x6E: // n
            try expectLiteral("null")
            return .null
        case 0x2D, 0x30...0x39: // - 0-9
            return .number(try parseNumber())
        default:
            throw failure("意外的字符「\(printable(b))」，这里应该是一个 JSON 值", at: index)
        }
    }

    private mutating func parseObject(depth: Int) throws -> JSONTreeValue {
        let start = index
        guard depth < JSONTreeLimits.maxDepth else {
            throw failure("嵌套层级过深（超过 \(JSONTreeLimits.maxDepth) 层）", at: start)
        }
        index += 1 // 吃 {
        skipWhitespace()
        var members: [JSONTreeMember] = []
        var omittedChildren = 0
        if index < bytes.count, bytes[index] == 0x7D {
            index += 1
            return .object([])
        }
        while true {
            skipWhitespace()
            guard index < bytes.count else {
                throw failure("对象没有闭合，缺少「}」", at: index)
            }
            if bytes[index] == 0x7D {
                // 只有刚吃过逗号才会走到这里
                throw failure("结尾多了一个逗号", at: index)
            }
            guard bytes[index] == 0x22 else {
                if bytes[index] == 0x5D {
                    throw failure("对象里出现了「]」，这里应该是键或「}」", at: index)
                }
                throw failure("对象的键必须是双引号字符串", at: index)
            }
            let key = try parseString()
            skipWhitespace()
            guard index < bytes.count, bytes[index] == 0x3A else {
                throw failure("键后面缺少冒号「:」", at: index)
            }
            index += 1 // 吃 :
            let value = try parseValue(depth: depth + 1)
            if let value {
                members.append(JSONTreeMember(key: key, value: value))
            } else {
                omittedChildren += 1
            }
            skipWhitespace()
            guard index < bytes.count else {
                throw failure("对象没有闭合，缺少「}」", at: index)
            }
            switch bytes[index] {
            case 0x2C: // ,
                index += 1
                continue
            case 0x7D: // }
                index += 1
                return .object(members, omittedChildren: omittedChildren)
            default:
                throw failure("对象成员之间缺少逗号（或对象缺少结束的「}」）", at: index)
            }
        }
    }

    private mutating func parseArray(depth: Int) throws -> JSONTreeValue {
        let start = index
        guard depth < JSONTreeLimits.maxDepth else {
            throw failure("嵌套层级过深（超过 \(JSONTreeLimits.maxDepth) 层）", at: start)
        }
        index += 1 // 吃 [
        skipWhitespace()
        var items: [JSONTreeValue] = []
        var omittedChildren = 0
        if index < bytes.count, bytes[index] == 0x5D {
            index += 1
            return .array([])
        }
        while true {
            skipWhitespace()
            guard index < bytes.count else {
                throw failure("数组没有闭合，缺少「]」", at: index)
            }
            if bytes[index] == 0x5D {
                throw failure("结尾多了一个逗号", at: index)
            }
            let value = try parseValue(depth: depth + 1)
            if let value {
                items.append(value)
            } else {
                omittedChildren += 1
            }
            skipWhitespace()
            guard index < bytes.count else {
                throw failure("数组没有闭合，缺少「]」", at: index)
            }
            switch bytes[index] {
            case 0x2C: // ,
                index += 1
                continue
            case 0x5D: // ]
                index += 1
                return .array(items, omittedChildren: omittedChildren)
            default:
                throw failure("数组元素之间缺少逗号（或数组缺少结束的「]」）", at: index)
            }
        }
    }

    // MARK: 字符串

    private mutating func parseString() throws -> String {
        let quoteStart = index
        index += 1 // 吃开头 "
        var out: [UInt8] = []
        while index < bytes.count {
            let b = bytes[index]
            if b == 0x22 { // 收尾
                index += 1
                return String(decoding: out, as: UTF8.self)
            }
            if b == 0x5C { // 反斜杠转义
                index += 1
                guard index < bytes.count else {
                    throw failure("字符串没有闭合（缺少结束的双引号）", at: quoteStart)
                }
                let esc = bytes[index]
                switch esc {
                case 0x22: out.append(0x22); index += 1
                case 0x5C: out.append(0x5C); index += 1
                case 0x2F: out.append(0x2F); index += 1
                case 0x62: out.append(0x08); index += 1
                case 0x66: out.append(0x0C); index += 1
                case 0x6E: out.append(0x0A); index += 1
                case 0x72: out.append(0x0D); index += 1
                case 0x74: out.append(0x09); index += 1
                case 0x75: // \uXXXX
                    index += 1
                    let unit = try parseHex4()
                    if (0xD800...0xDBFF).contains(unit) {
                        // 高代理：后面必须紧跟 \u 低代理，否则视为非法转义
                        guard index + 1 < bytes.count, bytes[index] == 0x5C, bytes[index + 1] == 0x75 else {
                            throw failure("字符串里的 \\u 转义是未配对的高代理项", at: index)
                        }
                        index += 2
                        let low = try parseHex4()
                        guard (0xDC00...0xDFFF).contains(low) else {
                            throw failure("字符串里的 \\u 转义是未配对的高代理项", at: index)
                        }
                        let scalarValue = 0x10000 + ((UInt32(unit) - 0xD800) << 10) + (UInt32(low) - 0xDC00)
                        if let scalar = UnicodeScalar(scalarValue) {
                            out.append(contentsOf: Array(String(scalar).utf8))
                        }
                    } else if (0xDC00...0xDFFF).contains(unit) {
                        throw failure("字符串里的 \\u 转义是未配对的低代理项", at: index)
                    } else if let scalar = UnicodeScalar(unit) {
                        out.append(contentsOf: Array(String(scalar).utf8))
                    }
                default:
                    let printableEsc = esc >= 0x20 && esc <= 0x7E ? String(UnicodeScalar(esc)) : "x"
                    throw failure("字符串里有无效的转义序列「\\\(printableEsc)」", at: index)
                }
                continue
            }
            if b < 0x20 {
                throw failure("字符串里不能直接出现换行或控制字符（要写成 \\n 这类转义）", at: index)
            }
            out.append(b)
            index += 1
        }
        throw failure("字符串没有闭合（缺少结束的双引号）", at: quoteStart)
    }

    private mutating func parseHex4() throws -> UInt16 {
        let hexStart = index
        guard index + 4 <= bytes.count else {
            throw failure("字符串里的 \\u 转义后面要跟 4 位十六进制数", at: hexStart)
        }
        var value: UInt16 = 0
        for k in 0..<4 {
            let c = bytes[index + k]
            let digit: UInt16
            switch c {
            case 0x30...0x39: digit = UInt16(c - 0x30)
            case 0x41...0x46: digit = UInt16(c - 0x41 + 10)
            case 0x61...0x66: digit = UInt16(c - 0x61 + 10)
            default:
                throw failure("字符串里的 \\u 转义后面要跟 4 位十六进制数", at: hexStart)
            }
            value = value << 4 | digit
        }
        index += 4
        return value
    }

    // MARK: 数字 / 字面量

    private mutating func parseNumber() throws -> String {
        let start = index
        if index < bytes.count, bytes[index] == 0x2D { index += 1 } // -
        guard index < bytes.count else {
            throw failure("无效的数字", at: start)
        }
        if bytes[index] == 0x30 { // 0：后面不能再跟数字
            index += 1
        } else if (0x31...0x39).contains(bytes[index]) {
            index += 1
            while index < bytes.count, (0x30...0x39).contains(bytes[index]) { index += 1 }
        } else {
            throw failure("无效的数字", at: start)
        }
        if index < bytes.count, bytes[index] == 0x2E { // .
            index += 1
            guard index < bytes.count, (0x30...0x39).contains(bytes[index]) else {
                throw failure("无效的数字（小数点后面缺少数字）", at: start)
            }
            while index < bytes.count, (0x30...0x39).contains(bytes[index]) { index += 1 }
        }
        if index < bytes.count, bytes[index] == 0x65 || bytes[index] == 0x45 { // e / E
            index += 1
            if index < bytes.count, bytes[index] == 0x2B || bytes[index] == 0x2D { index += 1 }
            guard index < bytes.count, (0x30...0x39).contains(bytes[index]) else {
                throw failure("无效的数字（指数部分缺少数字）", at: start)
            }
            while index < bytes.count, (0x30...0x39).contains(bytes[index]) { index += 1 }
        }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    private mutating func expectLiteral(_ literal: String) throws {
        let literalBytes = Array(literal.utf8)
        guard index + literalBytes.count <= bytes.count,
              Array(bytes[index..<(index + literalBytes.count)]) == literalBytes else {
            throw failure("无效的字面量（应为 true / false / null）", at: index)
        }
        index += literalBytes.count
    }

    // MARK: 超预算时只做语法检查

    private mutating func skipValue(depth: Int) throws {
        skipWhitespace()
        guard index < bytes.count else {
            throw failure("内容不完整，这里缺少 JSON 值", at: index)
        }
        omittedNodes += 1
        let b = bytes[index]
        switch b {
        case 0x7B: try skipObject(depth: depth)
        case 0x5B: try skipArray(depth: depth)
        case 0x22: _ = try parseString()
        case 0x74: try expectLiteral("true")
        case 0x66: try expectLiteral("false")
        case 0x6E: try expectLiteral("null")
        case 0x2D, 0x30...0x39: _ = try parseNumber()
        default:
            throw failure("意外的字符「\(printable(b))」，这里应该是一个 JSON 值", at: index)
        }
    }

    private mutating func skipObject(depth: Int) throws {
        let start = index
        guard depth < JSONTreeLimits.maxDepth else {
            throw failure("嵌套层级过深（超过 \(JSONTreeLimits.maxDepth) 层）", at: start)
        }
        index += 1
        skipWhitespace()
        if index < bytes.count, bytes[index] == 0x7D {
            index += 1
            return
        }
        while true {
            skipWhitespace()
            guard index < bytes.count else {
                throw failure("对象没有闭合，缺少「}」", at: index)
            }
            if bytes[index] == 0x7D {
                throw failure("结尾多了一个逗号", at: index)
            }
            guard bytes[index] == 0x22 else {
                throw failure("对象的键必须是双引号字符串", at: index)
            }
            _ = try parseString()
            skipWhitespace()
            guard index < bytes.count, bytes[index] == 0x3A else {
                throw failure("键后面缺少冒号「:」", at: index)
            }
            index += 1
            try skipValue(depth: depth + 1)
            skipWhitespace()
            guard index < bytes.count else {
                throw failure("对象没有闭合，缺少「}」", at: index)
            }
            switch bytes[index] {
            case 0x2C:
                index += 1
                continue
            case 0x7D:
                index += 1
                return
            default:
                throw failure("对象成员之间缺少逗号（或对象缺少结束的「}」）", at: index)
            }
        }
    }

    private mutating func skipArray(depth: Int) throws {
        let start = index
        guard depth < JSONTreeLimits.maxDepth else {
            throw failure("嵌套层级过深（超过 \(JSONTreeLimits.maxDepth) 层）", at: start)
        }
        index += 1
        skipWhitespace()
        if index < bytes.count, bytes[index] == 0x5D {
            index += 1
            return
        }
        while true {
            skipWhitespace()
            guard index < bytes.count else {
                throw failure("数组没有闭合，缺少「]」", at: index)
            }
            if bytes[index] == 0x5D {
                throw failure("结尾多了一个逗号", at: index)
            }
            try skipValue(depth: depth + 1)
            skipWhitespace()
            guard index < bytes.count else {
                throw failure("数组没有闭合，缺少「]」", at: index)
            }
            switch bytes[index] {
            case 0x2C:
                index += 1
                continue
            case 0x5D:
                index += 1
                return
            default:
                throw failure("数组元素之间缺少逗号（或数组缺少结束的「]」）", at: index)
            }
        }
    }

    // MARK: 空白 / 错误

    /// RFC 8259 只认这 4 个空白字符。
    private mutating func skipWhitespace() {
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0A, 0x0D: index += 1
            default: return
            }
        }
    }

    private func printable(_ b: UInt8) -> String {
        if b >= 0x20 && b <= 0x7E {
            return String(UnicodeScalar(b))
        }
        return String(format: "\\x%02X", b)
    }

    private func failure(_ message: String, at offset: Int) -> JSONTreeScanFailure {
        let clamped = min(max(offset, 0), bytes.count)
        var line = 1
        var lineStart = 0
        var i = 0
        while i < clamped {
            if bytes[i] == 0x0A {
                line += 1
                lineStart = i + 1
            }
            i += 1
        }
        let prefix = String(decoding: bytes[lineStart..<clamped], as: UTF8.self)
        return JSONTreeScanFailure(message: message, line: line, column: prefix.utf16.count + 1)
    }
}

// MARK: - 路径 / 行文本格式化（纯函数，双语）

enum JSONTreeFormat {

    static let rootPath = "$"

    // MARK: 摘要 / 预览

    static func objectSummary(count: Int) -> String {
        guard count > 0 else { return "{}" }
        return "{…} " + L10n.t("\(count) 个键", "\(count) keys")
    }

    static func arraySummary(count: Int) -> String {
        guard count > 0 else { return "[]" }
        return "[…] " + L10n.t("\(count) 项", "\(count) items")
    }

    static func loadMoreText(remaining: Int) -> String {
        L10n.t("…还有 \(remaining) 项（点击展开全部）", "…\(remaining) more items (click to show all)")
    }

    static func truncatedText(remaining: Int) -> String {
        L10n.t(
            "…还有 \(remaining) 项未显示（已到节点上限 \(JSONTreeLimits.maxNodes)）",
            "…\(remaining) more hidden (node limit \(JSONTreeLimits.maxNodes) reached)"
        )
    }

    /// 叶子行预览：字符串带引号 + 转义 + 超过 200 字符截断；数字 / 布尔 / null 原样。
    static func scalarPreview(kind: JSONTreeValueKind, scalar: String, limit: Int = JSONTreeLimits.stringPreviewLimit) -> String {
        switch kind {
        case .string:
            return stringPreview(scalar, limit: limit)
        case .number, .bool, .null:
            return scalar
        case .object, .array:
            return ""
        }
    }

    /// 字符串预览：解码后的值 → 转义 → 加引号；超过 `limit` 个字符在引号内加 `…`。
    static func stringPreview(_ value: String, limit: Int = JSONTreeLimits.stringPreviewLimit) -> String {
        let truncated = value.count > limit
        let prefix = truncated ? String(value.prefix(limit)) : value
        var out = "\""
        out += escapedForPreview(prefix)
        if truncated { out += "…" }
        out += "\""
        return out
    }

    private static func escapedForPreview(_ value: String) -> String {
        var out = ""
        for scalar in value.unicodeScalars {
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
        return out
    }

    // MARK: 路径（`$.data.items[0].name`）

    /// 对象成员路径：标识符键用 `.key`，其它键用 `["..."]`（JSON 字符串转义）。
    static func objectPath(parent: String, key: String) -> String {
        if isIdentifierKey(key) {
            return parent == rootPath ? "$." + key : parent + "." + key
        }
        return parent + "[" + jsonStringLiteral(key) + "]"
    }

    /// 数组元素路径：`parent[0]`。
    static func arrayPath(parent: String, index: Int) -> String {
        parent + "[\(index)]"
    }

    /// 适合 `.key` 写法的键：ASCII 字母 / 下划线开头，后面是 ASCII 字母、数字、下划线。
    static func isIdentifierKey(_ key: String) -> Bool {
        guard !key.isEmpty else { return false }
        let scalars = Array(key.unicodeScalars)
        guard let first = scalars.first else { return false }
        let firstOK = (first.value >= 0x41 && first.value <= 0x5A)
            || (first.value >= 0x61 && first.value <= 0x7A)
            || first == "_"
        guard firstOK else { return false }
        for scalar in scalars.dropFirst() {
            let ok = (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || (scalar.value >= 0x30 && scalar.value <= 0x39)
                || scalar == "_"
            if !ok { return false }
        }
        return true
    }

    // MARK: 复制值

    /// 复制值：字符串 = 解码后的原样文本；数字 / 布尔 / null = 原文；对象 / 数组 = 紧凑 JSON。
    static func copyValue(_ value: JSONTreeValue) -> String {
        switch value.kind {
        case .string:
            return value.scalar ?? ""
        case .number, .bool, .null:
            return value.scalar ?? ""
        case .object, .array:
            return compactJSON(value)
        }
    }

    /// 紧凑 JSON（保键序、数字原文、重复键；字符串重新转义）。
    static func compactJSON(_ value: JSONTreeValue) -> String {
        switch value.kind {
        case .object:
            let body = value.members
                .map { jsonStringLiteral($0.key) + ":" + compactJSON($0.value) }
                .joined(separator: ",")
            return "{" + body + "}"
        case .array:
            return "[" + value.items.map { compactJSON($0) }.joined(separator: ",") + "]"
        case .string:
            return jsonStringLiteral(value.scalar ?? "")
        case .number, .bool, .null:
            return value.scalar ?? "null"
        }
    }

    /// RFC 8259 字符串字面量（含引号）。
    static func jsonStringLiteral(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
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
}

// MARK: - 树行（扁平化后的可见行）

struct JSONTreeRow: Identifiable, Equatable {
    enum Role: Equatable {
        /// 正常节点行（容器或叶子）。
        case node
        /// 展开的大数组后面的「…还有 N 项」行（点击展开全部）。
        case loadMore(remaining: Int)
        /// 节点上限截断行。
        case truncated(remaining: Int)
    }

    /// 稳定 id：按子节点下标的路径（根 `$`，子节点 `$/0`、`$/0/2`…；重复键也唯一）。
    /// 伪行在后缀 `#more` / `#omitted`。
    let id: String
    /// 可复制的 key 路径（`$.data.items[0].name` / `$["a.b"]`）。
    let path: String
    /// 行首标签：对象键（解码后原文）/ 数组下标 `[0]` / 根 `$`。
    let keyLabel: String
    let depth: Int
    let role: Role
    let kind: JSONTreeValueKind?
    /// 容器摘要（`{…} 3 keys`）/ 叶子预览（`"value"`）/ 伪行文字。
    let valueText: String?
    let childCount: Int
    let isExpandable: Bool
    let isExpanded: Bool
    let isSearchMatch: Bool
    /// 数组下标标签（`[0]`）用标点色，对象键用 key 色。
    let isArrayIndex: Bool
}

// MARK: - 搜索结果

struct JSONTreeSearchResult: Equatable {
    let query: String
    /// 命中节点 id。
    let matchedIDs: Set<String>
    /// 命中节点 + 它们的祖先（搜索模式下只显示这些行）。
    let visibleIDs: Set<String>
    let matchCount: Int
    let isTruncated: Bool
}

// MARK: - 视图模型（展开状态 / 搜索 / 扁平可见行；纯逻辑可单测）

final class JSONTreeViewModel: ObservableObject {

    let document: JSONTreeDocument

    /// 用户手动展开的容器节点 id。
    @Published private(set) var expandedIDs: Set<String>
    /// 用户点了「显示全部」的数组节点 id（不再按 50 项分页）。
    @Published private(set) var fullyRevealedArrayIDs: Set<String> = []
    /// 当前扁平化后的可见行（View 直接 ForEach）。
    @Published private(set) var rows: [JSONTreeRow] = []
    /// 当前可见行里处于展开状态的容器数（页脚统计）。
    @Published private(set) var expandedNodeCount: Int = 0
    /// 当前搜索词（去掉首尾空白；空 = 不过滤）。
    @Published private(set) var searchQuery: String = ""
    /// 搜索结果（nil = 未搜索）。
    @Published private(set) var searchResult: JSONTreeSearchResult?
    /// 键盘导航当前选中的行 id（nil = 未选中）。行被折叠 / 过滤掉时自动回退到最近的可见祖先。
    @Published private(set) var selectedRowID: String?

    init(document: JSONTreeDocument, defaultExpanded: Bool = true) {
        self.document = document
        self.expandedIDs = defaultExpanded ? Self.defaultExpandedIDs(for: document) : []
        recomputeRows()
    }

    // MARK: 默认展开规则

    /// 根展开；如果根的直接子项 ≤ 20 个，把第一层的容器子项也展开（典型 REST 响应一眼能看两层字段）。
    /// 根子项很多（比如大数组 / 很多顶层键）或第一层容器的父级太大时不自动展开，避免一次铺出大量行。
    static func defaultExpandedIDs(for document: JSONTreeDocument) -> Set<String> {
        let root = document.root
        guard root.hasExpandableContent else { return [] }
        var expanded: Set<String> = ["$"]
        let childValues: [JSONTreeValue]
        switch root.kind {
        case .object: childValues = root.members.map(\.value)
        case .array: childValues = root.items
        default: return expanded
        }
        if childValues.count <= JSONTreeLimits.defaultExpandRootChildLimit {
            for (index, child) in childValues.enumerated() where child.hasExpandableContent {
                expanded.insert("$/\(index)")
            }
        }
        return expanded
    }

    // MARK: 交互

    /// 点击行 / 三角：展开或折叠（只能操作容器行）。
    func toggle(_ id: String) {
        guard let row = rows.first(where: { $0.id == id }), row.role == .node, row.isExpandable else { return }
        if expandedIDs.contains(id) {
            expandedIDs.remove(id)
        } else {
            expandedIDs.insert(id)
        }
        recomputeRows()
    }

    /// 全部展开（受节点上限约束——树本身已按 `maxNodes` 截断；数组分页也全部展开）。
    func expandAll() {
        var expanded: Set<String> = []
        var arrays: Set<String> = []
        func walk(_ value: JSONTreeValue, id: String) {
            guard value.hasExpandableContent else { return }
            expanded.insert(id)
            switch value.kind {
            case .object:
                for (index, member) in value.members.enumerated() {
                    walk(member.value, id: id + "/\(index)")
                }
            case .array:
                arrays.insert(id)
                for (index, item) in value.items.enumerated() {
                    walk(item, id: id + "/\(index)")
                }
            default:
                break
            }
        }
        walk(document.root, id: "$")
        expandedIDs = expanded
        fullyRevealedArrayIDs = arrays
        recomputeRows()
    }

    /// 全部折叠（只剩根行）。
    func collapseAll() {
        expandedIDs = []
        fullyRevealedArrayIDs = []
        recomputeRows()
    }

    /// 点「…还有 N 项」行：把这个数组的剩余项全部显示出来。
    func revealAll(moreRowID: String) {
        let suffix = "#more"
        guard moreRowID.hasSuffix(suffix) else { return }
        let parentID = String(moreRowID.dropLast(suffix.count))
        fullyRevealedArrayIDs.insert(parentID)
        recomputeRows()
    }

    /// 设置搜索词（大小写不敏感地匹配键名与标量值；只显示命中节点及其祖先路径）。
    func setSearchQuery(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchQuery = trimmed
        if trimmed.isEmpty {
            searchResult = nil
        } else {
            searchResult = Self.search(document: document, query: trimmed, limit: JSONTreeLimits.searchMatchLimit)
        }
        recomputeRows()
    }

    /// 语言切换后重算行文字（摘要 / 预览文案走 L10n）。
    func refreshLocalizedRows() {
        recomputeRows()
    }

    // MARK: 键盘导航（选中行 / 上下移动 / 左右折叠展开；纯逻辑可单测）

    /// 当前选中行在 `rows` 里的下标（未选中或已不可见 → nil）。
    var selectedRowIndex: Int? {
        guard let selectedRowID else { return nil }
        return rows.firstIndex { $0.id == selectedRowID }
    }

    /// 当前选中的行（nil = 未选中）。
    var selectedRow: JSONTreeRow? {
        guard let index = selectedRowIndex else { return nil }
        return rows[index]
    }

    /// 选中指定行（不在当前可见行里 → 忽略，返回 false）。
    @discardableResult
    func selectRow(id: String) -> Bool {
        guard rows.contains(where: { $0.id == id }) else { return false }
        selectedRowID = id
        return true
    }

    /// 上下移动选中行（`delta` > 0 向下 / < 0 向上）；还没选中时 ↓ 从第一行开始、↑ 从最后一行开始。
    /// 返回选中行是否真的变了。
    @discardableResult
    func moveSelection(by delta: Int) -> Bool {
        guard !rows.isEmpty, delta != 0 else { return false }
        let target: Int
        if let current = selectedRowIndex {
            target = min(max(current + delta, 0), rows.count - 1)
        } else {
            target = delta > 0 ? 0 : rows.count - 1
        }
        let newID = rows[target].id
        let changed = newID != selectedRowID
        selectedRowID = newID
        return changed
    }

    /// 跳到第一行（没有行 → false）。
    @discardableResult
    func selectFirstRow() -> Bool {
        guard let first = rows.first else { return false }
        let changed = selectedRowID != first.id
        selectedRowID = first.id
        return changed
    }

    /// 跳到最后一行（没有行 → false）。
    @discardableResult
    func selectLastRow() -> Bool {
        guard let last = rows.last else { return false }
        let changed = selectedRowID != last.id
        selectedRowID = last.id
        return changed
    }

    /// 回车 / 空格：切换选中行——可展开容器展开 / 折叠；「…还有 N 项」展开全部；叶子 / 截断行无动作。
    @discardableResult
    func toggleSelectedRow() -> Bool {
        guard let row = selectedRow else { return false }
        switch row.role {
        case .node:
            guard row.isExpandable else { return false }
            toggle(row.id)
            return true
        case .loadMore:
            revealAll(moreRowID: row.id)
            return true
        case .truncated:
            return false
        }
    }

    /// ←：展开着的容器 → 折叠；否则 → 选中父行（父行也看不到时停在原地）；根 → 无动作。
    @discardableResult
    func collapseOrGoToParent() -> Bool {
        guard let row = selectedRow else { return false }
        if row.role == .node, row.isExpandable, row.isExpanded {
            toggle(row.id)
            return true
        }
        guard let parent = Self.parentID(of: row.id) else { return false }
        return selectRow(id: parent)
    }

    /// →：折叠着的容器 → 展开；已展开的容器 → 选中第一个子行；「…还有 N 项」→ 展开全部；叶子 → 无动作。
    @discardableResult
    func expandOrGoToFirstChild() -> Bool {
        guard let row = selectedRow else { return false }
        switch row.role {
        case .node:
            guard row.isExpandable else { return false }
            if row.isExpanded {
                guard let index = selectedRowIndex, index + 1 < rows.count,
                      rows[index + 1].depth > row.depth else { return false }
                let childID = rows[index + 1].id
                guard childID != selectedRowID else { return false }
                selectedRowID = childID
                return true
            }
            toggle(row.id)
            return true
        case .loadMore:
            revealAll(moreRowID: row.id)
            return true
        case .truncated:
            return false
        }
    }

    /// ⌘C：复制选中节点的值（未选中 / 伪行 → nil）。
    func copySelectedValue() -> String? {
        guard let row = selectedRow, row.role == .node else { return nil }
        return copyValue(forID: row.id)
    }

    /// 行的父行 id：节点行按路径去掉最后一段（`$/0/2` → `$/0`、`$/0` → `$`、根 `$` → nil）；
    /// 伪行（`…#more` / `…#omitted`）的父行就是它所属的容器。
    static func parentID(of id: String) -> String? {
        for suffix in ["#more", "#omitted"] where id.hasSuffix(suffix) {
            return String(id.dropLast(suffix.count))
        }
        guard let slash = id.lastIndex(of: "/"), slash != id.startIndex else { return nil }
        return String(id[..<slash])
    }

    // MARK: 取值 / 复制

    /// 按节点 id 取源值（用于复制值）。
    func value(forID id: String) -> JSONTreeValue? {
        let parts = id.split(separator: "/", omittingEmptySubsequences: false)
        guard let first = parts.first, first == "$" else { return nil }
        var current = document.root
        for part in parts.dropFirst() {
            guard let index = Int(part) else { return nil }
            switch current.kind {
            case .object:
                guard index >= 0, index < current.members.count else { return nil }
                current = current.members[index].value
            case .array:
                guard index >= 0, index < current.items.count else { return nil }
                current = current.items[index]
            default:
                return nil
            }
        }
        return current
    }

    /// 复制值：字符串原样 / 数字布尔 null 原文 / 容器紧凑 JSON。
    func copyValue(forID id: String) -> String? {
        value(forID: id).map { JSONTreeFormat.copyValue($0) }
    }

    // MARK: 页脚状态文案

    var statusText: String {
        var text = L10n.t("\(document.nodeCount) 个节点 · 已展开 \(expandedNodeCount)", "\(document.nodeCount) nodes · \(expandedNodeCount) expanded")
        if document.isTruncated {
            text += L10n.t(
                " · 已到节点上限 \(JSONTreeLimits.maxNodes)，省略 \(document.omittedNodeCount) 个节点",
                " · node limit \(JSONTreeLimits.maxNodes) reached, \(document.omittedNodeCount) nodes omitted"
            )
        }
        if document.isLenient {
            text += L10n.t(" · 非标准 JSON（已按宽松模式解析）", " · non-standard JSON (parsed in lenient mode)")
        }
        return text
    }

    var searchStatusText: String? {
        guard let result = searchResult else { return nil }
        if result.isTruncated {
            return L10n.t(
                "匹配超过 \(JSONTreeLimits.searchMatchLimit) 个（只显示前 \(JSONTreeLimits.searchMatchLimit) 个）",
                "More than \(JSONTreeLimits.searchMatchLimit) matches (showing the first \(JSONTreeLimits.searchMatchLimit))"
            )
        }
        return L10n.t("匹配 \(result.matchCount) 个", "\(result.matchCount) matches")
    }

    // MARK: 搜索

    /// 深度优先遍历：键名（对象成员）或标量值包含 query（忽略大小写）即命中；
    /// 命中数到 `limit` 就停并把 `isTruncated` 置 true。
    static func search(document: JSONTreeDocument, query: String, limit: Int) -> JSONTreeSearchResult {
        let needle = query.lowercased()
        var matched: Set<String> = []
        var visible: Set<String> = []
        var matchCount = 0
        var truncated = false

        func nodeMatches(_ value: JSONTreeValue, key: String?) -> Bool {
            if let key, !key.isEmpty, key.lowercased().contains(needle) { return true }
            switch value.kind {
            case .object, .array:
                return false
            default:
                return (value.scalar ?? "").lowercased().contains(needle)
            }
        }

        func walk(_ value: JSONTreeValue, id: String, key: String?, ancestors: [String]) {
            if truncated { return }
            if nodeMatches(value, key: key) {
                if matchCount >= limit {
                    truncated = true
                    return
                }
                matchCount += 1
                matched.insert(id)
                visible.insert(id)
                for ancestor in ancestors { visible.insert(ancestor) }
                visible.insert("$")
            }
            guard value.isContainer else { return }
            var nextAncestors = ancestors
            nextAncestors.append(id)
            switch value.kind {
            case .object:
                for (index, member) in value.members.enumerated() {
                    walk(member.value, id: id + "/\(index)", key: member.key, ancestors: nextAncestors)
                    if truncated { return }
                }
            case .array:
                for (index, item) in value.items.enumerated() {
                    walk(item, id: id + "/\(index)", key: nil, ancestors: nextAncestors)
                    if truncated { return }
                }
            default:
                break
            }
        }
        walk(document.root, id: "$", key: nil, ancestors: [])
        return JSONTreeSearchResult(
            query: query,
            matchedIDs: matched,
            visibleIDs: visible,
            matchCount: matchCount,
            isTruncated: truncated
        )
    }

    // MARK: 可见行扁平化

    private func recomputeRows() {
        let computed = computeVisibleRows()
        rows = computed
        expandedNodeCount = computed.filter { $0.role == .node && $0.isExpandable && $0.isExpanded }.count
        normalizeSelection(against: computed)
    }

    /// 选中行被折叠 / 搜索过滤掉后，回退到最近的仍可见的祖先行；都不在就清空选中。
    private func normalizeSelection(against visible: [JSONTreeRow]) {
        guard let current = selectedRowID else { return }
        if visible.contains(where: { $0.id == current }) { return }
        var candidate = Self.parentID(of: current)
        while let id = candidate, !visible.contains(where: { $0.id == id }) {
            candidate = Self.parentID(of: id)
        }
        selectedRowID = candidate
    }

    private func computeVisibleRows() -> [JSONTreeRow] {
        var result: [JSONTreeRow] = []
        let filter = searchResult?.visibleIDs
        let matched = searchResult?.matchedIDs

        func makeNodeRow(
            _ value: JSONTreeValue,
            id: String,
            path: String,
            keyLabel: String,
            depth: Int,
            isArrayIndex: Bool,
            hasVisibleDescendant: Bool
        ) -> JSONTreeRow {
            let expandable = value.hasExpandableContent
            let expanded = expandable && (expandedIDs.contains(id) || (filter != nil && hasVisibleDescendant))
            let valueText: String
            switch value.kind {
            case .object: valueText = JSONTreeFormat.objectSummary(count: value.childCount)
            case .array: valueText = JSONTreeFormat.arraySummary(count: value.childCount)
            default: valueText = JSONTreeFormat.scalarPreview(kind: value.kind, scalar: value.scalar ?? "")
            }
            return JSONTreeRow(
                id: id,
                path: path,
                keyLabel: keyLabel,
                depth: depth,
                role: .node,
                kind: value.kind,
                valueText: valueText,
                childCount: value.childCount,
                isExpandable: expandable,
                isExpanded: expanded,
                isSearchMatch: matched?.contains(id) ?? false,
                isArrayIndex: isArrayIndex
            )
        }

        func childID(_ id: String, _ index: Int) -> String {
            id + "/\(index)"
        }

        func walk(_ value: JSONTreeValue, id: String, path: String, keyLabel: String, depth: Int, isArrayIndex: Bool) {
            if let filter, !filter.contains(id) { return }
            let children: [(key: String?, value: JSONTreeValue)]
            switch value.kind {
            case .object: children = value.members.map { ($0.key, $0.value) }
            case .array: children = value.items.map { (nil, $0) }
            default: children = []
            }
            let visibleChildIndices: [Int]
            let hasVisibleDescendant: Bool
            if let filter {
                visibleChildIndices = children.indices.filter { filter.contains(childID(id, $0)) }
                hasVisibleDescendant = !visibleChildIndices.isEmpty
            } else {
                visibleChildIndices = Array(children.indices)
                hasVisibleDescendant = false
            }
            let row = makeNodeRow(
                value,
                id: id,
                path: path,
                keyLabel: keyLabel,
                depth: depth,
                isArrayIndex: isArrayIndex,
                hasVisibleDescendant: hasVisibleDescendant
            )
            result.append(row)
            guard row.isExpandable, row.isExpanded else { return }

            switch value.kind {
            case .object:
                for index in visibleChildIndices {
                    let member = value.members[index]
                    walk(
                        member.value,
                        id: childID(id, index),
                        path: JSONTreeFormat.objectPath(parent: path, key: member.key),
                        keyLabel: member.key,
                        depth: depth + 1,
                        isArrayIndex: false
                    )
                }
            case .array:
                if filter == nil, !fullyRevealedArrayIDs.contains(id), visibleChildIndices.count > JSONTreeLimits.arrayPageSize {
                    let page = Array(visibleChildIndices.prefix(JSONTreeLimits.arrayPageSize))
                    let remaining = visibleChildIndices.count - page.count
                    for index in page {
                        walk(
                            value.items[index],
                            id: childID(id, index),
                            path: JSONTreeFormat.arrayPath(parent: path, index: index),
                            keyLabel: "[\(index)]",
                            depth: depth + 1,
                            isArrayIndex: true
                        )
                    }
                    result.append(JSONTreeRow(
                        id: id + "#more",
                        path: path,
                        keyLabel: "",
                        depth: depth + 1,
                        role: .loadMore(remaining: remaining),
                        kind: nil,
                        valueText: JSONTreeFormat.loadMoreText(remaining: remaining),
                        childCount: 0,
                        isExpandable: false,
                        isExpanded: false,
                        isSearchMatch: false,
                        isArrayIndex: false
                    ))
                } else {
                    for index in visibleChildIndices {
                        walk(
                            value.items[index],
                            id: childID(id, index),
                            path: JSONTreeFormat.arrayPath(parent: path, index: index),
                            keyLabel: "[\(index)]",
                            depth: depth + 1,
                            isArrayIndex: true
                        )
                    }
                }
            default:
                break
            }

            if filter == nil, value.omittedChildren > 0 {
                result.append(JSONTreeRow(
                    id: id + "#omitted",
                    path: path,
                    keyLabel: "",
                    depth: depth + 1,
                    role: .truncated(remaining: value.omittedChildren),
                    kind: nil,
                    valueText: JSONTreeFormat.truncatedText(remaining: value.omittedChildren),
                    childCount: 0,
                    isExpandable: false,
                    isExpanded: false,
                    isSearchMatch: false,
                    isArrayIndex: false
                ))
            }
        }

        walk(document.root, id: "$", path: "$", keyLabel: "$", depth: 0, isArrayIndex: false)
        return result
    }
}
