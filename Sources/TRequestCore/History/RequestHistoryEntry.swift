import Foundation

/// 一条请求历史（`.trequest/history/history.json` 里的一条记录）。
///
/// 设计约束（见 `docs/ARCHITECTURE.md` §10「请求历史」）：
/// - 只存**发送那一刻的请求快照** + 结果摘要，用于「载入到编辑器」与「重新发送」；
/// - **不存完整响应体**：最多存 `previewCharacterLimit`（4096）个字符的文本预览（二进制 / 空响应不存预览）；
/// - 不存响应头（省空间；历史是调试缓存，不是响应归档）；
/// - **敏感信息脱敏**（安全审计 M2）：请求快照里的敏感头（`Authorization` / `Cookie` / `X-Api-Key` …）
///   、`url` / `finalURL` 里敏感 query 参数的值、URL userinfo 密码在**构造时**就替换成占位符
///   `HistoryRedaction.redactedValue`（`••••`）——文件里不落明文；规则见 `HistoryRedaction`；
/// - 所有字段容忍缺字段 / 未知字段 / 坏值（手改文件、旧版本文件不崩）。
public struct RequestHistoryEntry: Codable, Identifiable, Hashable, Sendable {
    /// 响应预览最多保留的字符数（约 4 KB 文本，按 `Character` 计）。
    public static let previewCharacterLimit = 4096

    public var id: UUID
    public var timestamp: Date
    /// 发送时请求的方法（与 `request.method` 一致；冗余存一份方便列表直接显示 / 容错）。
    public var method: HTTPMethod
    /// 请求的原 URL（发送时的 `request.url`，可能含 `{{变量}}`；冗余存一份方便列表直接显示 / 容错）。
    public var url: String
    /// 请求快照：发送那一刻的 `APIRequest`（方法 / 原 URL / 参数 / 头 / 请求体 / 认证引用）。
    /// 「载入到编辑器」与「重新发送」都用它，不是编辑中草稿的后续状态。
    /// 不含保存的响应示例（`examples` 恒为空数组，历史不存示例）。
    public var request: APIRequest
    /// 实际发出的最终 URL（`{{变量}}` 解析 + query 合并后）；请求准备失败时为 nil。
    public var finalURL: String?
    /// 发送时的环境（id + 名字各存一份；环境之后被改名 / 删除也能看出当时用的是哪个）。
    public var environmentID: UUID?
    public var environmentName: String?
    /// HTTP 状态码；网络错误 / 请求准备失败 / 取消时为 nil。
    public var statusCode: Int?
    /// 耗时（毫秒）；成功时来自 `HTTPResponse.durationMs`，失败时是发送到报错的墙钟耗时。
    public var durationMs: Double?
    /// 响应体字节数（成功时有）。
    public var byteCount: Int?
    /// 失败说明（网络错误 / 请求准备失败等）；成功时为 nil。
    public var errorMessage: String?
    /// 响应体文本预览（≤ `previewCharacterLimit` 字符；二进制响应 / 空响应为 nil）。
    public var responsePreview: String?
    /// 响应 Content-Type（有预览时用来标注；没有响应 / 失败时为 nil）。
    public var responseContentType: String?
    /// 请求体快照的瘦身信息（大 body 只存预览 / 二进制不存数据 / 整条超 64 KB 裁剪）。
    /// 旧条目没有这个键 → nil（`truncated` 视为 false）。规则见 `RequestHistorySlimming`。
    public var requestBodyInfo: RequestHistoryBodyInfo?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        method: HTTPMethod? = nil,
        url: String? = nil,
        request: APIRequest,
        finalURL: String? = nil,
        environmentID: UUID? = nil,
        environmentName: String? = nil,
        statusCode: Int? = nil,
        durationMs: Double? = nil,
        byteCount: Int? = nil,
        errorMessage: String? = nil,
        responsePreview: String? = nil,
        responseContentType: String? = nil,
        requestBodyInfo: RequestHistoryBodyInfo? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.method = method ?? request.method
        // 脱敏在这里统一做（构造 → 落盘 / 内存里都是脱敏后的值；幂等）。
        self.url = HistoryRedaction.maskURL(url ?? request.url)
        // 请求快照不带保存的响应示例（示例是单独一份响应快照，不属于重放快照；否则历史条目会成倍膨胀）。
        var snapshot = HistoryRedaction.redact(request)
        snapshot.examples = []
        self.request = snapshot
        self.finalURL = finalURL.map { HistoryRedaction.maskURL($0) }
        self.environmentID = environmentID
        self.environmentName = environmentName
        self.statusCode = statusCode
        self.durationMs = durationMs
        self.byteCount = byteCount
        self.errorMessage = errorMessage
        self.responsePreview = responsePreview
        self.responseContentType = responseContentType
        self.requestBodyInfo = requestBodyInfo
        // 大请求体瘦身（4 KB raw 预览 / 8 KB 表单 / 二进制去数据 / 4 KB GraphQL / 单条 64 KB 上限）。
        // 小 body 原样保留、requestBodyInfo 为 nil（历史 JSON 与旧版一致）。
        self = RequestHistorySlimming.slim(self)
    }

    enum CodingKeys: String, CodingKey {
        case id, timestamp, method, url, request, finalURL
        case environmentID, environmentName
        case statusCode, durationMs, byteCount, errorMessage
        case responsePreview, responseContentType
        case requestBodyInfo
    }

    /// 容忍解码：缺字段 / 类型不对一律回退默认值，未知字段忽略，**不抛错**（一条坏记录不拖垮整个文件）。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        let method = (try? container.decodeIfPresent(HTTPMethod.self, forKey: .method)) ?? .get
        let finalURL = try? container.decodeIfPresent(String.self, forKey: .finalURL)
        let url = try? container.decodeIfPresent(String.self, forKey: .url)
        var request = (try? container.decodeIfPresent(APIRequest.self, forKey: .request))
            ?? APIRequest(name: "历史请求", method: method, url: url ?? finalURL ?? "")
        if request.url.isEmpty, let url, !url.isEmpty {
            request.url = url
        }
        self.id = id
        self.timestamp = (try? container.decodeIfPresent(Date.self, forKey: .timestamp)) ?? .distantPast
        self.method = (try? container.decodeIfPresent(HTTPMethod.self, forKey: .method)) ?? request.method
        self.url = (url ?? request.url)
        request.examples = []
        self.request = request
        self.finalURL = finalURL
        self.environmentID = try? container.decodeIfPresent(UUID.self, forKey: .environmentID)
        self.environmentName = try? container.decodeIfPresent(String.self, forKey: .environmentName)
        self.statusCode = try? container.decodeIfPresent(Int.self, forKey: .statusCode)
        self.durationMs = try? container.decodeIfPresent(Double.self, forKey: .durationMs)
        self.byteCount = try? container.decodeIfPresent(Int.self, forKey: .byteCount)
        self.errorMessage = try? container.decodeIfPresent(String.self, forKey: .errorMessage)
        self.responsePreview = try? container.decodeIfPresent(String.self, forKey: .responsePreview)
        self.responseContentType = try? container.decodeIfPresent(String.self, forKey: .responseContentType)
        // 旧条目没有这个键 → nil（truncated 视为 false）；坏类型也回退 nil。
        self.requestBodyInfo = (try? container.decodeIfPresent(RequestHistoryBodyInfo.self, forKey: .requestBodyInfo)) ?? nil
    }
}

