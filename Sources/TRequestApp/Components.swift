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

/// 键值对表格（参数 / 请求头 / 变量共用）。mac 的表格观感：表头小字 + hairline 行 + 无边框输入格。
/// `supportsSecret == true` 时额外显示「私密」列：勾选的条目值用 SecureField 遮罩显示
///（真值只落本机 `.trequest/secrets.json`，保存走 `ProjectStore` 的自动拆分）。
struct KeyValueEditor: View {
    @Binding var items: [KeyValueItem]
    var keyTitle: String
    var keyPlaceholder: String
    var valuePlaceholder: String = L10n.t("值", "Value")
    /// 是否显示「私密」勾选列（默认 false = 旧行为，参数 / 请求头等表格不变）。
    var supportsSecret: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            headerRow
            Hairline()
            if items.isEmpty {
                Text(L10n.t("还没有\(keyTitle)", "No \(keyTitle) yet"))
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
                    Label(L10n.t("添加\(keyTitle)", "Add \(keyTitle)"), systemImage: "plus")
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
            Text(L10n.t("启用", "Enabled")).frame(width: 34)
            Text(keyPlaceholder).frame(width: 200, alignment: .leading)
            Text(valuePlaceholder).frame(maxWidth: .infinity, alignment: .leading)
            if supportsSecret {
                Text(L10n.t("私密", "Secret")).frame(width: 36)
                    .help(L10n.t("勾选后值只存本机 .trequest/secrets.json，不进 Git", "When checked, the value is stored only in the local .trequest/secrets.json and is not committed to Git"))
            }
            Text("").frame(width: 20)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private func row(item: Binding<KeyValueItem>) -> some View {
        HStack(spacing: 8) {
            Toggle(L10n.t("启用", "Enabled"), isOn: item.enabled)
                .labelsHidden()
                .toggleStyle(.checkbox)
                .frame(width: 34)
            TextField(keyPlaceholder, text: item.key)
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .frame(width: 200)
            Group {
                if supportsSecret && item.wrappedValue.isSecret {
                    SecureField(valuePlaceholder, text: item.value)
                } else {
                    TextField(valuePlaceholder, text: item.value)
                }
            }
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: .monospaced))
            .frame(maxWidth: .infinity)
            if supportsSecret {
                Toggle(L10n.t("私密", "Secret"), isOn: item.isSecret)
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .frame(width: 36)
                    .help(L10n.t("私密变量：值只存本机 .trequest/secrets.json（不进 Git）；保存后项目文件里该条目的 value 为空", "Secret variable: the value is stored only in the local .trequest/secrets.json (not in Git); after saving, the entry's value is blank in the project file"))
            }
            Button {
                let id = item.wrappedValue.id
                items.removeAll { $0.id == id }
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.tertiary)
            .help(L10n.t("删除这一行", "Remove this row"))
            .frame(width: 20)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
    }
}

/// 认证 tab / 集合 · 分组设置下拉里的一项（引用 id + 显示标题）。
struct AuthCredentialOption: Identifiable, Hashable {
    let id: String
    let title: String
}

extension AppModel {
    /// 认证下拉选项：本项目 `credentials/refs.json` 里的凭证 + 选中但已不在列表里的 id（显示「凭证已删除」）。
    func authCredentialOptions(including selectedID: String?) -> [AuthCredentialOption] {
        var options: [AuthCredentialOption] = []
        for ref in credentialRefs {
            let summary = credentialSummary(id: ref.id)
            let available = summary != nil
            let name = summary?.name ?? ref.name
            let displayName = name.isEmpty ? ref.id : name
            let kindName = (summary?.kind ?? ref.kind).displayName
            options.append(AuthCredentialOption(
                id: ref.id,
                title: available ? "\(displayName) · \(kindName)" : L10n.t("\(displayName)（凭证已删除）", "\(displayName) (credential deleted)")
            ))
        }
        if let id = selectedID, !id.isEmpty,
           !options.contains(where: { $0.id == id }) {
            let name = credentialSummary(id: id)?.name ?? id
            options.append(AuthCredentialOption(id: id, title: L10n.t("\(name)（凭证已删除）", "\(name) (credential deleted)")))
        }
        return options
    }
}

/// 等宽代码编辑框（请求体用）：`CodeTextEditor` 的便捷包装——带占位文字 + 圆角描边。
/// 等宽字体 + 行号尺 + 关智能替换 + 系统查找条都在 `CodeTextEditor` 里（见 `CodeTextEditor.swift`）。
struct CodeEditor: View {
    @Binding var text: String
    var fontSize: Double = 12
    var placeholder: String = ""
    var highlight: CodeHighlightMode = .none
    /// 编辑器聚焦时按 ⌘⇧F 触发（只有 JSON 请求体传）。
    var onFormat: (() -> Void)? = nil

    var body: some View {
        ZStack(alignment: .topLeading) {
            CodeTextEditor(
                text: $text,
                fontSize: fontSize,
                isEditable: true,
                highlight: highlight,
                showLineNumbers: true,
                wrapsLines: false,
                onFormat: onFormat
            )
            if text.isEmpty && !placeholder.isEmpty {
                Text(placeholder)
                    .font(.system(size: fontSize, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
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
