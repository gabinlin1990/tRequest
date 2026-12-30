import SwiftUI
import AppKit
import TRequestCore

/// 1 像素分隔线（比 Divider 细，做表格/栏之间的 hairline 用）。
struct Hairline: View {
    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(height: 1)
    }
}

extension HTTPMethod {
    /// 方法标签的色调（侧栏里的小色块，和常见 API 客户端一致）。
    var uiTint: Color {
        switch self {
        case .get: return .green
        case .post: return .orange
        case .put: return .blue
        case .patch: return .purple
        case .delete: return .red
        case .head, .options: return .secondary
        }
    }
}

/// 键值对表格（参数 / 请求头共用）。mac 的表格观感：表头小字 + hairline 行 + 无边框输入格。
struct KeyValueEditor: View {
    @Binding var items: [KeyValueItem]
    var keyTitle: String
    var keyPlaceholder: String
    var valuePlaceholder: String = "值"

    var body: some View {
        VStack(spacing: 0) {
            headerRow
            Hairline()
            if items.isEmpty {
                Text("还没有\(keyTitle)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach($items) { $item in
                            row(item: $item)
                            Hairline()
                        }
                    }
                }
            }
            Hairline()
            HStack {
                Button {
                    items.append(KeyValueItem())
                } label: {
                    Label("添加\(keyTitle)", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Text("启用").frame(width: 34)
            Text(keyPlaceholder).frame(width: 200, alignment: .leading)
            Text(valuePlaceholder).frame(maxWidth: .infinity, alignment: .leading)
            Text("").frame(width: 20)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private func row(item: Binding<KeyValueItem>) -> some View {
        HStack(spacing: 8) {
            Toggle("启用", isOn: item.enabled)
                .labelsHidden()
                .toggleStyle(.checkbox)
                .frame(width: 34)
            TextField(keyPlaceholder, text: item.key)
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .frame(width: 200)
            TextField(valuePlaceholder, text: item.value)
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .frame(maxWidth: .infinity)
            Button {
                let id = item.wrappedValue.id
                items.removeAll { $0.id == id }
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.tertiary)
            .help("删除这一行")
            .frame(width: 20)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
    }
}

/// 等宽代码编辑框（纯文本、无 iOS 味圆角边框，浅色底 + hairline 边框）。
struct CodeEditor: View {
    @Binding var text: String
    var fontSize: Double = 12
    var placeholder: String = ""

    var body: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $text)
                .font(.system(size: fontSize, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(4)
            if text.isEmpty && !placeholder.isEmpty {
                Text(placeholder)
                    .font(.system(size: fontSize, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .allowsHitTesting(false)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        )
    }
}

/// 带行号的等宽文本（响应体用）。不折行，横向可滚。
struct LineNumberedText: View {
    let text: String
    let fontSize: Double

    var body: some View {
        let lines = text.components(separatedBy: "\n")
        ScrollView([.vertical, .horizontal]) {
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .trailing, spacing: 0) {
                    ForEach(lines.indices, id: \.self) { index in
                        Text(String(index + 1))
                            .font(.system(size: fontSize, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.trailing, 8)
                .padding(.leading, 10)
                .overlay(alignment: .trailing) {
                    Rectangle()
                        .fill(Color(nsColor: .separatorColor))
                        .frame(width: 1)
                }
                .padding(.trailing, 10)

                Text(text)
                    .font(.system(size: fontSize, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.trailing, 16)
            }
            .padding(.vertical, 8)
        }
    }
}

/// 侧栏行内改名用的 NSTextField 包装（mac 惯例：进入即拿焦点并全选，Return / 失焦提交，Esc 取消）。
struct InlineTextField: NSViewRepresentable {
    @Binding var text: String
    var fontSize: CGFloat = 13
    var fontWeight: NSFont.Weight = .regular
    var onCommit: (String) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.isEditable = true
        field.isSelectable = true
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.controlSize = .small
        field.font = .systemFont(ofSize: fontSize, weight: fontWeight)
        field.delegate = context.coordinator
        context.coordinator.field = field
        // 等 SwiftUI 把字段挂进窗口后立刻拿焦点并全选，直接打字就能改掉原名字
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
            field.currentEditor()?.selectAll(nil)
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text {
            field.stringValue = text
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: InlineTextField
        weak var field: NSTextField?
        private var isFinishing = false

        init(_ parent: InlineTextField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard !isFinishing else { return }
            isFinishing = true
            // Esc 结束编辑时 NSTextMovement 是 cancel；Return / Tab / 点到别处都算提交
            let movement = (obj.userInfo?["NSTextMovement"] as? Int) ?? 0
            let value = (obj.object as? NSTextField)?.stringValue ?? parent.text
            if movement == NSTextMovement.cancel.rawValue {
                parent.onCancel()
            } else {
                parent.onCommit(value)
            }
        }
    }
}
