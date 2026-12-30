import XCTest
@testable import TRequestApp

/// L10n 机制：语言解析 / override / 通知 / 格式化 / 设置窗读写 / AppModel 语言切换联动。
@MainActor
final class L10nTests: XCTestCase {
    private var savedStoredValue: String?
    private var observers: [NSObjectProtocol] = []

    override func setUp() {
        super.setUp()
        savedStoredValue = UserDefaults.standard.string(forKey: L10n.defaultsKey)
        UserDefaults.standard.removeObject(forKey: L10n.defaultsKey)
        L10n.setLanguageOverride(nil)
        // 直接改 UserDefaults 绕过了 `L10n.language` setter：手动清缓存，避免用上一条用例 / 别的 AppModel
        // 在通知回调里重新算好的旧生效语言（全量跑时受前面用例留下的观察者影响）。
        L10n.invalidateCache()
    }

    override func tearDown() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        L10n.setLanguageOverride(nil)
        if let savedStoredValue {
            UserDefaults.standard.set(savedStoredValue, forKey: L10n.defaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: L10n.defaultsKey)
        }
        L10n.invalidateCache()
        super.tearDown()
    }

    private func observeLanguageChanges(_ handler: @escaping () -> Void) {
        let token = NotificationCenter.default.addObserver(
            forName: L10n.didChangeNotification, object: nil, queue: nil
        ) { _ in handler() }
        observers.append(token)
    }

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-i18n-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: - 语言设置读写

    func testDefaultsKeyIsAppLanguageAndDefaultsToSystem() {
        XCTAssertEqual(L10n.defaultsKey, "appLanguage")
        XCTAssertEqual(L10n.language, .system)
        XCTAssertEqual(AppLanguage.allCases, [.system, .simplifiedChinese, .english])
        XCTAssertEqual(AppLanguage.simplifiedChinese.rawValue, "zh-Hans")
        XCTAssertEqual(AppLanguage.english.rawValue, "en")
    }

    func testLanguageSettingPersistsToUserDefaults() {
        L10n.language = .english
        XCTAssertEqual(UserDefaults.standard.string(forKey: "appLanguage"), "en")
        XCTAssertEqual(L10n.language, .english)

        L10n.language = .simplifiedChinese
        XCTAssertEqual(UserDefaults.standard.string(forKey: "appLanguage"), "zh-Hans")
        XCTAssertEqual(L10n.language, .simplifiedChinese)
    }

    func testUnknownStoredValueFallsBackToSystem() {
        UserDefaults.standard.set("fr", forKey: L10n.defaultsKey)
        XCTAssertEqual(L10n.language, .system)
        UserDefaults.standard.set("", forKey: L10n.defaultsKey)
        XCTAssertEqual(L10n.language, .system)
    }

    // MARK: - 语言解析（纯函数）

    func testResolveSystemUsesPreferredLanguagesChinese() {
        XCTAssertEqual(L10n.resolve(language: .system, preferredLanguages: ["zh-Hans-CN", "en-US"]), "zh-Hans")
        XCTAssertEqual(L10n.resolve(language: .system, preferredLanguages: ["zh-Hant-TW"]), "zh-Hans")
        XCTAssertEqual(L10n.resolve(language: .system, preferredLanguages: ["zh"]), "zh-Hans")
        XCTAssertEqual(L10n.resolvePreferred(["zh-Hans-CN"]), "zh-Hans")
    }

    func testResolveSystemFallsBackToEnglishForNonChinese() {
        XCTAssertEqual(L10n.resolve(language: .system, preferredLanguages: ["en-US"]), "en")
        XCTAssertEqual(L10n.resolve(language: .system, preferredLanguages: ["ja-JP"]), "en")
        XCTAssertEqual(L10n.resolve(language: .system, preferredLanguages: ["fr-FR", "zh-Hans-CN"]), "en")
        XCTAssertEqual(L10n.resolve(language: .system, preferredLanguages: []), "en")
    }

    func testResolveExplicitLanguageIgnoresSystemPreference() {
        XCTAssertEqual(L10n.resolve(language: .simplifiedChinese, preferredLanguages: ["en-US"]), "zh-Hans")
        XCTAssertEqual(L10n.resolve(language: .english, preferredLanguages: ["zh-Hans-CN"]), "en")
    }

    func testResolveOverrideBeatsLanguageSetting() {
        XCTAssertEqual(
            L10n.resolve(language: .simplifiedChinese, preferredLanguages: ["zh-Hans-CN"], override: "en"),
            "en"
        )
        XCTAssertEqual(
            L10n.resolve(language: .english, preferredLanguages: ["en-US"], override: "zh-Hans"),
            "zh-Hans"
        )
        XCTAssertEqual(
            L10n.resolve(language: .system, preferredLanguages: ["zh-Hans-CN"], override: "xx"),
            "en"
        )
        XCTAssertEqual(L10n.normalize("zh-Hant"), "zh-Hans")
        XCTAssertEqual(L10n.normalize("EN"), "en")
    }

    func testPureTranslateByLanguageAndPreferredLanguages() {
        XCTAssertEqual(L10n.t(language: .system, preferredLanguages: ["zh-Hans-CN"], "保存", "Save"), "保存")
        XCTAssertEqual(L10n.t(language: .system, preferredLanguages: ["en-GB"], "保存", "Save"), "Save")
        XCTAssertEqual(L10n.t(language: .english, preferredLanguages: ["zh-Hans-CN"], "保存", "Save"), "Save")
        XCTAssertEqual(L10n.t(language: .simplifiedChinese, preferredLanguages: ["en-US"], "保存", "Save"), "保存")
    }

    // MARK: - 当前生效语言与 t()

    func testTranslateFollowsOverride() {
        L10n.setLanguageOverride(.simplifiedChinese)
        XCTAssertEqual(L10n.effectiveLanguage, "zh-Hans")
        XCTAssertTrue(L10n.isChinese)
        XCTAssertEqual(L10n.t("保存", "Save"), "保存")

        L10n.setLanguageOverride(.english)
        XCTAssertEqual(L10n.effectiveLanguage, "en")
        XCTAssertFalse(L10n.isChinese)
        XCTAssertEqual(L10n.t("保存", "Save"), "Save")
    }

    func testTranslateFollowsStoredSetting() {
        L10n.setLanguageOverride(nil)
        L10n.language = .english
        XCTAssertEqual(L10n.effectiveLanguage, "en")
        XCTAssertEqual(L10n.t("已选项目", "Selected Projects"), "Selected Projects")

        L10n.language = .simplifiedChinese
        XCTAssertEqual(L10n.effectiveLanguage, "zh-Hans")
        XCTAssertEqual(L10n.t("已选项目", "Selected Projects"), "已选项目")
    }

    func testOverrideResetRestoresSystemResolution() {
        L10n.setLanguageOverride(.english)
        XCTAssertEqual(L10n.effectiveLanguage, "en")

        L10n.setLanguageOverride(nil)
        let expected = L10n.resolvePreferred(Locale.preferredLanguages)
        XCTAssertEqual(L10n.effectiveLanguage, expected)
    }

    func testOverrideInvalidatesCachedEffectiveLanguage() {
        L10n.language = .simplifiedChinese
        XCTAssertEqual(L10n.effectiveLanguage, "zh-Hans") // 写缓存
        L10n.setLanguageOverride(.english)
        XCTAssertEqual(L10n.effectiveLanguage, "en")
        L10n.setEffectiveLanguageOverride("zh-Hans")
        XCTAssertEqual(L10n.effectiveLanguage, "zh-Hans")
        L10n.setEffectiveLanguageOverride(nil)
        XCTAssertEqual(L10n.effectiveLanguage, "zh-Hans") // 回到 UserDefaults 里的设置
    }

    func testFormatHelperLocalizesTemplate() {
        L10n.setLanguageOverride(.simplifiedChinese)
        XCTAssertEqual(L10n.tf("已选 %d 项", "%d selected", 3), "已选 3 项")
        L10n.setLanguageOverride(.english)
        XCTAssertEqual(L10n.tf("已选 %d 项", "%d selected", 3), "3 selected")
        XCTAssertEqual(L10n.tf("%@ · 共 %d 行", "%@ · %d rows", "data.csv", 12), "data.csv · 12 rows")
    }

    // MARK: - 通知

    func testLanguageSetterPostsNotificationOnlyWhenValueChanges() {
        var count = 0
        observeLanguageChanges { count += 1 }

        L10n.language = .english
        XCTAssertEqual(count, 1)
        L10n.language = .english
        XCTAssertEqual(count, 1)
        L10n.language = .simplifiedChinese
        XCTAssertEqual(count, 2)
        L10n.language = .system
        XCTAssertEqual(count, 3)
    }

    func testLanguageOverridePostsNotification() {
        var count = 0
        observeLanguageChanges { count += 1 }
        L10n.setLanguageOverride(.english)
        XCTAssertEqual(count, 1)
        L10n.setLanguageOverride(nil)
        XCTAssertEqual(count, 2)
    }

    // MARK: - 选项名

    func testAppLanguageDisplayNames() {
        XCTAssertEqual(AppLanguage.simplifiedChinese.displayName, "简体中文")
        XCTAssertEqual(AppLanguage.english.displayName, "English")
        L10n.setLanguageOverride(.simplifiedChinese)
        XCTAssertEqual(AppLanguage.system.displayName, "跟随系统")
        L10n.setLanguageOverride(.english)
        XCTAssertEqual(AppLanguage.system.displayName, "Follow System")
    }

    // MARK: - AppModel 联动

    func testAppModelStartsFromStoredLanguage() {
        UserDefaults.standard.set("en", forKey: L10n.defaultsKey)
        L10n.invalidateCache() // 直接写 UserDefaults：手动失效生效语言缓存
        let model = AppModel()
        XCTAssertEqual(model.appLanguage, .english)
        XCTAssertEqual(model.projectName, "No Project")
    }

    func testAppModelSetAppLanguagePersistsAndUpdatesState() {
        UserDefaults.standard.set("zh-Hans", forKey: L10n.defaultsKey) // 不依赖宿主语言
        L10n.invalidateCache() // 直接写 UserDefaults：手动失效生效语言缓存
        let model = AppModel()
        XCTAssertEqual(model.appLanguage, .simplifiedChinese)
        XCTAssertEqual(model.projectName, "未打开项目")

        model.setAppLanguage(.english)
        XCTAssertEqual(model.appLanguage, .english)
        XCTAssertEqual(L10n.language, .english)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "appLanguage"), "en")
        XCTAssertEqual(model.projectName, "No Project")

        model.setAppLanguage(.simplifiedChinese)
        XCTAssertEqual(model.appLanguage, .simplifiedChinese)
        XCTAssertEqual(L10n.language, .simplifiedChinese)
        XCTAssertEqual(model.projectName, "未打开项目")
    }

    func testAppModelFollowsExternalLanguageChange() {
        L10n.setLanguageOverride(.simplifiedChinese)
        let model = AppModel()
        XCTAssertEqual(model.appLanguage, .system)
        XCTAssertEqual(model.projectName, "未打开项目")

        L10n.setLanguageOverride(nil) // 回到按 UserDefaults 解析
        L10n.language = .english // 外部改设置：只走 UserDefaults + 通知
        XCTAssertEqual(model.appLanguage, .english)
        XCTAssertEqual(model.projectName, "No Project")

        L10n.language = .system
        XCTAssertEqual(model.appLanguage, .system)
    }

    func testAppModelUndoMenuTitleLocalized() {
        L10n.setLanguageOverride(.english)
        let model = AppModel()
        let root = makeTemporaryDirectory()
        model.openOrCreateProject(at: root)
        model.newRequest()
        XCTAssertEqual(model.undoMenuTitle, "Undo New Request")

        // 切回中文：菜单「撤销」前缀刷新（动作名在创建时已写定，不重翻）
        L10n.setLanguageOverride(.simplifiedChinese)
        XCTAssertTrue(model.undoMenuTitle.hasPrefix("撤销"), "got \(model.undoMenuTitle)")
    }

    func testAppModelDoesNotRewritePlaceholderWhenProjectOpen() {
        let model = AppModel()
        let root = makeTemporaryDirectory()
        model.openOrCreateProject(at: root)
        let openedName = model.projectName
        L10n.setLanguageOverride(.english)
        model.syncLanguageState()
        XCTAssertEqual(model.projectName, openedName)
    }
}
