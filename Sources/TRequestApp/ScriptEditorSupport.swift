import Foundation
import TRequestCore

/// 脚本 / 断言编辑器的纯逻辑（不碰界面，便于单测）：默认断言规则、切类型时的参数清理、日志 / 结果展示文案。
enum ScriptEditorSupport {

    /// 断言 tab 的类型下拉里可选的类型（按界面顺序）。已加载的未知 / `fail` 类型仍会单独出现在下拉里。
    static let selectableAssertionKinds: [AssertionKind] = [
        .statusEquals,
        .statusInRange,
        .statusIsOk,
        .jsonPathExists,
        .jsonPathEquals,
        .headerExists,
        .headerEquals,
        .responseTime,
        .bodyContains
    ]

    /// 断言下拉实际展示的选项：可选类型 + 当前规则的类型（比如文件里带了 `unknown` / `fail` 也能显示出来）。
    static func assertionKindOptions(including current: AssertionKind) -> [AssertionKind] {
        var options = selectableAssertionKinds
        if !options.contains(current) {
            options.append(current)
        }
        return options
    }

    /// 新建一条断言规则（默认名 = 类型中文名，默认启用，带合理默认参数）。
    static func newRule(type: AssertionKind = .statusEquals) -> AssertionRule {
        var rule = AssertionRule(type: type, name: type.displayName, enabled: true)
        applyDefaultParameters(&rule)
        return rule
    }

    /// 切换一条规则的类型：保留 id / 启用状态 / 自定义名字（名字还是旧类型默认名就跟着换成新类型名），
    /// 清掉旧类型专属的参数并按新类型填默认值。
    static func changingType(of rule: AssertionRule, to newType: AssertionKind) -> AssertionRule {
        guard rule.type != newType else { return rule }
        let oldDefaultName = rule.type.displayName
        let trimmedName = rule.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let keepCustomName = !trimmedName.isEmpty && trimmedName != oldDefaultName
        var updated = AssertionRule(
            id: rule.id,
            type: newType,
            name: keepCustomName ? rule.name : newType.displayName,
            enabled: rule.enabled
        )
        applyDefaultParameters(&updated)
        return updated
    }

    /// 新建 / 切类型时给新类型一组默认参数（其它参数保持 nil，界面显示空输入框）。
    static func applyDefaultParameters(_ rule: inout AssertionRule) {
        switch rule.type {
        case .statusEquals:
            rule.status = 200
        case .statusInRange:
            rule.minStatus = 200
            rule.maxStatus = 299
        case .responseTime:
            rule.maxMs = 1000
        case .statusIsOk, .jsonPathExists, .jsonPathEquals, .headerExists, .headerEquals, .bodyContains, .fail, .unknown:
            break
        }
    }

    /// 脚本 tab 上的内容计数：前置 / 后置里有几个非空脚本（0、1、2）。
    static func nonEmptyScriptCount(pre: String, post: String) -> Int {
        var count = 0
        if !pre.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { count += 1 }
        if !post.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { count += 1 }
        return count
    }

    /// 上下文变量的简短摘要（只显示数量 + 键名，不显示值——里面可能有 token）。
    static func contextSummary(_ context: [String: String]) -> String {
        guard !context.isEmpty else {
            return L10n.t("上下文变量：空（后置脚本 context.set 的值会跨请求保留）", "Context variables: none (values set by context.set in a post-request script persist across requests)")
        }
        let keys = context.keys.sorted()
        let shown = keys.prefix(4).joined(separator: L10n.t("、", ", "))
        let more = keys.count > 4 ? "…" : ""
        return L10n.t("上下文变量：\(keys.count) 个（\(shown)\(more)）", "Context variables: \(keys.count) (\(shown)\(more))")
    }

    /// 把脚本日志拼成一段可显示的文本：限制条数与总字符数，避免界面一次性渲染过长大字符串。
    static func formattedLogs(
        _ logs: [String],
        maxEntries: Int = 100,
        maxCharacters: Int = 20_000
    ) -> String {
        guard !logs.isEmpty else { return "" }
        let limitedEntries = Array(logs.prefix(max(maxEntries, 0)))
        var output = ""
        var omitted = logs.count > limitedEntries.count
        for (index, line) in limitedEntries.enumerated() {
            let addition = (index == 0 ? "" : "\n") + line
            if output.count + addition.count > maxCharacters {
                omitted = true
                break
            }
            output += addition
        }
        if omitted {
            output += "\n" + L10n.t("…（日志过长，仅显示前面一部分）", "… (log is too long, showing only the beginning)")
        }
        return output
    }
}
