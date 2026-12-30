import Foundation

/// 断言求值器（脚本 `assert.*` 与声明式断言共用一套语义与文案）。
///
/// 线程安全：每次脚本执行 / 每次规则运行新建一个实例，不做跨线程共享。
final class AssertionEvaluator {
    let snapshot: ScriptResponseSnapshot
    private var cachedJSON: JSONPathValue?
    private var jsonParsed = false

    init(snapshot: ScriptResponseSnapshot) {
        self.snapshot = snapshot
    }

    // MARK: - 状态码

    func statusEquals(expected: Int, name: String) -> AssertionOutcome {
        let actual = snapshot.statusCode
        let passed = actual == expected
        return AssertionOutcome(
            name: name,
            kind: .statusEquals,
            passed: passed,
            message: passed ? "状态码 \(actual)，符合期望 \(expected)" : "状态码 \(actual)，期望 \(expected)",
            actual: String(actual),
            expected: String(expected)
        )
    }

    func statusIsOk(name: String) -> AssertionOutcome {
        let actual = snapshot.statusCode
        let passed = (200...299).contains(actual)
        return AssertionOutcome(
            name: name,
            kind: .statusIsOk,
            passed: passed,
            message: passed ? "状态码 \(actual)（2xx 成功）" : "状态码 \(actual)，不是 2xx 成功状态",
            actual: String(actual),
            expected: "200...299"
        )
    }

    func statusInRange(min minStatus: Int, max maxStatus: Int, name: String) -> AssertionOutcome {
        let actual = snapshot.statusCode
        let passed = actual >= minStatus && actual <= maxStatus
        let expectedText = "\(minStatus)...\(maxStatus)"
        return AssertionOutcome(
            name: name,
            kind: .statusInRange,
            passed: passed,
            message: passed ? "状态码 \(actual)，在期望范围 \(expectedText) 内" : "状态码 \(actual)，不在期望范围 \(expectedText) 内",
            actual: String(actual),
            expected: expectedText
        )
    }

    // MARK: - JSONPath

    private func parsedJSON() -> JSONPathValue? {
        if !jsonParsed {
            jsonParsed = true
            cachedJSON = JSONPathValue.parse(snapshot.bodyText)
        }
        return cachedJSON
    }

