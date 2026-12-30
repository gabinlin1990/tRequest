import AppKit
import Foundation
import UniformTypeIdentifiers
import TRequestCore

/// 批量运行（Collection Runner）的 AppModel 状态与操作（界面在 `RunnerView.swift`，纯逻辑在 `RunnerSupport.swift`）。
///
/// 线程模型：
/// - 所有 `@Published` 状态只在主线程改（`AppModel` 是 `@MainActor`）；
/// - `Runner.execute` 在 `Task.detached` 里跑（准备脚本 / 网络 / 断言全在后台），`progress` 回调
///   从 Core 的后台线程 hop 回主线程更新进度；
/// - 每次开始 `runnerGeneration` +1，迟到的进度 / 结果回调按代次丢弃（取消后重跑不会串）；
/// - 运行中禁止重复启动；可取消（`runnerTask.cancel()` → Core 返回 `cancelled == true` 的报告）。
///
/// 边界：
/// - 报告只在会话内存里，不写项目文件、不落盘；导出走底部按钮（JUnit XML / JSON）。
/// - 结果不含响应体（由 Core 保证）；响应体临时文件随每项结束删除。
/// - 每项独立变量快照（环境 + 当前上下文 `contextVariables` + 数据源行）；脚本写的 context 不写回项目。
/// - SSE 请求不剔除：交给 Core 记 `skipped`。
extension AppModel {

    // MARK: - 派生状态（界面用）

    /// 是否正在批量运行。
    var isRunnerRunning: Bool {
        if case .running = runnerState { return true }
        return false
    }

    /// 当前选中集合里的请求清单（树顺序）。
    var runnerCandidateRequests: [RunnerCandidateRequest] {
        RunnerSupport.candidates(in: runnerCollectionsSelected)
    }

    /// 当前勾选且确实存在的请求数。
    var runnerSelectedRequestCount: Int {
        let ids = Set(runnerCandidateRequests.map(\.id))
        return runnerSelectedRequestIDs.intersection(ids).count
    }

    /// 能不能点「运行」（运行中另算：按钮变「停止」）。
    var canStartRunner: Bool {
        projectURL != nil
            && !isRunnerRunning
            && runnerDataSourceError == nil
            && runnerSelectedRequestCount > 0
    }

    private var runnerCollectionsSelected: CollectionGroup? {
        guard let id = runnerSelectedCollectionID else { return nil }
        return collections.first { $0.id == id }
    }

    // MARK: - 配置草稿持久化（`.trequest/state.json` 的 runnerDraft）

    /// 当前配置草稿 → `RunnerDraftState`（请求 id 排序后存，写盘稳定可比较）。
    func currentRunnerDraftState() -> RunnerDraftState {
        RunnerDraftState(
            collectionID: runnerSelectedCollectionID,
            requestIDs: runnerSelectedRequestIDs.sorted { $0.uuidString < $1.uuidString },
            environmentID: runnerEnvironmentID,
            concurrency: RunnerSupport.clampConcurrency(runnerConcurrency),
            stopOnFirstFailure: runnerStopOnFirstFailure
        )
    }

    /// 草稿字段的 didSet 调：只有已打开项目、已初始化草稿（打开过面板 / 恢复过草稿）且不在载入项目期间才写盘。
    func persistRunnerDraftIfReady() {
        guard !isApplyingProjectState, runnerDraftInitialized, store != nil else { return }
        persistLocalState()
    }

