import Foundation

/// 行首偏移表（UTF-16 码元，升序，第一个恒为 0）：行号尺用它把「第几行」换算成文本偏移。
///
/// 支持按一次编辑**增量更新**（`apply(_:to:)`）：只重扫「被改的那一行到下一个换行边界」那一小段，
/// 后面的行首整体平移 delta——不再每次按键都 `lineRange(for:)` 扫全文（O(全文) → 摊还 O(编辑处 + 行数)）。
/// 审计 Q7 / `docs/MEMORY.md` §3.3 T3、§6.2 H3。
///
/// 换行语义与 `NSString.lineRange(for:)` 对齐：LF、CR、CRLF（一个换行）、NEL(U+0085)、LS(U+2028)、PS(U+2029)。
/// 行首不收「文本末尾之后」的位置（结尾的换行不额外产出一个空行，和全量扫一致）。
struct LineStartIndex: Equatable {
    /// 每一行的起始 UTF-16 偏移（升序，第一个是 0）。
    private(set) var starts: [Int] = [0]
    /// 建立这个索引时的文本长度（用来发现「根本不是一次编辑」的调用，退化成全量重算）。
    private(set) var textLength: Int = 0

    init() {}

    init(text: String) {
        rebuild(text)
    }

    var lineCount: Int { starts.count }

    /// 一次文本编辑：旧文本 `[location, location + oldLength)` 被替换成新文本
    /// `[location, location + newLength)`（`newLength - oldLength` 就是文本长度的变化量）。
    struct Edit: Equatable {
        var location: Int
        var oldLength: Int
        var newLength: Int

        init(location: Int, oldLength: Int, newLength: Int) {
            self.location = location
            self.oldLength = oldLength
            self.newLength = newLength
        }
    }

    // MARK: - 全量

    /// 全量重建（文本整体被替换 / 换文档）。
    mutating func rebuild(_ text: String) {
        rebuild(text as NSString)
    }

    mutating func rebuild(_ text: NSString) {
        starts = Self.lineStarts(in: text)
        textLength = text.length
    }

    /// 全量扫行首（参考实现；增量更新结果必须与它一致）。
    static func lineStarts(in text: NSString) -> [Int] {
        var starts = [0]
        var location = 0
        let length = text.length
        while location < length {
            let lineEnd = NSMaxRange(text.lineRange(for: NSRange(location: location, length: 0)))
            if lineEnd < length { starts.append(lineEnd) }
            location = lineEnd
        }
        return starts
    }

    // MARK: - 增量

    /// 增量更新：`text` 是**编辑后**的文本。索引和这次编辑对不上时（长度不守恒 / 范围越界）自动全量重建。
    mutating func apply(_ edit: Edit, to text: NSString) {
        let newLength = text.length
        let delta = edit.newLength - edit.oldLength
        guard edit.location >= 0, edit.oldLength >= 0, edit.newLength >= 0,
              edit.location + edit.oldLength <= textLength,
              textLength + delta == newLength else {
            rebuild(text)
            return
        }

        // 锚点：编辑位置前一个字符（`location == 0` 就是开头）。
        // 往回多看一个字符，是为了处理「编辑把 CR/LF 拼成了 CRLF（或拆开）」这类跨边界合并：
        // 被保留前缀里最后一个行首前面的换行符本身可能因为 edits 改变含义，所以从它所在的行的行首重扫。
        let anchor = max(0, edit.location - 1)
        var keepEnd = 1
        while keepEnd < starts.count, starts[keepEnd] <= anchor { keepEnd += 1 }
        let rescanStart = starts[keepEnd - 1]

        // 平移边界：第一个严格大于「被替换区间终点」的旧行首。它前面的换行符不在被替换区间里，
        // 所以这个行首在新文本里依然成立，只需整体平移 delta。
        let editEndOld = edit.location + edit.oldLength
        let boundaryIndex = starts[keepEnd...].firstIndex { $0 > editEndOld }
        let oldBoundary = boundaryIndex.map { starts[$0] }
        let limit = oldBoundary.map { $0 + delta } ?? newLength

        var result = Array(starts[0..<keepEnd])
        var i = rescanStart
        while i < limit {
            let unit = text.character(at: i)
            var breakLength = 0
            if unit == 0x0A { // LF
                breakLength = 1
            } else if unit == 0x0D { // CR（后面跟 LF 时算一个换行）
                breakLength = (i + 1 < newLength && text.character(at: i + 1) == 0x0A) ? 2 : 1
            } else if unit == 0x85 || unit == 0x2028 || unit == 0x2029 { // NEL / LS / PS
                breakLength = 1
            }
            guard breakLength > 0 else {
                i += 1
                continue
            }
            let next = i + breakLength
            // 只收 rescan 段里的行首；`limit` 处的那一个由平移后的后缀给出，`newLength` 处的不算一行。
            if next < limit, next > rescanStart {
                result.append(next)
            }
            i = next
        }
        if let boundaryIndex {
            for index in boundaryIndex..<starts.count {
                let shifted = starts[index] + delta
                if shifted < limit { continue }
                result.append(shifted)
            }
        }
        starts = result
        textLength = newLength
    }

    /// 偏移 `location` 所在的行号（0-based；二分找「起点 <= location」的最后一行）。
    func lineIndex(at location: Int) -> Int {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= location {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return low
    }
}