    private var jsonUnavailableMessage: String {
        var message: String
        if !snapshot.bodyIsText {
            message = "响应体不是可解码的 UTF-8 文本，无法解析 JSON"
        } else if snapshot.bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            message = "响应体为空，无法解析 JSON"
        } else {
            message = "响应体不是合法 JSON"
        }
        if snapshot.bodyTruncated {
            message += "（响应体共 \(snapshot.bodyByteCount) 字节，脚本只读取了前一段，内容可能不完整）"
        }
        return message
    }

    /// `expected == nil` 时做存在性断言，否则做等值断言。
    func jsonPath(path: String, expected: JSONPathValue?, name: String) -> AssertionOutcome {
        let kind: AssertionKind = expected == nil ? .jsonPathExists : .jsonPathEquals
        let expectedText = expected?.displayString
        guard let root = parsedJSON() else {
            return AssertionOutcome(
                name: name,
                kind: kind,
                passed: false,
                message: "无法执行 JSONPath 断言：\(jsonUnavailableMessage)",
                actual: nil,
                expected: expectedText,
                path: path
            )
        }
        let values: [JSONPathValue]
        do {
            values = try JSONPath.values(at: path, in: root)
        } catch let error as JSONPathError {
            return AssertionOutcome(
                name: name,
                kind: kind,
                passed: false,
                message: "JSONPath 无效：\(error.message)",
                actual: nil,
                expected: expectedText,
                path: path
            )
        } catch {
            return AssertionOutcome(
                name: name,
                kind: kind,
                passed: false,
                message: "JSONPath 求值失败",
                actual: nil,
                expected: expectedText,
                path: path
            )
        }

        if let expected {
            if let matched = values.first(where: { $0.matches(expected) }) {
                return AssertionOutcome(
                    name: name,
                    kind: kind,
                    passed: true,
                    message: "JSONPath「\(path)」等于 \(matched.displayString)",
                    actual: matched.displayString,
                    expected: expected.displayString,
                    path: path
                )
            }
            let actualText: String? = values.isEmpty ? nil : values.map { $0.displayString }.joined(separator: ", ")
            let message: String
            if let actualText {
                message = "JSONPath「\(path)」的值为 \(actualText)，期望 \(expected.displayString)"
            } else {
                message = "JSONPath「\(path)」没有匹配到任何值，期望 \(expected.displayString)"
            }
            return AssertionOutcome(
                name: name,
                kind: kind,
                passed: false,
                message: message,
                actual: actualText,
                expected: expected.displayString,
                path: path
            )
        }

        if let first = values.first {
            return AssertionOutcome(
                name: name,
                kind: kind,
                passed: true,
                message: "JSONPath「\(path)」存在，值为 \(first.displayString)",
                actual: first.displayString,
                expected: nil,
                path: path
            )
        }
        return AssertionOutcome(
            name: name,
            kind: kind,
            passed: false,
            message: "JSONPath「\(path)」没有匹配到任何值",
            actual: nil,
            expected: nil,
            path: path
        )
    }

    // MARK: - 响应头

    /// `expected == nil` 时做存在性断言，否则做等值断言。
    func header(name headerName: String, expected: String?, name: String) -> AssertionOutcome {
        let kind: AssertionKind = expected == nil ? .headerExists : .headerEquals
        let actualValue = snapshot.headerValue(for: headerName)
        if let expected {
            guard let actualValue else {
                return AssertionOutcome(
                    name: name,
                    kind: kind,
                    passed: false,
                    message: "响应头「\(headerName)」不存在，期望为 \(expected)",
                    actual: nil,
                    expected: expected
                )
            }
            let passed = actualValue == expected
            return AssertionOutcome(
                name: name,
                kind: kind,
                passed: passed,
                message: passed
                    ? "响应头「\(headerName)」等于 \(expected)"
                    : "响应头「\(headerName)」为 \(actualValue)，期望 \(expected)",
                actual: actualValue,
                expected: expected
            )
        }
        if let actualValue {
            return AssertionOutcome(
                name: name,
                kind: kind,
                passed: true,
                message: "响应头「\(headerName)」存在，值为 \(actualValue)",
                actual: actualValue,
                expected: nil
            )
        }
        return AssertionOutcome(
            name: name,
            kind: kind,
            passed: false,
            message: "响应头「\(headerName)」不存在",
            actual: nil,
            expected: nil
        )
    }

    // MARK: - 响应时间

    func responseTime(maxMs: Double, name: String) -> AssertionOutcome {
        let actual = snapshot.durationMs
        let passed = actual <= maxMs
        return AssertionOutcome(
            name: name,
            kind: .responseTime,
            passed: passed,
            message: passed
                ? "响应耗时 \(Self.formatMs(actual)) ms，不超过 \(Self.formatMs(maxMs)) ms"
                : "响应耗时 \(Self.formatMs(actual)) ms，超过阈值 \(Self.formatMs(maxMs)) ms",
            actual: "\(Self.formatMs(actual)) ms",
            expected: "≤ \(Self.formatMs(maxMs)) ms"
        )
    }

    static func formatMs(_ value: Double) -> String {
        if !value.isFinite { return "\(value)" }
        if value == value.rounded() {
            return String(Int64(value))
        }
        return String(format: "%.1f", value)
    }

    // MARK: - 响应体

    func bodyContains(text needle: String, name: String) -> AssertionOutcome {
        guard snapshot.bodyIsText else {
            return AssertionOutcome(
                name: name,
                kind: .bodyContains,
                passed: false,
                message: "响应体不是可解码的 UTF-8 文本，无法在响应体里查找",
                actual: nil,
                expected: needle
            )
        }
        if snapshot.bodyText.contains(needle) {
            return AssertionOutcome(
                name: name,
                kind: .bodyContains,
                passed: true,
                message: "响应体包含「\(needle)」",
                actual: nil,
                expected: needle
            )
        }
        var message = "响应体不包含「\(needle)」"
        if snapshot.bodyTruncated {
            message += "（响应体较长，只在读取到的前一段内容里查找）"
        }
        return AssertionOutcome(
            name: name,
            kind: .bodyContains,
            passed: false,
            message: message,
            actual: nil,
            expected: needle
        )
    }

    /// `assert.fail(message)` / 声明式 `fail` 规则。
    static func failure(message: String, name: String) -> AssertionOutcome {
        AssertionOutcome(
            name: name,
            kind: .fail,
            passed: false,
            message: message.isEmpty ? "断言失败" : message,
            actual: nil,
            expected: nil
        )
    }
}

/// 声明式断言执行器：按 `AssertionRule` 列表跑响应，逐条产出 `AssertionOutcome`。
///
/// - `enabled == false` 的规则跳过（不产出结果）；
/// - 未知类型 / 缺参数的规则产出失败结果（带中文说明），不崩、不影响其它规则；
/// - 响应体只在需要时读前 `bodyByteLimit` 字节（默认 64 KB）。
public enum AssertionRunner {

