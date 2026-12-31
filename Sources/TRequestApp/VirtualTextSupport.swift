import Foundation

/// 响应文本「按可见行虚拟化」渲染的常量（见 `VirtualTextDocument` / `VirtualResponseTextView`）。
enum VirtualTextLimits {
    /// 一条显示行最多这么多列（等宽列；CJK / 全角字符按 2 列）。
    ///
    /// 超宽的逻辑行（例如 200 KB 紧凑 JSON 是单行 195,894 字符）按这个列数折成多条固定高度的显示行，
    /// 这样每条显示行都只是一段 ≤ 120 列（≤ 480 字节）的短文本，视图只创建可见那几十行，
    /// 不用把整行交给一个几百万像素宽的 `NSTextField`，也不需要随窗口宽度重建行索引。
    static let maxColumns = 120
    /// 建行索引时顺序读文件的块大小（堆上只留一块缓冲，不驻留整份文本）。
    static let readChunkSize = 64 * 1024
    /// 单次构建布局最多缓存多少条显示行（保护上限：大约 200,000 字符 ÷ 每行 ≥ 1 字符 → 远小于此值；
    /// 只给异常输入兜底）。超过时提前停止建索引（不崩）。
    static let maxRows = 400_000
}

/// 一条显示行（逻辑行的一段）：虚拟化视图按它从磁盘 `pread` 出这一行的文字。
struct VirtualTextRow: Equatable {
    /// 1-based 逻辑行号（行号栏显示它；同一逻辑行的续行也记同一个号）。
    let lineNumber: Int
    /// 是否是逻辑行的第一段（续行在行号栏留空）。
    let isLineStart: Bool
    /// 在显示文本文件里的字节偏移 / 字节长度（不含换行符）。
    let byteOffset: Int
    let byteLength: Int
    /// 这一段占的显示列数（CJK 按 2）。
    let columns: Int
}

/// 显示文本文件的行/列索引（**只记字节偏移，不保存文本**）。
///
/// 构建方式：分块顺序读文件（默认 64 KB 一块），按 UTF-8 解码出每个标量算显示列宽，写入行偏移表；
/// 换行语义：LF、CRLF（一个换行）、单个 CR；文本末尾的换行不额外产出一个空行（和 `LineStartIndex` 一致）。
/// 构建期间堆上最多一块读缓冲 + 当前行的若干字节，不把整份文本读成 `String`。
struct VirtualTextLayout: Equatable {
    let rows: [VirtualTextRow]
    /// 逻辑行数（空文本为 0）。
    let lineCount: Int
    /// 最宽一行的列数（≤ `maxColumns`，单个宽字符允许超过）。
    let maxRowColumns: Int
    let maxColumns: Int
    /// 被索引的文本文件字节数。
    let fileByteCount: Int
    /// 是否因为达到 `VirtualTextLimits.maxRows` 提前截断了行索引（异常超长输入兜底）。
    let isTruncated: Bool

    var rowCount: Int { rows.count }
    var isEmpty: Bool { rows.isEmpty }

