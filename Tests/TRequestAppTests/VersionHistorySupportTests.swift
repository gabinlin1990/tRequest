import XCTest
import TRequestCore
@testable import TRequestApp

/// 版本历史纯显示逻辑：时间线分组、相对时间、文件统计、差异摘要、徽标与双语（英文界面无裸中文）。
@MainActor
final class VersionHistorySupportTests: XCTestCase {

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    override func tearDown() {
        L10n.setLanguageOverride(nil)
        super.tearDown()
    }

    private func makeSnapshot(
        id: String,
        date: Date,
        action: String = "自动保存",
        fileCount: Int = 1
    ) -> VersionSnapshot {
        let files = (0..<fileCount).map { index in
            VersionFileEntry(path: "collections/\(index).json", sha256: String(repeating: "a", count: 64), byteCount: 10)
        }
        return VersionSnapshot(id: id, createdAt: date, action: action, files: files)
    }

    private func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
                || (0x3000...0x303F).contains(scalar.value) || (0xFF00...0xFFEF).contains(scalar.value)
        }
    }

    // MARK: - 时间线分组

    func testTimelineGroupsTodayYesterdayAndOlderDates() {
        let calendar = Calendar(identifier: .gregorian)
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 9, minute: 30)) ?? Date()
        let today1 = now.addingTimeInterval(-600)
        let today2 = now.addingTimeInterval(-60)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now) ?? now
        let older = calendar.date(byAdding: .day, value: -5, to: now) ?? now

        let snapshots = [
            makeSnapshot(id: "4", date: today2, action: "保存请求"),
            makeSnapshot(id: "3", date: today1, action: "自动保存"),
            makeSnapshot(id: "2", date: yesterday, action: "导入 cURL"),
            makeSnapshot(id: "1", date: older, action: "打开项目")
        ]
        let sections = VersionHistoryTimeline.sections(snapshots, now: now, calendar: calendar)
        XCTAssertEqual(sections.map(\.title), ["今天", "昨天", VersionHistoryFormatting.dayString(older, calendar: calendar)])
        XCTAssertEqual(sections[0].snapshots.map(\.id), ["4", "3"], "组内保持传入顺序（新的在前）")
        XCTAssertEqual(sections[1].snapshots.map(\.id), ["2"])
        XCTAssertEqual(sections[2].snapshots.map(\.id), ["1"])
        XCTAssertEqual(Set(sections.map(\.id)).count, sections.count)
    }

    func testTimelineEnglishSectionTitles() {
        L10n.setLanguageOverride(.english)
        let calendar = Calendar(identifier: .gregorian)
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 9)) ?? Date()
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now) ?? now
        let sections = VersionHistoryTimeline.sections(
            [makeSnapshot(id: "2", date: now), makeSnapshot(id: "1", date: yesterday)],
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(sections.map(\.title), ["Today", "Yesterday"])
    }

    func testClockTimeAndDayString() {
        let calendar = Calendar(identifier: .gregorian)
        let date = calendar.date(from: DateComponents(year: 2026, month: 3, day: 5, hour: 8, minute: 7)) ?? Date()
        XCTAssertEqual(VersionHistoryFormatting.clockTime(date, calendar: calendar), "08:07")
        XCTAssertEqual(VersionHistoryFormatting.dayString(date, calendar: calendar), "2026-03-05")
        XCTAssertEqual(
            VersionHistoryFormatting.sectionID(for: date, now: date.addingTimeInterval(3600), calendar: calendar),
            "today"
        )
    }

    // MARK: - 相对时间

    func testRelativeTimeChinese() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        XCTAssertEqual(VersionHistoryFormatting.relative(now.addingTimeInterval(-10), now: now), "刚刚")
        XCTAssertEqual(VersionHistoryFormatting.relative(now.addingTimeInterval(-60), now: now), "1 分钟前")
        XCTAssertEqual(VersionHistoryFormatting.relative(now.addingTimeInterval(-5 * 60), now: now), "5 分钟前")
        XCTAssertEqual(VersionHistoryFormatting.relative(now.addingTimeInterval(-3600), now: now), "1 小时前")
        XCTAssertEqual(VersionHistoryFormatting.relative(now.addingTimeInterval(-3 * 3600), now: now), "3 小时前")
        XCTAssertEqual(VersionHistoryFormatting.relative(now.addingTimeInterval(-86_400), now: now), "1 天前")
        XCTAssertEqual(VersionHistoryFormatting.relative(now.addingTimeInterval(-3 * 86_400), now: now), "3 天前")
        XCTAssertEqual(VersionHistoryFormatting.relative(nil, now: now), "")
        // 超过 30 天：绝对日期
        let old = now.addingTimeInterval(-40 * 86_400)
        XCTAssertEqual(VersionHistoryFormatting.relative(old, now: now), VersionHistoryFormatting.dayString(old))
    }

    func testRelativeTimeEnglish() {
        L10n.setLanguageOverride(.english)
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        XCTAssertEqual(VersionHistoryFormatting.relative(now.addingTimeInterval(-10), now: now), "Just now")
        XCTAssertEqual(VersionHistoryFormatting.relative(now.addingTimeInterval(-60), now: now), "1 minute ago")
        XCTAssertEqual(VersionHistoryFormatting.relative(now.addingTimeInterval(-120), now: now), "2 minutes ago")
        XCTAssertEqual(VersionHistoryFormatting.relative(now.addingTimeInterval(-3600), now: now), "1 hour ago")
        XCTAssertEqual(VersionHistoryFormatting.relative(now.addingTimeInterval(-2 * 86_400), now: now), "2 days ago")
    }

    // MARK: - 统计 / 摘要 / 徽标

    func testChangeCountsSummaryAndBadges() {
        let added = VersionFileChange(kind: .added, path: "a.json", before: nil, after: nil)
        let modified = VersionFileChange(kind: .modified, path: "b.json", before: nil, after: nil)
        let deleted = VersionFileChange(kind: .deleted, path: "c.json", before: nil, after: nil)

        XCTAssertEqual(VersionHistoryFormatting.changeBadgeLetter(for: .added), "A")
        XCTAssertEqual(VersionHistoryFormatting.changeBadgeLetter(for: .modified), "M")
        XCTAssertEqual(VersionHistoryFormatting.changeBadgeLetter(for: .deleted), "D")
        XCTAssertEqual(VersionHistoryFormatting.changeKindTitle(.added), "新增")
        XCTAssertEqual(
            VersionHistoryFormatting.changeCountsSummary([added, modified, deleted]),
            "3 个文件 · +1 新增 · 1 修改 · 1 删除"
        )
        XCTAssertEqual(VersionHistoryFormatting.changeCountsSummary([]), "没有文件变化")
        XCTAssertEqual(VersionHistoryFormatting.diffSummary(added: 12, removed: 3), "+12 −3")
        XCTAssertEqual(VersionHistoryFormatting.byteCount(512), "512 B")
        XCTAssertEqual(VersionHistoryFormatting.byteCount(2048), "2.0 KB")
        XCTAssertEqual(VersionHistoryFormatting.byteCount(3 * 1024 * 1024), "3.0 MB")
        XCTAssertEqual(VersionHistoryFormatting.fileCount(1), "1 个文件")
        XCTAssertEqual(VersionHistoryFormatting.snapshotCount(2), "2 条快照")
        XCTAssertEqual(VersionHistoryFormatting.snapshotStatsSummary(count: 2, bytes: 2048), "2 条快照 · 占用 2.0 KB")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("  "), "快照")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle(" 自动保存 "), "自动保存")
    }

    func testDiffLineTextShowsLineNumbersAndMarkers() {
        let lines = [
            VersionDiffLine(kind: .context, text: "same", oldLineNumber: 1, newLineNumber: 1),
            VersionDiffLine(kind: .deletion, text: "old", oldLineNumber: 2, newLineNumber: nil),
            VersionDiffLine(kind: .addition, text: "new", oldLineNumber: nil, newLineNumber: 2)
        ]
        XCTAssertEqual(VersionDiffPresentation.lineText(lines[0]), "   1   same")
        XCTAssertEqual(VersionDiffPresentation.lineText(lines[1]), "   2 − old")
        XCTAssertEqual(VersionDiffPresentation.lineText(lines[2]), "   2 + new")
        let attributed = VersionDiffPresentation.attributed(lines)
        let plain = String(attributed.characters)
        XCTAssertTrue(plain.contains("+ new"))
        XCTAssertTrue(plain.contains("− old"))
        XCTAssertTrue(plain.hasSuffix("\n"))
    }

    // MARK: - 双语：英文界面不残留中文

    func testEnglishFormattingHasNoChineseCharacters() {
        L10n.setLanguageOverride(.english)
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let changes = [
            VersionFileChange(kind: .added, path: "a.json", before: nil, after: nil),
            VersionFileChange(kind: .modified, path: "b.json", before: nil, after: nil),
            VersionFileChange(kind: .deleted, path: "c.json", before: nil, after: nil)
        ]
        let outputs = [
            VersionHistoryFormatting.relative(now.addingTimeInterval(-10), now: now),
            VersionHistoryFormatting.relative(now.addingTimeInterval(-60), now: now),
            VersionHistoryFormatting.relative(now.addingTimeInterval(-5 * 60), now: now),
            VersionHistoryFormatting.relative(now.addingTimeInterval(-3600), now: now),
            VersionHistoryFormatting.relative(now.addingTimeInterval(-2 * 86_400), now: now),
            VersionHistoryFormatting.sectionTitle(for: now, now: now),
            VersionHistoryFormatting.sectionTitle(for: now.addingTimeInterval(-86_400), now: now),
            VersionHistoryFormatting.fileCount(1),
            VersionHistoryFormatting.fileCount(3),
            VersionHistoryFormatting.snapshotCount(1),
            VersionHistoryFormatting.snapshotCount(4),
            VersionHistoryFormatting.snapshotStatsSummary(count: 4, bytes: 2048),
            VersionHistoryFormatting.changeKindTitle(.added),
            VersionHistoryFormatting.changeKindTitle(.modified),
            VersionHistoryFormatting.changeKindTitle(.deleted),
            VersionHistoryFormatting.changeCountsSummary(changes),
            VersionHistoryFormatting.changeCountsSummary([]),
            VersionHistoryFormatting.actionTitle(""),
            VersionHistoryFormatting.actionTitle("撤销"),
            VersionHistoryFormatting.actionTitle("导入 Postman"),
            VersionHistoryFormatting.actionTitle("复制 3 项")
        ]
        for output in outputs {
            XCTAssertFalse(containsCJK(output), "英文界面出现中文：\(output)")
            XCTAssertFalse(output.isEmpty, "英文文案不应为空")
        }
        XCTAssertEqual(VersionHistoryFormatting.changeCountsSummary(changes), "3 files · +1 added · 1 modified · 1 deleted")
        XCTAssertEqual(VersionHistoryFormatting.fileCount(1), "1 file")
        XCTAssertEqual(VersionHistoryFormatting.fileCount(3), "3 files")
    }

    // MARK: - 动作名显示层映射（落盘数据不变，只按界面语言翻译显示）

    func testActionTitleMapsStoredChineseActionNamesToEnglish() {
        L10n.setLanguageOverride(.english)
        // 整张表都过一遍：每个已知中文动作名都有英文显示，且英文不含中文
        XCTAssertGreaterThanOrEqual(VersionHistoryFormatting.actionNamePairs.count, 30)
        for pair in VersionHistoryFormatting.actionNamePairs {
            let title = VersionHistoryFormatting.actionTitle(pair.zh)
            XCTAssertEqual(title, pair.en, "\(pair.zh) 应显示为 \(pair.en)")
            XCTAssertFalse(containsCJK(title), "英文动作名不应含中文：\(title)")
            XCTAssertFalse(title.isEmpty)
        }
        // 常见动作逐项确认
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("撤销"), "Undo")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("重做"), "Redo")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("导入 Postman"), "Import Postman")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("删除分组"), "Delete Group")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("重命名"), "Rename")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("恢复"), "Restore")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("恢复前"), "Before Restore")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("自动保存"), "Autosave")
        // 前后空白先去掉再认
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("  重命名 \n"), "Rename")
        // 已经是英文的不动
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("Undo"), "Undo")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("Duplicate"), "Duplicate")
        // 未识别回退原文
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("自定义动作"), "自定义动作")
        // 空串走占位文案
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("   "), "Snapshot")
    }

    func testActionTitleMapsParameterizedActionNames() {
        // 英文界面：带参数的动作按前缀 / 数量映射，参数原样保留
        L10n.setLanguageOverride(.english)
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("移动到分组：G1 分组"), "Moved to group: G1 分组")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("移动到分组:G1"), "Moved to group: G1", "半角冒号也认")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("移动到分组: G1"), "Moved to group: G1", "半角冒号后带空格也认")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("移动到集合：集合 A"), "Moved to collection: 集合 A")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("已恢复文件：collections/x.json"), "Restored file: collections/x.json")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("复制 3 项"), "Duplicate 3 Items")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("删除 2 项"), "Delete 2 Items")
        // 中间不是纯数字 / 没有匹配前缀 → 原样返回
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("复制 x 项"), "复制 x 项")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("移动到不明位置：G1"), "移动到不明位置：G1")
        // 已是英文的原样返回
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("Moved to group: G1"), "Moved to group: G1")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("Duplicate 3 Items"), "Duplicate 3 Items")
        // 完全匹配优先于前缀 / 数量（「移动到分组」不带参数时不加冒号）
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("移动到分组"), "Move to Group")

        // 中文界面：旧项目里英文存的动作名换回中文，中文原样保留
        L10n.setLanguageOverride(.simplifiedChinese)
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("Moved to group: G1 分组"), "移动到分组：G1 分组")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("Restored file: collections/x.json"), "已恢复文件：collections/x.json")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("Duplicate 3 Items"), "复制 3 项")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("Delete 2 Items"), "删除 2 项")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("移动到分组：G1 分组"), "移动到分组：G1 分组")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("Duplicate items"), "Duplicate items", "不是数字不认")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("自定义动作"), "自定义动作")
    }

    func testActionTitleMapsEnglishStoredActionNamesBackToChinese() {
        L10n.setLanguageOverride(.simplifiedChinese)
        for pair in VersionHistoryFormatting.actionNamePairs {
            XCTAssertEqual(VersionHistoryFormatting.actionTitle(pair.en), pair.zh, "\(pair.en) 应显示为 \(pair.zh)")
            XCTAssertFalse(VersionHistoryFormatting.actionTitle(pair.en).isEmpty)
        }
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("Undo"), "撤销")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("Import Postman"), "导入 Postman")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("Before Restore"), "恢复前")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("自动保存"), "自动保存")
        XCTAssertEqual(VersionHistoryFormatting.actionTitle("Unknown Action"), "Unknown Action")
    }
}
