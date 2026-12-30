import Foundation

/// 一次占位符替换的详细结果：替换后的文本 + 没解析出来的占位符。
public struct VariableResolution: Equatable, Sendable {
    /// 替换后的文本（没解析出来的占位符原样保留）。
    public var text: String
    /// 未定义的普通变量名（已去两端空白、按出现顺序去重）。
    public var missingVariables: [String]
    /// 未解析的凭证引用 ID（`{{cred:<id>}}` 里的 `<id>`，已去空白、按出现顺序去重）。
    public var missingCredentials: [String]

    public init(text: String, missingVariables: [String] = [], missingCredentials: [String] = []) {
        self.text = text
        self.missingVariables = missingVariables
        self.missingCredentials = missingCredentials
    }

    public var hasMissing: Bool { !missingVariables.isEmpty || !missingCredentials.isEmpty }
}

/// 变量解析的诊断收集器（引用类型，方便一边解析一边把没解析出来的占位符攒起来）。
///
/// 只在单次 `RequestPreparer.prepare` 内部使用：同一个收集器别跨线程共享。
/// `resolve` 会把「没解析出来的占位符」记进来；直接调 `resolveDetailed` 不经过它。
public final class VariableDiagnostics: @unchecked Sendable {
    private var missingVariables: [String] = []
    private var missingCredentials: [String] = []
    private var seenVariables = Set<String>()
    private var seenCredentials = Set<String>()

    public init() {}

    public var unresolvedVariables: [String] { missingVariables }
    public var unresolvedCredentials: [String] { missingCredentials }

    /// 登记一批诊断（按出现顺序去重）。
    public func record(missingVariables variables: [String], missingCredentials credentials: [String]) {
        for name in variables where seenVariables.insert(name).inserted {
            missingVariables.append(name)
        }
        for id in credentials where seenCredentials.insert(id).inserted {
            missingCredentials.append(id)
        }
    }
}

/// `{{变量}}` 插值。
///
/// 规则（M1 版，优先级从高到低）：
/// 1. 环境变量上下文（`context`）；
/// 2. 可插拔的额外解析器（`extraProvider`），例如 M2 的凭证解析。
///
/// 特殊命名空间 `cred:`（`{{cred:<id>}}`）**不走**普通变量上下文——
/// 就算环境里有人手写了 key 叫 `cred:xxx` 也不会被当成普通变量替换；
/// 只交给 `extraProvider`（M2 的凭证仓库）。没有 provider 或 provider 返回 nil 时
/// 算「未解析的凭证引用」：原样保留，并记进诊断的 `missingCredentials`。
///
/// 其它边界：
/// - 占位符里两端空白会被裁掉：`{{  var  }}` 等同 `{{var}}`。
/// - 环境变量存在但值是空串时算「已定义」，替换成空串，不算未定义。
/// - 未定义变量原样保留 `{{xxx}}`，并记进诊断的 `missingVariables`。
/// - 空占位符 `{{}}` 仍按老规矩查 `context[""]`（兼容已有行为）；查不到时原样保留，
///   但不记进未定义变量（它没有名字）。
/// - 没有闭口的 `{{` 原样保留，后面不再扫描。
/// - 单遍替换：替换值里即使再出现 `{{...}}` 也不会二次解析。
public struct VariableResolver: Sendable {
    /// 额外占位符解析器：入参是 `{{` 与 `}}` 之间的原始 key（已裁空白）。
    public typealias PlaceholderProvider = @Sendable (String) -> String?

    /// 凭证引用占位符的命名空间前缀（`{{cred:<id>}}`）。
    public static let credentialPrefix = "cred:"

    public var context: [String: String]
    public var extraProvider: PlaceholderProvider?
    /// 诊断收集器（可选）：设了以后 `resolve` 会把未解析的占位符记进去。
    public var diagnostics: VariableDiagnostics?

    public init(
        context: [String: String] = [:],
        extraProvider: PlaceholderProvider? = nil,
        diagnostics: VariableDiagnostics? = nil
    ) {
        self.context = context
        self.extraProvider = extraProvider
        self.diagnostics = diagnostics
    }

    /// 用环境对象构造解析器（变量上下文来自环境的启用条目）。
    public init(
        environment: APIEnvironment?,
        extraProvider: PlaceholderProvider? = nil,
        diagnostics: VariableDiagnostics? = nil
    ) {
        self.init(context: environment?.variableContext ?? [:], extraProvider: extraProvider, diagnostics: diagnostics)
    }

    /// 解析单个占位符 key，返回替换值；nil 表示不认识。
    public func value(for key: String) -> String? {
        let name = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasPrefix(Self.credentialPrefix) {
            // 凭证命名空间：绝不从普通变量上下文里取，只交给凭证 provider（M2）。
            return extraProvider?(name)
        }
        if let direct = context[name] { return direct }
        return extraProvider?(name)
    }

    /// 替换字符串里的全部 `{{name}}`，并返回诊断（纯函数，不经过 `diagnostics`）。
    public func resolveDetailed(_ input: String) -> VariableResolution {
        guard input.contains("{{") else { return VariableResolution(text: input) }

        var result = ""
        result.reserveCapacity(input.count)
        var missingVariables: [String] = []
        var missingCredentials: [String] = []
        var seenVariables = Set<String>()
        var seenCredentials = Set<String>()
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
            let name = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if let replaced = value(for: name) {
                result += replaced
            } else {
                // 未知占位符原样保留，同时记下诊断。
                result += input[open.lowerBound..<close.upperBound]
                if name.hasPrefix(Self.credentialPrefix) {
                    let id = String(name.dropFirst(Self.credentialPrefix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if seenCredentials.insert(id).inserted {
                        missingCredentials.append(id)
                    }
                } else if !name.isEmpty, seenVariables.insert(name).inserted {
                    missingVariables.append(name)
                }
            }
            cursor = close.upperBound
        }
        return VariableResolution(
            text: result,
            missingVariables: missingVariables,
            missingCredentials: missingCredentials
        )
    }

    /// 替换字符串里的全部 `{{name}}`。
    public func resolve(_ input: String) -> String {
        let resolution = resolveDetailed(input)
        if let diagnostics, resolution.hasMissing {
            diagnostics.record(
                missingVariables: resolution.missingVariables,
                missingCredentials: resolution.missingCredentials
            )
        }
        return resolution.text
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
