import Foundation

/// JUnit XML 导出（给 CI 用）。
///
/// 结构：`testsuites`（单个）→ `testsuite`（单个）→ 每个 `RunnerItemResult` 一个 `testcase`。
/// - `tests` = 全部项数；`failures` = 断言 / 状态码失败；`errors` = 请求准备 / 脚本 / 超时 / 网络错误；
///   `skipped` = 跳过 + 取消；`time` = 各项耗时之和（秒，保留 3 位小数）。
/// - `testcase name` = 请求名；多行数据驱动时追加 ` [行 n]`（n 从 1 起）。
///   名字按 XML 规则转义（`& < > " '` 与控制字符）。
/// - 失败 / 错误 / 跳过分别写 `<failure>` / `<error>` / `<skipped>` 子元素；失败详列未通过的断言。
public enum JUnitReportExporter {
    public static func export(_ report: RunnerReport, suiteName: String = "tRequest Runner") -> String {
        let items = report.items
        let hasMultipleIterations = items.contains { $0.iterationIndex > 0 }

        var failureCount = 0
        var errorCount = 0
        var skippedCount = 0
        var totalTimeMs: Double = 0
        for item in items {
            totalTimeMs += item.durationMs ?? 0
            switch item.status {
            case .passed:
                break
            case .failed:
                if isErrorCategory(item.errorCategory) {
                    errorCount += 1
                } else {
                    failureCount += 1
                }
            case .skipped, .cancelled:
                skippedCount += 1
            }
        }
        let totalTimeSeconds = totalTimeMs / 1000.0
        let timestamp = RunnerDateCoding.string(from: report.finishedAt)

        var lines: [String] = []
        lines.append("<?xml version=\"1.0\" encoding=\"UTF-8\"?>")
        lines.append(
            "<testsuites name=\"\(xmlEscape(suiteName))\" tests=\"\(items.count)\" failures=\"\(failureCount)\" errors=\"\(errorCount)\" skipped=\"\(skippedCount)\" time=\"\(formatSeconds(totalTimeSeconds))\">"
        )
        lines.append(
            "  <testsuite name=\"\(xmlEscape(suiteName))\" tests=\"\(items.count)\" failures=\"\(failureCount)\" errors=\"\(errorCount)\" skipped=\"\(skippedCount)\" time=\"\(formatSeconds(totalTimeSeconds))\" timestamp=\"\(xmlEscape(timestamp))\">"
        )

        for item in items {
            var name = item.requestName
            if hasMultipleIterations {
                name += " [行 \(item.iterationIndex + 1)]"
            }
            let time = formatSeconds((item.durationMs ?? 0) / 1000.0)
            let open = "    <testcase name=\"\(xmlEscape(name))\" classname=\"tRequest.Runner\" time=\"\(time)\""
            switch item.status {
            case .passed:
                lines.append(open + "/>")
            case .failed:
                let detail = failureDetails(for: item)
                if isErrorCategory(item.errorCategory) {
                    let message = xmlEscape(item.errorMessage ?? "请求执行失败")
                    let type = xmlEscape(item.errorCategory?.rawValue ?? "error")
                    lines.append(open + ">")
                    lines.append("      <error message=\"\(message)\" type=\"\(type)\">\(xmlEscape(detail))</error>")
                    lines.append("    </testcase>")
                } else {
                    let message = xmlEscape(item.errorMessage ?? "断言未通过")
                    let type = xmlEscape(item.errorCategory?.rawValue ?? "failure")
                    lines.append(open + ">")
                    lines.append("      <failure message=\"\(message)\" type=\"\(type)\">\(xmlEscape(detail))</failure>")
                    lines.append("    </testcase>")
                }
            case .skipped:
                let message = xmlEscape(item.skipReason ?? "")
                lines.append(open + ">")
                if message.isEmpty {
                    lines.append("      <skipped/>")
                } else {
                    lines.append("      <skipped message=\"\(message)\"/>")
                }
                lines.append("    </testcase>")
            case .cancelled:
                let message = xmlEscape(item.errorMessage ?? Runner.cancelledMessage)
                lines.append(open + ">")
                lines.append("      <skipped message=\"\(message)\"/>")
                lines.append("    </testcase>")
            }
        }

        lines.append("  </testsuite>")
        lines.append("</testsuites>")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func isErrorCategory(_ category: RunnerErrorCategory?) -> Bool {
        switch category {
        case .preparation, .script, .timeout, .network:
            return true
        case .assertion, .status, nil:
            return false
        }
    }

    private static func failureDetails(for item: RunnerItemResult) -> String {
        var parts: [String] = []
        if let message = item.errorMessage, !message.isEmpty {
            parts.append(message)
        }
        for assertion in item.assertions where !assertion.passed {
            parts.append("断言「\(assertion.name)」失败：\(assertion.message)")
        }
        if parts.isEmpty {
            parts.append("未通过")
        }
        return parts.joined(separator: "\n")
    }

    private static func formatSeconds(_ seconds: Double) -> String {
        let value = seconds.isFinite ? max(0, seconds) : 0
        return String(format: "%.3f", value)
    }

    /// XML 转义：`& < > " '` 转实体；XML 1.0 非法控制字符（除 Tab / LF / CR）替换为 U+FFFD。
    static func xmlEscape(_ text: String) -> String {
        var result = String()
        result.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result.append("&amp;")
            case "<": result.append("&lt;")
            case ">": result.append("&gt;")
            case "\"": result.append("&quot;")
            case "'": result.append("&apos;")
            default:
                let value = scalar.value
                let isValid: Bool
                if value == 0x09 || value == 0x0A || value == 0x0D {
                    isValid = true
                } else if value >= 0x20 && value <= 0xD7FF {
                    isValid = true
                } else if value >= 0xE000 && value <= 0xFFFD {
                    isValid = true
                } else if value >= 0x10000 && value <= 0x10FFFF {
                    isValid = true
                } else {
                    isValid = false
                }
                if isValid {
                    result.unicodeScalars.append(scalar)
                } else {
                    result.append("\u{FFFD}")
                }
            }
        }
        return result
    }
}

/// 报告 JSON 导出 / 导入（带 `schemaVersion`；日期由 `RunnerReport` 自己编成 ISO8601 字符串）。
public enum RunnerJSONExporter {
    /// 导出为格式化 JSON（键排序、不转义斜杠）。
    public static func export(_ report: RunnerReport) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(report)
    }

    /// 导出为 JSON 字符串。
    public static func exportString(_ report: RunnerReport) throws -> String {
        String(decoding: try export(report), as: UTF8.self)
    }

    /// 从导出的 JSON 读回报告（往返用）。
    public static func importReport(_ data: Data) throws -> RunnerReport {
        try JSONDecoder().decode(RunnerReport.self, from: data)
    }
}
