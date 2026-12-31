import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

// MARK: - 线协议（纯逻辑）

/// `--settings-helper` 的 JSON Lines 协议：消息编解码 / 分帧 / 容错 / 键集合 / 状态文案。
@MainActor
final class SettingsHelperProtocolTests: XCTestCase {

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    override func tearDown() {
        L10n.setLanguageOverride(nil)
        super.tearDown()
    }

    // MARK: 入口判定

    func testShouldRunRequiresFlagAndEnvironmentToken() {
        XCTAssertTrue(SettingsHelperProtocol.shouldRun(
            arguments: ["/Applications/tRequest.app/Contents/MacOS/tRequest", "--settings-helper"],
            environment: ["TREQUEST_SETTINGS_HELPER": "1"]
        ))
        XCTAssertFalse(SettingsHelperProtocol.shouldRun(
            arguments: ["/Applications/tRequest.app/Contents/MacOS/tRequest", "--settings-helper"],
            environment: [:]
        ), "只有参数没有环境令牌（手动敲命令行）不算 helper")
        XCTAssertFalse(SettingsHelperProtocol.shouldRun(
            arguments: ["/Applications/tRequest.app/Contents/MacOS/tRequest"],
            environment: ["TREQUEST_SETTINGS_HELPER": "1"]
        ), "只有环境令牌没有参数不算 helper")
        XCTAssertFalse(SettingsHelperProtocol.shouldRun(
            arguments: ["/Applications/tRequest.app/Contents/MacOS/tRequest", "--settings-helper"],
            environment: ["TREQUEST_SETTINGS_HELPER": "0"]
        ))
    }

    func testFlagAndEnvNamesAreStable() {
        XCTAssertEqual(SettingsHelperProtocol.flag, "--settings-helper")
        XCTAssertEqual(SettingsHelperProtocol.envKey, "TREQUEST_SETTINGS_HELPER")
        XCTAssertEqual(SettingsHelperProtocol.envValue, "1")
    }

    // MARK: 消息编码

    func testWireRoundTripCommandShow() {
        let decoded = SettingsHelperWire.decode(line: withoutNewline(SettingsHelperWire.encode(.init(command: .show))))
        XCTAssertEqual(decoded, SettingsHelperMessage(command: .show))
    }

    func testWireRoundTripStateMessage() {
        let state = SettingsHelperState(cookieCount: 4, hasProject: true, watchdogEnabled: true,
                                        watchdogStatus: "enabled", watchdogDetail: nil,
                                        watchdogPausedRecovered: true)
        let message = SettingsHelperMessage(command: .state, state: state)
        XCTAssertEqual(SettingsHelperWire.decode(line: withoutNewline(SettingsHelperWire.encode(message))), message)
    }

    func testWireRoundTripSettingsChangedEvent() {
        let message = SettingsHelperMessage(event: .settingsChanged, keys: ["appLanguage", "editorFontSize"])
        XCTAssertEqual(SettingsHelperWire.decode(line: withoutNewline(SettingsHelperWire.encode(message))), message)
    }

    func testWireRoundTripRequestsWithRequestID() {
        let watchdog = SettingsHelperMessage(event: .setWatchdog, requestID: 7, enabled: false)
        XCTAssertEqual(SettingsHelperWire.decode(line: withoutNewline(SettingsHelperWire.encode(watchdog))), watchdog)
        let clear = SettingsHelperMessage(event: .clearCookies, requestID: 8)
        XCTAssertEqual(SettingsHelperWire.decode(line: withoutNewline(SettingsHelperWire.encode(clear))), clear)
        let reply = SettingsHelperMessage(command: .response, requestID: 8, ok: true, removedCookies: 3)
        XCTAssertEqual(SettingsHelperWire.decode(line: withoutNewline(SettingsHelperWire.encode(reply))), reply)
        let ready = SettingsHelperMessage(event: .ready, pid: 1234)
        XCTAssertEqual(SettingsHelperWire.decode(line: withoutNewline(SettingsHelperWire.encode(ready))), ready)
    }

    func testWireDecodeRejectsEmptyAndGarbage() {
        XCTAssertNil(SettingsHelperWire.decode(line: Data()))
        XCTAssertNil(SettingsHelperWire.decode(line: Data("not json".utf8)))
        XCTAssertNil(SettingsHelperWire.decode(line: Data("{\"command\":\"bogus\"}".utf8)), "未知 command 解不出")
        XCTAssertNil(SettingsHelperWire.decode(line: Data("[1,2,3]".utf8)))
    }

    func testWireDecodeToleratesUnknownFields() {
        let line = Data("{\"command\":\"show\",\"futureField\":42,\"nested\":{\"a\":1}}".utf8)
        XCTAssertEqual(SettingsHelperWire.decode(line: line), SettingsHelperMessage(command: .show))
    }

    func testResponseHelperRequiresRequestIDAndCopiesFields() {
        var request = SettingsHelperMessage(event: .clearCookies)
        XCTAssertNil(SettingsHelperMessage.response(to: request, ok: true, removedCookies: 2), "没带 requestID 不回 response")
        request.requestID = 9
        let reply = SettingsHelperMessage.response(to: request, ok: true, removedCookies: 2)
        XCTAssertEqual(reply?.command, .response)
        XCTAssertEqual(reply?.requestID, 9)
        XCTAssertEqual(reply?.ok, true)
        XCTAssertEqual(reply?.removedCookies, 2)
        let failure = SettingsHelperMessage.response(to: request, ok: false, message: "nope")
        XCTAssertEqual(failure?.ok, false)
        XCTAssertEqual(failure?.message, "nope")
    }

    // MARK: 分帧

    func testLineBufferHandlesPartialAndMultipleLines() {
        var buffer = SettingsHelperLineBuffer()
        let first = SettingsHelperWire.encode(SettingsHelperMessage(command: .show))
        let second = SettingsHelperWire.encode(SettingsHelperMessage(event: .closed))
        var combined = Data()
        combined.append(first)
        combined.append(second)
        // 前两条之间切半：一次喂 1.5 行 + 再喂剩下的
        let split = combined.count - 3
        buffer.append(combined.prefix(split))
        XCTAssertEqual(buffer.nextMessage(), SettingsHelperMessage(command: .show))
        XCTAssertNil(buffer.nextMessage(), "半行还不成消息")
        XCTAssertGreaterThan(buffer.pendingByteCount, 0)
        buffer.append(combined.suffix(from: split))
        XCTAssertEqual(buffer.nextMessage(), SettingsHelperMessage(event: .closed))
        XCTAssertNil(buffer.nextMessage())
        XCTAssertEqual(buffer.pendingByteCount, 0)
    }

