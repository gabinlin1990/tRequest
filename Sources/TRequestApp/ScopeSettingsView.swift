import SwiftUI
import AppKit
import TRequestCore

/// 集合 / 分组设置的编辑目标。
enum ScopeSettingsTarget: Equatable {
    /// 集合根（集合级变量 / 默认请求头 / 默认认证）。
    case collection(UUID)
    /// 某个分组（同一集合树里的递归分组）。
    case group(collectionID: UUID, groupID: UUID)
}

/// 集合 / 分组设置窗口（侧栏集合标题 / 分组标题右键「集合设置…」「分组设置…」打开）。
///
/// 编辑三层默认值：变量（可标私密 → 真值只落本机 `.trequest/secrets.json`）、默认请求头、默认认证
///（复用请求认证的凭证下拉）。编辑期间是窗口内本地草稿；点「保存」走 `AppModel.saveCollectionSettings` /
/// `saveGroupSettings` → `applyCollectionChange`（可撤销 + 落盘 + `ProjectStore` 自动拆分 secret）。
/// 关窗即释放（`AuxiliaryWindowHost`）。
@MainActor
enum ScopeSettingsWindow {
    static let collectionWindowIdentifier = "tRequest.collectionSettings"
    static let groupWindowIdentifier = "tRequest.groupSettings"
    private static var collectionHost: AuxiliaryWindowHost?
    private static var groupHost: AuxiliaryWindowHost?

    static func showCollection(model: AppModel, collectionID: UUID) {
        if let window = collectionHost?.window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = makeWindow(
            model: model,
            target: .collection(collectionID),
            title: "集合设置",
            identifier: collectionWindowIdentifier
        )
        collectionHost = AuxiliaryWindowHost(window: window, onClose: { collectionHost = nil })
        window.makeKeyAndOrderFront(nil)
    }

    static func showGroup(model: AppModel, collectionID: UUID, groupID: UUID) {
        if let window = groupHost?.window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = makeWindow(
            model: model,
            target: .group(collectionID: collectionID, groupID: groupID),
            title: "分组设置",
            identifier: groupWindowIdentifier
        )
        groupHost = AuxiliaryWindowHost(window: window, onClose: { groupHost = nil })
        window.makeKeyAndOrderFront(nil)
    }

    /// 关掉两个设置窗口（测试 / 关停用）。
    static func close() {
        collectionHost?.window.close()
        groupHost?.window.close()
    }

    private static func makeWindow(
        model: AppModel,
        target: ScopeSettingsTarget,
        title: String,
        identifier: String
    ) -> NSWindow {
        let hosting = NSHostingController(
            rootView: ScopeSettingsView(target: target, onClose: { closeWindow(identifier) })
                .environmentObject(model)
        )
        let window = NSWindow(contentViewController: hosting)
        window.title = title
        window.identifier = NSUserInterfaceItemIdentifier(identifier)
        window.styleMask = [.titled, .closable, .resizable]
        window.setContentSize(NSSize(width: 760, height: 520))
        window.minSize = NSSize(width: 620, height: 400)
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }

    private static func closeWindow(_ identifier: String) {
        if identifier == collectionWindowIdentifier {
            collectionHost?.window.close()
        } else if identifier == groupWindowIdentifier {
            groupHost?.window.close()
        }
    }
}

/// 集合 / 分组设置内容：变量 / 默认请求头 / 默认认证 三段 + 保存 / 取消。
struct ScopeSettingsView: View {
    @EnvironmentObject private var model: AppModel
    let target: ScopeSettingsTarget
    var onClose: () -> Void = {}

    enum SettingsSection: String, CaseIterable, Identifiable {
        case variables = "变量"
        case headers = "默认请求头"
        case auth = "默认认证"

        var id: String { rawValue }
    }

    @State private var section: SettingsSection = .variables
    @State private var loaded = false
    @State private var scopeName: String = ""
    @State private var variables: [KeyValueItem] = []
    @State private var headers: [KeyValueItem] = []
    @State private var auth: APIAuthRef = .none
    @State private var originalVariables: [KeyValueItem] = []
    @State private var originalHeaders: [KeyValueItem] = []
    @State private var originalAuth: APIAuthRef = .none
    @State private var loadError: String?
    @State private var saveError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Hairline()
            if let loadError {
                ContentUnavailableView {
                    Label("找不到", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(loadError)
                }
            } else {
                sectionPicker
                Hairline()
                sectionContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Hairline()
            footer
        }
        .frame(minWidth: 620, minHeight: 400)
        .onAppear { load() }
    }