    /// 扫描文件建布局（分块读，不把整份文本读成 `String`；堆上只留一块读缓冲 + 行索引）。
    static func build(
        fileURL: URL,
        maxColumns: Int = VirtualTextLimits.maxColumns,
        readChunkSize: Int = VirtualTextLimits.readChunkSize
    ) throws -> VirtualTextLayout {
        let chunkSize = max(4, readChunkSize)
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var builder = Builder(maxColumns: max(1, maxColumns))
        while true {
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }
            builder.feed(Array(chunk), isEOF: false)
            if builder.isTruncated { break }
        }
        builder.finish()
        return builder.layout(fileByteCount: Int(handle.offsetInFile))
    }

    /// 从字节数组构建（单测可直接喂字节 / 用很小的 `readChunkSize` 验证跨块边界）。
    static func build(
        bytes: [UInt8],
        maxColumns: Int = VirtualTextLimits.maxColumns,
        readChunkSize: Int = VirtualTextLimits.readChunkSize
    ) -> VirtualTextLayout {
        let chunkSize = max(4, readChunkSize)
        var builder = Builder(maxColumns: max(1, maxColumns))
        var index = 0
        while index < bytes.count, !builder.isTruncated {
            let end = min(index + chunkSize, bytes.count)
            builder.feed(Array(bytes[index..<end]), isEOF: false)
            index = end
        }
        builder.finish()
        return builder.layout(fileByteCount: bytes.count)
    }

    /// 增量构建器：每块字节喂进来，跨块的多字节 UTF-8 序列由 `carry` 接上。
    private struct Builder {
        let maxColumns: Int
        var rows: [VirtualTextRow] = []
        var maxRowColumns = 0
        var lineNumber = 1
        var rowStart = 0
        var rowByteLength = 0
        var rowColumns = 0
        var currentIsLineStart = true
        var skipLF = false
        var isTruncated = false
        /// 上一块末尾不完整的多字节序列（≤ 3 字节，连同它在文件里的起始偏移）。
        var carry: [UInt8] = []
        var carryOffset = 0
        /// 已喂进来的总字节数（= 下一块首字节在文件里的偏移）。
        var fedBytes = 0

        init(maxColumns: Int) {
            self.maxColumns = maxColumns
        }

        mutating func feed(_ chunk: [UInt8], isEOF: Bool) {
            guard !isTruncated else { return }
            var buffer: [UInt8]
            var baseOffset: Int
            if carry.isEmpty {
                buffer = chunk
                baseOffset = fedBytes
            } else {
                buffer = carry
                buffer.append(contentsOf: chunk)
                baseOffset = carryOffset
            }
            fedBytes += chunk.count
            carry.removeAll(keepingCapacity: true)
            var index = 0
            let total = buffer.count
            while index < total && !isTruncated {
                let lead = buffer[index]
                let need = VirtualTextLayout.utf8SequenceLength(lead: lead)
                if need == 0 {
                    processScalar(value: 0xFFFD, byteLength: 1, at: baseOffset + index)
                    index += 1
                    continue
                }
                if index + need > total {
                    if isEOF {
                        processScalar(value: 0xFFFD, byteLength: 1, at: baseOffset + index)
                        index += 1
                        continue
                    }
                    // 不完整序列留给下一块。
                    if need > 4 || total - index > 4 {
                        processScalar(value: 0xFFFD, byteLength: 1, at: baseOffset + index)
                        index += 1
                        continue
                    }
                    break
                }
                var valid = true
                var value: UInt32 = 0
                if need == 1 {
                    value = UInt32(lead)
                } else {
                    value = UInt32(lead & (need == 2 ? 0x1F : need == 3 ? 0x0F : 0x07))
                    for offset in 1..<need {
                        let byte = buffer[index + offset]
                        if byte & 0xC0 != 0x80 {
                            valid = false
                            break
                        }
                        value = (value << 6) | UInt32(byte & 0x3F)
                    }
                    if valid {
                        if need == 2, value < 0x80 { valid = false }
                        if need == 3, value < 0x800 { valid = false }
                        if need == 4, value < 0x10000 { valid = false }
                        if value > 0x10FFFF || (value >= 0xD800 && value <= 0xDFFF) { valid = false }
                    }
                }
                if valid {
                    processScalar(value: value, byteLength: need, at: baseOffset + index)
                    index += need
                } else {
                    processScalar(value: 0xFFFD, byteLength: 1, at: baseOffset + index)
                    index += 1
                }
            }
            if index < total {
                carry = Array(buffer[index...])
                carryOffset = baseOffset + index
            }
        }

        mutating func finish() {
            if !carry.isEmpty {
                // 文件以不完整的多字节序列结尾：逐字节按替换字符处理。
                for offset in 0..<carry.count {
                    processScalar(value: 0xFFFD, byteLength: 1, at: carryOffset + offset)
                }
                carry.removeAll()
            }
            if !isTruncated, rowByteLength > 0 || rowColumns > 0 {
                emitRow()
            }
        }

        func layout(fileByteCount: Int) -> VirtualTextLayout {
            VirtualTextLayout(
                rows: rows,
                lineCount: rows.last?.lineNumber ?? 0,
                maxRowColumns: maxRowColumns,
                maxColumns: maxColumns,
                fileByteCount: fileByteCount,
                isTruncated: isTruncated
            )
        }

        private mutating func emitRow() {
            rows.append(VirtualTextRow(
                lineNumber: lineNumber,
                isLineStart: currentIsLineStart,
                byteOffset: rowStart,
                byteLength: rowByteLength,
                columns: rowColumns
            ))
            if rowColumns > maxRowColumns { maxRowColumns = rowColumns }
            rowByteLength = 0
            rowColumns = 0
            if rows.count >= VirtualTextLimits.maxRows { isTruncated = true }
        }

        private mutating func processScalar(value: UInt32, byteLength: Int, at offset: Int) {
            if skipLF {
                skipLF = false
                if value == 0x0A {
                    // CRLF 里的 LF：已被前一个 CR 当作同一个换行吃掉，只把下一行起点挪到 LF 之后。
                    rowStart = offset + byteLength
                    return
                }
            }
            if value == 0x0A || value == 0x0D {
                emitRow()
                lineNumber += 1
                rowStart = offset + byteLength
                currentIsLineStart = true
                if value == 0x0D { skipLF = true }
                return
            }
            let width = VirtualTextLayout.displayColumns(of: value)
            if rowColumns + width > maxColumns, rowColumns > 0 {
                emitRow()
                currentIsLineStart = false
                rowStart = offset
            }
            rowByteLength += byteLength
            rowColumns += width
        }
    }

    /// UTF-8 首字节对应的序列长度；非法首字节返回 0。
    static func utf8SequenceLength(lead: UInt8) -> Int {
        switch lead {
        case 0x00...0x7F: return 1
        case 0xC2...0xDF: return 2
        case 0xE0...0xEF: return 3
        case 0xF0...0xF4: return 4
        default: return 0
        }
    }

    /// 一个 Unicode 标量在等宽字体里占的列数（CJK / 全角 / emoji 2 列；组合字符 0 列；其余 1 列）。
    static func displayColumns(of scalarValue: UInt32) -> Int {
        switch scalarValue {
        case 0x0300...0x036F, 0x200B...0x200F, 0xFE00...0xFE0F:
            return 0
        case 0x1100...0x115F,
             0x2E80...0x303E, 0x3041...0x33FF,
             0x3400...0x4DBF, 0x4E00...0x9FFF,
             0xA000...0xA4CF, 0xAC00...0xD7A3,
             0xF900...0xFAFF, 0xFE30...0xFE4F,
             0xFF00...0xFF60, 0xFFE0...0xFFE6,
             0x1F300...0x1FAFF, 0x20000...0x3FFFD:
            return 2
        default:
            return 1
        }
    }
}

