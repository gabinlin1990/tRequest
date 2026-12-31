import Foundation
import SwiftUI
import TRequestCore

/// 版本历史的纯显示逻辑（时间线分组 / 相对时间 / 文件统计 / 差异摘要 / 徽标）—— 可单测、不依赖窗口。
enum VersionHistoryFormatting {

    // MARK: - 时间

    /// 相对时间：「刚刚 / N 分钟前 / N 小时前 / N 天前」，超过 30 天给绝对日期（`yyyy-MM-dd`）。
    static func relative(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "" }
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return L10n.t("刚刚", "Just now") }
        if seconds < 3600 {
            let minutes = Int(seconds / 60)
            return L10n.t("\(minutes) 分钟前", minutes == 1 ? "1 minute ago" : "\(minutes) minutes ago")
        }
        if seconds < 86_400 {
            let hours = Int(seconds / 3600)
            return L10n.t("\(hours) 小时前", hours == 1 ? "1 hour ago" : "\(hours) hours ago")
        }
        if seconds < 86_400 * 30 {
            let days = Int(seconds / 86_400)
            return L10n.t("\(days) 天前", days == 1 ? "1 day ago" : "\(days) days ago")
        }
        return dayString(date)
    }

    /// 时间线一行的时间：`HH:mm`（24 小时制，本地时区）。
    static func clockTime(_ date: Date, calendar: Calendar = .current) -> String {
        formatted(date, calendar: calendar, format: "HH:mm")
    }

    /// `yyyy-MM-dd`（本地时区）。
    static func dayString(_ date: Date, calendar: Calendar = .current) -> String {
        formatted(date, calendar: calendar, format: "yyyy-MM-dd")
    }

    /// 时间线分组 id：`today` / `yesterday` / `day:yyyy-MM-dd`。
    static func sectionID(for date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "yesterday"
        }
        return "day:\(dayString(date, calendar: calendar))"
    }

    /// 时间线分组标题：今天 / 昨天 / 具体日期（`yyyy-MM-dd`）。
    static func sectionTitle(for date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let id = sectionID(for: date, now: now, calendar: calendar)
        switch id {
        case "today": return L10n.t("今天", "Today")
        case "yesterday": return L10n.t("昨天", "Yesterday")
        default: return dayString(date, calendar: calendar)
        }
    }

    // MARK: - 文件 / 大小

    /// 1024 进制字节文案（`512 B` / `1.2 KB` / `3.4 MB`）。
    static func byteCount(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024
        return String(format: "%.1f MB", mb)
    }

    /// 「N 个文件 / N files」。
    static func fileCount(_ count: Int) -> String {
        L10n.t("\(count) 个文件", count == 1 ? "1 file" : "\(count) files")
    }

    /// 「N 条快照」。
    static func snapshotCount(_ count: Int) -> String {
        L10n.t("\(count) 条快照", count == 1 ? "1 snapshot" : "\(count) snapshots")
    }

    /// 顶部统计行：`5 条快照 · 占用 1.2 MB`。
    static func snapshotStatsSummary(count: Int, bytes: Int) -> String {
        L10n.t(
            "\(snapshotCount(count)) · 占用 \(byteCount(bytes))",
            "\(snapshotCount(count)) · \(byteCount(bytes)) used"
        )
    }

    // MARK: - 变更徽标 / 摘要

    /// 变更徽标字母：A 新增 / M 修改 / D 删除。
    static func changeBadgeLetter(for kind: VersionChangeKind) -> String {
        switch kind {
        case .added: return "A"
        case .modified: return "M"
        case .deleted: return "D"
        }
    }

    /// 变更类型的中文 / 英文名。
    static func changeKindTitle(_ kind: VersionChangeKind) -> String {
        switch kind {
        case .added: return L10n.t("新增", "Added")
        case .modified: return L10n.t("修改", "Modified")
        case .deleted: return L10n.t("删除", "Deleted")
        }
    }

    /// 一条快照相对上一条的变更摘要：`3 个文件 · +2 新增 · 1 修改 · 1 删除`；没有变化写「没有文件变化」。
    static func changeCountsSummary(_ changes: [VersionFileChange]) -> String {
        guard !changes.isEmpty else { return L10n.t("没有文件变化", "No file changes") }
        let added = changes.filter { $0.kind == .added }.count
        let modified = changes.filter { $0.kind == .modified }.count
        let deleted = changes.filter { $0.kind == .deleted }.count
        var parts: [String] = [fileCount(changes.count)]
        if added > 0 { parts.append(L10n.t("+\(added) 新增", "+\(added) added")) }
        if modified > 0 { parts.append(L10n.t("\(modified) 修改", "\(modified) modified")) }
        if deleted > 0 { parts.append(L10n.t("\(deleted) 删除", "\(deleted) deleted")) }
        return parts.joined(separator: L10n.t(" · ", " · "))
    }

    /// 行级 diff 摘要：`+12 −3`。
    static func diffSummary(added: Int, removed: Int) -> String {
        "+\(added) −\(removed)"
    }

    /// 快照动作名（存进数据的字符串；空串给占位文案）。
    static func actionTitle(_ action: String) -> String {
        let trimmed = action.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L10n.t("快照", "Snapshot") : trimmed
    }

    // MARK: - 日期格式化缓存

    private static let formatterLock = NSLock()
    private static var formatterCache: [String: DateFormatter] = [:]

    private static func formatted(_ date: Date, calendar: Calendar, format: String) -> String {
        let localeID = L10n.isChinese ? "zh_CN" : "en_US_POSIX"
        let key = "\(localeID)|\(calendar.identifier)|\(calendar.timeZone.identifier)|\(format)"
        formatterLock.lock()
        defer { formatterLock.unlock() }
        let formatter: DateFormatter
        if let cached = formatterCache[key] {
            formatter = cached
        } else {
            let created = DateFormatter()
            created.calendar = calendar
            created.timeZone = calendar.timeZone
            created.locale = Locale(identifier: localeID)
            created.dateFormat = format
            formatterCache[key] = created
            formatter = created
        }
        return formatter.string(from: date)
    }
}

