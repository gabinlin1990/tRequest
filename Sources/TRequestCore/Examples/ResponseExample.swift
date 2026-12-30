import Foundation

/// 保存的响应示例（类似 Postman 的 saved example）：一次真实响应的**文本快照**，存在 `collections/<id>.json`
/// 的请求里（`APIRequest.examples`），跟着项目 Git 同步，用于 API 文档 / 回归对照 / 离线查看。
///
/// 存储策略（上限见 `ResponseExampleLimits`，构造见 `ResponseExampleBuilder`，增删改见 `ResponseExampleManager`）：
/// - **响应体只存文本前缀**：UTF-8 最多 `maxBodyBytes`（默认 16 KB），不劈多字节字符；超了 `bodyTruncated = true`、
///   `bodyByteCount` 记原始响应体总字节数。二进制 / 图片响应只存元信息（`bodyKind` 为 `.binary` / `.image`，
///   `bodyText` 为空），不存原始字节。
/// - **敏感响应头不存**：头名命中 `HistoryRedaction.isSensitiveName`（`Set-Cookie` / `Authorization` / `X-Api-Key` /
///   `X-Auth-Token` …）的响应头**整条丢弃**（名字和值都不写），只记 `omittedSensitiveHeaderCount`。
/// - **请求快照**：`requestMethod` + `requestURL`（URL 经 `HistoryRedaction.maskURL` 脱敏：敏感 query 参数与
///   userinfo 密码 → `••••`）；可为 nil。
/// - **解码容错**：不是 JSON 对象的元素、或既没有 `name` 也没有 `savedAt` 的对象视为坏条目，由 `APIRequest`
///   逐条跳过；其它缺字段 / 坏类型回退默认值，未知字段忽略。
public struct ResponseExample: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    /// 示例名（可重复、不强制唯一；默认「示例 1」这类名字由 App 按界面语言生成）。
    public var name: String
    public var savedAt: Date
    public var statusCode: Int
    /// 状态码原因短语（`200 OK` 里的 `OK`；不认识的码为 nil，不写盘）。
    public var statusText: String?
    /// 已剔除敏感头的响应头（按名字不区分大小写排序，落盘稳定）。
    public var headers: [ResponseExampleHeader]
    /// 因敏感被丢弃的响应头条数（> 0 才写盘）。
    public var omittedSensitiveHeaderCount: Int
    /// 响应 Content-Type 原值（可能带 charset 等参数）。
    public var contentType: String?
    /// 响应体类型（分类结果；二进制 / 图片只记类型不存内容）。
    public var bodyKind: ResponseBodyKind
    /// 响应体文本前缀（二进制 / 图片响应为空）。
    public var bodyText: String
    /// 响应体被截断（只存了前 `maxBodyBytes` 个字节；`bodyByteCount` 是完整大小）。
    public var bodyTruncated: Bool
    /// 原始响应体总字节数。
    public var bodyByteCount: Int
    public var durationMs: Double?
    public var requestMethod: String?
    /// 请求 URL 快照（已脱敏）。
    public var requestURL: String?

    public init(
        id: UUID = UUID(),
        name: String,
        savedAt: Date = Date(),
        statusCode: Int,
        statusText: String? = nil,
        headers: [ResponseExampleHeader] = [],
        omittedSensitiveHeaderCount: Int = 0,
        contentType: String? = nil,
        bodyKind: ResponseBodyKind = .text,
        bodyText: String = "",
        bodyTruncated: Bool = false,
        bodyByteCount: Int? = nil,
        durationMs: Double? = nil,
        requestMethod: String? = nil,
        requestURL: String? = nil
    ) {
        self.id = id
        self.name = name
        self.savedAt = savedAt
        self.statusCode = statusCode
        self.statusText = statusText
        self.headers = headers
        self.omittedSensitiveHeaderCount = max(0, omittedSensitiveHeaderCount)
        self.contentType = contentType
        self.bodyKind = bodyKind
        self.bodyText = bodyText
        self.bodyTruncated = bodyTruncated
        self.bodyByteCount = max(bodyByteCount ?? bodyText.utf8.count, 0)
        self.durationMs = durationMs
        self.requestMethod = requestMethod
        self.requestURL = requestURL
    }

    enum CodingKeys: String, CodingKey {
        case id, name, savedAt, statusCode, statusText
        case headers, omittedSensitiveHeaderCount
        case contentType, bodyKind, bodyText, bodyTruncated, bodyByteCount
        case durationMs, requestMethod, requestURL
    }

    /// 容忍解码：缺字段 / 坏类型回退默认值；不是对象、或既没有 `name` 也没有 `savedAt` → 抛错（由外层逐条跳过）。
    public init(from decoder: Decoder) throws {
        guard let container = try? decoder.container(keyedBy: CodingKeys.self) else {
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "响应示例不是 JSON 对象"
            ))
        }
        let decodedName = try? container.decodeIfPresent(String.self, forKey: .name)
        let decodedSavedAt = try? container.decodeIfPresent(Date.self, forKey: .savedAt)
        // 两个识别字段都没有 → 当坏条目跳过（手改坏的占位对象不生成一条空示例）。
        guard decodedName != nil || decodedSavedAt != nil else {
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "响应示例缺少 name / savedAt"
            ))
        }
        self.id = (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.name = decodedName ?? "示例"
        self.savedAt = decodedSavedAt ?? Date()
        self.statusCode = (try? container.decodeIfPresent(Int.self, forKey: .statusCode)) ?? 0
        self.statusText = try? container.decodeIfPresent(String.self, forKey: .statusText)
        if let rawHeaders = try? container.decodeIfPresent([LossyResponseExampleHeader].self, forKey: .headers) {
            self.headers = rawHeaders.compactMap(\.value)
        } else {
            self.headers = []
        }
        self.omittedSensitiveHeaderCount = max((try? container.decodeIfPresent(Int.self, forKey: .omittedSensitiveHeaderCount)) ?? 0, 0)
        self.contentType = try? container.decodeIfPresent(String.self, forKey: .contentType)
        self.bodyKind = (try? container.decodeIfPresent(ResponseBodyKind.self, forKey: .bodyKind)) ?? .text
        self.bodyText = (try? container.decodeIfPresent(String.self, forKey: .bodyText)) ?? ""
        self.bodyTruncated = (try? container.decodeIfPresent(Bool.self, forKey: .bodyTruncated)) ?? false
        let decodedByteCount = try? container.decodeIfPresent(Int.self, forKey: .bodyByteCount)
        self.bodyByteCount = max(decodedByteCount ?? self.bodyText.utf8.count, 0)
        self.durationMs = try? container.decodeIfPresent(Double.self, forKey: .durationMs)
        self.requestMethod = try? container.decodeIfPresent(String.self, forKey: .requestMethod)
        self.requestURL = try? container.decodeIfPresent(String.self, forKey: .requestURL)
    }

    /// 只写有意义的键：nil / 0 / 空数组不写，保持集合 JSON 简洁稳定。
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(savedAt, forKey: .savedAt)
        try container.encode(statusCode, forKey: .statusCode)
        try container.encodeIfPresent(statusText, forKey: .statusText)
        if !headers.isEmpty {
            try container.encode(headers, forKey: .headers)
        }
        if omittedSensitiveHeaderCount > 0 {
            try container.encode(omittedSensitiveHeaderCount, forKey: .omittedSensitiveHeaderCount)
        }
        try container.encodeIfPresent(contentType, forKey: .contentType)
        try container.encode(bodyKind, forKey: .bodyKind)
        if !bodyText.isEmpty {
            try container.encode(bodyText, forKey: .bodyText)
        }
        if bodyTruncated {
            try container.encode(true, forKey: .bodyTruncated)
        }
        try container.encode(bodyByteCount, forKey: .bodyByteCount)
        try container.encodeIfPresent(durationMs, forKey: .durationMs)
        try container.encodeIfPresent(requestMethod, forKey: .requestMethod)
        try container.encodeIfPresent(requestURL, forKey: .requestURL)
    }
}

/// 响应示例里的一条响应头（已剔除敏感头）。
public struct ResponseExampleHeader: Codable, Hashable, Sendable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }

    enum CodingKeys: String, CodingKey {
        case name, value
    }

    /// 容忍解码：缺字段 / 坏类型 → name 为空串 / value 为空串。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? ""
        self.value = (try? container.decodeIfPresent(String.self, forKey: .value)) ?? ""
    }
}

/// 逐条容错解码响应头：不是对象的元素 / 没有名字的元素跳过。
private struct LossyResponseExampleHeader: Decodable {
    let value: ResponseExampleHeader?

    init(from decoder: Decoder) throws {
        guard let header = try? ResponseExampleHeader(from: decoder), !header.name.isEmpty else {
            value = nil
            return
        }
        value = header
    }
}

/// 逐条容错解码 `[ResponseExample]`：坏条目跳过（`APIRequest` 解码用）。
struct LossyResponseExample: Decodable {
    let value: ResponseExample?

    init(from decoder: Decoder) throws {
        value = try? ResponseExample(from: decoder)
    }
}
