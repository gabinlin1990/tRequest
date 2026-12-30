import SwiftUI
import AppKit
import TRequestCore

/// 侧栏一行（一条请求）。
struct SidebarRequest: Identifiable, Hashable {
    let id: UUID
    let name: String
    let method: HTTPMethod
    let path: [String]
}

/// 侧栏一组（一个集合）。
struct SidebarSection: Identifiable, Hashable {
    let id: UUID
    let title: String
    let requests: [SidebarRequest]
}

/// 请求体编辑类型（M0 只支持 无 / JSON / 纯文本）。
enum DraftBodyKind: String, CaseIterable, Identifiable {
    case none
    case json
    case text

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "无"
        case .json: return "JSON"
        case .text: return "纯文本"
        }
    }
}

/// 界面状态（全部在 MainActor 上）。所有错误只提示，不崩。
@MainActor
final class AppModel: ObservableObject {
    // MARK: - 项目

    @Published var projectURL: URL?
    @Published var projectName: String = "未打开项目"
    @Published var collections: [CollectionGroup] = []
    @Published var sidebarSections: [SidebarSection] = []
    @Published var environments: [APIEnvironment] = []
    @Published var selectedEnvironmentID: UUID?

    /// 侧栏里被折叠起来的集合（默认展开）。
    @Published var collapsedCollectionIDs: Set<UUID> = []

    @Published var selectedRequestID: UUID? {
        didSet {
            guard oldValue != selectedRequestID else { return }
            loadDraftFromSelection()
        }
    }

    // MARK: - 草稿（当前编辑中的请求）

    @Published var draftID: UUID = UUID()
    @Published var draftName: String = "新请求"
    @Published var draftMethod: HTTPMethod = .get
    @Published var draftURL: String = "https://httpbin.org/get"
    @Published var draftQueryItems: [KeyValueItem] = []
    @Published var draftHeaders: [KeyValueItem] = []
    @Published var draftBodyKind: DraftBodyKind = .none
    @Published var draftBodyText: String = ""
    @Published var draftAuth: APIAuthRef = .none

    /// 当前草稿是否对应项目里的某条已保存请求。
    @Published private(set) var draftIsPersisted: Bool = false

    // MARK: - 响应

    @Published var response: HTTPResponse?
    @Published var responseError: String?
    @Published var isSending: Bool = false

    // MARK: - 提示

    @Published var message: String?
    @Published var warnings: [String] = []

    // MARK: - 内部

    private var store: ProjectStore?
    private var sendTask: Task<Void, Never>?
    private var autosaveTask: Task<Void, Never>?

    /// 展示用响应体预览上限（字符），大响应不在界面里整段渲染。
    static let bodyPreviewLimit = 20_000

    init() {
        // 开发 / 自动化用：环境变量 TREQUEST_PROJECT_PATH 指到一个项目目录时，启动即打开它
        //（目录里没有 project.json 就新建一个）。不设这个变量时行为和以前一样。
        if let path = ProcessInfo.processInfo.environment["TREQUEST_PROJECT_PATH"], !path.isEmpty {
            openOrCreateProject(at: URL(fileURLWithPath: path))
        }
    }

