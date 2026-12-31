import Foundation

/// tRequest 的分发变体（单仓库、单可执行目标，靠编译条件 `TREQUEST_STORE` 区分）：
/// - `direct`（默认，无自定义编译条件）：非沙盒直发。保留 AppUpdater 自更新（菜单「检查更新…」/
///   启动自动检查 / 设置「更新」区）；打包用 `Config/tRequest.direct.entitlements`（不含 app-sandbox）；
///   由 `scripts/build-app.sh --variant direct` / `scripts/make-release.sh --variant direct` 产出。
/// - `store`（编译条件 `TREQUEST_STORE`）：App Store 沙盒备选。更新器整块编译期裁剪（`UpdateSupport.swift`
///   与各更新入口都在 `#if !TREQUEST_STORE` 里）；entitlements 用 `tRequest.entitlements`
///   （app-sandbox + network.client + user-selected + bookmarks）；只本地打包（`build/store-release/`），
///   store 变体绝不发布 GitHub / Gitee。
///
/// 两个变体**共用同一个 bundle id**（`io.github.gabinlin1990.trequest`）与同一份 `Config/Info.plist` 版本号，
/// 同机不建议同时安装（偏好 / 容器 / LaunchServices 会互相覆盖）。
/// 非沙盒（direct）的偏好与 `Application Support` 在真实用户目录；沙盒（store / 旧沙盒版）在
/// `~/Library/Containers/<bundle id>/Data/` 里——旧沙盒版用户切到 direct 时由 `AppDataMigrator` 一次性迁移。
public enum AppVariant: String, CaseIterable, Sendable {
    case direct
    case store

    /// 当前编译产物所属变体（`scripts/build-app.sh --variant store` / `scripts/make-release.sh --variant store`
    /// 传 `-Xswiftc -DTREQUEST_STORE` 注入；默认无编译条件 = direct）。
    public static var current: AppVariant {
        #if TREQUEST_STORE
        return .store
        #else
        return .direct
        #endif
    }

    public static var isStore: Bool { current == .store }
    public static var isDirect: Bool { current == .direct }

    /// 更新器（AppUpdater）是否启用：只有 direct 保留自更新；store 版编译期裁剪、不带更新入口。
    public static func updaterEnabled(for variant: AppVariant) -> Bool {
        variant == .direct
    }

    /// 当前编译产物是否启用更新器入口。
    public static var updaterEnabled: Bool { updaterEnabled(for: current) }

    /// 进程守护（主进程异常退出后自动恢复，LaunchAgent + 同二进制 watchdog 模式）是否启用：
    /// 只有 direct 变体保留；store 变体编译期整块裁剪（无守护代码、无 LaunchAgent plist、无设置项）。
    /// 详见 `docs/WATCHDOG.md` 与 `Sources/TRequestApp/TRequestWatchdog.swift`（核心在公共包 AppWatchdog）。
    public static func supportsProcessWatchdog(for variant: AppVariant) -> Bool {
        variant == .direct
    }

    /// 当前编译产物是否启用进程守护。
    public static var supportsProcessWatchdog: Bool { supportsProcessWatchdog(for: current) }

    /// store 变体注入的 Swift 编译条件名（与 scripts/build-app.sh、scripts/make-release.sh、CI 一致）。
    public static let storeCompilationCondition = "TREQUEST_STORE"
    /// 两个变体共用的 bundle id。
    public static let bundleIdentifier = "io.github.gabinlin1990.trequest"
    /// store（及旧沙盒版）entitlements 文件（相对仓库根）。
    public static let storeEntitlementsPath = "tRequest.entitlements"
    /// direct（非沙盒）entitlements 文件（相对仓库根）。
    public static let directEntitlementsPath = "Config/tRequest.direct.entitlements"

    /// 变体对应的 entitlements 文件（相对仓库根）。
    public var entitlementsPath: String {
        switch self {
        case .store: return Self.storeEntitlementsPath
        case .direct: return Self.directEntitlementsPath
        }
    }

    /// 旧沙盒容器里的数据目录（相对用户主目录）：`Library/Containers/<bundle id>/Data`。
    public static let sandboxContainerDataRelativePath = "Library/Containers/\(bundleIdentifier)/Data"
    /// 旧沙盒容器里的偏好 plist（相对 `Data/`）。
    public static let sandboxPreferencesRelativePath = "Library/Preferences/\(bundleIdentifier).plist"
    /// 旧沙盒容器里 tRequest 的应用数据目录（相对 `Data/`）。
    public static let sandboxApplicationSupportRelativePath = "Library/Application Support/tRequest"

    /// 非沙盒（direct）应用数据目录（相对 `~/Library/Application Support`）。
    public static let directApplicationSupportSubdirectory = "tRequest"
}
