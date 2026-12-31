import SwiftUI

/// 侧栏顶部项目区：项目名 + 路径（缩略显示、中间截断、悬停看完整路径）+「新建请求」按钮 + 项目 ⋯ 菜单。
///
/// 项目路径从窗口工具栏（原来的 `navigationSubtitle`）挪到这里：不再占工具栏宽度挤发送按钮；
/// 悬停路径看完整路径，右键 / ⋯ 菜单里可以「在 Finder 中显示项目」或「复制路径」。
struct SidebarProjectHeader: View {
    @EnvironmentObject private var model: AppModel

    private var fullPath: String {
        ProjectPathPresentation.fullPath(for: model.projectURL)
    }

    private var displayPath: String {
        ProjectPathPresentation.abbreviated(fullPath)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(model.projectName)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
            }

            Text(displayPath)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(fullPath)
                .textSelection(.enabled)

            HStack(spacing: 4) {
                // 显式的「新建请求」按钮（不再只靠 ⌘N）；分组 / 集合入口在右侧 ⋯ 菜单里。
                Button {
                    model.performSidebarAction(.newRequest, target: .project)
                } label: {
                    Label(SidebarActions.title(for: .newRequest, kind: .project), systemImage: "plus")
                        .font(.system(size: 11, weight: .medium))
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help(L10n.t("新建请求 (⌘N)", "New Request (⌘N)"))
                .accessibilityLabel(L10n.t("新建请求", "New Request"))

                Spacer(minLength: 4)

                Menu {
                    projectMenu
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 12))
                        .frame(width: 20, height: 18)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .foregroundStyle(.secondary)
                .help(L10n.t(
                    "项目操作：新建分组 / 新建集合 / 在 Finder 中显示项目 / 复制路径",
                    "Project actions: new group, new collection, reveal project in Finder, copy path"
                ))
                .accessibilityLabel(L10n.t("项目操作", "Project Actions"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu { projectMenu }
    }

    @ViewBuilder
    private var projectMenu: some View {
        ForEach(SidebarActions.moreMenuActions(for: .project), id: \.self) { action in
            if SidebarActions.showsDivider(before: action, in: .project) {
                Divider()
            }
            Button(SidebarActions.menuTitle(for: action, kind: .project)) {
                model.performSidebarAction(action, target: .project)
            }
        }
    }
}
