import Foundation

/// 数据源解析错误（中文说明，直接可展示）。
public enum RunnerDataError: Error, LocalizedError, Equatable, Sendable {
    case emptyInput
    case tooLarge(bytes: Int, limit: Int)
    case tooManyRows(rows: Int, limit: Int)
    case tooManyColumns(columns: Int, limit: Int)
    case emptyHeader(column: Int)
    case duplicateHeader(name: String)
    case unterminatedQuote(record: Int)
    case rowColumnMismatch(row: Int, expected: Int, found: Int)
    case invalidUTF8
    case invalidJSON(message: String)
    case jsonRootNotArray
    case jsonItemNotObject(index: Int)

    public var errorDescription: String? {
        switch self {
        case .emptyInput:
            return "数据源是空的（CSV 至少需要一行表头）"
        case let .tooLarge(bytes, limit):
            return "数据源太大（\(bytes) 字节，上限 \(limit) 字节）"
        case let .tooManyRows(rows, limit):
            return "数据源行数太多（\(rows) 行，上限 \(limit) 行）"
        case let .tooManyColumns(columns, limit):
            return "数据源列数太多（\(columns) 列，上限 \(limit) 列）"
        case let .emptyHeader(column):
            return "CSV 表头第 \(column) 列是空的"
        case let .duplicateHeader(name):
            return "CSV 表头列名重复：\(name)"
        case let .unterminatedQuote(record):
            return "CSV 第 \(record) 条记录的引号没有闭合"
        case let .rowColumnMismatch(row, expected, found):
            return "CSV 第 \(row) 行数据有 \(found) 列，超过表头的 \(expected) 列"
        case .invalidUTF8:
            return "数据源不是合法的 UTF-8 文本"
        case let .invalidJSON(message):
            return "JSON 数据源解析失败：\(message)"
        case .jsonRootNotArray:
            return "JSON 数据源顶层必须是对象数组（每个对象一行）"
        case let .jsonItemNotObject(index):
            return "JSON 数据源第 \(index) 项不是对象"
        }
    }
}

/// 数据驱动用的行表：一组列名 + 若干行（每行 `列名 -> 字符串值`）。
///
/// 支持两种来源：
/// - **CSV**：首行是表头；支持引号字段（字段里可以有逗号 / 换行 / 转义的双引号 `""`）、
///   自动去 UTF-8 BOM、`\r\n` / `\n` / `\r` 换行、跳过空行；表头去首尾空白、列名不能为空或重复；
///   数据行字段多于表头报错，少于表头缺的列按空串补齐；字段值原样保留（不 trim）。
/// - **JSON**：顶层是对象数组，每个对象一行；列按字母序收集（`JSONSerialization` 字典无序，
///   排序保证列顺序确定）；值转字符串：字符串原样、数字（整数不带 `.0`）、布尔 `true` / `false`、
///   null → 空串、嵌套对象 / 数组 → 紧凑 JSON 文本；某行缺某列 → 空串。
///
/// 上限（防止误选大文件把内存吃满）：4 MB、2000 行、64 列。
/// 数据行里的值在运行时作为 override 变量注入（`{{列名}}`），优先级高于环境变量与初始 context，
/// 也高于 `RunnerConfiguration.overrides`。
public struct RunnerDataSource: Equatable, Sendable {
    public static let maxBytes = 4 * 1024 * 1024
    public static let maxRows = 2000
    public static let maxColumns = 64

    public let columns: [String]
    public let rows: [[String: String]]

    public init(columns: [String], rows: [[String: String]]) {
        self.columns = columns
        self.rows = rows
    }

    public var isEmpty: Bool { rows.isEmpty }
    public var rowCount: Int { rows.count }

    // MARK: - CSV

