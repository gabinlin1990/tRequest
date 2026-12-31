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
    ///
    /// 动作名是**落盘的快照数据**（旧项目里是中文；Core `restore` 的默认 `preRestoreAction` 也是「恢复前」），
    /// 而且抓快照那一刻的界面语言会决定它存中文还是英文。为了不在界面上混语言，显示层按当前界面语言
    /// 查一遍中英对照表：英文界面把已知中文动作名换成英文，中文界面把已知英文动作名换回中文；
    /// 未识别的（用户自定义 / 以后新增的）原样返回。**数据层字段不改**（旧项目兼容）。
    static func actionTitle(_ action: String) -> String {
        let trimmed = action.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return L10n.t("快照", "Snapshot") }
        return localizedActionName(trimmed, chinese: L10n.isChinese)
    }

    /// 快照动作名中英对照（中文, 英文）——与抓快照处 `captureVersionSnapshot(action:)` /
    /// `applyCollectionChange(named:)` 传给 `L10n.t(...)` 的文案一一对应
    /// （`AppModel.swift` / `AppModel+ImportExport.swift` / `AppModel+VersionHistory.swift`；新增动作名时两边一起加）。
    static let actionNamePairs: [(zh: String, en: String)] = [
        ("打开项目", "Open Project"),
        ("保存请求", "Save Request"),
        ("自动保存", "Autosave"),
        ("删除前", "Before Delete"),
        ("删除集合前", "Before Deleting Collection"),
        ("删除分组前", "Before Deleting Group"),
        ("撤销", "Undo"),
        ("重做", "Redo"),
        ("新建环境", "New Environment"),
        ("重命名环境", "Rename Environment"),
        ("删除环境", "Delete Environment"),
        ("修改环境", "Edit Environment"),
        ("新建请求", "New Request"),
        ("新建分组", "New Group"),
        ("新建集合", "New Collection"),
        ("从历史载入请求", "Load from History"),
        ("重命名", "Rename"),
        ("删除集合", "Delete Collection"),
        ("删除分组", "Delete Group"),
        ("移出分组", "Remove from Group"),
        ("移动请求", "Move Request"),
        ("移动到分组", "Move to Group"),
        ("修改集合设置", "Change Collection Settings"),
        ("修改分组设置", "Change Group Settings"),
        ("导入 cURL", "Import cURL"),
        ("导入 OpenAPI", "Import OpenAPI"),
        ("导入 Postman", "Import Postman"),
        ("导入 Insomnia", "Import Insomnia"),
        ("保存响应示例", "Save Response Example"),
        ("删除响应示例", "Delete Response Example"),
        ("重命名响应示例", "Rename Response Example"),
        ("制作副本", "Duplicate"),
        ("删除请求", "Delete Request"),
        ("恢复前", "Before Restore"),
        ("恢复", "Restore")
    ]

    /// 带参数的动作名前缀（「移动到分组：G1 分组」「已恢复文件：x」这类）：按前缀匹配，参数部分原样保留。
    /// 中文前缀统一用全角冒号「：」；匹配时半角冒号（后面可不带空格）也认。
    static let actionPrefixPairs: [(zh: String, en: String)] = [
        ("移动到分组：", "Moved to group: "),
        ("移动到集合：", "Moved to collection: "),
        ("已恢复文件：", "Restored file: ")
    ]

    /// 带数量的动作名（「复制 3 项」↔「Duplicate 3 Items」/「删除 2 项」↔「Delete 2 Items」）。
    static let actionCountedPairs: [(zhPrefix: String, zhSuffix: String, enPrefix: String, enSuffix: String)] = [
        ("复制 ", " 项", "Duplicate ", " Items"),
        ("删除 ", " 项", "Delete ", " Items")
    ]

    /// 把落盘的动作名按当前界面语言映射：`chinese == true` 时英文 → 中文，否则中文 → 英文；未识别原样返回。
    static func localizedActionName(_ name: String, chinese: Bool) -> String {
        // 1) 完全匹配（去掉首尾空白后）
        for pair in actionNamePairs {
            if chinese {
                if name == pair.en { return pair.zh }
            } else if name == pair.zh {
                return pair.en
            }
        }
        // 2) 前缀匹配：参数（分组名 / 路径）原样拼回去
        for pair in actionPrefixPairs {
            if chinese {
                if name.hasPrefix(pair.en) {
                    return pair.zh + name.dropFirst(pair.en.count)
                }
            } else if let rest = chinesePrefixRest(of: name, prefix: pair.zh) {
                return pair.en + rest
            }
        }
        // 3) 带数量的动作：「复制 3 项」/「Duplicate 3 Items」（中间必须是纯数字才认）
        for pair in actionCountedPairs {
            if chinese {
                if name.hasPrefix(pair.enPrefix), name.hasSuffix(pair.enSuffix),
                   let count = numericMiddle(of: name, prefix: pair.enPrefix, suffix: pair.enSuffix) {
                    return pair.zhPrefix + count + pair.zhSuffix
                }
            } else if name.hasPrefix(pair.zhPrefix), name.hasSuffix(pair.zhSuffix),
                      let count = numericMiddle(of: name, prefix: pair.zhPrefix, suffix: pair.zhSuffix) {
                return pair.enPrefix + count + pair.enSuffix
            }
        }
        // 4) 未识别：原样返回
        return name
    }

    /// 匹配中文前缀：全角冒号「：」、半角「:」、半角后带空格都认；返回参数部分（nil = 不匹配）。
    private static func chinesePrefixRest(of name: String, prefix: String) -> String? {
        // 先长后短：半角冒号后带空格的写法优先，免得把空格算进参数里
        var variants = [prefix]
        if prefix.hasSuffix("：") {
            let stem = String(prefix.dropLast())
            variants.append(stem + ": ")
            variants.append(stem + ":")
        }
        for variant in variants where name.hasPrefix(variant) {
            return String(name.dropFirst(variant.count))
        }
        return nil
    }

    /// 取出「前缀 + 纯数字 + 后缀」中间的数字串；不是纯数字 / 中间为空 → nil。
    private static func numericMiddle(of name: String, prefix: String, suffix: String) -> String? {
        let rest = name.dropFirst(prefix.count)
        guard rest.count > suffix.count, rest.hasSuffix(suffix) else { return nil }
        let middle = String(rest.dropLast(suffix.count))
        guard !middle.isEmpty, middle.allSatisfy(\.isASCII), middle.allSatisfy(\.isNumber) else { return nil }
        return middle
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
