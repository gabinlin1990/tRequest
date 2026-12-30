import SwiftUI
import TRequestCore

/// 主窗口：左侧请求列表（SidebarView），右侧请求编辑 + 响应（VSplitView）。
struct ContentView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 360)
        } detail: {
            detail
        }
        .navigationTitle(model.projectURL == nil ? "tRequest" : model.projectName)
        .navigationSubtitle(model.projectURL?.path ?? "")
        .toolbar { toolbar }
        .overlay(alignment: .bottom) {
            if let message = model.message {
                MessageBar(text: message) {
                    model.message = nil
                }
                .padding(.bottom, 12)
            }
        }
        .sheet(item: $model.importPlan) { plan in
            ImportPreviewSheet(plan: plan)
                .environmentObject(model)
        }
        .sheet(item: $model.exportSheet) { state in
            OpenAPIExportSheet(state: state)
                .environmentObject(model)
        }
    }

    // MARK: - 工具栏（unified toolbar）

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .principal) {
            if model.projectURL != nil {
                RequestToolbar()
            }
        }
        ToolbarItem(placement: .primaryAction) {
            EnvironmentToolbarPicker()
        }
    }

    // MARK: - 详情

    @ViewBuilder
    private var detail: some View {
        if model.projectURL == nil {
            WelcomeView()
        } else if !model.draftIsPersisted {
            ContentUnavailableView {
                Label(L10n.t("没有选中请求", "No Request Selected"), systemImage: "paperplane")
            } description: {
                Text(L10n.t("从左侧选择一个请求，或按 ⌘N 新建请求。", "Pick a request from the sidebar, or press ⌘N to create one."))
            } actions: {
                Button(L10n.t("新建请求", "New Request")) { model.newRequest() }
            }
        } else {
            VSplitView {
                RequestEditorView()
                    .frame(minHeight: 220, idealHeight: 340)
                ResponsePanelView()
                    .frame(minHeight: 200, idealHeight: 300)
            }
        }
    }
}

/// 工具栏中间：方法 + URL 一行 + 发送/取消。
struct RequestToolbar: View {
    @EnvironmentObject private var model: AppModel

    /// 当前草稿是不是 SSE / WebSocket 模式：发送 / 取消按钮的文案与图标跟着变（连接 / 停止）。
    private var isSSEMode: Bool { model.draftRequestMode == .sse }
    private var isWebSocketMode: Bool { model.draftRequestMode == .websocket }
    private var isStreamMode: Bool { isSSEMode || isWebSocketMode }
    private var urlPlaceholder: String {
        isWebSocketMode ? "ws://localhost:8080/ws" : "https://api.example.com/v1/users"
    }

    var body: some View {
        HStack(spacing: 8) {
            Picker(L10n.t("方法", "Method"), selection: $model.draftMethod) {
                ForEach(HTTPMethod.allCases, id: \.self) { method in
                    Text(method.displayName)
                        .tag(method)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 96)
            .help(isWebSocketMode
                ? L10n.t("WebSocket 握手固定用 GET（方法选择不影响发送）", "WebSocket handshakes always use GET (the method picker does not affect sending)")
                : L10n.t("HTTP 方法", "HTTP method"))

            TextField(L10n.t("请求 URL", "Request URL"), text: $model.draftURL, prompt: Text(verbatim: urlPlaceholder))
                .textFieldStyle(.plain)
                .font(.system(.body, design: .monospaced))
                .disableAutocorrection(true)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                )
                .frame(minWidth: 220, maxWidth: 560)
                .help(isWebSocketMode
                    ? L10n.t("WebSocket 地址：ws:// 或 wss://（http/https 会按 ws/wss 处理）；可以用 {{变量}} 引用环境变量", "WebSocket URL: ws:// or wss:// (http/https are treated as ws/wss) — reference environment variables with {{var}}")
                    : L10n.t("请求 URL，可以用 {{变量}} 引用环境变量", "Request URL — reference environment variables with {{var}}"))

            if model.isSending {
                ProgressView()
                    .controlSize(.small)
                Button {
                    model.cancel()
                } label: {
                    Label(isStreamMode ? L10n.t("停止", "Stop") : L10n.t("取消", "Cancel"), systemImage: "stop.fill")
                        .labelStyle(.titleAndIcon)
                }
                .help(isWebSocketMode
                    ? L10n.t("断开 WebSocket 连接 (⌘.)", "Disconnect WebSocket (⌘.)")
                    : isSSEMode
                        ? L10n.t("停止 SSE 流 (⌘.)", "Stop SSE Stream (⌘.)")
                        : L10n.t("取消请求 (⌘.)", "Cancel Request (⌘.)"))
            } else {
                Button {
                    model.send()
                } label: {
                    Label(isStreamMode ? L10n.t("连接", "Connect") : L10n.t("发送", "Send"), systemImage: isWebSocketMode ? "bolt.horizontal.circle" : isSSEMode ? "dot.radiowaves.left.and.right" : "paperplane.fill")
                        .labelStyle(.titleAndIcon)
                }
                .help(isWebSocketMode
                    ? L10n.t("建立 WebSocket 连接 (⌘↩)", "Connect over WebSocket (⌘↩)")
                    : isSSEMode
                        ? L10n.t("建立 SSE 连接 (⌘↩)", "Connect over SSE (⌘↩)")
                        : L10n.t("发送请求 (⌘↩)", "Send Request (⌘↩)"))
            }
        }
        .frame(minWidth: 460)
    }
}

/// 工具栏右侧：环境下拉。
struct EnvironmentToolbarPicker: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Picker(L10n.t("环境", "Environment"), selection: $model.selectedEnvironmentID) {
            Text(L10n.t("无环境", "No Environment")).tag(UUID?.none)
            ForEach(model.environments) { environment in
                Text(environment.name).tag(UUID?.some(environment.id))
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .frame(width: 150)
        .help(L10n.t("当前环境", "Current Environment"))
        .disabled(model.projectURL == nil)
    }
}

/// 空项目引导。
struct WelcomeView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "hand.wave")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text(L10n.t("欢迎使用 tRequest", "Welcome to tRequest"))
                .font(.title2.weight(.semibold))
            Text(L10n.t("本地优先的 macOS API 测试客户端。项目就是一个 Git 仓库。", "A local-first macOS API test client. A project is just a Git repository."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            HStack(spacing: 12) {
                Button(L10n.t("新建项目…", "New Project…")) { model.createProject() }
                    .keyboardShortcut(.defaultAction)
                Button(L10n.t("打开项目…", "Open Project…")) { model.openProject() }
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
struct MessageBar: View {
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
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color(nsColor: .separatorColor)))
        .frame(maxWidth: 620)
    }
}
