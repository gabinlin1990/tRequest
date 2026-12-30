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
        // 自研更新器（独立仓库 ~/Projects/mac/AppUpdater）。开发期用本地路径依赖：
        // tRequest 和 AppUpdater 必须是同级目录（worktree 里同理：tRequest-worktrees/<分支>/ 旁边要有 AppUpdater）。
        // 正式发布前把它推到 GitHub 后改成 URL 依赖（见 docs/ARCHITECTURE.md「AppUpdater 集成」）。
        .package(path: "../AppUpdater"),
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
        // 更新器配置校验（更新器在可执行 target 里，单测直接 import TRequestApp + AppUpdaterCore）。
        .testTarget(
            name: "TRequestAppTests",
            dependencies: [
                "TRequestApp",
                .product(name: "AppUpdaterCore", package: "AppUpdater"),
            ],
            path: "Tests/TRequestAppTests"
        )
    ],
    swiftLanguageModes: [.v5]
)