    /// 解析 CSV 文本（首行表头，之后每行是一条数据）。
    public static func parseCSV(_ text: String) throws -> RunnerDataSource {
        let byteCount = text.utf8.count
        if byteCount > maxBytes {
            throw RunnerDataError.tooLarge(bytes: byteCount, limit: maxBytes)
        }
        var characters = Array(text)
        if characters.first == "\u{FEFF}" {
            characters.removeFirst()
        }
        if characters.isEmpty {
            throw RunnerDataError.emptyInput
        }

        var records: [[String]] = []
        var record: [String] = []
        var field = ""
        var inQuotes = false
        var fieldHadQuote = false
        var recordHasContent = false
        var index = 0

        func finishField() {
            record.append(field)
            field = ""
            fieldHadQuote = false
        }

        func finishRecord() {
            if recordHasContent || fieldHadQuote || !field.isEmpty || !record.isEmpty {
                finishField()
                records.append(record)
            }
            record = []
            field = ""
            fieldHadQuote = false
            recordHasContent = false
        }

        while index < characters.count {
            let character = characters[index]
            if inQuotes {
                if character == "\"" {
                    if index + 1 < characters.count, characters[index + 1] == "\"" {
                        field.append("\"")
                        index += 2
                    } else {
                        inQuotes = false
                        index += 1
                    }
                } else {
                    field.append(character)
                    index += 1
                }
                continue
            }
            switch character {
            case "\"":
                if field.isEmpty && !fieldHadQuote {
                    inQuotes = true
                    fieldHadQuote = true
                    recordHasContent = true
                } else {
                    field.append(character)
                }
                index += 1
            case ",":
                finishField()
                recordHasContent = true
                index += 1
            case "\r", "\n", "\r\n":
                // Swift 的 Character 里 "\r\n" 是一个字形簇（单个 Character），所以这里直接 +1 就跨过整段换行。
                index += 1
                finishRecord()
            default:
                field.append(character)
                index += 1
            }
        }
        if inQuotes {
            throw RunnerDataError.unterminatedQuote(record: records.count + 1)
        }
        finishRecord()

        guard let rawHeader = records.first else {
            throw RunnerDataError.emptyInput
        }
        let columns = rawHeader.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if columns.count > maxColumns {
            throw RunnerDataError.tooManyColumns(columns: columns.count, limit: maxColumns)
        }
        var seen = Set<String>()
        for (offset, name) in columns.enumerated() {
            if name.isEmpty {
                throw RunnerDataError.emptyHeader(column: offset + 1)
            }
            if !seen.insert(name).inserted {
                throw RunnerDataError.duplicateHeader(name: name)
            }
        }

        let dataRecords = Array(records.dropFirst())
        if dataRecords.count > maxRows {
            throw RunnerDataError.tooManyRows(rows: dataRecords.count, limit: maxRows)
        }
        var rows: [[String: String]] = []
        rows.reserveCapacity(dataRecords.count)
        for (offset, values) in dataRecords.enumerated() {
            if values.count > columns.count {
                throw RunnerDataError.rowColumnMismatch(row: offset + 1, expected: columns.count, found: values.count)
            }
            var row: [String: String] = [:]
            for (columnIndex, column) in columns.enumerated() {
                row[column] = columnIndex < values.count ? values[columnIndex] : ""
            }
            rows.append(row)
        }
        return RunnerDataSource(columns: columns, rows: rows)
    }

    /// 从 UTF-8 字节解析 CSV（非 UTF-8 报错）。
    public static func parseCSV(data: Data) throws -> RunnerDataSource {
        guard let text = String(data: data, encoding: .utf8) else {
            throw RunnerDataError.invalidUTF8
        }
        return try parseCSV(text)
    }

    // MARK: - JSON

    /// 解析 JSON 数据源：顶层是对象数组。
    public static func parseJSON(_ data: Data) throws -> RunnerDataSource {
        if data.count > maxBytes {
            throw RunnerDataError.tooLarge(bytes: data.count, limit: maxBytes)
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw RunnerDataError.invalidJSON(message: error.localizedDescription)
        }
        guard let array = object as? [Any] else {
            throw RunnerDataError.jsonRootNotArray
        }
        if array.count > maxRows {
            throw RunnerDataError.tooManyRows(rows: array.count, limit: maxRows)
        }
        var keySet = Set<String>()
        for (offset, item) in array.enumerated() {
            guard let dictionary = item as? [String: Any] else {
                throw RunnerDataError.jsonItemNotObject(index: offset + 1)
            }
            for key in dictionary.keys {
                keySet.insert(key)
            }
        }
        let columns = keySet.sorted()
        if columns.count > maxColumns {
            throw RunnerDataError.tooManyColumns(columns: columns.count, limit: maxColumns)
        }
        var rows: [[String: String]] = []
        rows.reserveCapacity(array.count)
        for item in array {
            let dictionary = item as? [String: Any] ?? [:]
            var row: [String: String] = [:]
            for column in columns {
                row[column] = try stringValue(from: dictionary[column] ?? NSNull())
            }
            rows.append(row)
        }
        return RunnerDataSource(columns: columns, rows: rows)
    }

    /// 从 JSON 文本解析。
    public static func parseJSON(_ text: String) throws -> RunnerDataSource {
        guard let data = text.data(using: .utf8) else {
            throw RunnerDataError.invalidUTF8
        }
        return try parseJSON(data)
    }

    /// JSON 值 → 数据源字符串。
    static func stringValue(from value: Any) throws -> String {
        switch value {
        case is NSNull:
            return ""
        case let string as String:
            return string
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            let double = number.doubleValue
            if double.isFinite {
                let integer = number.int64Value
                if Double(integer) == double {
                    return String(integer)
                }
            }
            return String(double)
        case is [Any], is [String: Any]:
            if JSONSerialization.isValidJSONObject(value),
               let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]),
               let text = String(data: data, encoding: .utf8) {
                return text
            }
            return ""
        default:
            return String(describing: value)
        }
    }
}
