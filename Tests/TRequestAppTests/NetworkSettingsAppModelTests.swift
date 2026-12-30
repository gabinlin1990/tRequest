import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// App 侧网络设置：设置存储 / 设置窗模型（不碰真实 Keychain）、
/// AppModel 发送路径采用请求级超时 / 重定向覆盖与 `networkSettingsProvider`。
@MainActor
final class NetworkSettingsAppModelTests: XCTestCase {

    override func setUp() {
        L10n.setLanguageOverride(.simplifiedChinese)
        super.setUp()
        HistoryStubURLProtocol.reset()
    }

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-network-app-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func makeStore() -> (NetworkSettingsStore, UserDefaults, String, InMemoryNetworkSecretStore) {
        let suite = "trequest.network.app.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let secrets = InMemoryNetworkSecretStore()
        let store = NetworkSettingsStore(defaults: defaults, secrets: secrets)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
        }
        return (store, defaults, suite, secrets)
    }

    private func waitUntil(
        timeout: TimeInterval = 4,
        _ condition: @escaping () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    // MARK: - 设置窗模型（NetworkSettingsModel）

    func testSettingsModelSavesAndReloadsWithoutPlaintextPasswordsInDefaults() throws {
        let (store, defaults, _, secrets) = makeStore()
        let model = NetworkSettingsModel(store: store)
        XCTAssertEqual(model.proxyMode, .system, "默认跟随系统")
        XCTAssertFalse(model.allowInsecureTLS)

        model.proxyMode = .manual
        model.proxyKind = .http
        model.proxyHost = "proxy.local"
        model.proxyPortText = "8080"
        model.proxyUsername = "alice"
        model.proxyPassword = "proxy-secret"
        model.certificatePath = "/tmp/client.p12"
        model.certificatePassword = "p12-secret"
        model.allowInsecureTLS = true
        let pinA = String(repeating: "ab", count: 32)
        let pinB = String(repeating: "cd", count: 32)
        model.pinnedFingerprintsText = "\(pinA)\n\(pinB)"
        XCTAssertTrue(model.save(), "合法设置应保存成功：\(model.validationMessage ?? "")")

        let raw = String(decoding: try XCTUnwrap(defaults.data(forKey: NetworkSettingsStore.defaultsKey)), as: UTF8.self)
        XCTAssertFalse(raw.contains("proxy-secret"), "代理密码不写进 UserDefaults")
        XCTAssertFalse(raw.contains("p12-secret"), "证书密码不写进 UserDefaults")
        XCTAssertEqual(secrets.secret(for: NetworkSettingsStore.proxyPasswordAccount), "proxy-secret")
        XCTAssertEqual(secrets.secret(for: NetworkSettingsStore.p12PasswordAccount), "p12-secret")

        // 重新建一个模型（模拟重开设置窗）：字段从 store 恢复，密码来自 secret store。
        let reloaded = NetworkSettingsModel(store: store)
        XCTAssertEqual(reloaded.proxyMode, .manual)
        XCTAssertEqual(reloaded.proxyKind, .http)
        XCTAssertEqual(reloaded.proxyHost, "proxy.local")
        XCTAssertEqual(reloaded.proxyPortText, "8080")
        XCTAssertEqual(reloaded.proxyUsername, "alice")
        XCTAssertEqual(reloaded.proxyPassword, "proxy-secret")
        XCTAssertEqual(reloaded.certificatePath, "/tmp/client.p12")
        XCTAssertEqual(reloaded.certificatePassword, "p12-secret")
        XCTAssertTrue(reloaded.allowInsecureTLS)
        XCTAssertEqual(reloaded.pinnedFingerprintsText, "\(pinA)\n\(pinB)")
    }

    func testSettingsModelRejectsInvalidProxyAndFingerprints() {
        let (store, defaults, _, _) = makeStore()
        let model = NetworkSettingsModel(store: store)
        model.proxyMode = .manual
        model.proxyHost = "   "
        model.proxyPortText = "8080"
        XCTAssertFalse(model.save(), "空主机应拒绝保存")
        XCTAssertNotNil(model.validationMessage)
        XCTAssertNil(defaults.data(forKey: NetworkSettingsStore.defaultsKey), "校验失败不写盘")

        model.proxyHost = "proxy.local"
        model.proxyPortText = "99999"
        XCTAssertFalse(model.save(), "端口越界应拒绝保存")
        XCTAssertTrue(model.validationMessage?.contains("端口") ?? false)

        model.proxyPortText = "3128"
        model.pinnedFingerprintsText = "not-a-sha"
        XCTAssertFalse(model.save(), "指纹长度不对应拒绝保存")
        XCTAssertTrue(model.validationMessage?.contains("指纹") ?? false)

        model.pinnedFingerprintsText = String(repeating: "ab", count: 32)
        XCTAssertTrue(model.save())
        XCTAssertNil(model.validationMessage)
    }

    func testSettingsModelClearingCertificateAndSwitchingToSystemClearsSecrets() {
        let (store, _, _, secrets) = makeStore()
        let model = NetworkSettingsModel(store: store)
        model.proxyMode = .manual
        model.proxyHost = "proxy.local"
        model.proxyPortText = "8080"
        model.proxyUsername = "alice"
        model.proxyPassword = "proxy-secret"
        model.certificatePath = "/tmp/client.p12"
        model.certificatePassword = "p12-secret"
        XCTAssertTrue(model.save())

        model.clearCertificate()
        XCTAssertEqual(model.certificatePath, "")
        model.proxyMode = .system
        XCTAssertTrue(model.save())

        XCTAssertNil(secrets.secret(for: NetworkSettingsStore.proxyPasswordAccount), "改回系统代理后删代理密码")
        XCTAssertNil(secrets.secret(for: NetworkSettingsStore.p12PasswordAccount), "清证书后删 p12 密码")
        let settings = store.load()
        XCTAssertEqual(settings.proxy, .system)
        XCTAssertNil(settings.clientCertificate)
    }

    func testSettingsModelReloadRestoresPersistedValues() {
        let (store, _, _, _) = makeStore()
        var settings = NetworkSettings()
        settings.proxy = .direct
        settings.allowInsecureTLS = true
        store.save(settings)
        let model = NetworkSettingsModel(store: store)
        model.proxyHost = "dirty"
        model.reload()
        XCTAssertEqual(model.proxyMode, .direct)
        XCTAssertEqual(model.proxyHost, "")
        XCTAssertTrue(model.allowInsecureTLS)
    }

    // MARK: - AppModel 发送路径

    private func makeModel(_ root: URL) -> AppModel {
        let model = AppModel()
        model.urlSessionConfiguration = HistoryStubURLProtocol.makeConfiguration()
        model.openOrCreateProject(at: root)
        return model
    }

    func testAppModelAppliesRequestTimeoutOverrideWhenSending() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.networkSettingsProvider = { NetworkSettings() }
        model.newRequest()
        model.draftURL = "https://api.test/timeout-override"
        model.draftTimeoutOverride = 2.5
        HistoryStubURLProtocol.reset(.init(statusCode: 200, headers: ["Content-Type": "text/plain"], body: Data("ok".utf8)))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished, "请求应完成")
        let requests = HistoryStubURLProtocol.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.timeoutInterval ?? 0, 2.5, accuracy: 0.0001, "发送路径应采用请求级超时覆盖")
    }

    func testAppModelWithoutOverrideUsesGlobalTimeout() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.networkSettingsProvider = { NetworkSettings() }
        model.newRequest()
        model.draftURL = "https://api.test/default-timeout"
        HistoryStubURLProtocol.reset(.init(statusCode: 200, headers: ["Content-Type": "text/plain"], body: Data("ok".utf8)))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished, "请求应完成")
        let stored = UserDefaults.standard.double(forKey: "requestTimeoutSeconds")
        let expected: TimeInterval = stored > 0 ? stored : 60
        XCTAssertEqual(HistoryStubURLProtocol.requests.first?.timeoutInterval ?? 0, expected, accuracy: 0.0001)
    }

    func testAppModelReadsNetworkSettingsProviderOnEachSend() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        var providerCalls = 0
        var settings = NetworkSettings()
        settings.proxy = .direct
        model.networkSettingsProvider = {
            providerCalls += 1
            return settings
        }
        model.newRequest()
        model.draftURL = "https://api.test/network-provider"
        HistoryStubURLProtocol.reset(.init(statusCode: 200, headers: ["Content-Type": "text/plain"], body: Data("ok".utf8)))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished, "请求应完成")
        XCTAssertEqual(providerCalls, 1, "发送开始时读取一次网络设置")
        XCTAssertEqual(model.response?.statusCode, 200)
    }

    func testDraftRequestRoundTripsOverridesThroughCollection() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.networkSettingsProvider = { NetworkSettings() }
        model.newRequest()
        model.draftURL = "https://api.test/persist-overrides"
        model.draftTimeoutOverride = 3.5
        model.draftRedirectPolicyOverride = RedirectPolicyOverride.none
        model.draftRedirectPolicyOverride = RedirectPolicyOverride.none
        let request = model.draftRequest()
        XCTAssertEqual(request.timeoutOverride, 3.5)
        XCTAssertEqual(request.redirectPolicyOverride, RedirectPolicyOverride.none)

        // 发送成功后草稿写回集合；切到新请求再切回来 → 覆盖字段应保留。
        HistoryStubURLProtocol.reset(.init(statusCode: 200, headers: ["Content-Type": "text/plain"], body: Data("ok".utf8)))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)
        let savedID = model.draftID

        model.newRequest()
        XCTAssertNil(model.draftTimeoutOverride)
        XCTAssertNil(model.draftRedirectPolicyOverride)
        model.selectOnly(savedID)
        XCTAssertEqual(model.draftTimeoutOverride, 3.5, "重选请求后超时覆盖应恢复")
        XCTAssertEqual(model.draftRedirectPolicyOverride, RedirectPolicyOverride.none, "重选请求后重定向覆盖应恢复")
    }
}
