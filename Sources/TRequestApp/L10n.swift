import Foundation

/// 界面语言设置：跟随系统 / 简体中文 / English。
///
/// 设置值存在 `UserDefaults` 的 `appLanguage` 键（默认 `.system`，缺省 / 未知值回退跟随系统）。
/// 本轮只有 zh-Hans + en 两语（`docs/I18N.md` 术语表）；以后扩语种再照 tShot 的 Catalog 做法加译文表。
enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case simplifiedChinese = "zh-Hans"
    case english = "en"

    var id: String { rawValue }

    /// 设置窗下拉里的选项名（语言名称用各自语言写，不随界面语言变；「跟随系统」本身要本地化）。
    var displayName: String {
        switch self {
        case .system: return L10n.t("跟随系统", "Follow System")
        case .simplifiedChinese: return "简体中文"
        case .english: return "English"
        }
    }
}

/// 本地化（App 层界面文案）：中文 / 英文直接写在调用处 `L10n.t("中文", "English")`。
///
/// - 调用点即文案表，不需要集中 key 文件 / `.strings` 资源；漏写英文编译期就报错（两个参数必填）。
/// - 带插值的字面量：`L10n.t("已选 \(n) 项", "\(n) selected")`；
///   带 `String(format:)` 占位符的：`L10n.tf("已选 %d 项", "%d selected", n)`（或 `String(format: L10n.t(..), n)`）。
/// - 生效语言：`appLanguage` 设置为 `zh-Hans` / `en` 时直接用；`.system` 时看 `Locale.preferredLanguages.first`
///   是否以 `zh` 开头（其它语言一律回退英文）。
/// - 切换语言：`language` setter 写 UserDefaults 并在值变化时发 `languageDidChange` 通知；
///   `AppModel.appLanguage` 是 `@Published`，所有观察 AppModel 的 SwiftUI 视图（主窗 / 设置 / 辅助窗）自动重算。
/// - 单测：`setLanguageOverride(_:)` 覆盖生效语言，`nil` 恢复按设置解析。
enum L10n {
    /// UserDefaults 键：界面语言（存 `AppLanguage.rawValue`）。
    static let defaultsKey = "appLanguage"
    /// 语言设置变化通知（UserDefaults 里的值真的变了才发）。
    static let didChangeNotification = Notification.Name("tRequest.languageDidChange")

    /// 简体中文的生效语言码；其它任何值（含未知）按英文处理。
    static let zhHansCode = "zh-Hans"
    static let englishCode = "en"

    // 缓存：`t()` 每帧调用很多次，不能每次都读 UserDefaults + Locale.preferredLanguages。
    private static let lock = NSLock()
    private static var overrideCode: String?
    private static var cachedEffective: String?

    /// 用户选择的语言（默认跟随系统；未知原始值回退 `.system`）。
    static var language: AppLanguage {
        get { AppLanguage(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .system }
        set {
            let old = UserDefaults.standard.string(forKey: defaultsKey)
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
            invalidateCache()
            if old != newValue.rawValue {
                NotificationCenter.default.post(name: didChangeNotification, object: nil)
            }
        }
    }

    /// 当前生效界面语言码：`"zh-Hans"` 或 `"en"`（测试 override 优先）。
    static var effectiveLanguage: String {
        lock.lock()
        if let overrideCode {
            lock.unlock()
            return overrideCode
        }
        if let cached = cachedEffective {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let resolved = resolve(
            language: language,
            preferredLanguages: Locale.preferredLanguages,
            override: nil
        )
        lock.lock()
        cachedEffective = resolved
        lock.unlock()
        return resolved
    }

    /// 纯解析（可单测）：`override` 非空时直接用它；否则 `.system` 看首选语言，指定语言用自身码。
    /// 返回值永远归一成 `"zh-Hans"` 或 `"en"`（未知码回退英文）。
    static func resolve(language: AppLanguage, preferredLanguages: [String], override: String? = nil) -> String {
        if let override, !override.isEmpty {
            return normalize(override)
        }
        switch language {
        case .system: return resolvePreferred(preferredLanguages)
        case .simplifiedChinese: return zhHansCode
        case .english: return englishCode
        }
    }

    /// 按系统首选语言挑生效界面语言：首选以 `zh` 开头 → 简体中文；其余（含空）→ 英文。
    static func resolvePreferred(_ preferredLanguages: [String]) -> String {
        guard let first = preferredLanguages.first?.lowercased(), !first.isEmpty else { return englishCode }
        return first.hasPrefix("zh") ? zhHansCode : englishCode
    }

    /// 未知语言码归一：`zh` / `zh-*` → `zh-Hans`，其它 → `en`。
    static func normalize(_ code: String) -> String {
        let lower = code.lowercased()
        if lower == "zh" || lower.hasPrefix("zh-") || lower.hasPrefix("zh_") {
            return zhHansCode
        }
        return englishCode
    }

    /// 单测 / 预览用：覆盖生效语言（传 `nil` 或 `.system` 恢复按设置解析）。会清缓存并发通知。
    static func setLanguageOverride(_ language: AppLanguage?) {
        lock.lock()
        switch language {
        case .none, .some(.system):
            overrideCode = nil
        case .some(let selected):
            overrideCode = selected.rawValue
        }
        cachedEffective = nil
        lock.unlock()
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    /// 单测用：直接按语言码覆盖（传 `nil` 清除）。
    static func setEffectiveLanguageOverride(_ code: String?) {
        lock.lock()
        overrideCode = code.map { normalize($0) }
        cachedEffective = nil
        lock.unlock()
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    /// 清掉生效语言缓存（语言设置 / 系统首选语言变化后调用）。
    static func invalidateCache() {
        lock.lock()
        cachedEffective = nil
        lock.unlock()
    }

    /// 别的进程（`--settings-helper` 子进程）改了 `appLanguage` 偏好后，主进程收到
    /// `settingsChanged(["appLanguage"])` 时调用：清缓存 + 发 `didChangeNotification`（`AppModel.appLanguage` /
    /// 所有观察 AppModel 的视图跟着刷新）。和 `language` setter 的区别：**不写 UserDefaults**（值已经在偏好里了）。
    static func externalChangeNotification() {
        invalidateCache()
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    /// 按当前生效语言取文案：中文返回 `zh`，英文（及其它回退）返回 `en`。
    static func t(_ zh: String, _ en: String) -> String {
        effectiveLanguage == zhHansCode ? zh : en
    }

    /// 指定语言取文案（不依赖全局设置；单测 / 特定场景）。
    static func t(language: AppLanguage, preferredLanguages: [String], _ zh: String, _ en: String) -> String {
        resolve(language: language, preferredLanguages: preferredLanguages) == zhHansCode ? zh : en
    }

    /// 带 `String(format:)` 占位符的文案：`L10n.tf("已选 %d 项", "%d selected", n)`。
    static func tf(_ zh: String, _ en: String, _ args: CVarArg...) -> String {
        String(format: t(zh, en), arguments: args)
    }

    /// 当前是否简体中文（极少数分支要按语言换标点 / 空格时用）。
    static var isChinese: Bool {
        effectiveLanguage == zhHansCode
    }
}
