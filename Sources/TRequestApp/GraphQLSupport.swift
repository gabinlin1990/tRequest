import Foundation
import TRequestCore

/// 请求编辑区的四种模式（分段选择器用）：HTTP / SSE / GraphQL / WebSocket。
///
/// 模型上只有 `requestMode`（`.http` / `.sse` / `.websocket`）与 `graphQL`（非 nil 即 GraphQL 优先，见
/// `docs/ARCHITECTURE.md` §4）；编辑器把两者合成一个四选分段、互斥：
/// - HTTP：`requestMode = .http`、`graphQL = nil`；
/// - SSE：`requestMode = .sse`、`graphQL = nil`；
/// - GraphQL：`requestMode = .http`（不写 `requestMode` 键）、`graphQL != nil`；
/// - WebSocket：`requestMode = .websocket`、`graphQL = nil`。
enum RequestEditorMode: String, CaseIterable, Identifiable {
    case http
    case sse
    case graphql
    case websocket

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .http: return "HTTP"
        case .sse: return "SSE"
        case .graphql: return "GraphQL"
        case .websocket: return "WebSocket"
        }
    }

    /// 由草稿字段推出当前模式（graphQL 优先，与 Core 的 `graphQL != nil > requestMode` 一致；其余按 `requestMode`）。
    static func resolve(graphQLEnabled: Bool, requestMode: RequestMode) -> RequestEditorMode {
        if graphQLEnabled { return .graphql }
        switch requestMode {
        case .sse: return .sse
        case .websocket: return .websocket
        case .http: return .http
        }
    }

    /// 切到某模式时草稿两个字段应写成什么（互斥：GraphQL 时 `requestMode` 归 `.http`；WebSocket 时 `graphQL = nil`）。
    static func fields(for mode: RequestEditorMode) -> (requestMode: RequestMode, graphQLEnabled: Bool) {
        switch mode {
        case .http: return (.http, false)
        case .sse: return (.sse, false)
        case .graphql: return (.http, true)
        case .websocket: return (.websocket, false)
        }
    }
}

/// GraphQL 响应区错误条的一行（列表展示用）。
struct GraphQLErrorDisplay: Equatable, Identifiable {
    let id: Int
    let message: String
    /// 「第 2 行第 3 列 · users[0].name」（locations / path 都没有时为空串）。
    let meta: String
}

/// GraphQL 响应在响应区的展示模型（纯逻辑：从 `GraphQLResponse` + 是否截断算一次，视图只读）。
struct GraphQLResponsePresentation: Equatable {
    enum Tone: Equatable {
        /// 有 data、没有 errors。
        case success
        /// 有 errors（data 可能有也可能没有）。
        case failure
        /// 解析失败 / 合法 JSON 但没有 data 也没有 errors。
        case neutral
    }

    let tone: Tone
    let headline: String
    /// 补充说明（解析失败原因 / data 是否还有部分结果 / 截断提示）；nil = 不显示。
    let detail: String?
    /// `data` 的格式化 JSON 文本（没有 data 时为 nil）。
    let dataText: String?
    let errors: [GraphQLErrorDisplay]
    /// 响应体超过解析预览上限（只解析了前缀）。
    let isTruncated: Bool

    /// 响应体解析预览上限（字符）：与响应体展示上限一致（约 200 KB），不整块读。
    static var truncationNote: String {
        L10n.t("响应体超过 200,000 字符预览上限，只解析了前缀", "The response body exceeds the 200,000-character preview limit, so only the prefix was parsed")
    }

    init(response: GraphQLResponse, isTruncated: Bool = false) {
        self.isTruncated = isTruncated
        if let parseError = response.parseError {
            self.tone = .neutral
            self.headline = L10n.t("GraphQL 响应无法解析", "GraphQL response could not be parsed")
            self.detail = isTruncated ? L10n.t("\(parseError)；\(Self.truncationNote)", "\(parseError); \(Self.truncationNote)") : parseError
            self.dataText = nil
            self.errors = []
            return
        }
        if response.hasErrors {
            self.tone = .failure
            self.headline = L10n.t("GraphQL errors（\(response.errors.count) 条）", "GraphQL errors (\(response.errors.count))")
            var detail = response.hasData ? L10n.t("data 仍有部分结果", "data still has partial results") : L10n.t("没有 data", "no data")
            if isTruncated { detail += L10n.t("；\(Self.truncationNote)", "; \(Self.truncationNote)") }
            self.detail = detail
            self.errors = response.errors.enumerated().map { index, error in
                GraphQLErrorDisplay(id: index, message: error.message, meta: Self.meta(for: error))
            }
            self.dataText = response.dataJSON.map(Self.prettyOrRaw)
        } else if response.hasData {
            self.tone = .success
            self.headline = L10n.t("GraphQL data 正常", "GraphQL data OK")
            self.detail = isTruncated ? Self.truncationNote : nil
            self.dataText = response.dataJSON.map(Self.prettyOrRaw)
            self.errors = []
        } else {
            self.tone = .neutral
            self.headline = L10n.t("响应里没有 data / errors", "The response has no data / errors")
            self.detail = isTruncated ? Self.truncationNote : nil
            self.dataText = nil
            self.errors = []
        }
    }

    private static func prettyOrRaw(_ json: String) -> String {
        JSONTools.prettyJSON(json) ?? json
    }

    /// error 的 locations / path 附注：「第 2 行第 3 列 · users[0].name」。
    static func meta(for error: GraphQLError) -> String {
        var parts: [String] = []
        let locations = error.locations.filter { $0.line > 0 || $0.column > 0 }
        if !locations.isEmpty {
            let separator = L10n.t("，", ", ")
            parts.append(locations.map { L10n.t("第 \($0.line) 行第 \($0.column) 列", "line \($0.line), column \($0.column)") }.joined(separator: separator))
        }
        if !error.path.isEmpty {
            parts.append(pathString(error.path))
        }
        return parts.joined(separator: " · ")
    }

    /// `["users", 0, "name"]` → `users[0].name`；`["user", "name"]` → `user.name`。
    static func pathString(_ path: [GraphQLPathSegment]) -> String {
        var out = ""
        for segment in path {
            switch segment {
            case .key(let name):
                out += out.isEmpty ? name : ".\(name)"
            case .index(let index):
                out += "[\(index)]"
            }
        }
        return out
    }
}