    /// 打开已有项目；目录还是空的就新建（不弹面板）。
    func openOrCreateProject(at url: URL) {
        do {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("project.json").path) {
                apply(store: try ProjectStore.loadProject(at: url))
            } else {
                apply(store: try ProjectStore.createProject(at: url, name: url.lastPathComponent, initGit: false))
            }
        } catch {
            message = "打开项目失败：\(describe(error))"
        }
    }

    // MARK: - 项目操作

    /// 新建项目（NSSavePanel 选目录）。
    func createProject() {
        let panel = NSSavePanel()
        panel.title = "新建 tRequest 项目"
        panel.message = "选择新项目的文件夹位置与名称"
        panel.nameFieldStringValue = "tRequestProject"
        panel.canCreateDirectories = true
        panel.prompt = "创建"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let store = try ProjectStore.createProject(at: url, name: url.lastPathComponent, initGit: true)
            apply(store: store)
            message = "已创建项目：\(url.path)"
        } catch {
            message = "创建项目失败：\(describe(error))"
        }
    }

    /// 打开已有项目（NSOpenPanel 选目录）。
    func openProject() {
        let panel = NSOpenPanel()
        panel.title = "打开 tRequest 项目"
        panel.message = "选择包含 project.json 的项目目录"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "打开"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let store = try ProjectStore.loadProject(at: url)
            apply(store: store)
            message = "已打开项目：\(url.path)"
        } catch {
            message = "打开项目失败：\(describe(error))"
        }
    }

    private func apply(store incoming: ProjectStore) {
        var working = incoming
        projectURL = incoming.rootURL
        warnings = []
        response = nil
        responseError = nil

        var meta: ProjectMeta?
        do {
            meta = try working.loadMeta()
        } catch {
            message = "读取 project.json 失败：\(describe(error))"
        }
        projectName = meta?.name ?? incoming.rootURL.lastPathComponent

        collections = working.listCollections()
        environments = working.listEnvironments()
        warnings = working.warnings
        self.store = working
        selectedEnvironmentID = environments.first?.id
        rebuildSidebar()

        if let first = sidebarSections.first?.requests.first {
            selectedRequestID = first.id
        } else {
            selectedRequestID = nil
            resetDraft()
        }
    }

    // MARK: - 请求操作

    /// 新建请求（放进第一个集合；没有集合就建一个"默认集合"）。
    func newRequest() {
        guard let store else {
            message = "请先新建或打开一个项目"
            return
        }
        let request = APIRequest(name: "新请求", method: .get, url: "https://httpbin.org/get")
        var collection: CollectionGroup
        if let existing = collections.first {
            collection = existing
        } else {
            collection = CollectionGroup(name: "默认集合")
        }
        collection.items.append(.request(request))
        do {
            try store.save(collection: collection)
        } catch {
            message = "保存集合失败：\(describe(error))"
            return
        }
        if collections.isEmpty {
            collections.append(collection)
        } else {
            collections[0] = collection
        }
        rebuildSidebar()
        selectedRequestID = request.id
        message = "已新建请求「\(request.name)」"
    }

    /// 把草稿写回集合树并落盘；成功返回 true。`announce` 控制是否更新提示文案。
    @discardableResult
    private func persistDraft(announce: Bool) -> Bool {
        guard let store else {
            message = "请先新建或打开一个项目"
            return false
        }
        guard draftIsPersisted else {
            message = "当前没有选中已保存的请求"
            return false
        }
        if draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            message = "请求名不能为空"
            return false
        }
        let request = draftRequest()
        var updated = collections
        var touched = false
        for index in updated.indices {
            guard updated[index].updateRequest(request) else { continue }
            do {
                try store.save(collection: updated[index])
            } catch {
                message = "保存失败：\(describe(error))"
                return false
            }
            touched = true
        }
        guard touched else {
            message = "当前请求不在任何集合里，未能保存"
            return false
        }
        collections = updated
        rebuildSidebar()
        if announce { message = "已保存「\(request.name)」" }
        return true
    }

    /// 菜单里的「保存请求」（⌘S）。界面不放保存按钮：草稿改动会自动保存。
    func saveDraft() {
        persistDraft(announce: true)
    }

    /// 草稿字段改动后调用：停 0.6 秒再落盘（自动保存）。
    func scheduleAutosave() {
        guard draftIsPersisted, store != nil else { return }
        autosaveTask?.cancel()
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.draftIsPersisted, self.store != nil else { return }
            guard !self.draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            self.persistDraft(announce: false)
        }
    }

    /// 发送当前草稿。
    func send() {
        guard !isSending else { return }
        let request = draftRequest()
        let variables = selectedEnvironment?.variableContext ?? [:]
        responseError = nil
        response = nil
        isSending = true
        let client = HTTPClient()
        // 超时秒数在「设置」里改（@AppStorage 键 requestTimeoutSeconds）。
        let storedTimeout = UserDefaults.standard.double(forKey: "requestTimeoutSeconds")
        let timeout: TimeInterval = storedTimeout > 0 ? storedTimeout : 60

        sendTask = Task { [weak self] in
            do {
                let result = try await client.send(request, variables: variables, timeout: timeout)
                guard let self else { return }
                self.response = result
                self.responseError = nil
                self.isSending = false
                self.message = "响应 \(result.statusCode) · \(String(format: "%.0f", result.durationMs)) ms"
                // 发送成功后顺手把草稿写回集合（有项目时）。
                self.persistDraft(announce: false)
            } catch is CancellationError {
                guard let self else { return }
                self.responseError = "请求已取消"
                self.isSending = false
            } catch {
                guard let self else { return }
                self.responseError = "请求失败：\(self.describe(error))"
                self.isSending = false
            }
        }
    }

    /// 取消进行中的请求。
    func cancel() {
        sendTask?.cancel()
        sendTask = nil
        isSending = false
    }

    // MARK: - 草稿 ↔ 模型

    private func resetDraft() {
        draftID = UUID()
        draftName = "新请求"
        draftMethod = .get
        draftURL = "https://httpbin.org/get"
        draftQueryItems = []
        draftHeaders = []
        draftBodyKind = .none
        draftBodyText = ""
        draftAuth = .none
        draftIsPersisted = false
    }

    /// 用草稿构造一条 `APIRequest`。
    func draftRequest() -> APIRequest {
        let body: RequestBody
        switch draftBodyKind {
        case .none:
            body = .none
        case .json:
            body = draftBodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? .none
                : .rawJSON(draftBodyText)
        case .text:
            body = draftBodyText.isEmpty ? .none : .rawText(draftBodyText)
        }
        let headers = draftHeaders.filter { !($0.key.trimmingCharacters(in: .whitespaces).isEmpty && $0.value.isEmpty) }
        let queryItems = draftQueryItems.filter { !($0.key.trimmingCharacters(in: .whitespaces).isEmpty && $0.value.isEmpty) }
        return APIRequest(
            id: draftID,
            name: draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未命名请求" : draftName,
            method: draftMethod,
            url: draftURL,
            queryItems: queryItems,
            headers: headers,
            body: body,
            auth: draftAuth
        )
    }

    private func loadDraftFromSelection() {
        guard let selectedRequestID else {
            resetDraft()
            return
        }
        guard let request = findRequest(id: selectedRequestID) else {
            resetDraft()
            return
        }
        draftID = request.id
        draftName = request.name
        draftMethod = request.method
        draftURL = request.url
        draftQueryItems = request.queryItems
        draftHeaders = request.headers
        draftAuth = request.auth
        switch request.body {
        case .none:
            draftBodyKind = .none
            draftBodyText = ""
        case .raw(let text, let contentType):
            let lowered = contentType.lowercased()
            if lowered.contains("json") {
                draftBodyKind = .json
            } else {
                draftBodyKind = .text
            }
            draftBodyText = text
        case .formUrlEncoded, .multipart, .binary:
            // M0 只编辑 raw 正文；其它类型原样保留在项目里，界面暂不编辑。
            draftBodyKind = .text
            draftBodyText = String(describing: request.body.kindName)
        }
        draftIsPersisted = true
        response = nil
        responseError = nil
    }

    private func findRequest(id: UUID) -> APIRequest? {
        for collection in collections {
            if let match = collection.flattenedRequests().first(where: { $0.request.id == id }) {
                return match.request
            }
        }
        return nil
    }

    private func rebuildSidebar() {
        sidebarSections = collections.map { collection in
            let requests = collection.flattenedRequests().map { entry in
                SidebarRequest(
                    id: entry.request.id,
                    name: entry.request.name,
                    method: entry.request.method,
                    path: entry.path
                )
            }
            return SidebarSection(id: collection.id, title: collection.name, requests: requests)
        }
    }

    // MARK: - 侧栏操作（重命名 / 复制 / 删除 / 拖拽排序 / 在 Finder 中显示）

    /// 重命名一条已保存的请求。
    func renameRequest(id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            message = "请求名不能为空"
            return
        }
        guard let index = collectionIndex(containing: id),
              let existing = request(withID: id) else { return }
        var updated = existing
        updated.name = trimmed
        var collection = collections[index]
        guard collection.updateRequest(updated) else { return }
        saveCollection(collection, at: index)
        if draftID == id { draftName = trimmed }
        message = "已重命名为「\(trimmed)」"
    }

    /// 复制一条请求（新 id，名字加「副本」），插在原请求后面并选中它。
    func duplicateRequest(id: UUID) {
        guard let index = collectionIndex(containing: id), let original = request(withID: id) else { return }
        var copy = original
        copy.id = UUID()
        copy.name = "\(original.name) 副本"
        var collection = collections[index]
        guard insertRequest(copy, after: id, in: &collection.items) else { return }
        saveCollection(collection, at: index)
        selectedRequestID = copy.id
        message = "已复制「\(original.name)」"
    }

    /// 删除一条请求；如果删的是当前选中，就选中同集合里的下一条（或别的集合第一条）。
    func deleteRequest(id: UUID) {
        guard let index = collectionIndex(containing: id) else { return }
        let removedName = request(withID: id)?.name ?? "请求"
        var collection = collections[index]
        guard removeRequest(id: id, from: &collection.items) != nil else { return }
        saveCollection(collection, at: index)
        if selectedRequestID == id {
            let remaining = sidebarSections.flatMap { $0.requests }
            let sameSection = sidebarSections.first(where: { $0.id == collection.id })?.requests.first
            selectedRequestID = sameSection?.id ?? remaining.first?.id
        }
        message = "已删除「\(removedName)」"
    }

    /// 拖拽排序：把请求插到 `targetID` 前面（同集合或跨集合都行）。
    @discardableResult
    func moveRequest(id: UUID, before targetID: UUID) -> Bool {
        guard id != targetID, store != nil else { return false }
        guard let sourceIndex = collectionIndex(containing: id),
              let targetIndex = collectionIndex(containing: targetID) else { return false }
        var source = collections[sourceIndex]
        guard let moved = removeRequest(id: id, from: &source.items) else { return false }
        if sourceIndex == targetIndex {
            guard insertRequest(moved, before: targetID, in: &source.items) else { return false }
            saveCollection(source, at: sourceIndex)
            return true
        }
        var target = collections[targetIndex]
        guard insertRequest(moved, before: targetID, in: &target.items) else { return false }
        guard persistCollection(source, at: sourceIndex) else { return false }
        saveCollection(target, at: targetIndex)
        return true
    }

    /// 拖到集合标题上：把请求移到该集合末尾。
    @discardableResult
    func moveRequest(id: UUID, toEndOfCollection collectionID: UUID) -> Bool {
        guard store != nil, let sourceIndex = collectionIndex(containing: id),
              let targetIndex = collections.firstIndex(where: { $0.id == collectionID }) else { return false }
        if sourceIndex == targetIndex {
            // 已经在同一个集合里：只有不在末尾时才需要动。
            let flattened = collections[sourceIndex].flattenedRequests().map { $0.request.id }
            if flattened.last == id { return false }
        }
        var source = collections[sourceIndex]
        guard let moved = removeRequest(id: id, from: &source.items) else { return false }
        if sourceIndex == targetIndex {
            source.items.append(.request(moved))
            saveCollection(source, at: sourceIndex)
            return true
        }
        var target = collections[targetIndex]
        target.items.append(.request(moved))
        guard persistCollection(source, at: sourceIndex) else { return false }
        saveCollection(target, at: targetIndex)
        return true
    }

    /// 在 Finder 里显示项目目录。
    func revealProjectInFinder() {
        guard let url = projectURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// 在 Finder 里显示这条请求所在的集合文件；找不到就退回显示项目目录。
    func revealInFinder(requestID: UUID) {
        guard let store, let index = collectionIndex(containing: requestID) else {
            revealProjectInFinder()
            return
        }
        let file = store.collectionFileURL(id: collections[index].id)
        if FileManager.default.fileExists(atPath: file.path) {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } else {
            revealProjectInFinder()
        }
    }

    /// 在 Finder 里显示某个集合文件。
    func revealInFinder(collectionID: UUID) {
        guard let store, let index = collections.firstIndex(where: { $0.id == collectionID }) else {
            revealProjectInFinder()
            return
        }
        let file = store.collectionFileURL(id: collections[index].id)
        if FileManager.default.fileExists(atPath: file.path) {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } else {
            revealProjectInFinder()
        }
    }

    // MARK: - 集合树内部工具

    private func request(withID id: UUID) -> APIRequest? {
        for collection in collections {
            if let match = collection.flattenedRequests().first(where: { $0.request.id == id }) {
                return match.request
            }
        }
        return nil
    }

    private func collectionIndex(containing requestID: UUID) -> Int? {
        collections.firstIndex { collection in
            collection.flattenedRequests().contains { $0.request.id == requestID }
        }
    }

    /// 写回一个集合（失败只提示）。
    private func saveCollection(_ collection: CollectionGroup, at index: Int) {
        guard persistCollection(collection, at: index) else { return }
        rebuildSidebar()
    }

    @discardableResult
    private func persistCollection(_ collection: CollectionGroup, at index: Int) -> Bool {
        guard let store else { return false }
        do {
            try store.save(collection: collection)
        } catch {
            message = "保存失败：\(describe(error))"
            return false
        }
        if collections.indices.contains(index) {
            collections[index] = collection
        }
        return true
    }

    private func removeRequest(id: UUID, from items: inout [CollectionItem]) -> APIRequest? {
        for index in items.indices {
            switch items[index] {
            case .request(let request):
                if request.id == id {
                    items.remove(at: index)
                    return request
                }
            case .group(var group):
                if let removed = removeRequest(id: id, from: &group.items) {
                    items[index] = .group(group)
                    return removed
                }
            }
        }
        return nil
    }

    private func insertRequest(_ request: APIRequest, before targetID: UUID, in items: inout [CollectionItem]) -> Bool {
        for index in items.indices {
            switch items[index] {
            case .request(let existing):
                if existing.id == targetID {
                    items.insert(.request(request), at: index)
                    return true
                }
            case .group(var group):
                if insertRequest(request, before: targetID, in: &group.items) {
                    items[index] = .group(group)
                    return true
                }
            }
        }
        return false
    }

    private func insertRequest(_ request: APIRequest, after targetID: UUID, in items: inout [CollectionItem]) -> Bool {
        for index in items.indices {
            switch items[index] {
            case .request(let existing):
                if existing.id == targetID {
                    items.insert(.request(request), at: index + 1)
                    return true
                }
            case .group(var group):
                if insertRequest(request, after: targetID, in: &group.items) {
                    items[index] = .group(group)
                    return true
                }
            }
        }
        return false
    }

    // MARK: - 便利

    var selectedEnvironment: APIEnvironment? {
        guard let id = selectedEnvironmentID else { return nil }
        return environments.first { $0.id == id }
    }

    /// 响应体预览（截断到 `bodyPreviewLimit`）。
    func responsePreview() -> String {
        guard let response else { return "" }
        let text = response.displayText
        if text.count > AppModel.bodyPreviewLimit {
            return String(text.prefix(AppModel.bodyPreviewLimit))
        }
        return text
    }

    func responseWasTruncated() -> Bool {
        guard let response else { return false }
        return response.displayText.count > AppModel.bodyPreviewLimit
    }

    private func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }
}