public extension RequestHistoryEntry {
    /// 重放 / 载入编辑器用的请求快照：去掉「敏感名 + 值为脱敏占位符」的请求头与 query 参数。
    ///
    /// 历史文件里存的是脱敏后的快照（`request`），所以重放**不会**带旧凭据：
    /// - 需要认证的请求请用「认证」里的凭证引用（`request.auth`）或环境变量重新补齐；
    /// - `request.url` 里被掩码的 query 参数（`?api_key=••••`）仍然保留占位符，发送前需要手动改回真实值
    ///   （`RequestPreparer` 会对占位符参数给一条 warning）。
    var replayRequest: APIRequest {
        var snapshot = request
        snapshot.headers = snapshot.headers.filter { !HistoryRedaction.isRedactedPlaceholder(name: $0.key, value: $0.value) }
        snapshot.queryItems = snapshot.queryItems.filter { !HistoryRedaction.isRedactedPlaceholder(name: $0.key, value: $0.value) }
        return snapshot
    }

    /// 请求体快照是否不完整（raw / form / multipart / GraphQL 被截断，或二进制数据没存）。
    /// 为 true 时 App 禁止直接重放（不会在用户不知情时发出被截断的 body）；「载入到编辑器」仍可手动补全。
    var isRequestBodyTruncated: Bool {
        requestBodyInfo?.truncated ?? false
    }

    /// 列表 / 详情里显示的 URL：优先最终 URL（变量已解析），没有就显示请求快照里的原 URL。
    var displayURL: String {
        if let finalURL, !finalURL.isEmpty { return finalURL }
        if !url.isEmpty { return url }
        return request.url
    }

    /// HTTP 状态码算不算成功（2xx）。
    var isSuccessStatus: Bool {
        guard let statusCode else { return false }
        return (200..<300).contains(statusCode)
    }

    /// 是不是一次失败（没有状态码 + 有错误信息）。
    var isFailure: Bool { errorMessage != nil }

