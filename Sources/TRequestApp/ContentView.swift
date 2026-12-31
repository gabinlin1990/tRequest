import SwiftUI
import TRequestCore

/// 主窗口：左侧请求列表（SidebarView），右侧请求编辑 + 响应（VSplitView）。
struct ContentView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(
                    min: MainWindowLayout.sidebarMinWidth,
                    ideal: MainWindowLayout.sidebarIdealWidth,
                    max: MainWindowLayout.sidebarMaxWidth
                )
        } detail: {
            detail
        }
        .navigationTitle(ProjectPathPresentation.windowTitle(
            projectName: model.projectName,
            hasProject: model.projectURL != nil
        ))
        // 项目路径不再放进工具栏副标题（会把主工具栏 / 发送按钮挤没）：
        // 标题栏只留项目名 + 代理图标（⌘ 点可看路径层级），完整路径在侧栏顶部项目区。
        .background(ProjectWindowAccessor(
            representedURL: ProjectPathPresentation.representedURL(for: model.projectURL),
            onWindowWidthChange: { width in
                // 窗口缩放回调在布局过程中同步到达：异步写回，避免「视图更新中改状态」。
                DispatchQueue.main.async {
                    if abs(model.windowWidth - width) > 0.5 { model.windowWidth = width }
                }
            }
        ))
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
        .sheet(isPresented: Binding(
            get: { model.onboardingPresented },
            set: { presented in
                if presented {
                    model.showOnboarding()
                } else {
                    model.dismissOnboarding(markSeen: true)
                }
            }
        )) {
            OnboardingSheet()
                .environmentObject(model)
        }
        .onAppear {
            // 首启（还没看过入门引导）自动弹一次；`--self-test` / CLI 在入口就退出、不建窗口，走不到这里。
            model.presentOnboardingIfNeeded()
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
        } else {
            // 项目打开时的加载告警（重复条目归一 / 跳过坏集合文件 / 二进制引用缺失等）——在项目和详情之间显示一条常驻告警条。
            VStack(spacing: 0) {
                ProjectWarningsBanner()
                if !model.draftIsPersisted {
                    ContentUnavailableView {
                        Label(L10n.t("没有选中请求", "No Request Selected"), systemImage: "paperplane")
                    } description: {
                        Text(L10n.t("从左侧选择一个请求，或按 ⌘N 新建请求。", "Pick a request from the sidebar, or press ⌘N to create one."))
                    } actions: {
                        Button(L10n.t("新建请求", "New Request")) { model.newRequest() }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
    }
}

/// 项目级告警条：把 `AppModel.warnings`（加载 / 归一修复 / 文件容错）直接显示在主区域顶部，不再只出现在欢迎页。
struct ProjectWarningsBanner: View {
    @EnvironmentObject private var model: AppModel

    @ViewBuilder
    var body: some View {
        if !model.warnings.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(model.warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.10))
            .overlay(alignment: .bottom) { Divider() }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("project-warnings-banner")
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
    /// URL 输入框宽度：跟着窗口宽度自适应（宽窗 300pt；窄窗缩到最小 96pt，保证方法 / URL / 发送 / 环境都留在工具栏里）。
    private var urlWidth: CGFloat {
        RequestToolbarLayout.adaptiveURLWidth(windowWidth: model.windowWidth)
    }

    var body: some View {
        HStack(spacing: RequestToolbarLayout.spacing) {
            Picker(L10n.t("方法", "Method"), selection: $model.draftMethod) {
                ForEach(HTTPMethod.allCases, id: \.self) { method in
                    Text(method.displayName)
                        .tag(method)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: RequestToolbarLayout.methodWidth)
            .help(isWebSocketMode
                ? L10n.t("WebSocket 握手固定用 GET（方法选择不影响发送）", "WebSocket handshakes always use GET (the method picker does not affect sending)")
                : L10n.t("HTTP 方法", "HTTP method"))

            // URL 输入框是主工具栏里唯一可压缩的一段：窗口变窄先压它（最低 urlMinWidth），
            // 方法下拉和发送 / 取消按钮固定不缩 —— 发送按钮永远不会被挤没。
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
                .frame(
                    minWidth: RequestToolbarLayout.urlMinWidth,
                    idealWidth: urlWidth,
                    maxWidth: RequestToolbarLayout.urlMaxWidth
                )
                .layoutPriority(0)
                .help(isWebSocketMode
                    ? L10n.t("WebSocket 地址：ws:// 或 wss://（http/https 会按 ws/wss 处理）；可以用 {{变量}} 引用环境变量", "WebSocket URL: ws:// or wss:// (http/https are treated as ws/wss) — reference environment variables with {{var}}")
                    : L10n.t("请求 URL，可以用 {{变量}} 引用环境变量", "Request URL — reference environment variables with {{var}}"))

            Group {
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
            .fixedSize()
            .layoutPriority(1)
        }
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
        .frame(width: RequestToolbarLayout.environmentPickerWidth)
        .help(L10n.t("当前环境", "Current Environment"))
        .disabled(model.projectURL == nil)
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
            .help(L10n.t("关闭这条提示", "Dismiss this message"))
            .accessibilityLabel(L10n.t("关闭提示", "Dismiss message"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color(nsColor: .separatorColor)))
        .frame(maxWidth: 620)
    }
}
