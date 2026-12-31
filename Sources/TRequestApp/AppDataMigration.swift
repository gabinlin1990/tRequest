import Foundation
import os
import TRequestCore

/// direct（非沙盒）变体启动时的旧沙盒容器数据迁移接线：纯逻辑在 `TRequestCore.AppDataMigrator`，
/// 这里只负责取真实路径（主目录 / `~/Library/Application Support`）+ 记日志。
///
/// - 只在 direct 变体调用（`TRequestLauncher.main()` 里 `#if !TREQUEST_STORE`）；store 变体本来就住在容器里，不迁。
/// - 失败只记日志（不弹窗、不崩）；`AppDataMigrator` 不写完成标记，下次启动再试。
/// - 幂等：完成后写 `appDataMigration.directFromSandbox.v1 = true`，之后启动直接跳过。
enum AppDataMigration {
    private static let logger = Logger(subsystem: AppVariant.bundleIdentifier, category: "DataMigration")

    /// 非沙盒的 `~/Library/Application Support`（与 `CredentialVault.defaultDirectoryURL` 同源）。
    static var defaultApplicationSupportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
    }

    @discardableResult
    static func runIfNeeded(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        applicationSupportDirectory: URL? = nil,
        defaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) -> AppDataMigrator.Outcome {
        let support = applicationSupportDirectory ?? defaultApplicationSupportDirectory
        let outcome = AppDataMigrator.migrateIfNeeded(
            homeDirectory: homeDirectory,
            applicationSupportDirectory: support,
            defaults: defaults,
            fileManager: fileManager
        )
        switch outcome {
        case .migrated(let preferencesCopied, let vaultFilesCopied):
            logger.notice("direct 变体首次启动：已迁移旧沙盒容器数据（偏好 \(preferencesCopied, privacy: .public) 项，凭证仓库 \(vaultFilesCopied, privacy: .public) 个文件）")
        case .failed(let reason):
            logger.warning("direct 变体迁移旧沙盒容器数据失败（下次启动重试）：\(reason, privacy: .public)")
        case .alreadyDone, .nothingToMigrate:
            break
        }
        return outcome
    }
}