    /// 空搜索词匹配全部；否则在方法 / 请求名 / 原 URL / 最终 URL / 环境名 / 状态码 / 错误信息里做大小写不敏感的子串匹配。
    func matches(searchText: String) -> Bool {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !keyword.isEmpty else { return true }
        let fields: [String] = [
            method.rawValue,
            request.name,
            url,
            request.url,
            finalURL ?? "",
            environmentName ?? "",
            errorMessage ?? "",
            statusCode.map(String.init) ?? ""
        ]
        return fields.contains { $0.lowercased().contains(keyword) }
    }
}

// MARK: - 从发送结果构造

public extension RequestHistoryEntry {
    /// 成功拿到响应的那条记录（任意 HTTP 状态码都算「拿到响应」；4xx/5xx 是 `statusCode`，不是 `errorMessage`）。
    /// 响应体只留 ≤ 4096 字符的文本预览，不存完整响应体。
    static func success(
        request: APIRequest,
        response: HTTPResponse,
        environment: APIEnvironment?,
        timestamp: Date = Date()
    ) -> RequestHistoryEntry {
        RequestHistoryEntry(
            timestamp: timestamp,
            method: request.method,
            url: request.url,
            request: request,
            finalURL: response.finalURL?.absoluteString,
            environmentID: environment?.id,
            environmentName: environment?.name,
            statusCode: response.statusCode,
            durationMs: response.durationMs,
            byteCount: response.byteCount,
            errorMessage: nil,
            responsePreview: RequestHistoryPreview.make(contentType: response.contentType, body: response.body),
            responseContentType: response.contentType
        )
    }

    /// 失败的那条记录（网络错误 / 请求准备失败等；取消不记）。
    static func failure(
        request: APIRequest,
        errorMessage: String,
        durationMs: Double? = nil,
        environment: APIEnvironment?,
        finalURL: String? = nil,
        timestamp: Date = Date()
    ) -> RequestHistoryEntry {
        RequestHistoryEntry(
            timestamp: timestamp,
            method: request.method,
            url: request.url,
            request: request,
            finalURL: finalURL,
            environmentID: environment?.id,
            environmentName: environment?.name,
            statusCode: nil,
            durationMs: durationMs,
            byteCount: nil,
            errorMessage: errorMessage,
            responsePreview: nil,
            responseContentType: nil
        )
    }
}

// MARK: - 响应预览（不存完整响应体）

/// 历史里的响应预览：把响应体裁成 ≤ 4096 字符的文本；二进制 / 空响应 / 非法 UTF-8 不存预览。
public enum RequestHistoryPreview {
    /// 生成预览时最多从响应体文件读的字节数（4 KB）。
    public static let previewByteLimit = 4096

    /// 生成预览。
    ///
    /// - 空 body → nil；
    /// - 二进制（含 NUL / 控制字符，或不是合法 UTF-8）→ nil（不存乱码，也不存原始字节）；
    /// - 文本 → 只从落盘文件读前 `previewByteLimit`（4 KB）字节（不读全文），解出后按 `Character` 截到 `characterLimit`。
    public static func make(
        contentType: String?,
        body: ResponseBody,
        characterLimit: Int = RequestHistoryEntry.previewCharacterLimit
    ) -> String? {
        guard body.byteCount > 0, characterLimit > 0 else { return nil }
        let readLength = min(body.byteCount, previewByteLimit)
        guard let prefix = try? body.readPrefix(maxBytes: readLength), !prefix.isEmpty else { return nil }
        // 二进制特征（与 ResponseBodyDisplay 一致）：NUL / 除 \t \n \f \r 外的控制字符
        if ResponseBodyDisplay.containsBinaryControlBytes(prefix) { return nil }
        // 前缀可能切在多字节字符中间（decodeUTF8Prefix 会去掉不完整尾部；非法 UTF-8 返回 nil）
        guard let decoded = ResponseBodyDisplay.decodeUTF8Prefix(prefix), !decoded.isEmpty else { return nil }
        return String(decoded.prefix(characterLimit))
    }

    /// 小段字节的便利重载（单测 / 内部小数据用；写临时文件后走同一条落盘路径）。
    public static func make(
        contentType: String?,
        body data: Data,
        characterLimit: Int = RequestHistoryEntry.previewCharacterLimit
    ) -> String? {
        guard !data.isEmpty, let responseBody = try? ResponseBody(data: data) else { return nil }
        return make(contentType: contentType, body: responseBody, characterLimit: characterLimit)
    }
}

// MARK: - 载入历史时的纯逻辑小工具

public enum RequestHistoryEditing {
    /// 「载入到编辑器」是新建一条请求（不复用旧 id）：名字重了自动加「 2」「 3」…；空名字回退「历史请求」。
    public static func uniqueRequestName(_ name: String, existing: Set<String>) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "历史请求" : trimmed
        if !existing.contains(base) { return base }
        var index = 2
        while existing.contains("\(base) \(index)") {
            index += 1
        }
        return "\(base) \(index)"
    }
}
