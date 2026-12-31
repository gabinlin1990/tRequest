// store 变体（-D TREQUEST_STORE）：进程守护纯逻辑不编译，这些测试也整体跳过。
#if !TREQUEST_STORE
import XCTest
@testable import TRequestCore

/// 进程守护纯逻辑：异常退出判定 / 宽限期 / 崩溃循环暂停 / 状态与标记文件容错 / 设置默认值 / plist 契约。
/// 不碰 launchd、不碰真实进程表（IO 与系统调用在 TRequestApp 的 WatchdogAgent / WatchdogController）。
final class ProcessWatchdogTests: XCTestCase {
    private var temporaryDirectories: [URL] = []

    override func tearDown() {
        for url in temporaryDirectories { try? FileManager.default.removeItem(at: url) }
        temporaryDirectories.removeAll()
        super.tearDown()
    }

    private func makeDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-watchdog-tests-\(UUID().uuidString)", isDirectory: true)
        temporaryDirectories.append(url)
        return url
    }

    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func marker(pid: Int32 = 4242, startedAt: Double = 1_000) -> WatchdogRunningMarker {
        WatchdogRunningMarker(pid: pid, startedAt: startedAt, version: "0.1.0 (1)")
    }

    // MARK: - 常量 / 路径

    func testConstantsAndLabelContract() {
        XCTAssertEqual(WatchdogConstants.label, "io.github.gabinlin1990.trequest.watchdog")
        XCTAssertEqual(WatchdogConstants.plistName, "io.github.gabinlin1990.trequest.watchdog.plist")
        XCTAssertEqual(
            WatchdogConstants.plistRelativePathInBundle,
            "Contents/Library/LaunchAgents/io.github.gabinlin1990.trequest.watchdog.plist"
        )
        XCTAssertEqual(WatchdogConstants.plistSourcePath, "Config/io.github.gabinlin1990.trequest.watchdog.plist")
        XCTAssertEqual(WatchdogConstants.bundleProgramRelativePath, "Contents/MacOS/tRequest")
        XCTAssertEqual(WatchdogConstants.agentEnvironmentKey, "TREQUEST_WATCHDOG_AGENT")
        XCTAssertEqual(WatchdogConstants.agentEnvironmentValue, "1")
        XCTAssertEqual(WatchdogConstants.relaunchArgument, "--watchdog-relaunch")
        XCTAssertEqual(WatchdogConstants.enabledDefaultsKey, "crashWatchdogEnabled")
        XCTAssertEqual(WatchdogConstants.maxAbnormalExits, 3)
        XCTAssertEqual(WatchdogConstants.crashWindow, 60.0)
        XCTAssertGreaterThan(WatchdogConstants.relaunchGrace, 0)
        XCTAssertLessThanOrEqual(WatchdogConstants.relaunchGrace, 5.0)
        XCTAssertEqual(WatchdogConstants.tickInterval, 1.0)
    }

    func testLaunchAgentPlistMatchesCodeConstants() throws {
        let url = repositoryRoot.appendingPathComponent(WatchdogConstants.plistSourcePath)
        let data = try Data(contentsOf: url)
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        )
        XCTAssertEqual(plist["Label"] as? String, WatchdogConstants.label)
        XCTAssertEqual(plist["BundleProgram"] as? String, WatchdogConstants.bundleProgramRelativePath)
        let environment = try XCTUnwrap(plist["EnvironmentVariables"] as? [String: Any])
        XCTAssertEqual(environment[WatchdogConstants.agentEnvironmentKey] as? String, WatchdogConstants.agentEnvironmentValue)
        XCTAssertEqual(environment.count, 1, "plist 只注入守护入口环境变量")
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(plist["KeepAlive"] as? Bool, true)
        XCTAssertEqual(plist["ThrottleInterval"] as? Int, 10)
        XCTAssertEqual(plist["LimitLoadToSessionType"] as? String, "Aqua")
        XCTAssertEqual(plist["ProcessType"] as? String, "Background")
        XCTAssertNil(plist["ProgramArguments"], "用 BundleProgram（bundle 相对路径）而不是固定绝对路径的 ProgramArguments")
    }

    func testBundlePathDerivationFromExecutablePath() {
        XCTAssertEqual(
            WatchdogPaths.bundlePath(forExecutablePath: "/Applications/tRequest.app/Contents/MacOS/tRequest"),
            "/Applications/tRequest.app"
        )
        XCTAssertEqual(
            WatchdogPaths.bundlePath(forExecutablePath: "/Users/me/Projects/mac/tRequest/build/tRequest.app/Contents/MacOS/tRequest"),
            "/Users/me/Projects/mac/tRequest/build/tRequest.app"
        )
        // 裸 SwiftPM 可执行文件（非 .app 结构）/ 非 tRequest 结构 → nil（守护不启用）
        XCTAssertNil(WatchdogPaths.bundlePath(forExecutablePath: "/Users/me/Projects/mac/tRequest/.build/debug/TRequestApp"))
        XCTAssertNil(WatchdogPaths.bundlePath(forExecutablePath: "/Applications/Foo.app/Contents/Resources/tool"))
        XCTAssertNil(WatchdogPaths.bundlePath(forExecutablePath: "/tmp/X.framework/Contents/MacOS/tRequest"))
    }

    // MARK: - 占位 / 正常退出不恢复

    func testIdleWhenMainProcessRunning() {
        let state = WatchdogState(abnormalExits: [100])
        let evaluation = WatchdogPolicy.evaluate(
            now: 200, mainRunning: true, marker: marker(), state: state, absentSince: 150
        )
        XCTAssertEqual(evaluation.action, .idle)
        XCTAssertNil(evaluation.absentSince, "主进程在跑 → 宽限期起点清零")
        XCTAssertEqual(evaluation.state, state)
        XCTAssertFalse(evaluation.removeMarker)
    }

    func testIdleWhenNoMarkerIsCleanExit() {
        // 正常退出（⌘Q / 更新替换删除标记）→ 没有 running 标记 → 不拉起。
        let evaluation = WatchdogPolicy.evaluate(
            now: 500, mainRunning: false, marker: nil, state: WatchdogState(), absentSince: nil
        )
        XCTAssertEqual(evaluation.action, .idle)
        XCTAssertNil(evaluation.absentSince)
        XCTAssertFalse(evaluation.removeMarker)
        XCTAssertEqual(evaluation.state, WatchdogState())
    }

    // MARK: - 宽限期与拉起

    func testGracePeriodThenRelaunch() {
        let crashed = marker(pid: 777, startedAt: 1_000)
        // 第一跳发现「主进程不在 + 标记残留」→ 只记宽限期起点。
        let first = WatchdogPolicy.evaluate(
            now: 2_000, mainRunning: false, marker: crashed, state: WatchdogState(), absentSince: nil
        )
        XCTAssertEqual(first.action, .wait)
        XCTAssertEqual(first.absentSince, 2_000)
        XCTAssertFalse(first.removeMarker)

        // 宽限期内继续等。
        let during = WatchdogPolicy.evaluate(
            now: 2_000 + WatchdogConstants.relaunchGrace - 0.1,
            mainRunning: false, marker: crashed, state: WatchdogState(), absentSince: 2_000
        )
        XCTAssertEqual(during.action, .wait)
        XCTAssertEqual(during.absentSince, 2_000, "宽限期起点不变")

        // 宽限期满 → 拉起主进程，删残留标记，记一次异常退出。
        let relaunch = WatchdogPolicy.evaluate(
            now: 2_000 + WatchdogConstants.relaunchGrace,
            mainRunning: false, marker: crashed, state: WatchdogState(), absentSince: 2_000
        )
        XCTAssertEqual(relaunch.action, .relaunch)
        XCTAssertTrue(relaunch.removeMarker)
        XCTAssertNil(relaunch.absentSince, "拉起后宽限期重新计时")
        XCTAssertEqual(relaunch.state.abnormalExits, [2_000 + WatchdogConstants.relaunchGrace])
        XCTAssertEqual(relaunch.state.relaunchCount, 1)
        XCTAssertEqual(relaunch.state.lastRelaunchAt, 2_000 + WatchdogConstants.relaunchGrace)
        XCTAssertFalse(relaunch.state.paused)
    }

    func testFreshMarkerStillWaitsFullGracePeriod() {
        // 标记刚写（主进程闪现启动 / 刚一起步就崩）→ 从发现的时刻起算满宽限期才拉起。
        let flash = marker(pid: 778, startedAt: 5_000)
        let first = WatchdogPolicy.evaluate(
            now: 5_000.5, mainRunning: false, marker: flash, state: WatchdogState(), absentSince: nil
        )
        XCTAssertEqual(first.action, .wait)
        XCTAssertEqual(first.absentSince, 5_000.5)

        let early = WatchdogPolicy.evaluate(
            now: 5_000.5 + WatchdogConstants.relaunchGrace - 0.01,
            mainRunning: false, marker: flash, state: WatchdogState(), absentSince: 5_000.5
        )
        XCTAssertEqual(early.action, .wait)

        let due = WatchdogPolicy.evaluate(
            now: 5_000.5 + WatchdogConstants.relaunchGrace,
            mainRunning: false, marker: flash, state: WatchdogState(), absentSince: 5_000.5
        )
        XCTAssertEqual(due.action, .relaunch)
    }

    // MARK: - 崩溃循环上限

    func testThirdAbnormalExitWithinWindowPausesAutoRecovery() {
        let crashed = marker(pid: 900, startedAt: 1_000)
        // 第 1 次异常退出 → 拉起
        let first = WatchdogPolicy.evaluate(now: 2_003, mainRunning: false, marker: crashed, state: WatchdogState(), absentSince: 2_000)
        XCTAssertEqual(first.action, .relaunch)
        XCTAssertEqual(first.state.abnormalExits.count, 1)

        // 第 2 次（60 秒窗口内）→ 拉起
        let second = WatchdogPolicy.evaluate(now: 2_010.003, mainRunning: false, marker: crashed, state: first.state, absentSince: 2_007.003)
        XCTAssertEqual(second.action, .relaunch)
        XCTAssertEqual(second.state.abnormalExits, [2_003, 2_010.003])
        XCTAssertEqual(second.state.relaunchCount, 2)

        // 第 3 次（窗口内，达到上限 3）→ 暂停，不再拉起
        let third = WatchdogPolicy.evaluate(now: 2_020.003, mainRunning: false, marker: crashed, state: second.state, absentSince: 2_017.003)
        XCTAssertEqual(third.action, .pause)
        XCTAssertTrue(third.state.paused)
        XCTAssertEqual(third.state.pausedAt, 2_020.003)
        XCTAssertEqual(third.state.abnormalExits.count, 3)
        XCTAssertEqual(third.state.relaunchCount, 2, "暂停的那次不算拉起")
        XCTAssertFalse(third.removeMarker)
    }

    func testPausedStaysIdleUntilManualLaunchClearsState() {
        let paused = WatchdogState(abnormalExits: [2_003, 10_003, 20_003], paused: true, pausedAt: 20_003, relaunchCount: 2)
        let crashed = marker(pid: 900, startedAt: 1_000)
        // 已暂停：不管过多久、宽限期是否满足，都不再拉起。
        let later = WatchdogPolicy.evaluate(now: 999_999, mainRunning: false, marker: crashed, state: paused, absentSince: nil)
        XCTAssertEqual(later.action, .idle)
        XCTAssertEqual(later.state, paused)
        XCTAssertFalse(later.removeMarker)
        // 「手动启动清零」= 主进程把状态文件清掉（WatchdogState()），下一次异常退出重新从 1 计数。
        let afterManual = WatchdogPolicy.evaluate(now: 1_000_003, mainRunning: false, marker: crashed, state: WatchdogState(), absentSince: 1_000_000)
        XCTAssertEqual(afterManual.action, .relaunch)
        XCTAssertEqual(afterManual.state.abnormalExits, [1_000_003])
    }

    func testExitsOutsideWindowArePrunedSoLongRunningAppCanRecoverAgain() {
        // 两次异常退出后稳定运行超过 60 秒 → 窗口滑出，下一次异常退出只算第 1 次（仍会拉起）。
        let state = WatchdogState(abnormalExits: [0, 10], relaunchCount: 2)
        let crashed = marker(pid: 901, startedAt: 500)
        let evaluation = WatchdogPolicy.evaluate(
            now: 10 + WatchdogConstants.crashWindow + 5,   // 距上次异常退出 > 60s
            mainRunning: false, marker: crashed, state: state, absentSince: 10 + WatchdogConstants.crashWindow + 2
        )
        XCTAssertEqual(evaluation.action, .relaunch)
        XCTAssertEqual(evaluation.state.abnormalExits.count, 1)
        XCTAssertEqual(evaluation.state.abnormalExits.last, 10 + WatchdogConstants.crashWindow + 5)
        XCTAssertEqual(evaluation.state.relaunchCount, 3)
        XCTAssertFalse(evaluation.state.paused)
    }

    func testBoundaryOfCrashWindowIsInclusive() {
        // 恰好等于窗口边界（now - t == crashWindow）仍算窗口内：10 + 20 这两次 + 这一次 = 3 次 → 暂停。
        let state = WatchdogState(abnormalExits: [10, 20])
        let crashed = marker(pid: 902, startedAt: 1)
        let evaluation = WatchdogPolicy.evaluate(
            now: 70,   // 70 - 10 = 60 = window → 10 仍在窗口内；70 - 20 = 50 也在
            mainRunning: false, marker: crashed, state: state, absentSince: 67
        )
        XCTAssertEqual(evaluation.action, .pause)
    }

    // MARK: - 标记文件

    func testMarkerWriteReadRoundTripAndPermissions() throws {
        let directory = makeDirectory()
        let written = try WatchdogStore.writeMarker(pid: 1234, startedAt: 1_700_000_000.5, version: "0.1.0 (1)", in: directory)
        XCTAssertEqual(written.pid, 1234)
        let read = WatchdogStore.readMarker(in: directory)
        XCTAssertEqual(read, written)
        let attributes = try FileManager.default.attributesOfItem(atPath: WatchdogStore.runningMarkerURL(in: directory).path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testRemoveMarkerIfOwnedOnlyRemovesOwnPid() throws {
        let directory = makeDirectory()
        try WatchdogStore.writeMarker(pid: 111, startedAt: 1, version: "v", in: directory)
        // 别的 pid（例如更新替换时新版已经改写了标记）→ 不删
        WatchdogStore.removeMarkerIfOwned(by: 222, in: directory)
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, 111)
        // 自己的 pid → 删
        WatchdogStore.removeMarkerIfOwned(by: 111, in: directory)
        XCTAssertNil(WatchdogStore.readMarker(in: directory))
    }

    func testCorruptOrIncompleteMarkerIsTreatedAsAbsent() throws {
        let directory = makeDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = WatchdogStore.runningMarkerURL(in: directory)
        try Data("{ not json".utf8).write(to: url)
        XCTAssertNil(WatchdogStore.readMarker(in: directory))
        // pid == 0（缺字段）不合法 → 当没有标记
        try Data("{\"schemaVersion\":1,\"startedAt\":1}".utf8).write(to: url)
        XCTAssertNil(WatchdogStore.readMarker(in: directory))
        // 缺 version 仍可读（容错默认空串）
        try Data("{\"pid\":5,\"startedAt\":1}".utf8).write(to: url)
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.pid, 5)
        XCTAssertEqual(WatchdogStore.readMarker(in: directory)?.version, "")
    }

    // MARK: - 状态文件

    func testStateWriteReadRoundTrip() throws {
        let directory = makeDirectory()
        let state = WatchdogState(abnormalExits: [1.5, 2.5], paused: true, pausedAt: 2.5, lastRelaunchAt: 2.0, relaunchCount: 2)
        try WatchdogStore.writeState(state, in: directory)
        XCTAssertEqual(WatchdogStore.readState(in: directory), state)
        let attributes = try FileManager.default.attributesOfItem(atPath: WatchdogStore.stateURL(in: directory).path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testStateFileMissingOrCorruptFallsBackToDefault() throws {
        let directory = makeDirectory()
        XCTAssertEqual(WatchdogStore.readState(in: directory), WatchdogState(), "文件不存在 → 默认状态")

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("<<<corrupt>>>".utf8).write(to: WatchdogStore.stateURL(in: directory))
        XCTAssertEqual(WatchdogStore.readState(in: directory), WatchdogState(), "坏 JSON → 默认状态（不崩）")

        // 缺字段 / 未知字段 / 未知 schemaVersion 一律容忍
        try Data("{\"schemaVersion\":99,\"unknownKey\":true,\"paused\":true}".utf8).write(to: WatchdogStore.stateURL(in: directory))
        let tolerant = WatchdogStore.readState(in: directory)
        XCTAssertEqual(tolerant.schemaVersion, 99)
        XCTAssertTrue(tolerant.paused)
        XCTAssertEqual(tolerant.abnormalExits, [])
        XCTAssertEqual(tolerant.relaunchCount, 0)
        XCTAssertNil(tolerant.lastRelaunchAt)
    }

    func testClearStateRemovesFileAndDefaultDirectoryLayout() throws {
        let directory = makeDirectory()
        try WatchdogStore.writeState(WatchdogState(abnormalExits: [1], paused: true), in: directory)
        WatchdogStore.clearState(in: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: WatchdogStore.stateURL(in: directory).path))
        XCTAssertEqual(WatchdogStore.readState(in: directory), WatchdogState())
        // 清两次不报错
        WatchdogStore.clearState(in: directory)

        let support = makeDirectory().appendingPathComponent("Application Support", isDirectory: true)
        XCTAssertEqual(
            WatchdogStore.defaultDirectory(applicationSupportDirectory: support).path,
            support.appendingPathComponent("tRequest/watchdog").path
        )
    }

    // MARK: - 设置偏好 / 变体

    func testPreferenceDefaultsToEnabledAndPersists() {
        let suite = "tRequest.watchdog.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(WatchdogPreferences.isEnabled(defaults: defaults), "缺键默认开（全局规范：默认开启）")
        WatchdogPreferences.setEnabled(false, defaults: defaults)
        XCTAssertFalse(WatchdogPreferences.isEnabled(defaults: defaults))
        WatchdogPreferences.setEnabled(true, defaults: defaults)
        XCTAssertTrue(WatchdogPreferences.isEnabled(defaults: defaults))
        // 存了非布尔值的脏数据 → 按默认开处理
        defaults.set("nope", forKey: WatchdogConstants.enabledDefaultsKey)
        XCTAssertTrue(WatchdogPreferences.isEnabled(defaults: defaults))
    }

    func testProcessWatchdogSupportedOnlyInDirectVariant() {
        XCTAssertTrue(AppVariant.supportsProcessWatchdog(for: .direct))
        XCTAssertFalse(AppVariant.supportsProcessWatchdog(for: .store), "store 变体不启用进程守护（编译期裁剪）")
        XCTAssertTrue(AppVariant.supportsProcessWatchdog, "测试构建 = direct 变体")
    }
}
#endif