    /// 对已有响应快照跑声明式断言。
    public static func run(_ rules: [AssertionRule], against response: ScriptResponseSnapshot) -> [AssertionOutcome] {
        let evaluator = AssertionEvaluator(snapshot: response)
        var outcomes: [AssertionOutcome] = []
        for rule in rules where rule.enabled {
            outcomes.append(evaluate(rule, with: evaluator))
        }
        return outcomes
    }

    /// 对 `HTTPResponse` 跑声明式断言（先按字节上限读响应体前缀，再求值）。
    public static func run(
        _ rules: [AssertionRule],
        against response: HTTPResponse,
        bodyByteLimit: Int = ScriptLimits.defaultResponseBodyByteLimit
    ) -> [AssertionOutcome] {
        let snapshot = ScriptResponseSnapshot(response: response, bodyByteLimit: bodyByteLimit)
        return run(rules, against: snapshot)
    }

    static func evaluate(_ rule: AssertionRule, with evaluator: AssertionEvaluator) -> AssertionOutcome {
        let name = displayName(for: rule)
        switch rule.type {
        case .statusEquals:
            guard let expected = rule.status else {
                return missingParameter(name: name, kind: rule.type, message: "statusEquals 缺少 status 参数")
            }
            return evaluator.statusEquals(expected: expected, name: name)
        case .statusIsOk:
            return evaluator.statusIsOk(name: name)
        case .statusInRange:
            guard let minStatus = rule.minStatus, let maxStatus = rule.maxStatus else {
                return missingParameter(name: name, kind: rule.type, message: "statusInRange 缺少 minStatus / maxStatus 参数")
            }
            return evaluator.statusInRange(min: minStatus, max: maxStatus, name: name)
        case .jsonPathExists:
            guard let path = nonEmpty(rule.path) else {
                return missingParameter(name: name, kind: rule.type, message: "jsonPathExists 缺少 path 参数")
            }
            return evaluator.jsonPath(path: path, expected: nil, name: name)
        case .jsonPathEquals:
            guard let path = nonEmpty(rule.path) else {
                return missingParameter(name: name, kind: rule.type, message: "jsonPathEquals 缺少 path 参数")
            }
            guard let expectedText = rule.expected else {
                return missingParameter(name: name, kind: rule.type, message: "jsonPathEquals 缺少 expected 参数")
            }
            let expected = JSONPathValue.parse(expectedText) ?? .string(expectedText)
            return evaluator.jsonPath(path: path, expected: expected, name: name)
        case .headerExists:
            guard let headerName = nonEmpty(rule.header) else {
                return missingParameter(name: name, kind: rule.type, message: "headerExists 缺少 header 参数")
            }
            return evaluator.header(name: headerName, expected: nil, name: name)
        case .headerEquals:
            guard let headerName = nonEmpty(rule.header) else {
                return missingParameter(name: name, kind: rule.type, message: "headerEquals 缺少 header 参数")
            }
            guard let expected = rule.expected else {
                return missingParameter(name: name, kind: rule.type, message: "headerEquals 缺少 expected 参数")
            }
            return evaluator.header(name: headerName, expected: expected, name: name)
        case .responseTime:
            guard let maxMs = rule.maxMs, maxMs.isFinite, maxMs > 0 else {
                return missingParameter(name: name, kind: rule.type, message: "responseTimeLessThan 缺少有效的 maxMs 参数（须大于 0）")
            }
            return evaluator.responseTime(maxMs: maxMs, name: name)
        case .bodyContains:
            guard let text = rule.text, !text.isEmpty else {
                return missingParameter(name: name, kind: rule.type, message: "bodyContains 缺少 text 参数")
            }
            return evaluator.bodyContains(text: text, name: name)
        case .fail:
            let message = rule.text ?? rule.expected ?? ""
            return AssertionEvaluator.failure(message: message, name: name)
        case .unknown(let raw):
            return AssertionOutcome(
                name: name,
                kind: rule.type,
                passed: false,
                message: "不支持的断言类型「\(raw)」",
                actual: nil,
                expected: nil
            )
        }
    }

    static func displayName(for rule: AssertionRule) -> String {
        if let custom = rule.name?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        return rule.type.rawValue.isEmpty ? "assertion" : rule.type.rawValue
    }

    static func missingParameter(name: String, kind: AssertionKind, message: String) -> AssertionOutcome {
        AssertionOutcome(name: name, kind: kind, passed: false, message: message, actual: nil, expected: nil)
    }

    static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
