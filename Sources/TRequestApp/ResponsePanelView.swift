import SwiftUI
import TRequestCore

/// 响应区：状态码 / 耗时 / 大小 / 响应头 / 响应体。
struct ResponsePanelView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content
        }
    }

    @ViewBuilder
    private var header: some View {
        HStack(spacing: 16) {
            Text("响应")
                .font(.headline)
            if let response = model.response {
                metric(title: "状态", value: "\(response.statusCode)", tint: statusTint(response.statusCode))
                metric(title: "耗时", value: String(format: "%.0f ms", response.durationMs))
                metric(title: "大小", value: byteText(response.byteCount))
                if let url = response.finalURL {
                    Text(url.absoluteString)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(url.absoluteString)
                }
            } else if model.isSending {
                Text("等待响应…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var content: some View {
        if let error = model.responseError {
            VStack(alignment: .leading, spacing: 8) {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                Spacer()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        } else if let response = model.response {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    headerTable(response)
                    Divider()
                    Text(model.responsePreview())
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if model.responseWasTruncated() {
                        Text("响应体过大，界面只显示前 \(AppModel.bodyPreviewLimit) 个字符（共 \(response.byteCount) 字节）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(16)
            }
        } else {
            VStack {
                Text("还没有响应。填好 URL 后按 ⌘↩ 发送。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func headerTable(_ response: HTTPResponse) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("响应头")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(response.headers.keys.sorted(), id: \.self) { key in
                HStack(alignment: .top, spacing: 8) {
                    Text(key)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 180, alignment: .leading)
                    Text(response.headers[key] ?? "")
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func metric(title: String, value: String, tint: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundStyle(tint)
        }
    }

    private func statusTint(_ code: Int) -> Color {
        switch code {
        case 200..<300: return .green
        case 300..<400: return .blue
        case 400..<500: return .orange
        default: return .red
        }
    }

    private func byteText(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
        return String(format: "%.2f MB", Double(bytes) / (1024.0 * 1024.0))
    }
}
