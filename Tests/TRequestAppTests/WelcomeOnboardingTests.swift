import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// 欢迎页 / 首次引导 / 最近项目：App 层纯逻辑 + AppModel 接线（可注入 UserDefaults suite，不碰真实偏好）。
@MainActor
final class WelcomeOnboardingTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
        suiteName = "trequest-welcome-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
        L10n.setLanguageOverride(nil)
        super.tearDown()
    }

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-welcome-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    /// 建一个真实项目目录（`project.json` 落盘，不 git init）。
    private func makeProject(named name: String) throws -> URL {
        let root = makeTemporaryDirectory().appendingPathComponent(name, isDirectory: true)
        _ = try ProjectStore.createProject(at: root, name: name, initGit: false)
        return root
    }

    private func makeModel() -> AppModel {
        AppModel(preferences: defaults)
    }

    // MARK: - 入门引导：首启判断 / 已读 / 再次显示 / 重置

    func testOnboardingPolicyShouldPresentOnlyWhenUnseen() {
        XCTAssertTrue(OnboardingPolicy.shouldPresentOnLaunch(seen: false))
        XCTAssertFalse(OnboardingPolicy.shouldPresentOnLaunch(seen: true))
        XCTAssertEqual(OnboardingPolicy.seenDefaultsKey, "onboardingSeen")
    }

    func testOnboardingFirstLaunchPresentsOnceThenMarksSeen() {
        let model = makeModel()
        XCTAssertFalse(model.onboardingPresented, "初始不显示")
        XCTAssertFalse(model.preferences.bool(forKey: OnboardingPolicy.seenDefaultsKey))

        model.presentOnboardingIfNeeded()
        XCTAssertTrue(model.onboardingPresented, "首启（未看过）自动弹")
        XCTAssertFalse(model.preferences.bool(forKey: OnboardingPolicy.seenDefaultsKey), "只是弹出，还没标记已看")

        model.dismissOnboarding()
        XCTAssertFalse(model.onboardingPresented)
        XCTAssertTrue(model.preferences.bool(forKey: OnboardingPolicy.seenDefaultsKey), "关掉默认标记已看")

        model.presentOnboardingIfNeeded()
        XCTAssertFalse(model.onboardingPresented, "同一次启动里不会再弹")
    }

    func testOnboardingStaysDismissedAcrossModelsOnceSeen() {
        let first = makeModel()
        first.presentOnboardingIfNeeded()
        XCTAssertTrue(first.onboardingPresented)
        first.dismissOnboarding()

        let second = makeModel()
        second.presentOnboardingIfNeeded()
        XCTAssertFalse(second.onboardingPresented, "看过之后再启动不自动弹")
    }

    func testShowOnboardingAgainAfterSeen() {
        defaults.set(true, forKey: OnboardingPolicy.seenDefaultsKey)
        let model = makeModel()
        model.presentOnboardingIfNeeded()
        XCTAssertFalse(model.onboardingPresented, "已看过不自动弹")

        model.showOnboarding()
        XCTAssertTrue(model.onboardingPresented, "帮助菜单 / 欢迎页仍可手动再打开")
        model.dismissOnboarding(markSeen: false)
        XCTAssertFalse(model.onboardingPresented)
        XCTAssertTrue(defaults.bool(forKey: OnboardingPolicy.seenDefaultsKey), "markSeen=false 不动已读标记")
    }

    func testDismissWithoutMarkingKeepsItUnseen() {
        let model = makeModel()
        model.presentOnboardingIfNeeded()
        XCTAssertTrue(model.onboardingPresented)
        model.dismissOnboarding(markSeen: false)
        XCTAssertFalse(model.onboardingPresented)
        XCTAssertFalse(defaults.bool(forKey: OnboardingPolicy.seenDefaultsKey), "没标记已看")

        let reopened = makeModel()
        reopened.presentOnboardingIfNeeded()
        XCTAssertTrue(reopened.onboardingPresented, "没标记已看 → 下次启动仍自动弹")
    }

    func testOnboardingResetAfterClearingPreferencePresentsAgain() {
        let first = makeModel()
        first.presentOnboardingIfNeeded()
        first.dismissOnboarding()
        XCTAssertFalse(makeModel().onboardingPresented)

        defaults.removeObject(forKey: OnboardingPolicy.seenDefaultsKey)
        let afterReset = makeModel()
        afterReset.presentOnboardingIfNeeded()
        XCTAssertTrue(afterReset.onboardingPresented, "清掉已读标记 → 重新视为首启")
    }

    // MARK: - 入门引导内容（结构 + 双语）

    func testOnboardingContentHasFourPagesWithSymbolsAndBullets() {
        let pages = OnboardingContent.pages
        XCTAssertEqual(pages.count, 4)
        XCTAssertEqual(OnboardingContent.pageCount, 4)
        XCTAssertEqual(pages.map(\.id), [0, 1, 2, 3])
        for page in pages {
            XCTAssertFalse(page.symbol.isEmpty, "每页要有 SF Symbols 图标")
            XCTAssertFalse(page.title.isEmpty)
            XCTAssertFalse(page.detail.isEmpty)
            XCTAssertGreaterThanOrEqual(page.bullets.count, 3, "每页至少 3 条要点")
            XCTAssertTrue(page.bullets.allSatisfy { !$0.isEmpty })
        }
        XCTAssertNotNil(pages[2].footnote, "上手页带一行快捷键表出处小字")
    }

    func testOnboardingEnglishContentHasNoChinese() {
        L10n.setLanguageOverride(.english)
        let pages = OnboardingContent.pages
        XCTAssertEqual(pages.count, 4)
        for page in pages {
            let strings = [page.title, page.detail] + page.bullets + (page.footnote.map { [$0] } ?? [])
            for string in strings {
                XCTAssertFalse(string.containsChineseCharacters, "英文引导里出现中文：\(string)")
            }
        }
    }

    func testOnboardingChineseContentDiffersFromEnglish() {
        let chinese = OnboardingContent.pages
        L10n.setLanguageOverride(.english)
        let english = OnboardingContent.pages
        XCTAssertEqual(chinese.count, english.count)
        for (zh, en) in zip(chinese, english) {
            XCTAssertNotEqual(zh.title, en.title)
            XCTAssertNotEqual(zh.detail, en.detail)
            XCTAssertTrue(zh.detail.containsChineseCharacters, "中文页正文应是中文：\(zh.detail)")
        }
    }

    // MARK: - 最近项目：纯逻辑

    func testRecentProjectsRecordDedupesSortsAndCapsAtFive() {
        let base = Date(timeIntervalSince1970: 1_000_000)
        var current: [RecentProject] = []
        for i in 0..<7 {
            current = RecentProjectsStore.record(
                path: "/tmp/project-\(i)",
                name: "P\(i)",
                at: base.addingTimeInterval(Double(i)),
                in: defaults
            )
        }
        XCTAssertEqual(current.count, RecentProjectsStore.maxCount)
        XCTAssertEqual(current.map(\.path), [
            "/tmp/project-6", "/tmp/project-5", "/tmp/project-4", "/tmp/project-3", "/tmp/project-2"
        ], "新的在前，最多 5 条")

        // 重新打开最旧的那条：去重并置顶、名字更新，条数仍 5。
        let reopened = RecentProjectsStore.record(
            path: "/tmp/project-2",
            name: "Renamed",
            at: base.addingTimeInterval(100),
            in: defaults
        )
        XCTAssertEqual(reopened.count, 5)
        XCTAssertEqual(reopened.first?.path, "/tmp/project-2")
        XCTAssertEqual(reopened.first?.name, "Renamed")
        XCTAssertEqual(reopened.filter { $0.path == "/tmp/project-2" }.count, 1, "同一路径只留一条")
        XCTAssertEqual(reopened.filter { $0.lastOpenedAt == base.addingTimeInterval(100) }.count, 1)
    }

    func testRecentProjectsNormalizedKeepsNewestDuplicateAndDropsExtras() {
        let base = Date(timeIntervalSince1970: 2_000_000)
        let list = [
            RecentProject(path: "/a", name: "old", lastOpenedAt: base),
            RecentProject(path: "/b", name: "b", lastOpenedAt: base.addingTimeInterval(5)),
            RecentProject(path: "/a", name: "new", lastOpenedAt: base.addingTimeInterval(9)),
            RecentProject(path: "/c", name: "c", lastOpenedAt: base.addingTimeInterval(1)),
            RecentProject(path: "/d", name: "d", lastOpenedAt: base.addingTimeInterval(2)),
            RecentProject(path: "/e", name: "e", lastOpenedAt: base.addingTimeInterval(3)),
            RecentProject(path: "/f", name: "f", lastOpenedAt: base.addingTimeInterval(4))
        ]
        let normalized = RecentProjectsStore.normalized(list)
        XCTAssertEqual(normalized.map(\.path), ["/a", "/b", "/f", "/e", "/d"])
        XCTAssertEqual(normalized.first?.name, "new", "重复路径保留 lastOpenedAt 更新的那条")
    }

    func testRecentProjectsPersistAndReloadThroughStore() {
        let base = Date(timeIntervalSince1970: 3_000_000)
        _ = RecentProjectsStore.record(path: "/p/one", name: "One", at: base, in: defaults)
        _ = RecentProjectsStore.record(path: "/p/two", name: "Two", at: base.addingTimeInterval(1), in: defaults)
        XCTAssertNotNil(defaults.data(forKey: RecentProjectsStore.defaultsKey))

        let loaded = RecentProjectsStore.load(from: defaults)
        XCTAssertEqual(loaded.map(\.path), ["/p/two", "/p/one"])
        XCTAssertEqual(loaded.map(\.name), ["Two", "One"])
        XCTAssertEqual(loaded.first?.lastOpenedAt, base.addingTimeInterval(1))
    }

    func testRecentProjectsRemoveAndClear() {
        let base = Date(timeIntervalSince1970: 4_000_000)
        _ = RecentProjectsStore.record(path: "/p/one", name: "One", at: base, in: defaults)
        _ = RecentProjectsStore.record(path: "/p/two", name: "Two", at: base.addingTimeInterval(1), in: defaults)

        var afterRemove = RecentProjectsStore.remove(path: "/p/one", in: defaults)
        XCTAssertEqual(afterRemove.map(\.path), ["/p/two"])
        afterRemove = RecentProjectsStore.remove(path: "/p/not-there", in: defaults)
        XCTAssertEqual(afterRemove.map(\.path), ["/p/two"], "移除不存在的路径是无操作")

        RecentProjectsStore.clear(in: defaults)
        XCTAssertTrue(RecentProjectsStore.load(from: defaults).isEmpty)
    }

    func testRecentProjectsLoadToleratesGarbageData() {
        defaults.set(Data("not json".utf8), forKey: RecentProjectsStore.defaultsKey)
        XCTAssertEqual(RecentProjectsStore.load(from: defaults), [], "坏 JSON → 空表")

        defaults.set("plain string", forKey: RecentProjectsStore.defaultsKey)
        XCTAssertEqual(RecentProjectsStore.load(from: defaults), [], "非 Data → 空表")

        let json = "[{\"path\":\"/ok\",\"name\":\"OK\",\"lastOpenedAt\":0}]"
        defaults.set(Data(json.utf8), forKey: RecentProjectsStore.defaultsKey)
        XCTAssertEqual(RecentProjectsStore.load(from: defaults).map(\.path), ["/ok"])
    }

    func testAppModelLoadsRecentProjectsFromInjectedDefaults() {
        let base = Date(timeIntervalSince1970: 5_000_000)
        _ = RecentProjectsStore.record(path: "/p/one", name: "One", at: base, in: defaults)
        let model = makeModel()
        XCTAssertEqual(model.recentProjects.map(\.path), ["/p/one"])
        XCTAssertEqual(model.recentProjects.first?.name, "One")
    }

    func testRemoveAndClearRecentProjectsUpdateModelAndDefaults() {
        let base = Date(timeIntervalSince1970: 6_000_000)
        _ = RecentProjectsStore.record(path: "/p/one", name: "One", at: base, in: defaults)
        _ = RecentProjectsStore.record(path: "/p/two", name: "Two", at: base.addingTimeInterval(1), in: defaults)
        let model = makeModel()
        XCTAssertEqual(model.recentProjects.count, 2)

        model.removeRecentProject(path: "/p/one")
        XCTAssertEqual(model.recentProjects.map(\.path), ["/p/two"])
        XCTAssertEqual(RecentProjectsStore.load(from: defaults).map(\.path), ["/p/two"], "移除落盘")

        model.clearRecentProjects()
        XCTAssertTrue(model.recentProjects.isEmpty)
        XCTAssertTrue(RecentProjectsStore.load(from: defaults).isEmpty, "清空落盘")
    }

    // MARK: - 最近项目：AppModel 接线（apply / 打开）

    func testApplyRecordsRecentProjectAndDedupeMovesToTop() throws {
        let projectA = try makeProject(named: "Alpha")
        let projectB = try makeProject(named: "Beta")
        let model = makeModel()
        XCTAssertTrue(model.recentProjects.isEmpty)

        model.openOrCreateProject(at: projectA)
        XCTAssertEqual(model.projectURL, projectA)
        XCTAssertEqual(model.recentProjects.count, 1)
        XCTAssertEqual(model.recentProjects.first?.path, projectA.path)
        XCTAssertEqual(model.recentProjects.first?.name, "Alpha")

        model.openOrCreateProject(at: projectB)
        XCTAssertEqual(model.recentProjects.map(\.path), [projectB.path, projectA.path], "新打开的排最前")

        model.openOrCreateProject(at: projectA)
        XCTAssertEqual(model.recentProjects.map(\.path), [projectA.path, projectB.path], "再次打开去重置顶")
        XCTAssertEqual(model.recentProjects.count, 2)

        let reloaded = makeModel()
        XCTAssertEqual(reloaded.recentProjects.map(\.path), [projectA.path, projectB.path], "写进注入的 preferences")
    }

    func testOpenRecentProjectOpensValidProject() throws {
        let projectA = try makeProject(named: "Alpha")
        let projectB = try makeProject(named: "Beta")
        let model = makeModel()
        model.openOrCreateProject(at: projectA)
        model.openOrCreateProject(at: projectB)
        XCTAssertEqual(model.projectURL, projectB)

        let entry = try XCTUnwrap(model.recentProjects.first { $0.path == projectA.path })
        model.openRecentProject(entry)
        XCTAssertEqual(model.projectURL, projectA, "点最近项目直达")
        XCTAssertEqual(model.recentProjects.first?.path, projectA.path, "打开后置顶")
        XCTAssertNil(model.message, "正常打开不弹错误提示")
    }

    func testOpenRecentProjectMissingPathDoesNotCreateProject() {
        let stale = makeTemporaryDirectory().appendingPathComponent("gone", isDirectory: true)
        let model = makeModel()
        let entry = RecentProject(path: stale.path, name: "Gone", lastOpenedAt: Date())
        model.openRecentProject(entry)
        XCTAssertNil(model.projectURL, "失效路径不打开、更不新建项目")
        XCTAssertNotNil(model.message)
        XCTAssertTrue(model.message?.contains("最近项目已不存在") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path), "不能把失效路径当空目录新建项目")
    }

    func testProjectDirectoryCheckRequiresProjectManifest() throws {
        let emptyDir = makeTemporaryDirectory()
        XCTAssertFalse(RecentProjectsStore.isProjectDirectory(atPath: emptyDir.path))
        XCTAssertFalse(RecentProjectsStore.isProjectDirectory(atPath: "/nonexistent/\(UUID().uuidString)"))
        XCTAssertFalse(RecentProjectsStore.isProjectDirectory(atPath: ""))
        let project = try makeProject(named: "Real")
        XCTAssertTrue(RecentProjectsStore.isProjectDirectory(atPath: project.path))
    }

    // MARK: - 欢迎页状态（纯逻辑）

    func testWelcomeRecentsStateSplitsAvailableAndMissing() {
        let recents = [
            RecentProject(path: "/a", name: "A", lastOpenedAt: Date(timeIntervalSince1970: 3)),
            RecentProject(path: "/b", name: "B", lastOpenedAt: Date(timeIntervalSince1970: 2)),
            RecentProject(path: "/c", name: "C", lastOpenedAt: Date(timeIntervalSince1970: 1))
        ]
        let state = WelcomeSupport.recentsState(recents) { $0 == "/a" || $0 == "/c" }
        XCTAssertEqual(state.available.map(\.path), ["/a", "/c"])
        XCTAssertEqual(state.missing.map(\.path), ["/b"])
        XCTAssertFalse(state.isEmpty)
    }

    func testWelcomeRecentsStateIsEmptyWhenNoRecents() {
        let state = WelcomeSupport.recentsState([]) { _ in true }
        XCTAssertTrue(state.isEmpty, "首次为空 → 欢迎页不显示最近项目这一节")
        XCTAssertTrue(state.available.isEmpty)
        XCTAssertTrue(state.missing.isEmpty)
    }

    func testDocumentationURLPointsToReadme() throws {
        let url = try XCTUnwrap(WelcomeSupport.documentationURL)
        XCTAssertEqual(url.absoluteString, "https://github.com/gabinlin1990/tRequest#readme")
    }
}

private extension String {
    /// 是否含 CJK 汉字或全角 / 中文标点（用来断言英文文案没有裸中文）。
    var containsChineseCharacters: Bool {
        unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3000...0x303F, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF:
                return true
            default:
                return false
            }
        }
    }
}