    func testLineBufferDecodesByteByByte() {
        var buffer = SettingsHelperLineBuffer()
        var decoded: [SettingsHelperMessage] = []
        let data = SettingsHelperWire.encode(SettingsHelperMessage(event: .settingsChanged, keys: ["appLanguage"]))
            + SettingsHelperWire.encode(SettingsHelperMessage(command: .quit))
        for byte in data {
            buffer.append(Data([byte]))
            while let message = buffer.nextMessage() { decoded.append(message) }
        }
        XCTAssertEqual(decoded, [
            SettingsHelperMessage(event: .settingsChanged, keys: ["appLanguage"]),
            SettingsHelperMessage(command: .quit)
        ])
    }

    func testLineBufferSkipsEmptyGarbageAndUnknownMessages() {
        var buffer = SettingsHelperLineBuffer()
        var data = Data()
        data.append(Data("\n".utf8))
        data.append(Data("garbage\n".utf8))
        data.append(Data("{\"foo\":1}\n".utf8))       // 合法 JSON 但既没 command 也没 event → 丢
        data.append(Data("{\"command\":\"nope\"}\n".utf8)) // 未知 command → 解不出
        data.append(SettingsHelperWire.encode(SettingsHelperMessage(command: .show)))
        data.append(Data("  \r\n".utf8))
        buffer.append(data)
        XCTAssertEqual(buffer.nextMessage(), SettingsHelperMessage(command: .show))
        XCTAssertNil(buffer.nextMessage())
    }

    func testLineBufferDropsOversizedLineWithoutNewline() {
        var buffer = SettingsHelperLineBuffer()
        buffer.append(Data(repeating: 0x41, count: SettingsHelperLineBuffer.maxLineBytes + 16))
        XCTAssertEqual(buffer.pendingByteCount, 0, "没有换行的超长垃圾行直接丢掉，防止内存无限涨")
        buffer.append(SettingsHelperWire.encode(SettingsHelperMessage(command: .show)))
        XCTAssertEqual(buffer.nextMessage(), SettingsHelperMessage(command: .show))
    }

    // MARK: 键 / 效果

    func testReportedKeysExcludeWatchdog() {
        XCTAssertEqual(
            SettingsHelperKeys.reported(keys: ["appLanguage", "crashWatchdogEnabled", "editorFontSize"]),
            ["appLanguage", "editorFontSize"],
            "守护开关只能经 setWatchdog 事件由主进程改，不进 settingsChanged"
        )
        XCTAssertEqual(SettingsHelperKeys.watchdogEnabled, "crashWatchdogEnabled")
        #if !TREQUEST_STORE
        XCTAssertEqual(SettingsHelperKeys.watchdogEnabled, WatchdogConstants.enabledDefaultsKey)
        #endif
    }

    func testReportedKeysMatchActuallyUsedDefaultsKeys() {
        XCTAssertEqual(SettingsHelperKeys.appLanguage, L10n.defaultsKey)
        XCTAssertEqual(SettingsHelperKeys.timeoutSeconds, "requestTimeoutSeconds")
        XCTAssertEqual(SettingsHelperKeys.editorFontSize, "editorFontSize")
        XCTAssertEqual(SettingsHelperKeys.showLineNumbers, "showLineNumbers")
        XCTAssertEqual(SettingsHelperKeys.cookieJarEnabled, AppModel.cookieJarEnabledKey)
        XCTAssertEqual(SettingsHelperKeys.networkSettings, NetworkSettingsStore.defaultsKey)
    }

    func testChangeEffectsOnlyReloadLanguageForLanguageKey() {
        XCTAssertTrue(SettingsHelperChangeEffects.effects(for: ["appLanguage"]).reloadLanguage)
        XCTAssertTrue(SettingsHelperChangeEffects.effects(for: ["editorFontSize", "appLanguage"]).reloadLanguage)
        XCTAssertFalse(SettingsHelperChangeEffects.effects(for: ["editorFontSize", "cookieJarEnabled"]).reloadLanguage)
        XCTAssertFalse(SettingsHelperChangeEffects.effects(for: []).reloadLanguage)
    }

    // MARK: 状态 / 文案

    func testStateEmptyDefaults() {
        XCTAssertEqual(SettingsHelperState.empty.cookieCount, 0)
        XCTAssertFalse(SettingsHelperState.empty.hasProject)
        XCTAssertNil(SettingsHelperState.empty.watchdogEnabled)
        XCTAssertNil(SettingsHelperState.empty.watchdogStatus)
        XCTAssertFalse(SettingsHelperState.empty.watchdogPausedRecovered)
    }

    func testWatchdogStatusTextsBilingualAndDetail() {
        let statuses: [(SettingsWatchdogStatus, String)] = [
            (.unsupported, "unsupported"), (.disabled, "disabled"), (.enabled, "enabled"),
            (.requiresApproval, "requiresApproval"), (.notRegistered, "notRegistered"), (.failed, "failed")
        ]
        for (_, raw) in statuses {
            let zh = SettingsWatchdogStatus.text(for: raw, detail: "boom")
            XCTAssertFalse(zh.isEmpty)
            L10n.setLanguageOverride(.english)
            let en = SettingsWatchdogStatus.text(for: raw, detail: "boom")
            L10n.setLanguageOverride(.simplifiedChinese)
            XCTAssertNotEqual(zh, en, "\(raw) 文案要有中英两版")
        }
        XCTAssertTrue(SettingsWatchdogStatus.text(for: "failed", detail: "disk full").contains("disk full"))
        XCTAssertFalse(SettingsWatchdogStatus.text(for: nil, detail: nil).isEmpty)
        XCTAssertFalse(SettingsWatchdogStatus.text(for: "weird", detail: nil).isEmpty)
    }

    #if !TREQUEST_STORE
    func testWatchdogStatusTextMatchesControllerStatusText() {
        let cases: [(WatchdogController.Status, SettingsWatchdogStatus, String?)] = [
            (.unsupported, .unsupported, nil),
            (.disabled, .disabled, nil),
            (.enabled, .enabled, nil),
            (.requiresApproval, .requiresApproval, nil),
            (.notRegistered, .notRegistered, nil),
            (.failed("x"), .failed, "x")
        ]
        for (status, wire, detail) in cases {
            XCTAssertEqual(
                WatchdogController.statusText(for: status),
                SettingsWatchdogStatus.text(for: wire.rawValue, detail: detail),
                "\(wire.rawValue) 两边文案一致"
            )
        }
    }
    #endif
}

// MARK: - 设置窗数据模型（helper 侧，不依赖 AppModel）

