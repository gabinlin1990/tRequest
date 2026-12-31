import Foundation

/// 零依赖的行级 diff（LCS）：不调用 `diff` / `git`，纯 Swift。
///
/// - 先去掉公共前后缀，再对中间段做 LCS（`(n+1)*(m+1)` 个 `Int32` 单元）；
///   中间段乘积超过 `maxLCSCells`（默认 1,000,000）时退化成「旧行全删 + 新行全加」，保证内存与耗时上界；
/// - 输出行数超过 `maxLines`（默认 4000）时截断并标 `truncated = true`（`added` / `removed` 仍按完整结果统计）。
public enum VersionLineDiff {
    public static let defaultMaxLines = 4000
    public static let maxLCSCells = 1_000_000

    public struct Result: Equatable, Sendable {
        public var lines: [VersionDiffLine]
        public var truncated: Bool
        public var addedLineCount: Int
        public var removedLineCount: Int
    }

    /// 按 `\n` 拆行；空文本 = 0 行；末尾换行不产生额外空行（与 `git diff` 的行数口径一致）。
    public static func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    public static func diff(oldText: String, newText: String, maxLines: Int = defaultMaxLines) -> Result {
        let old = splitLines(oldText)
        let new = splitLines(newText)

        var prefix = 0
        let prefixLimit = min(old.count, new.count)
        while prefix < prefixLimit, old[prefix] == new[prefix] { prefix += 1 }

        var suffix = 0
        let suffixLimit = min(old.count - prefix, new.count - prefix)
        while suffix < suffixLimit, old[old.count - 1 - suffix] == new[new.count - 1 - suffix] {
            suffix += 1
        }

        let oldMidStart = prefix
        let oldMidEnd = old.count - suffix
        let newMidStart = prefix
        let newMidEnd = new.count - suffix

        var output: [VersionDiffLine] = []
        output.reserveCapacity(old.count + new.count)

        for index in 0..<prefix {
            output.append(VersionDiffLine(kind: .context, text: old[index], oldLineNumber: index + 1, newLineNumber: index + 1))
        }

        var added = 0
        var removed = 0
        let middle = middleOps(
            old: old, oldRange: oldMidStart..<oldMidEnd,
            new: new, newRange: newMidStart..<newMidEnd
        )
        var oldLine = oldMidStart + 1
        var newLine = newMidStart + 1
        for op in middle {
            switch op {
            case .keep(let oldIndex, _):
                output.append(VersionDiffLine(kind: .context, text: old[oldIndex], oldLineNumber: oldLine, newLineNumber: newLine))
                oldLine += 1
                newLine += 1
            case .delete(let oldIndex):
                output.append(VersionDiffLine(kind: .deletion, text: old[oldIndex], oldLineNumber: oldLine, newLineNumber: nil))
                oldLine += 1
                removed += 1
            case .insert(let newIndex):
                output.append(VersionDiffLine(kind: .addition, text: new[newIndex], oldLineNumber: nil, newLineNumber: newLine))
                newLine += 1
                added += 1
            }
        }

        for offset in 0..<suffix {
            let oldIndex = oldMidEnd + offset
            let newIndex = newMidEnd + offset
            output.append(VersionDiffLine(kind: .context, text: old[oldIndex], oldLineNumber: oldIndex + 1, newLineNumber: newIndex + 1))
        }

        var truncated = false
        if maxLines > 0, output.count > maxLines {
            output = Array(output.prefix(maxLines))
            truncated = true
        }
        return Result(lines: output, truncated: truncated, addedLineCount: added, removedLineCount: removed)
    }

    private enum Op {
        case keep(oldIndex: Int, newIndex: Int)
        case delete(oldIndex: Int)
        case insert(newIndex: Int)
    }

    private static func middleOps(
        old: [String],
        oldRange: Range<Int>,
        new: [String],
        newRange: Range<Int>
    ) -> [Op] {
        let n = oldRange.count
        let m = newRange.count
        if n == 0 && m == 0 { return [] }
        if n == 0 { return newRange.map { .insert(newIndex: $0) } }
        if m == 0 { return oldRange.map { .delete(oldIndex: $0) } }
        if n * m > maxLCSCells {
            return oldRange.map { .delete(oldIndex: $0) } + newRange.map { .insert(newIndex: $0) }
        }

        let columns = m + 1
        var table = [Int32](repeating: 0, count: (n + 1) * columns)
        var i = n - 1
        while i >= 0 {
            var j = m - 1
            while j >= 0 {
                let oldText = old[oldRange.lowerBound + i]
                let newText = new[newRange.lowerBound + j]
                let cell = i * columns + j
                if oldText == newText {
                    table[cell] = table[(i + 1) * columns + (j + 1)] + 1
                } else {
                    let down = table[(i + 1) * columns + j]
                    let right = table[i * columns + (j + 1)]
                    table[cell] = max(down, right)
                }
                j -= 1
            }
            i -= 1
        }

        var ops: [Op] = []
        ops.reserveCapacity(n + m)
        var oi = 0
        var nj = 0
        while oi < n, nj < m {
            if old[oldRange.lowerBound + oi] == new[newRange.lowerBound + nj] {
                ops.append(.keep(oldIndex: oldRange.lowerBound + oi, newIndex: newRange.lowerBound + nj))
                oi += 1
                nj += 1
            } else if table[(oi + 1) * columns + nj] >= table[oi * columns + (nj + 1)] {
                ops.append(.delete(oldIndex: oldRange.lowerBound + oi))
                oi += 1
            } else {
                ops.append(.insert(newIndex: newRange.lowerBound + nj))
                nj += 1
            }
        }
        while oi < n {
            ops.append(.delete(oldIndex: oldRange.lowerBound + oi))
            oi += 1
        }
        while nj < m {
            ops.append(.insert(newIndex: newRange.lowerBound + nj))
            nj += 1
        }
        return ops
    }
}
