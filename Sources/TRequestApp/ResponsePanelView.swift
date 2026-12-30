import SwiftUI
import TRequestCore

/// 响应区：顶部状态行 + 分段 tab（响应体 / 响应头 / 耗时）。
struct ResponsePanelView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("editorFontSize") private var editorFontSize: Double = 12
    @AppStorage("showLineNumbers") private var showLineNumbers: Bool = true
    @State private var tab: ResponseTab = .body

    enum ResponseTab: String, CaseIterable, Identifiable {
        case body = "响应体"
        case headers = "响应头"
        case timing = "耗时"

        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            statusRow
            Hairline()
            tabBar
            Hairline()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - 状态行

    private var statusRow: some View {
        HStack(spacing: 16) {
            Text("响应")
                .font(.system(size: 13, weight: .semibold))
            if let response = model.response {
                Text("\(response.statusCode)")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(statusTint(response.statusCode))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(statusTint(response.statusCode).opacity(0.15))
                    )
                metric("耗时", String(format: "%.0f ms", response.durationMs))
                metric("大小", byteText(response.byteCount))
                if let url = response.finalURL {
                    Text(url.absoluteString)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(url.absoluteString)
                }
            } else if model.isSending {
                ProgressView()
                    .controlSize(.small)
                Text("等待响应…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text("还没有响应")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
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

    // MARK: - tab 条

    private var tabBar: some View {
        HStack(spacing: 10) {
            Picker("响应内容", selection: $tab) {
                ForEach(ResponseTab.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 260)

            Spacer()

            if tab == .body && model.response != nil {
                Toggle("显示行号", isOn: $showLineNumbers)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
    }

    // MARK: - 内容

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
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(16)
        } else if let response = model.response {
            switch tab {
            case .body:
                bodyTab(response)
            case .headers:
                headersTab(response)
            case .timing:
                timingTab(response)
            }
        } else if model.isSending {
            VStack {
                Spacer()
                ProgressView()
                Spacer()
            }
        } else {
            Text("填好 URL 后按 ⌘↩ 发送。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func bodyTab(_ response: HTTPResponse) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if showLineNumbers {
                LineNumberedText(text: model.responsePreview(), fontSize: editorFontSize)
            } else {
                ScrollView([.vertical, .horizontal]) {
                    Text(model.responsePreview())
                        .font(.system(size: editorFontSize, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: true)
                        .padding(12)
                }
            }
            if model.responseWasTruncated() {
                Hairline()
                Text("响应体过大，界面只显示前 \(AppModel.bodyPreviewLimit) 个字符（共 \(response.byteCount) 字节）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func headersTab(_ response: HTTPResponse) -> some View {
        let rows = response.headers.keys.sorted().map {
            HeaderRow(id: $0, name: $0, value: response.headers[$0] ?? "")
        }
        return Group {
            if rows.isEmpty {
                Text("没有响应头")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(rows) {
                    TableColumn("名称", value: \.name)
                        .width(min: 140, ideal: 200)
                    TableColumn("值", value: \.value)
                }
                .alternatingRowBackgrounds()
            }
        }
    }

    private func timingTab(_ response: HTTPResponse) -> some View {
        Form {
            Section("本次请求") {
                LabeledContent("状态码", value: "\(response.statusCode)")
                LabeledContent("总耗时", value: String(format: "%.0f ms", response.durationMs))
                LabeledContent("响应体大小", value: byteText(response.byteCount))
                if let url = response.finalURL {
                    LabeledContent("最终 URL") {
                        Text(url.absoluteString)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            Section {
                Text("分阶段耗时（DNS / 连接 / TLS / 首字节）后续版本接入。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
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

/// 响应头表格的一行。
struct HeaderRow: Identifiable {
    let id: String
    let name: String
    let value: String
}
