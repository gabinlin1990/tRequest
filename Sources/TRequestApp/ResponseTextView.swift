import SwiftUI
import AppKit
import TRequestCore

/// 响应体文本区（Pretty / Raw / Text 共用）：按 `ResponseTextRenderPolicy` 的默认上限渲染，
/// 超过上限时顶部显示提示条 +「显示全部 / 收起」按钮。
///
/// - 小响应（≤ 32,000 字符）：和以前完全一样，只有 `CodeTextEditor`，没有提示条；
/// - 大响应：默认只渲染前 32,000 个字符；点「显示全部」才把整段交给 `NSTextView`（会明显多占内存，tooltip 有估算）；
/// - 收起 / 换响应 / 换显示方式：回到默认上限（调用方用 `.id(...)` 在换响应 / 换模式时重建本视图）。
struct RenderedResponseText: View {
    /// 当前模式的完整文本（`ResponseTextViewState.text`，Raw / Text 原文或 Pretty 后的文本，最多 200,000 字符）。
    let text: String
    let fontSize: Double
    let highlight: CodeHighlightMode
    let showLineNumbers: Bool
    let wrapsLines: Bool
    /// 默认渲染上限（测试 / 预览可注入；生产用 `ResponseTextRenderPolicy.defaultCharacterLimit`）。
    var renderLimit: Int = ResponseTextRenderPolicy.defaultCharacterLimit

    @State private var showAll = false

    var body: some View {
        let plan = ResponseTextRenderPolicy.plan(for: text, showAll: showAll, limit: renderLimit)
        VStack(spacing: 0) {
            if plan.isCapped || plan.isExpanded {
                banner(plan)
                Hairline()
            }
            CodeTextEditor(
                text: .constant(plan.renderedText),
                fontSize: fontSize,
                isEditable: false,
                highlight: highlight,
                showLineNumbers: showLineNumbers,
                wrapsLines: wrapsLines
            )
        }
    }

    @ViewBuilder
    private func banner(_ plan: ResponseTextRenderPolicy.Plan) -> some View {
        let limit = ResponseTextRenderPolicy.groupedNumber(plan.limit)
        let total = ResponseTextRenderPolicy.groupedNumber(plan.totalCharacterCount)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(plan.isExpanded
                 ? L10n.t(
                    "已显示全部 \(total) 个字符（渲染全文会多占内存）",
                    "Showing all \(total) characters (rendering the full text uses more memory)"
                 )
                 : L10n.t(
                    "响应较大：仅显示前 \(limit) 个字符（共 \(total) 个字符）",
                    "Large response: showing the first \(limit) of \(total) characters"
                 ))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button {
                showAll.toggle()
            } label: {
                Text(plan.isExpanded ? L10n.t("收起", "Collapse") : L10n.t("显示全部", "Show All"))
            }
            .controlSize(.small)
            .help(plan.isExpanded
                  ? L10n.t("回到只显示前 \(limit) 个字符（释放渲染占用的内存）", "Go back to showing only the first \(limit) characters (frees the memory used for rendering)")
                  : L10n.t(
                        "渲染全部文本，可能多占约 \(ResponseTextRenderPolicy.estimatedExtraMegabytes(totalCharacterCount: plan.totalCharacterCount, limit: plan.limit)) MB 内存",
                        "Render the full text; this may use about \(ResponseTextRenderPolicy.estimatedExtraMegabytes(totalCharacterCount: plan.totalCharacterCount, limit: plan.limit)) MB more memory"
                    ))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}