@MainActor
final class SettingsWindowModelTests: XCTestCase {
    private var suites: [String] = []
    private var savedStandardLanguage: String?

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
        savedStandardLanguage = UserDefaults.standard.string(forKey: L10n.defaultsKey)
    }

    override func tearDown() {
        L10n.setLanguageOverride(nil)
        if let savedStandardLanguage {
            UserDefaults.standard.set(savedStandardLanguage, forKey: L10n.defaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: L10n.defaultsKey)
        }
        L10n.invalidateCache()
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        suites.removeAll()
        super.tearDown()
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "tRequest.settingsHelper.tests.\(UUID().uuidString)"
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeModel(
        defaults: UserDefaults,
        sent: @escaping (SettingsHelperMessage) -> Void = { _ in }
    ) -> SettingsWindowModel {
        let secrets = InMemoryNetworkSecretStore()
        let networkModel = NetworkSettingsModel(store: NetworkSettingsStore(defaults: defaults, secrets: secrets))
        return SettingsWindowModel(defaults: defaults, send: sent, networkModel: networkModel)
    }

    // MARK: 初始值

    func testModelLoadsDefaultsWhenPreferencesEmpty() {
        let defaults = makeDefaults()
        let model = makeModel(defaults: defaults)
        XCTAssertEqual(model.timeoutSeconds, 60)
        XCTAssertEqual(model.editorFontSize, 12)
        XCTAssertTrue(model.showLineNumbers)
        XCTAssertTrue(model.cookieJarEnabled)
        XCTAssertEqual(model.language, .system)
        XCTAssertEqual(model.state, .empty)
    }

    func testModelLoadsStoredPreferences() {
        let defaults = makeDefaults()
        defaults.set(120.0, forKey: "requestTimeoutSeconds")
        defaults.set(16.0, forKey: "editorFontSize")
        defaults.set(false, forKey: "showLineNumbers")
        defaults.set(false, forKey: "cookieJarEnabled")
        defaults.set("en", forKey: "appLanguage")
        let model = makeModel(defaults: defaults)
        XCTAssertEqual(model.timeoutSeconds, 120)
        XCTAssertEqual(model.editorFontSize, 16)
        XCTAssertFalse(model.showLineNumbers)
        XCTAssertFalse(model.cookieJarEnabled)
        XCTAssertEqual(model.language, .english)
    }

    func testEditorFontSizeStoredOutOfRangeIsClampedOnLoad() {
        let defaults = makeDefaults()
        defaults.set(40.0, forKey: "editorFontSize")
        XCTAssertEqual(makeModel(defaults: defaults).editorFontSize, 20)
        defaults.set(2.0, forKey: "editorFontSize")
        XCTAssertEqual(makeModel(defaults: defaults).editorFontSize, 10)
    }

    // MARK: 偏好写入 + 上报

    func testSetTimeoutPersistsAndReportsKey() {
        let defaults = makeDefaults()
        var sent: [SettingsHelperMessage] = []
        let model = makeModel(defaults: defaults) { sent.append($0) }
        model.setTimeoutSeconds(90)
        XCTAssertEqual(model.timeoutSeconds, 90)
        XCTAssertEqual(defaults.double(forKey: "requestTimeoutSeconds"), 90)
        XCTAssertEqual(sent, [SettingsHelperMessage(event: .settingsChanged, keys: ["requestTimeoutSeconds"])])

        sent.removeAll()
        model.setTimeoutSeconds(90)
        XCTAssertTrue(sent.isEmpty, "值没变不重复报")
        model.setTimeoutSeconds(0)
        model.setTimeoutSeconds(-3)
        XCTAssertEqual(model.timeoutSeconds, 90, "非正数忽略")
        XCTAssertTrue(sent.isEmpty)
    }

    func testSetEditorFontSizeClampsAndReports() {
        let defaults = makeDefaults()
        var sent: [SettingsHelperMessage] = []
        let model = makeModel(defaults: defaults) { sent.append($0) }
        model.setEditorFontSize(30)
        XCTAssertEqual(model.editorFontSize, 20)
        XCTAssertEqual(defaults.double(forKey: "editorFontSize"), 20)
        model.setEditorFontSize(4)
        XCTAssertEqual(model.editorFontSize, 10)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.last, SettingsHelperMessage(event: .settingsChanged, keys: ["editorFontSize"]))
    }

    func testSetShowLineNumbersAndCookieJarEnabledPersistAndReport() {
        let defaults = makeDefaults()
        var sent: [SettingsHelperMessage] = []
        let model = makeModel(defaults: defaults) { sent.append($0) }
        model.setShowLineNumbers(false)
        XCTAssertFalse(defaults.bool(forKey: "showLineNumbers"))
        XCTAssertEqual(sent.last, SettingsHelperMessage(event: .settingsChanged, keys: ["showLineNumbers"]))
        model.setCookieJarEnabled(false)
        XCTAssertFalse(defaults.object(forKey: "cookieJarEnabled") as? Bool ?? true)
        XCTAssertEqual(sent.last, SettingsHelperMessage(event: .settingsChanged, keys: ["cookieJarEnabled"]))
        model.setCookieJarEnabled(false)
        XCTAssertEqual(sent.count, 2, "值没变不重复报")
    }

    func testSetLanguageWritesDefaultsAndReports() {
        let defaults = makeDefaults()
        var sent: [SettingsHelperMessage] = []
        let model = makeModel(defaults: defaults) { sent.append($0) }
        model.setLanguage(.english)
        XCTAssertEqual(model.language, .english)
        XCTAssertEqual(defaults.string(forKey: "appLanguage"), "en")
        XCTAssertEqual(sent, [SettingsHelperMessage(event: .settingsChanged, keys: ["appLanguage"])])
        model.setLanguage(.english)
        XCTAssertEqual(sent.count, 1)
    }

    func testSetLanguageOnStandardDefaultsUpdatesL10nAndPostsNotification() {
        UserDefaults.standard.removeObject(forKey: L10n.defaultsKey)
        L10n.invalidateCache()
        let model = makeModel(defaults: .standard)
        var notified = 0
        let token = NotificationCenter.default.addObserver(forName: L10n.didChangeNotification, object: nil, queue: nil) { _ in
            notified += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }
        L10n.setLanguageOverride(nil)
        model.setLanguage(.english)
        XCTAssertEqual(UserDefaults.standard.string(forKey: L10n.defaultsKey), "en")
        XCTAssertEqual(L10n.effectiveLanguage, "en", "helper 自己的 L10n 缓存已失效")
        XCTAssertGreaterThanOrEqual(notified, 1)
    }

    func testNetworkSettingsDidSaveReportsNetworkKey() {
        let defaults = makeDefaults()
        var sent: [SettingsHelperMessage] = []
        let model = makeModel(defaults: defaults) { sent.append($0) }
        model.networkSettingsDidSave()
        XCTAssertEqual(sent, [SettingsHelperMessage(event: .settingsChanged, keys: ["networkSettings.v1"])])
    }

    // MARK: 运行时状态 / 命令

    func testApplyStateDrivesCookieTexts() {
        let model = makeModel(defaults: makeDefaults())
        XCTAssertEqual(model.cookieScopeText, "未打开项目：Cookie 只记在内存里")
        XCTAssertEqual(model.cookieButtonTitle, "清空 Cookie（0）")
        XCTAssertEqual(model.cookieLocationText, ".trequest/cookies.json")

        model.apply(state: SettingsHelperState(cookieCount: 3, hasProject: true))
        XCTAssertEqual(model.state.cookieCount, 3)
        XCTAssertEqual(model.cookieScopeText, "当前项目有 3 条 Cookie")
        XCTAssertEqual(model.cookieButtonTitle, "清空 Cookie（3）")

        L10n.setLanguageOverride(.english)
        XCTAssertEqual(model.cookieScopeText, "3 cookie(s) in this project")
        XCTAssertEqual(model.cookieButtonTitle, "Clear Cookies (3)")
    }

    func testRequestClearCookiesSendsEventWithIncrementingRequestID() {
        var sent: [SettingsHelperMessage] = []
        let model = makeModel(defaults: makeDefaults()) { sent.append($0) }
        model.requestClearCookies()
        model.requestClearCookies()
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[0].event, .clearCookies)
        XCTAssertEqual(sent[1].event, .clearCookies)
        XCTAssertNotNil(sent[0].requestID)
        XCTAssertNotEqual(sent[0].requestID, sent[1].requestID)
    }

    func testWatchdogStatusTextFromState() {
        let model = makeModel(defaults: makeDefaults())
        model.apply(state: SettingsHelperState(cookieCount: 0, hasProject: false, watchdogEnabled: true,
                                               watchdogStatus: "enabled", watchdogDetail: nil,
                                               watchdogPausedRecovered: false))
        XCTAssertEqual(model.watchdogStatusText, "运行中（系统后台已登记）")
        model.apply(state: SettingsHelperState(watchdogEnabled: false, watchdogStatus: "disabled"))
        XCTAssertEqual(model.watchdogStatusText, "已关闭")
        model.apply(state: SettingsHelperState(watchdogEnabled: true, watchdogStatus: "failed", watchdogDetail: "denied"))
        XCTAssertTrue(model.watchdogStatusText.contains("denied"))
    }

    #if !TREQUEST_STORE
    func testSetWatchdogSendsEventAndOptimisticallyFlips() {
        var sent: [SettingsHelperMessage] = []
        let model = makeModel(defaults: makeDefaults()) { sent.append($0) }
        model.setWatchdogEnabled(false)
        XCTAssertTrue(sent.isEmpty, "没有守护状态（store / 还没收到 state）不发命令")

        model.apply(state: SettingsHelperState(watchdogEnabled: true, watchdogStatus: "enabled"))
        model.setWatchdogEnabled(false)
        XCTAssertEqual(model.state.watchdogEnabled, false, "乐观翻转，等主进程 state 覆盖")
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent[0].event, .setWatchdog)
        XCTAssertEqual(sent[0].enabled, false)
        XCTAssertNotNil(sent[0].requestID)
        model.setWatchdogEnabled(false)
        XCTAssertEqual(sent.count, 1, "已是目标值不重复发")
    }

    func testUpdaterTogglePersistsAndReportsPreferencesKey() {
        let defaults = makeDefaults()
        var sent: [SettingsHelperMessage] = []
        let model = makeModel(defaults: defaults) { sent.append($0) }
        let key = AppUpdaterSupport.autoCheckPreferencesKey(defaults: defaults)
        XCTAssertNotNil(key)
        let before = model.autoCheckEnabled
        model.setAutoCheckEnabled(!before)
        XCTAssertEqual(model.autoCheckEnabled, !before)
        XCTAssertEqual(AppUpdaterSupport.isAutoCheckEnabled(defaults: defaults), !before)
        XCTAssertEqual(sent, [SettingsHelperMessage(event: .settingsChanged, keys: [key])])
    }

    func testCheckForUpdatesSendsEvent() {
        var sent: [SettingsHelperMessage] = []
        let model = makeModel(defaults: makeDefaults()) { sent.append($0) }
        model.checkForUpdates()
        XCTAssertEqual(sent, [SettingsHelperMessage(event: .checkForUpdates)])
        XCTAssertFalse(model.updaterVersionText.isEmpty)
        XCTAssertFalse(model.autoCheckLabel.isEmpty)
        XCTAssertFalse(model.checkNowTitle.isEmpty)
    }
    #endif
}

