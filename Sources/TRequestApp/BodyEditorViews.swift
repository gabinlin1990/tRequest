import SwiftUI
import AppKit
import TRequestCore

/// multipart/form-data 分片编辑器：每行一个分片（文本 / 文件），可改字段名、值 / 文件路径、Content-Type。
/// 文件分片用 NSOpenPanel 选文件；字段名 / 路径没填完的行会给出内联提示，并且照常随项目保存。
struct MultipartBodyEditor: View {
    @Binding var parts: [DraftMultipartPart]
    var fontSize: Double = 12

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerRow
            Hairline()
            if parts.isEmpty {
                Text("还没有分片。点下面「添加文本字段」或「添加文件」开始拼 multipart 请求体。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach($parts) { $part in
                            partRow($part)
                            Hairline()
                        }
                    }
                }
            }
            Hairline()
            HStack(spacing: 10) {
                Button {
                    parts.append(DraftMultipartPart(kind: .text))
                } label: {
                    Label("添加文本字段", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                Button {
                    parts.append(DraftMultipartPart(kind: .file))
                } label: {
                    Label("添加文件", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                Spacer()
            }
            .padding(.vertical, 7)
            Text("Content-Type 自动为 multipart/form-data（每次发送生成新 boundary）。文件分片在发送时读盘，路径可以写 {{变量}}；Content-Type 留空按扩展名猜（猜不到用 application/octet-stream）。没填完的行会保留在项目里，发送前会按上面的提示检查。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8)
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Text("类型").frame(width: 108, alignment: .leading)
            Text("字段名（name）").frame(width: 130, alignment: .leading)
            Text("值 / 文件路径").frame(maxWidth: .infinity, alignment: .leading)
            Text("Content-Type（可选）").frame(width: 130, alignment: .leading)
            Text("").frame(width: 20)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func partRow(_ part: Binding<DraftMultipartPart>) -> some View {
        let value = part.wrappedValue
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Picker("分片类型", selection: part.kind) {
                    ForEach(DraftMultipartPart.Kind.allCases) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 108)

                TextField("字段名", text: part.name)
                    .textFieldStyle(.plain)
                    .font(.system(size: fontSize, design: .monospaced))
                    .frame(width: 130)

                if value.kind == .text {
                    TextField("值", text: part.value)
                        .textFieldStyle(.plain)
                        .font(.system(size: fontSize, design: .monospaced))
                        .frame(maxWidth: .infinity)
                    Text("—")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .frame(width: 130, alignment: .leading)
                } else {
                    HStack(spacing: 6) {
                        TextField("文件路径", text: part.path)
                            .textFieldStyle(.plain)
                            .font(.system(size: fontSize, design: .monospaced))
                        Button("选择文件…") {
                            chooseFile(for: part)
                        }
                        .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity)

                    TextField("自动", text: part.contentType)
                        .textFieldStyle(.plain)
                        .font(.system(size: fontSize, design: .monospaced))
                        .frame(width: 130)
                        .help("留空 = 按文件扩展名猜（json / xml / txt / png / jpg / gif / pdf），否则 application/octet-stream")
                }

                Button {
                    let id = part.wrappedValue.id
                    parts.removeAll { $0.id == id }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.tertiary)
                .help("删除这个分片")
                .frame(width: 20)
            }

            if let issue = BodyEditorSupport.multipartIssue(for: value) {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(issue)
                        .foregroundStyle(.orange)
                    Spacer(minLength: 0)
                }
                .font(.caption)
                .padding(.leading, 116)
            }
        }
        .padding(.vertical, 6)
    }

    /// 用 NSOpenPanel 选文件，填进该行的文件路径。
    private func chooseFile(for part: Binding<DraftMultipartPart>) {
        let panel = NSOpenPanel()
        panel.title = "选择 multipart 文件"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        part.wrappedValue.path = url.path
    }
}

/// 二进制请求体编辑器：选一个文件读成 base64（上限 20 MB），显示文件名 + 大小；
/// 发送时 `BodyEncoder` 把 base64 解回原始字节，Content-Type 为 application/octet-stream。
struct BinaryBodyEditor: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.draftBinaryBase64.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("还没有选择文件。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button {
                        model.chooseBinaryFile()
                    } label: {
                        Label("选择文件…", systemImage: "doc.badge.plus")
                    }
                }
            } else {
                HStack(spacing: 12) {
                    Image(systemName: "doc.fill")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.draftBinaryFileName.isEmpty ? "二进制数据" : model.draftBinaryFileName)
                            .font(.callout.weight(.medium))
                        Text("\(BodyEditorSupport.formatByteCount(model.draftBinaryByteCount)) · base64 存进请求 JSON · 发送时还原原始字节")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button("更换文件…") { model.chooseBinaryFile() }
                        .controlSize(.small)
                    Button("清除") { model.clearBinaryFile() }
                        .controlSize(.small)
                }
            }

            if model.draftBinaryLoading {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在读取文件…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let binaryError = model.draftBinaryError {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(binaryError)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .font(.caption)
            }

            Text("文件内容读成 base64 存进项目的请求 JSON（上限 \(BodyEditorSupport.formatByteCount(AppModel.binaryFileSizeLimit))），所以请求文件会变大；大文件更适合用 multipart 文件分片（发送时才读盘，不进项目 JSON）。Content-Type 固定为 \(RequestBody.binaryContentType)。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}
