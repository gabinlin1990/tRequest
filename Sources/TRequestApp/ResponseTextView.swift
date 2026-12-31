import SwiftUI
import AppKit
import TRequestCore

/// 响应体文本区（Pretty / Raw / Text 共用）：按 `ResponseTextRenderPolicy` 选渲染方式。
///
/// - 小文本（≤ 32,000 字符）：内联在状态里的正文交给 `CodeTextEditor`（只读 `NSTextView`：选中 / ⌘F /
///   右键 / 行号尺 / 折行行为和以前一样）；
/// - 大文本：`displayFileURL` 指向落盘的显示文本文件，交给 `VirtualResponseTextView` 按可见行虚拟化渲染
///   （只建可见那几十行，按行从磁盘 `pread`；内存与文本大小基本脱钩）。
///
/// 不再有 32k 截断提示条 /「显示全部」：完整文本（最多 `AppModel.bodyPreviewLimit` 200,000 字符）默认就显示。
/// 也不再用 `.id(...)` 在换响应 / 换模式时重建视图：同一个容器原地换内容（`CodeTextEditor.updateNSView` 换
/// string；虚拟化视图 coordinator 原地换 document 并释放旧的），新旧两份文本视图不会并存。
struct RenderedResponseText: View {
    let state: ResponseTextViewState
    let fontSize: Double
    let highlight: CodeHighlightMode
    let showLineNumbers: Bool
    let wrapsLines: Bool

    var body: some View {
        if let fileURL = state.displayFileURL {
            VirtualResponseTextView(
                fileURL: fileURL,
                fontSize: fontSize,
                highlight: highlight,
                showLineNumbers: showLineNumbers
            )
        } else {
            CodeTextEditor(
                text: .constant(state.text),
                fontSize: fontSize,
                isEditable: false,
                highlight: highlight,
                showLineNumbers: showLineNumbers,
                wrapsLines: wrapsLines
            )
        }
    }
}
