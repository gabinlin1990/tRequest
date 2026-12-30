import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// `CLIEntry` 入口拦截：哪些 `argv` 走命令行、哪些交回正常启动（GUI / `--self-test`）。
///
/// 只调 `CLIEntry.runIfRequested(arguments:)`（纯判断 + 命令行路径，不建 `NSApplication`、不起窗口）。
final class CLIEntryTests: XCTestCase {

    // MARK: - 不该被拦截（交回原启动流程）

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    func testEmptyArgumentsFallThroughToGUI() {
        XCTAssertNil(CLIEntry.runIfRequested(arguments: ["/Applications/tRequest.app/Contents/MacOS/tRequest"]))
    }

    func testFinderLaunchArgumentsFallThroughToGUI() {
        XCTAssertNil(CLIEntry.runIfRequested(arguments: ["tRequest", "-psn_0_123456"]), "Finder 启动的进程序列号参数不是 CLI 命令")
        XCTAssertNil(CLIEntry.runIfRequested(arguments: ["tRequest", "-NSDocumentRevisionsDebugMode", "YES"]), "Xcode ⌘R 的调试参数不是 CLI 命令")
        XCTAssertNil(CLIEntry.runIfRequested(arguments: ["tRequest", "/Users/someone/project.json"]))
        XCTAssertNil(CLIEntry.runIfRequested(arguments: ["tRequest", "--self-test"]), "--self-test 仍由 SelfTestEntry 处理")
        XCTAssertNil(CLIEntry.runIfRequested(arguments: ["tRequest", "--self-test", "/tmp/out"]))
        // 只有第一个参数是命令词才算 CLI；出现在后面的不算。
        XCTAssertNil(CLIEntry.runIfRequested(arguments: ["tRequest", "--self-test", "run"]))
    }

    // MARK: - 该被拦截（走命令行并返回退出码）

    func testVersionHandledByCLI() {
        XCTAssertEqual(CLIEntry.runIfRequested(arguments: ["tRequest", "--version"]), 0)
        XCTAssertEqual(CLIEntry.runIfRequested(arguments: ["tRequest", "version"]), 0)
    }

    func testHelpHandledByCLI() {
        XCTAssertEqual(CLIEntry.runIfRequested(arguments: ["tRequest", "--help"]), 0)
        XCTAssertEqual(CLIEntry.runIfRequested(arguments: ["tRequest", "-h"]), 0)
        XCTAssertEqual(CLIEntry.runIfRequested(arguments: ["tRequest", "help"]), 0)
        XCTAssertEqual(CLIEntry.runIfRequested(arguments: ["tRequest", "run", "--help"]), 0)
    }

    func testRunHandledByCLIAndReportsUsageErrors() {
        // 不存在的项目目录 → 退出码 2（不碰凭证 / 网络 / 界面）
        XCTAssertEqual(
            CLIEntry.runIfRequested(arguments: ["tRequest", "run", "/tmp/trequest-cli-no-such-project-\(UUID().uuidString)"]),
            Int32(CLIExitCode.usage.rawValue)
        )
        // 未知选项 → 2
        XCTAssertEqual(CLIEntry.runIfRequested(arguments: ["tRequest", "run", "--bogus", "/tmp"]), 2)
    }

    func testCommandWordsCoverParserEntries() {
        XCTAssertEqual(
            CLIEntry.commandWords,
            Set(["run", "--version", "--help", "-h", "help", "version"])
        )
    }
}
