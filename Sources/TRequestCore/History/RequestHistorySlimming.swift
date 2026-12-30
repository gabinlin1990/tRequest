import Foundation

/// 历史条目里请求体快照的瘦身结果（`RequestHistoryEntry.requestBodyInfo`）。
///
/// 历史只用来「载入到编辑器」与「重新发送」的提示，不存完整大请求体（`docs/MEMORY.md` §3.2 N4 / §6.1 P0-E）：
/// - `truncated`：**请求体快照不完整**（raw / form / multipart / GraphQL 文本超过上限被截断，或二进制数据没存）。
///   为 true 时 App 禁止直接「重新发送」（不会在用户不知情时发出被截断的 body）；「载入到编辑器」仍可把预览载进去手动补全。
/// - `bodyByteCount`：被截断 / 去掉数据的原始请求体字节数（raw 文本 UTF-8 字节数；二进制解码后的字节数；
///   form / multipart 各字段 name + value 的 UTF-8 字节数之和；GraphQL query + variables 的 UTF-8 字节数之和）。
/// - `binaryStripped`：二进制请求体数据没有存进历史（快照里是占位 `.binary(base64: "")` 或文件引用 `.binaryFile`）。
/// - `binarySHA256`：被去掉的二进制数据（或文件引用记录）的 sha256（十六进制，小写）；没有则为 nil。
/// - `fieldsTrimmed`：整条 64 KB 上限触发时，除请求体外的字段（响应预览 / 脚本 / 头 / 错误信息…）也被裁过。
/// - 旧条目没有 `requestBodyInfo` 键 → nil（`truncated` 视为 false）。
public struct RequestHistoryBodyInfo: Codable, Hashable, Sendable {
    public var truncated: Bool
    public var bodyByteCount: Int?
    public var binaryStripped: Bool
    public var binarySHA256: String?
    public var fieldsTrimmed: Bool

    public init(
        truncated: Bool = false,
        bodyByteCount: Int? = nil,
        binaryStripped: Bool = false,
        binarySHA256: String? = nil,
        fieldsTrimmed: Bool = false
    ) {
        self.truncated = truncated
        self.bodyByteCount = bodyByteCount
        self.binaryStripped = binaryStripped
        self.binarySHA256 = binarySHA256
        self.fieldsTrimmed = fieldsTrimmed
    }

    enum CodingKeys: String, CodingKey {
        case truncated, bodyByteCount, binaryStripped, binarySHA256, fieldsTrimmed
    }

    /// 容忍解码：缺字段 / 坏类型回退默认值（`truncated` 默认 false）。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.truncated = (try? container.decodeIfPresent(Bool.self, forKey: .truncated)) ?? false
        self.bodyByteCount = try? container.decodeIfPresent(Int.self, forKey: .bodyByteCount)
        self.binaryStripped = (try? container.decodeIfPresent(Bool.self, forKey: .binaryStripped)) ?? false
        self.binarySHA256 = try? container.decodeIfPresent(String.self, forKey: .binarySHA256)
        self.fieldsTrimmed = (try? container.decodeIfPresent(Bool.self, forKey: .fieldsTrimmed)) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(truncated, forKey: .truncated)
        try container.encodeIfPresent(bodyByteCount, forKey: .bodyByteCount)
        if binaryStripped { try container.encode(true, forKey: .binaryStripped) }
        try container.encodeIfPresent(binarySHA256, forKey: .binarySHA256)
        if fieldsTrimmed { try container.encode(true, forKey: .fieldsTrimmed) }
    }
}

