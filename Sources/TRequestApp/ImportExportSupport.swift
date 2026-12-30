import Foundation
import TRequestCore

/// 导入 / 导出 / 代码生成的纯逻辑辅助（不碰界面、不弹面板、不读写剪贴板）。
///
/// AppModel 只负责「选文件 → 后台线程调这里 → 回主线程更新状态」；
/// 解析规则全部放在这里，方便 `Tests/TRequestAppTests` 直接覆盖。

// MARK: - 导出范围

/// 导出 OpenAPI 时的一个范围：整个项目（`collectionID == nil`）或单个集合。
struct OpenAPIExportScope: Identifiable, Equatable, Sendable {
    let id: String
    let collectionID: UUID?
    let title: String
    let requestCount: Int
}

/// 一次成功导出后的结果（写盘路径 + 导出器给的提醒）。
struct OpenAPIExportOutcome: Equatable, Sendable {
    let destinationPath: String
    let operationCount: Int
    let warnings: [String]
}

/// 导出 OpenAPI sheet 的状态（`AppModel.exportSheet`）。
struct OpenAPIExportSheetState: Identifiable, Equatable {
    let id = UUID()
    var scopes: [OpenAPIExportScope]
    var selectedScopeID: String
    var suggestedFilename: String
    var isExporting: Bool = false
    var outcome: OpenAPIExportOutcome?
    var errorMessage: String?

    var selectedScope: OpenAPIExportScope? {
        scopes.first { $0.id == selectedScopeID }
    }
}

// MARK: - 错误

enum ImportExportError: LocalizedError, Equatable {
    case fileTooLarge(fileName: String, bytes: Int, limitBytes: Int)
    case fileUnreadable(fileName: String, reason: String)
    case fileNotUTF8(fileName: String)
    case scopeNotFound
    case noRequestsInScope(scopeName: String)
    case writeFailed(fileName: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .fileTooLarge(let fileName, let bytes, let limitBytes):
            return L10n.t("文件「\(fileName)」有 \(ImportExportSupport.formatBytes(bytes))，超过 \(ImportExportSupport.formatBytes(limitBytes)) 上限，未导入", "File “\(fileName)” is \(ImportExportSupport.formatBytes(bytes)), over the \(ImportExportSupport.formatBytes(limitBytes)) limit, so it wasn't imported")
        case .fileUnreadable(let fileName, let reason):
            return L10n.t("读取文件「\(fileName)」失败：\(reason)", "Couldn't read “\(fileName)”: \(reason)")
        case .fileNotUTF8(let fileName):
            return L10n.t("文件「\(fileName)」不是 UTF-8 文本，无法解析", "“\(fileName)” isn't UTF-8 text, so it can't be parsed")
        case .scopeNotFound:
            return L10n.t("找不到要导出的集合（可能已经被删掉）", "The collection to export can't be found (it may have been deleted)")
        case .noRequestsInScope(let scopeName):
            return L10n.t("\(scopeName)里还没有可导出的请求", "\(scopeName) has no requests to export")
        case .writeFailed(let fileName, let reason):
            return L10n.t("写入「\(fileName)」失败：\(reason)", "Couldn't write “\(fileName)”: \(reason)")
        }
    }
}

// MARK: - 导入计划

enum ImportPlanKind: String, Equatable, Sendable {
    case openAPI
    case postmanCollection
    case postmanEnvironment
    case insomnia

    var displayName: String {
        switch self {
        case .openAPI: return "OpenAPI"
        case .postmanCollection: return L10n.t("Postman 集合", "Postman Collection")
        case .postmanEnvironment: return L10n.t("Postman 环境", "Postman Environment")
        case .insomnia: return "Insomnia"
        }
    }
}

/// 一次导入的预览计划：集合 / 环境（名字已按现有项目去重）+ warnings / errors。
struct ImportPlan: Identifiable, Equatable, Sendable {
    let id: UUID
    var kind: ImportPlanKind
    var sourceName: String
    var title: String
    var collections: [CollectionGroup]
    var environments: [APIEnvironment]
    var warnings: [String]
    var errors: [String]

    init(
        id: UUID = UUID(),
        kind: ImportPlanKind,
        sourceName: String,
        title: String,
        collections: [CollectionGroup] = [],
        environments: [APIEnvironment] = [],
        warnings: [String] = [],
        errors: [String] = []
    ) {
        self.id = id
        self.kind = kind
        self.sourceName = sourceName
        self.title = title
        self.collections = collections
        self.environments = environments
        self.warnings = warnings
        self.errors = errors
    }

