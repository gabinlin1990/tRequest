import Foundation

/// `{{变量}}` 插值。
///
/// 规则（M0 版，优先级从高到低）：
/// 1. 环境变量上下文（`context`）—— 环境变量优先级最高；
/// 2. 可插拔的额外解析器（`extraProvider`），例如 M2 的凭证解析（`{{cred:xxx}}`）；
/// 3. 都解析不出来时**原样保留** `{{xxx}}`，不删、不报错。
///
/// 变量名两端空白会被裁掉。没有闭口的 `{{` 原样保留。
public struct VariableResolver: Sendable {
    /// 额外占位符解析器：入参是 `{{` 与 `}}` 之间的原始 key（已裁空白）。
    public typealias PlaceholderProvider = @Sendable (String) -> String?

    public var context: [String: String]
    public var extraProvider: PlaceholderProvider?

    public init(context: [String: String] = [:], extraProvider: PlaceholderProvider? = nil) {
        self.context = context
        self.extraProvider = extraProvider
    }

    /// 用环境对象构造解析器（变量上下文来自环境的启用条目）。
    public init(environment: APIEnvironment?, extraProvider: PlaceholderProvider? = nil) {
        self.init(context: environment?.variableContext ?? [:], extraProvider: extraProvider)
    }

    /// 解析单个占位符 key，返回替换值；nil 表示不认识。
    public func value(for key: String) -> String? {
        let name = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = context[name] { return direct }
        // `{{cred:xxx}}` 默认不处理，交给 extraProvider（M2 的凭证仓库）；
        // 没有 provider 时原样保留。
        if name.hasPrefix("cred:") {
            return extraProvider?(name)
        }
        return extraProvider?(name)
    }

    /// 替换字符串里的全部 `{{name}}`。
    public func resolve(_ input: String) -> String {
        guard input.contains("{{") else { return input }

        var result = ""
        result.reserveCapacity(input.count)
        var cursor = input.startIndex

        while cursor < input.endIndex {
            guard let open = input[cursor...].range(of: "{{") else {
                result += input[cursor...]
                break
            }
            // 先把 `{{` 之前的部分照抄。
            result += input[cursor..<open.lowerBound]
            guard let close = input[open.upperBound...].range(of: "}}") else {
                // 没有闭口：剩下全部原样保留。
                result += input[open.lowerBound...]
                cursor = input.endIndex
                break
            }
            let rawKey = String(input[open.upperBound..<close.lowerBound])
            // 中括号里再嵌一个 `{{` 说明第一个其实是普通字符，原样保留后继续扫描。
            if rawKey.contains("{{") {
                result += input[open.lowerBound..<open.upperBound]
                cursor = open.upperBound
                continue
            }
            if let replaced = value(for: rawKey) {
                result += replaced
            } else {
                // 未知占位符原样保留。
                result += input[open.lowerBound..<close.upperBound]
            }
            cursor = close.upperBound
        }
        return result
    }

    /// 批量解析（字典值逐个替换）。
    public func resolve(_ items: [KeyValueItem]) -> [KeyValueItem] {
        items.map { item in
            var copy = item
            copy.value = resolve(item.value)
            return copy
        }
    }
}