// MARK: - 主进程侧 coordinator（依赖全注入）

@MainActor
final class SettingsHelperCoordinatorTests: XCTestCase {
    private final class Recorder {
        var events: [String] = []
    }

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    override func tearDown() {
        L10n.setLanguageOverride(nil)
        super.tearDown()
    }

    private func makeCoordinator(
        state: @escaping () -> SettingsHelperState = { SettingsHelperState(cookieCount: 2, hasProject: true) },
        recorder: Recorder = Recorder(),
        watchdogResult: Bool = true,
        watchdogHandler: ((Bool) -> Void)? = nil,
        hasWatchdogHandler: Bool = true,
        clearResult: Int = 5,
        hasUpdater: Bool = true
    ) -> SettingsHelperCoordinator {
        SettingsHelperCoordinator(dependencies: .init(
            state: state,
            applySettingsChange: { recorder.events.append("changed:\($0.joined(separator: ","))") },
            setWatchdogEnabled: hasWatchdogHandler ? { enabled in
                recorder.events.append("watchdog:\(enabled)")
                watchdogHandler?(enabled)
                return watchdogResult
            } : nil,
            clearCookies: {
                recorder.events.append("clearCookies")
                return clearResult
            },
            checkForUpdates: hasUpdater ? { recorder.events.append("checkForUpdates") } : nil,
            requestQuit: { recorder.events.append("quit") }
        ))
    }

    func testReadyPushesStateSnapshot() {
        let reaction = makeCoordinator().handle(SettingsHelperMessage(event: .ready, pid: 42))
        XCTAssertNil(reaction.reply)
        XCTAssertEqual(reaction.state, SettingsHelperState(cookieCount: 2, hasProject: true))
    }