    /// 没有致命错误且确实有可写进项目的东西。
    var isSuccess: Bool {
        errors.isEmpty && !(collections.isEmpty && environments.isEmpty)
    }

    var requestCount: Int {
        collections.reduce(0) { $0 + $1.flattenedRequests().count }
    }

    var variableCount: Int {
        environments.reduce(0) { $0 + $1.variables.count }
    }

    var collectionNames: [String] { collections.map(\.name) }
    var environmentNames: [String] { environments.map(\.name) }

    /// 一行摘要（预览 sheet 用）。
    var summaryText: String {
        var parts: [String] = []
        if !collections.isEmpty {
            parts.append(L10n.t("\(collections.count) 个集合", "\(collections.count) collection(s)"))
            parts.append(L10n.t("\(requestCount) 个请求", "\(requestCount) request(s)"))
        }
        if !environments.isEmpty {
            parts.append(L10n.t("\(environments.count) 个环境", "\(environments.count) environment(s)"))
            if collections.isEmpty {
                parts.append(L10n.t("\(variableCount) 个变量", "\(variableCount) variable(s)"))
            }
        }
        return parts.isEmpty ? L10n.t("没有可导入的内容", "Nothing to Import") : parts.joined(separator: " · ")
    }
}

/// Postman 环境 JSON 的解析结果（`ImportExportSupport.parsePostmanEnvironment`）。
struct PostmanEnvironmentParseResult: Equatable, Sendable {
    var environment: APIEnvironment?
    var warnings: [String] = []
    var errors: [String] = []

    var isSuccess: Bool { environment != nil && errors.isEmpty }
}

// MARK: - 导入 / 导出 / 代码生成辅助

enum ImportExportSupport {

    /// 单个导入文件上限：10 MB（读取前按文件大小拦，读完再复核一次防竞态）。
    static let maxImportFileBytes = 10 * 1024 * 1024
    /// 导出范围里「整个项目」的固定 id。
    static let allScopeID = "all"
    /// Postman 环境缺少 name 时的默认名字。
    static var defaultPostmanEnvironmentName: String { L10n.t("Postman 环境", "Postman Environment") }

    // MARK: 读文件

