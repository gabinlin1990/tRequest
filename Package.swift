// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "tRequest",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "TRequestCore", targets: ["TRequestCore"]),
        .executable(name: "TRequestApp", targets: ["TRequestApp"])
    ],
    dependencies: [
        // 自研更新器（独立仓库 https://github.com/gabinlin1990/AppUpdater，Apache-2.0，零第三方依赖）。
        // 用版本化的 URL 依赖，别人 clone 本仓库后可直接解析编译（版本锁定见 Package.resolved）。
        // 本地同时改 AppUpdater 时可临时 `swift package edit AppUpdater --path ../AppUpdater`（unedit 还原）。
        // 安全审计 L8：用 exact 钉死版本（原 from: 允许任意 <1.0.0 的 0.x 被 `swift package update` 自动升上来）；
        // 升级 AppUpdater 时改这里的 exact 版本并跑 `swift package resolve` 更新 Package.resolved。
        // 0.2.0：唯一外部依赖 AppWatchdog 0.1.0；更新替换前自动停守护 + 清旧主进程 running 标记。
        .package(url: "https://github.com/gabinlin1990/AppUpdater.git", exact: "0.2.0"),
        // 进程守护公共包（https://github.com/gabinlin1990/AppWatchdog，Apache-2.0，零第三方依赖）：
        // direct 变体的异常退出自恢复（LaunchAgent 登记 / 同二进制 watchdog 循环 / 判定 / 状态文件），
        // store 变体在编译期 `#if !TREQUEST_STORE` 整块裁剪。详见 docs/WATCHDOG.md。
        .package(url: "https://github.com/gabinlin1990/AppWatchdog.git", from: "0.1.0"),
        // 同二进制子进程 helper 公共包（https://github.com/gabinlin1990/AppHelper，Apache-2.0，零第三方依赖）：
        // 设置窗进程 `--settings-helper` 的入口 / JSON Lines / 生命周期 / 空闲退出。详见 docs/SETTINGS-HELPER.md。
        .package(url: "https://github.com/gabinlin1990/AppHelper.git", from: "0.1.0"),
    ],
    targets: [
        .target(
            name: "TRequestCore",
            path: "Sources/TRequestCore"
        ),
        .executableTarget(
            name: "TRequestApp",
            dependencies: [
                "TRequestCore",
                .product(name: "AppUpdaterCore", package: "AppUpdater"),
                .product(name: "AppUpdaterUI", package: "AppUpdater"),
                .product(name: "AppWatchdog", package: "AppWatchdog"),
                .product(name: "AppHelper", package: "AppHelper"),
            ],
            path: "Sources/TRequestApp",
            linkerSettings: [
                // 把 Config/Info.plist 嵌进可执行文件的 __TEXT,__info_plist 段：
                // 这样在 Xcode 里直接 ⌘R 跑裸可执行文件，菜单栏名字（tRequest）和
                // CFBundleIdentifier 也生效，不必先打包成 .app。
                // 用 Context.packageDirectory 取绝对路径（Xcode 在 DerivedData 里
                // 编译时工作目录不是仓库根，相对路径会找不到）。
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "\(Context.packageDirectory)/Config/Info.plist"
                ])
            ]
        ),
        .testTarget(
            name: "TRequestCoreTests",
            dependencies: ["TRequestCore"],
            path: "Tests/TRequestCoreTests"
        ),
        // App 侧单测：更新器配置校验（import TRequestApp + AppUpdaterCore）+ 环境选择 / 环境文件的
        // AppModel 行为（需要直接构造 TRequestCore 的模型类型，所以也依赖 TRequestCore）。
        .testTarget(
            name: "TRequestAppTests",
            dependencies: [
                "TRequestApp",
                "TRequestCore",
                .product(name: "AppUpdaterCore", package: "AppUpdater"),
                .product(name: "AppWatchdog", package: "AppWatchdog"),
                .product(name: "AppHelper", package: "AppHelper"),
            ],
            path: "Tests/TRequestAppTests"
        )
    ],
    swiftLanguageModes: [.v5]
)