    /// 换项目时恢复配置草稿（`apply(store:)` 里、`collections` / `environments` 载入后调）。
    /// 存着的集合 / 请求 / 环境已不在 → 当作没存；`nil`（旧项目 / 没打开过面板）→ 保持默认值，等首次打开面板时用当前选区预填。
    func restoreRunnerDraft(_ draft: RunnerDraftState?) {
        guard let draft else {
            runnerDraftInitialized = false
            return
        }
        if let collectionID = draft.collectionID, collections.contains(where: { $0.id == collectionID }) {
            runnerSelectedCollectionID = collectionID
        } else {
            runnerSelectedCollectionID = nil
        }
        let existingIDs = Set(collections.flatMap { RunnerSupport.candidates(in: $0).map(\.id) })
        runnerSelectedRequestIDs = Set(draft.requestIDs).intersection(existingIDs)
        if let environmentID = draft.environmentID, environments.contains(where: { $0.id == environmentID }) {
            runnerEnvironmentID = environmentID
        } else {
            runnerEnvironmentID = nil
        }
        runnerConcurrency = RunnerSupport.clampConcurrency(draft.concurrency)
        runnerStopOnFirstFailure = draft.stopOnFirstFailure
        runnerDraftInitialized = true
    }

    // MARK: - 打开窗口前的预选 / 配置草稿操作

    /// 打开批量运行窗口前调用：按入口预选集合 / 请求，并在首次打开时把环境默认到当前选中环境。
    ///
    /// - 显式 `collectionID`（侧栏集合右键「运行集合…」）：选中该集合；`requestIDs` 给定时按它勾选，
    ///   否则勾选该集合全部请求（同一集合再打开且没给 requestIDs 时保留原勾选）。
    /// - 菜单入口（都没给）：当前有选中的请求 → 用它所在集合 + 选中的那些请求；
    ///   没有选中请求 → 保留草稿里的集合（还存在于项目时）与勾选；草稿为空时选第一个集合 + 全部请求。
    /// - 不会重置已有报告 / 运行状态（窗口关了再开报告还在）。
    func prepareRunnerDraft(collectionID: UUID? = nil, requestIDs: Set<UUID>? = nil) {
        if !runnerDraftInitialized {
            runnerEnvironmentID = selectedEnvironmentID
            runnerDraftInitialized = true
        }
        if let collectionID, let collection = collections.first(where: { $0.id == collectionID }) {
            let all = Set(RunnerSupport.candidates(in: collection).map(\.id))
            let sameCollection = runnerSelectedCollectionID == collection.id
            runnerSelectedCollectionID = collection.id
            if let requestIDs {
                runnerSelectedRequestIDs = requestIDs.intersection(all)
            } else if !sameCollection {
                runnerSelectedRequestIDs = all
            } else {
                let kept = runnerSelectedRequestIDs.intersection(all)
                runnerSelectedRequestIDs = kept.isEmpty ? all : kept
            }
            return
        }
        // 菜单入口：当前选中的请求优先（都在这条主项所在集合里）。
        if let primary = primaryRequestID,
           let collection = collections.first(where: { $0.request(withID: primary) != nil }) {
            let all = Set(RunnerSupport.candidates(in: collection).map(\.id))
            let chosen = selectedRequestIDs.intersection(all)
            runnerSelectedCollectionID = collection.id
            runnerSelectedRequestIDs = chosen.isEmpty ? all : chosen
            return
        }
        if let current = runnerSelectedCollectionID, let collection = collections.first(where: { $0.id == current }) {
            let all = Set(RunnerSupport.candidates(in: collection).map(\.id))
            let kept = runnerSelectedRequestIDs.intersection(all)
            runnerSelectedRequestIDs = kept.isEmpty ? all : kept
            return
        }
        if let first = collections.first {
            runnerSelectedCollectionID = first.id
            runnerSelectedRequestIDs = Set(RunnerSupport.candidates(in: first).map(\.id))
        } else {
            runnerSelectedCollectionID = nil
            runnerSelectedRequestIDs = []
        }
    }

    /// 切换集合：勾选重置成新集合的全部请求（集合里没有请求时为空）。
    func selectRunnerCollection(_ id: UUID?) {
        guard !isRunnerRunning else { return }
        runnerSelectedCollectionID = id
        if let collection = collections.first(where: { $0.id == id }) {
            runnerSelectedRequestIDs = Set(RunnerSupport.candidates(in: collection).map(\.id))
        } else {
            runnerSelectedRequestIDs = []
        }
    }

