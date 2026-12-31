import Foundation

/// 响应体文本区（Raw / Pretty / Text）的渲染策略（`docs/bench/REPORT-20261231-r3.md`）。
///
/// 上一版（`perf/memory-fix`）是「默认只把前 32,000 字符交给只读 `NSTextView` + 显示全部」：
/// 小文本还好，但 200 KB 紧凑 JSON 的 Pretty（32k 字符≈1,300 行）仍让 TextKit 1 的文档层拉 ~22 MB
/// IOSurface，「显示全部」要 ~169 MB，切模式还会新旧两份文本视图并存（峰值比 Raw +69 MB）。
///
/// 现在：
/// - **小文本**（`characterCount <= virtualizationThreshold`，≤ 32,000 字符）：还是原来的 `CodeTextEditor`
///   （`NSTextView` 内联渲染，选中 / ⌘F / 右键 / 行号尺行为和之前完全一致）；
/// - **大文本**：不再截断、也不再整段交给 `NSTextView`，而是把显示文本 UTF-8 落到响应缓存目录的临时文件，
///   用虚拟化视图（`VirtualResponseTextView`）**按可见行从磁盘 `pread`** 渲染（见 `VirtualTextDocument`）：
///   内存与文本大小基本脱钩，默认就显示完整文本（仍受 `AppModel.bodyPreviewLimit` 200,000 字符的读取上限）。
///
/// 换响应 / 清空响应时 `AppModel` 会删掉落盘显示文件并置空状态（用完即释放）。
enum ResponseTextRenderPolicy {
    /// 超过这么多字符改用虚拟化（按行从磁盘读）视图；不超过的走内联 `NSTextView`。
    static let virtualizationThreshold = 32_000

    /// 给定显示文本的字符数，是否应该走虚拟化视图。
    static func shouldVirtualize(characterCount: Int, threshold: Int = virtualizationThreshold) -> Bool {
        characterCount > max(threshold, 0)
    }

    /// 同上，按文本本身判断。
    static func shouldVirtualize(text: String, threshold: Int = virtualizationThreshold) -> Bool {
        shouldVirtualize(characterCount: text.count, threshold: threshold)
    }
}