    func testClosedDoesNothing() {
        let recorder = Recorder()
        let reaction = makeCoordinator(recorder: recorder).handle(SettingsHelperMessage(event: .closed))
        XCTAssertEqual(reaction, .none)
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testSettingsChangedForwardsKeys() {
        let recorder = Recorder()
        let reaction = makeCoordinator(recorder: recorder).handle(
            SettingsHelperMessage(event: .settingsChanged, keys: ["appLanguage", "editorFontSize"])
        )
        XCTAssertEqual(reaction, .none)
        XCTAssertEqual(recorder.events, ["changed:appLanguage,editorFontSize"])
    }

    func testSettingsChangedWithoutKeysForwardsEmpty() {
        let recorder = Recorder()
        _ = makeCoordinator(recorder: recorder).handle(SettingsHelperMessage(event: .settingsChanged))
        XCTAssertEqual(recorder.events, ["changed:"])
    }

    func testSetWatchdogInvokesHandlerRepliesAndPushesUpdatedState() {
        let recorder = Recorder()
        var enabled = true
        let coordinator = makeCoordinator(
            state: { SettingsHelperState(watchdogEnabled: enabled, watchdogStatus: enabled ? "enabled" : "disabled") },
            recorder: recorder,
            watchdogHandler: { enabled = $0 }
        )
        let reaction = coordinator.handle(SettingsHelperMessage(event: .setWatchdog, requestID: 3, enabled: false))
        XCTAssertEqual(recorder.events, ["watchdog:false"])
        XCTAssertEqual(reaction.reply?.command, .response)
        XCTAssertEqual(reaction.reply?.requestID, 3)
        XCTAssertEqual(reaction.reply?.ok, true)
        XCTAssertEqual(reaction.state?.watchdogEnabled, false, "推回的 state 是改后的权威值")
        XCTAssertEqual(reaction.state?.watchdogStatus, "disabled")
    }

    func testSetWatchdogFailureStillRepliesAndPushesState() {
        let recorder = Recorder()
        let reaction = makeCoordinator(recorder: recorder, watchdogResult: false).handle(
            SettingsHelperMessage(event: .setWatchdog, requestID: 4, enabled: true)
        )
        XCTAssertEqual(reaction.reply?.ok, false)
        XCTAssertEqual(reaction.reply?.requestID, 4)
        XCTAssertNotNil(reaction.state)
        XCTAssertEqual(recorder.events, ["watchdog:true"])
    }

    func testSetWatchdogWithoutHandlerReportsUnsupported() {
        let recorder = Recorder()
        let reaction = makeCoordinator(recorder: recorder, hasWatchdogHandler: false).handle(
            SettingsHelperMessage(event: .setWatchdog, requestID: 5, enabled: false)
        )
        XCTAssertEqual(reaction.reply?.ok, false)
        XCTAssertEqual(reaction.reply?.requestID, 5)
        XCTAssertTrue(recorder.events.isEmpty, "store 没有守护 handler，不调任何东西")
    }

    func testClearCookiesRepliesRemovedCountAndPushesState() {
        let recorder = Recorder()
        let reaction = makeCoordinator(recorder: recorder, clearResult: 3).handle(
            SettingsHelperMessage(event: .clearCookies, requestID: 6)
        )
        XCTAssertEqual(recorder.events, ["clearCookies"])
        XCTAssertEqual(reaction.reply?.command, .response)
        XCTAssertEqual(reaction.reply?.ok, true)
        XCTAssertEqual(reaction.reply?.removedCookies, 3)
        XCTAssertEqual(reaction.state?.cookieCount, 2, "state 由 state 闭包现取（真实接线里是清空后的值）")
    }

    func testCheckForUpdatesCallsHandlerAndToleratesMissingHandler() {
        let recorder = Recorder()
        _ = makeCoordinator(recorder: recorder).handle(SettingsHelperMessage(event: .checkForUpdates))
        XCTAssertEqual(recorder.events, ["checkForUpdates"])
        let store = Recorder()
        let reaction = makeCoordinator(recorder: store, hasUpdater: false).handle(SettingsHelperMessage(event: .checkForUpdates))
        XCTAssertEqual(reaction, .none)
        XCTAssertTrue(store.events.isEmpty)
    }

    func testRequestQuitCallsHandler() {
        let recorder = Recorder()
        _ = makeCoordinator(recorder: recorder).handle(SettingsHelperMessage(event: .requestQuit))
        XCTAssertEqual(recorder.events, ["quit"])
    }

    func testMessageWithoutEventIsIgnored() {
        let recorder = Recorder()
        XCTAssertEqual(makeCoordinator(recorder: recorder).handle(SettingsHelperMessage(command: .show)), .none)
        XCTAssertEqual(makeCoordinator(recorder: recorder).handle(SettingsHelperMessage(command: .response, requestID: 1)), .none)
        XCTAssertTrue(recorder.events.isEmpty)
    }
}

// MARK: - 主进程侧 controller（真进程：/bin/sh 假 helper 脚本）

@MainActor
final class SettingsHelperControllerTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    override func tearDown() {
        L10n.setLanguageOverride(nil)
        for url in tempDirectories { try? FileManager.default.removeItem(at: url) }
        tempDirectories.removeAll()
        super.tearDown()
    }

    private func writeScript(_ body: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-settings-helper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirectories.append(dir)
        let url = dir.appendingPathComponent("fake-helper.sh")
        try body.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func makeProcess(script: URL) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path]
        return process
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    /// 假 helper：收到出现的行就原样打印到 stdout（`echo "pong"` 那句），收到 `show` 打 ready，
    /// 读不到行（stdin 关闭）退出。
    private static let echoHelper = """
    while IFS= read -r line; do
      case "$line" in
        *pong*) printf '{"event":"closed"}\\n' ;;
        *'"command":"show"'*) printf '{"event":"ready","pid":1}\\n' ;;
      esac
    done
    exit 0
    """

    func testShowLaunchesHelperAndReceivesReady() async throws {
        let script = try writeScript(Self.echoHelper)
        var launches = 0
        var stateCalls = 0
        let coordinator = SettingsHelperCoordinator(dependencies: .init(
            state: { stateCalls += 1; return SettingsHelperState(cookieCount: 1) },
            applySettingsChange: { _ in },
            clearCookies: { 0 },
            requestQuit: {}
        ))
        let controller = SettingsHelperController(coordinator: coordinator) { launches += 1; return self.makeProcess(script: script) }
        let exited = expectation(description: "helper 退出")
        controller.onExit = { exited.fulfill() }

        XCTAssertFalse(controller.isRunning)
        controller.show()
        XCTAssertTrue(controller.isRunning, "show() 拉起 helper")
        let ready = await waitUntil { stateCalls >= 1 }
        XCTAssertTrue(ready, "helper 的 ready 事件 → coordinator 推 state")
        XCTAssertEqual(launches, 1)

        controller.shutdown()
        await fulfillment(of: [exited], timeout: 5)
        XCTAssertFalse(controller.isRunning, "helper 退出后清状态")
    }

