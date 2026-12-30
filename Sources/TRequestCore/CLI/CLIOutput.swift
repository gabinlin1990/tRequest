import Foundation

// MARK: - 文本宽度 / 对齐

/// CLI 纯文本格式化工具（中文按 2 列宽对齐）。
public enum CLIText {
    /// 估算字符串在等宽终端里占的列宽：CJK 全角 / 全角标点 / 常见 emoji 记 2，组合记号记 0，其余记 1。
    ///
    /// 只求「大多数情况下对齐」，不追求完整 Unicode East Asian Width 表。
    public static func displayWidth(_ text: String) -> Int {
        var width = 0
        for scalar in text.unicodeScalars {
            width += scalarWidth(scalar)
        }
        return width
    }

    static func scalarWidth(_ scalar: Unicode.Scalar) -> Int {
        let value = scalar.value
        if value == 0 { return 0 }
        // 组合记号 / 零宽连接符 / 变体选择符
        if (0x0300...0x036F).contains(value) || value == 0x200B || value == 0x200D || (0xFE00...0xFE0F).contains(value) {
            return 0
        }
        // 控制字符
        if value < 0x20 || (0x7F...0x9F).contains(value) { return 0 }
        // CJK / 全角
        if (0x1100...0x115F).contains(value)
            || (0x2E80...0x303E).contains(value)
            || (0x3041...0x33FF).contains(value)
            || (0x3400...0x4DBF).contains(value)
            || (0x4E00...0x9FFF).contains(value)
            || (0xA000...0xA4CF).contains(value)
            || (0xAC00...0xD7A3).contains(value)
            || (0xF900...0xFAFF).contains(value)
            || (0xFE30...0xFE4F).contains(value)
            || (0xFF00...0xFF60).contains(value)
            || (0xFFE0...0xFFE6).contains(value)
            || (0x1F300...0x1FAFF).contains(value)
            || (0x20000...0x3FFFD).contains(value) {
            return 2
        }
        return 1
    }

    /// 按显示宽度在右侧补空格（已够宽则原样返回）。
    public static func padRight(_ text: String, to width: Int) -> String {
        let current = displayWidth(text)
        guard current < width else { return text }
        return text + String(repeating: " ", count: width - current)
    }

    /// 毫秒耗时：`123 ms` / `1.20 s`；nil → `—`。
    public static func formatDuration(_ milliseconds: Double?) -> String {
        guard let ms = milliseconds, ms.isFinite else { return "—" }
        let value = max(0, ms)
        if value >= 1000 {
            return String(format: "%.2f s", value / 1000)
        }
        return String(format: "%.0f ms", value)
    }

    /// 百分比：`83.3%`。
    public static func formatPercent(_ fraction: Double) -> String {
        guard fraction.isFinite else { return "—" }
        return String(format: "%.1f%%", fraction * 100)
    }
}

// MARK: - 颜色

/// ANSI 颜色（只在「输出是终端且没传 --no-color」时启用）。
enum CLIColor {
    static let reset = "\u{1B}[0m"
    static let green = "\u{1B}[32m"
    static let red = "\u{1B}[31m"
    static let yellow = "\u{1B}[33m"
    static let dim = "\u{1B}[2m"

    static func wrap(_ text: String, code: String, enabled: Bool) -> String {
        guard enabled else { return text }
        return code + text + reset
    }
}

// MARK: - 逐项进度行

/// 把一次 `RunnerProgress` 渲染成若干行（第一行是项结果，`verbose` 时追加断言明细 / 错误详情）。
enum CLIProgressFormatter {
    static func lines(progress: RunnerProgress, verbose: Bool, useColor: Bool) -> [String] {
        let item = progress.item
        var result: [String] = []
        result.append(itemLine(item, verbose: verbose, useColor: useColor))
        if verbose {
            result.append(contentsOf: detailLines(item, useColor: useColor))
        }
        return result
    }

    static func symbol(for status: RunnerItemStatus) -> String {
        switch status {
        case .passed: return "✓"
        case .failed: return "✗"
        case .skipped: return "-"
        case .cancelled: return "!"
        }
    }

    static func colorCode(for status: RunnerItemStatus) -> String? {
        switch status {
        case .passed: return CLIColor.green
        case .failed: return CLIColor.red
        case .skipped, .cancelled: return CLIColor.yellow
        }
    }

