import SwiftUI
import AppKit
import TRequestCore

/// WebSocket 视图：连接后替代响应区的「响应体 / 响应头 / 耗时 / 测试」分段。
///
/// 顶部：状态（连接中 / 在线 / 已断开 / 失败 / 已停止）+ 握手状态码 + 收发 / 丢弃计数 + Ping 延迟 + 耗时 + 地址；
/// 按钮：「断开」（进行中）/「连接」（已结束时按当前草稿重连）、「Ping」、「清空」；
/// 中间：左侧消息时间线（方向箭头 ↑ 发送 / ↓ 接收、HH:mm:ss、文本预览或 `[binary 1.2 KB] …`），新消息到达自动滚到最新；
/// 右侧：选中消息的详情（文本原文 / 二进制预览 + 复制按钮）；
/// 底部：发送栏（等宽 TextField，Enter 发送；旁边「二进制」按钮选文件发送 ≤ 256 KB；非「在线」时禁用；
/// 发送失败的内联文案显示在顶部提示条里）。
struct WebSocketStreamView: View {
    @EnvironmentObject private var model: AppModel
    let state: WebSocketStreamState
    @State private var selectedID: Int?
    @State private var composerText: String = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            if let message = state.errorMessage {
                noticeBar(message, icon: "exclamationmark.triangle", tint: .primary)
            }
            if let sendError = state.sendError {
                noticeBar(sendError, icon: "exclamationmark.circle", tint: .primary)
            }
            if let pingError = state.pingError {
                noticeBar(L10n.t("Ping 失败：\(pingError)", "Ping failed: \(pingError)"), icon: "wifi.exclamationmark", tint: .primary)
            }
            Hairline()
            if state.messages.isEmpty {
                emptyState
            } else {
                HSplitView {
                    messageList
                        .frame(minWidth: 260, idealWidth: 440)
                    detailPane
                        .frame(minWidth: 220, idealWidth: 340)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Hairline()
            composer
            if !state.isActive {
                Hairline()
                footer
            }
        }
        .onChange(of: state.messages.count) { _, _ in
            // 清空 / 裁剪后选中的消息可能已经不在时间线里了。
            if let id = selectedID, !state.messages.contains(where: { $0.id == id }) {
                selectedID = nil
            }
        }
    }

    // MARK: - 顶部状态行