/// 按可见行读取显示文本文件的文档对象（虚拟化视图用）。
///
/// - 打开时只建行/列索引（`VirtualTextLayout`），不把文本读进内存；
/// - `row(at:)` 用 POSIX `pread` 只读那一行那几十个字节并解码成 `String`（每次一个可见行）；
/// - `allText()` / `text(forSelectedRows:)` 只在「复制全部 / 复制选中行」时读需要的内容；
/// - 持有只读 fd，`deinit`（或 `close()`）关闭；索引和读缓冲都可随时释放。
final class VirtualTextDocument {
    let fileURL: URL
    let layout: VirtualTextLayout
    /// 已读取的总字节数（单测断言「按行读、不读全文」用）。
    private(set) var bytesRead: Int = 0
    private var fileDescriptor: Int32
    private let lock = NSLock()

    enum DocumentError: Error {
        case cannotOpen(URL)
    }

    init(
        fileURL: URL,
        maxColumns: Int = VirtualTextLimits.maxColumns,
        readChunkSize: Int = VirtualTextLimits.readChunkSize
    ) throws {
        self.fileURL = fileURL
        self.layout = try VirtualTextLayout.build(fileURL: fileURL, maxColumns: maxColumns, readChunkSize: readChunkSize)
        let descriptor = open(fileURL.path, O_RDONLY)
        guard descriptor >= 0 else { throw DocumentError.cannotOpen(fileURL) }
        self.fileDescriptor = descriptor
    }

    deinit {
        close()
    }