    // MARK: - 头部

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(scopeName.isEmpty ? (isCollectionTarget ? "集合设置" : "分组设置") : scopeName)
                .font(.title3.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(isCollectionTarget
                 ? "集合级默认值：集合内所有请求默认继承这些变量、请求头和认证；请求自己的设置优先。"
                 : "分组级默认值：分组内请求默认继承；内层分组的同名设置覆盖外层，集合级低于分组级。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var isCollectionTarget: Bool {
        if case .collection = target { return true }
        return false
    }

    private var sectionPicker: some View {
        Picker("设置分区", selection: $section) {
            ForEach(SettingsSection.allCases) { item in
                Text(title(for: item)).tag(item)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 420)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func title(for item: SettingsSection) -> String {
        switch item {
        case .variables:
            let count = variables.filter(\.isUsable).count
            return count > 0 ? "变量 \(count)" : "变量"
        case .headers:
            let count = headers.filter(\.isUsable).count
            return count > 0 ? "默认请求头 \(count)" : "默认请求头"
        case .auth:
            return auth.isNone ? "默认认证" : "默认认证 · 已设置"
        }
    }

    // MARK: - 分段内容

    @ViewBuilder
    private var sectionContent: some View {
        switch section {
        case .variables:
            VStack(alignment: .leading, spacing: 0) {
                KeyValueEditor(
                    items: $variables,
                    keyTitle: "变量",
                    keyPlaceholder: "变量名",
                    valuePlaceholder: "值",
                    supportsSecret: true
                )
                Text("优先级低于请求级变量 / 上下文，高于环境变量；分组由内向外覆盖，集合级高于分组级。勾选「私密」的值只存本机 .trequest/secrets.json（不进 Git），保存后项目文件里该条目 value 为空。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }
        case .headers:
            VStack(alignment: .leading, spacing: 0) {
                KeyValueEditor(
                    items: $headers,
                    keyTitle: "请求头",
                    keyPlaceholder: "Header 名",
                    valuePlaceholder: "值"
                )
                Text("请求默认继承这些请求头；同名时请求自己的请求头覆盖这里，内层分组覆盖外层，集合级最低。取消勾选的行不参与继承（不能用来取消同名继承头）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }
        case .auth:
            authSection
        }
    }

    private var authSection: some View {
        Form {
            Section("默认认证") {
                Picker("使用凭证", selection: authBinding) {
                    Text("不使用认证").tag("")
                    ForEach(model.authCredentialOptions(including: auth.credentialID)) { option in
                        Text(option.title).tag(option.id)
                    }
                }
                if let id = auth.credentialID, !id.isEmpty {
                    if let summary = model.credentialSummary(id: id) {
                        LabeledContent("名称", value: summary.name.isEmpty ? "—" : summary.name)
                        LabeledContent("类型", value: summary.kind.displayName)
                    } else {
                        Label(
                            "凭证已删除，或本机凭证仓库里没有这个凭证（ID：\(id)）。请重新选择，或到「凭证管理…」里新建一条。",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }
                }
            }
            Section {
                Text("请求自己的认证为「不使用认证」时继承这里的认证（分组内层优先，其次集合）；请求自己选了凭证就以请求为准。继承来的认证照常由本机凭证仓库注入，显式同名请求头优先。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var authBinding: Binding<String> {
        Binding(
            get: { auth.credentialID ?? "" },
            set: { id in auth = id.isEmpty ? .none : .credentialRef(id) }
        )
    }

    // MARK: - 底部

    private var footer: some View {
        HStack(spacing: 10) {
            if let saveError {
                Text(saveError)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            } else {
                Text("保存后可 ⌘Z 撤销；私密值只存本机 .trequest/secrets.json。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("取消") { onClose() }
                .keyboardShortcut(.cancelAction)
            Button("保存") { save() }
                .keyboardShortcut(.defaultAction)
                .disabled(loadError != nil)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - 载入 / 保存

    private func load() {
        guard !loaded else { return }
        loaded = true
        switch target {
        case .collection(let id):
            guard let collection = model.collections.first(where: { $0.id == id }) else {
                loadError = "集合不存在（可能已被删除）。"
                return
            }
            scopeName = collection.name
            variables = collection.variables ?? []
            headers = collection.headers ?? []
            auth = collection.auth ?? .none
        case .group(let collectionID, let groupID):
            guard let collection = model.collections.first(where: { $0.id == collectionID }),
                  let group = collection.group(withID: groupID) else {
                loadError = "分组不存在（可能已被删除）。"
                return
            }
            scopeName = group.name
            variables = group.variables ?? []
            headers = group.headers ?? []
            auth = group.auth ?? .none
        }
        originalVariables = variables
        originalHeaders = headers
        originalAuth = auth
    }

    private func save() {
        let changed = variables != originalVariables || headers != originalHeaders || auth != originalAuth
        guard changed else {
            onClose()
            return
        }
        let ok: Bool
        switch target {
        case .collection(let id):
            ok = model.saveCollectionSettings(
                collectionID: id,
                variables: variables,
                headers: headers,
                auth: auth
            )
        case .group(let collectionID, let groupID):
            ok = model.saveGroupSettings(
                collectionID: collectionID,
                groupID: groupID,
                variables: variables,
                headers: headers,
                auth: auth
            )
        }
        if ok {
            onClose()
        } else {
            saveError = model.message ?? "保存失败"
        }
    }
}
