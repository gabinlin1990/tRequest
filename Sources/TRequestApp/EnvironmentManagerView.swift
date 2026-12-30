import SwiftUI
import AppKit
import TRequestCore

/// 环境编辑窗口（菜单「环境 → 管理环境…」打开）。
///
/// 左边环境列表（新建 / 重命名 / 删除），右边变量表（key / value / 启用勾选 / 删除行 / + 添加）。
/// 所有改动都经 `AppModel` 落到 `environments/<id>.json`：新建 / 改名 / 删除立即写盘；
/// 变量表编辑 0.5 秒防抖自动保存（关窗、换项目时立刻落盘）。删除前有确认弹窗。
@MainActor
enum EnvironmentManagerWindow {
    /// 窗口标识：`AppModel` 用它判断前台是不是环境编辑窗（⌘Z 不要误撤主窗口的集合操作）。
    static let windowIdentifier = "tRequest.environmentManager"
    private static var host: AuxiliaryWindowHost?

    static func show(model: AppModel) {
        if let window = host?.window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let hosting = NSHostingController(rootView: EnvironmentManagerView().environmentObject(model))
        let candidate = NSWindow(contentViewController: hosting)
        candidate.title = L10n.t("环境", "Environment")
        candidate.identifier = NSUserInterfaceItemIdentifier(windowIdentifier)
        candidate.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        candidate.setContentSize(NSSize(width: 720, height: 430))
        candidate.minSize = NSSize(width: 600, height: 320)
        candidate.isReleasedWhenClosed = false
        candidate.center()
        host = AuxiliaryWindowHost(window: candidate, onClose: { host = nil })
        candidate.makeKeyAndOrderFront(nil)
    }

    /// 关掉环境窗口（关窗即释放）。
    static func close() {
        host?.window.close()
    }
}

struct EnvironmentManagerView: View {
    @EnvironmentObject private var model: AppModel
    /// 编辑窗口里选中的环境（不一定等于主窗口的「当前环境」）。
    @State private var selectedID: UUID?
    @State private var renamingID: UUID?
    @State private var renameText: String = ""
    @State private var pendingDelete: APIEnvironment?

