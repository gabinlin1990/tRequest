import Foundation
import TRequestCore

/// `--self-test` 无界面入口。
///
/// 在 SwiftUI App / NSApplication 启动之前拦截命令行参数，跑完自检直接 `exit(code)`：
/// 不建窗口、不激活 App、不联网（只连 127.0.0.1 的进程内本地服务）。
enum SelfTestEntry {
    /// 识别 `--self-test [工作目录]`。
    ///
    /// - 不是自检模式：返回 `nil`，交回正常 App 启动。
    /// - 是自检模式：同步跑完并返回退出码（0 全通过 / 1 有失败）。默认用临时目录，跑完删掉；
    ///   显式传入工作目录时保留产物便于排查。
    static func runIfRequested(arguments: [String]) -> Int32? {
        guard let index = arguments.firstIndex(of: "--self-test") else { return nil }

        let candidate = index + 1 < arguments.count ? arguments[index + 1] : nil
        let explicitPath = candidate.flatMap { $0.hasPrefix("-") ? nil : $0 }

        let workDirectory: URL
        let isTemporary: Bool
        if let explicitPath, !explicitPath.isEmpty {
            let expanded = (explicitPath as NSString).expandingTildeInPath
            workDirectory = URL(fileURLWithPath: expanded, isDirectory: true)
            isTemporary = false
        } else {
            workDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("tRequest-self-test-\(UUID().uuidString)", isDirectory: true)
            isTemporary = true
        }

        let code = SelfTestRunner.run(workDirectory: workDirectory) { line in
            print(line)
            fflush(stdout)
        }

        if isTemporary {
            try? FileManager.default.removeItem(at: workDirectory)
        }
        return Int32(code)
    }
}
