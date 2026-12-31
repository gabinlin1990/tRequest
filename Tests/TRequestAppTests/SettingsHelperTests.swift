import XCTest
import Foundation
import AppHelper
import AppWatchdog
import TRequestCore
@testable import TRequestApp

/// 公共包 AppHelper 的 JSON Lines 编解码器（消息类型是 tRequest 的 `SettingsHelperMessage`）。
private let settingsHelperCodec = JSONLineCodec<SettingsHelperMessage>()

/// 编码成一行（JSON + `\n`）；失败时退化成空（测试里不该发生）。
private func encodeLine(_ message: SettingsHelperMessage) -> Data {
    settingsHelperCodec.encodeLine(message) ?? Data()
}

/// 去掉编码末尾的换行，方便直接喂 `decodeLine`。
private func withoutNewline(_ data: Data) -> Data {
    data.last == 0x0A ? data.dropLast() : data
}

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
        let decoded = settingsHelperCodec.decodeLine(withoutNewline(encodeLine(.init(command: .show))))
        XCTAssertEqual(decoded, SettingsHelperMessage(command: .show))
    }

    func testWireRoundTripStateMessage() {
        let state = SettingsHelperState(cookieCount: 4, hasProject: true, watchdogEnabled: true,
                                        watchdogStatus: "enabled", watchdogDetail: nil,
                                        watchdogPausedRecovered: true)
        let message = SettingsHelperMessage(command: .state, state: state)
        XCTAssertEqual(settingsHelperCodec.decodeLine(withoutNewline(encodeLine(message))), message)
    }

    func testWireRoundTripSettingsChangedEvent() {
        let message = SettingsHelperMessage(event: .settingsChanged, keys: ["appLanguage", "editorFontSize"])
        XCTAssertEqual(settingsHelperCodec.decodeLine(withoutNewline(encodeLine(message))), message)
    }

    func testWireRoundTripRequestsWithRequestID() {
        let watchdog = SettingsHelperMessage(event: .setWatchdog, requestID: 7, enabled: false)
        XCTAssertEqual(settingsHelperCodec.decodeLine(withoutNewline(encodeLine(watchdog))), watchdog)
        let clear = SettingsHelperMessage(event: .clearCookies, requestID: 8)
        XCTAssertEqual(settingsHelperCodec.decodeLine(withoutNewline(encodeLine(clear))), clear)
        let reply = SettingsHelperMessage(command: .response, requestID: 8, ok: true, removedCookies: 3)
        XCTAssertEqual(settingsHelperCodec.decodeLine(withoutNewline(encodeLine(reply))), reply)
        let ready = SettingsHelperMessage(event: .ready, pid: 1234)
        XCTAssertEqual(settingsHelperCodec.decodeLine(withoutNewline(encodeLine(ready))), ready)
    }

    func testWireDecodeRejectsEmptyAndGarbage() {
        XCTAssertNil(settingsHelperCodec.decodeLine(Data()))
        XCTAssertNil(settingsHelperCodec.decodeLine(Data("not json".utf8)))
        XCTAssertNil(settingsHelperCodec.decodeLine(Data("{\"command\":\"bogus\"}".utf8)), "未知 command 解不出")
        XCTAssertNil(settingsHelperCodec.decodeLine(Data("[1,2,3]".utf8)))
    }

    func testWireDecodeToleratesUnknownFields() {
        let line = Data("{\"command\":\"show\",\"futureField\":42,\"nested\":{\"a\":1}}".utf8)
        XCTAssertEqual(settingsHelperCodec.decodeLine(line), SettingsHelperMessage(command: .show))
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
        var buffer = JSONLineBuffer<SettingsHelperMessage>()
        let first = encodeLine(SettingsHelperMessage(command: .show))
        let second = encodeLine(SettingsHelperMessage(event: .closed))
        var combined = Data()
        combined.append(first)
        combined.append(second)
        // 前两条之间切半：一次喂 1.5 行 + 再喂剩下的
        let split = combined.count - 3
        buffer.append(combined.prefix(split))
        XCTAssertEqual(buffer.nextMessage(), SettingsHelperMessage(command: .show))
        XCTAssertNil(buffer.nextMessage(), "半行还不成消息")
        XCTAssertGreaterThan(buffer.bufferedByteCount, 0)
        buffer.append(combined.suffix(from: split))
        XCTAssertEqual(buffer.nextMessage(), SettingsHelperMessage(event: .closed))
        XCTAssertNil(buffer.nextMessage())
        XCTAssertEqual(buffer.bufferedByteCount, 0)
    }

    func testLineBufferDecodesByteByByte() {
        var buffer = JSONLineBuffer<SettingsHelperMessage>()
        var decoded: [SettingsHelperMessage] = []
        let data = encodeLine(SettingsHelperMessage(event: .settingsChanged, keys: ["appLanguage"]))
            + encodeLine(SettingsHelperMessage(command: .quit))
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
        var buffer = JSONLineBuffer<SettingsHelperMessage>()
        var data = Data()
        data.append(Data("\n".utf8))
        data.append(Data("garbage\n".utf8))
        data.append(Data("{\"foo\":1}\n".utf8))       // 合法 JSON 解成全空消息（收发两端都忽略：没有 command/event）
        data.append(Data("{\"command\":\"nope\"}\n".utf8)) // 未知 command → 解不出
        data.append(encodeLine(SettingsHelperMessage(command: .show)))
        data.append(Data("  \r\n".utf8))
        buffer.append(data)
        XCTAssertEqual(buffer.nextMessage(), SettingsHelperMessage(), "空消息由调用方忽略")
        XCTAssertEqual(buffer.nextMessage(), SettingsHelperMessage(command: .show))
        XCTAssertNil(buffer.nextMessage())
    }

    func testLineBufferDropsOversizedLineWithoutNewline() {
        // 包默认单行上限 8 MiB；这里用 64 字节的小上限测「超长行整行丢弃、不影响后续行」。
        var buffer = JSONLineBuffer<SettingsHelperMessage>(maxLineBytes: 64)
        buffer.append(Data(repeating: 0x41, count: 80))
        XCTAssertNil(buffer.nextMessage(), "没有换行的超长垃圾行被整行丢弃")
        XCTAssertEqual(buffer.bufferedByteCount, 0, "没有换行的超长垃圾行直接丢掉，防止内存无限涨")
        buffer.append(Data("\n".utf8))
        buffer.append(encodeLine(SettingsHelperMessage(command: .show)))
        XCTAssertEqual(buffer.nextMessage(), SettingsHelperMessage(command: .show))
        XCTAssertEqual(LineSplitter.defaultMaxLineBytes, 8 * 1024 * 1024, "包默认单行上限")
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
        XCTAssertEqual(SettingsHelperKeys.watchdogEnabled, TRequestWatchdog.configuration.enabledDefaultsKey)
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
        let cases: [(AppWatchdog.WatchdogController.Status, SettingsWatchdogStatus, String?)] = [
            (.unsupported, .unsupported, nil),
            (.disabled, .disabled, nil),
            (.enabled, .enabled, nil),
            (.requiresApproval, .requiresApproval, nil),
            (.notRegistered, .notRegistered, nil),
            (.failed("x"), .failed, "x")
        ]
        for (status, wire, detail) in cases {
            XCTAssertEqual(
                TRequestWatchdog.statusText(for: status),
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

    // MARK: 超时范围校验（1…3600 秒）

    func testTimeoutAcceptsRangeBoundaries() {
        let defaults = makeDefaults()
        var sent: [SettingsHelperMessage] = []
        let model = makeModel(defaults: defaults) { sent.append($0) }
        model.setTimeoutSeconds(1)
        XCTAssertEqual(model.timeoutSeconds, 1)
        XCTAssertEqual(defaults.double(forKey: "requestTimeoutSeconds"), 1)
        XCTAssertNil(model.timeoutValidationMessage)
        model.setTimeoutSeconds(3600)
        XCTAssertEqual(model.timeoutSeconds, 3600)
        XCTAssertEqual(defaults.double(forKey: "requestTimeoutSeconds"), 3600)
        XCTAssertNil(model.timeoutValidationMessage)
        XCTAssertEqual(sent.count, 2)
        for bad in [3601.0, 30_303_030.0, 0.5, 0, -5, .nan, .infinity, -.infinity] {
            XCTAssertFalse(RequestTimeoutLimit.isAllowed(bad), "\(bad) 不该在允许范围内")
        }
    }

    func testTimeoutOutOfRangeIsRejectedNotPersistedAndReported() {
        let defaults = makeDefaults()
        var sent: [SettingsHelperMessage] = []
        let model = makeModel(defaults: defaults) { sent.append($0) }
        model.setTimeoutSeconds(30)
        XCTAssertEqual(model.timeoutSeconds, 30)
        XCTAssertNil(model.timeoutValidationMessage)
        sent.removeAll()

        var rejections = 0
        for bad in [30_303_030.0, 3601.0, 0.5, 0.0, -5.0, .nan, .infinity] {
            model.setTimeoutSeconds(bad)
            rejections += 1
            XCTAssertEqual(model.timeoutSeconds, 30, "超范围 \(bad) 拒绝写入，已保存的值不动")
            XCTAssertEqual(defaults.double(forKey: "requestTimeoutSeconds"), 30, "超范围 \(bad) 不写进偏好")
            XCTAssertEqual(model.timeoutRejectedEditCount, rejections, "每次拒绝 +1（设置页用它把输入框弹回旧值）")
            XCTAssertEqual(model.timeoutValidationMessage, model.timeoutRangeMessage)
            XCTAssertTrue(model.timeoutValidationMessage?.contains("1–3600") ?? false, "提示里写清允许范围")
            XCTAssertTrue(sent.isEmpty, "被拒绝的输入不通知主进程")
        }

        // 再填合法值：写入成功并清掉提示
        model.setTimeoutSeconds(45)
        XCTAssertEqual(model.timeoutSeconds, 45)
        XCTAssertEqual(defaults.double(forKey: "requestTimeoutSeconds"), 45)
        XCTAssertNil(model.timeoutValidationMessage)
        XCTAssertEqual(model.timeoutRejectedEditCount, rejections, "合法输入不再 +1")
        XCTAssertEqual(sent, [SettingsHelperMessage(event: .settingsChanged, keys: ["requestTimeoutSeconds"])])
    }

    func testTimeoutRangeMessageIsBilingual() {
        let defaults = makeDefaults()
        let model = makeModel(defaults: defaults)

        L10n.setLanguageOverride(.simplifiedChinese)
        model.setTimeoutSeconds(30_303_030)
        XCTAssertEqual(model.timeoutValidationMessage, "超时需为 1–3600 秒之间的数值，未保存。")

        L10n.setLanguageOverride(.english)
        model.setTimeoutSeconds(30_303_030)
        XCTAssertEqual(model.timeoutValidationMessage, "Timeout must be a number between 1 and 3600 seconds. Not saved.")
        let hasCJK = model.timeoutValidationMessage?.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) } ?? true
        XCTAssertFalse(hasCJK, "英文提示不含中文")
    }

    // MARK: 输入框文本（字符串输入，不用 format: .number）

    func testTimeoutEditTextHasNoGroupingSeparatorsOrDecimals() {
        // 输入框显示文本不带千分位（带逗号的话键入时会被格式挤乱，见 commitTimeoutText 测试）
        XCTAssertEqual(SettingsWindowModel.timeoutEditText(3600), "3600")
        XCTAssertEqual(SettingsWindowModel.timeoutEditText(60), "60")
        XCTAssertEqual(SettingsWindowModel.timeoutEditText(30_303_030), "3600", "旧偏好里的超范围值先兜底再显示")
        XCTAssertEqual(SettingsWindowModel.timeoutEditText(1), "1")
        XCTAssertEqual(SettingsWindowModel.timeoutEditText(12.5), "12.5")
        for text in ["1", "60", "3600", "12.5"] {
            XCTAssertFalse(text.contains(","), "不能有千分位逗号")
        }
    }

    func testTimeoutInputParsesOnlyPlainNumbers() {
        XCTAssertEqual(SettingsWindowModel.parseTimeoutInput("90"), 90)
        XCTAssertEqual(SettingsWindowModel.parseTimeoutInput(" 3600 "), 3600)
        XCTAssertEqual(SettingsWindowModel.parseTimeoutInput("1"), 1)
        XCTAssertEqual(SettingsWindowModel.parseTimeoutInput("12.5"), 12.5)
        XCTAssertNil(SettingsWindowModel.parseTimeoutInput(""))
        XCTAssertNil(SettingsWindowModel.parseTimeoutInput("   "))
        XCTAssertNil(SettingsWindowModel.parseTimeoutInput("abc"))
        XCTAssertNil(SettingsWindowModel.parseTimeoutInput("90s"))
        XCTAssertNil(SettingsWindowModel.parseTimeoutInput("1,234"), "千分位逗号不认")
        XCTAssertNil(SettingsWindowModel.parseTimeoutInput("1e3"))
        XCTAssertNil(SettingsWindowModel.parseTimeoutInput("-5"))
        XCTAssertNil(SettingsWindowModel.parseTimeoutInput("nan"))
        XCTAssertNil(SettingsWindowModel.parseTimeoutInput("inf"))
        XCTAssertNil(SettingsWindowModel.parseTimeoutInput("."))
        XCTAssertNil(SettingsWindowModel.parseTimeoutInput("9.9.9"))
    }

    func testCommitTimeoutTextRejectsTypedOutOfRangeAndReturnsSavedValue() {
        // 实机 bug：TextField(value:format:) 键入时插逗号 → 打 30303030 变成 3,030 被当成 3030 存下去。
        // 字符串输入 + 提交时校验：30303030 原样保留到提交 → 拒绝 → 文本弹回旧值。
        let defaults = makeDefaults()
        var sent: [SettingsHelperMessage] = []
        let model = makeModel(defaults: defaults) { sent.append($0) }
        model.setTimeoutSeconds(90)
        sent.removeAll()

        for bad in ["30303030", "0", "abc", "", "   ", "3601", "1,234", "-5", "90.5.5"] {
            let shown = model.commitTimeoutText(bad)
            XCTAssertEqual(shown, "90", "「\(bad)」被拒绝后输入框弹回已保存的值")
            XCTAssertEqual(model.timeoutSeconds, 90)
            XCTAssertEqual(defaults.double(forKey: "requestTimeoutSeconds"), 90, "「\(bad)」不写进偏好")
            XCTAssertEqual(model.timeoutValidationMessage, model.timeoutRangeMessage, "「\(bad)」给红字提示")
            XCTAssertTrue(sent.isEmpty, "「\(bad)」不通知主进程")
        }
        XCTAssertEqual(model.timeoutRejectedEditCount, 9, "每次拒绝 +1")

        // 合法值：写盘、清提示、文本规范成新值
        XCTAssertEqual(model.commitTimeoutText(" 3600 "), "3600")
        XCTAssertEqual(model.timeoutSeconds, 3600)
        XCTAssertEqual(defaults.double(forKey: "requestTimeoutSeconds"), 3600)
        XCTAssertNil(model.timeoutValidationMessage)
        XCTAssertEqual(model.commitTimeoutText("1"), "1")
        XCTAssertEqual(model.timeoutSeconds, 1)
        XCTAssertEqual(model.commitTimeoutText("12.5"), "12.5")
        XCTAssertEqual(model.timeoutSeconds, 12.5)
        XCTAssertEqual(defaults.double(forKey: "requestTimeoutSeconds"), 12.5)
        XCTAssertEqual(sent.count, 3, "三次合法提交各报一次 settingsChanged")
    }

    func testStoredTimeoutOutOfRangeIsClampedOnLoad() {
        // 旧版本没上限校验：偏好里可能留着 30303030 → 读出来夹到 3600（不能「永远不超时」）
        let defaults = makeDefaults()
        defaults.set(30_303_030.0, forKey: "requestTimeoutSeconds")
        XCTAssertEqual(makeModel(defaults: defaults).timeoutSeconds, 3600)

        defaults.set(3601.0, forKey: "requestTimeoutSeconds")
        XCTAssertEqual(makeModel(defaults: defaults).timeoutSeconds, 3600)

        defaults.set(3600.0, forKey: "requestTimeoutSeconds")
        XCTAssertEqual(makeModel(defaults: defaults).timeoutSeconds, 3600)

        // > 0 但小于下限（1 秒）→ 夹到 1
        defaults.set(0.5, forKey: "requestTimeoutSeconds")
        XCTAssertEqual(makeModel(defaults: defaults).timeoutSeconds, 1)

        // ≤ 0 → 默认 60
        defaults.set(-1.0, forKey: "requestTimeoutSeconds")
        XCTAssertEqual(makeModel(defaults: defaults).timeoutSeconds, 60)

        defaults.set(0.0, forKey: "requestTimeoutSeconds")
        XCTAssertEqual(makeModel(defaults: defaults).timeoutSeconds, 60)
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

// MARK: - 主进程侧 controller（真进程：/bin/sh 假 helper 脚本；骨架走公共包 AppHelper）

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

    /// 写一个假 helper 脚本（`/bin/sh <script>`）；脚本开头自带「每次启动往 `<script>.launches` 追加一行」。
    private func writeScript(_ body: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-settings-helper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirectories.append(dir)
        let url = dir.appendingPathComponent("fake-helper.sh")
        let full = "#!/bin/sh\nprintf 'x\\n' >> \"$0.launches\"\n" + body
        try full.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// 假 helper 被启动了几次（脚本每次启动都追加一行）。
    private func launchCount(_ script: URL) -> Int {
        let text = (try? String(contentsOf: URL(fileURLWithPath: script.path + ".launches"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").count
    }

    /// 指向假 helper 脚本的启动配置（等价于 `HelperLauncher.defaultConfiguration` 把可执行文件换成 `/bin/sh`）。
    private func launchConfiguration(script: URL) -> HelperLaunchConfiguration {
        HelperLaunchConfiguration(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: [script.path],
            environment: ProcessInfo.processInfo.environment
        )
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
        var stateCalls = 0
        let coordinator = SettingsHelperCoordinator(dependencies: .init(
            state: { stateCalls += 1; return SettingsHelperState(cookieCount: 1) },
            applySettingsChange: { _ in },
            clearCookies: { 0 },
            requestQuit: {}
        ))
        let controller = SettingsHelperController(coordinator: coordinator,
                                                  launchConfiguration: launchConfiguration(script: script))
        let exited = expectation(description: "helper 退出")
        controller.onExit = { _ in exited.fulfill() }

        XCTAssertFalse(controller.isRunning)
        controller.show()
        XCTAssertTrue(controller.isRunning, "show() 拉起 helper")
        let ready = await waitUntil { stateCalls >= 1 }
        XCTAssertTrue(ready, "helper 的 ready 事件 → coordinator 推 state")
        XCTAssertEqual(launchCount(script), 1)

        controller.shutdown()
        await fulfillment(of: [exited], timeout: 5)
        XCTAssertFalse(controller.isRunning, "helper 退出后清状态")
        XCTAssertEqual(controller.lastExitStatus?.reason, .exited)
        XCTAssertEqual(controller.lastExitStatus?.shutdownRequested, true, "主进程主动 shutdown() 关的 stdin")
    }

    func testShowWhileRunningDoesNotLaunchTwice() async throws {
        let script = try writeScript(Self.echoHelper)
        var stateCalls = 0
        let coordinator = SettingsHelperCoordinator(dependencies: .init(
            state: { stateCalls += 1; return .empty },
            applySettingsChange: { _ in },
            clearCookies: { 0 },
            requestQuit: {}
        ))
        let controller = SettingsHelperController(coordinator: coordinator,
                                                  launchConfiguration: launchConfiguration(script: script))
        controller.show()
        let firstReady = await waitUntil { stateCalls >= 1 }
        XCTAssertTrue(firstReady)

        controller.show()
        let secondReady = await waitUntil { stateCalls >= 2 }
        XCTAssertTrue(secondReady, "已在跑 → 再发 show（helper 回 ready），不重新拉起")
        XCTAssertEqual(launchCount(script), 1, "只拉起一次")
        controller.shutdown()
    }

    func testHelperExitClearsStateAndNextShowRelaunches() async throws {
        // 假 helper：收到 show 就退出（模拟关窗 / 崩溃）
        let script = try writeScript("""
        IFS= read -r line
        printf '{"event":"ready","pid":1}\\n'
        exit 0
        """)
        var stateCalls = 0
        let coordinator = SettingsHelperCoordinator(dependencies: .init(
            state: { stateCalls += 1; return .empty },
            applySettingsChange: { _ in },
            clearCookies: { 0 },
            requestQuit: {}
        ))
        let controller = SettingsHelperController(coordinator: coordinator,
                                                  launchConfiguration: launchConfiguration(script: script))
        let firstExit = expectation(description: "第一次退出")
        controller.onExit = { _ in firstExit.fulfill() }
        controller.show()
        await fulfillment(of: [firstExit], timeout: 5)
        XCTAssertFalse(controller.isRunning)
        XCTAssertEqual(controller.lastExitStatus?.reason, .exited)
        XCTAssertEqual(controller.lastExitStatus?.code, 0)
        XCTAssertEqual(controller.lastExitStatus?.shutdownRequested, false)

        let secondExit = expectation(description: "第二次退出")
        controller.onExit = { _ in secondExit.fulfill() }
        controller.show()
        await fulfillment(of: [secondExit], timeout: 5)
        XCTAssertEqual(launchCount(script), 2, "helper 退出后下一次 show 重新拉起")
        XCTAssertEqual(stateCalls, 2)
        XCTAssertEqual(controller.lastExitStatus?.code, 0)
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
        let controller = SettingsHelperController(coordinator: coordinator,
                                                  launchConfiguration: launchConfiguration(script: script))
        controller.show()
        let done = await waitUntil { quits >= 1 && changed.count >= 1 && watchdogCalls.count >= 1 && cleared >= 1 && updates >= 1 }
        XCTAssertTrue(done, "所有事件都送到了 coordinator")
        XCTAssertEqual(changed, [["appLanguage"]])
        XCTAssertEqual(watchdogCalls, [false])
        XCTAssertGreaterThanOrEqual(states.count, 3, "ready / setWatchdog / clearCookies 各推一次 state")
        controller.shutdown()
    }

    func testGarbageLinesAreSkippedWithoutBreakingDispatch() async throws {
        let script = try writeScript("""
        IFS= read -r line
        printf '\\n'
        printf 'not json\\n'
        printf '{"command":"bogus"}\\n'
        printf '{"unknownField":1}\\n'
        printf '[1,2,3]\\n'
        printf '{"event":"ready","pid":1}\\n'
        while IFS= read -r line; do :; done
        exit 0
        """)
        var stateCalls = 0
        let coordinator = SettingsHelperCoordinator(dependencies: .init(
            state: { stateCalls += 1; return .empty },
            applySettingsChange: { _ in },
            clearCookies: { 0 },
            requestQuit: {}
        ))
        let controller = SettingsHelperController(coordinator: coordinator,
                                                  launchConfiguration: launchConfiguration(script: script))
        controller.show()
        let ready = await waitUntil { stateCalls >= 1 }
        XCTAssertTrue(ready, "坏行 / 空行 / 未知消息按 AppHelper 的 JSONLineBuffer 跳过，后续合法消息照常处理")
        XCTAssertEqual(stateCalls, 1, "全空消息 `{\"unknownField\":1}` 不触发任何事件")
        controller.shutdown()
    }

    func testLaunchFailureDoesNotCrashAndClearsState() async {
        let missing = URL(fileURLWithPath: "/nonexistent/trequest-settings-helper-\(UUID().uuidString)")
        var exits = 0
        let coordinator = SettingsHelperCoordinator(dependencies: .init(
            state: { .empty }, applySettingsChange: { _ in }, clearCookies: { 0 }, requestQuit: {}
        ))
        let configuration = HelperLaunchConfiguration(executableURL: missing, arguments: ["--settings-helper"], environment: [:])
        let controller = SettingsHelperController(coordinator: coordinator, launchConfiguration: configuration)
        let exited = expectation(description: "启动失败回调")
        controller.onExit = { _ in exits += 1; exited.fulfill() }
        controller.show()
        await fulfillment(of: [exited], timeout: 5)
        XCTAssertEqual(exits, 1)
        XCTAssertEqual(controller.lastExitStatus?.reason, .launchFailed)
        XCTAssertFalse(controller.isRunning)
    }

    func testSignalExitIsReportedAsUncaughtSignal() async throws {
        // 假 helper：收到 show 后自杀（kill -9）→ 包客户端归为 uncaughtSignal；下一次 show 照样能重拉。
        let script = try writeScript("""
        IFS= read -r line
        printf '{"event":"ready","pid":1}\\n'
        kill -9 $$
        """)
        var stateCalls = 0
        let coordinator = SettingsHelperCoordinator(dependencies: .init(
            state: { stateCalls += 1; return .empty },
            applySettingsChange: { _ in },
            clearCookies: { 0 },
            requestQuit: {}
        ))
        let controller = SettingsHelperController(coordinator: coordinator,
                                                  launchConfiguration: launchConfiguration(script: script))
        let exited = expectation(description: "helper 被信号杀")
        let secondExit = expectation(description: "重拉后又被信号杀")
        var exits = 0
        controller.onExit = { _ in
            exits += 1
            if exits == 1 { exited.fulfill() } else if exits == 2 { secondExit.fulfill() }
        }
        controller.show()
        await fulfillment(of: [exited], timeout: 5)
        XCTAssertEqual(controller.lastExitStatus?.reason, .uncaughtSignal)
        XCTAssertEqual(controller.lastExitStatus?.signal, 9)
        XCTAssertEqual(controller.lastExitStatus?.shutdownRequested, false)
        XCTAssertFalse(controller.isRunning)

        controller.show()
        await fulfillment(of: [secondExit], timeout: 5)
        XCTAssertEqual(launchCount(script), 2, "崩溃 / 被杀后下一次 show 重新拉起")
        XCTAssertGreaterThanOrEqual(stateCalls, 2)
    }

    func testShutdownPreventsFurtherLaunches() async throws {
        let script = try writeScript(Self.echoHelper)
        let coordinator = SettingsHelperCoordinator(dependencies: .init(
            state: { .empty }, applySettingsChange: { _ in }, clearCookies: { 0 }, requestQuit: {}
        ))
        let controller = SettingsHelperController(coordinator: coordinator,
                                                  launchConfiguration: launchConfiguration(script: script))
        controller.shutdown()
        controller.show()
        XCTAssertFalse(controller.isRunning, "shutdown 后不再拉起")
        XCTAssertEqual(launchCount(script), 0)
    }

    // MARK: 默认启动配置 / 环境（AppHelper 的 HelperEndpoint + HelperLauncher）

    func testDefaultLaunchConfigurationArgumentsAndEnvironmentSanitization() {
        XCTAssertEqual(SettingsHelperController.processArguments(), ["--settings-helper"])
        XCTAssertEqual(SettingsHelperProtocol.endpoint.launchArguments(), ["--settings-helper"])
        #if !TREQUEST_STORE
        let sanitized = SettingsHelperController.sanitizedEnvironment([
            "TREQUEST_WATCHDOG_AGENT": "1",
            "PATH": "/usr/bin"
        ])
        XCTAssertNil(sanitized["TREQUEST_WATCHDOG_AGENT"], "helper 不能继承 watchdog agent 标记")
        XCTAssertEqual(sanitized["TREQUEST_SETTINGS_HELPER"], "1")
        XCTAssertEqual(sanitized["PATH"], "/usr/bin")
        XCTAssertEqual(WatchdogEnvironment.agentKeyName, TRequestWatchdog.configuration.agentEnvironmentKey)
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

        let configuration = SettingsHelperController.defaultLaunchConfiguration(
            baseEnvironment: ["TREQUEST_WATCHDOG_AGENT": "1", "PATH": "/usr/bin"]
        )
        XCTAssertEqual(configuration.arguments, ["--settings-helper"])
        XCTAssertEqual(configuration.environment["TREQUEST_SETTINGS_HELPER"], "1")
        XCTAssertEqual(configuration.environment["PATH"], "/usr/bin")
        #if !TREQUEST_STORE
        XCTAssertNil(configuration.environment["TREQUEST_WATCHDOG_AGENT"])
        #endif
        XCTAssertNotNil(configuration.executableURL)
        XCTAssertEqual(configuration.executableURL, HelperLauncher.currentExecutableURL ?? configuration.executableURL)
        XCTAssertTrue(HelperEndpoint(flag: "--settings-helper", envKey: "TREQUEST_SETTINGS_HELPER").shouldRun(
            arguments: [configuration.executableURL.path] + configuration.arguments,
            environment: configuration.environment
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
        let agentIndex = try XCTUnwrap(app.range(of: "TRequestWatchdog.agentShouldRun()"))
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

    func testSettingsHelperIPCUsesAppHelperPackage() throws {
        // IPC / 生命周期骨架由公共包 AppHelper 提供；#99 自写的写通道 / 切行 / Process 管理已删除。
        let protocolFile = try readRepoFile("Sources/TRequestApp/SettingsHelperProtocol.swift")
        XCTAssertTrue(protocolFile.contains("import AppHelper"))
        XCTAssertTrue(protocolFile.contains("HelperEndpoint(flag: \"--settings-helper\", envKey: \"TREQUEST_SETTINGS_HELPER\")"),
                      "入口约定走包 HelperEndpoint")
        XCTAssertFalse(protocolFile.contains("SettingsHelperWire"), "自写 JSON Lines 编解码已删（改用包 JSONLineCodec）")
        XCTAssertFalse(protocolFile.contains("SettingsHelperLineBuffer"), "自写切行已删（改用包 JSONLineBuffer / LineSplitter）")
        let controller = try readRepoFile("Sources/TRequestApp/SettingsHelperController.swift")
        XCTAssertTrue(controller.contains("HelperProcessClient<SettingsHelperMessage>"), "进程管理走包 HelperProcessClient")
        XCTAssertTrue(controller.contains("HelperLauncher.defaultConfiguration"), "启动配置走包 HelperLauncher")
        XCTAssertTrue(controller.contains("endpoint.launchingEnvironment"), "环境令牌走包 HelperEndpoint")
        XCTAssertFalse(controller.contains("SettingsHelperWriteChannel"), "自写 stdin 写通道已删（改用包 HelperStdinChannel / HelperWriteChannel）")
        XCTAssertFalse(controller.contains("SettingsHelperStdinChannel"))
        XCTAssertFalse(controller.contains("SettingsHelperLineReader"))
        XCTAssertFalse(controller.contains("Process()"), "自写 Process 拉起已删")
        let window = try readRepoFile("Sources/TRequestApp/SettingsHelperWindow.swift")
        XCTAssertTrue(window.contains("HelperHost<SettingsHelperMessage>"), "helper 侧读 stdin / 写 stdout 走包 HelperHost")
        XCTAssertFalse(window.contains("DispatchSource.makeReadSource"), "自写 stdin 读源已删")
        XCTAssertFalse(window.contains("SettingsHelperWire"), "自写 stdout 写通道已删")
        XCTAssertFalse(window.contains("lineBuffer"), "自写切行缓冲已删")
        let bridge = try readRepoFile("Sources/TRequestApp/SettingsHelperBridge.swift")
        XCTAssertTrue(bridge.contains("TRequestWatchdogController.shared"), "设置开关 → 主进程守护控制器的接线保留")
    }

}

