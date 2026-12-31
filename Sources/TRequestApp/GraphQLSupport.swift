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

// MARK: - GraphQL 结果的 JSON 树来源（Data / 完整）

/// 树状模式下 GraphQL 响应的树以什么为根（结果条上的分段切换）：
/// - `.data`（默认）：把 `data` 的内容作为树根，路径以 `$` 起（对应 `data` 字段内部，例如 `$.user.name`）；
/// - `.full`：整包响应 JSON，路径保留 `$.data.user.name`。
enum GraphQLResultTreeMode: String, CaseIterable, Identifiable, Equatable, Sendable {
    case data
    case full

    var id: String { rawValue }

    var title: String {
        switch self {
        case .data: return L10n.t("Data", "Data")
        case .full: return L10n.t("完整", "Full")
        }
    }

    var help: String {
        switch self {
        case .data:
            return L10n.t("把 data 作为树根（路径从 $ 起，对应 data 内容）", "Root the tree at data (paths start at $, inside data)")
        case .full:
            return L10n.t("整包响应 JSON（data 在 $.data 下）", "The whole response JSON (data lives under $.data)")
        }
    }
}

/// GraphQL 结果条 + 树状视图之间的纯逻辑：从响应文本 / 已解析的整包文档里取出 `data` 子树当树根。
///
/// 不重新序列化 / 重新解析（不经过 `JSONSerialization`，避免键序被打乱、数字被重写）：
/// 直接走 `JSONTreeParser` 解析整包文本（与普通 JSON 树同一条解析路径：严格 RFC 8259 + 宽松回退），
/// 再从根对象里取 `data` 成员的值构造树文档。
enum GraphQLResultTreeSource {

    /// 从已解析的整包文档里取 `data` 子树：根对象有非 `null` 的 `data` 成员 → 以它的值作为新树根。
    /// 同名重复键按 JSON 惯例取最后一个；`data` 缺失 / 为 `null` / 根不是对象 → nil（调用方回退整包）。
    /// `nodeCount` / `omittedNodeCount` 按子树重新数（节点上限省略的计数沿用解析结果）。
    static func dataSubtreeDocument(from document: JSONTreeDocument) -> JSONTreeDocument? {
        guard document.root.kind == .object,
              let member = document.root.members.last(where: { $0.key == "data" }),
              member.value.kind != .null else { return nil }
        let stats = subtreeStats(member.value)
        return JSONTreeDocument(
            root: member.value,
            nodeCount: stats.nodes,
            omittedNodeCount: stats.omitted,
            isLenient: document.isLenient
        )
    }

    /// 从响应文本解析出 data 子树文档（data 为 null / 缺失 / 非对象根 / 非法 JSON → nil）。
    static func dataSubtreeDocument(fromResponseText text: String) -> JSONTreeDocument? {
        guard case .success(let document) = JSONTreeParser.parse(text) else { return nil }
        return dataSubtreeDocument(from: document)
    }

    /// 统一构建入口（在后台线程调，不碰 UI 状态）：
    /// - requested == .data 且响应有非 null 的 data → 返回 data 子树（effectiveMode = .data）；
    /// - 否则（.full，或 data 为 null / 缺失回退）→ 整包文档（effectiveMode = .full）；
    /// - 整包都解析失败（非 JSON 等）→ `.invalid`（effectiveMode = .full，没有可用的 data）。
    static func resolve(
        responseText: String,
        requestedMode: GraphQLResultTreeMode
    ) -> (state: ResponseTreeState, effectiveMode: GraphQLResultTreeMode) {
        switch JSONTreeParser.parse(responseText) {
        case .success(let document):
            if requestedMode == .data, let dataDocument = dataSubtreeDocument(from: document) {
                return (.ready(dataDocument), .data)
            }
            return (.ready(document), .full)
        case .failure(let error):
            return (.invalid(line: error.line, column: error.column, message: error.message), .full)
        }
    }

    /// 子树里实际保留的节点数 + 被节点上限省略的节点数（解析时跳过的一棵子树计 1）。
    static func subtreeStats(_ value: JSONTreeValue) -> (nodes: Int, omitted: Int) {
        var nodes = 1
        var omitted = value.omittedChildren
        switch value.kind {
        case .object:
            for member in value.members {
                let child = subtreeStats(member.value)
                nodes += child.nodes
                omitted += child.omitted
            }
        case .array:
            for item in value.items {
                let child = subtreeStats(item)
                nodes += child.nodes
                omitted += child.omitted
            }
        default:
            break
        }
        return (nodes, omitted)
    }
}
