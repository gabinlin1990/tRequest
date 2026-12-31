import XCTest

/// QA 第二轮（实机走查）修复的接线断言：
/// - 项目打开时的加载告警（`AppModel.warnings`，含重复条目归一提示）在主窗口顶部有告警条显示，不再只在欢迎页显示；
/// - 「保存为示例」成功后自动切到「示例」tab（MANUAL-QA V1）。
final class ProjectWarningsBannerTests: XCTestCase {
    private static let repoRoot: URL = {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }()

    private func read(_ relativePath: String) throws -> String {
        try String(contentsOf: Self.repoRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }

    func testProjectWarningsBannerIsWiredIntoProjectDetail() throws {
        let source = try read("Sources/TRequestApp/ContentView.swift")
        XCTAssertTrue(source.contains("struct ProjectWarningsBanner: View"), "ProjectWarningsBanner 视图存在")
        XCTAssertTrue(source.contains("ProjectWarningsBanner()"), "项目打开时主区域顶部挂上 ProjectWarningsBanner")
        // 告警条读的是 model.warnings，且在没有选中请求的分支之前（两种分支都能看到告警条）。
        let bannerRange = try XCTUnwrap(source.range(of: "struct ProjectWarningsBanner: View"))
        let bannerSource = String(source[bannerRange.lowerBound...])
        XCTAssertTrue(bannerSource.contains("model.warnings"), "告警条显示 model.warnings")
        XCTAssertTrue(bannerSource.contains("ForEach(model.warnings"), "每条告警一行")
        let detailRange = try XCTUnwrap(source.range(of: "private var detail: some View"))
        let bannerCallRange = try XCTUnwrap(source.range(of: "ProjectWarningsBanner()"))
        XCTAssertGreaterThan(bannerCallRange.lowerBound, detailRange.lowerBound, "告警条在 detail 里")
    }

    func testSaveExampleSwitchesToExamplesTab() throws {
        let source = try read("Sources/TRequestApp/ResponsePanelView.swift")
        XCTAssertTrue(
            source.contains("if model.saveDraftResponseExample() { tab = .examples }"),
            "保存为示例成功后切到「示例」tab"
        )
    }
}
