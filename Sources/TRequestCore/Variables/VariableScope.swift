import Foundation

/// 多级变量作用域的合并规则（纯函数）。
///
/// 优先级（高 → 低，就近覆盖的高层在前）：
/// 1. **请求级** `request.variables`（`APIRequest.variables`）
/// 2. **context**（脚本 / 运行时上下文，`RequestExecution.prepare` 的 `context` / `RequestPreparer.prepare` 的 `overrides`）
/// 3. **集合级** `collection.variables`
/// 4. **分组级** `group.variables`（由内向外：直接父分组 > 更外层分组）
/// 5. **环境变量**（`APIEnvironment.variableContext`）
///
/// 同一层里：`enabled == false` 的条目忽略；key 去两端空白后为空的忽略；同名 key 后写的覆盖先写的。
/// 合并成一张 `[String: String]` 后交给 `VariableResolver`，所以被更高优先级覆盖的同名变量直接是命中的，
/// **不会**进 `unresolved.variables`（未定义变量诊断只报真正没解析到的）。
public enum VariableScope {
    /// 把一组变量条目（`KeyValueItem`）转成字典：只看启用的、key 去空白后非空的条目；同名后写覆盖先写。
    public static func table(from items: [KeyValueItem]) -> [String: String] {
        var table: [String: String] = [:]
        for item in items where item.enabled {
            let key = item.key.trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            table[key] = item.value
        }
        return table
    }

    /// 按优先级合并变量表（参数由低到高逐层覆盖）：
    /// `environment` → 分组（由外向内）→ 集合级 → `context` → `requestVariables`。
    ///
    /// - Parameters:
    ///   - environment: 环境变量表（脚本 `env.set` 改过的环境也走这一层）。
    ///   - inheritance: 请求在集合树里的继承信息（nil = 没有集合 / 分组级变量）。
    ///   - context: 运行时上下文（脚本 `context` / 调用方显式传入的覆盖变量）。
    ///   - requestVariables: 请求级变量条目（最高层）。
    public static func mergedContext(
        environment: [String: String] = [:],
        inheritance: RequestInheritance? = nil,
        context: [String: String] = [:],
        requestVariables: [KeyValueItem] = []
    ) -> [String: String] {
        var merged = environment
        if let inheritance {
            // 分组变量：由外向内（内层覆盖外层）；再叠集合级（集合级高于分组级）。
            for group in inheritance.ancestorGroups.reversed() {
                merged.merge(table(from: group.variableItems)) { _, higher in higher }
            }
            merged.merge(table(from: inheritance.collection.variableItems)) { _, higher in higher }
        }
        merged.merge(context) { _, higher in higher }
        merged.merge(table(from: requestVariables)) { _, higher in higher }
        return merged
    }

    /// 用 `APIRequest` + `APIEnvironment` 直接合并（`RequestPreparer.prepare` 用的便捷入口）。
    public static func mergedContext(
        environment: APIEnvironment?,
        overrides: [String: String] = [:],
        inheritance: RequestInheritance? = nil,
        request: APIRequest
    ) -> [String: String] {
        mergedContext(
            environment: environment?.variableContext ?? [:],
            inheritance: inheritance,
            context: overrides,
            requestVariables: request.variables ?? []
        )
    }
}
