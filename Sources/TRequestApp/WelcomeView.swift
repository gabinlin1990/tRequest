import SwiftUI
import AppKit

/// 欢迎页（没有打开项目时的主区域）：应用图标 + 一句定位 + 新建 / 打开项目 + 最近项目 + 页脚。
struct WelcomeView: View {
    @EnvironmentObject private var model: AppModel

    private var recentsState: WelcomeRecentsState {
        WelcomeSupport.recentsState(model.recentProjects)
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            hero
            let state = recentsState
            if !state.isEmpty {
                recentsSection(state)
                    .frame(maxWidth: 460)
                    .padding(.top, 24)
            }
            Spacer(minLength: 16)
            footer
        }
        .padding(.horizontal, 32)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 图标 + 标题 + 主按钮

    private var hero: some View {
        VStack(spacing: 10) {
            if let icon = NSApp?.applicationIconImage {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 64, height: 64)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: "paperplane.circle.fill")
                    .font(.system(size: 52))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
            }
            Text(verbatim: "tRequest")
                .font(.system(size: 28, weight: .semibold, design: .rounded))
            Text(L10n.t("本地优先的 macOS 原生 API 客户端", "A local-first, native macOS API client"))
                .font(.title3)
                .foregroundStyle(.secondary)
            Text(L10n.t(
                "请求、凭证与脚本都只在这台 Mac 上执行；项目就是一个 Git 仓库。",
                "Requests, credentials and scripts stay on this Mac. A project is just a Git repository."
            ))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
            HStack(spacing: 12) {
                Button {
                    model.createProject()
                } label: {
                    Label(L10n.t("新建项目…", "New Project…"), systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                Button {
                    model.openProject()
                } label: {
                    Label(L10n.t("打开项目…", "Open Project…"), systemImage: "folder")
                }
                .buttonStyle(.bordered)
            }
            .controlSize(.large)
            .padding(.top, 6)
            if !model.warnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(model.warnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.top, 4)
            }
        }
    }

    // MARK: - 最近项目

    private func recentsSection(_ state: WelcomeRecentsState) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.t("最近项目", "Recent Projects"))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(spacing: 2) {
                ForEach(state.available) { project in
                    RecentProjectRow(
                        project: project,
                        isAvailable: true,
                        onOpen: { model.openRecentProject(project) },
                        onRemove: { model.removeRecentProject(path: project.path) }
                    )
                }
                ForEach(state.missing) { project in
                    RecentProjectRow(
                        project: project,
                        isAvailable: false,
                        onOpen: {},
                        onRemove: { model.removeRecentProject(path: project.path) }
                    )
                }
            }
            .padding(6)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
            )
        }
    }

    // MARK: - 页脚

    private var footer: some View {
        HStack(spacing: 12) {
            Text(L10n.t("全部本机执行 · 无遥测 · 不上传", "Runs entirely on your Mac · No telemetry · Nothing uploaded"))
                .foregroundStyle(.secondary)
            Text(verbatim: "·")
                .foregroundStyle(.tertiary)
            Button(L10n.t("快捷键", "Shortcuts")) {
                HelpWindow.show()
            }
            Button(L10n.t("入门引导", "Getting Started")) {
                model.showOnboarding()
            }
            Button(L10n.t("打开文档", "Documentation")) {
                if let url = WelcomeSupport.documentationURL {
                    NSWorkspace.shared.open(url)
                }
            }
        }
        .font(.caption)
        .buttonStyle(.link)
    }
}

/// 最近项目一行：可用 → 点击打开；失效 → 灰显 + 「找不到」。右侧 × 移除（失效行常显，可用行悬停显示）。
private struct RecentProjectRow: View {
    let project: RecentProject
    let isAvailable: Bool
    let onOpen: () -> Void
    let onRemove: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onOpen) {
                HStack(spacing: 10) {
                    Image(systemName: isAvailable ? "folder" : "folder.badge.questionmark")
                        .font(.system(size: 14))
                        .foregroundStyle(isAvailable ? Color.accentColor : Color.secondary)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(project.name)
                            .font(.callout)
                            .foregroundStyle(isAvailable ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                            .lineLimit(1)
                        Text(project.path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    if !isAvailable {
                        Text(L10n.t("找不到", "Missing"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isHovered && isAvailable
                            ? Color(nsColor: .selectedContentBackgroundColor).opacity(0.14)
                            : Color.clear)
                )
            }
            .buttonStyle(.plain)
            .disabled(!isAvailable)
            .help(isAvailable
                ? L10n.t("打开项目", "Open project")
                : L10n.t("路径已失效，可移除", "Path no longer exists — you can remove it"))

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.t("从最近项目移除", "Remove from Recent Projects"))
            .accessibilityLabel(L10n.t("从最近项目移除 \(project.name)", "Remove \(project.name) from Recent Projects"))
            .opacity(!isAvailable || isHovered ? 1 : 0)
            .padding(.trailing, 4)
        }
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