/// 历史快照瘦身（`RequestHistoryEntry` 构造 / `RequestHistoryStore.save` 时调用；幂等）。
///
/// 规则（阈值写死在这一处）：
/// - **raw 文本**：UTF-8 字节数 > `bodyPreviewByteLimit`（4 KB）→ 只留前 4 KB（不劈开多字节字符），标 `truncated` + `bodyByteCount`；
/// - **form / multipart**：name + value 的总 UTF-8 字节数 > `structuredBodyByteLimit`（8 KB）→ 按顺序把字段名 / 值 / 路径截到总长 8 KB 内（保留条目数，方便看出原结构）；
/// - **binary（base64）**：数据**一律不存**——快照里留 `.binary(base64: "")` 占位，记 `bodyByteCount` + `binarySHA256`，标 `truncated` + `binaryStripped`；
/// - **binaryFile（项目文件引用）**：本来就没有数据，保留引用，记 `bodyByteCount` + `binarySHA256`，标 `truncated` + `binaryStripped`；
/// - **GraphQL**：`query` / `variables` 各自 > `graphQLFieldByteLimit`（4 KB）→ 截到 4 KB，标 `truncated`；
/// - **单条总字节上限** `entryByteLimit`（64 KB）：上面的规则之后 JSON 仍超限时，依次裁响应预览 → 脚本 → 请求体 → 头 / 参数值 → 错误信息 → 空 body → 头 / 参数条数（标 `fieldsTrimmed` / `truncated`）。
/// - 小 body（≤ 阈值）原样保留，`requestBodyInfo` 为 nil（历史 JSON 与旧版字节一致）。
public enum RequestHistorySlimming {
    /// raw 文本 / GraphQL query / variables 的单字段上限（UTF-8 字节）。
    public static let bodyPreviewByteLimit = 4096
    /// form / multipart 字段值的总长上限（UTF-8 字节）。
    public static let structuredBodyByteLimit = 8192
    /// GraphQL query / variables 各自的上限（UTF-8 字节）。
    public static let graphQLFieldByteLimit = 4096
    /// 单条历史编码后 JSON 的字节上限（64 KB）。
    public static let entryByteLimit = 64 * 1024

    // MARK: - UTF-8 安全前缀

