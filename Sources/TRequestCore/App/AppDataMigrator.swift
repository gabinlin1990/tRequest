import Foundation

/// direct（非沙盒）变体首次启动时，把旧沙盒版（store / 以前的沙盒发布包）留在容器里的本机数据搬到
/// 非沙盒位置——只搬两类，别的一概不搬：
/// 1. **偏好**：`~/Library/Containers/<bundle id>/Data/Library/Preferences/<bundle id>.plist` 里的键值 →
///    当前 `UserDefaults`（`appLanguage` / `recentProjects` / `onboardingSeen` / `cookieJarEnabled` /
///    `editorFontSize` / `showLineNumbers` / `requestTimeoutSeconds` / `networkSettings.v1` /
///    `tRequest.update.*` 等都在里面）。**只补当前还不存在的键**，已有新值不覆盖。
/// 2. **凭证仓库**：容器里的 `Application Support/tRequest/vault/` 下的文件 →
///    `~/Library/Application Support/tRequest/vault/`（只补目标不存在的文件，不覆盖；不搬缓存 / 浏览器数据 / 其他目录）。
///
/// 幂等：完成后在 `UserDefaults` 写 `markerKey = true`，之后启动直接跳过。读旧偏好失败时返回 `.failed`
/// （只警告不崩，不写标记，下次启动再试）。旧容器不存在时也写标记并返回 `.nothingToMigrate`。
public enum AppDataMigrator {
    /// 迁移完成标记（`UserDefaults` 布尔键）。
    public static let markerKey = "appDataMigration.directFromSandbox.v1"

    public enum Outcome: Equatable, Sendable {
        /// 已完成过迁移（或没有可迁数据）→ 本次跳过。
        case alreadyDone
        /// 旧容器存在但没有偏好 / vault 可搬（或都是空的）；已写标记。
        case nothingToMigrate
        /// 搬了数据；已写标记。
        case migrated(preferencesCopied: Int, vaultFilesCopied: Int)
        /// 读取 / 复制失败（已尽量部分完成）；未写标记，下次启动会重试。
        case failed(reason: String)
    }

    /// 执行迁移（幂等）。所有路径 / `UserDefaults` 都可注入，单测用临时目录。
    ///
    /// - Parameters:
    ///   - homeDirectory: 用户主目录（旧容器在 `Library/Containers/...` 下）。
    ///   - applicationSupportDirectory: 非沙盒的 `~/Library/Application Support`。
    ///   - defaults: 当前偏好（非沙盒 direct 就是 `.standard`）。
    ///   - fileManager: 文件管理器（单测可注入）。
    public static func migrateIfNeeded(
        homeDirectory: URL,
        applicationSupportDirectory: URL,
        defaults: UserDefaults,
        fileManager: FileManager = .default
    ) -> Outcome {
        if defaults.bool(forKey: markerKey) {
            return .alreadyDone
        }
        let containerData = homeDirectory.appendingPathComponent(
            AppVariant.sandboxContainerDataRelativePath, isDirectory: true
        )
        guard fileManager.fileExists(atPath: containerData.path) else {
            defaults.set(true, forKey: markerKey)
            return .nothingToMigrate
        }

        let oldPreferences = containerData.appendingPathComponent(AppVariant.sandboxPreferencesRelativePath)
        let oldVault = containerData.appendingPathComponent(AppVariant.sandboxApplicationSupportRelativePath, isDirectory: true)
            .appendingPathComponent("vault", isDirectory: true)
        let newVault = applicationSupportDirectory
            .appendingPathComponent(AppVariant.directApplicationSupportSubdirectory, isDirectory: true)
            .appendingPathComponent("vault", isDirectory: true)

        var issues: [String] = []
        var preferencesCopied = 0
        var vaultFilesCopied = 0

        // 1) 旧偏好 plist → 当前 UserDefaults（只补缺失键）
        if fileManager.fileExists(atPath: oldPreferences.path) {
            do {
                let data = try Data(contentsOf: oldPreferences)
                let parsed = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
                if let dictionary = parsed as? [String: Any] {
                    for (key, value) in dictionary where defaults.object(forKey: key) == nil {
                        defaults.set(value, forKey: key)
                        preferencesCopied += 1
                    }
                } else {
                    issues.append("旧偏好 plist 顶层不是字典")
                }
            } catch {
                issues.append("读取旧偏好失败：\(error.localizedDescription)")
            }
        }

        // 2) 容器 vault → 非沙盒 vault（只补目标不存在的文件）
        if fileManager.fileExists(atPath: oldVault.path) {
            do {
                let copied = try copyMissingFiles(from: oldVault, to: newVault, fileManager: fileManager)
                vaultFilesCopied = copied
            } catch {
                issues.append("迁移凭证 vault 失败：\(error.localizedDescription)")
            }
        }

        if issues.isEmpty {
            defaults.set(true, forKey: markerKey)
            if preferencesCopied == 0 && vaultFilesCopied == 0 {
                return .nothingToMigrate
            }
            return .migrated(preferencesCopied: preferencesCopied, vaultFilesCopied: vaultFilesCopied)
        }
        return .failed(reason: issues.joined(separator: "；"))
    }

    /// 把 `source` 目录树里的普通文件逐个补到 `destination`：目标不存在才复制；符号链接 / 目录只建目录不跟。
    /// 返回复制的文件数。
    private static func copyMissingFiles(from source: URL, to destination: URL, fileManager: FileManager) throws -> Int {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        guard let enumerator = fileManager.enumerator(
            at: source, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }
        ) else {
            return 0
        }
        // 统一解析符号链接再算相对路径（macOS 上 temp 目录是 /var → /private/var 的符号链接，
        // source 与枚举出来的 item 路径前缀可能不一样）
        let sourceResolved = source.resolvingSymlinksInPath().path
        var copied = 0
        for case let item as URL in enumerator {
            let values = try? item.resourceValues(forKeys: Set(keys))
            if values?.isSymbolicLink == true {
                if values?.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            let itemResolved = item.resolvingSymlinksInPath().path
            guard itemResolved.hasPrefix(sourceResolved + "/") else { continue }
            let relative = String(itemResolved.dropFirst(sourceResolved.count + 1))
            guard !relative.isEmpty else { continue }
            let target = destination.appendingPathComponent(relative)
            if values?.isDirectory == true {
                try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            guard values?.isRegularFile == true else { continue }
            if fileManager.fileExists(atPath: target.path) { continue }
            try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fileManager.copyItem(at: item, to: target)
            copied += 1
        }
        return copied
    }
}
