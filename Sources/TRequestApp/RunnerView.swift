import SwiftUI
import AppKit
import TRequestCore

/// 批量运行窗口（Collection Runner；菜单「运行 → 运行集合…」⇧⌘R / 侧栏集合标题右键「运行集合…」）。
///
/// 窗口写法参考 `HistoryWindow`（独立 NSWindow；关窗即释放宿主与视图状态，重开重建，见 `AuxiliaryWindowHost`）。
/// 报告与配置草稿存在 `AppModel` 里：关掉窗口再开会话内仍在；不写项目文件、不落盘。
@MainActor
enum RunnerWindow {
    static let windowIdentifier = "tRequest.runner"
    private static var host: AuxiliaryWindowHost?

    /// 打开（或前置）批量运行窗口；`collectionID` / `requestIDs` 给定时按入口预选（侧栏集合右键 = 整个集合）。
    static func show(model: AppModel, collectionID: UUID? = nil, requestIDs: Set<UUID>? = nil) {
        model.prepareRunnerDraft(collectionID: collectionID, requestIDs: requestIDs)
        if let window = host?.window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let hosting = NSHostingController(rootView: RunnerView().environmentObject(model))
        let candidate = NSWindow(contentViewController: hosting)
        candidate.title = L10n.t("批量运行", "Runner")
        candidate.identifier = NSUserInterfaceItemIdentifier(windowIdentifier)
        candidate.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        candidate.setContentSize(NSSize(width: 1080, height: 700))
        candidate.minSize = NSSize(width: 860, height: 520)
        candidate.isReleasedWhenClosed = false
        candidate.center()
        host = AuxiliaryWindowHost(window: candidate, onClose: { host = nil })
        candidate.makeKeyAndOrderFront(nil)
    }

    /// 关掉窗口（关窗即释放宿主；`AppModel` 里的最近报告 / 配置草稿保留）。
    static func close() {
        host?.window.close()
    }
}

