import Foundation

/// GraphQL 响应的 `errors[].path` 片段：字段名（字符串）或数组下标（整数）。
public enum GraphQLPathSegment: Hashable, Sendable, CustomStringConvertible {
    case key(String)
    case index(Int)

    public var description: String {
        switch self {
        case .key(let name): return name
        case .index(let index): return String(index)
        }
    }
}

/// GraphQL 响应的 `errors[].locations[]`（1-based 行列）。
public struct GraphQLErrorLocation: Hashable, Sendable {
    public var line: Int
    public var column: Int

    public init(line: Int, column: Int) {
        self.line = line
        self.column = column
    }
}

/// GraphQL 响应 `errors` 数组里的一条（只取 message / locations / path，`extensions` 等未知字段忽略）。
public struct GraphQLError: Hashable, Sendable {
    public var message: String
    public var locations: [GraphQLErrorLocation]
    public var path: [GraphQLPathSegment]

    public init(message: String, locations: [GraphQLErrorLocation] = [], path: [GraphQLPathSegment] = []) {
        self.message = message
        self.locations = locations
        self.path = path
    }
}

/// GraphQL over HTTP 响应的结构化视图（HTTP 响应本身仍是普通 `HTTPResponse`，流式落盘 / 预览照旧）。
///
/// GraphQL 常见形态是 HTTP 200 + `{"data": ..., "errors": [...]}`：
/// - `dataJSON`：`data` 值的紧凑 JSON 文本（去掉键顺序以外的空白，数字 / 字符串按解析结果重写）；`data` 缺失或为
///   `null` 时为 nil（`data: null` + `errors` 是 GraphQL 的典型错误响应）；
/// - `errors`：`errors` 数组（每条取 message / locations / path；非对象条目跳过）；
/// - `parseError`：响应不是合法 JSON / 顶层不是对象 / 空响应体时的说明（不崩，界面可据此当普通文本展示）；
/// - `hasData` / `hasErrors` / `isSuccess`：给界面画错误条用。
public struct GraphQLResponse: Equatable, Sendable {
    public var dataJSON: String?
    public var errors: [GraphQLError]
    public var parseError: String?

    public init(dataJSON: String? = nil, errors: [GraphQLError] = [], parseError: String? = nil) {
        self.dataJSON = dataJSON
        self.errors = errors
        self.parseError = parseError
    }

    /// 有非 null 的 `data`。
    public var hasData: Bool { dataJSON != nil }
    /// `errors` 非空。
    public var hasErrors: Bool { !errors.isEmpty }
    /// 合法 GraphQL 响应对象、有 data 且没有 errors。
    public var isSuccess: Bool { parseError == nil && hasData && !hasErrors }
}

/// 从 HTTP 响应文本 / 字节解析 `GraphQLResponse`（纯函数、容错、不抛错）。
public enum GraphQLResponseParser {

    /// 解析响应文本（非 UTF-8 字节按 UTF-8 替换解码，不崩）。
    public static func parse(jsonText: String) -> GraphQLResponse {
        parse(data: Data(jsonText.utf8))
    }

    /// 解析响应体字节。
    public static func parse(data: Data) -> GraphQLResponse {
        guard !data.isEmpty else {
            return GraphQLResponse(parseError: "响应体为空")
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            return GraphQLResponse(parseError: "响应不是合法 JSON（\(error.localizedDescription)）")
        }
        guard let dictionary = object as? [String: Any] else {
            return GraphQLResponse(parseError: "响应 JSON 顶层不是对象")
        }

        var dataJSON: String?
        if let rawData = dictionary["data"], !(rawData is NSNull) {
            if let encoded = try? JSONSerialization.data(
                withJSONObject: rawData,
                options: [.fragmentsAllowed, .withoutEscapingSlashes]
            ), let text = String(data: encoded, encoding: .utf8) {
                dataJSON = text
            }
        }

        var errors: [GraphQLError] = []
        if let rawErrors = dictionary["errors"] as? [Any] {
            for entry in rawErrors {
                guard let item = entry as? [String: Any] else { continue }
                let message = (item["message"] as? String) ?? ""
                var locations: [GraphQLErrorLocation] = []
                if let rawLocations = item["locations"] as? [Any] {
                    for rawLocation in rawLocations {
                        guard let location = rawLocation as? [String: Any] else { continue }
                        let line = (location["line"] as? NSNumber)?.intValue ?? 0
                        let column = (location["column"] as? NSNumber)?.intValue ?? 0
                        locations.append(GraphQLErrorLocation(line: line, column: column))
                    }
                }
                var path: [GraphQLPathSegment] = []
                if let rawPath = item["path"] as? [Any] {
                    for segment in rawPath {
                        if let key = segment as? String {
                            path.append(.key(key))
                        } else if let number = segment as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                            path.append(.index(number.intValue))
                        }
                    }
                }
                errors.append(GraphQLError(message: message, locations: locations, path: path))
            }
        }

        return GraphQLResponse(dataJSON: dataJSON, errors: errors)
    }
}
