import Foundation
import TRequestCore

/// 命令行入口（`tRequest run …` / `tRequest --version` / `--help`）。
///
/// 在 `TRequestLauncher.main()` 里、`--self-test` 与 SwiftUI App 之前拦截：
/// 第一个参数是 `run` / `--version` / `--help` / `-h` / `help` / `version` 时只走命令行——
/// 不创建 `NSApplication`、不加载 SwiftUI 场景，跑完直接 `exit(code)`。
///
/// 其它情况（无参数、Finder 打开时的 `-psn_…`、Xcode ⌘R 的调试参数、`--self-test`）一律返回 `nil`，
/// 交回原来的启动路径（`--self-test` → 无界面自检；否则正常 GUI）。
enum CLIEntry {
    /// 会进入 CLI 的第一个参数（与 `--self-test` 并列）。
    static let commandWords: Set<String> = ["run", "--version", "--help", "-h", "help", "version"]

    /// 识别命令行调用。
    ///
    /// - 不是 CLI 调用：返回 `nil`（交回正常启动流程）。
    /// - 是 CLI 调用：同步跑完并把退出码作为返回值（调用方 `exit(code)`）。
    static func runIfRequested(arguments: [String]) -> Int32? {
        guard arguments.count >= 2 else { return nil }
        guard commandWords.contains(arguments[1]) else { return nil }

        let context = CLIContext.standard(
            isTTY: isatty(STDOUT_FILENO) == 1,
            installSignalHandlers: true
        )
        return CLIRunner.runSync(arguments: Array(arguments.dropFirst()), context: context)
    }
}
