import SwiftUI

/// 主窗口：左侧请求列表，右侧请求编辑 + 响应。
struct ContentView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 360)
        } detail: {
            detail
        }
        .overlay(alignment: .bottom) {
            if let message = model.message {
                MessageBar(text: message) {
                    model.message = nil
                }
                .padding(.bottom, 12)
            }
        }
    }

    // MARK: - 侧栏

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: $model.selectedRequestID) {
                ForEach(model.sidebarSections) { section in
                    Section(section.title) {
                        if section.requests.isEmpty {
                            Text("（空集合）")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(section.requests) { request in
                            SidebarRow(request: request)
                                .tag(request.id)
                        }
                    }
                }
            }
            .listStyle(.sidebar)

            Divider()

            HStack(spacing: 8) {
                Button {
                    model.newRequest()
                } label: {
                    Label("新建请求", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .disabled(model.projectURL == nil)

                Spacer()

                Button {
                    model.openProject()
                } label: {
                    Label("打开项目", systemImage: "folder")
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.projectName)
                    .font(.headline)
                    .lineLimit(1)
                if let url = model.projectURL {
                    Text(url.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(url.path)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    // MARK: - 详情

    @ViewBuilder
    private var detail: some View {
        if model.projectURL == nil {
            WelcomeView()
        } else if !model.draftIsPersisted {
            ContentUnavailableView {
                Label("没有选中请求", systemImage: "paperplane")
            } description: {
                Text("从左侧选择一个请求，或点「新建请求」。")
            } actions: {
                Button("新建请求") { model.newRequest() }
            }
        } else {
            VSplitView {
                RequestEditorView()
                    .frame(minHeight: 260)
                ResponsePanelView()
                    .frame(minHeight: 180)
            }
        }
    }
}

/// 侧栏一行。
private struct SidebarRow: View {
    let request: SidebarRequest

    var body: some View {
        HStack(spacing: 8) {
            Text(request.method.displayName)
                .font(.caption.weight(.semibold).monospaced())
                .foregroundStyle(.secondary)
                .frame(width: 54, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(request.name)
                    .lineLimit(1)
                if !request.path.isEmpty {
                    Text(request.path.joined(separator: " / "))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }
}

/// 空项目引导。
private struct WelcomeView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "hand.wave")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("欢迎使用 tRequest")
                .font(.title2.weight(.semibold))
            Text("本地优先的 macOS API 测试客户端。项目就是一个 Git 仓库。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            HStack(spacing: 12) {
                Button("新建项目…") { model.createProject() }
                    .buttonStyle(.borderedProminent)
                Button("打开项目…") { model.openProject() }
            }
            if !model.warnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(model.warnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.top, 8)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 底部提示条。
private struct MessageBar: View {
    let text: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(text)
                .font(.callout)
                .lineLimit(2)
                .textSelection(.enabled)
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))
        .frame(maxWidth: 620)
        .shadow(radius: 6, y: 2)
    }
}