struct RunnerView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Group {
            if model.projectURL == nil {
                ContentUnavailableView {
                    Label(L10n.t("没有打开项目", "No Project Open"), systemImage: "folder")
                } description: {
                    Text(L10n.t("先在主窗口新建或打开一个项目，再回来批量运行。", "Create or open a project in the main window, then come back here to run it."))
                }
            } else {
                VStack(spacing: 0) {
                    configurationBar
                    Hairline()
                    HSplitView {
                        requestPane
                            .frame(minWidth: 230, idealWidth: 270, maxWidth: 360, maxHeight: .infinity)
                        resultsPane
                            .frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
                    }
                    Hairline()
                    footerBar
                }
            }
        }
        .frame(minWidth: 860, minHeight: 520)
    }

    // MARK: - 顶部配置区

    private var configurationBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Picker(L10n.t("集合", "Collection"), selection: Binding(
                    get: { model.runnerSelectedCollectionID },
                    set: { model.selectRunnerCollection($0) }
                )) {
                    if model.collections.isEmpty {
                        Text(L10n.t("没有集合", "No Collections")).tag(Optional<UUID>.none)
                    }
                    ForEach(model.collections) { collection in
                        Text(collection.name).tag(Optional(collection.id))
                    }
                }
                .frame(maxWidth: 220)
                .disabled(model.isRunnerRunning)

                Picker(L10n.t("环境", "Environment"), selection: $model.runnerEnvironmentID) {
                    Text(L10n.t("无环境", "No Environment")).tag(Optional<UUID>.none)
                    ForEach(model.environments) { environment in
                        Text(environment.name).tag(Optional(environment.id))
                    }
                }
                .frame(maxWidth: 180)
                .disabled(model.isRunnerRunning)

                Stepper(value: $model.runnerConcurrency, in: 1...RunnerConfiguration.maximumConcurrency) {
                    Text(L10n.t("并发 \(RunnerSupport.clampConcurrency(model.runnerConcurrency))", "Concurrency \(RunnerSupport.clampConcurrency(model.runnerConcurrency))"))
                        .monospacedDigit()
                }
                .fixedSize()
                .disabled(model.isRunnerRunning)

                Toggle(L10n.t("首错即停", "Stop on First Failure"), isOn: $model.runnerStopOnFirstFailure)
                    .fixedSize()
                    .disabled(model.isRunnerRunning)

                Spacer(minLength: 8)

                Button {
                    if model.isRunnerRunning {
                        model.cancelRunner()
                    } else {
                        model.startRunner()
                    }
                } label: {
                    Label(model.isRunnerRunning ? L10n.t("停止", "Stop") : L10n.t("运行", "Run"), systemImage: model.isRunnerRunning ? "stop.fill" : "play.fill")
                        .frame(minWidth: 60)
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isRunnerRunning ? model.runnerCancelRequested : !model.canStartRunner)
                .help(model.isRunnerRunning ? L10n.t("停止运行（已完成的项保留，未开始的记为取消）", "Stop the run (finished items are kept; items that never started are marked cancelled)") : L10n.t("按当前勾选 / 环境 / 并发 / 数据源运行", "Run with the current selection / environment / concurrency / data source"))
            }

            HStack(spacing: 8) {
                Menu {
                    Button(L10n.t("不使用数据源", "No Data Source")) { model.clearRunnerDataSource() }
                    Divider()
                    Button(L10n.t("选择 CSV…", "Choose CSV…")) { model.chooseRunnerCSVDataSource() }
                    Button(L10n.t("选择 JSON…", "Choose JSON…")) { model.chooseRunnerJSONDataSource() }
                } label: {
                    Label(dataSourceMenuTitle, systemImage: "tablecells")
                }
                .fixedSize()
                .disabled(model.isRunnerRunning)

                if let error = model.runnerDataSourceError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                        .textSelection(.enabled)
                } else if let source = model.runnerDataSource {
                    let dataSourceName = model.runnerDataSourceFileName ?? L10n.t("数据源", "Data Source")
                    Text(L10n.t("\(dataSourceName) · \(source.rowCount) 行 × \(source.columns.count) 列", "\(dataSourceName) · \(source.rowCount) rows × \(source.columns.count) columns"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(RunnerSupport.columnsSummary(source.columns))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    Text(L10n.t("无数据源：每条请求跑 1 次；选了 CSV / JSON 则每行数据跑一轮（列名即 {{变量}}，≤4 MB）", "No data source: each request runs once; with CSV / JSON every data row runs a round (column names become {{variables}}, ≤4 MB)"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if model.runnerDataSource != nil || model.runnerDataSourceError != nil {
                    Button(L10n.t("清除", "Clear")) { model.clearRunnerDataSource() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .disabled(model.isRunnerRunning)
                }

                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var dataSourceMenuTitle: String {
        if model.runnerDataSourceError != nil { return L10n.t("数据源：\(model.runnerDataSourceFileName ?? "载入失败")", "Data Source: \(model.runnerDataSourceFileName ?? L10n.t("载入失败", "Failed to Load"))") }
        if model.runnerDataSource != nil { return L10n.t("数据源：\(model.runnerDataSourceFileName ?? "已载入")", "Data Source: \(model.runnerDataSourceFileName ?? L10n.t("已载入", "Loaded"))") }
        return L10n.t("数据源：无", "Data Source: None")
    }

    // MARK: - 左侧：请求勾选清单

    private var requestPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(L10n.t("请求（\(model.runnerSelectedRequestCount)/\(model.runnerCandidateRequests.count)）", "Requests (\(model.runnerSelectedRequestCount)/\(model.runnerCandidateRequests.count))"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button(L10n.t("全选", "Select All")) { model.selectAllRunnerRequests() }
                Button(L10n.t("全不选", "Deselect All")) { model.deselectAllRunnerRequests() }
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Hairline()
            if model.runnerCandidateRequests.isEmpty {
                Text(L10n.t("这个集合里还没有请求", "This collection has no requests yet"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(16)
            } else {
                List {
                    ForEach(model.runnerCandidateRequests) { candidate in
                        Toggle(isOn: Binding(
                            get: { model.runnerSelectedRequestIDs.contains(candidate.id) },
                            set: { model.setRunnerRequestSelected(candidate.id, $0) }
                        )) {
                            HStack(spacing: 6) {
                                Text(candidate.method.displayName)
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(candidate.method.uiTint)
                                    .frame(width: 42, alignment: .leading)
                                Text(candidate.name)
                                    .font(.system(size: 12))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(candidate.name)
                                if candidate.isSSE {
                                    Text("SSE")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color(nsColor: .quaternaryLabelColor).opacity(0.3)))
                                        .help(L10n.t("SSE 请求批量运行时跳过（不发请求）", "SSE requests are skipped in a run (nothing is sent)"))
                                }
                                if candidate.isWebSocket {
                                    Text("WS")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color(nsColor: .quaternaryLabelColor).opacity(0.3)))
                                        .help(L10n.t("WebSocket 请求批量运行时跳过（不发请求）", "WebSocket requests are skipped in a run (nothing is sent)"))
                                }
                            }
                        }
                        .toggleStyle(.checkbox)
                        .disabled(model.isRunnerRunning)
                    }
                }
                .listStyle(.sidebar)
            }
        }
    }

    // MARK: - 右侧：进度 / 结果 / 空状态

    @ViewBuilder
    private var resultsPane: some View {
        switch model.runnerState {
        case .running(let progress):
            runningView(progress)
        case .failed(let message):
            failedView(message)
        case .idle, .finished, .cancelled:
            if let report = model.runnerReport {
                reportView(report)
            } else {
                emptyView
            }
        }
    }

    private func runningView(_ progress: RunnerProgressSnapshot) -> some View {
        VStack(spacing: 12) {
            Spacer(minLength: 0)
            ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                .progressViewStyle(.linear)
                .frame(maxWidth: 420)
            Text("\(progress.done) / \(progress.total)")
                .font(.title3.monospacedDigit())
            if !progress.currentName.isEmpty {
                Text(L10n.t("最近完成：\(progress.currentName)", "Last finished: \(progress.currentName)"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(progress.currentName)
            }
            Text(model.runnerCancelRequested ? L10n.t("正在停止…（在途请求中止后收尾）", "Stopping… (wrapping up after in-flight requests abort)") : L10n.t("正在运行 · 定位是集成测试，不是压测", "Running · meant for integration tests, not load testing"))
                .font(.caption)
                .foregroundStyle(.tertiary)
            Button {
                model.cancelRunner()
            } label: {
                Label(L10n.t("取消运行", "Cancel Run"), systemImage: "stop.fill")
            }
            .disabled(model.runnerCancelRequested)
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func failedView(_ message: String) -> some View {
        VStack(spacing: 10) {
            Spacer(minLength: 0)
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 30))
                .foregroundStyle(.orange)
            Text(L10n.t("没跑起来", "Couldn't Start"))
                .font(.headline)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
            if model.runnerSelectedRequestCount == 0 {
                Text(L10n.t("在左侧清单里至少勾选 1 个请求，然后点「运行」。", "Select at least 1 request in the list on the left, then click Run."))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(L10n.t("批量运行（Collection Runner）", "Collection Runner"), systemImage: "play.square.stack")
                .font(.title3.weight(.semibold))
            Text(L10n.t("在左侧勾选要运行的请求，选好环境 / 并发 / 数据源后点「运行」。", "Check the requests to run on the left, set the environment / concurrency / data source, then click Run."))
                .font(.callout)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                bullet(L10n.t("每项独立变量快照：环境变量 + 当前上下文 + 数据源行（列名就是 {{变量}}）；脚本写的 context 不传给别的项，也不写回项目。", "Each item gets its own variable snapshot: environment variables + current context + data row (column names are the {{variables}}). Context written by scripts isn't shared with other items and isn't saved to the project."))
                bullet(L10n.t("前置 / 后置脚本与声明式断言照常执行；结果只留摘要（状态码 / 耗时 / 字节数 / 断言 / 错误），不保存响应体。", "Pre-request / post-response scripts and declarative assertions run as usual; results keep only a summary (status code / duration / bytes / assertions / errors), never the response body."))
                bullet(L10n.t("SSE 请求不批量发送，记为跳过；失败阈值配色：状态码 ≥ 400 或耗时超过阈值标黄 / 红。", "SSE requests aren't sent in a run and are marked Skipped; threshold colours mark a status code ≥ 400 or a duration over the limit yellow / red."))
                bullet(L10n.t("报告只在本次会话内存里，不写项目文件；底部可导出 JUnit XML / JSON。", "The report lives in this session's memory only and isn't written to the project; export JUnit XML / JSON from the bottom bar."))
            }
            if model.runnerSelectedRequestCount == 0 {
                Label(L10n.t("至少勾选 1 个请求才能运行", "Select at least 1 request to run"), systemImage: "exclamationmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .padding(.top, 4)
            }
            if let error = model.runnerDataSourceError {
                Label(L10n.t("数据源载入失败：\(error)", "Couldn't load the data source: \(error)"), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text("•").foregroundStyle(.tertiary)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 报告视图

    private func reportView(_ report: RunnerReport) -> some View {
        let thresholds = report.configuration.thresholds
        let rows = report.items.map { RunnerRow(item: $0) }
        return VStack(spacing: 0) {
            statsBar(report)
            Hairline()
            if case .cancelled = model.runnerState {
                HStack(spacing: 6) {
                    Image(systemName: "stop.circle.fill")
                        .foregroundStyle(.orange)
                    Text(L10n.t("运行已取消：已完成的项保留，在途 / 没开始的项记为取消", "Run cancelled: finished items are kept, items in flight or not yet started are marked Cancelled"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Color.orange.opacity(0.08))
                Hairline()
            }
            if rows.isEmpty {
                Text(L10n.t("没有可运行的项（数据源没有数据行，或勾选列表为空）", "Nothing to run (the data source has no data rows, or no requests are selected)"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(20)
            } else {
                Table(rows, selection: $model.runnerSelectedItemID) {
                    TableColumn(L10n.t("请求名", "Request")) { row in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(RunnerSupport.color(forItem: row.item, thresholds: thresholds))
                                .frame(width: 7, height: 7)
                            Text(row.item.requestName)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(row.item.requestName)
                        }
                    }
                    .width(min: 160, ideal: 240)
                    TableColumn(L10n.t("行", "Row")) { row in
                        Text("\(row.item.iterationIndex + 1)")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 30, ideal: 36, max: 48)
                    TableColumn(L10n.t("方法", "Method")) { row in
                        Text(row.item.method.displayName)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(row.item.method.uiTint)
                    }
                    .width(min: 44, ideal: 54, max: 64)
                    TableColumn(L10n.t("状态码", "Status Code")) { row in
                        statusCell(row.item, thresholds: thresholds)
                    }
                    .width(min: 56, ideal: 66, max: 80)
                    TableColumn(L10n.t("耗时", "Duration")) { row in
                        Text(RunnerSupport.formatDuration(row.item.durationMs))
                            .monospacedDigit()
                            .foregroundStyle(durationColor(row.item, thresholds: thresholds))
                    }
                    .width(min: 62, ideal: 76, max: 92)
                    TableColumn(L10n.t("大小", "Size")) { row in
                        Text(RunnerSupport.formatByteCount(row.item.responseByteCount))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 56, ideal: 68, max: 84)
                    TableColumn(L10n.t("断言", "Assertions")) { row in
                        Text(RunnerSupport.assertionSummary(row.item))
                            .monospacedDigit()
                            .foregroundStyle(assertionColor(row.item))
                    }
                    .width(min: 44, ideal: 54, max: 70)
                    TableColumn(L10n.t("错误摘要", "Error Summary")) { row in
                        Text(RunnerSupport.errorSummary(row.item))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .foregroundStyle(RunnerSupport.color(forItem: row.item, thresholds: thresholds))
                            .help(RunnerSupport.errorSummary(row.item))
                    }
                    .width(min: 120, ideal: 220)
                }
                .tableStyle(.inset(alternatesRowBackgrounds: true))
                if let selected = model.runnerSelectedItemID,
                   let item = report.items.first(where: { $0.index == selected }) {
                    Hairline()
                    itemDetail(item, thresholds: thresholds)
                        .frame(height: 190)
                }
            }
        }
    }

    private func statusCell(_ item: RunnerItemResult, thresholds: RunnerThresholds) -> some View {
        let color: Color = {
            if let code = item.statusCode {
                return RunnerSupport.color(forStatusCode: code, thresholds: thresholds)
            }
            switch item.status {
            case .passed: return .green
            case .failed: return .red
            case .skipped: return .secondary
            case .cancelled: return .orange
            }
        }()
        return Group {
            if let code = item.statusCode {
                Text("\(code)")
            } else {
                Text(RunnerSupport.statusLabel(item.status))
            }
        }
        .font(.system(size: 10, weight: .semibold, design: .monospaced))
        .foregroundStyle(color)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(Capsule().fill(color.opacity(0.15)))
    }

    private func durationColor(_ item: RunnerItemResult, thresholds: RunnerThresholds) -> Color {
        guard let durationMs = item.durationMs else { return .secondary }
        return RunnerSupport.color(for: thresholds.severity(forDurationMs: durationMs))
    }

    private func assertionColor(_ item: RunnerItemResult) -> Color {
        if item.assertions.isEmpty { return .secondary }
        return item.failedAssertionCount > 0 ? .red : .green
    }

    private func statsBar(_ report: RunnerReport) -> some View {
        let stats = report.stats
        let thresholds = report.configuration.thresholds
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                statItem(L10n.t("总数", "Total"), "\(stats.total)")
                statItem(L10n.t("通过", "Passed"), "\(stats.passed)", color: stats.passed > 0 ? .green : .secondary)
                statItem(L10n.t("失败", "Failed"), "\(stats.failed)", color: stats.failed > 0 ? .red : .secondary)
                statItem(L10n.t("跳过", "Skipped"), "\(stats.skipped)", color: stats.skipped > 0 ? .orange : .secondary)
                statItem(L10n.t("取消", "Cancelled"), "\(stats.cancelled)", color: stats.cancelled > 0 ? .orange : .secondary)
                Divider().frame(height: 22)
                statItem(L10n.t("成功率", "Success Rate"), stats.executed == 0 ? "—" : RunnerSupport.formatPercent(stats.successRate))
                statItem(L10n.t("平均", "Average"), RunnerSupport.formatDuration(stats.averageDurationMs))
                statItem("p70", RunnerSupport.formatDuration(stats.p70DurationMs))
                statItem("p95", RunnerSupport.formatDuration(stats.p95DurationMs))
                Spacer(minLength: 0)
                Text(L10n.t("总耗时 \(RunnerSupport.formatDuration(report.durationMs))", "Total duration \(RunnerSupport.formatDuration(report.durationMs))"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            if !stats.statusDistribution.isEmpty {
                HStack(spacing: 6) {
                    Text(L10n.t("状态码", "Status Codes"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    ForEach(RunnerSupport.sortedStatusDistribution(stats), id: \.code) { entry in
                        statusPill(code: entry.code, count: entry.count, thresholds: thresholds)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func statItem(_ title: String, _ value: String, color: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundStyle(color)
        }
    }

    private func statusPill(code: Int, count: Int, thresholds: RunnerThresholds) -> some View {
        let color = RunnerSupport.color(forStatusCode: code, thresholds: thresholds)
        return Text("\(code) × \(count)")
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.15)))
    }

    // MARK: - 行详情

    private func itemDetail(_ item: RunnerItemResult, thresholds: RunnerThresholds) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(item.method.displayName)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(item.method.uiTint)
                    Text(item.requestName)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 6)
                    statusCell(item, thresholds: thresholds)
                    Text(RunnerSupport.formatDuration(item.durationMs))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    if let bytes = item.responseByteCount {
                        Text(RunnerSupport.formatByteCount(bytes))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                Text(item.url)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)

                if let message = item.errorMessage, !message.isEmpty {
                    Label(message, systemImage: "xmark.octagon.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                } else if let reason = item.skipReason, !reason.isEmpty {
                    Label(reason, systemImage: "forward.end.fill")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if item.assertions.isEmpty {
                    Text(L10n.t("没有断言结果（没有启用中的断言时按状态码 \(200)–\(399) 判定成功）", "No assertion results (with no enabled assertions, a status code of 200–399 counts as a pass)"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                } else {
                    Text(L10n.t("断言（\(item.passedAssertionCount)/\(item.assertions.count) 通过）", "Assertions (\(item.passedAssertionCount)/\(item.assertions.count) passed)"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(item.assertions.enumerated()), id: \.offset) { _, outcome in
                            assertionRow(outcome)
                        }
                    }
                }

                if !item.contextMutations.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.t("上下文变更（每项独立，不写回项目）", "Context Changes (per item, not saved to the project)"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(Array(item.contextMutations.enumerated()), id: \.offset) { _, mutation in
                            Text(RunnerSupport.mutationText(mutation))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }

                Text(L10n.t("报告只保留摘要与断言结果，不保存响应体 / 脚本日志。", "The report keeps only summaries and assertion results — no response bodies or script logs."))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
    }

    private func assertionRow(_ outcome: AssertionOutcome) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: outcome.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(outcome.passed ? Color.green : Color.red)
                .font(.system(size: 12))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(outcome.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text(outcome.passed ? L10n.t("通过", "Passed") : L10n.t("失败", "Failed"))
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(outcome.passed ? Color.green : Color.red)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill((outcome.passed ? Color.green : Color.red).opacity(0.15)))
                }
                Text(outcome.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if let expected = outcome.expected, !expected.isEmpty {
                    Text(L10n.t("期望：\(expected)", "Expected: \(expected)"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if let actual = outcome.actual, !actual.isEmpty {
                    Text(L10n.t("实际：\(actual)", "Actual: \(actual)"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    // MARK: - 底部：状态 + 导出

    private var footerBar: some View {
        HStack(spacing: 8) {
            if let message = model.runnerStatusMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(message)
            } else {
                Text(L10n.t("报告只在本次会话内存里，不写项目文件；导出 JUnit XML / JSON（UTF-8，不含响应体）。", "The report lives in this session's memory only and isn't written to the project; export it as JUnit XML / JSON (UTF-8, no response bodies)."))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(L10n.t("清空结果", "Clear Results")) {
                model.clearRunnerReport()
            }
            .disabled(model.runnerReport == nil || model.isRunnerRunning)
            Button(L10n.t("导出 JUnit XML…", "Export JUnit XML…")) {
                model.exportRunnerReportJUnit()
            }
            .disabled(model.runnerReport == nil || model.isRunnerRunning)
            Button(L10n.t("导出 JSON…", "Export JSON…")) {
                model.exportRunnerReportJSON()
            }
            .disabled(model.runnerReport == nil || model.isRunnerRunning)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

/// 表格行包装：`RunnerItemResult` 没有 Identifiable，用它报告里的固定位置 `index` 当 id。
private struct RunnerRow: Identifiable {
    let item: RunnerItemResult
    var id: Int { item.index }
}

/// 数据源列名摘要（数据源行内提示用）。
private enum RunnerColumns {
    static func summary(_ columns: [String]) -> String {
        guard !columns.isEmpty else { return "" }
        let shown = columns.prefix(6).map { "{{\($0)}}" }.joined(separator: " · ")
        return columns.count > 6 ? shown + L10n.t(" …（共 \(columns.count) 列）", " …(\(columns.count) columns)") : shown
    }
}

extension RunnerSupport {
    /// 数据源列名摘要（纯文本，测试覆盖）。
    static func columnsSummary(_ columns: [String]) -> String {
        RunnerColumns.summary(columns)
    }
}