    private static func itemLine(_ item: RunnerItemResult, verbose: Bool, useColor: Bool) -> String {
        let symbol = symbol(for: item.status)
        let coloredSymbol = colorCode(for: item.status).map { CLIColor.wrap(symbol, code: $0, enabled: useColor) } ?? symbol
        var line = "\(coloredSymbol) \(item.requestName)"
        if item.iterationIndex > 0 {
            line += " [行 \(item.iterationIndex + 1)]"
        }
        if let durationMs = item.durationMs {
            line += " (\(CLIText.formatDuration(durationMs)))"
        }
        if let statusCode = item.statusCode {
            line += " [\(statusCode)]"
        }
        switch item.status {
        case .failed:
            if !verbose, let message = item.errorMessage, !message.isEmpty {
                line += " — \(message)"
            }
        case .skipped:
            if let reason = item.skipReason, !reason.isEmpty {
                line += " — 跳过：\(reason)"
            }
        case .cancelled:
            line += " — 已取消"
        case .passed:
            break
        }
        return line
    }

    private static func detailLines(_ item: RunnerItemResult, useColor: Bool) -> [String] {
        var lines: [String] = []
        if let message = item.errorMessage, !message.isEmpty, item.status == .failed {
            lines.append("    错误：\(message)")
        }
        for assertion in item.assertions {
            let mark = assertion.passed ? "✓" : "✗"
            let code = assertion.passed ? CLIColor.green : CLIColor.red
            let colored = CLIColor.wrap(mark, code: code, enabled: useColor)
            var line = "    \(colored) 断言「\(assertion.name)」"
            if assertion.passed {
                line += " 通过"
            } else {
                line += " 失败：\(assertion.message)"
                var parts: [String] = []
                if let actual = assertion.actual { parts.append("实际 \(actual)") }
                if let expected = assertion.expected { parts.append("期望 \(expected)") }
                if !parts.isEmpty { line += "（\(parts.joined(separator: "，"))）" }
            }
            lines.append(line)
        }
        return lines
    }
}

// MARK: - 汇总

/// 运行结束后的汇总文本（纯函数，单测直接比字符串）。
public enum CLISummary {
    /// 汇总行（调用方逐行打印到 stdout）。
    ///
    /// 关键行：`总数 … · 通过 … · 失败 … · 跳过 … · 取消 …`、`成功率 …`、`耗时 平均 / p70 / p95`、
    /// `状态码分布`、`错误分类`（有才打）、`最慢 N 项`。
    public static func lines(report: RunnerReport, slowestLimit: Int = 3) -> [String] {
        let stats = report.stats
        var lines: [String] = []
        lines.append("汇总")
        lines.append("  总数 \(stats.total) · 通过 \(stats.passed) · 失败 \(stats.failed) · 跳过 \(stats.skipped) · 取消 \(stats.cancelled)")
        if stats.executed > 0 {
            lines.append("  成功率 \(CLIText.formatPercent(stats.successRate))（通过 \(stats.passed) / 执行 \(stats.executed)）")
        } else {
            lines.append("  成功率 —（没有执行的项）")
        }
        lines.append(
            "  耗时 平均 \(CLIText.formatDuration(stats.averageDurationMs)) · p70 \(CLIText.formatDuration(stats.p70DurationMs)) · p95 \(CLIText.formatDuration(stats.p95DurationMs))"
        )
        let statusParts = stats.statusDistribution.keys.sorted().map { "\($0)×\(stats.statusDistribution[$0] ?? 0)" }
        lines.append("  状态码分布 \(statusParts.isEmpty ? "—" : statusParts.joined(separator: " · "))")
        let categoryParts = stats.errorCategoryCounts.keys.sorted().map { "\($0)×\(stats.errorCategoryCounts[$0] ?? 0)" }
        if !categoryParts.isEmpty {
            lines.append("  错误分类 \(categoryParts.joined(separator: " · "))")
        }
        let slowest = Array(stats.slowest.prefix(max(0, slowestLimit)))
        if slowest.isEmpty {
            lines.append("  最慢 —（没有耗时样本）")
        } else {
            lines.append("  最慢 \(slowest.count) 项")
            let nameWidth = slowest.map { CLIText.displayWidth($0.requestName) }.max() ?? 0
            for (offset, entry) in slowest.enumerated() {
                var line = "    #\(offset + 1)  \(CLIText.padRight(entry.requestName, to: nameWidth))  "
                line += CLIText.formatDuration(entry.durationMs)
                if let statusCode = entry.statusCode {
                    line += "  [\(statusCode)]"
                }
                line += "  \(CLIProgressFormatter.symbol(for: entry.status))"
                lines.append(line)
            }
        }
        return lines
    }
}
