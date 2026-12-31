import AppKit
import Foundation
import UniformTypeIdentifiers
import TRequestCore

/// OpenAPI 导入 / 导出、Postman 导入、复制为代码：AppModel 的状态与流程部分。
///
/// 纯解析 / 写盘规则在 `ImportExportSupport.swift`；这里负责：
/// - 文件面板（NSOpenPanel / NSSavePanel，主线程）
/// - 读文件 + 解析 / 导出写盘放到后台线程（`Task.detached`），回主线程更新 UI 状态
/// - 把导入计划写进项目（集合走 `applyCollectionChange`：写盘 + 可撤销；环境走 `store.save(environment:)`）
extension AppModel {

    // MARK: - 文件类型

    /// OpenAPI 导入允许的类型：.json / .yaml / .yml。
    static var openAPIImportContentTypes: [UTType] {
        var types: [UTType] = [.json]
        for ext in ["yaml", "yml"] {
            if let type = UTType(filenameExtension: ext), !types.contains(type) {
                types.append(type)
            }
        }
        return types
    }

    // MARK: - 导入：选文件 → 后台解析 → 预览 sheet

    /// 文件菜单「导入 OpenAPI…」：选一个 .json / .yaml / .yml 文件。
    func chooseOpenAPIImportFile() {
        guard store != nil else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return
        }
        let panel = NSOpenPanel()
        panel.title = L10n.t("导入 OpenAPI", "Import OpenAPI")
        panel.message = L10n.t("选择 OpenAPI 3.0 / 3.1 文档（JSON 或 YAML，最大 10 MB）", "Choose an OpenAPI 3.0 / 3.1 document (JSON or YAML, up to 10 MB)")
        panel.allowedContentTypes = Self.openAPIImportContentTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = L10n.t("导入", "Import")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await stageOpenAPIImport(from: url) }
    }

    /// 文件菜单「导入 Postman…」：选 Postman Collection v2.1 或 Postman Environment 的 JSON。
    func choosePostmanImportFile() {
        guard store != nil else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return
        }
        let panel = NSOpenPanel()
        panel.title = L10n.t("导入 Postman", "Import Postman")
        panel.message = L10n.t("选择 Postman Collection v2.1 或 Postman Environment 的 JSON 文件（最大 10 MB）", "Choose a Postman Collection v2.1 or Postman Environment JSON file (up to 10 MB)")
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = L10n.t("导入", "Import")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await stagePostmanImport(from: url) }
    }

    /// 文件菜单「导入 Insomnia…」：选 Insomnia 导出的 JSON（格式 v3 / v4 / v5）。
    func chooseInsomniaImportFile() {
        guard store != nil else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return
        }
        let panel = NSOpenPanel()
        panel.title = L10n.t("导入 Insomnia", "Import Insomnia")
        panel.message = L10n.t("选择 Insomnia 导出的 JSON 文件（格式 v3 / v4 / v5，最大 10 MB）", "Choose an Insomnia export JSON file (format v3 / v4 / v5, up to 10 MB)")
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = L10n.t("导入", "Import")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await stageInsomniaImport(from: url) }
    }

    /// 后台读文件 + 解析 OpenAPI（≤10 MB，超限 / 读不了 / 解析失败都变成带错误的计划），回主线程设 `importPlan`。
    func stageOpenAPIImport(from url: URL) async {
        guard store != nil else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return
        }
        let existingNames = collections.map(\.name)
        let sourceName = url.lastPathComponent
        let plan: ImportPlan
        do {
            plan = try await Task.detached(priority: .userInitiated) {
                let text = try ImportExportSupport.readImportText(at: url)
                return ImportExportSupport.makeOpenAPIPlan(
                    text: text,
                    sourceName: sourceName,
                    existingCollectionNames: existingNames
                )
            }.value
        } catch {
            plan = ImportPlan(
                kind: .openAPI,
                sourceName: sourceName,
                title: sourceName,
                errors: [ImportExportSupport.describe(error)]
            )
        }
        importPlan = plan
    }

    /// 后台读文件 + 解析 Postman（自动识别 Collection / Environment），回主线程设 `importPlan`。
    func stagePostmanImport(from url: URL) async {
        guard store != nil else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return
        }
        let existingCollectionNames = collections.map(\.name)
        let existingEnvironmentNames = environments.map(\.name)
        let sourceName = url.lastPathComponent
        let plan: ImportPlan
        do {
            plan = try await Task.detached(priority: .userInitiated) {
                let text = try ImportExportSupport.readImportText(at: url)
                return ImportExportSupport.makePostmanPlan(
                    text: text,
                    sourceName: sourceName,
                    existingCollectionNames: existingCollectionNames,
                    existingEnvironmentNames: existingEnvironmentNames
                )
            }.value
        } catch {
            plan = ImportPlan(
                kind: .postmanCollection,
                sourceName: sourceName,
                title: sourceName,
                errors: [ImportExportSupport.describe(error)]
            )
        }
        importPlan = plan
    }

    /// 后台读文件 + 解析 Insomnia 导出（≤10 MB，超限 / 读不了 / 解析失败都变成带错误的计划），回主线程设 `importPlan`。
    func stageInsomniaImport(from url: URL) async {
        guard store != nil else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return
        }
        let existingCollectionNames = collections.map(\.name)
        let existingEnvironmentNames = environments.map(\.name)
        let sourceName = url.lastPathComponent
        let plan: ImportPlan
        do {
            plan = try await Task.detached(priority: .userInitiated) {
                let text = try ImportExportSupport.readImportText(at: url)
                return ImportExportSupport.makeInsomniaPlan(
                    text: text,
                    sourceName: sourceName,
                    existingCollectionNames: existingCollectionNames,
                    existingEnvironmentNames: existingEnvironmentNames
                )
            }.value
        } catch {
            plan = ImportPlan(
                kind: .insomnia,
                sourceName: sourceName,
                title: sourceName,
                errors: [ImportExportSupport.describe(error)]
            )
        }
        importPlan = plan
    }

    /// 关掉导入预览 sheet（取消）。
    func dismissImportPreview() {
        importPlan = nil
    }

    /// 确认导入：把计划里的集合追加到项目（写盘、可撤销、展开并选中第一个新集合），环境写进 `environments/`。
    /// 预览打开期间可能新建了同名集合 / 环境，这里再避让一次重名。
    @discardableResult
    func confirmImportPreview() -> Bool {
        guard let plan = importPlan else { return false }
        importPlan = nil
        guard plan.isSuccess else { return false }
        guard let store else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return false
        }

        var importedCollections: [CollectionGroup] = []
        if !plan.collections.isEmpty {
            flushDraftQuietly()
            let actionName: String
            switch plan.kind {
            case .openAPI:
                actionName = L10n.t("导入 OpenAPI", "Import OpenAPI")
            case .postmanCollection, .postmanEnvironment:
                actionName = L10n.t("导入 Postman", "Import Postman")
            case .insomnia:
                actionName = L10n.t("导入 Insomnia", "Import Insomnia")
            }
            let ok = applyCollectionChange(named: actionName) { collections in
                let names = ImportExportSupport.uniqueNames(
                    plan.collections.map(\.name),
                    existing: Set(collections.map(\.name))
                )
                // 单父树：导入的集合 / 分组 / 请求 id 如果和现有项目撞了（Postman / Insomnia 用稳定派生 id，
                // 同一份文件导入第二次会一模一样）就整棵重新发号，避免同一请求挂进两个集合 / 两处。
                var takenIDs = CollectionGroup.treeIDs(in: collections)
                for (collection, name) in zip(plan.collections, names) {
                    var copy = collection
                    copy.name = name
                    if !takenIDs.isDisjoint(with: copy.treeIDs()) {
                        copy = copy.reidentified()
                    }
                    copy = copy.normalized()
                    takenIDs.formUnion(copy.treeIDs())
                    collections.append(copy)
                    importedCollections.append(copy)
                }
                return !importedCollections.isEmpty
            }
            guard ok else { return false }
        }

        var importedEnvironmentNames: [String] = []
        if !plan.environments.isEmpty {
            var updated = environments
            for environment in plan.environments {
                var candidate = environment
                candidate.name = EnvironmentEditing.uniqueName(environment.name, in: updated)
                do {
                    try store.save(environment: candidate)
                } catch {
                    message = L10n.t("保存环境失败：\(ImportExportSupport.describe(error))", "Failed to save environment: \(ImportExportSupport.describe(error))")
                    if importedEnvironmentNames.isEmpty && importedCollections.isEmpty {
                        return false
                    }
                    break
                }
                updated.append(candidate)
                importedEnvironmentNames.append(candidate.name)
            }
            environments = EnvironmentEditing.sorted(updated)
        }

        // 展开新集合，并选中第一个导入集合里的第一条请求。
        for collection in importedCollections {
            collapsedCollectionIDs.remove(collection.id)
        }
        if let firstRequestID = importedCollections.first?.flattenedRequests().first?.request.id {
            selectOnly(firstRequestID)
        }

        message = ImportExportSupport.importCompletionMessage(
            plan: plan,
            importedCollections: importedCollections,
            importedEnvironmentNames: importedEnvironmentNames
        )
        return true
    }

    // MARK: - 导出 OpenAPI

    /// 文件菜单「导出 OpenAPI…」（`scopeCollectionID` 非空 = 从侧栏集合标题右键进来，默认导出该集合）。
    /// 项目里一个请求都没有时只提示、不弹 sheet。
    func beginOpenAPIExport(scopeCollectionID: UUID? = nil) {
        guard store != nil else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return
        }
        let totalRequests = collections.reduce(0) { $0 + $1.flattenedRequests().count }
        guard totalRequests > 0 else {
            message = L10n.t("项目里还没有请求，无法导出 OpenAPI", "There are no requests in this project yet — nothing to export as OpenAPI")
            return
        }
        let scopes = ImportExportSupport.exportScopes(collections: collections, projectName: projectName)
        let preferredCollectionID = scopeCollectionID
            ?? primaryRequestID.flatMap { id in collections.first { $0.request(withID: id) != nil }?.id }
        let selectedID = ImportExportSupport.defaultScopeID(
            collections: collections,
            preferredCollectionID: preferredCollectionID
        )
        let title = scopes.first(where: { $0.id == selectedID })?.title ?? projectName
        exportSheet = OpenAPIExportSheetState(
            scopes: scopes,
            selectedScopeID: selectedID,
            suggestedFilename: ImportExportSupport.suggestedFilename(
                scopeID: selectedID,
                scopeTitle: title,
                projectName: projectName
            )
        )
    }

    /// 导出 sheet 里换范围：同步更新默认文件名。
    func updateOpenAPIExportScope(_ scopeID: String) {
        guard var sheet = exportSheet, sheet.scopes.contains(where: { $0.id == scopeID }) else { return }
        sheet.selectedScopeID = scopeID
        let title = sheet.scopes.first(where: { $0.id == scopeID })?.title ?? projectName
        sheet.suggestedFilename = ImportExportSupport.suggestedFilename(
            scopeID: scopeID,
            scopeTitle: title,
            projectName: projectName
        )
        exportSheet = sheet
    }

    /// 导出 sheet 里点「选择位置并导出…」：NSSavePanel 选路径后后台写盘。
    func chooseOpenAPIExportDestination() {
        guard let sheet = exportSheet, !sheet.isExporting, sheet.outcome == nil else { return }
        let panel = NSSavePanel()
        panel.title = L10n.t("导出 OpenAPI", "Export OpenAPI")
        panel.message = L10n.t("选择导出的 OpenAPI JSON 文件位置", "Choose where to save the exported OpenAPI JSON file")
        panel.nameFieldStringValue = sheet.suggestedFilename
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.prompt = L10n.t("导出", "Export")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await exportOpenAPI(scopeID: sheet.selectedScopeID, to: url) }
    }

    /// 后台线程导出 + 写盘；回主线程把结果 / 错误写进 sheet 与状态栏。
    func exportOpenAPI(scopeID: String, to destination: URL) async {
        guard var sheet = exportSheet else { return }
        sheet.isExporting = true
        sheet.errorMessage = nil
        sheet.outcome = nil
        exportSheet = sheet

        let snapshotCollections = collections
        let snapshotProjectName = projectName
        let result: Result<OpenAPIExportOutcome, Error>
        do {
            let outcome = try await Task.detached(priority: .userInitiated) {
                try ImportExportSupport.performOpenAPIExport(
                    collections: snapshotCollections,
                    projectName: snapshotProjectName,
                    scopeID: scopeID,
                    destination: destination
                )
            }.value
            result = .success(outcome)
        } catch {
            result = .failure(error)
        }

        // 导出期间 sheet 可能被关掉：那就不再改界面。
        guard var latest = exportSheet else { return }
        latest.isExporting = false
        switch result {
        case .success(let outcome):
            latest.outcome = outcome
            exportSheet = latest
            message = ImportExportSupport.exportCompletionMessage(outcome)
        case .failure(let error):
            let text = ImportExportSupport.describe(error)
            latest.errorMessage = text
            exportSheet = latest
            message = L10n.t("导出 OpenAPI 失败：\(text)", "OpenAPI export failed: \(text)")
        }
    }

    /// 关闭导出 sheet。
    func dismissExportSheet() {
        exportSheet = nil
    }

    // MARK: - 复制为代码（cURL / Swift / Python / JavaScript）

    /// 一条请求按当前环境解析后生成的目标语言代码 + 提醒（不写剪贴板）。
    /// 解析方式和「复制为 cURL」一致：`{{变量}}` 用当前环境，没有环境时保留占位符。
    func codeGeneration(for request: APIRequest, language: CodeSnippetLanguage) -> CodeGeneration {
        CodeGenerator.generateDetailed(language: language, request: request, environment: selectedEnvironment)
    }

    /// 把当前草稿（编辑器里最新内容）复制成指定语言的代码并放到剪贴板。
    /// 代码生成在后台线程跑（大请求体不卡主线程），生成完回主线程写剪贴板 + 状态栏提示。
    func copyDraftAsCode(language: CodeSnippetLanguage) {
        guard draftIsPersisted else { return }
        startCodeCopy(request: draftRequest(), environment: selectedEnvironment, language: language)
    }

    /// 把侧栏里的一条已保存请求复制成指定语言的代码；如果它就是当前草稿用编辑器最新内容。
    func copyRequestAsCode(id: UUID, language: CodeSnippetLanguage) {
        let request: APIRequest?
        if id == draftID, draftIsPersisted {
            request = draftRequest()
        } else {
            request = findRequest(id: id)
        }
        guard let request else { return }
        startCodeCopy(request: request, environment: selectedEnvironment, language: language)
    }

    private func startCodeCopy(request: APIRequest, environment: APIEnvironment?, language: CodeSnippetLanguage) {
        Task { [weak self] in
            let generation = await Task.detached(priority: .userInitiated) {
                CodeGenerator.generateDetailed(language: language, request: request, environment: environment)
            }.value
            guard let self else { return }
            _ = self.copyCodeToPasteboard(generation, name: request.name)
        }
    }

    @discardableResult
    private func copyCodeToPasteboard(_ generation: CodeGeneration, name: String) -> CodeGeneration {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(generation.snippet, forType: .string)
        message = ImportExportSupport.codeCopyMessage(requestName: name, generation: generation)
        return generation
    }
}
