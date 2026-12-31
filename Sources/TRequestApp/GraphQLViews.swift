import SwiftUI
import TRequestCore

/// GraphQL 模式的请求编辑页（替代「请求体」分段）：
/// Query 等宽编辑区（支持 `{{变量}}`）+ Operation Name 单行输入 + Variables（JSON 对象，复用 JSON 高亮 / 校验 / 格式化）。
struct GraphQLEditorTab: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("editorFontSize") private var editorFontSize: Double = 12

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            querySection
            operationNameRow
            variablesSection
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Query

    private var querySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Query")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(L10n.t("query / mutation 文档，支持 {{变量}}", "query / mutation document — {{variables}} supported"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
            }
            CodeEditor(
                text: $model.draftGraphQLQuery,
                fontSize: editorFontSize,
                placeholder: "query GetUser($id: ID!) {\n  user(id: $id) {\n    id\n    name\n  }\n}",
                highlight: .none
            )
            .frame(maxWidth: .infinity, minHeight: 110, maxHeight: .infinity)
        }
    }

    // MARK: - Operation Name

    private var operationNameRow: some View {
        HStack(spacing: 8) {
            Text("Operation Name")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 108, alignment: .leading)
            TextField(L10n.t("可空：多操作文档时指定操作名", "Optional: operation name for multi-operation documents"), text: $model.draftGraphQLOperationName)
                .textFieldStyle(.roundedBorder)
                .font(.system(.caption, design: .monospaced))
                .frame(maxWidth: 320)
                .help(L10n.t("多操作文档（多个 query / mutation）时指定执行哪一个；留空则不发送 operationName 键", "Picks which operation runs in a document with several query / mutation operations; leave empty to omit the operationName key"))
            Spacer(minLength: 0)
        }
    }

    // MARK: - Variables（JSON 对象）

    private var variablesSection: some View {
        let status = DraftBodyJSONStatus.evaluate(model.draftGraphQLVariables)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Variables")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(L10n.t("JSON 对象；空 = {}，支持 {{变量}}", "JSON object; empty = {} — {{variables}} supported"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 8)
                Button(L10n.t("格式化", "Format")) { formatVariables() }
                    .controlSize(.small)
                    .disabled(status != .valid)
                    .help(L10n.t("按 2 空格缩进格式化（⌘⇧F）", "Format with 2-space indentation (⌘⇧F)"))
                Button(L10n.t("压缩", "Minify")) { minifyVariables() }
                    .controlSize(.small)
                    .disabled(status != .valid)
                    .help(L10n.t("去掉空白压缩成单行", "Strip whitespace and collapse to a single line"))
                variablesStatusLabel(status)
            }
            CodeEditor(
                text: $model.draftGraphQLVariables,
                fontSize: editorFontSize,
                placeholder: "{\n  \"id\": \"1\"\n}",
                highlight: .json,
                onFormat: { formatVariables() }
            )
            .frame(height: 130)
        }
    }

    @ViewBuilder
    private func variablesStatusLabel(_ status: DraftBodyJSONStatus) -> some View {
        switch status {
        case .empty:
            EmptyView()
        case .valid:
            Label(L10n.t("JSON 有效", "Valid JSON"), systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case .containsVariables:
            Label(L10n.t("含变量占位符，暂不校验", "Contains variables — not validated"), systemImage: "curlybraces")
                .font(.caption)
                .foregroundStyle(.secondary)
                .help(L10n.t("Variables 里有 {{变量}} 占位符，发出去前才会替换；这里不校验、不格式化。", "Variables contains {{variable}} placeholders that are only substituted before sending; it is neither validated nor formatted here."))
        case .invalid(let message, let line, let column):
            Label(L10n.t("第 \(line) 行：\(message)", "Line \(line): \(message)"), systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(L10n.t("第 \(line) 行第 \(column) 列：\(message)", "Line \(line), column \(column): \(message)"))
        }
    }

    private func formatVariables() {
        let status = DraftBodyJSONStatus.evaluate(model.draftGraphQLVariables)
        guard status == .valid,
              let formatted = JSONTools.prettyJSON(model.draftGraphQLVariables),
              formatted != model.draftGraphQLVariables else { return }
        model.draftGraphQLVariables = formatted
    }

    private func minifyVariables() {
        let status = DraftBodyJSONStatus.evaluate(model.draftGraphQLVariables)
        guard status == .valid,
              let minified = JSONTools.minifyJSON(model.draftGraphQLVariables),
              minified != model.draftGraphQLVariables else { return }
        model.draftGraphQLVariables = minified
    }
}

/// 响应体 tab 顶部的 GraphQL 结果条：绿色 data 正常 / 红色 errors 列表（message + locations / path）/ 中性解析失败。
/// 纯展示：数据来自 `AppModel.graphQLResponsePresentation`（按需解析缓存，视图不解析）。
/// 树状模式下（`treeMode != nil` 且有 data）多一个 Data | 完整 分段：决定下面 JSON 树的根
/// （Data = data 内容，路径 `$...`；完整 = 整包响应，路径 `$.data...`）。
struct GraphQLResultBar: View {
    let presentation: GraphQLResponsePresentation
    /// 非 nil（树状模式 + 有 data）时显示 Data | 完整 分段。
    var treeMode: Binding<GraphQLResultTreeMode>? = nil
    @State private var showData = false

    /// 错误条一次最多直接列几条（更多的看原始 JSON）。
    private static let maxInlineErrors = 6

    private var tint: Color {
        switch presentation.tone {
        case .success: return .green
        case .failure: return .red
        case .neutral: return .secondary
        }
    }

    private var iconName: String {
        switch presentation.tone {
        case .success: return "checkmark.circle.fill"
        case .failure: return "xmark.octagon.fill"
        case .neutral: return "info.circle"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: iconName)
                    .font(.caption)
                    .foregroundStyle(tint)
                Text(presentation.headline)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                if let detail = presentation.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if let treeMode, presentation.dataText != nil {
                    Picker(L10n.t("树的根", "Tree Root"), selection: treeMode) {
                        ForEach(GraphQLResultTreeMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 128)
                    .help(L10n.t(
                        "树状视图以什么为根：Data = data 内容（路径从 $ 起）；完整 = 整包响应（data 在 $.data 下）",
                        "What the tree is rooted at: Data = the data payload (paths start at $); Full = the whole response (data under $.data)"
                    ))
                }
                if presentation.dataText != nil {
                    Button(showData ? L10n.t("隐藏 data", "Hide data") : L10n.t("查看 data", "Show data")) {
                        showData.toggle()
                    }
                    .controlSize(.small)
                    .help(L10n.t("显示解析出的 data（格式化后的 JSON）", "Show the parsed data as pretty-printed JSON"))
                }
            }
            if !presentation.errors.isEmpty {
                errorList
            }
            if showData, let dataText = presentation.dataText {
                ScrollView {
                    Text(dataText)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 180)
                .padding(6)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                )
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(presentation.tone == .neutral ? 0.05 : 0.08))
    }

    private var errorList: some View {
        let shown = Array(presentation.errors.prefix(Self.maxInlineErrors))
        let remaining = presentation.errors.count - shown.count
        return VStack(alignment: .leading, spacing: 3) {
            ForEach(shown) { error in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(error.message.isEmpty ? L10n.t("（没有 message）", "(no message)") : error.message)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if !error.meta.isEmpty {
                        Text(error.meta)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            if remaining > 0 {
                Text(L10n.t("… 还有 \(remaining) 条 error，完整内容见下方原始 JSON", "… \(remaining) more error(s); see the raw JSON below for the full list"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