    func testShowWhileRunningDoesNotLaunchTwice() async throws {
        let script = try writeScript(Self.echoHelper)
        var launches = 0
        var stateCalls = 0
        let coordinator = SettingsHelperCoordinator(dependencies: .init(
            state: { stateCalls += 1; return .empty },
            applySettingsChange: { _ in },
            clearCookies: { 0 },
            requestQuit: {}
        ))
        let controller = SettingsHelperController(coordinator: coordinator) { launches += 1; return self.makeProcess(script: script) }
        controller.show()
        let firstReady = await waitUntil { stateCalls >= 1 }
        XCTAssertTrue(firstReady)

        controller.show()
        let secondReady = await waitUntil { stateCalls >= 2 }
        XCTAssertTrue(secondReady, "已在跑 → 再发 show（helper 回 ready），不重新拉起")
        XCTAssertEqual(launches, 1, "只拉起一次")
        controller.shutdown()
    }

    func testHelperExitClearsStateAndNextShowRelaunches() async throws {
        // 假 helper：收到 show 就退出（模拟关窗 / 崩溃）
        let script = try writeScript("""
        IFS= read -r line
        printf '{"event":"ready","pid":1}\\n'
        exit 0
        """)
        var launches = 0
        var stateCalls = 0
        let coordinator = SettingsHelperCoordinator(dependencies: .init(
            state: { stateCalls += 1; return .empty },
            applySettingsChange: { _ in },
            clearCookies: { 0 },
            requestQuit: {}
        ))
        let controller = SettingsHelperController(coordinator: coordinator) { launches += 1; return self.makeProcess(script: script) }
        let firstExit = expectation(description: "第一次退出")
        controller.onExit = { firstExit.fulfill() }
        controller.show()
        await fulfillment(of: [firstExit], timeout: 5)
        XCTAssertFalse(controller.isRunning)

        let secondExit = expectation(description: "第二次退出")
        controller.onExit = { secondExit.fulfill() }
        controller.show()
        XCTAssertEqual(launches, 2, "helper 退出后下一次 show 重新拉起")
        await fulfillment(of: [secondExit], timeout: 5)
        XCTAssertEqual(stateCalls, 2)
    }

    func testEventsDispatchToCoordinatorAndRepliesFlow() async throws {
        let script = try writeScript("""
        IFS= read -r line
        printf '{"event":"ready","pid":1}\\n'
        printf '{"event":"settingsChanged","keys":["appLanguage"]}\\n'
        printf '{"event":"setWatchdog","requestID":11,"enabled":false}\\n'
        printf '{"event":"clearCookies","requestID":12}\\n'
        printf '{"event":"checkForUpdates"}\\n'
        printf '{"event":"requestQuit"}\\n'
        while IFS= read -r line; do :; done
        exit 0
        """)
        var changed: [[String]] = []
        var watchdogCalls: [Bool] = []
        var cleared = 0
        var updates = 0
        var quits = 0
        var states: [SettingsHelperState] = []
        let coordinator = SettingsHelperCoordinator(dependencies: .init(
            state: { let s = SettingsHelperState(cookieCount: states.count); states.append(s); return s },
            applySettingsChange: { changed.append($0) },
            setWatchdogEnabled: { watchdogCalls.append($0); return true },
            clearCookies: { cleared += 1; return 4 },
            checkForUpdates: { updates += 1 },
            requestQuit: { quits += 1 }
        ))
        let controller = SettingsHelperController(coordinator: coordinator) { self.makeProcess(script: script) }
        controller.show()
        let done = await waitUntil { quits >= 1 && changed.count >= 1 && watchdogCalls.count >= 1 && cleared >= 1 && updates >= 1 }
        XCTAssertTrue(done, "所有事件都送到了 coordinator")
        XCTAssertEqual(changed, [["appLanguage"]])
        XCTAssertEqual(watchdogCalls, [false])
        XCTAssertGreaterThanOrEqual(states.count, 3, "ready / setWatchdog / clearCookies 各推一次 state")
        controller.shutdown()
    }

    func testLaunchFailureDoesNotCrashAndClearsState() async {
        var exits = 0
        let coordinator = SettingsHelperCoordinator(dependencies: .init(
            state: { .empty }, applySettingsChange: { _ in }, clearCookies: { 0 }, requestQuit: {}
        ))
        let controller = SettingsHelperController(coordinator: coordinator) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/nonexistent/trequest-settings-helper-\(UUID().uuidString)")
            return process
        }
        let exited = expectation(description: "启动失败回调")
        controller.onExit = { exits += 1; exited.fulfill() }
        controller.show()
        await fulfillment(of: [exited], timeout: 5)
        XCTAssertEqual(exits, 1)
        XCTAssertFalse(controller.isRunning)
    }

    func testShutdownPreventsFurtherLaunches() async throws {
        let script = try writeScript(Self.echoHelper)
        var launches = 0
        let coordinator = SettingsHelperCoordinator(dependencies: .init(
            state: { .empty }, applySettingsChange: { _ in }, clearCookies: { 0 }, requestQuit: {}
        ))
        let controller = SettingsHelperController(coordinator: coordinator) { launches += 1; return self.makeProcess(script: script) }
        controller.shutdown()
        controller.show()
        XCTAssertFalse(controller.isRunning, "shutdown 后不再拉起")
        XCTAssertEqual(launches, 0)
    }

    // MARK: 默认进程配置 / 环境

    func testDefaultProcessArgumentsAndEnvironmentSanitization() {
        XCTAssertEqual(SettingsHelperController.processArguments(), ["--settings-helper"])
        #if !TREQUEST_STORE
        let sanitized = SettingsHelperController.sanitizedEnvironment([
            "TREQUEST_WATCHDOG_AGENT": "1",
            "PATH": "/usr/bin"
        ])
        XCTAssertNil(sanitized["TREQUEST_WATCHDOG_AGENT"], "helper 不能继承 watchdog agent 标记")
        XCTAssertEqual(sanitized["TREQUEST_SETTINGS_HELPER"], "1")
        XCTAssertEqual(sanitized["PATH"], "/usr/bin")
        XCTAssertEqual(WatchdogEnvironment.agentKeyName, WatchdogConstants.agentEnvironmentKey)
        XCTAssertEqual(WatchdogEnvironment.agentKeyName, "TREQUEST_WATCHDOG_AGENT")
        #else
        let sanitized = SettingsHelperController.sanitizedEnvironment(["PATH": "/usr/bin"])
        XCTAssertEqual(sanitized["TREQUEST_SETTINGS_HELPER"], "1", "store 变体没有守护：不剔任何环境变量")
        XCTAssertEqual(sanitized["PATH"], "/usr/bin")
        XCTAssertTrue(WatchdogEnvironment.agentKeyName.isEmpty, "store 二进制里不出现守护环境变量名")
        #endif
        XCTAssertTrue(SettingsHelperProtocol.shouldRun(
            arguments: ["tRequest"] + SettingsHelperController.processArguments(),
            environment: sanitized
        ))
    }
}

