// store 变体（-D TREQUEST_STORE）：进程守护整块不编译（WatchdogAgent / WatchdogController 都不存在），这个文件整体跳过。
#if !TREQUEST_STORE
import XCTest
@testable import TRequestApp
import TRequestCore

/// 进程守护 App 侧接线：主进程生命周期（写标记 / 手动启动清零 / 守护拉起保留计数 / 正常退出删标记 / 开关）
/// + 源码与打包脚本一致性（direct 带 plist / store 裁剪断言）。
@MainActor
final class WatchdogSupportTests: XCTestCase {
    private var temporaryDirectories: [URL] = []
    private var defaultsSuites: [String] = []

    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func readRepoFile(_ relativePath: String) throws -> String {
        try String(contentsOf: Self.repoRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    override func tearDown() {
        L10n.setLanguageOverride(nil)
        for url in temporaryDirectories { try? FileManager.default.removeItem(at: url) }
        temporaryDirectories.removeAll()
        for suite in defaultsSuites { UserDefaults().removePersistentDomain(forName: suite) }
        defaultsSuites.removeAll()
        super.tearDown()
    }

    private func makeDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-watchdog-app-\(UUID().uuidString)", isDirectory: true)
        temporaryDirectories.append(url)
        return url
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "tRequest.watchdog.app.tests.\(UUID().uuidString)"
        defaultsSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeController(
        directory: URL,
        defaults: UserDefaults,
        arguments: [String] = ["tRequest"]
    ) -> WatchdogController {
        WatchdogController(directory: directory, defaults: defaults, arguments: arguments, installsAtexitHandler: false)
    }

    // MARK: - 源码接线

    func testAgentModeEntryIsFirstAndStoreGuarded() throws {
        let app = try readRepoFile("Sources/TRequestApp/TRequestApp.swift")
        let agentIndex = try XCTUnwrap(app.range(of: "if WatchdogAgent.shouldRun()"))
        let cliIndex = try XCTUnwrap(app.range(of: "CLIEntry.runIfRequested"))
        let selfTestIndex = try XCTUnwrap(app.range(of: "SelfTestEntry.runIfRequested"))
        XCTAssertLessThan(agentIndex.lowerBound, cliIndex.lowerBound, "守护模式必须在 CLI 入口之前拦截")
        XCTAssertLessThan(agentIndex.lowerBound, selfTestIndex.lowerBound, "守护模式必须在 --self-test 之前拦截")
        XCTAssertTrue(app.contains("#if !TREQUEST_STORE\n        // 进程守护（direct 变体）"), "守护入口包在 store 裁剪宏里")
        XCTAssertTrue(app.contains("WatchdogController.shared.applicationDidFinishLaunching()"),
                      "启动时写 running 标记 / 登记 LaunchAgent")
        XCTAssertTrue(app.contains("func applicationWillTerminate(_ notification: Notification)"),
                      "正常退出要删标记 + 注销 agent")
        XCTAssertTrue(app.contains("WatchdogController.shared.applicationWillTerminate()"))
    }

    func testWatchdogSourcesAreStoreGuarded() throws {
        for path in ["Sources/TRequestApp/WatchdogAgent.swift", "Sources/TRequestApp/WatchdogController.swift"] {
            let source = try readRepoFile(path)
            XCTAssertTrue(source.hasPrefix("// store 变体（-D TREQUEST_STORE）"), "\(path) 顶部写明 store 裁剪")
            XCTAssertTrue(source.contains("#if !TREQUEST_STORE\n"), "\(path) 带 #if !TREQUEST_STORE")
            XCTAssertTrue(source.hasSuffix("#endif\n"), "\(path) 以 #endif 收尾")
        }
        // 设置窗（⌘,）已迁到 `--settings-helper` 子进程：设置「进程守护」区在 SettingsView.swift（设置视图）
        // + SettingsWindowModel.swift（开关 / 状态），两处都得是 direct-only（store 整段不编译、不发 setWatchdog）。
        let settingsView = try readRepoFile("Sources/TRequestApp/SettingsView.swift")
        XCTAssertTrue(settingsView.contains("#if !TREQUEST_STORE\n            watchdogSection"), "设置项只给 direct")
        XCTAssertTrue(settingsView.contains("L10n.t(\"进程守护\", \"Process Watchdog\")"))
        XCTAssertTrue(settingsView.contains("L10n.t(\"异常退出后自动重新打开\", \"Reopen automatically after an unexpected exit\")"))
        let settingsModel = try readRepoFile("Sources/TRequestApp/SettingsWindowModel.swift")
        XCTAssertTrue(settingsModel.contains("#if !TREQUEST_STORE\n    /// 「自动检查更新」开关"), "更新区 / setWatchdogEnabled 只在 direct 编译")
        XCTAssertTrue(settingsModel.contains("#if !TREQUEST_STORE\n        self.autoCheckEnabled"))
        let windows = try readRepoFile("Sources/TRequestApp/AppWindows.swift")
        XCTAssertFalse(windows.contains("watchdogSection"), "设置窗内容已不在 AppWindows.swift（主进程不再持有设置窗口）")
    }

    func testCoreWatchdogLogicAndTestsAreStoreGuarded() throws {
        let core = try readRepoFile("Sources/TRequestCore/App/ProcessWatchdog.swift")
        XCTAssertTrue(core.hasPrefix("// store 变体（-D TREQUEST_STORE）"), "Core 守护纯逻辑也要在 store 构建裁剪")
        XCTAssertTrue(core.contains("#if !TREQUEST_STORE\nimport Foundation"))
        XCTAssertTrue(core.hasSuffix("#endif\n"))
        let coreTests = try readRepoFile("Tests/TRequestCoreTests/ProcessWatchdogTests.swift")
        XCTAssertTrue(coreTests.contains("#if !TREQUEST_STORE"))
        // store 包断言（二进制里查不到守护常量）必须同时覆盖 Core 常量与 App 符号
        XCTAssertTrue(AppVariant.supportsProcessWatchdog(for: .direct))
        XCTAssertFalse(AppVariant.supportsProcessWatchdog(for: .store))
    }

    func testEveryAppSourceReferencingWatchdogIsStoreGuarded() throws {
        let appDirectory = Self.repoRoot.appendingPathComponent("Sources/TRequestApp")
        let files = try FileManager.default.contentsOfDirectory(at: appDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        var unguarded: [String] = []
        for url in files {
            let contents = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let references = ["WatchdogAgent", "WatchdogController", "WatchdogAgentRegistration", "SMAppService"]
                .contains { contents.contains($0) }
            if references && !contents.contains("#if !TREQUEST_STORE") {
                unguarded.append(url.lastPathComponent)
            }
        }
        XCTAssertTrue(unguarded.isEmpty, "引用进程守护的 App 源码都必须带 #if !TREQUEST_STORE：\(unguarded)")
    }

    // MARK: - 打包脚本一致性

    func testBuildAppScriptPackagesWatchdogPlistForDirectOnly() throws {
        let script = try readRepoFile("scripts/build-app.sh")
        XCTAssertTrue(script.contains("WATCHDOG_LABEL=\"io.github.gabinlin1990.trequest.watchdog\""))
        XCTAssertTrue(script.contains("Config/${WATCHDOG_LABEL}.plist"))
        XCTAssertTrue(script.contains("mkdir -p \"${CONTENTS_DIR}/Library/LaunchAgents\""))
        XCTAssertTrue(script.contains("${CONTENTS_DIR}/Library/LaunchAgents"), "plist 拷进 bundle 的 Contents/Library/LaunchAgents")
        XCTAssertTrue(script.contains("plutil -lint"))
        XCTAssertTrue(script.contains("direct 变体缺少进程守护 plist"))
        XCTAssertTrue(script.contains("store 变体不应包含 Contents/Library/LaunchAgents"))
        XCTAssertTrue(script.contains("store 变体二进制仍含进程守护符号"))
        XCTAssertTrue(script.contains("TREQUEST_WATCHDOG_AGENT"))
        // plist 必须在 codesign 之前放进去（签名封存 bundle 内容）
        let copyIndex = try XCTUnwrap(script.range(of: "cp \"${WATCHDOG_PLIST_SRC}\""))
        let signIndex = try XCTUnwrap(script.range(of: "codesign --force --sign -"))
        XCTAssertLessThan(copyIndex.lowerBound, signIndex.lowerBound)
    }

    func testMakeReleaseScriptPackagesWatchdogPlistAndAsserts() throws {
        let script = try readRepoFile("scripts/make-release.sh")
        XCTAssertTrue(script.contains("mkdir -p \"${CONTENTS}/Library/LaunchAgents\""))
        XCTAssertTrue(script.contains("Config/${WATCHDOG_LABEL}.plist"))
        XCTAssertTrue(script.contains("direct 产物缺少进程守护 plist"))
        XCTAssertTrue(script.contains("store 产物不应包含 Contents/Library/LaunchAgents"))
        XCTAssertTrue(script.contains("store 产物二进制仍含进程守护符号"))
        XCTAssertTrue(script.contains("TREQUEST_WATCHDOG_AGENT"))
        XCTAssertTrue(script.contains("LaunchAgent plist 的 BundleProgram 不是 Contents/MacOS/${PROJECT_NAME}"))
        let copyIndex = try XCTUnwrap(script.range(of: "cp \"$WATCHDOG_PLIST_SRC\""))
        let signIndex = try XCTUnwrap(script.range(of: "codesign --force --options runtime"))
        XCTAssertLessThan(copyIndex.lowerBound, signIndex.lowerBound, "plist 要在签名之前放进 bundle")
        let ci = try readRepoFile(".github/workflows/ci.yml")
        XCTAssertTrue(ci.contains("Contents/Library/LaunchAgents/io.github.gabinlin1990.trequest.watchdog.plist"))
        XCTAssertTrue(ci.contains("store 变体不应包含进程守护 LaunchAgent plist"))
    }

    // MARK: - 守护模式判定 / 登记门控

    func testAgentShouldRunOnlyWithEnvironmentFlag() {
        XCTAssertTrue(WatchdogAgent.shouldRun(environment: ["TREQUEST_WATCHDOG_AGENT": "1"], arguments: ["tRequest"]))
        XCTAssertFalse(WatchdogAgent.shouldRun(environment: [:], arguments: ["tRequest"]))
        XCTAssertFalse(WatchdogAgent.shouldRun(environment: ["TREQUEST_WATCHDOG_AGENT": "0"], arguments: ["tRequest"]))
        XCTAssertFalse(WatchdogAgent.shouldRun(environment: ["TREQUEST_WATCHDOG_AGENT": "true"], arguments: ["tRequest"]))
        // 守护拉起的主进程即使继承了环境变量也不能再进守护模式（否则不建窗口、不写标记）
        XCTAssertFalse(WatchdogAgent.shouldRun(
            environment: ["TREQUEST_WATCHDOG_AGENT": "1"],
            arguments: ["tRequest", WatchdogConstants.relaunchArgument]
        ))
    }

    func testRelaunchStripsAgentEnvironmentVariable() throws {
        let source = try readRepoFile("Sources/TRequestApp/WatchdogAgent.swift")
        XCTAssertTrue(source.contains("process.environment = ProcessInfo.processInfo.environment.filter"),
                      "open 拉起主进程前必须去掉 TREQUEST_WATCHDOG_AGENT（open 会把调用方环境传给被拉起的 app）")
        XCTAssertTrue(source.contains("$0.key != WatchdogConstants.agentEnvironmentKey"))
    }

    func testRegistrationIsUnsupportedOutsideAppBundle() {
        // 测试 runner 不是 .app（或其 bundle 里没有 LaunchAgents plist）→ 不支持、不调用 SMAppService。
        XCTAssertFalse(WatchdogAgentRegistration.isSupported)
        let defaults = makeDefaults()
        XCTAssertEqual(WatchdogAgentRegistration.ensureRegistered(fingerprint: "0.1.0 (1)|1|2", defaults: defaults), .unsupported)
        WatchdogAgentRegistration.unregisterQuietly(defaults: defaults)
        XCTAssertNil(defaults.string(forKey: WatchdogConstants.registeredFingerprintDefaultsKey))
    }

    func testHandoffDetectionUsesMarkerPidOfAnotherInstance() {
        // 更新交接：新版主进程把自己的 pid 写进标记 → 旧版退出判为交接（不注销 LaunchAgent）。
        let newer = WatchdogRunningMarker(pid: 222, startedAt: 10, version: "0.2.0 (2)")
        XCTAssertTrue(WatchdogPolicy.isHandoffToAnotherInstance(ownPid: 111, marker: newer))
        // 正常退出：标记是自己的（或已被自己删掉 / 没有标记）→ 不算交接 → 注销 agent。
        let own = WatchdogRunningMarker(pid: 111, startedAt: 10, version: "0.1.0 (1)")
        XCTAssertFalse(WatchdogPolicy.isHandoffToAnotherInstance(ownPid: 111, marker: own))
        XCTAssertFalse(WatchdogPolicy.isHandoffToAnotherInstance(ownPid: 111, marker: nil))
        // 守护进程本身与主进程同二进制同路径：退出判断必须走标记 pid（而不是扫「同路径别的进程」）。
        let controller = Self.repoRoot.appendingPathComponent("Sources/TRequestApp/WatchdogController.swift")
        let source = (try? String(contentsOf: controller, encoding: .utf8)) ?? ""
        XCTAssertTrue(source.contains("WatchdogPolicy.isHandoffToAnotherInstance(ownPid: getpid(), marker: remaining)"))
        XCTAssertTrue(source.contains("hintPid: remaining?.pid"))
    }

    // MARK: - 主进程生命周期

    func testLaunchWritesRunningMarker() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let controller = makeController(directory: directory, defaults: defaults)
        XCTAssertTrue(controller.enabled, "默认开启")
        controller.applicationDidFinishLaunching()
        let marker = try XCTUnwrap(WatchdogStore.readMarker(in: directory))
        XCTAssertEqual(marker.pid, getpid())
        XCTAssertEqual(marker.version, WatchdogController.bundleVersion())
        XCTAssertGreaterThan(marker.startedAt, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: WatchdogStore.runningMarkerURL(in: directory).path))
        // 测试环境下不是 .app → 状态显示不支持（不尝试登记）
        XCTAssertEqual(controller.status, .unsupported)
    }

    func testManualLaunchClearsPausedStateAndReportsRecovery() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        try WatchdogStore.writeState(
            WatchdogState(abnormalExits: [1, 2, 3], paused: true, pausedAt: 3, relaunchCount: 2),
            in: directory
        )
        let controller = makeController(directory: directory, defaults: defaults, arguments: ["/Applications/tRequest.app/Contents/MacOS/tRequest"])
        controller.applicationDidFinishLaunching()
        XCTAssertTrue(controller.pausedRecoveredAtLaunch, "手动启动发现上次暂停 → 设置页提示")
        XCTAssertFalse(FileManager.default.fileExists(atPath: WatchdogStore.stateURL(in: directory).path), "手动启动清零状态")
        XCTAssertEqual(WatchdogStore.readState(in: directory), WatchdogState())
    }

