import SwiftUI
import AppKit
import TRequestCore

/// SSE 事件流视图：SSE 请求发送后替代响应区的「响应体 / 响应头 / 耗时 / 测试」分段。
///
/// 顶部：状态（连接中 / 在线 / 已结束 / 出错 / 已停止）+ 状态码 + 事件数 + 耗时 + 「停止」「清空」按钮；
/// 左侧：事件列表（时间、event 名、id、一行 data 预览），新事件到达自动滚到最新；
/// 右侧：选中事件的完整 data（等宽、只读、可选中复制；超过 `SSEModelLimits.detailCharacterLimit` 截断并提示）。
struct SSEStreamView: View {
    @EnvironmentObject private var model: AppModel
    let state: SSEStreamState
    @State private var selectedIndex: Int?

    var body: some View {
        VStack(spacing: 0) {
            header
            if let message = state.errorMessage {
                errorBar(message)
            }
            Hairline()
            if state.events.isEmpty {
                emptyState
            } else {
                HSplitView {
                    eventList
                        .frame(minWidth: 260, idealWidth: 420)
                    detailPane
                        .frame(minWidth: 240, idealWidth: 360)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if state.phase == .closed || state.phase == .stopped || state.phase == .failed {
                Hairline()
                footer
            }
        }
        .onChange(of: state.totalEventCount) { _, _ in
            // 清空后选中项失效；新事件到达时清掉越界的选择。
            if let index = selectedIndex, index >= state.events.count {
                selectedIndex = nil
            }
        }
    }

    // MARK: - 顶部状态行

    private var header: some View {
        HStack(spacing: 12) {
            Text("SSE 事件流")
                .font(.system(size: 13, weight: .semibold))
            phaseBadge
            if let statusCode = state.statusCode {
                Text("\(statusCode)")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.green)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.green.opacity(0.15)))
            }
            metric("事件", SSEDisplaySupport.eventCountText(
                total: state.totalEventCount,
                retained: state.events.count,
                dropped: state.droppedEventCount
            ))
            if state.skippedEventCount > 0 {
                metric("跳过超限", "\(state.skippedEventCount)")
                    .help("单事件 data 超过 1 MB 或单行超过 256 KB 的事件块会被跳过（防 DoS）")
            }
            if let durationMs = state.durationMs {
                metric("耗时", SSEDisplaySupport.durationText(durationMs))
            } else {
                metric("耗时", "—")
            }
            if let finalURL = state.finalURL {
                Text(finalURL)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(finalURL)
            }
            Spacer(minLength: 0)
            if state.isActive {
                Button {
                    model.stopSSE()
                } label: {
                    Label("停止", systemImage: "stop.fill")
                }
                .controlSize(.small)
                .help("断开 SSE 连接 (⌘.)")
            }
            Button {
                model.clearSSEEvents()
            } label: {
                Label("清空", systemImage: "trash")
            }
            .controlSize(.small)
            .disabled(state.events.isEmpty && state.totalEventCount == 0)
            .help("清掉已显示的事件（不断开连接）")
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
            Label(state.phase.title, systemImage: "dot.radiowaves.left.and.right")
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.green)
                .help("已收到响应头，事件流进行中")
        case .closed:
            Label(state.phase.title, systemImage: "checkmark.circle")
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
        }
    }

    private func errorBar(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .foregroundStyle(.primary)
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
                Text("正在连接 SSE…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .open:
                Text("已连接，等待事件…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .closed:
                Text("流已结束，没有收到事件")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .failed:
                Text("连接失败，没有收到事件")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .stopped:
                Text("已停止，没有收到事件")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 事件列表

    private var eventList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(state.events.enumerated()), id: \.offset) { index, event in
                        eventRow(index: index, event: event)
                            .id(index)
                        Hairline()
                    }
                }
            }
            // 新事件到达：自动滚到最新（用户想翻旧事件时可以自己滚，但下一件到达会跟回最新——第一版不做暂停跟随）。
            .onChange(of: state.totalEventCount) { _, newValue in
                guard newValue > 0, !state.events.isEmpty else { return }
                proxy.scrollTo(state.events.count - 1, anchor: .bottom)
            }
            .onAppear {
                guard !state.events.isEmpty else { return }
                proxy.scrollTo(state.events.count - 1, anchor: .bottom)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func eventRow(index: Int, event: SSEEvent) -> some View {
        let isSelected = selectedIndex == index
        return Button {
            selectedIndex = index
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(SSEDisplaySupport.timestampText(event.receivedAt))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
                Text(event.event)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
                    .frame(minWidth: 48, alignment: .leading)
                if let id = event.id {
                    Text("id:\(id)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(SSEDisplaySupport.listPreview(of: event))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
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
        if let index = selectedIndex, state.events.indices.contains(index) {
            let event = state.events[index]
            let detail = SSEDisplaySupport.detail(of: event)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(event.event)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    if let id = event.id {
                        Text("id: \(id)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    }
                    if let retry = event.retryMilliseconds {
                        Text("retry: \(retry) ms")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Text("\(event.data.count) 字符")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Button {
                        copyText(event.data)
                    } label: {
                        Label("复制 data", systemImage: "doc.on.doc")
                    }
                    .controlSize(.small)
                    .disabled(event.data.isEmpty)
                    .help("复制这条事件的完整 data")
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)

                if detail.isTruncated {
                    Label(
                        "data 较大（共 \(detail.totalCharacters) 字符），仅显示前 \(SSEModelLimits.detailCharacterLimit) 字符；完整内容已按上限截断",
                        systemImage: "info.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                }
                Text(detail.text.isEmpty ? "（空 data）" : detail.text)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(detail.text.isEmpty ? .secondary : .primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(12)
            }
            .background(Color(nsColor: .textBackgroundColor))
        } else {
            Text("点左边的事件查看完整 data。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var footer: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(footerNote)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private var footerNote: String {
        switch state.phase {
        case .closed:
            return "SSE 流已结束（服务器关闭了连接）。完整事件流不落盘、不进历史；最多保留最近 \(SSEModelLimits.maxRetainedEvents) 条。"
        case .stopped:
            return "已停止 SSE 流。完整事件流不落盘、不进历史；最多保留最近 \(SSEModelLimits.maxRetainedEvents) 条。"
        case .failed:
            return "SSE 流出错中断。完整事件流不落盘、不进历史；最多保留最近 \(SSEModelLimits.maxRetainedEvents) 条。"
        case .connecting, .open:
            return ""
        }
    }

    private func copyText(_ text: String) {
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}