    /// 读取导入文件文本：≤ `maxBytes`、UTF-8、去掉 BOM。超限给结构化错误，不读进内存。
    static func readImportText(at url: URL, maxBytes: Int = maxImportFileBytes) throws -> String {
        let fileName = url.lastPathComponent
        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        } catch {
            throw ImportExportError.fileUnreadable(fileName: fileName, reason: error.localizedDescription)
        }
        if let isRegular = values.isRegularFile, !isRegular {
            throw ImportExportError.fileUnreadable(fileName: fileName, reason: L10n.t("不是普通文件", "Not a regular file"))
        }
        if let size = values.fileSize, size > maxBytes {
            throw ImportExportError.fileTooLarge(fileName: fileName, bytes: size, limitBytes: maxBytes)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url, options: [.mappedIfSafe])
        } catch {
            throw ImportExportError.fileUnreadable(fileName: fileName, reason: error.localizedDescription)
        }
        if data.count > maxBytes {
            throw ImportExportError.fileTooLarge(fileName: fileName, bytes: data.count, limitBytes: maxBytes)
        }
        guard var text = String(data: data, encoding: .utf8) else {
            throw ImportExportError.fileNotUTF8(fileName: fileName)
        }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return text
    }

    // MARK: 集合 / 环境命名

    /// 按现有名字给一批新名字去重：重名追加「 2」「 3」…；同一批里重名也互相避让。
    static func uniqueNames(_ names: [String], existing: Set<String>) -> [String] {
        var taken = existing
        var result: [String] = []
        for raw in names {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let stem = trimmed.isEmpty ? L10n.t("未命名", "Untitled") : trimmed
            var candidate = stem
            var suffix = 2
            while taken.contains(candidate) {
                candidate = "\(stem) \(suffix)"
                suffix += 1
            }
            taken.insert(candidate)
            result.append(candidate)
        }
        return result
    }

    private static func renamed(_ collection: CollectionGroup, to name: String) -> CollectionGroup {
        var copy = collection
        copy.name = name
        return copy
    }

    // MARK: OpenAPI 导入

    /// 解析一段 OpenAPI 文本（JSON 或 YAML）成导入计划；集合名按现有集合去重。
    static func makeOpenAPIPlan(text: String, sourceName: String, existingCollectionNames: [String]) -> ImportPlan {
        let result = OpenAPIImporter.importSpec(text)
        guard result.isSuccess else {
            let errors = result.errors.isEmpty ? [L10n.t("无法导入这份 OpenAPI 文档", "Couldn't import this OpenAPI document")] : result.errors
            return ImportPlan(
                kind: .openAPI,
                sourceName: sourceName,
                title: result.title.isEmpty ? sourceName : result.title,
                warnings: result.warnings,
                errors: errors
            )
        }
        let names = uniqueNames(result.collections.map(\.name), existing: Set(existingCollectionNames))
        let collections = zip(result.collections, names).map { renamed($0.0, to: $0.1) }
        return ImportPlan(
            kind: .openAPI,
            sourceName: sourceName,
            title: result.title.isEmpty ? sourceName : result.title,
            collections: collections,
            warnings: result.warnings,
            errors: []
        )
    }

    // MARK: Postman 导入（集合 / 环境自动识别）

    /// 解析一段 Postman JSON：是环境就按环境导入，否则按 Collection v2.1 导入。
    static func makePostmanPlan(
        text: String,
        sourceName: String,
        existingCollectionNames: [String],
        existingEnvironmentNames: [String]
    ) -> ImportPlan {
        if let environmentPlan = makePostmanEnvironmentPlan(
            text: text,
            sourceName: sourceName,
            existingEnvironmentNames: existingEnvironmentNames
        ) {
            return environmentPlan
        }
        let result = PostmanImporter.parse(jsonData: text)
        guard result.isSuccess else {
            let errors = result.errors.isEmpty ? [L10n.t("无法识别为 Postman 集合或 Postman 环境", "Not recognized as a Postman collection or Postman environment")] : result.errors
            return ImportPlan(
                kind: .postmanCollection,
                sourceName: sourceName,
                title: result.collection?.name ?? sourceName,
                warnings: result.warnings,
                errors: errors
            )
        }
        let names = uniqueNames(result.collections.map(\.name), existing: Set(existingCollectionNames))
        let collections = zip(result.collections, names).map { renamed($0.0, to: $0.1) }
        var environments = result.environments
        let environmentNames = uniqueNames(environments.map(\.name), existing: Set(existingEnvironmentNames))
        for index in environments.indices {
            environments[index].name = environmentNames[index]
        }
        return ImportPlan(
            kind: .postmanCollection,
            sourceName: sourceName,
            title: result.collection?.name ?? sourceName,
            collections: collections,
            environments: environments,
            warnings: result.warnings,
            errors: []
        )
    }

    /// 判断一个已解析的 JSON 值是不是 Postman environment（`{name, values:[{key,value,enabled,type}]}`）。
    ///
    /// 规则：顶层是对象、没有 `item` / `info`（那是 collection 的形状）、有 `values` 数组，
    /// 且数组元素都是对象（带 `key` 或空对象）——纯字符串数组不算环境。
    static func looksLikePostmanEnvironment(_ value: OpenAPIValue) -> Bool {
        guard value.objectMembers != nil else { return false }
        if value.member("item") != nil || value.member("info") != nil { return false }
        guard let values = value.array("values") else { return false }
        return values.allSatisfy { item in
            guard item.objectMembers != nil else { return false }
            return item.member("key") != nil || (item.objectMembers?.isEmpty ?? false)
        }
    }

    /// 解析一个 Postman environment 对象成 `APIEnvironment`（`secret` / `vault` 类型的值留空并给 warning）。
    static func parsePostmanEnvironment(
        value: OpenAPIValue,
        existingEnvironmentNames: [String]
    ) -> PostmanEnvironmentParseResult {
        guard value.objectMembers != nil else {
            return PostmanEnvironmentParseResult(errors: [L10n.t("不是合法的 Postman 环境：顶层不是 JSON 对象", "Not a valid Postman environment: the top level isn't a JSON object")])
        }
        guard let values = value.array("values") else {
            return PostmanEnvironmentParseResult(errors: [L10n.t("不是合法的 Postman 环境：缺少 values 数组", "Not a valid Postman environment: the values array is missing")])
        }

        var warnings: [String] = []
        let rawName = (value.string("name") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = rawName.isEmpty ? defaultPostmanEnvironmentName : rawName
        if rawName.isEmpty {
            warnings.append(L10n.t("环境缺少 name，使用「\(defaultPostmanEnvironmentName)」", "The environment has no name; using “\(defaultPostmanEnvironmentName)”"))
        }
        let uniqueName = uniqueNames([baseName], existing: Set(existingEnvironmentNames)).first ?? baseName

        var variables: [KeyValueItem] = []
        var skipped = 0
        for item in values {
            guard item.objectMembers != nil else {
                skipped += 1
                continue
            }
            let key = (item.string("key") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else {
                skipped += 1
                continue
            }
            let type = (item.string("type") ?? "default").lowercased()
            // Postman 环境用 enabled，少数导出工具写 disabled；两者都认。
            let enabled = (item.bool("enabled") ?? true) && !(item.bool("disabled") ?? false)
            if type == "secret" || type == "vault" {
                // 明文凭证不写进项目文件：值留空，用户自己填或用凭证引用。
                variables.append(KeyValueItem(key: key, value: "", enabled: enabled))
                warnings.append(L10n.t("变量「\(key)」是 \(type)，值未导入（已留空，请手动填写或改用凭证引用）", "Variable “\(key)” is \(type): its value wasn't imported (it's left empty — fill it in manually or switch to a credential reference)"))
                continue
            }
            let rawValue = item.member("value")?.exampleText ?? ""
            variables.append(KeyValueItem(key: key, value: rawValue, enabled: enabled))
        }
        if skipped > 0 {
            warnings.append(L10n.t("跳过 \(skipped) 个缺少 key 的变量", "Skipped \(skipped) variable(s) with no key"))
        }

        let environment = APIEnvironment(name: uniqueName, variables: variables)
        return PostmanEnvironmentParseResult(environment: environment, warnings: warnings, errors: [])
    }

    /// 如果能识别成 Postman 环境就返回环境导入计划；不是环境返回 nil（交给集合解析）。
    static func makePostmanEnvironmentPlan(
        text: String,
        sourceName: String,
        existingEnvironmentNames: [String]
    ) -> ImportPlan? {
        guard let value = OpenAPIJSON.parse(text).value, looksLikePostmanEnvironment(value) else {
            return nil
        }
        let parsed = parsePostmanEnvironment(value: value, existingEnvironmentNames: existingEnvironmentNames)
        let title = parsed.environment?.name ?? sourceName
        return ImportPlan(
            kind: .postmanEnvironment,
            sourceName: sourceName,
            title: title,
            collections: [],
            environments: parsed.environment.map { [$0] } ?? [],
            warnings: parsed.warnings,
            errors: parsed.errors
        )
    }

    // MARK: Insomnia 导入

    /// 解析一段 Insomnia 导出 JSON（`_type: "export"`，`__export_format` 3 / 4 / 5）成导入计划；
    /// 集合 / 环境名按现有名字去重（重名追加「 2」…），规则见 `InsomniaImporter`。
    static func makeInsomniaPlan(
        text: String,
        sourceName: String,
        existingCollectionNames: [String],
        existingEnvironmentNames: [String]
    ) -> ImportPlan {
        let result = InsomniaImporter.parse(jsonData: text)
        guard result.isSuccess else {
            let errors = result.errors.isEmpty
                ? [L10n.t("无法识别为 Insomnia 导出文件", "Not recognized as an Insomnia export")]
                : result.errors
            return ImportPlan(
                kind: .insomnia,
                sourceName: sourceName,
                title: result.collection?.name ?? sourceName,
                warnings: result.warnings,
                errors: errors
            )
        }
        let names = uniqueNames(result.collections.map(\.name), existing: Set(existingCollectionNames))
        let collections = zip(result.collections, names).map { renamed($0.0, to: $0.1) }
        var environments = result.environments
        let environmentNames = uniqueNames(environments.map(\.name), existing: Set(existingEnvironmentNames))
        for index in environments.indices {
            environments[index].name = environmentNames[index]
        }
        return ImportPlan(
            kind: .insomnia,
            sourceName: sourceName,
            title: result.collection?.name ?? result.environments.first?.name ?? sourceName,
            collections: collections,
            environments: environments,
            warnings: result.warnings,
            errors: []
        )
    }

    // MARK: 导入完成文案

    /// 导入确认后的状态栏提示（用实际写进去的集合 / 环境名）。
    static func importCompletionMessage(
        plan: ImportPlan,
        importedCollections: [CollectionGroup],
        importedEnvironmentNames: [String]
    ) -> String {
        var parts: [String] = []
        switch plan.kind {
        case .openAPI:
            let requestCount = importedCollections.reduce(0) { $0 + $1.flattenedRequests().count }
            parts.append(L10n.t("已导入 OpenAPI「\(plan.title)」：\(importedCollections.count) 个集合、\(requestCount) 个请求", "Imported OpenAPI “\(plan.title)”: \(importedCollections.count) collection(s), \(requestCount) request(s)"))
        case .postmanCollection:
            let requestCount = importedCollections.reduce(0) { $0 + $1.flattenedRequests().count }
            parts.append(L10n.t("已导入 Postman 集合「\(plan.title)」：\(requestCount) 个请求", "Imported Postman collection “\(plan.title)”: \(requestCount) request(s)"))
        case .postmanEnvironment:
            let variableCount = plan.variableCount
            parts.append(L10n.t("已导入 Postman 环境：\(variableCount) 个变量", "Imported Postman environment: \(variableCount) variable(s)"))
        case .insomnia:
            if importedCollections.count == 1, let only = importedCollections.first {
                let requestCount = only.flattenedRequests().count
                parts.append(L10n.t("已导入 Insomnia「\(only.name)」：\(requestCount) 个请求", "Imported Insomnia “\(only.name)”: \(requestCount) request(s)"))
            } else if !importedCollections.isEmpty {
                let requestCount = importedCollections.reduce(0) { $0 + $1.flattenedRequests().count }
                parts.append(L10n.t("已导入 Insomnia：\(importedCollections.count) 个集合、\(requestCount) 个请求", "Imported Insomnia: \(importedCollections.count) collection(s), \(requestCount) request(s)"))
            } else {
                let variableCount = plan.variableCount
                parts.append(L10n.t("已导入 Insomnia 环境：\(variableCount) 个变量", "Imported Insomnia environment: \(variableCount) variable(s)"))
            }
        }
        if !importedEnvironmentNames.isEmpty {
            let names = importedEnvironmentNames.map { L10n.t("「\($0)」", "“\($0)”") }.joined(separator: L10n.t("、", ", "))
            parts.append(L10n.t("环境 \(names)", "environment \(names)"))
        }
        var text = parts.joined(separator: L10n.t("；", "; "))
        if !plan.warnings.isEmpty {
            text += L10n.t("（\(plan.warnings.count) 条提示）", " (\(plan.warnings.count) warning(s))")
        }
        return text
    }

    // MARK: OpenAPI 导出

    /// 导出范围列表：第一项是整个项目，后面每个集合一项。
    static func exportScopes(collections: [CollectionGroup], projectName: String) -> [OpenAPIExportScope] {
        let projectLabel = projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        let total = collections.reduce(0) { $0 + $1.flattenedRequests().count }
        var scopes = [
            OpenAPIExportScope(
                id: allScopeID,
                collectionID: nil,
                title: projectLabel.isEmpty ? L10n.t("当前项目", "Current Project") : L10n.t("当前项目（\(projectLabel)）", "Current Project (\(projectLabel))"),
                requestCount: total
            )
        ]
        for collection in collections {
            scopes.append(OpenAPIExportScope(
                id: collection.id.uuidString,
                collectionID: collection.id,
                title: collection.name,
                requestCount: collection.flattenedRequests().count
            ))
        }
        return scopes
    }

    /// 默认选中哪个范围：优先指定 / 主选中请求所在集合，否则整个项目。
    static func defaultScopeID(collections: [CollectionGroup], preferredCollectionID: UUID?) -> String {
        if let preferredCollectionID, collections.contains(where: { $0.id == preferredCollectionID }) {
            return preferredCollectionID.uuidString
        }
        return allScopeID
    }

    /// 去掉文件名里不安全的字符（`/`、`:` 等），空白压缩，截断到 80 字符。
    static func sanitizedFilename(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var cleaned = ""
        for character in trimmed {
            if character == "/" || character == "\\" || character == ":" || character == "\0" || character.isNewline {
                cleaned.append("-")
            } else {
                cleaned.append(character)
            }
        }
        cleaned = cleaned.split(whereSeparator: { $0 == " " }).joined(separator: " ")
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        if cleaned.count > 80 { cleaned = String(cleaned.prefix(80)) }
        return cleaned.isEmpty ? "tRequest" : cleaned
    }

    /// 导出保存面板的默认文件名。
    static func suggestedFilename(scopeID: String, scopeTitle: String, projectName: String) -> String {
        let base: String
        if scopeID == allScopeID {
            base = projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "tRequest" : projectName
        } else {
            base = scopeTitle
        }
        return "\(sanitizedFilename(base)).openapi.json"
    }

    /// 在后台线程执行：按范围导出 OpenAPI JSON 并原子写入 `destination`。
    static func performOpenAPIExport(
        collections: [CollectionGroup],
        projectName: String,
        scopeID: String,
        destination: URL
    ) throws -> OpenAPIExportOutcome {
        let selected: [CollectionGroup]
        let fallbackTitle: String
        if scopeID == allScopeID {
            selected = collections
            let trimmed = projectName.trimmingCharacters(in: .whitespacesAndNewlines)
            fallbackTitle = trimmed.isEmpty ? OpenAPIExporter.defaultTitle : trimmed
        } else {
            guard let collection = collections.first(where: { $0.id.uuidString == scopeID }) else {
                throw ImportExportError.scopeNotFound
            }
            selected = [collection]
            let trimmed = collection.name.trimmingCharacters(in: .whitespacesAndNewlines)
            fallbackTitle = trimmed.isEmpty ? OpenAPIExporter.defaultTitle : trimmed
        }
        let requestCount = selected.reduce(0) { $0 + $1.flattenedRequests().count }
        guard requestCount > 0 else {
            if scopeID == allScopeID {
                throw ImportExportError.noRequestsInScope(scopeName: L10n.t("项目", "The project"))
            }
            let name = selected.first?.name ?? L10n.t("所选集合", "The selected collection")
            throw ImportExportError.noRequestsInScope(scopeName: L10n.t("集合「\(name)」", "Collection “\(name)”"))
        }
        let result = OpenAPIExporter.export(collections: selected, title: fallbackTitle)
        do {
            try Data(result.json.utf8).write(to: destination, options: .atomic)
        } catch {
            throw ImportExportError.writeFailed(fileName: destination.lastPathComponent, reason: error.localizedDescription)
        }
        return OpenAPIExportOutcome(
            destinationPath: destination.path,
            operationCount: result.operationCount,
            warnings: result.warnings
        )
    }

    /// 导出完成后的状态栏提示。
    static func exportCompletionMessage(_ outcome: OpenAPIExportOutcome) -> String {
        var text: String
        if outcome.operationCount == 0 {
            text = L10n.t("已写出 OpenAPI 文件，但没有可写入的操作（见提示）", "OpenAPI file written, but there were no operations to write (see warnings)")
        } else {
            text = L10n.t("已导出 OpenAPI：\(outcome.operationCount) 个操作", "Exported OpenAPI: \(outcome.operationCount) operation(s)")
        }
        if !outcome.warnings.isEmpty {
            text += L10n.t("（\(outcome.warnings.count) 条提示）", " (\(outcome.warnings.count) warning(s))")
        }
        return text
    }

    // MARK: 代码生成

    /// 复制为代码后的状态栏提示（把生成时的第一条提醒也带上）。
    static func codeCopyMessage(requestName: String, generation: CodeGeneration) -> String {
        var text = L10n.t("已复制「\(requestName)」的 \(generation.language.displayName) 代码", "Copied \(generation.language.displayName) code for “\(requestName)”")
        if let warning = generation.warnings.first {
            text += " · \(warning)"
        }
        return text
    }

    // MARK: 文本辅助

    static func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }

    static func formatBytes(_ bytes: Int) -> String {
        if bytes >= 1024 * 1024 {
            let value = Double(bytes) / Double(1024 * 1024)
            return String(format: "%.1f MB", value)
        }
        if bytes >= 1024 {
            return "\(bytes / 1024) KB"
        }
        return "\(bytes) B"
    }
}
