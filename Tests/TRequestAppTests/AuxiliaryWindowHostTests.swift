import XCTest
import AppKit
import TRequestCore
@testable import TRequestApp

/// 辅助窗口「关窗即释放」的宿主（Q5 / W1）：`windowWillClose` 清空持有者引用，且只触发一次。
/// 不打开任何窗口（不 `makeKeyAndOrderFront`、不弹 GUI）：只构造一个不显示的空窗口验证回调与释放。
@MainActor
final class AuxiliaryWindowHostTests: XCTestCase {

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    func testWindowWillCloseClearsHostReferenceOnce() {
        var host: AuxiliaryWindowHost?
        var closeCount = 0
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 80),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        host = AuxiliaryWindowHost(window: window) {
            closeCount += 1
            host = nil
        }
        XCTAssertNotNil(host)
        XCTAssertTrue(window.delegate === host, "宿主自己当 NSWindowDelegate")

        // 关窗：delegate 回调 → 静态引用清空（窗口随之可释放）
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        XCTAssertEqual(closeCount, 1)
        XCTAssertNil(host, "关窗后不再静态持有 → 窗口 / hosting controller / 视图一起释放")

        // 再调一次：回调已取走，不会重复清一次
        let hostBefore = host
        host = nil
        if let delegate = window.delegate {
            delegate.windowWillClose?(Notification(name: NSWindow.willCloseNotification, object: window))
        }
        XCTAssertEqual(closeCount, 1, "关窗回调只触发一次")
        XCTAssertNil(hostBefore)
        window.delegate = nil
    }

    func testAllAuxiliaryWindowsDeclareIdentifiersAndCloseHelpers() {
        // 5 个辅助窗口都有唯一标识（AppModel 用标识判断 ⌘Z 落点）+ 关窗入口
        let identifiers = [
            HistoryWindow.windowIdentifier,
            CredentialManagerWindow.windowIdentifier,
            EnvironmentManagerWindow.windowIdentifier,
            HelpWindow.windowIdentifier
        ]
        XCTAssertEqual(Set(identifiers).count, identifiers.count, "辅助窗口标识不能重复")
        // 没打开过窗口时 close() 是安全的空操作
        HistoryWindow.close()
        CredentialManagerWindow.close()
        EnvironmentManagerWindow.close()
        HelpWindow.close()
        CurlImportWindow.close()
    }

    func testAuxiliaryWindowIdentifiersCoverEveryWindowAndDoNotMatchMain() {
        // Q16：所有独立窗口的标识都进 `AppModel.auxiliaryWindowIdentifiers`——在这些窗口里按 ⌘Z 不会去撤主窗口的集合操作。
        let all = [
            HistoryWindow.windowIdentifier,
            CredentialManagerWindow.windowIdentifier,
            EnvironmentManagerWindow.windowIdentifier,
            HelpWindow.windowIdentifier,
            CurlImportWindow.windowIdentifier,
            VersionHistoryWindow.windowIdentifier,
            RunnerWindow.windowIdentifier,
            ScopeSettingsWindow.collectionWindowIdentifier,
            ScopeSettingsWindow.groupWindowIdentifier
        ]
        XCTAssertEqual(Set(all).count, all.count, "辅助窗口标识不能重复")
        XCTAssertEqual(AppModel.auxiliaryWindowIdentifiers, Set(all), "窗口表必须覆盖全部辅助窗口")
        for identifier in all {
            XCTAssertTrue(AppModel.isAuxiliaryWindowIdentifier(identifier), identifier)
        }
        XCTAssertFalse(AppModel.isAuxiliaryWindowIdentifier(nil), "没有 key window / 主窗口（无标识）→ 不是辅助窗口")
        XCTAssertFalse(AppModel.isAuxiliaryWindowIdentifier(""))
        XCTAssertFalse(AppModel.isAuxiliaryWindowIdentifier("tRequest.main"))
        XCTAssertFalse(AppModel.isAuxiliaryWindowIdentifier("NSWindow"))
    }

    func testEditorUndoLimitConstants() {
        XCTAssertEqual(CodeTextLimits.undoLevels, 50, "编辑器自带撤销栈上限 50（W5 / Q6）")
        XCTAssertEqual(CodeTextLimits.undoLevels, WorkspaceUndoHistory.maxUndoLevels)
        XCTAssertGreaterThan(CodeTextLimits.highlightCharacterLimit, 0)
        XCTAssertGreaterThan(CodeTextLimits.visibleHighlightPadding, 0)
    }
}
