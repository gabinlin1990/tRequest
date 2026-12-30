import Foundation

/// GraphQL 请求内容（挂在 `APIRequest.graphQL` 上，随 `collections/<id>.json` 进 Git）。
///
/// 约定：
/// - `query`：GraphQL 文档文本（query / mutation，多操作文档时由 `operationName` 指定）；
/// - `variables`：variables 的 **JSON 对象文本**（默认空串，空串 / 纯空白 / `null` 都按 `{}` 发）；
/// - `operationName`：操作名，空串 = 不发送 `operationName` 键。
///
/// 三个字段都可能含 `{{var}}` 占位符，发送前由 `GraphQLRequestPreparer` 用现有 `VariableResolver` 解析。
///
/// Codable 容错：缺字段 / 类型不对回退默认值（空串）；空 `variables` / 空 `operationName` 编码不写键。
/// `APIRequest.graphQL` 为 nil 时不写 `graphQL` 键，旧项目 JSON 字节不变。
public struct GraphQLRequest: Codable, Hashable, Sendable {
    /// GraphQL 文档文本。
    public var query: String
    /// variables 的 JSON 文本（对象；空 = `{}`）。
    public var variables: String
    /// 操作名（空 = 省略 `operationName` 键）。
    public var operationName: String

    public init(query: String = "", variables: String = "", operationName: String = "") {
        self.query = query
        self.variables = variables
        self.operationName = operationName
    }

    enum CodingKeys: String, CodingKey {
        case query, variables, operationName
    }

    /// 容忍解码：缺字段 / 类型不对（比如被手改成数组）一律回退空串，不崩。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.query = (try? container.decodeIfPresent(String.self, forKey: .query)) ?? ""
        self.variables = (try? container.decodeIfPresent(String.self, forKey: .variables)) ?? ""
        self.operationName = (try? container.decodeIfPresent(String.self, forKey: .operationName)) ?? ""
    }

    /// `query` 总是写盘；空的 `variables` / `operationName` 不写键（保持 JSON 简洁）。
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(query, forKey: .query)
        if !variables.isEmpty {
            try container.encode(variables, forKey: .variables)
        }
        if !operationName.isEmpty {
            try container.encode(operationName, forKey: .operationName)
        }
    }
}