    private var header: some View {
        HStack(spacing: 12) {
            Text("WebSocket")
                .font(.system(size: 13, weight: .semibold))
            phaseBadge
            if let statusCode = state.handshakeStatusCode {
                Text("\(statusCode)")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(statusCode == 101 ? Color.green : Color.red)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill((statusCode == 101 ? Color.green : Color.red).opacity(0.15)))
                    .help(statusCode == 101
                          ? L10n.t("握手成功（101 Switching Protocols）", "Handshake succeeded (101 Switching Protocols)")
                          : L10n.t("握手响应状态码", "Handshake response status code"))
            }
            if let badge = WSDisplaySupport.evaluationBadge(
                passed: state.assertionPassedCount,
                failed: state.assertionFailedCount
            ) {
                Text(badge.text)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(badge.isFailure ? Color.red : Color.green)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill((badge.isFailure ? Color.red : Color.green).opacity(0.15)))
                    .help(badge.help)
            }
            metric(L10n.t("消息", "Messages"), WSDisplaySupport.countsText(
                sent: state.sentCount,
                received: state.receivedCount,
                dropped: state.droppedCount
            ))
            metric("Ping", WSDisplaySupport.pingText(
                lastPingMs: state.lastPingMs,
                isPinging: state.isPinging,
                failed: state.pingError != nil
            ))
            metric(L10n.t("耗时", "Time"), state.durationMs.map(WSDisplaySupport.durationText) ?? "—")
            Text(WSDisplaySupport.statusDetail(for: state))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(WSDisplaySupport.statusDetail(for: state))
            Spacer(minLength: 0)
            if state.isActive {
                Button {
                    model.disconnectWebSocket()
                } label: {
                    Label(L10n.t("断开", "Disconnect"), systemImage: "bolt.slash")
                }
                .controlSize(.small)
                .help(L10n.t("断开 WebSocket 连接（发 close 帧；⌘. 是直接停止）", "Disconnect the WebSocket (sends a close frame; ⌘. stops it immediately)"))
            } else {
                Button {
                    model.send()
                } label: {
                    Label(L10n.t("连接", "Connect"), systemImage: "bolt.horizontal.circle")
                }
                .controlSize(.small)
                .help(L10n.t("按当前草稿的地址重新连接（⌘↩）", "Connect again using the URL in the current draft (⌘↩)"))
            }
            Button {
                Task { await model.pingWebSocket() }
            } label: {
                Label("Ping", systemImage: "waveform.path.ecg")
            }
            .controlSize(.small)
            .disabled(state.phase != .open || state.isPinging)
            .help(L10n.t("发一个 ping 并测量往返延迟", "Send a ping and measure the round-trip latency"))
            Button {
                model.clearWebSocketMessages()
            } label: {
                Label(L10n.t("清空", "Clear"), systemImage: "trash")
            }
            .controlSize(.small)
            .disabled(state.messages.isEmpty && state.sentCount == 0 && state.receivedCount == 0)
            .help(L10n.t("清掉已显示的消息（不断开连接）", "Clear the messages shown so far (the connection stays open)"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    @ViewBuilder
    private var phaseBadge: some View {
        switch state.phase {
        case .connecting:
            HStack(spacing: 5) {
                ProgressView()
                    .controlSize(.small)
                Text(state.phase.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        case .open:
            Label(state.phase.title, systemImage: "bolt.horizontal.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.green)
                .help(L10n.t("握手成功，可以收发消息", "Handshake succeeded — you can send and receive messages"))
        case .closed:
            Label(state.phase.title, systemImage: "bolt.slash")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        case .failed:
            Label(state.phase.title, systemImage: "exclamationmark.triangle.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.red)
        case .stopped:
            Label(state.phase.title, systemImage: "stop.circle")
                .font(.caption.weight(.medium))
                .foregroundStyle(.orange)
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .lineLimit(1)
        }
    }

    private func noticeBar(_ message: String, icon: String, tint: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .foregroundStyle(tint)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    // MARK: - 空状态

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            switch state.phase {
            case .connecting:
                ProgressView()
                    .controlSize(.small)
                Text(L10n.t("正在连接 WebSocket…", "Connecting to WebSocket…"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .open:
                Text(L10n.t("已连接，还没有消息", "Connected, no messages yet"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .closed:
                Text(L10n.t("连接已关闭，没有消息", "The connection closed without any messages"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .failed:
                Text(L10n.t("连接失败，没有消息", "The connection failed without any messages"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .stopped:
                Text(L10n.t("已停止，没有消息", "Stopped without any messages"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 消息时间线

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(state.messages) { item in
                        messageRow(item)
                            .id(item.id)
                        Hairline()
                    }
                }
            }
            // 新消息到达（收到 / 发出）：自动滚到最新。
            .onChange(of: state.messages.last?.id) { _, newValue in
                guard let newValue else { return }
                proxy.scrollTo(newValue, anchor: .bottom)
            }
            .onAppear {
                guard let last = state.messages.last?.id else { return }
                proxy.scrollTo(last, anchor: .bottom)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func messageRow(_ item: WSMessageItem) -> some View {
        let isSelected = selectedID == item.id
        return Button {
            selectedID = item.id
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(item.direction.arrow)
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(item.direction == .sent ? Color.accentColor : Color.green)
                    .frame(width: 12, alignment: .center)
                    .help(item.direction == .sent
                          ? L10n.t("发送（↑）", "Sent (↑)")
                          : L10n.t("接收（↓）", "Received (↓)"))
                Text(WSDisplaySupport.timestampText(item.time))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
                if let marker = WSDisplaySupport.rowMarker(for: item.evaluation) {
                    Image(systemName: marker.symbol)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(marker == .failed ? Color.red : (marker == .scriptError ? Color.orange : Color.green))
                        .help(marker.help)
                }
                Text(WSDisplaySupport.linePreview(of: item))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                Text(WSDisplaySupport.formatByteCount(item.byteCount))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 详情

    @ViewBuilder
    private var detailPane: some View {
        if let id = selectedID, let item = state.messages.first(where: { $0.id == id }) {
            let detail = WSDisplaySupport.detail(of: item)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("\(item.direction.arrow) \(item.direction.displayName) · \(item.kind.displayName)")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(item.direction == .sent ? Color.accentColor : Color.green)
                    Text(WSDisplaySupport.timestampText(item.time))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Text(WSDisplaySupport.formatByteCount(item.byteCount))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Button {
                        copyItem(item)
                    } label: {
                        Label(item.kind == .text ? L10n.t("复制文本", "Copy Text") : L10n.t("复制预览", "Copy Preview"), systemImage: "doc.on.doc")
                    }
                    .controlSize(.small)
                    .disabled((item.text ?? "").isEmpty)
                    .help(item.kind == .text
                          ? L10n.t("复制这条消息的完整文本", "Copy the full text of this message")
                          : L10n.t("复制二进制消息的预览十六进制", "Copy the preview hex of this binary message"))
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)

                if detail.isTruncated {
                    Label(
                        L10n.t("文本较大（共 \(detail.totalCharacters) 字符），仅显示前 \(WSModelLimits.detailCharacterLimit) 字符；完整内容已按上限截断", "The text is large (\(detail.totalCharacters) characters); only the first \(WSModelLimits.detailCharacterLimit) characters are shown and the rest is truncated"),
                        systemImage: "info.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(detail.text.isEmpty ? L10n.t("（空）", "(empty)") : detail.text)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(detail.text.isEmpty ? .secondary : .primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                        if let evaluation = item.evaluation {
                            Divider()
                            evaluationSection(evaluation)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Color(nsColor: .textBackgroundColor))
        } else {
            Text(L10n.t("点左边的消息查看详情。", "Select a message on the left to see its details."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - 消息详情里的断言与脚本结果

    @ViewBuilder
    private func evaluationSection(_ evaluation: WSMessageEvaluation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(L10n.t("断言与脚本", "Assertions & Script"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if let summary = evaluation.assertionSummary {
                    Text(summary)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(evaluation.hasFailedAssertions ? Color.red : Color.green)
                }
                if evaluation.durationMs > 0 {
                    Text(WSDisplaySupport.durationText(evaluation.durationMs))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
            }
            switch evaluation.status {
            case .pending:
                Text(L10n.t("正在运行后置脚本与断言…", "Running post-request script and assertions…"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .skipped(let reason):
                Label(WSDisplaySupport.skippedReasonText(reason), systemImage: "minus.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .completed:
                if evaluation.assertions.isEmpty && evaluation.error == nil && evaluation.logs.isEmpty {
                    Text(L10n.t("没有断言或脚本日志", "No assertions or script logs"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(Array(evaluation.assertions.enumerated()), id: \.offset) { _, outcome in
                WSAssertionOutcomeRow(outcome: outcome)
            }
            if evaluation.omittedAssertionCount > 0 {
                Text(L10n.t(
                    "另有 \(evaluation.omittedAssertionCount) 条断言结果超出保留上限，未显示",
                    "\(evaluation.omittedAssertionCount) more assertion result(s) exceeded the retention limit and are not shown"
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if let error = evaluation.error {
                VStack(alignment: .leading, spacing: 3) {
                    Label(L10n.t("后置脚本错误", "Post-request script error"), systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
                    Text(error.message)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !evaluation.logs.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("脚本日志", "Script Logs"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(ScriptEditorSupport.formattedLogs(evaluation.logs))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Color(nsColor: .windowBackgroundColor))
                        )
                }
                if evaluation.omittedLogCount > 0 {
                    Text(L10n.t(
                        "另有 \(evaluation.omittedLogCount) 条日志超出保留上限，未显示",
                        "\(evaluation.omittedLogCount) more log line(s) exceeded the retention limit and are not shown"
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 发送栏

    private var composer: some View {
        HStack(spacing: 8) {
            TextField(L10n.t("发送文本消息…", "Send a text message…"), text: $composerText)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5, design: .monospaced))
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
                .disabled(state.phase != .open)
                .onSubmit { submitMessage() }
                .help(state.phase == .open
                      ? L10n.t("输入文本消息，Enter 发送（单条上限 \(WSDisplaySupport.formatByteCount(model.webSocketLimits.maxOutgoingTextBytes))）", "Type a text message and press Enter to send (up to \(WSDisplaySupport.formatByteCount(model.webSocketLimits.maxOutgoingTextBytes)) per message)")
                      : L10n.t("连接建立后才能发送消息", "You can send messages once the connection is open"))
            Button {
                submitMessage()
            } label: {
                Label(L10n.t("发送", "Send"), systemImage: "paperplane.fill")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(state.phase != .open || composerText.isEmpty)
            .help(state.phase == .open
                  ? L10n.t("发送文本消息（Enter）", "Send the text message (Enter)")
                  : L10n.t("连接建立后才能发送消息", "You can send messages once the connection is open"))
            Button {
                pickBinaryFile()
            } label: {
                Label(L10n.t("二进制", "Binary"), systemImage: "doc.badge.plus")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(state.phase != .open || state.isSendingBinary)
            .help(state.phase != .open
                  ? L10n.t("连接建立后才能发送消息", "You can send messages once the connection is open")
                  : L10n.t(
                        "发送二进制文件…（选一个文件，单条上限 \(WSDisplaySupport.formatByteCount(model.webSocketLimits.maxOutgoingBinaryBytes))）",
                        "Send a binary file… (pick a file, up to \(WSDisplaySupport.formatByteCount(model.webSocketLimits.maxOutgoingBinaryBytes)) per message)"
                    ))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    /// 「二进制」按钮：选一个文件 → `sendWebSocketBinaryFile(url:)`（超限 / 读不了走内联 `sendError`）。
    private func pickBinaryFile() {
        let panel = NSOpenPanel()
        panel.title = L10n.t("选择要发送的二进制文件", "Choose a Binary File to Send")
        panel.prompt = L10n.t("发送", "Send")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { _ = await model.sendWebSocketBinaryFile(url: url) }
    }

    private func submitMessage() {
        let text = composerText
        guard state.phase == .open, !text.isEmpty else { return }
        Task {
            if await model.sendWebSocketMessage(text: text) {
                composerText = ""
            }
        }
    }

    // MARK: - 底部说明

    private var footer: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(L10n.t("消息不落盘、不进历史；时间线最多保留最近 \(WSModelLimits.maxRetainedMessages) 条 / 文本 \(WSModelLimits.maxRetainedTextBytes / (1024 * 1024)) MB，二进制只留前 64 字节预览。每条收到的文本消息各跑一次后置脚本与断言（二进制消息跳过；结果只留最近 \(WSEvaluationLimits.default.maxRetainedEvaluations) 条消息）。", "Messages are not saved to disk or history; the timeline keeps at most the latest \(WSModelLimits.maxRetainedMessages) messages / \(WSModelLimits.maxRetainedTextBytes / (1024 * 1024)) MB of text, and binary messages keep only the first 64 bytes as a preview. Each received text message runs the post-request script and assertions once (binary messages are skipped; results are kept for the latest \(WSEvaluationLimits.default.maxRetainedEvaluations) messages only)."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private func copyItem(_ item: WSMessageItem) {
        let text: String
        switch item.kind {
        case .text:
            text = item.text ?? ""
        case .binary:
            text = WSDisplaySupport.hexString(item.preview)
        }
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

/// 一条断言结果（消息详情里的「断言与脚本」区）：✓/✗ + 名称 + 消息 + 实际 / 期望。
private struct WSAssertionOutcomeRow: View {
    let outcome: AssertionOutcome

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: outcome.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(outcome.passed ? Color.green : Color.red)
                .font(.caption)
            VStack(alignment: .leading, spacing: 2) {
                Text(outcome.name)
                    .font(.caption.weight(.medium))
                    .textSelection(.enabled)
                Text(outcome.message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if outcome.actual != nil || outcome.expected != nil {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        if let actual = outcome.actual {
                            Text(L10n.t("实际：\(actual)", "Actual: \(actual)"))
                                .lineLimit(2)
                        }
                        if let expected = outcome.expected {
                            Text(L10n.t("期望：\(expected)", "Expected: \(expected)"))
                                .lineLimit(2)
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                }
            }
            Spacer(minLength: 0)
        }
    }
}