/// 时间线分组（今天 / 昨天 / 更早的具体日期）。
struct VersionHistorySection: Identifiable, Equatable {
    let id: String
    let title: String
    let snapshots: [VersionSnapshot]
}

enum VersionHistoryTimeline {
    /// 把快照（新的在前）按「今天 / 昨天 / 日期」分组：分组保持首次出现的顺序，组内保持传入顺序。
    static func sections(
        _ snapshots: [VersionSnapshot],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [VersionHistorySection] {
        var order: [String] = []
        var titles: [String: String] = [:]
        var buckets: [String: [VersionSnapshot]] = [:]
        for snapshot in snapshots {
            let date = snapshot.displayDate
            let id = VersionHistoryFormatting.sectionID(for: date, now: now, calendar: calendar)
            if buckets[id] == nil {
                order.append(id)
                titles[id] = VersionHistoryFormatting.sectionTitle(for: date, now: now, calendar: calendar)
            }
            buckets[id, default: []].append(snapshot)
        }
        return order.map { id in
            VersionHistorySection(id: id, title: titles[id] ?? id, snapshots: buckets[id] ?? [])
        }
    }
}

/// 行级 diff 的展示：带行号的等宽着色文本（增绿、删红、上下文默认色）。
enum VersionDiffPresentation {
    /// 每行的纯文本（带行号与 +/− 前缀；复制用 / 单测用）。
    static func lineText(_ line: VersionDiffLine) -> String {
        let number: String
        switch line.kind {
        case .addition: number = String(format: "%4d", line.newLineNumber ?? 0)
        case .deletion: number = String(format: "%4d", line.oldLineNumber ?? 0)
        case .context: number = String(format: "%4d", line.newLineNumber ?? line.oldLineNumber ?? 0)
        }
        let marker: String
        switch line.kind {
        case .addition: marker = "+"
        case .deletion: marker = "−"
        case .context: marker = " "
        }
        return "\(number) \(marker) \(line.text)"
    }

    static func attributed(_ lines: [VersionDiffLine]) -> AttributedString {
        var result = AttributedString()
        let addition = Color(nsColor: .systemGreen)
        let deletion = Color(nsColor: .systemRed)
        for line in lines {
            var piece = AttributedString(lineText(line) + "\n")
            switch line.kind {
            case .addition:
                piece.foregroundColor = addition
            case .deletion:
                piece.foregroundColor = deletion
            case .context:
                break
            }
            result.append(piece)
        }
        return result
    }
}
