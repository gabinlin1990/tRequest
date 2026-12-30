import SwiftUI
import TRequestCore

/// 请求编辑区：方法、URL、环境、请求头、请求体。
struct RequestEditorView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            requestLine
            nameLine
            GroupBox("请求头") {
                HeadersEditorView(items: $model.draftHeaders)
                    .padding(.top, 2)
            }
            GroupBox("请求体") {
                bodyEditor
                    .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    /// 方法 + URL + 发送/取消。
    private var requestLine: some View {
        HStack(spacing: 8) {
            Picker("方法", selection: $model.draftMethod) {
                ForEach(HTTPMethod.allCases, id: \.self) { method in
                    Text(method.displayName).tag(method)
                }
            }
            .labelsHidden()
            .frame(width: 108)

            TextField("https://api.example.com/v1/users", text: $model.draftURL)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .disableAutocorrection(true)

            if model.isSending {
                Button("取消") { model.cancel() }
                    .keyboardShortcut(".", modifiers: .command)
                ProgressView()
                    .controlSize(.small)
            }

            Button("发送") { model.send() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(model.isSending)
        }
    }

    /// 请求名 + 环境 + 保存。
    private var nameLine: some View {
        HStack(spacing: 8) {
            TextField("请求名称", text: $model.draftName)
                .textFieldStyle(.roundedBorder)
                .frame(width: 240)

            Picker("环境", selection: $model.selectedEnvironmentID) {
                Text("无环境").tag(UUID?.none)
                ForEach(model.environments) { environment in
                    Text(environment.name).tag(UUID?.some(environment.id))
                }
            }
            .frame(width: 220)

            Spacer()

            Button("保存") { model.saveDraft() }
                .keyboardShortcut("s", modifiers: .command)
        }
    }

    private var bodyEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("类型", selection: $model.draftBodyKind) {
                ForEach(DraftBodyKind.allCases) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 240)

            if model.draftBodyKind == .none {
                Text("（该方法/此请求不带请求体）")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
            } else {
                TextEditor(text: $model.draftBodyText)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(minHeight: 96)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25))
                    )
            }
        }
    }
}

/// 请求头编辑器：开关 + key + value + 删除，底部添加一行。
struct HeadersEditorView: View {
    @Binding var items: [KeyValueItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if items.isEmpty {
                Text("还没有请求头")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(items.indices, id: \.self) { index in
                HStack(spacing: 6) {
                    Toggle("启用", isOn: $items[index].enabled)
                        .labelsHidden()
                        .toggleStyle(.checkbox)
                    TextField("Header", text: $items[index].key)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 200)
                    TextField("Value", text: $items[index].value)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                    Button {
                        items.remove(at: index)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("删除该请求头")
                }
            }
            Button {
                items.append(KeyValueItem())
            } label: {
                Label("添加请求头", systemImage: "plus")
            }
            .buttonStyle(.borderless)
        }
    }
}
