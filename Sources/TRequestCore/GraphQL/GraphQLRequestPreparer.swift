import Foundation

/// GraphQL 请求准备阶段的错误（非法 variables JSON 等）。
public enum GraphQLPreparationError: Error, Equatable, Sendable, LocalizedError {
    /// `variables` 解析完 `{{var}}` 后不是合法 JSON（带第一处错误说明与行列，1-based）。
    case invalidVariablesJSON(message: String, line: Int?, column: Int?)
    /// `variables` 模板本身是合法 JSON，但 `{{var}}` 替换后不再是合法 JSON
    /// （多半是变量值里的引号 / 反斜杠 / 换行没转义）。提示比 `invalidVariablesJSON` 更具体。
    case invalidVariablesJSONAfterVariables(message: String, line: Int?, column: Int?)
    /// `variables` 是合法 JSON 但顶层不是对象（GraphQL over HTTP 要求 variables 是对象）。
    case variablesNotObject

    public var errorDescription: String? {
        switch self {
        case .invalidVariablesJSON(let message, let line, let column):
            if let line, let column {
                return "GraphQL variables 不是合法 JSON（第 \(line) 行第 \(column) 列：\(message)）"
            }
            return "GraphQL variables 不是合法 JSON（\(message)）"
        case .invalidVariablesJSONAfterVariables(let message, let line, let column):
            let location: String
            if let line, let column {
                location = "（第 \(line) 行第 \(column) 列：\(message)）"
            } else {
                location = "（\(message)）"
            }
            return "GraphQL variables 替换 {{变量}} 后不是合法 JSON\(location)：原模板本身合法，"
                + "通常是变量值里的引号、反斜杠或换行没转义——请转义变量值（\\\" / \\\\ / \\n），或把值当 JSON 字面量写进 variables"
        case .variablesNotObject:
            return "GraphQL variables 必须是 JSON 对象（{...}）"
        }
    }
}

/// 把 `GraphQLRequest` 打成标准 GraphQL over HTTP 请求体的纯函数。
///
/// 产出：`{"query":"<转义后的文档>","variables":{...},"operationName":"<转义后的名字>"}`
/// - `query` / `variables` / `operationName` 先经 `VariableResolver` 做 `{{var}}` 插值（含凭证占位符、未定义变量诊断）；
/// - `variables` 解析后必须是 JSON 对象（空串 / 纯空白 / `null` 视为 `{}`），非法 JSON 抛
///   `GraphQLPreparationError.invalidVariablesJSON`，非对象抛 `.variablesNotObject`；
/// - `operationName`（去两端空白后）为空则省略该键；
/// - Content-Type 固定 `application/json`（调用方在用户没显式写 Content-Type 时补上，显式头保留）。
public enum GraphQLRequestPreparer {

    /// GraphQL over HTTP 的默认 Content-Type。
    public static let contentType = "application/json"

    /// 用现成解析器构造 GraphQL 请求体。返回 `(body: Data, contentType: "application/json")`。
    public static func makeBody(
        _ graphQL: GraphQLRequest,
        resolver: VariableResolver
    ) throws -> (body: Data, contentType: String) {
        let query = resolver.resolve(graphQL.query)
        let rawVariables = graphQL.variables
        let variablesText = resolver.resolve(rawVariables)
        let operationName = resolver.resolve(graphQL.operationName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let variablesJSON = try normalizedVariablesJSON(variablesText, rawTemplate: rawVariables)

        var json = "{\"query\":\(jsonString(query)),\"variables\":\(variablesJSON)"
        if !operationName.isEmpty {
            json += ",\"operationName\":\(jsonString(operationName))"
        }
        json += "}"
        return (Data(json.utf8), contentType)
    }

    /// 用变量字典（当作解析上下文）构造 GraphQL 请求体。
    public static func makeBody(
        _ graphQL: GraphQLRequest,
        variables: [String: String] = [:]
    ) throws -> (body: Data, contentType: String) {
        try makeBody(graphQL, resolver: VariableResolver(context: variables))
    }

    /// 校验并规范化 variables JSON 文本：空 / 空白 / `null` → `{}`；合法对象 → 压缩后的单行文本。
    ///
    /// - Parameter rawTemplate: 替换 `{{变量}}` **之前**的 variables 原文（可选）。给了且它本身是合法 JSON 对象时，
    ///   解析后非法会抛 `invalidVariablesJSONAfterVariables`（提示「变量值没转义」），而不是笼统的模板语法错。
    static func normalizedVariablesJSON(_ raw: String, rawTemplate: String? = nil) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "null" {
            return "{}"
        }
        let validation = JSONTools.validateJSON(trimmed)
        if let message = validation.errorMessage {
            if let rawTemplate, isCompleteObjectTemplate(rawTemplate, resolved: trimmed) {
                throw GraphQLPreparationError.invalidVariablesJSONAfterVariables(
                    message: message,
                    line: validation.errorLine,
                    column: validation.errorColumn
                )
            }
            throw GraphQLPreparationError.invalidVariablesJSON(
                message: message,
                line: validation.errorLine,
                column: validation.errorColumn
            )
        }
        guard trimmed.hasPrefix("{") else {
            throw GraphQLPreparationError.variablesNotObject
        }
        return JSONTools.minifyJSON(trimmed) ?? trimmed
    }

    /// variables 模板（替换前）本身是不是一个合法 JSON 对象（＝错误只可能来自变量值插值）。
    static func isCompleteObjectTemplate(_ template: String, resolved: String) -> Bool {
        let trimmed = template.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "null", trimmed != resolved else { return false }
        guard trimmed.hasPrefix("{") else { return false }
        return JSONTools.validateJSON(trimmed).errorMessage == nil
    }

    /// 把任意文本转成 JSON 字符串字面量（含引号）：转义 `"` `\` 与控制字符，非 ASCII 原样保留（UTF-8 JSON 合法）。
    public static func jsonString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }
}