    var body: some View {
        Group {
            if model.projectURL == nil {
                ContentUnavailableView {
                    Label(L10n.t("没有打开项目", "No Project Open"), systemImage: "folder")
                } description: {
                    Text(L10n.t("先在主窗口新建或打开一个项目，再管理环境。", "Create or open a project in the main window first, then manage environments."))
                }
            } else {
                HSplitView {
                    sidebar
                        .frame(minWidth: 180, idealWidth: 210, maxWidth: 280, maxHeight: .infinity)
                    detail
                        .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(minWidth: 600, minHeight: 320)
        .onAppear { syncSelection() }
        .onChange(of: model.environments) { _, _ in syncSelection() }
        .onChange(of: model.projectURL) { _, _ in syncSelection() }
        .onDisappear { model.flushEnvironmentSaves() }
        .alert(L10n.t("重命名环境", "Rename Environment"), isPresented: renameAlertShown) {
            TextField(L10n.t("环境名称", "Environment Name"), text: $renameText)
            Button(L10n.t("取消", "Cancel"), role: .cancel) { renamingID = nil }
            Button(L10n.t("重命名", "Rename")) {
                if let id = renamingID {
                    model.renameEnvironment(id: id, to: renameText)
                }
                renamingID = nil
            }
        } message: {
            Text(L10n.t("名字重复时会自动加编号（例如「Dev 2」）；空的名称会被忽略。", "Duplicate names get a number appended automatically (for example “Dev 2”); an empty name is ignored."))
        }
        .alert(L10n.t("删除环境？", "Delete Environment?"), isPresented: deleteAlertShown, presenting: pendingDelete) { environment in
            Button(L10n.t("取消", "Cancel"), role: .cancel) { pendingDelete = nil }
            Button(L10n.t("删除", "Delete"), role: .destructive) {
                model.deleteEnvironment(id: environment.id)
                pendingDelete = nil
            }
        } message: { environment in
            Text(L10n.t("将删除环境「\(environment.name)」以及它的变量文件 environments/\(environment.id.uuidString).json，不能撤销。", "Deletes the environment “\(environment.name)” and its variables file environments/\(environment.id.uuidString).json. This can't be undone."))
        }
    }

    // MARK: - 左侧：环境列表 + 增删改按钮

    private var sidebar: some View {
        VStack(spacing: 0) {
            if model.environments.isEmpty {
                Text(L10n.t("还没有环境", "No Environments Yet"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selectedID) {
                    ForEach(model.environments) { environment in
                        HStack(spacing: 6) {
                            Text(environment.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                            if environment.id == model.selectedEnvironmentID {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.tint)
                                    .help(L10n.t("当前环境", "Current environment"))
                            }
                        }
                        .tag(environment.id)
                        .contextMenu {
                            Button(L10n.t("重命名…", "Rename…")) { beginRename(environment) }
                            Button(L10n.t("设为当前环境", "Set as Current Environment")) { model.selectEnvironment(environment.id) }
                            Divider()
                            Button(L10n.t("删除…", "Delete…"), role: .destructive) { pendingDelete = environment }
                        }
                    }
                }
                .listStyle(.sidebar)
            }
            Hairline()
            HStack(spacing: 4) {
                Button {
                    addEnvironment()
                } label: {
                    Image(systemName: "plus")
                }
                .help(L10n.t("新建环境", "New Environment"))
                Button {
                    beginRenameSelected()
                } label: {
                    Image(systemName: "pencil")
                }
                .help(L10n.t("重命名环境", "Rename Environment"))
                .disabled(selectedEnvironment == nil)
                Button {
                    pendingDelete = selectedEnvironment
                } label: {
                    Image(systemName: "trash")
                }
                .help(L10n.t("删除环境", "Delete Environment"))
                .disabled(selectedEnvironment == nil)
                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
    }

    // MARK: - 右侧：变量表

    @ViewBuilder
    private var detail: some View {
        if let environment = selectedEnvironment, let id = selectedID {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(environment.name)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if environment.id == model.selectedEnvironmentID {
                        Label(L10n.t("当前环境", "Current Environment"), systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Button(L10n.t("设为当前环境", "Set as Current Environment")) {
                            model.selectEnvironment(environment.id)
                        }
                        .controlSize(.small)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 10)

                KeyValueEditor(
                    items: variablesBinding(id: id),
                    keyTitle: L10n.t("变量", "Variables"),
                    keyPlaceholder: L10n.t("变量名", "Variable name"),
                    valuePlaceholder: L10n.t("值", "Value"),
                    supportsSecret: true
                )

                Text(L10n.t("请求（URL / 参数 / 请求头 / 请求体）里写 {{变量名}} 引用这里启用的变量。值为空也算已定义（替换成空串）；取消勾选就等于没定义。勾选「私密」的变量值只存本机 .trequest/secrets.json（不进 Git），界面用密码框遮罩；保存后 environments 文件里该条目 value 为空。{{cred:id}} 由凭证仓库解析（环境 → 凭证管理…）。", "Reference the enabled variables here as {{name}} in requests (URL / params / headers / body). An empty value still counts as defined (it replaces to an empty string); unchecking a row counts as undefined. Values marked Secret are stored only in the local .trequest/secrets.json (not in Git) and are masked in the UI; after saving, that entry's value is empty in the environments file. {{cred:id}} is resolved by the credential vault (Environment ▸ Credentials…)."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }
        } else {
            ContentUnavailableView {
                Label(L10n.t("没有选中环境", "No Environment Selected"), systemImage: "slider.horizontal.3")
            } description: {
                Text(L10n.t("点左下角 + 新建一个环境，或者从左边选一个。", "Click + at the bottom left to create an environment, or pick one on the left."))
            }
        }
    }

    // MARK: - 辅助

    private var selectedEnvironment: APIEnvironment? {
        guard let selectedID else { return nil }
        return model.environment(withID: selectedID)
    }

    private func variablesBinding(id: UUID) -> Binding<[KeyValueItem]> {
        Binding(
            get: { model.environment(withID: id)?.variables ?? [] },
            set: { model.setEnvironmentVariables(id: id, $0) }
        )
    }

    /// 让列表选中项保持有效：原选中项还在就不动；否则优先选当前环境，再不行选第一条。
    private func syncSelection() {
        if let selectedID, model.environments.contains(where: { $0.id == selectedID }) { return }
        if let current = model.selectedEnvironmentID, model.environments.contains(where: { $0.id == current }) {
            selectedID = current
        } else {
            selectedID = model.environments.first?.id
        }
    }

    private func addEnvironment() {
        if let id = model.addEnvironment() {
            selectedID = id
        }
    }

    private func beginRename(_ environment: APIEnvironment) {
        renameText = environment.name
        renamingID = environment.id
    }

    private func beginRenameSelected() {
        guard let selectedEnvironment else { return }
        beginRename(selectedEnvironment)
    }

    private var renameAlertShown: Binding<Bool> {
        Binding(
            get: { renamingID != nil },
            set: { if !$0 { renamingID = nil } }
        )
    }

    private var deleteAlertShown: Binding<Bool> {
        Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )
    }
}
