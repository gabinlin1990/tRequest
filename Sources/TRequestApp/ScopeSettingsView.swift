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
            title: L10n.t("集合设置", "Collection Settings"),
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
            title: L10n.t("分组设置", "Group Settings"),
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
    /// 完整路径（「集合 / 分组 / 子分组」）：分组设置时显示在标题上方，说明这个分组在树里的位置。
    @State private var scopePath: String = ""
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
                    Label(L10n.t("找不到", "Not Found"), systemImage: "exclamationmark.triangle")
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
            if !scopePath.isEmpty, scopePath != scopeName {
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Text(scopePath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(scopePath)
                }
            }
            Text(scopeName.isEmpty
                 ? (isCollectionTarget ? L10n.t("集合设置", "Collection Settings") : L10n.t("分组设置", "Group Settings"))
                 : scopeName)
                .font(.title3.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(isCollectionTarget
                 ? L10n.t("集合级默认值：集合内所有请求默认继承这些变量、请求头和认证；请求自己的设置优先。", "Collection defaults: every request in the collection inherits these variables, headers, and authentication unless it sets its own.")
                 : L10n.t("分组级默认值：分组内请求默认继承；内层分组的同名设置覆盖外层，集合级低于分组级。", "Group defaults: requests in the group inherit these; an inner group overrides the same setting further out, and collection-level settings rank lowest."))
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
        Picker(L10n.t("设置分区", "Settings Section"), selection: $section) {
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
            return count > 0 ? L10n.t("变量 \(count)", "Variables \(count)") : L10n.t("变量", "Variables")
        case .headers:
            let count = headers.filter(\.isUsable).count
            return count > 0
                ? L10n.t("默认请求头 \(count)", "Default Headers \(count)")
                : L10n.t("默认请求头", "Default Headers")
        case .auth:
            return auth.isNone
                ? L10n.t("默认认证", "Default Authentication")
                : L10n.t("默认认证 · 已设置", "Default Authentication · Set")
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
                    keyTitle: L10n.t("变量", "Variables"),
                    keyPlaceholder: L10n.t("变量名", "Variable name"),
                    valuePlaceholder: L10n.t("值", "Value"),
                    supportsSecret: true
                )
                Text(L10n.t("优先级低于请求级变量 / 上下文，高于环境变量；分组由内向外覆盖，集合级高于分组级。勾选「私密」的值只存本机 .trequest/secrets.json（不进 Git），保存后项目文件里该条目 value 为空。", "Ranked below request-level and context variables and above environment variables; inner groups override outer ones, and the collection ranks lowest. Values marked Secret are stored only in the local .trequest/secrets.json (not in Git); after saving, that entry's value is empty in the project file."))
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
                    keyTitle: L10n.t("请求头", "Headers"),
                    keyPlaceholder: L10n.t("Header 名", "Header name"),
                    valuePlaceholder: L10n.t("值", "Value")
                )
                Text(L10n.t("请求默认继承这些请求头；同名时请求自己的请求头覆盖这里，内层分组覆盖外层，集合级最低。取消勾选的行不参与继承（不能用来取消同名继承头）。", "Requests inherit these headers by default; a header of the same name on the request wins, inner groups override outer ones, and the collection ranks lowest. Unchecked rows aren't inherited (they can't be used to cancel an inherited header of the same name)."))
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
            Section(L10n.t("默认认证", "Default Authentication")) {
                Picker(L10n.t("使用凭证", "Credential"), selection: authBinding) {
                    Text(L10n.t("不使用认证", "No Authentication")).tag("")
                    ForEach(model.authCredentialOptions(including: auth.credentialID)) { option in
                        Text(option.title).tag(option.id)
                    }
                }
                if let id = auth.credentialID, !id.isEmpty {
                    if let summary = model.credentialSummary(id: id) {
                        LabeledContent(L10n.t("名称", "Name"), value: summary.name.isEmpty ? "—" : summary.name)
                        LabeledContent(L10n.t("类型", "Type"), value: summary.kind.displayName)
                    } else {
                        Label(
                            L10n.t("凭证已删除，或本机凭证仓库里没有这个凭证（ID：\(id)）。请重新选择，或到「凭证管理…」里新建一条。", "This credential was deleted, or it isn't in the local credential vault (ID: \(id)). Pick another one, or create one under Credentials…"),
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }
                }
            }
            Section {
                Text(L10n.t("请求自己的认证为「不使用认证」时继承这里的认证（分组内层优先，其次集合）；请求自己选了凭证就以请求为准。继承来的认证照常由本机凭证仓库注入，显式同名请求头优先。", "A request set to No Authentication inherits the authentication here (the innermost group wins, then the collection); if the request picks its own credential, the request wins. Inherited credentials are still injected by the local credential vault, and an explicit header of the same name takes precedence."))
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
                Text(L10n.t("保存后可 ⌘Z 撤销；私密值只存本机 .trequest/secrets.json。", "Saving can be undone with ⌘Z; secret values are stored only in the local .trequest/secrets.json."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button(L10n.t("取消", "Cancel")) { onClose() }
                .keyboardShortcut(.cancelAction)
            Button(L10n.t("保存", "Save")) { save() }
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
                loadError = L10n.t("集合不存在（可能已被删除）。", "This collection doesn't exist (it may have been deleted).")
                return
            }
            scopeName = collection.name
            scopePath = collection.name
            variables = collection.variables ?? []
            headers = collection.headers ?? []
            auth = collection.auth ?? .none
        case .group(let collectionID, let groupID):
            guard let collection = model.collections.first(where: { $0.id == collectionID }),
                  let group = collection.group(withID: groupID) else {
                loadError = L10n.t("分组不存在（可能已被删除）。", "This group doesn't exist (it may have been deleted).")
                return
            }
            scopeName = group.name
            // 面包屑：集合 / 外层分组 / … / 本分组（找不到路径时退回分组名）
            scopePath = model.scopeBreadcrumb(collectionID: collectionID, groupID: groupID) ?? group.name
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
            saveError = model.message ?? L10n.t("保存失败", "Save failed")
        }
    }
}
