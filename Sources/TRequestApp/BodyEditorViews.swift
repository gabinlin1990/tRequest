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
                Text(L10n.t("还没有分片。点下面「添加文本字段」或「添加文件」开始拼 multipart 请求体。", "No parts yet. Use “Add Text Field” or “Add File” below to build a multipart request body."))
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
                    Label(L10n.t("添加文本字段", "Add Text Field"), systemImage: "plus")
                }
                .buttonStyle(.borderless)
                Button {
                    parts.append(DraftMultipartPart(kind: .file))
                } label: {
                    Label(L10n.t("添加文件", "Add File"), systemImage: "plus")
                }
                .buttonStyle(.borderless)
                Spacer()
            }
            .padding(.vertical, 7)
            Text(L10n.t("Content-Type 自动为 multipart/form-data（每次发送生成新 boundary）。文件分片在发送时读盘，路径可以写 {{变量}}；Content-Type 留空按扩展名猜（猜不到用 application/octet-stream）。没填完的行会保留在项目里，发送前会按上面的提示检查。", "Content-Type is set to multipart/form-data automatically, with a new boundary on every send. File parts are read from disk when sending, and the path may use {{variables}}; leave Content-Type empty to guess it from the file extension (application/octet-stream if that fails). Incomplete rows are kept in the project and checked against the hints above before sending."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8)
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Text(L10n.t("类型", "Type")).frame(width: 108, alignment: .leading)
            Text(L10n.t("字段名（name）", "Field name")).frame(width: 130, alignment: .leading)
            Text(L10n.t("值 / 文件路径", "Value / File Path")).frame(maxWidth: .infinity, alignment: .leading)
            Text(L10n.t("Content-Type（可选）", "Content-Type (optional)")).frame(width: 130, alignment: .leading)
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
                Picker(L10n.t("分片类型", "Part Type"), selection: part.kind) {
                    ForEach(DraftMultipartPart.Kind.allCases) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 108)

                TextField(L10n.t("字段名", "Field name"), text: part.name)
                    .textFieldStyle(.plain)
                    .font(.system(size: fontSize, design: .monospaced))
                    .frame(width: 130)

                if value.kind == .text {
                    TextField(L10n.t("值", "Value"), text: part.value)
                        .textFieldStyle(.plain)
                        .font(.system(size: fontSize, design: .monospaced))
                        .frame(maxWidth: .infinity)
                    Text("—")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .frame(width: 130, alignment: .leading)
                } else {
                    HStack(spacing: 6) {
                        TextField(L10n.t("文件路径", "File path"), text: part.path)
                            .textFieldStyle(.plain)
                            .font(.system(size: fontSize, design: .monospaced))
                        Button(L10n.t("选择文件…", "Choose File…")) {
                            chooseFile(for: part)
                        }
                        .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity)

                    TextField(L10n.t("自动", "Auto"), text: part.contentType)
                        .textFieldStyle(.plain)
                        .font(.system(size: fontSize, design: .monospaced))
                        .frame(width: 130)
                        .help(L10n.t("留空 = 按文件扩展名猜（json / xml / txt / png / jpg / gif / pdf），否则 application/octet-stream", "Empty = guess from the file extension (json / xml / txt / png / jpg / gif / pdf), otherwise application/octet-stream"))
                }

                Button {
                    let id = part.wrappedValue.id
                    parts.removeAll { $0.id == id }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.tertiary)
                .help(L10n.t("删除这个分片", "Remove this part"))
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
        panel.title = L10n.t("选择 multipart 文件", "Choose a multipart file")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.t("选择", "Choose")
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
                    if let ref = model.draftBinaryFileRef {
                        Text(L10n.t("二进制请求体引用文件不可用（缺失或校验失败）：\(ref.kindName) · \(BodyEditorSupport.formatByteCount(model.draftBinaryByteCount))。原引用已保留，重新选择文件后会替换它。", "The referenced binary body file is unavailable (missing or failed verification): \(ref.kindName) · \(BodyEditorSupport.formatByteCount(model.draftBinaryByteCount)). The reference is kept; choosing a file replaces it."))
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(L10n.t("还没有选择文件。", "No file selected yet."))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        model.chooseBinaryFile()
                    } label: {
                        Label(L10n.t("选择文件…", "Choose File…"), systemImage: "doc.badge.plus")
                    }
                }
            } else {
                HStack(spacing: 12) {
                    Image(systemName: "doc.fill")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.draftBinaryFileName.isEmpty ? L10n.t("二进制数据", "Binary data") : model.draftBinaryFileName)
                            .font(.callout.weight(.medium))
                        Text(L10n.t("\(BodyEditorSupport.formatByteCount(model.draftBinaryByteCount)) · base64 存进请求 JSON · 发送时还原原始字节", "\(BodyEditorSupport.formatByteCount(model.draftBinaryByteCount)) · stored as base64 in the request JSON · restored to raw bytes when sending"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button(L10n.t("更换文件…", "Replace File…")) { model.chooseBinaryFile() }
                        .controlSize(.small)
                    Button(L10n.t("清除", "Clear")) { model.clearBinaryFile() }
                        .controlSize(.small)
                }
            }

            if model.draftBinaryLoading {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(L10n.t("正在读取文件…", "Reading file…"))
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

            Text(L10n.t("文件上限 \(BodyEditorSupport.formatByteCount(AppModel.binaryFileSizeLimit))：小文件（< 16 KB）内联 base64 存进请求 JSON；大文件保存到项目 .trequest/files/ 只留引用（不进 Git）。Content-Type 固定为 \(RequestBody.binaryContentType)。", "Limit \(BodyEditorSupport.formatByteCount(AppModel.binaryFileSizeLimit)): small files (< 16 KB) are stored as base64 in the request JSON; larger ones are saved under .trequest/files/ with a reference (not in Git). Content-Type is fixed to \(RequestBody.binaryContentType)."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}
