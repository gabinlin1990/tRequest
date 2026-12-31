// store 变体（-D TREQUEST_STORE）：进程守护整块不编译（TRequestWatchdog / TRequestWatchdogController 都不存在），
// 这个文件整体跳过。
#if !TREQUEST_STORE
import XCTest
import AppWatchdog
@testable import TRequestApp
import TRequestCore

/// 进程守护迁到公共包 [AppWatchdog](https://github.com/gabinlin1990/AppWatchdog) 之后的 tRequest 侧测试：
/// - tRequest 注入的 `WatchdogConfiguration` 值（label / plist / 环境变量 / 偏好键 / 宽限与上限）与 #91 一致；
/// - `Config/<label>.plist` 与配置、与 AppWatchdog 的 `render-watchdog-plist.sh` 渲染结果一致；
/// - 主进程生命周期（写标记 / 手动启动清零 / 守护拉起保留计数 / 正常退出删标记 / 开关 / 更新交接）；
/// - 设置开关 → 主进程守护状态（包 `WatchdogController` + 注入假 LaunchAgent 服务）→ 设置 helper 的线上形态与文案；
/// - 守护模式入口 / 排除 `--settings-helper` 的进程探测 / 源码与打包脚本（direct 带 plist、store 裁剪、install.sh 一致）。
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
        arguments: [String] = ["tRequest"],
        registration: WatchdogAgentRegistration? = nil
    ) -> TRequestWatchdogController {
        TRequestWatchdogController(
            directory: directory,
            defaults: defaults,
            arguments: arguments,
            installsAtexitHandler: false,
            registration: registration
        )
    }

    /// 假 LaunchAgent 服务（`SMAppService.agent` 的替身）。
    private final class FakeWatchdogService: WatchdogAgentService {
        var status: WatchdogServiceStatus = .notRegistered
        var registerError: Error?
        private(set) var registerCalls = 0
        private(set) var unregisterCalls = 0

        func register() throws {
            registerCalls += 1
            if let registerError { throw registerError }
            status = .enabled
        }

        func unregister() throws {
            unregisterCalls += 1
            status = .notRegistered
        }
    }

    /// 有 .app bundle（含 LaunchAgents plist）+ 假 LaunchAgent 服务的「可登记」控制器：
    /// 包 `WatchdogController` 只在 `registration.isSupported` 时才写标记 / 清状态 / 登记。
    private func makeSupportedController(
        directory: URL,
        defaults: UserDefaults,
        arguments: [String] = ["tRequest"],
        service: FakeWatchdogService = FakeWatchdogService()
    ) throws -> TRequestWatchdogController {
        let registration = try makeFakeAppRegistration(defaults: defaults, service: service)
        return makeController(directory: directory, defaults: defaults, arguments: arguments, registration: registration)
    }

    /// 造一个「有 LaunchAgents plist 的 .app bundle」目录 + 注入假服务的登记器。
    private func makeFakeAppRegistration(
        defaults: UserDefaults,
        service: FakeWatchdogService
    ) throws -> WatchdogAgentRegistration {
        let appURL = makeDirectory().appendingPathComponent("tRequest.app", isDirectory: true)
        let plistURL = appURL.appendingPathComponent(TRequestWatchdog.configuration.plistRelativePathInBundle)
        try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: plistURL)
        return WatchdogAgentRegistration(
            configuration: TRequestWatchdog.configuration,
            defaults: defaults,
            bundleURL: appURL,
            serviceFactory: { _ in service }
        )
    }

    // MARK: - 配置值（与 #91 等价）

    func testConfigurationMatchesLegacyConstants() {
        let configuration = TRequestWatchdog.configuration
        XCTAssertEqual(configuration.bundleIdentifier, "io.github.gabinlin1990.trequest")
        XCTAssertEqual(configuration.executableName, "tRequest")
        XCTAssertEqual(configuration.applicationSupportSubdirectory, "tRequest", "沿用旧目录名，旧数据 / 标记 / 偏好全部复用")
        // 派生
        XCTAssertEqual(TRequestWatchdog.label, "io.github.gabinlin1990.trequest.watchdog")
        XCTAssertEqual(TRequestWatchdog.plistName, "io.github.gabinlin1990.trequest.watchdog.plist")
        XCTAssertEqual(TRequestWatchdog.plistRelativePathInBundle,
                       "Contents/Library/LaunchAgents/io.github.gabinlin1990.trequest.watchdog.plist")
        XCTAssertEqual(TRequestWatchdog.plistSourcePath, "Config/io.github.gabinlin1990.trequest.watchdog.plist")
        XCTAssertEqual(TRequestWatchdog.bundleProgramRelativePath, "Contents/MacOS/tRequest")
        XCTAssertEqual(TRequestWatchdog.agentEnvironmentKey, "TREQUEST_WATCHDOG_AGENT")
        XCTAssertEqual(TRequestWatchdog.agentEnvironmentValue, "1")
        XCTAssertEqual(TRequestWatchdog.relaunchArgument, "--watchdog-relaunch")
        // 偏好键与 #91 / install.sh 一致（缺键默认开、登记指纹键）
        XCTAssertEqual(TRequestWatchdog.enabledDefaultsKey, "crashWatchdogEnabled")
        XCTAssertEqual(TRequestWatchdog.registeredFingerprintDefaultsKey, "crashWatchdog.registeredBundleFingerprint")
        XCTAssertEqual(WatchdogConfiguration.defaultEnabledDefaultsKey, "crashWatchdogEnabled")
        XCTAssertEqual(WatchdogConfiguration.defaultRegisteredFingerprintDefaultsKey,
                       "crashWatchdog.registeredBundleFingerprint")
        XCTAssertEqual(WatchdogConfiguration.defaultRelaunchArgument, "--watchdog-relaunch")
        XCTAssertEqual(WatchdogConfiguration.defaultAgentEnvironmentValue, "1")
    }

    func testConfigurationKeepsLegacyCadence() {
        let configuration = TRequestWatchdog.configuration
        XCTAssertEqual(configuration.tickInterval, 1.0)
        XCTAssertEqual(configuration.crashWindow, 60.0)
        XCTAssertEqual(configuration.maxAbnormalExits, 3)
        XCTAssertEqual(configuration.effectiveMaxAbnormalExits, 3)
        // #91 行为：恒定 3 秒宽限期（`backoffSequence: []` → 有效序列 = [relaunchGrace]）
        XCTAssertEqual(configuration.relaunchGrace, 3.0)
        XCTAssertEqual(configuration.backoffSequence, [])
        XCTAssertEqual(configuration.effectiveBackoffSequence, [3.0])
        for prior in [0, 1, 2, 10] {
            XCTAssertEqual(configuration.relaunchWait(priorAbnormalExits: prior), 3.0,
                           "恒定宽限期：第 \(prior) 次异常退出也等 3 秒（不启用 2/5/10/30 退避）")
        }
    }

    func testDefaultDirectoryMatchesLegacyPath() {
        let base = URL(fileURLWithPath: "/tmp/trequest-watchdog-base", isDirectory: true)
        let directory = WatchdogStore.defaultDirectory(configuration: TRequestWatchdog.configuration,
                                                       applicationSupportDirectory: base)
        XCTAssertEqual(directory.path, "/tmp/trequest-watchdog-base/tRequest/watchdog")
        XCTAssertEqual(WatchdogStore.directoryName, "watchdog")
        XCTAssertEqual(WatchdogStore.runningMarkerURL(in: directory).lastPathComponent, "running.json")
        XCTAssertEqual(WatchdogStore.stateURL(in: directory).lastPathComponent, "state.json")
    }

    func testPackagePolicyWithConfigurationKeepsLegacySemantics() {
        let configuration = TRequestWatchdog.configuration
        let marker = WatchdogRunningMarker(pid: 42, startedAt: 1_000, version: "0.1.0 (1)")
        // 主进程在跑 → idle
        XCTAssertEqual(WatchdogPolicy.evaluate(now: 1_100, mainRunning: true, marker: marker,
                                               state: WatchdogState(), absentSince: nil,
                                               configuration: configuration).action, .idle)
        // 没有标记（正常退出）→ idle
        XCTAssertEqual(WatchdogPolicy.evaluate(now: 1_100, mainRunning: false, marker: nil,
                                               state: WatchdogState(), absentSince: nil,
                                               configuration: configuration).action, .idle)
        // 标记残留：刚发现 → wait；满 3 秒 → relaunch
        var absentSince: Double?
        let first = WatchdogPolicy.evaluate(now: 1_100, mainRunning: false, marker: marker,
                                            state: WatchdogState(), absentSince: absentSince,
                                            configuration: configuration)
        XCTAssertEqual(first.action, .wait)
        absentSince = first.absentSince
        let during = WatchdogPolicy.evaluate(now: 1_100 + 3.0 - 0.1, mainRunning: false, marker: marker,
                                             state: WatchdogState(), absentSince: absentSince,
                                             configuration: configuration)
        XCTAssertEqual(during.action, .wait, "3 秒宽限期未满不拉起")
        let relaunch = WatchdogPolicy.evaluate(now: 1_100 + 3.0, mainRunning: false, marker: marker,
                                               state: WatchdogState(), absentSince: during.absentSince,
                                               configuration: configuration)
        XCTAssertEqual(relaunch.action, .relaunch)
        XCTAssertTrue(relaunch.removeMarker)
        XCTAssertEqual(relaunch.state.relaunchCount, 1)
        // 60 秒内第 3 次异常退出 → pause（宽限期起点已在之前的 tick 记下：absentSince 非 nil）
        let state = WatchdogState(abnormalExits: [1_000, 1_030], relaunchCount: 2)
        let third = WatchdogPolicy.evaluate(now: 1_060, mainRunning: false, marker: marker,
                                            state: state, absentSince: 1_000, configuration: configuration)
        XCTAssertEqual(third.action, .pause)
        XCTAssertTrue(third.state.paused)
        // 已暂停 → idle
        XCTAssertEqual(WatchdogPolicy.evaluate(now: 1_200, mainRunning: false, marker: marker,
                                               state: third.state, absentSince: 1_000,
                                               configuration: configuration).action, .idle)
        // 窗口外的旧异常退出不计入
        let stale = WatchdogState(abnormalExits: [1_000, 1_000], relaunchCount: 1)
        let recovered = WatchdogPolicy.evaluate(now: 1_100, mainRunning: false, marker: marker,
                                                state: stale, absentSince: 1_000, configuration: configuration)
        XCTAssertEqual(recovered.action, .relaunch, "60 秒窗口外的旧记录不计入崩溃循环")
        XCTAssertEqual(recovered.state.abnormalExits, [1_100], "窗口外的旧记录被丢弃，只记这一次")
        XCTAssertEqual(recovered.state.relaunchCount, 2)
    }

    func testHandoffDetectionUsesMarkerPidOfAnotherInstance() {
        let newer = WatchdogRunningMarker(pid: 222, startedAt: 10, version: "0.2.0 (2)")
        XCTAssertTrue(WatchdogPolicy.isHandoffToAnotherInstance(ownPid: 111, marker: newer))
        let own = WatchdogRunningMarker(pid: 111, startedAt: 10, version: "0.1.0 (1)")
        XCTAssertFalse(WatchdogPolicy.isHandoffToAnotherInstance(ownPid: 111, marker: own))
        XCTAssertFalse(WatchdogPolicy.isHandoffToAnotherInstance(ownPid: 111, marker: nil))
    }

    func testStoreMarkerOwnershipAndStateRoundTrip() throws {
        let directory = makeDirectory()
        try WatchdogStore.writeMarker(pid: 42, startedAt: 100, version: "0.1.0 (1)", in: directory)
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, 42)
        XCTAssertFalse(WatchdogStore.removeMarkerIfOwned(by: 7, in: directory), "别人的标记不删")
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, 42)
        XCTAssertTrue(WatchdogStore.removeMarkerIfOwned(by: 42, in: directory))
        XCTAssertNil(WatchdogStore.readMarker(in: directory))
        try WatchdogStore.writeState(WatchdogState(abnormalExits: [1, 2], paused: true, pausedAt: 2), in: directory)
        XCTAssertTrue(WatchdogStore.readState(in: directory).paused)
        WatchdogStore.clearState(in: directory)
        XCTAssertEqual(WatchdogStore.readState(in: directory), WatchdogState())
    }

    // MARK: - 打包：Config plist 与 AppWatchdog 渲染一致

    func testConfigPlistMatchesConfigurationAndPackageDefaults() throws {
        let plistPath = Self.repoRoot.appendingPathComponent(TRequestWatchdog.plistSourcePath).path
        let data = try Data(contentsOf: URL(fileURLWithPath: plistPath))
        let plist = try XCTUnwrap(NSDictionary(contentsOf: URL(fileURLWithPath: plistPath)) as? [String: Any])
        XCTAssertEqual(plist["Label"] as? String, TRequestWatchdog.label)
        XCTAssertEqual(plist["BundleProgram"] as? String, TRequestWatchdog.bundleProgramRelativePath)
        XCTAssertEqual(plist["BundleProgram"] as? String, "Contents/MacOS/tRequest")
        let environment = try XCTUnwrap(plist["EnvironmentVariables"] as? [String: String])
        XCTAssertEqual(environment, [TRequestWatchdog.agentEnvironmentKey: TRequestWatchdog.agentEnvironmentValue],
                       "EnvironmentVariables 只有守护入口这一项，键值与配置一致")
        XCTAssertEqual(environment, ["TREQUEST_WATCHDOG_AGENT": "1"])
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(plist["KeepAlive"] as? Bool, true)
        XCTAssertEqual(plist["ThrottleInterval"] as? Int, 10)
        XCTAssertEqual(plist["LimitLoadToSessionType"] as? String, "Aqua")
        XCTAssertEqual(plist["ProcessType"] as? String, "Background")
        XCTAssertNil(plist["ProgramArguments"], "用 BundleProgram（同二进制 + 环境变量进守护模式），不是 ProgramArguments")
        XCTAssertFalse(data.isEmpty)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(TRequestWatchdog.label))
    }

    func testConfigPlistIsRenderedByAppWatchdogScript() throws {
        // 包检出目录（`swift package resolve` / `swift build` 后存在）；没有就跳过（例如离线预构建环境）。
        let script = Self.repoRoot.appendingPathComponent(".build/checkouts/AppWatchdog/Scripts/render-watchdog-plist.sh")
        guard FileManager.default.fileExists(atPath: script.path) else {
            throw XCTSkip("没有 .build/checkouts/AppWatchdog（依赖尚未解析），跳过渲染一致性检查")
        }
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-rendered-watchdog-\(UUID().uuidString).plist")
        addTeardownBlock { try? FileManager.default.removeItem(at: output) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            script.path,
            "--bundle-id", TRequestWatchdog.configuration.bundleIdentifier,
            "--executable", TRequestWatchdog.configuration.executableName,
            "--output", output.path
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0,
                       "render-watchdog-plist.sh 失败：\(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))")
        let rendered = try Data(contentsOf: output)
        let committed = try Data(contentsOf: Self.repoRoot.appendingPathComponent(TRequestWatchdog.plistSourcePath))
        XCTAssertEqual(rendered, committed,
                       "Config/\(TRequestWatchdog.plistName) 必须等于 AppWatchdog 的 render-watchdog-plist.sh 渲染结果")
    }

    // MARK: - 源码接线

    func testAgentModeEntryIsFirstAndStoreGuarded() throws {
        let app = try readRepoFile("Sources/TRequestApp/TRequestApp.swift")
        let agentIndex = try XCTUnwrap(app.range(of: "if TRequestWatchdog.agentShouldRun()"))
        let cliIndex = try XCTUnwrap(app.range(of: "CLIEntry.runIfRequested"))
        let selfTestIndex = try XCTUnwrap(app.range(of: "SelfTestEntry.runIfRequested"))
        XCTAssertLessThan(agentIndex.lowerBound, cliIndex.lowerBound, "守护模式必须在 CLI 入口之前拦截")
        XCTAssertLessThan(agentIndex.lowerBound, selfTestIndex.lowerBound, "守护模式必须在 --self-test 之前拦截")
        XCTAssertTrue(app.contains("#if !TREQUEST_STORE\n        // 进程守护（direct 变体）"), "守护入口包在 store 裁剪宏里")
        XCTAssertTrue(app.contains("TRequestWatchdog.runAgentAndExit()"))
        XCTAssertTrue(app.contains("TRequestWatchdogController.shared.writeRunningMarkerBeforeFirstFrame()"),
                      "启动关键路径只写 running 标记（SMAppService 登记延后到首帧之后）")
        XCTAssertTrue(app.contains("TRequestWatchdogController.shared.finishLaunchingRegistration()"),
                      "首帧之后跑完整启动（清崩溃状态 + 登记 / 刷新 LaunchAgent）")
        XCTAssertTrue(app.contains("func applicationWillTerminate(_ notification: Notification)"),
                      "正常退出要删标记 + 注销 agent")
        XCTAssertTrue(app.contains("TRequestWatchdogController.shared.applicationWillTerminate()"))
        // 守护入口在 helper 之后（helper 是独立进程，不能被当成守护）
        let helperIndex = try XCTUnwrap(app.range(of: "if SettingsHelper.shouldRun()"))
        XCTAssertLessThan(helperIndex.lowerBound, agentIndex.lowerBound)
    }

    func testWatchdogSourcesAreStoreGuarded() throws {
        for path in [
            "Sources/TRequestApp/TRequestWatchdog.swift",
            "Sources/TRequestApp/TRequestWatchdogController.swift",
            "Sources/TRequestApp/TRequestWatchdogProbe.swift"
        ] {
            let source = try readRepoFile(path)
            XCTAssertTrue(source.hasPrefix("// store 变体（-D TREQUEST_STORE）"), "\(path) 顶部写明 store 裁剪")
            XCTAssertTrue(source.contains("#if !TREQUEST_STORE\n"), "\(path) 带 #if !TREQUEST_STORE")
            XCTAssertTrue(source.hasSuffix("#endif\n"), "\(path) 以 #endif 收尾")
        }
        // 旧内嵌实现已删除（改由 AppWatchdog 包提供）
        for removed in [
            "Sources/TRequestCore/App/ProcessWatchdog.swift",
            "Sources/TRequestApp/WatchdogAgent.swift",
            "Sources/TRequestApp/WatchdogController.swift"
        ] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: Self.repoRoot.appendingPathComponent(removed).path),
                           "\(removed) 已迁到 AppWatchdog 包，不应再留在仓库里")
        }
        // 设置窗（⌘,）跑在 `--settings-helper` 子进程里：设置「进程守护」区在 SettingsView.swift（设置视图）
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
            let references = ["TRequestWatchdog", "WatchdogController", "WatchdogAgent", "SMAppService"]
                .contains { contents.contains($0) }
            if references && !contents.contains("#if !TREQUEST_STORE") {
                unguarded.append(url.lastPathComponent)
            }
        }
        XCTAssertTrue(unguarded.isEmpty, "引用进程守护的 App 源码都必须带 #if !TREQUEST_STORE：\(unguarded)")
    }

    func testWatchdogProbeWiringUsesHelperFilter() throws {
        let source = try readRepoFile("Sources/TRequestApp/TRequestWatchdog.swift")
        XCTAssertTrue(source.contains("TRequestWatchdogProbe.isMainProcessRunning"),
                      "守护循环 / 主进程退出判断用排除 settings-helper 的探测")
        XCTAssertTrue(source.contains("helperFlag: SettingsHelperProtocol.flag"))
        XCTAssertTrue(source.contains("WatchdogAgent(configuration: configuration).makeLoop(hooks: hooks)"))
        XCTAssertTrue(source.contains("relaunchGrace: 3.0"))
        XCTAssertTrue(source.contains("backoffSequence: []"))
        XCTAssertTrue(source.contains("applicationSupportSubdirectory: AppVariant.directApplicationSupportSubdirectory"))
        let controller = try readRepoFile("Sources/TRequestApp/TRequestWatchdogController.swift")
        XCTAssertTrue(controller.contains("configuration: TRequestWatchdog.configuration"))
        XCTAssertTrue(controller.contains("probe: TRequestWatchdog.probe"))
        // 更新器 0.2.0：替换前停守护 + 失败回滚后刷新注册状态
        let updater = try readRepoFile("Sources/TRequestApp/UpdateSupport.swift")
        XCTAssertTrue(updater.contains("configuration.preparesWatchdogForReplacement = true"))
        XCTAssertTrue(updater.contains("configuration.restoreWatchdogAfterFailedReplacement"))
        XCTAssertTrue(updater.contains("TRequestWatchdogController.shared.refreshRegistrationStatus()"))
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
        // plist 必须由 AppWatchdog 包的渲染脚本校验（与 Config 源文件一致）
        XCTAssertTrue(script.contains(".build/checkouts/AppWatchdog/Scripts/render-watchdog-plist.sh"))
        XCTAssertTrue(script.contains("render-watchdog-plist.sh 渲染结果不一致"))
        // 断言 plist 字段与 AppWatchdog 包默认一致
        XCTAssertTrue(script.contains("Print :EnvironmentVariables:TREQUEST_WATCHDOG_AGENT"))
        XCTAssertTrue(script.contains("ThrottleInterval=10"))
        XCTAssertTrue(script.contains("LimitLoadToSessionType=Aqua"))
        XCTAssertTrue(script.contains("ProcessType=Background"))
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
        XCTAssertTrue(script.contains(".build/checkouts/AppWatchdog/Scripts/render-watchdog-plist.sh"))
        XCTAssertTrue(script.contains("render-watchdog-plist.sh 渲染结果不一致"))
        XCTAssertTrue(script.contains("Print :EnvironmentVariables:TREQUEST_WATCHDOG_AGENT"))
        XCTAssertTrue(script.contains("ThrottleInterval=10"))
        XCTAssertTrue(script.contains("LimitLoadToSessionType=Aqua"))
        let copyIndex = try XCTUnwrap(script.range(of: "cp \"$WATCHDOG_PLIST_SRC\""))
        let signIndex = try XCTUnwrap(script.range(of: "codesign --force --options runtime"))
        XCTAssertLessThan(copyIndex.lowerBound, signIndex.lowerBound, "plist 要在签名之前放进 bundle")
        let ci = try readRepoFile(".github/workflows/ci.yml")
        XCTAssertTrue(ci.contains("Contents/Library/LaunchAgents/io.github.gabinlin1990.trequest.watchdog.plist"))
        XCTAssertTrue(ci.contains("store 变体不应包含进程守护 LaunchAgent plist"))
    }

    func testInstallScriptWatchdogConstantsMatchConfiguration() throws {
        let template = try readRepoFile("scripts/install.sh")
        XCTAssertTrue(template.contains("WATCHDOG_LABEL=\"\(TRequestWatchdog.label)\""),
                      "install.sh 的 WATCHDOG_LABEL 要与 AppWatchdog 配置派生 label 一致")
        XCTAssertEqual(TRequestWatchdog.label, "io.github.gabinlin1990.trequest.watchdog")
        XCTAssertTrue(template.contains("Library/Application Support/\(TRequestWatchdog.configuration.applicationSupportSubdirectory)/watchdog/running.json"),
                      "install.sh 清的 running 标记路径要与配置目录一致")
        XCTAssertTrue(template.contains("launchctl bootout \"gui/${uid}/${WATCHDOG_LABEL}\" >/dev/null 2>&1 || true"),
                      "bootout 失败 / 未登记不能中断安装")
        XCTAssertFalse(template.contains("watchdog/state.json"), "install.sh 不碰 state.json")
    }

    // MARK: - 守护模式判定 / 登记门控

    func testAgentShouldRunOnlyWithEnvironmentFlag() {
        XCTAssertTrue(TRequestWatchdog.agentShouldRun(environment: ["TREQUEST_WATCHDOG_AGENT": "1"], arguments: ["tRequest"]))
        XCTAssertFalse(TRequestWatchdog.agentShouldRun(environment: [:], arguments: ["tRequest"]))
        XCTAssertFalse(TRequestWatchdog.agentShouldRun(environment: ["TREQUEST_WATCHDOG_AGENT": "0"], arguments: ["tRequest"]))
        XCTAssertFalse(TRequestWatchdog.agentShouldRun(environment: ["TREQUEST_WATCHDOG_AGENT": "true"], arguments: ["tRequest"]))
        // 守护拉起的主进程即使继承了环境变量也不能再进守护模式（否则不建窗口、不写标记）
        XCTAssertFalse(TRequestWatchdog.agentShouldRun(
            environment: ["TREQUEST_WATCHDOG_AGENT": "1"],
            arguments: ["tRequest", TRequestWatchdog.relaunchArgument]
        ))
    }

    func testRegistrationIsUnsupportedOutsideAppBundle() {
        // 测试 runner 不是 .app（或其 bundle 里没有 LaunchAgents plist）→ 不支持、不调用 SMAppService。
        let registration = WatchdogAgentRegistration(configuration: TRequestWatchdog.configuration)
        XCTAssertFalse(registration.isSupported)
        let defaults = makeDefaults()
        XCTAssertEqual(registration.ensureRegistered(fingerprint: "0.1.0 (1)|1|2"), .unsupported)
        registration.unregisterQuietly()
        XCTAssertNil(defaults.string(forKey: TRequestWatchdog.registeredFingerprintDefaultsKey))
    }

    // MARK: - 主进程生命周期（包 WatchdogController）

    func testLaunchWritesRunningMarker() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let controller = try makeSupportedController(directory: directory, defaults: defaults)
        XCTAssertTrue(controller.enabled, "默认开启")
        controller.applicationDidFinishLaunching()
        let marker = try XCTUnwrap(WatchdogStore.readMarker(in: directory))
        XCTAssertEqual(marker.pid, getpid())
        XCTAssertEqual(marker.version, AppWatchdog.WatchdogController.bundleVersion())
        XCTAssertGreaterThan(marker.startedAt, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: WatchdogStore.runningMarkerURL(in: directory).path))
        XCTAssertEqual(controller.status, .enabled)
        XCTAssertEqual(controller.wireStatus, .enabled)
    }

    func testUnsupportedBundleDoesNotWriteMarkerOrRegister() throws {
        // 包 WatchdogController 的口径：不是「带 LaunchAgents plist 的 .app」→ 不支持，不写标记、不登记
        //（测试 runner 不是 .app；打包后的 direct .app 才走上面的正常路径）。
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let controller = makeController(directory: directory, defaults: defaults)
        controller.applicationDidFinishLaunching()
        XCTAssertNil(WatchdogStore.readMarker(in: directory))
        XCTAssertEqual(controller.status, .unsupported)
        XCTAssertEqual(controller.wireStatus, .unsupported)
        XCTAssertTrue(controller.statusText.contains("不支持"))
    }

    func testManualLaunchClearsPausedStateAndReportsRecovery() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        try WatchdogStore.writeState(
            WatchdogState(abnormalExits: [1, 2, 3], paused: true, pausedAt: 3, relaunchCount: 2),
            in: directory
        )
        let controller = try makeSupportedController(
            directory: directory,
            defaults: defaults,
            arguments: ["/Applications/tRequest.app/Contents/MacOS/tRequest"]
        )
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
        let controller = try makeSupportedController(
            directory: directory,
            defaults: defaults,
            arguments: ["/Applications/tRequest.app/Contents/MacOS/tRequest", TRequestWatchdog.relaunchArgument]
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
        WatchdogPreferences.setEnabled(false, configuration: TRequestWatchdog.configuration, defaults: defaults)
        // 上次开着时留下的标记 / 状态
        try WatchdogStore.writeMarker(pid: 99, startedAt: 1, version: "v", in: directory)
        try WatchdogStore.writeState(WatchdogState(abnormalExits: [1], paused: true), in: directory)
        let controller = try makeSupportedController(directory: directory, defaults: defaults)
        XCTAssertFalse(controller.enabled, "偏好键 crashWatchdogEnabled=false → 关")
        controller.applicationDidFinishLaunching()
        XCTAssertEqual(controller.status, .disabled)
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, 99,
                       "关着不写自己的标记；别人的标记（pid 99）也不归自己删")
    }

    func testSetEnabledTogglesPreferenceMarkerAndState() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let service = FakeWatchdogService()
        let controller = try makeSupportedController(directory: directory, defaults: defaults, service: service)
        controller.applicationDidFinishLaunching()
        XCTAssertNotNil(WatchdogStore.readMarker(in: directory))
        XCTAssertEqual(controller.status, .enabled)

        controller.setEnabled(false)
        XCTAssertFalse(controller.enabled)
        XCTAssertFalse(WatchdogPreferences.isEnabled(configuration: TRequestWatchdog.configuration, defaults: defaults),
                       "写偏好 = 关闭")
        XCTAssertEqual(controller.status, .disabled)
        XCTAssertEqual(controller.wireStatus, .disabled)
        XCTAssertEqual(service.unregisterCalls, 1, "关掉守护注销 LaunchAgent")
        XCTAssertNil(WatchdogStore.readMarker(in: directory), "关掉守护删自己的标记")
        XCTAssertEqual(WatchdogStore.readState(in: directory), WatchdogState())

        controller.setEnabled(true)
        XCTAssertTrue(controller.enabled)
        XCTAssertTrue(WatchdogPreferences.isEnabled(configuration: TRequestWatchdog.configuration, defaults: defaults))
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, getpid(), "重新打开守护立刻写标记")
        XCTAssertEqual(controller.status, .enabled)
        XCTAssertEqual(service.registerCalls, 2)
    }

    func testTerminateRemovesOwnMarkerAndClearsCrashState() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let controller = try makeSupportedController(directory: directory, defaults: defaults)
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
        let controller = try makeSupportedController(directory: directory, defaults: defaults)
        controller.applicationDidFinishLaunching()
        // 模拟更新替换：新版已经启动并把自己的 pid 写进同一个标记文件。
        try WatchdogStore.writeMarker(pid: getpid() + 1, startedAt: Date().timeIntervalSince1970,
                                      version: "0.2.0 (2)", in: directory)
        controller.applicationWillTerminate()
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, getpid() + 1,
                       "旧版退出不能删掉新版（另一个 pid）的标记")
    }

    // MARK: - 登记与状态映射（注入假 LaunchAgent 服务）

    func testLaunchRegistersAgentAndMapsEnabledStatus() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let service = FakeWatchdogService()
        let registration = try makeFakeAppRegistration(defaults: defaults, service: service)
        let controller = makeController(directory: directory, defaults: defaults, registration: registration)
        XCTAssertEqual(controller.status, .notRegistered, "登记前：开关开但还没登记")

        controller.applicationDidFinishLaunching()
        XCTAssertEqual(service.registerCalls, 1, "启动时登记 LaunchAgent")
        XCTAssertEqual(controller.status, .enabled)
        XCTAssertEqual(controller.wireStatus, .enabled)
        XCTAssertEqual(controller.wireStatusDetail, nil)
        XCTAssertEqual(controller.statusText, "运行中（系统后台已登记）")
        XCTAssertEqual(defaults.string(forKey: TRequestWatchdog.registeredFingerprintDefaultsKey),
                       AppWatchdog.WatchdogController.registrationFingerprint(bundle: .main),
                       "登记指纹 = 版本 + 可执行文件大小 + 修改时间")

        // 再刷新一次：指纹没变 → 不重复登记
        controller.refreshRegistrationStatus()
        XCTAssertEqual(service.registerCalls, 1)
        XCTAssertEqual(controller.status, .enabled)

        // 切关：注销 + 删标记 + 状态 disabled
        controller.setEnabled(false)
        XCTAssertEqual(service.unregisterCalls, 1)
        XCTAssertEqual(controller.status, .disabled)
        XCTAssertNil(defaults.string(forKey: TRequestWatchdog.registeredFingerprintDefaultsKey))

        // 再打开：重新登记 + 写标记
        controller.setEnabled(true)
        XCTAssertEqual(service.registerCalls, 2)
        XCTAssertEqual(controller.status, .enabled)
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, getpid())
    }

    func testFingerprintChangeTriggersUnregisterAndReregister() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let service = FakeWatchdogService()
        service.status = .enabled
        defaults.set("old-fingerprint|1|1", forKey: TRequestWatchdog.registeredFingerprintDefaultsKey)
        let registration = try makeFakeAppRegistration(defaults: defaults, service: service)
        let controller = makeController(directory: directory, defaults: defaults, registration: registration)
        controller.applicationDidFinishLaunching()
        XCTAssertEqual(service.unregisterCalls, 1, "指纹变了 → 先注销旧登记再登记（更新 / 重建后 launchd 指着旧二进制的问题）")
        XCTAssertEqual(service.registerCalls, 1)
        XCTAssertEqual(controller.status, .enabled)
    }

    func testRegistrationAlreadyRegisteredSkipsRegister() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let service = FakeWatchdogService()
        service.status = .enabled
        defaults.set(AppWatchdog.WatchdogController.registrationFingerprint(bundle: .main),
                     forKey: TRequestWatchdog.registeredFingerprintDefaultsKey)
        let registration = try makeFakeAppRegistration(defaults: defaults, service: service)
        let controller = makeController(directory: directory, defaults: defaults, registration: registration)
        controller.applicationDidFinishLaunching()
        XCTAssertEqual(service.registerCalls, 0, "已登记且指纹一致 → 不重复登记")
        XCTAssertEqual(controller.status, .enabled)
    }

    func testRegistrationFailureMapsToFailedStatusAndDetail() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let service = FakeWatchdogService()
        service.registerError = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "boom"])
        let registration = try makeFakeAppRegistration(defaults: defaults, service: service)
        let controller = makeController(directory: directory, defaults: defaults, registration: registration)
        controller.applicationDidFinishLaunching()
        XCTAssertEqual(controller.status, .failed("boom"))
        XCTAssertEqual(controller.wireStatus, .failed)
        XCTAssertEqual(controller.wireStatusDetail, "boom")
        XCTAssertEqual(controller.statusText, "登记失败：boom")
        XCTAssertNil(defaults.string(forKey: TRequestWatchdog.registeredFingerprintDefaultsKey), "失败不记指纹")
    }

    func testRegistrationRequiresApprovalMapsStatus() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let service = FakeWatchdogService()
        service.status = .requiresApproval
        let registration = try makeFakeAppRegistration(defaults: defaults, service: service)
        let controller = makeController(directory: directory, defaults: defaults, registration: registration)
        controller.applicationDidFinishLaunching()
        XCTAssertEqual(service.registerCalls, 0, "系统里关了后台运行 → 不尝试登记")
        XCTAssertEqual(controller.status, .requiresApproval)
        XCTAssertTrue(controller.wireStatus.rawValue == "requiresApproval")
        XCTAssertTrue(controller.statusText.contains("登录项与扩展"))
    }

    // MARK: - 启动两段：关键路径只写 running 标记，SMAppService 登记延后到首帧之后

    func testEarlyLaunchWritesRunningMarkerWithoutRegistering() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let service = FakeWatchdogService()
        let controller = try makeSupportedController(directory: directory, defaults: defaults, service: service)
        XCTAssertTrue(controller.writeRunningMarkerBeforeFirstFrame())
        let marker = try XCTUnwrap(WatchdogStore.readMarker(in: directory))
        XCTAssertEqual(marker.pid, getpid())
        XCTAssertEqual(marker.version, AppWatchdog.WatchdogController.bundleVersion())
        XCTAssertGreaterThan(marker.startedAt, 0)
        XCTAssertEqual(service.registerCalls, 0, "启动关键路径不碰 SMAppService（同步 XPC 延后）")
        XCTAssertEqual(service.unregisterCalls, 0)
        XCTAssertEqual(controller.status, .notRegistered, "登记 / 状态刷新还没跑（等延后的第二段）")
    }

    func testEarlyLaunchSkipsMarkerWhenDisabled() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        WatchdogPreferences.setEnabled(false, configuration: TRequestWatchdog.configuration, defaults: defaults)
        let service = FakeWatchdogService()
        let controller = try makeSupportedController(directory: directory, defaults: defaults, service: service)
        XCTAssertFalse(controller.writeRunningMarkerBeforeFirstFrame(), "开关关 → 不写标记")
        XCTAssertNil(WatchdogStore.readMarker(in: directory))
        XCTAssertEqual(service.registerCalls, 0)
    }

    func testEarlyLaunchSkipsMarkerWhenUnsupportedBundle() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let controller = makeController(directory: directory, defaults: defaults)
        XCTAssertFalse(controller.writeRunningMarkerBeforeFirstFrame(), "不是打包 .app → 不支持、不写标记")
        XCTAssertNil(WatchdogStore.readMarker(in: directory))
    }

    func testEarlyLaunchDoesNotClearCrashState() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let previous = WatchdogState(abnormalExits: [1, 2, 3], paused: true, pausedAt: 3, relaunchCount: 2)
        try WatchdogStore.writeState(previous, in: directory)
        let controller = try makeSupportedController(directory: directory, defaults: defaults)
        XCTAssertTrue(controller.writeRunningMarkerBeforeFirstFrame())
        XCTAssertEqual(WatchdogStore.readState(in: directory), previous,
                       "崩溃计数 / 暂停状态只在延后的第二段（包控制器完整逻辑）里按手动启动 / 守护拉起决定清不清")
        XCTAssertFalse(controller.pausedRecoveredAtLaunch)
    }

    func testDeferredRegistrationRunsFullLaunchAfterEarlyMarker() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let service = FakeWatchdogService()
        try WatchdogStore.writeState(
            WatchdogState(abnormalExits: [1, 2, 3], paused: true, pausedAt: 3, relaunchCount: 2),
            in: directory
        )
        let controller = try makeSupportedController(directory: directory, defaults: defaults, service: service)
        controller.writeRunningMarkerBeforeFirstFrame()
        controller.finishLaunchingRegistration()
        XCTAssertEqual(controller.status, .enabled)
        XCTAssertEqual(service.registerCalls, 1, "首帧之后才登记 LaunchAgent")
        XCTAssertTrue(controller.pausedRecoveredAtLaunch, "手动启动发现上次暂停 → 设置页提示")
        XCTAssertFalse(FileManager.default.fileExists(atPath: WatchdogStore.stateURL(in: directory).path),
                       "延后的第二段（手动启动）清零崩溃状态")
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, getpid())
    }

    func testDeferredRegistrationKeepsCrashCounterForWatchdogRelaunch() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let service = FakeWatchdogService()
        let previous = WatchdogState(abnormalExits: [100, 200], lastRelaunchAt: 200, relaunchCount: 1)
        try WatchdogStore.writeState(previous, in: directory)
        let controller = try makeSupportedController(
            directory: directory,
            defaults: defaults,
            arguments: ["/Applications/tRequest.app/Contents/MacOS/tRequest", TRequestWatchdog.relaunchArgument],
            service: service
        )
        controller.writeRunningMarkerBeforeFirstFrame()
        controller.finishLaunchingRegistration()
        XCTAssertFalse(controller.pausedRecoveredAtLaunch)
        XCTAssertEqual(WatchdogStore.readState(in: directory).abnormalExits, [100, 200],
                       "守护拉起的实例不能清零崩溃计数")
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, getpid())
        XCTAssertEqual(service.registerCalls, 1)
    }

    func testWillTerminateAfterEarlyMarkerRemovesIt() throws {
        let directory = makeDirectory()
        let defaults = makeDefaults()
        let service = FakeWatchdogService()
        let controller = try makeSupportedController(directory: directory, defaults: defaults, service: service)
        controller.writeRunningMarkerBeforeFirstFrame()
        XCTAssertNotNil(WatchdogStore.readMarker(in: directory))
        controller.applicationWillTerminate()
        XCTAssertNil(WatchdogStore.readMarker(in: directory), "正常退出（哪怕第二段还没跑）要删自己的标记")
        XCTAssertEqual(service.registerCalls, 0, "没登记过 → 不注销")
    }

    func testRegistrationDeferralRunsOnceOnWindowKey() {
        var runs = 0
        let deferral = WatchdogRegistrationDeferral { runs += 1 }
        XCTAssertFalse(deferral.hasRun)
        deferral.windowDidBecomeKey()
        XCTAssertEqual(runs, 1)
        XCTAssertTrue(deferral.hasRun)
        deferral.windowDidBecomeKey()
        deferral.fallbackTimerFired()
        XCTAssertEqual(runs, 1, "首帧已触发 → 之后再来的触发都忽略")
    }

    func testRegistrationDeferralRunsFromFallbackWhenNoWindowBecomesKey() {
        var runs = 0
        let deferral = WatchdogRegistrationDeferral { runs += 1 }
        deferral.fallbackTimerFired()
        XCTAssertEqual(runs, 1, "后台启动 / 无窗口：保底计时器到点照常登记")
        deferral.windowDidBecomeKey()
        XCTAssertEqual(runs, 1)
    }

    func testRegistrationDeferralFallbackThenWindowOnlyOnce() {
        var runs = 0
        let deferral = WatchdogRegistrationDeferral { runs += 1 }
        deferral.windowDidBecomeKey()
        deferral.windowDidBecomeKey()
        XCTAssertEqual(runs, 1)
    }

    func testAppDelegateDefersWatchdogRegistrationAfterFirstFrame() throws {
        let app = try readRepoFile("Sources/TRequestApp/TRequestApp.swift")
        let markerIndex = try XCTUnwrap(app.range(of: "writeRunningMarkerBeforeFirstFrame()"))
        let scheduleIndex = try XCTUnwrap(app.range(of: "scheduleWatchdogRegistrationAfterFirstFrame()"))
        XCTAssertLessThan(markerIndex.lowerBound, scheduleIndex.lowerBound, "先写标记（关键路径），再排延后登记")
        XCTAssertFalse(app.contains("TRequestWatchdogController.shared.applicationDidFinishLaunching()"),
                       "完整启动（含 SMAppService 登记）不再同步跑在 applicationDidFinishLaunching 里")
        XCTAssertTrue(app.contains("NSWindow.didBecomeKeyNotification"), "首帧信号：主窗口变成 key")
        XCTAssertTrue(app.contains("fallbackTimerFired"), "保底：没等到窗口 key 通知也登记")
        XCTAssertTrue(app.contains("finishLaunchingRegistration"), "延后跑的是完整启动")
        let controller = try readRepoFile("Sources/TRequestApp/TRequestWatchdogController.swift")
        XCTAssertTrue(controller.contains("func writeRunningMarkerBeforeFirstFrame() -> Bool"))
        XCTAssertTrue(controller.contains("func finishLaunchingRegistration()"))
        XCTAssertTrue(controller.contains("final class WatchdogRegistrationDeferral"))
    }

    // MARK: - 文案 / 版本

    func testStatusTextsAreBilingual() {
        XCTAssertEqual(TRequestWatchdog.statusText(for: .disabled), "已关闭")
        XCTAssertEqual(TRequestWatchdog.statusText(for: .enabled), "运行中（系统后台已登记）")
        XCTAssertTrue(TRequestWatchdog.statusText(for: .requiresApproval).contains("登录项与扩展"))
        XCTAssertTrue(TRequestWatchdog.statusText(for: .failed("boom")).contains("boom"))
        XCTAssertTrue(TRequestWatchdog.statusText(for: .unsupported).contains("不支持"))
        XCTAssertEqual(TRequestWatchdog.statusText(for: .notRegistered), "未登记")

        L10n.setLanguageOverride(.english)
        XCTAssertEqual(TRequestWatchdog.statusText(for: .disabled), "Off")
        XCTAssertEqual(TRequestWatchdog.statusText(for: .enabled), "Active (registered with the system)")
        XCTAssertTrue(TRequestWatchdog.statusText(for: .requiresApproval).contains("System Settings"))
        XCTAssertEqual(TRequestWatchdog.statusText(for: .failed("boom")), "Registration failed: boom")
        XCTAssertTrue(TRequestWatchdog.statusText(for: .unsupported).contains("Not available"))
    }

    func testWireStatusMappingMatchesSettingsHelperContract() {
        XCTAssertEqual(TRequestWatchdog.wireStatus(for: .unsupported), .unsupported)
        XCTAssertEqual(TRequestWatchdog.wireStatus(for: .disabled), .disabled)
        XCTAssertEqual(TRequestWatchdog.wireStatus(for: .enabled), .enabled)
        XCTAssertEqual(TRequestWatchdog.wireStatus(for: .requiresApproval), .requiresApproval)
        XCTAssertEqual(TRequestWatchdog.wireStatus(for: .notRegistered), .notRegistered)
        XCTAssertEqual(TRequestWatchdog.wireStatus(for: .failed("x")), .failed)
        XCTAssertEqual(TRequestWatchdog.wireStatusDetail(for: .failed("x")), "x")
        XCTAssertNil(TRequestWatchdog.wireStatusDetail(for: .enabled))
        // 文案与设置 helper 侧的 SettingsWatchdogStatus.text 一致
        for status in [TRequestWatchdog.StatusForTests.unsupported, .disabled, .enabled, .requiresApproval, .notRegistered, .failed("boom")] {
            let wire = TRequestWatchdog.wireStatus(for: status)
            XCTAssertEqual(TRequestWatchdog.statusText(for: status),
                           SettingsWatchdogStatus.text(for: wire.rawValue, detail: TRequestWatchdog.wireStatusDetail(for: status)))
        }
    }

    func testBundleVersionFormat() {
        let expected = "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"))"
        XCTAssertEqual(AppWatchdog.WatchdogController.bundleVersion(bundle: .main), expected)
    }

    func testRegistrationFingerprintCoversVersionAndExecutableMetadata() {
        let fingerprint = AppWatchdog.WatchdogController.registrationFingerprint()
        XCTAssertTrue(fingerprint.hasPrefix(AppWatchdog.WatchdogController.bundleVersion() + "|"), "指纹以 bundle 版本开头")
        let parts = fingerprint.split(separator: "|", omittingEmptySubsequences: false)
        XCTAssertEqual(parts.count, 3, "指纹 = 版本 | 可执行文件大小 | 修改时间")
        XCTAssertEqual(fingerprint, AppWatchdog.WatchdogController.registrationFingerprint(), "同一二进制指纹稳定")
        XCTAssertEqual(TRequestWatchdog.registeredFingerprintDefaultsKey, "crashWatchdog.registeredBundleFingerprint")
    }

    // MARK: - 进程探测（排除 --settings-helper）

    func testWatchdogIgnoresSettingsHelperProcesses() {
        XCTAssertFalse(TRequestWatchdogProbe.isMainProcessCandidate(
            path: "/A/tRequest.app/Contents/MacOS/tRequest",
            expectedPath: "/A/tRequest.app/Contents/MacOS/tRequest",
            arguments: ["/A/tRequest.app/Contents/MacOS/tRequest", "--settings-helper"],
            ignoringArgumentsContaining: "--settings-helper"
        ), "带 --settings-helper 的进程不是主进程")
        XCTAssertTrue(TRequestWatchdogProbe.isMainProcessCandidate(
            path: "/A/tRequest.app/Contents/MacOS/tRequest",
            expectedPath: "/A/tRequest.app/Contents/MacOS/tRequest",
            arguments: ["/A/tRequest.app/Contents/MacOS/tRequest"],
            ignoringArgumentsContaining: "--settings-helper"
        ))
        XCTAssertTrue(TRequestWatchdogProbe.isMainProcessCandidate(
            path: "/A/tRequest.app/Contents/MacOS/tRequest",
            expectedPath: "/A/tRequest.app/Contents/MacOS/tRequest",
            arguments: nil,
            ignoringArgumentsContaining: "--settings-helper"
        ), "读不到参数时按主进程算（保守）")
        XCTAssertTrue(TRequestWatchdogProbe.isMainProcessCandidate(
            path: "/A/tRequest.app/Contents/MacOS/tRequest",
            expectedPath: "/A/tRequest.app/Contents/MacOS/tRequest",
            arguments: ["/A/tRequest.app/Contents/MacOS/tRequest", "--settings-helper"],
            ignoringArgumentsContaining: nil
        ), "不传忽略标志时与旧行为一致")
        XCTAssertFalse(TRequestWatchdogProbe.isMainProcessCandidate(
            path: "/B/tRequest.app/Contents/MacOS/tRequest",
            expectedPath: "/A/tRequest.app/Contents/MacOS/tRequest",
            arguments: nil,
            ignoringArgumentsContaining: "--settings-helper"
        ), "路径不同不算")
    }

    func testWatchdogProbeReadsOwnArguments() {
        let args = TRequestWatchdogProbe.arguments(of: getpid())
        XCTAssertNotNil(args, "同进程可以读自己的 argv")
        XCTAssertNotNil(AppWatchdog.WatchdogProcessProbe.executablePath(of: getpid()))
        if let args {
            XCTAssertFalse(args.isEmpty)
            XCTAssertTrue(args.contains { $0.contains("xctest") || $0.contains("TRequest") || $0.contains("swift") || !$0.isEmpty })
        }
        XCTAssertTrue(AppWatchdog.WatchdogProcessProbe.isAlive(pid: getpid()))
        XCTAssertFalse(AppWatchdog.WatchdogProcessProbe.isAlive(pid: 0))
    }

    func testWatchdogProbeExcludesHelperLikeProcessWithSameExecutablePath() throws {
        // 「同路径的另一个进程」直接用当前测试进程自己：可执行路径唯一、argv 现成能读。
        // 以前是复制 /bin/sh 到临时目录再起子进程，CI 上不稳：
        //   - `sh -c 'sleep 30'` 会立刻 exec 成 /bin/sleep（可执行路径变掉，测试时序敏感）；
        //   - 新版 macOS（27）上复制出来的系统平台二进制一启动就被杀（~20ms 后 SIGKILL）。
        // 这里测的是 `isMainProcessRunning` 对「同路径 + 参数里带/不带 helper 标志」的判定，自进程就够。
        let ownPath = try XCTUnwrap(AppWatchdog.WatchdogProcessProbe.executablePath(of: getpid()))
        let ownArgs = try XCTUnwrap(TRequestWatchdogProbe.arguments(of: getpid()), "能读到自己进程的 argv")
        XCTAssertFalse(ownArgs.isEmpty)
        // 用自己 argv 里确实存在的一项当 helper 标志：含它 → 不算主进程在跑。
        let ownFlag = try XCTUnwrap(ownArgs.first)
        let absentFlag = "--settings-helper-not-in-argv"

        // excluding 传 0（不排除任何进程）：要的就是「当前进程」作为那个同路径目标进程。
        XCTAssertFalse(
            TRequestWatchdogProbe.isMainProcessRunning(executablePath: ownPath, excluding: 0,
                                                       hintPid: getpid(), helperFlag: ownFlag),
            "同一可执行路径、参数里带 helper 标志的进程不算主进程在跑"
        )
        XCTAssertTrue(
            TRequestWatchdogProbe.isMainProcessRunning(executablePath: ownPath, excluding: 0,
                                                       hintPid: getpid(), helperFlag: absentFlag),
            "标志不在参数里 → 同一可执行路径的进程算主进程在跑"
        )
        // hintPid 指向别的进程（launchd，路径不同）→ 走全表扫描，结论一致。
        XCTAssertTrue(
            TRequestWatchdogProbe.isMainProcessRunning(executablePath: ownPath, excluding: 0,
                                                       hintPid: 1, helperFlag: absentFlag),
            "hintPid 路径不符时全表扫描也能找到主进程"
        )
        XCTAssertFalse(
            TRequestWatchdogProbe.isMainProcessRunning(executablePath: ownPath, excluding: 0,
                                                       hintPid: nil, helperFlag: ownFlag),
            "全表扫描同样按 helper 标志排除"
        )
        XCTAssertFalse(
            TRequestWatchdogProbe.isMainProcessRunning(executablePath: ownPath + ".other", excluding: 0,
                                                       hintPid: getpid(), helperFlag: absentFlag),
            "可执行路径不同的进程不算"
        )
    }
}

private extension TRequestWatchdog {
    /// 测试里引用 `AppWatchdog.WatchdogController.Status` 的简写（避免在测试里到处写模块前缀）。
    typealias StatusForTests = AppWatchdog.WatchdogController.Status
}
#endif
