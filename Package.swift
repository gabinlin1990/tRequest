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
    dependencies: [],
    targets: [
        .target(
            name: "TRequestCore",
            path: "Sources/TRequestCore"
        ),
        .executableTarget(
            name: "TRequestApp",
            dependencies: ["TRequestCore"],
            path: "Sources/TRequestApp"
        ),
        .testTarget(
            name: "TRequestCoreTests",
            dependencies: ["TRequestCore"],
            path: "Tests/TRequestCoreTests"
        )
    ],
    swiftLanguageModes: [.v5]
)