    /// 勾选 / 取消勾选一条请求。
    func setRunnerRequestSelected(_ id: UUID, _ selected: Bool) {
        guard !isRunnerRunning else { return }
        if selected {
            runnerSelectedRequestIDs.insert(id)
        } else {
            runnerSelectedRequestIDs.remove(id)
        }
    }

    /// 全选当前集合的请求。
    func selectAllRunnerRequests() {
        guard !isRunnerRunning else { return }
        runnerSelectedRequestIDs = Set(runnerCandidateRequests.map(\.id))
    }

    /// 全不选。
    func deselectAllRunnerRequests() {
        guard !isRunnerRunning else { return }
        runnerSelectedRequestIDs = []
    }

    // MARK: - 数据源（CSV / JSON，≤4 MB）

    /// 选一个 CSV 数据源文件（NSOpenPanel）。
    func chooseRunnerCSVDataSource() {
        chooseRunnerDataSourceFile(kind: .csv)
    }

    /// 选一个 JSON 数据源文件（NSOpenPanel）。
    func chooseRunnerJSONDataSource() {
        chooseRunnerDataSourceFile(kind: .json)
    }

    private func chooseRunnerDataSourceFile(kind: RunnerDataSourceKind) {
        let panel = NSOpenPanel()
        panel.title = L10n.t("选择 \(kind.displayName) 数据源", "Choose \(kind.displayName) Data Source")
        panel.message = kind == .csv
            ? L10n.t("CSV：首行是表头，之后每行是一组变量（上限 4 MB / 2000 行 / 64 列）", "CSV: the first row is the header, each row after it is one set of variables (up to 4 MB / 2000 rows / 64 columns)")
            : L10n.t("JSON：顶层是对象数组，每个对象是一组变量（上限 4 MB / 2000 行 / 64 列）", "JSON: an array of objects at the top level, each object is one set of variables (up to 4 MB / 2000 rows / 64 columns)")
        panel.allowedContentTypes = [kind == .csv ? UTType.commaSeparatedText : UTType.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = L10n.t("载入", "Load")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadRunnerDataSource(from: url, kind: kind)
    }

    /// 读文件并解析数据源（≤4 MB；CSV 首行表头 / JSON 顶层对象数组）。
    /// 成功后显示文件名 + 行数；失败时错误内联显示并清空数据源（不允许带错运行）。返回是否成功。
    @discardableResult
    func loadRunnerDataSource(from url: URL, kind: RunnerDataSourceKind) -> Bool {
        let name = url.lastPathComponent
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey])
            if let size = values.fileSize, size > RunnerDataSource.maxBytes {
                throw RunnerDataError.tooLarge(bytes: size, limit: RunnerDataSource.maxBytes)
            }
            let data = try Data(contentsOf: url)
            let source = try RunnerSupport.parseDataSource(data, kind: kind)
            runnerDataSource = source
            runnerDataSourceFileName = name
            runnerDataSourceKind = kind
            runnerDataSourceError = nil
            runnerStatusMessage = L10n.t(
                "已载入 \(kind.displayName) 数据源「\(name)」：\(source.rowCount) 行 × \(source.columns.count) 列",
                "Loaded \(kind.displayName) data source “\(name)”: \(source.rowCount) rows × \(source.columns.count) columns"
            )
            return true
        } catch {
            runnerDataSource = nil
            runnerDataSourceFileName = name
            runnerDataSourceKind = kind
            runnerDataSourceError = RunnerSupport.describe(error)
            runnerStatusMessage = nil
            return false
        }
    }

    /// 清除数据源（含错误状态）。
    func clearRunnerDataSource() {
        runnerDataSource = nil
        runnerDataSourceFileName = nil
        runnerDataSourceKind = nil
        runnerDataSourceError = nil
    }

    // MARK: - 运行 / 取消

    /// 按面板配置开始一次批量运行。返回 false 表示没启动（运行中重复点 / 预检失败）。
    ///
    /// 预检失败会进入 `runnerState = .failed(说明)`（不跑任何请求，也不动之前的 `runnerReport` 之外的状态：
    /// 开始前先把旧报告清掉）。成功启动后 `runnerState = .running(0/total)`。
    @discardableResult
    func startRunner() -> Bool {
        // 运行中禁止重复启动（直接忽略，不排队、不覆盖）。
        guard !isRunnerRunning else { return false }
        runnerStatusMessage = nil
        guard projectURL != nil, store != nil else {
            runnerState = .failed(L10n.t("请先新建或打开一个项目", "Create or open a project first"))
            return false
        }
        if let error = runnerDataSourceError {
            runnerState = .failed(L10n.t("数据源错误：\(error)", "Data source error: \(error)"))
            return false
        }
        guard let collection = runnerCollectionsSelected else {
            runnerState = .failed(L10n.t("先选一个集合", "Select a collection first"))
            return false
        }
        let runnerRequests = RunnerSupport.runnerRequests(in: collection, selectedIDs: runnerSelectedRequestIDs)
        guard !runnerRequests.isEmpty else {
            runnerState = .failed(L10n.t("没有勾选任何请求", "No requests selected"))
            return false
        }

        let environment = runnerEnvironmentID.flatMap { id in environments.first { $0.id == id } }
        // 超时沿用「设置」里的全局单请求超时（与单发一致）。
        let storedTimeout = UserDefaults.standard.double(forKey: "requestTimeoutSeconds")
        let timeout: TimeInterval = storedTimeout > 0 ? storedTimeout : 60
        let configuration = RunnerConfiguration(
            concurrency: RunnerSupport.clampConcurrency(runnerConcurrency),
            perRequestTimeout: timeout,
            stopOnFirstFailure: runnerStopOnFirstFailure
        )
        let dataSource = runnerDataSource
        let initialContext = contextVariables
        let cacheDirectory = store?.cacheDirectoryURL
        let projectDirectory = projectURL
        let client = HTTPClient(
            configuration: urlSessionConfiguration,
            storageDirectory: cacheDirectory,
            networkSettings: networkSettingsProvider()
        )
        let credentials = makeRunnerCredentialCache()
        let scriptCredentialProvider: @Sendable (String) -> String? = { id in
            credentials.credential(id: id)?.secretValue
        }
        let credentialIDs = Array(Set(runnerRequests.flatMap { CredentialReferenceScanner.credentialIDs(in: $0.request) }))
        // 自动管理 Cookie：整个批量运行共用同一个项目 jar（并发安全；前一项响应存的 cookie 后一项对同域名请求自动带上，
        // 与 Postman Runner 一致）；开关关掉传 nil（旧行为）。手写 `Cookie` 头仍优先（Core 保证）。
        let cookieJar = cookieJarForSending()
        // 每请求的集合 / 分组继承信息（变量 / 默认请求头 / 默认认证）：从选中的集合树按请求 id 取。
        var inheritances: [UUID: RequestInheritance] = [:]
        for item in runnerRequests {
            if let inheritance = collection.inheritance(forRequestID: item.id) {
                inheritances[item.id] = inheritance
            }
        }

        runnerGeneration &+= 1
        let generation = runnerGeneration
        runnerTask?.cancel()
        runnerReport = nil
        runnerSelectedItemID = nil
        runnerCancelRequested = false
        let total = runnerRequests.count * (dataSource?.rowCount ?? 1)
        let initialProgress = RunnerProgressSnapshot(done: 0, total: total, currentName: "")
        runnerProgress = initialProgress
        runnerState = .running(initialProgress)

        // 后台执行：令牌刷新（single-flight）→ Runner.execute（并发 / 脚本 / 断言 / 统计全在 Core）。
        runnerTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let owner = self else { return }
            if !credentialIDs.isEmpty {
                await credentials.refreshTokens(for: credentialIDs)
            }
            let report = await Runner.execute(
                requests: runnerRequests,
                environment: environment,
                configuration: configuration,
                dataSource: dataSource,
                initialContext: initialContext,
                inheritances: inheritances,
                credentials: credentials,
                scriptCredentialProvider: scriptCredentialProvider,
                client: client,
                projectDirectory: projectDirectory,
                bodyStorageDirectory: cacheDirectory,
                cookieJar: cookieJar,
                progress: { progress in
                    let snapshot = RunnerProgressSnapshot(
                        done: progress.completed,
                        total: progress.total,
                        currentName: progress.item.requestName
                    )
                    Task { @MainActor in
                        owner.applyRunnerProgress(snapshot, generation: generation)
                    }
                }
            )
            await MainActor.run {
                owner.finishRunner(report, generation: generation)
            }
        }
        return true
    }

    /// 停止运行：取消承载 `Runner.execute` 的 Task → Core 不再开始新项，在途请求中止，
    /// 返回 `cancelled == true` 的报告（状态变 `.cancelled(report)`）。没在运行 / 已请求过则无事发生。
    func cancelRunner() {
        guard isRunnerRunning, !runnerCancelRequested else { return }
        runnerCancelRequested = true
        runnerTask?.cancel()
    }

    /// 主线程：刷新运行进度（代次不符 / 已不在运行就丢弃）。
    private func applyRunnerProgress(_ snapshot: RunnerProgressSnapshot, generation: Int) {
        guard generation == runnerGeneration, isRunnerRunning else { return }
        runnerProgress = snapshot
        runnerState = .running(snapshot)
    }

    /// 主线程：收下报告（代次不符就丢弃）。自动选中第一条失败项（没有就第一条）。
    private func finishRunner(_ report: RunnerReport, generation: Int) {
        guard generation == runnerGeneration else { return }
        runnerTask = nil
        runnerCancelRequested = false
        runnerProgress = nil
        runnerReport = report
        // 批量运行收尾：各请求响应（含重定向中间响应）的 Set-Cookie 已由 Core 存进共享 jar → 落盘 + 刷新计数。
        saveCookieJar()
        runnerState = report.cancelled ? .cancelled(report) : .finished(report)
        if let failed = report.items.first(where: { $0.status == .failed }) {
            runnerSelectedItemID = failed.index
        } else {
            runnerSelectedItemID = report.items.first?.index
        }
        runnerStatusMessage = report.cancelled
            ? L10n.t(
                "运行已取消：完成 \(report.stats.passed + report.stats.failed) 项，取消 \(report.stats.cancelled) 项",
                "Run cancelled: \(report.stats.passed + report.stats.failed) completed, \(report.stats.cancelled) cancelled"
            )
            : L10n.t(
                "运行完成：通过 \(report.stats.passed) / 失败 \(report.stats.failed) / 跳过 \(report.stats.skipped)",
                "Run finished: \(report.stats.passed) passed / \(report.stats.failed) failed / \(report.stats.skipped) skipped"
            )
    }

    /// 清空最近一次报告，回到空状态（运行中不允许清）。
    func clearRunnerReport() {
        guard !isRunnerRunning else { return }
        runnerState = .idle
        runnerReport = nil
        runnerSelectedItemID = nil
        runnerProgress = nil
        runnerStatusMessage = nil
        runnerCancelRequested = false
    }

    /// 换项目时清掉批量运行的状态 / 报告 / 配置草稿（在途运行取消、迟到回调丢弃）。
    func resetRunnerForProjectChange() {
        runnerGeneration &+= 1
        runnerTask?.cancel()
        runnerTask = nil
        runnerState = .idle
        runnerProgress = nil
        runnerReport = nil
        runnerSelectedItemID = nil
        runnerStatusMessage = nil
        runnerCancelRequested = false
        runnerSelectedCollectionID = nil
        runnerSelectedRequestIDs = []
        runnerEnvironmentID = nil
        runnerConcurrency = RunnerConfiguration.defaultConcurrency
        runnerStopOnFirstFailure = false
        runnerDataSource = nil
        runnerDataSourceFileName = nil
        runnerDataSourceKind = nil
        runnerDataSourceError = nil
        runnerDraftInitialized = false
    }

    // MARK: - 报告导出（JUnit XML / JSON，UTF-8）

    /// 当前报告导出成 JUnit XML 字节（没有报告返回 nil）。
    func runnerJUnitData() -> Data? {
        guard let report = runnerReport else { return nil }
        return Data(JUnitReportExporter.export(report).utf8)
    }

    /// 当前报告导出成 JSON 字节（没有报告 / 编码失败返回 nil）。
    func runnerJSONData() -> Data? {
        guard let report = runnerReport else { return nil }
        return try? RunnerJSONExporter.export(report)
    }

    /// 底部「导出 JUnit XML…」：NSSavePanel 选路径 → 后台写文件。
    func exportRunnerReportJUnit() {
        chooseRunnerExportDestination(kind: .junit)
    }

    /// 底部「导出 JSON…」：NSSavePanel 选路径 → 后台写文件。
    func exportRunnerReportJSON() {
        chooseRunnerExportDestination(kind: .json)
    }

    /// 导出到指定路径（JUnit XML）。返回是否成功。
    @discardableResult
    func exportRunnerReportJUnit(to destination: URL) async -> Bool {
        await exportRunnerReport(kind: .junit, to: destination)
    }

    /// 导出到指定路径（JSON）。返回是否成功。
    @discardableResult
    func exportRunnerReportJSON(to destination: URL) async -> Bool {
        await exportRunnerReport(kind: .json, to: destination)
    }

    private func chooseRunnerExportDestination(kind: RunnerExportKind) {
        guard runnerReport != nil else {
            runnerStatusMessage = L10n.t("还没有可导出的报告", "There is no report to export yet")
            return
        }
        let panel = NSSavePanel()
        panel.title = L10n.t("导出 \(kind.displayName) 报告", "Export \(kind.displayName) Report")
        panel.message = L10n.t("选择报告保存位置（报告只含请求摘要与断言结果，不含响应体）", "Choose where to save the report (it contains only request summaries and assertion results, not response bodies)")
        panel.nameFieldStringValue = RunnerSupport.suggestedExportFilename(kind: kind)
        panel.allowedContentTypes = [kind == .junit ? UTType.xml : UTType.json]
        panel.canCreateDirectories = true
        panel.prompt = L10n.t("导出", "Export")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await exportRunnerReport(kind: kind, to: url) }
    }

    /// 后台线程编码 + 原子写盘（UTF-8）；回主线程写状态条消息。
    /// 不写项目文件（由用户选路径）；报告为空时直接返回 false 并给提示。
    @discardableResult
    func exportRunnerReport(kind: RunnerExportKind, to destination: URL) async -> Bool {
        guard let report = runnerReport else {
            runnerStatusMessage = L10n.t("还没有可导出的报告", "There is no report to export yet")
            return false
        }
        let result: Result<Int, Error> = await Task.detached(priority: .userInitiated) {
            Result {
                let data: Data
                switch kind {
                case .junit:
                    data = Data(JUnitReportExporter.export(report).utf8)
                case .json:
                    data = try RunnerJSONExporter.export(report)
                }
                try data.write(to: destination, options: .atomic)
                return data.count
            }
        }.value
        switch result {
        case .success(let bytes):
            runnerStatusMessage = L10n.t(
                "已导出 \(kind.displayName) 报告：\(destination.lastPathComponent)（\(bytes) 字节）",
                "Exported \(kind.displayName) report: \(destination.lastPathComponent) (\(bytes) bytes)"
            )
            return true
        case .failure(let error):
            runnerStatusMessage = L10n.t(
                "导出 \(kind.displayName) 报告失败：\(RunnerSupport.describe(error))",
                "Failed to export the \(kind.displayName) report: \(RunnerSupport.describe(error))"
            )
            return false
        }
    }
}