// MARK: - 主进程应用设置变更（语言 / revision）与源码接线

@MainActor
final class SettingsHelperAppIntegrationTests: XCTestCase {
    private var savedStandardLanguage: String?

    override func setUp() {
        super.setUp()
        savedStandardLanguage = UserDefaults.standard.string(forKey: L10n.defaultsKey)
        UserDefaults.standard.removeObject(forKey: L10n.defaultsKey)
        L10n.setLanguageOverride(nil)
        L10n.invalidateCache()
    }

    override func tearDown() {
        L10n.setLanguageOverride(nil)
        if let savedStandardLanguage {
            UserDefaults.standard.set(savedStandardLanguage, forKey: L10n.defaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: L10n.defaultsKey)
        }
        L10n.invalidateCache()
        super.tearDown()
    }

    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func readRepoFile(_ relativePath: String) throws -> String {
        try String(contentsOf: Self.repoRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }

    func testExternalLanguageChangeReloadsAppModel() {
        UserDefaults.standard.set("zh-Hans", forKey: L10n.defaultsKey)
        L10n.invalidateCache()
        let model = AppModel()
        XCTAssertEqual(model.appLanguage, .simplifiedChinese)
        XCTAssertEqual(model.projectName, "未打开项目")
        let before = model.externalSettingsRevision

        // 模拟 helper 写了 appLanguage 偏好（直接写标准 UserDefaults；主进程的 L10n 缓存还是旧的）
        UserDefaults.standard.set("en", forKey: L10n.defaultsKey)
        model.applyExternalSettingsChange(keys: ["appLanguage"])

        XCTAssertEqual(L10n.effectiveLanguage, "en")
        XCTAssertEqual(model.appLanguage, .english)
        XCTAssertEqual(model.projectName, "No Project")
        XCTAssertEqual(model.externalSettingsRevision, before + 1)
    }

    func testExternalNonLanguageChangeOnlyBumpsRevision() {
        UserDefaults.standard.set("zh-Hans", forKey: L10n.defaultsKey)
        L10n.invalidateCache()
        let model = AppModel()
        let before = model.externalSettingsRevision
        UserDefaults.standard.set(18.0, forKey: "editorFontSize")
        UserDefaults.standard.set(false, forKey: "showLineNumbers")
        model.applyExternalSettingsChange(keys: ["editorFontSize", "showLineNumbers"])
        XCTAssertEqual(model.appLanguage, .simplifiedChinese, "非语言键不改语言")
        XCTAssertEqual(model.externalSettingsRevision, before + 1)
    }

    func testExternalChangeNotificationClearsCacheAndPosts() {
        UserDefaults.standard.set("zh-Hans", forKey: L10n.defaultsKey)
        L10n.invalidateCache()
        XCTAssertEqual(L10n.effectiveLanguage, "zh-Hans")
        var notified = 0
        let token = NotificationCenter.default.addObserver(forName: L10n.didChangeNotification, object: nil, queue: nil) { _ in
            notified += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }
        UserDefaults.standard.set("en", forKey: L10n.defaultsKey)
        L10n.externalChangeNotification()
        XCTAssertEqual(L10n.effectiveLanguage, "en")
        XCTAssertEqual(notified, 1)
    }

    func testBridgeAppliesChangeThroughModelAndReportsState() {
        UserDefaults.standard.set("zh-Hans", forKey: L10n.defaultsKey)
        L10n.invalidateCache()
        let model = AppModel()
        let bridge = SettingsHelperBridge()
        bridge.model = model
        XCTAssertEqual(bridge.currentState().cookieCount, 0)
        XCTAssertFalse(bridge.currentState().hasProject)
        #if !TREQUEST_STORE
        XCTAssertNotNil(bridge.currentState().watchdogEnabled, "direct 变体有守护状态")
        #else
        XCTAssertNil(bridge.currentState().watchdogEnabled, "store 变体没有守护")
        #endif

        UserDefaults.standard.set("en", forKey: L10n.defaultsKey)
        bridge.applySettingsChange(keys: ["appLanguage"])
        XCTAssertEqual(model.appLanguage, .english)
        XCTAssertGreaterThan(model.externalSettingsRevision, 0)
    }

    // MARK: 源码接线断言

    func testMainEntryInterceptsSettingsHelperBeforeEverythingElse() throws {
        let app = try readRepoFile("Sources/TRequestApp/TRequestApp.swift")
        let helperIndex = try XCTUnwrap(app.range(of: "if SettingsHelper.shouldRun()"))
        let cliIndex = try XCTUnwrap(app.range(of: "CLIEntry.runIfRequested"))
        let selfTestIndex = try XCTUnwrap(app.range(of: "SelfTestEntry.runIfRequested"))
        let migrateIndex = try XCTUnwrap(app.range(of: "AppDataMigration.runIfNeeded"))
        XCTAssertLessThan(helperIndex.lowerBound, cliIndex.lowerBound)
        XCTAssertLessThan(helperIndex.lowerBound, selfTestIndex.lowerBound)
        XCTAssertLessThan(helperIndex.lowerBound, migrateIndex.lowerBound)
        XCTAssertTrue(app.contains("SettingsHelper.runAsHelperAndExit()"))
        #if !TREQUEST_STORE
        let agentIndex = try XCTUnwrap(app.range(of: "WatchdogAgent.shouldRun()"))
        XCTAssertLessThan(helperIndex.lowerBound, agentIndex.lowerBound, "helper 入口在 watchdog 判定之前")
        #endif
    }

    func testMainProcessHasNoSettingsSceneAndRoutesToHelper() throws {
        let app = try readRepoFile("Sources/TRequestApp/TRequestApp.swift")
        XCTAssertFalse(app.contains("\n        Settings {"), "主进程不再有 SwiftUI Settings 场景（不再创建 / 持有设置窗）")
        XCTAssertFalse(app.contains("SettingsView()"), "主进程不再构造 SettingsView")
        XCTAssertTrue(app.contains("SettingsHelperBridge.shared.show(model: model)"), "⌘, 菜单项转发给 helper")
        XCTAssertTrue(app.contains(".keyboardShortcut(\",\", modifiers: .command)"), "设置… 仍是 ⌘,")
        XCTAssertTrue(app.contains("SettingsHelperBridge.shared.shutdown()"), "正常退出关掉 helper")
        let willTerminate = try XCTUnwrap(app.range(of: "func applicationWillTerminate"))
        let shutdown = try XCTUnwrap(app.range(of: "SettingsHelperBridge.shared.shutdown()"))
        XCTAssertLessThan(willTerminate.lowerBound, shutdown.lowerBound)
    }

    func testSettingsViewDoesNotDependOnAppModel() throws {
        let view = try readRepoFile("Sources/TRequestApp/SettingsView.swift")
        XCTAssertFalse(view.contains("AppModel"), "设置视图不依赖主窗口模型")
        XCTAssertFalse(view.contains("EnvironmentObject"), "设置视图不读主进程环境对象")
        let model = try readRepoFile("Sources/TRequestApp/SettingsWindowModel.swift")
        XCTAssertFalse(model.contains("AppModel"), "设置窗数据模型不依赖主窗口模型")
        XCTAssertTrue(view.contains("SettingsWindowModel"), "数据来自 SettingsWindowModel")
        let windows = try readRepoFile("Sources/TRequestApp/AppWindows.swift")
        XCTAssertFalse(windows.contains("struct SettingsView"), "SettingsView 已从 AppWindows.swift 迁到 SettingsView.swift")
    }

    func testHelperProcessNeverTouchesWatchdogControllerOrUpdater() throws {
        let window = try readRepoFile("Sources/TRequestApp/SettingsHelperWindow.swift")
        XCTAssertFalse(window.contains("WatchdogController"), "helper 不做守护：不碰 WatchdogController")
        XCTAssertFalse(window.contains("SMAppService"), "helper 不登记 / 注销 LaunchAgent")
        XCTAssertFalse(window.contains("NSApp.terminate"), "helper 的 ⌘Q 转给主进程（requestQuit），不自己退")
        XCTAssertTrue(window.contains("setActivationPolicy(.accessory)"), "helper 不留 Dock 图标")
        XCTAssertTrue(window.contains("windowWillClose"), "关窗 → closed + 退出")
        let model = try readRepoFile("Sources/TRequestApp/SettingsWindowModel.swift")
        XCTAssertFalse(model.contains("AppUpdaterSupport.shared"), "helper 不创建更新器控制器（检查更新回主进程）")
    }

    #if !TREQUEST_STORE
    func testWatchdogIgnoresSettingsHelperProcesses() {
        XCTAssertFalse(WatchdogProcessProbe.isMainProcessCandidate(
            path: "/A/tRequest.app/Contents/MacOS/tRequest",
            expectedPath: "/A/tRequest.app/Contents/MacOS/tRequest",
            arguments: ["/A/tRequest.app/Contents/MacOS/tRequest", "--settings-helper"],
            ignoringArgumentsContaining: "--settings-helper"
        ), "带 --settings-helper 的进程不是主进程")
        XCTAssertTrue(WatchdogProcessProbe.isMainProcessCandidate(
            path: "/A/tRequest.app/Contents/MacOS/tRequest",
            expectedPath: "/A/tRequest.app/Contents/MacOS/tRequest",
            arguments: ["/A/tRequest.app/Contents/MacOS/tRequest"],
            ignoringArgumentsContaining: "--settings-helper"
        ))
        XCTAssertTrue(WatchdogProcessProbe.isMainProcessCandidate(
            path: "/A/tRequest.app/Contents/MacOS/tRequest",
            expectedPath: "/A/tRequest.app/Contents/MacOS/tRequest",
            arguments: nil,
            ignoringArgumentsContaining: "--settings-helper"
        ), "读不到参数时按主进程算（保守）")
        XCTAssertTrue(WatchdogProcessProbe.isMainProcessCandidate(
            path: "/A/tRequest.app/Contents/MacOS/tRequest",
            expectedPath: "/A/tRequest.app/Contents/MacOS/tRequest",
            arguments: ["/A/tRequest.app/Contents/MacOS/tRequest", "--settings-helper"],
            ignoringArgumentsContaining: nil
        ), "不传忽略标志时与旧行为一致")
        XCTAssertFalse(WatchdogProcessProbe.isMainProcessCandidate(
            path: "/B/tRequest.app/Contents/MacOS/tRequest",
            expectedPath: "/A/tRequest.app/Contents/MacOS/tRequest",
            arguments: nil,
            ignoringArgumentsContaining: "--settings-helper"
        ), "路径不同不算")
    }

    func testWatchdogProbeReadsOwnArguments() {
        let args = WatchdogProcessProbe.arguments(of: getpid())
        XCTAssertNotNil(args, "同进程可以读自己的 argv")
        XCTAssertNotNil(WatchdogProcessProbe.executablePath(of: getpid()))
        if let args {
            XCTAssertFalse(args.isEmpty)
            XCTAssertTrue(args.contains { $0.contains("xctest") || $0.contains("TRequest") || $0.contains("swift") || !$0.isEmpty })
        }
    }

    func testWatchdogProbeExcludesHelperLikeProcessWithSameExecutablePath() throws {
        // 复制一份 /bin/sh 到临时目录（可执行路径唯一），带 --settings-helper 起一个「像 helper 的进程」。
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-watchdog-helper-probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let executable = dir.appendingPathComponent("fake-trequest")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sh"), to: executable)

        let process = Process()
        process.executableURL = executable
        process.arguments = ["-c", "sleep 30", "--settings-helper"]
        try process.run()
        addTeardownBlock { if process.isRunning { process.terminate() } }

        let path = try XCTUnwrap(WatchdogProcessProbe.executablePath(of: process.processIdentifier))
        XCTAssertEqual(path, "/private" + executable.path, "proc_pidpath 给的是解析符号链接后的 /private/var/...")
        let args = WatchdogProcessProbe.arguments(of: process.processIdentifier)
        XCTAssertEqual(args?.contains("--settings-helper"), true, "能读到子进程命令行参数")

        XCTAssertFalse(
            WatchdogProcessProbe.isRunning(executablePath: path, excluding: getpid(),
                                           hintPid: process.processIdentifier,
                                           ignoringArgumentsContaining: "--settings-helper"),
            "同一可执行路径的 --settings-helper 进程不算主进程在跑"
        )
        XCTAssertTrue(
            WatchdogProcessProbe.isRunning(executablePath: path, excluding: getpid(),
                                           hintPid: process.processIdentifier),
            "不传忽略标志时与旧行为一致（同路径进程算主进程在跑）"
        )
    }
    #endif
}

/// 去掉 wire 编码末尾的换行，方便直接喂 `decode(line:)`。
private func withoutNewline(_ data: Data) -> Data {
    data.last == 0x0A ? data.dropLast() : data
}
