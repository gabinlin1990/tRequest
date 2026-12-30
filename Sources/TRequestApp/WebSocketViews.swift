import SwiftUI
import AppKit
import TRequestCore

/// WebSocket 视图：连接后替代响应区的「响应体 / 响应头 / 耗时 / 测试」分段。
///
/// 顶部：状态（连接中 / 在线 / 已断开 / 失败 / 已停止）+ 握手状态码 + 收发 / 丢弃计数 + Ping 延迟 + 耗时 + 地址；
/// 按钮：「断开」（进行中）/「连接」（已结束时按当前草稿重连）、「Ping」、「清空」；
/// 中间：左侧消息时间线（方向箭头 ↑ 发送 / ↓ 接收、HH:mm:ss、文本预览或 `[binary 1.2 KB] …`），新消息到达自动滚到最新；
/// 右侧：选中消息的详情（文本原文 / 二进制预览 + 复制按钮）；
/// 底部：发送栏（等宽 TextField，Enter 发送；非「在线」时禁用；发送失败的内联文案显示在顶部提示条里）。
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
                noticeBar("Ping 失败：\(pingError)", icon: "wifi.exclamationmark", tint: .primary)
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
                    .help(statusCode == 101 ? "握手成功（101 Switching Protocols）" : "握手响应状态码")
            }
            metric("消息", WSDisplaySupport.countsText(
                sent: state.sentCount,
                received: state.receivedCount,
                dropped: state.droppedCount
            ))
            metric("Ping", WSDisplaySupport.pingText(
                lastPingMs: state.lastPingMs,
                isPinging: state.isPinging,
                failed: state.pingError != nil
            ))
            metric("耗时", state.durationMs.map(WSDisplaySupport.durationText) ?? "—")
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
                    Label("断开", systemImage: "bolt.slash")
                }
                .controlSize(.small)
                .help("断开 WebSocket 连接（发 close 帧；⌘. 是直接停止）")
            } else {
                Button {
                    model.send()
                } label: {
                    Label("连接", systemImage: "bolt.horizontal.circle")
                }
                .controlSize(.small)
                .help("按当前草稿的地址重新连接（⌘↩）")
            }
            Button {
                Task { await model.pingWebSocket() }
            } label: {
                Label("Ping", systemImage: "waveform.path.ecg")
            }
            .controlSize(.small)
            .disabled(state.phase != .open || state.isPinging)
            .help("发一个 ping 并测量往返延迟")
            Button {
                model.clearWebSocketMessages()
            } label: {
                Label("清空", systemImage: "trash")
            }
            .controlSize(.small)
            .disabled(state.messages.isEmpty && state.sentCount == 0 && state.receivedCount == 0)
            .help("清掉已显示的消息（不断开连接）")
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
                .help("握手成功，可以收发消息")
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
                Text("正在连接 WebSocket…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .open:
                Text("已连接，还没有消息")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .closed:
                Text("连接已关闭，没有消息")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .failed:
                Text("连接失败，没有消息")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .stopped:
                Text("已停止，没有消息")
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
                    .help(item.direction == .sent ? "发送（↑）" : "接收（↓）")
                Text(WSDisplaySupport.timestampText(item.time))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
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
                        Label(item.kind == .text ? "复制文本" : "复制预览", systemImage: "doc.on.doc")
                    }
                    .controlSize(.small)
                    .disabled((item.text ?? "").isEmpty)
                    .help(item.kind == .text ? "复制这条消息的完整文本" : "复制二进制消息的预览十六进制")
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)

                if detail.isTruncated {
                    Label(
                        "文本较大（共 \(detail.totalCharacters) 字符），仅显示前 \(WSModelLimits.detailCharacterLimit) 字符；完整内容已按上限截断",
                        systemImage: "info.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                }
                ScrollView {
                    Text(detail.text.isEmpty ? "（空）" : detail.text)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(detail.text.isEmpty ? .secondary : .primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Color(nsColor: .textBackgroundColor))
        } else {
            Text("点左边的消息查看详情。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - 发送栏

    private var composer: some View {
        HStack(spacing: 8) {
            TextField("发送文本消息…", text: $composerText)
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
                      ? "输入文本消息，Enter 发送（单条上限 \(WSDisplaySupport.formatByteCount(model.webSocketLimits.maxOutgoingTextBytes))）"
                      : "连接建立后才能发送消息")
            Button {
                submitMessage()
            } label: {
                Label("发送", systemImage: "paperplane.fill")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(state.phase != .open || composerText.isEmpty)
            .help(state.phase == .open ? "发送文本消息（Enter）" : "连接建立后才能发送消息")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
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
            Text("消息不落盘、不进历史；时间线最多保留最近 \(WSModelLimits.maxRetainedMessages) 条 / 文本 \(WSModelLimits.maxRetainedTextBytes / (1024 * 1024)) MB，二进制只留前 64 字节预览。")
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