    func testWatchdogRelaunchKeepsCrashCounter() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let previous = WatchdogState(abnormalExits: [100, 200], lastRelaunchAt: 200, relaunchCount: 1)
        try WatchdogStore.writeState(previous, in: directory)
        let controller = makeController(
            directory: directory,
            defaults: defaults,
            arguments: ["/Applications/tRequest.app/Contents/MacOS/tRequest", WatchdogConstants.relaunchArgument]
        )
        controller.applicationDidFinishLaunching()
        XCTAssertFalse(controller.pausedRecoveredAtLaunch)
        let kept = WatchdogStore.readState(in: directory)
        XCTAssertEqual(kept.abnormalExits, [100, 200], "守护拉起的实例不能清零崩溃计数（否则崩溃循环保护失效）")
        XCTAssertEqual(kept.relaunchCount, 1)
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, getpid(), "新实例写自己的 running 标记")
    }

    func testDisabledPreferenceSkipsMarkerAndCleansUp() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        WatchdogPreferences.setEnabled(false, defaults: defaults)
        // 上次开着时留下的标记 / 状态
        try WatchdogStore.writeMarker(pid: 99, startedAt: 1, version: "v", in: directory)
        try WatchdogStore.writeState(WatchdogState(abnormalExits: [1], paused: true), in: directory)
        let controller = makeController(directory: directory, defaults: defaults)
        XCTAssertFalse(controller.enabled)
        controller.applicationDidFinishLaunching()
        XCTAssertEqual(controller.status, .disabled)
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, 99,
                       "关着不写自己的标记；别人的标记（pid 99）也不归自己删")
    }

    func testSetEnabledTogglesPreferenceMarkerAndState() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let controller = makeController(directory: directory, defaults: defaults)
        controller.applicationDidFinishLaunching()
        XCTAssertNotNil(WatchdogStore.readMarker(in: directory))

        controller.setEnabled(false)
        XCTAssertFalse(controller.enabled)
        XCTAssertFalse(WatchdogPreferences.isEnabled(defaults: defaults), "写偏好 = 关闭")
        XCTAssertEqual(controller.status, .disabled)
        XCTAssertNil(WatchdogStore.readMarker(in: directory), "关掉守护删自己的标记")
        XCTAssertEqual(WatchdogStore.readState(in: directory), WatchdogState())

        controller.setEnabled(true)
        XCTAssertTrue(controller.enabled)
        XCTAssertTrue(WatchdogPreferences.isEnabled(defaults: defaults))
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, getpid(), "重新打开守护立刻写标记")
        XCTAssertEqual(controller.status, .unsupported, "测试 runner 不是 .app → 状态不支持（不会尝试登记）")
    }

    func testTerminateRemovesOwnMarkerAndClearsCrashState() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let controller = makeController(directory: directory, defaults: defaults)
        controller.applicationDidFinishLaunching()
        XCTAssertNotNil(WatchdogStore.readMarker(in: directory))
        try WatchdogStore.writeState(WatchdogState(abnormalExits: [1, 2]), in: directory)
        controller.applicationWillTerminate()
        XCTAssertNil(WatchdogStore.readMarker(in: directory), "正常退出删标记 → 守护不会拉起")
        XCTAssertFalse(FileManager.default.fileExists(atPath: WatchdogStore.stateURL(in: directory).path),
                       "正常退出清掉崩溃计数 / 暂停状态")
    }

    func testTerminateKeepsMarkerOfNewInstanceDuringUpdateHandoff() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let controller = makeController(directory: directory, defaults: defaults)
        controller.applicationDidFinishLaunching()
        // 模拟更新替换：新版已经启动并把自己的 pid 写进同一个标记文件。
        try WatchdogStore.writeMarker(pid: getpid() + 1, startedAt: Date().timeIntervalSince1970, version: "0.2.0 (2)", in: directory)
        controller.applicationWillTerminate()
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, getpid() + 1,
                       "旧版退出不能删掉新版（另一个 pid）的标记")
    }

    // MARK: - 文案 / 版本

    func testStatusTextsAreBilingual() {
        XCTAssertEqual(WatchdogController.statusText(for: .disabled), "已关闭")
        XCTAssertEqual(WatchdogController.statusText(for: .enabled), "运行中（系统后台已登记）")
        XCTAssertTrue(WatchdogController.statusText(for: .requiresApproval).contains("登录项与扩展"))
        XCTAssertTrue(WatchdogController.statusText(for: .failed("boom")).contains("boom"))
        XCTAssertTrue(WatchdogController.statusText(for: .unsupported).contains("不支持"))

        L10n.setLanguageOverride(.english)
        XCTAssertEqual(WatchdogController.statusText(for: .disabled), "Off")
        XCTAssertEqual(WatchdogController.statusText(for: .enabled), "Active (registered with the system)")
        XCTAssertTrue(WatchdogController.statusText(for: .requiresApproval).contains("System Settings"))
        XCTAssertEqual(WatchdogController.statusText(for: .failed("boom")), "Registration failed: boom")
        XCTAssertTrue(WatchdogController.statusText(for: .unsupported).contains("Not available"))
    }

    func testBundleVersionFormat() {
        XCTAssertEqual(WatchdogController.bundleVersion(bundle: .main), "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"))")
    }

    func testRegistrationFingerprintCoversVersionAndExecutableMetadata() {
        let fingerprint = WatchdogController.registrationFingerprint()
        XCTAssertTrue(fingerprint.hasPrefix(WatchdogController.bundleVersion() + "|"), "指纹以 bundle 版本开头")
        let parts = fingerprint.split(separator: "|", omittingEmptySubsequences: false)
        XCTAssertEqual(parts.count, 3, "指纹 = 版本 | 可执行文件大小 | 修改时间")
        XCTAssertEqual(fingerprint, WatchdogController.registrationFingerprint(), "同一二进制指纹稳定")
        // 登记键用指纹（不是只记版本）：同版本重建二进制也会变 → 重新登记 LaunchAgent
        XCTAssertEqual(WatchdogConstants.registeredFingerprintDefaultsKey, "crashWatchdog.registeredBundleFingerprint")
    }
}
#endif