    var rowCount: Int { layout.rowCount }
    var lineCount: Int { layout.lineCount }
    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fileDescriptor < 0
    }

    /// 关闭底层文件描述符（幂等；对象释放时也会调）。
    func close() {
        lock.lock()
        let descriptor = fileDescriptor
        fileDescriptor = -1
        lock.unlock()
        if descriptor >= 0 { Darwin.close(descriptor) }
    }

    /// 读一条显示行的文字（只 `pread` 这一行 ≤ `maxColumns` 列对应的字节）。
    func row(at index: Int) -> String {
        guard index >= 0, index < layout.rows.count else { return "" }
        let row = layout.rows[index]
        guard row.byteLength > 0 else { return "" }
        return String(decoding: preadBytes(offset: row.byteOffset, length: row.byteLength), as: UTF8.self)
    }

    /// 整份显示文本（复制全部 / 测试对比用；一次性读入内存，读完由调用方释放）。
    /// `characterLimit` 给定时最多返回前这么多字符（按 UTF-8 ≤ 4 字节/字符 只读需要的字节）。
    func allText(characterLimit: Int? = nil) -> String {
        let wantedBytes: Int
        if let characterLimit {
            guard characterLimit > 0 else { return "" }
            wantedBytes = min(layout.fileByteCount, characterLimit * 4)
        } else {
            wantedBytes = layout.fileByteCount
        }
        guard wantedBytes > 0 else { return "" }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(min(wantedBytes, 1 << 20))
        var offset = 0
        let chunk = VirtualTextLimits.readChunkSize
        while offset < wantedBytes {
            let length = min(chunk, wantedBytes - offset)
            let part = preadBytes(offset: offset, length: length)
            if part.isEmpty { break }
            bytes.append(contentsOf: part)
            offset += part.count
        }
        let decoded = String(decoding: bytes, as: UTF8.self)
        if let characterLimit {
            return String(decoded.prefix(characterLimit))
        }
        return decoded
    }

    /// 选中的显示行按顺序拼成文本（每条显示行之间一个换行；逻辑行的续行是独立显示行）。
    func text(forSelectedRows selection: IndexSet) -> String {
        guard !selection.isEmpty else { return "" }
        var parts: [String] = []
        parts.reserveCapacity(selection.count)
        for index in selection where index >= 0 && index < rowCount {
            parts.append(row(at: index))
        }
        return parts.joined(separator: "\n")
    }

    // MARK: - 内部

    private func preadBytes(offset: Int, length: Int) -> [UInt8] {
        guard length > 0 else { return [] }
        lock.lock()
        let descriptor = fileDescriptor
        lock.unlock()
        guard descriptor >= 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: length)
        var readTotal = 0
        while readTotal < length {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.pread(descriptor, base.advanced(by: readTotal), length - readTotal, off_t(offset + readTotal))
            }
            if count <= 0 { break }
            readTotal += count
        }
        if readTotal < length { buffer.removeLast(length - readTotal) }
        lock.lock()
        bytesRead += readTotal
        lock.unlock()
        return buffer
    }
}

/// 虚拟视口几何（纯计算，单测覆盖）：固定行高的列表里，「滚动偏移 / 视口高度 ↔ 可见行范围」。
enum VirtualTextGeometry {
    /// 滚动偏移 `scrollOffset`、视口高 `viewportHeight`、固定行高 `rowHeight` 时可见的行范围
    /// （上下各多含 `overscan` 行缓冲）。
    static func visibleRows(
        scrollOffset: Double,
        viewportHeight: Double,
        rowHeight: Double,
        rowCount: Int,
        overscan: Int = 2
    ) -> Range<Int> {
        guard rowCount > 0, rowHeight > 0, viewportHeight > 0 else { return 0..<0 }
        let clampedOffset = max(0, scrollOffset)
        let first = min(Int((clampedOffset / rowHeight).rounded(.down)), rowCount - 1)
        let visibleCount = Int((viewportHeight / rowHeight).rounded(.up)) + 1
        let start = max(0, first - max(0, overscan))
        let end = min(rowCount, first + visibleCount + max(0, overscan))
        return start < end ? start..<end : 0..<0
    }

    /// 视口能完整放下的行数（PageUp / PageDown 翻页步长）。
    static func pageRows(viewportHeight: Double, rowHeight: Double) -> Int {
        guard rowHeight > 0, viewportHeight > 0 else { return 1 }
        return max(1, Int((viewportHeight / rowHeight).rounded(.down)))
    }

    /// 第 `row` 行顶部对应的内容 y。
    static func offset(ofRow row: Int, rowHeight: Double) -> Double {
        Double(max(0, row)) * max(0, rowHeight)
    }

    /// 内容总高度。
    static func contentHeight(rowCount: Int, rowHeight: Double) -> Double {
        Double(max(0, rowCount)) * max(0, rowHeight)
    }

    /// 最大滚动偏移（内容高度 - 视口高度，不小于 0）。
    static func maxScrollOffset(rowCount: Int, rowHeight: Double, viewportHeight: Double) -> Double {
        max(0, contentHeight(rowCount: rowCount, rowHeight: rowHeight) - max(0, viewportHeight))
    }
}