    /// 取 UTF-8 字节数 ≤ `maxBytes` 的最长前缀（不劈开多字节字符）。
    public static func utf8Prefix(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if text.utf8.count <= maxBytes { return text }
        var bytes = 0
        var end = text.startIndex
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(after: index)
            let size = text[index..<next].utf8.count
            if bytes + size > maxBytes { break }
            bytes += size
            end = next
            index = next
        }
        return String(text[..<end])
    }

    // MARK: - 入口

    /// 瘦身一条历史（幂等）：先裁请求体（若还没裁过），再套 64 KB 单条总字节上限。
    public static func slim(_ entry: RequestHistoryEntry) -> RequestHistoryEntry {
        var copy = entry
        if copy.requestBodyInfo == nil {
            let (body, bodyInfo) = slimBody(copy.request.body)
            let (graphQL, graphQLTruncated, graphQLBytes) = slimGraphQL(copy.request.graphQL)
            copy.request.body = body
            copy.request.graphQL = graphQL
            if var info = bodyInfo {
                if graphQLTruncated { info.truncated = true }
                copy.requestBodyInfo = info
            } else if graphQLTruncated {
                copy.requestBodyInfo = RequestHistoryBodyInfo(
                    truncated: true,
                    bodyByteCount: graphQLBytes,
                    binaryStripped: false,
                    binarySHA256: nil
                )
            }
        }
        return enforceEntryByteLimit(copy)
    }

    // MARK: - 请求体

    /// 单个请求体的瘦身结果（返回体 + 需要记录的信息；没超限时为 nil）。
    static func slimBody(_ body: RequestBody) -> (RequestBody, RequestHistoryBodyInfo?) {
        switch body {
        case .none:
            return (body, nil)

        case .raw(let text, let contentType):
            let bytes = text.utf8.count
            guard bytes > bodyPreviewByteLimit else { return (body, nil) }
            let preview = utf8Prefix(text, maxBytes: bodyPreviewByteLimit)
            return (
                .raw(text: preview, contentType: contentType),
                RequestHistoryBodyInfo(truncated: true, bodyByteCount: bytes)
            )

        case .formUrlEncoded(let items):
            let total = items.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count }
            guard total > structuredBodyByteLimit else { return (body, nil) }
            var remaining = structuredBodyByteLimit
            var output: [KeyValueItem] = []
            output.reserveCapacity(items.count)
            for item in items {
                var copy = item
                copy.key = utf8Prefix(item.key, maxBytes: remaining)
                remaining -= copy.key.utf8.count
                copy.value = utf8Prefix(item.value, maxBytes: remaining)
                remaining -= copy.value.utf8.count
                output.append(copy)
            }
            return (
                .formUrlEncoded(output),
                RequestHistoryBodyInfo(truncated: true, bodyByteCount: total)
            )

        case .multipart(let parts):
            let total = parts.reduce(0) { sum, part -> Int in
                switch part {
                case .text(let name, let value):
                    return sum + name.utf8.count + value.utf8.count
                case .file(let name, let path, let contentType):
                    return sum + name.utf8.count + path.utf8.count + (contentType?.utf8.count ?? 0)
                }
            }
            guard total > structuredBodyByteLimit else { return (body, nil) }
            var remaining = structuredBodyByteLimit
            var output: [MultipartPart] = []
            output.reserveCapacity(parts.count)
            for part in parts {
                switch part {
                case .text(let name, let value):
                    let trimmedName = utf8Prefix(name, maxBytes: remaining)
                    remaining -= trimmedName.utf8.count
                    let trimmedValue = utf8Prefix(value, maxBytes: remaining)
                    remaining -= trimmedValue.utf8.count
                    output.append(.text(name: trimmedName, value: trimmedValue))
                case .file(let name, let path, let contentType):
                    let trimmedName = utf8Prefix(name, maxBytes: remaining)
                    remaining -= trimmedName.utf8.count
                    let trimmedPath = utf8Prefix(path, maxBytes: remaining)
                    remaining -= trimmedPath.utf8.count
                    let trimmedType = contentType.map { utf8Prefix($0, maxBytes: remaining) }
                    remaining -= trimmedType?.utf8.count ?? 0
                    output.append(.file(name: trimmedName, path: trimmedPath, contentType: trimmedType))
                }
            }
            return (
                .multipart(output),
                RequestHistoryBodyInfo(truncated: true, bodyByteCount: total)
            )

        case .binary(let base64):
            let cleaned = base64.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return (body, nil) }
            let decoded = Data(base64Encoded: cleaned, options: [.ignoreUnknownCharacters])
            let byteCount = decoded?.count ?? (cleaned.count / 4 * 3)
            let sha = decoded.map { BinaryBodyStorage.sha256Hex($0) }
            return (
                .binary(base64: ""),
                RequestHistoryBodyInfo(
                    truncated: true,
                    bodyByteCount: byteCount,
                    binaryStripped: true,
                    binarySHA256: sha
                )
            )

        case .binaryFile(_, let byteCount, let sha256):
            // 文件引用本来就没有数据；保留引用，记字节数 / sha256，标 truncated（历史重放不直接发）。
            return (
                body,
                RequestHistoryBodyInfo(
                    truncated: true,
                    bodyByteCount: byteCount,
                    binaryStripped: true,
                    binarySHA256: sha256.isEmpty ? nil : sha256
                )
            )
        }
    }

    /// GraphQL query / variables 各自截到 4 KB；返回（新值, 是否截断, 原始字节数之和）。
    static func slimGraphQL(_ graphQL: GraphQLRequest?) -> (GraphQLRequest?, Bool, Int) {
        guard let graphQL else { return (nil, false, 0) }
        let queryBytes = graphQL.query.utf8.count
        let variablesBytes = graphQL.variables.utf8.count
        let total = queryBytes + variablesBytes
        var copy = graphQL
        var truncated = false
        if queryBytes > graphQLFieldByteLimit {
            copy.query = utf8Prefix(graphQL.query, maxBytes: graphQLFieldByteLimit)
            truncated = true
        }
        if variablesBytes > graphQLFieldByteLimit {
            copy.variables = utf8Prefix(graphQL.variables, maxBytes: graphQLFieldByteLimit)
            truncated = true
        }
        return (copy, truncated, total)
    }

    // MARK: - 单条总字节上限（64 KB）

    /// 步骤数（`applyLimitStep` 的下标范围）。
    static let limitStepCount = 12

    /// 编码后 JSON 超过 `limit` 时逐步裁剪，直到 ≤ limit 或步骤用尽（返回裁剪后的条目）。
    static func enforceEntryByteLimit(_ entry: RequestHistoryEntry, limit: Int = entryByteLimit) -> RequestHistoryEntry {
        var copy = entry
        guard encodedSize(copy) > limit else { return copy }
        for step in 0..<limitStepCount {
            _ = applyLimitStep(step, to: &copy)
            if encodedSize(copy) <= limit { break }
        }
        return copy
    }

    static func encodedSize(_ entry: RequestHistoryEntry) -> Int {
        (try? JSONCoding.encode(entry))?.count ?? 0
    }

    /// 按步骤裁剪（每步只做一种缩小；返回是否真的改了东西）。
    static func applyLimitStep(_ step: Int, to entry: inout RequestHistoryEntry) -> Bool {
        switch step {
        case 0:
            guard let preview = entry.responsePreview, preview.count > 1024 else { return false }
            entry.responsePreview = String(preview.prefix(1024))
            markFieldsTrimmed(&entry)
            return true
        case 1:
            guard entry.responsePreview != nil else { return false }
            entry.responsePreview = nil
            markFieldsTrimmed(&entry)
            return true
        case 2:
            var changed = false
            let pre = utf8Prefix(entry.request.preRequestScript, maxBytes: 2048)
            if pre != entry.request.preRequestScript {
                entry.request.preRequestScript = pre
                changed = true
            }
            let post = utf8Prefix(entry.request.postResponseScript, maxBytes: 2048)
            if post != entry.request.postResponseScript {
                entry.request.postResponseScript = post
                changed = true
            }
            if changed { markFieldsTrimmed(&entry) }
            return changed
        case 3:
            guard !entry.request.preRequestScript.isEmpty || !entry.request.postResponseScript.isEmpty else { return false }
            entry.request.preRequestScript = ""
            entry.request.postResponseScript = ""
            markFieldsTrimmed(&entry)
            return true
        case 4:
            return shrinkBody(&entry, maxBytes: 1024)
        case 5:
            return shrinkBody(&entry, maxBytes: 256)
        case 6:
            return shrinkHeaderAndQueryValues(&entry, maxBytes: 1024)
        case 7:
            guard let message = entry.errorMessage, message.utf8.count > 1024 else { return false }
            entry.errorMessage = utf8Prefix(message, maxBytes: 1024)
            markFieldsTrimmed(&entry)
            return true
        case 8:
            return clearBody(&entry)
        case 9:
            let before = (entry.request.headers.count, entry.request.queryItems.count)
            if entry.request.headers.count > 32 { entry.request.headers = Array(entry.request.headers.prefix(32)) }
            if entry.request.queryItems.count > 32 { entry.request.queryItems = Array(entry.request.queryItems.prefix(32)) }
            let after = (entry.request.headers.count, entry.request.queryItems.count)
            if before != after {
                markFieldsTrimmed(&entry)
                return true
            }
            return false
        case 10:
            var changed = false
            let name = utf8Prefix(entry.request.name, maxBytes: 256)
            if name != entry.request.name { entry.request.name = name; changed = true }
            let url = utf8Prefix(entry.url, maxBytes: 1024)
            if url != entry.url { entry.url = url; changed = true }
            let requestURL = utf8Prefix(entry.request.url, maxBytes: 1024)
            if requestURL != entry.request.url { entry.request.url = requestURL; changed = true }
            if let finalURL = entry.finalURL {
                let trimmed = utf8Prefix(finalURL, maxBytes: 1024)
                if trimmed != finalURL { entry.finalURL = trimmed; changed = true }
            }
            if let environmentName = entry.environmentName {
                let trimmed = utf8Prefix(environmentName, maxBytes: 256)
                if trimmed != environmentName { entry.environmentName = trimmed; changed = true }
            }
            if changed { markFieldsTrimmed(&entry) }
            return changed
        case 11:
            guard !entry.request.assertions.isEmpty else { return false }
            entry.request.assertions = []
            markFieldsTrimmed(&entry)
            return true
        default:
            return false
        }
    }

    /// 把请求体（含 GraphQL 字段）压到 `maxBytes` 以内。
    static func shrinkBody(_ entry: inout RequestHistoryEntry, maxBytes: Int) -> Bool {
        var changed = false
        switch entry.request.body {
        case .raw(let text, let contentType):
            let trimmed = utf8Prefix(text, maxBytes: maxBytes)
            if trimmed != text {
                entry.request.body = .raw(text: trimmed, contentType: contentType)
                changed = true
            }
        case .formUrlEncoded(let items):
            let shrunk = shrinkKeyValues(items, maxBytes: maxBytes)
            if shrunk != items {
                entry.request.body = .formUrlEncoded(shrunk)
                changed = true
            }
        case .multipart(let parts):
            var remaining = maxBytes
            var output: [MultipartPart] = []
            var localChanged = false
            for part in parts {
                switch part {
                case .text(let name, let value):
                    let n = utf8Prefix(name, maxBytes: remaining); remaining -= n.utf8.count
                    let v = utf8Prefix(value, maxBytes: remaining); remaining -= v.utf8.count
                    if n != name || v != value { localChanged = true }
                    output.append(.text(name: n, value: v))
                case .file(let name, let path, let contentType):
                    let n = utf8Prefix(name, maxBytes: remaining); remaining -= n.utf8.count
                    let p = utf8Prefix(path, maxBytes: remaining); remaining -= p.utf8.count
                    let ct = contentType.map { utf8Prefix($0, maxBytes: remaining) }
                    remaining -= ct?.utf8.count ?? 0
                    if n != name || p != path || ct != contentType { localChanged = true }
                    output.append(.file(name: n, path: p, contentType: ct))
                }
            }
            if localChanged {
                entry.request.body = .multipart(output)
                changed = true
            }
        case .binary, .binaryFile, .none:
            break
        }
        if let graphQL = entry.request.graphQL {
            let query = utf8Prefix(graphQL.query, maxBytes: maxBytes)
            let variables = utf8Prefix(graphQL.variables, maxBytes: maxBytes)
            if query != graphQL.query || variables != graphQL.variables {
                var copy = graphQL
                copy.query = query
                copy.variables = variables
                entry.request.graphQL = copy
                changed = true
            }
        }
        if changed { markBodyTruncated(&entry) }
        return changed
    }

    /// 把请求体清成空占位（保留类型，便于界面看出原来是什么）。
    static func clearBody(_ entry: inout RequestHistoryEntry) -> Bool {
        var changed = false
        switch entry.request.body {
        case .raw(let text, let contentType):
            if !text.isEmpty {
                entry.request.body = .raw(text: "", contentType: contentType)
                changed = true
            }
        case .formUrlEncoded(let items):
            if items.contains(where: { !$0.key.isEmpty || !$0.value.isEmpty }) {
                entry.request.body = .formUrlEncoded(items.map { var copy = $0; copy.key = ""; copy.value = ""; return copy })
                changed = true
            }
        case .multipart(let parts):
            let cleared = parts.map { part -> MultipartPart in
                switch part {
                case .text(let name, _): return .text(name: name, value: "")
                case .file(let name, _, let contentType): return .file(name: name, path: "", contentType: contentType)
                }
            }
            if cleared != parts {
                entry.request.body = .multipart(cleared)
                changed = true
            }
        case .binary, .binaryFile, .none:
            break
        }
        if let graphQL = entry.request.graphQL, !graphQL.query.isEmpty || !graphQL.variables.isEmpty {
            var copy = graphQL
            copy.query = ""
            copy.variables = ""
            entry.request.graphQL = copy
            changed = true
        }
        if changed { markBodyTruncated(&entry) }
        return changed
    }

    static func shrinkHeaderAndQueryValues(_ entry: inout RequestHistoryEntry, maxBytes: Int) -> Bool {
        let headers = shrinkKeyValues(entry.request.headers, maxBytes: maxBytes)
        let queryItems = shrinkKeyValues(entry.request.queryItems, maxBytes: maxBytes)
        var changed = false
        if headers != entry.request.headers {
            entry.request.headers = headers
            changed = true
        }
        if queryItems != entry.request.queryItems {
            entry.request.queryItems = queryItems
            changed = true
        }
        if changed { markFieldsTrimmed(&entry) }
        return changed
    }

    static func shrinkKeyValues(_ items: [KeyValueItem], maxBytes: Int) -> [KeyValueItem] {
        items.map { item in
            var copy = item
            copy.key = utf8Prefix(item.key, maxBytes: maxBytes)
            copy.value = utf8Prefix(item.value, maxBytes: maxBytes)
            return copy
        }
    }

    // MARK: - 标记

    static func markBodyTruncated(_ entry: inout RequestHistoryEntry) {
        if var info = entry.requestBodyInfo {
            info.truncated = true
            entry.requestBodyInfo = info
        } else {
            entry.requestBodyInfo = RequestHistoryBodyInfo(truncated: true)
        }
    }

    static func markFieldsTrimmed(_ entry: inout RequestHistoryEntry) {
        if var info = entry.requestBodyInfo {
            info.fieldsTrimmed = true
            entry.requestBodyInfo = info
        } else {
            entry.requestBodyInfo = RequestHistoryBodyInfo(fieldsTrimmed: true)
        }
    }
}
