import Foundation

/// 断言种类：脚本 `assert.*`（运行期收集）与声明式断言规则（配置里写）共用。
public enum AssertionKind: Equatable, Hashable, Sendable {
    case statusEquals
    case statusIsOk
    case statusInRange
    case jsonPathExists
    case jsonPathEquals
    case headerExists
    case headerEquals
    case responseTime
    case bodyContains
    case fail
    /// 配置文件里出现、当前版本不认识的类型（保留原文，执行时产出失败结果而不是崩）。
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "statusEquals": self = .statusEquals
        case "statusIsOk": self = .statusIsOk
        case "statusInRange": self = .statusInRange
        case "jsonPathExists": self = .jsonPathExists
        case "jsonPathEquals": self = .jsonPathEquals
        case "headerExists": self = .headerExists
        case "headerEquals": self = .headerEquals
        case "responseTime", "responseTimeLessThan": self = .responseTime
        case "bodyContains": self = .bodyContains
        case "fail": self = .fail
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .statusEquals: return "statusEquals"
        case .statusIsOk: return "statusIsOk"
        case .statusInRange: return "statusInRange"
        case .jsonPathExists: return "jsonPathExists"
        case .jsonPathEquals: return "jsonPathEquals"
        case .headerExists: return "headerExists"
        case .headerEquals: return "headerEquals"
        case .responseTime: return "responseTime"
        case .bodyContains: return "bodyContains"
        case .fail: return "fail"
        case .unknown(let raw): return raw
        }
    }

    /// 中文名（界面 / 报告展示用）。
    public var displayName: String {
        switch self {
        case .statusEquals: return "状态码等于"
        case .statusIsOk: return "状态码为 2xx"
        case .statusInRange: return "状态码在范围内"
        case .jsonPathExists: return "JSONPath 存在"
        case .jsonPathEquals: return "JSONPath 等于"
        case .headerExists: return "响应头存在"
        case .headerEquals: return "响应头等于"
        case .responseTime: return "响应耗时小于阈值"
        case .bodyContains: return "响应体包含文本"
        case .fail: return "主动失败"
        case .unknown: return "不支持的断言"
        }
    }
}

extension AssertionKind: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        self.init(rawValue: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// 一条断言的执行结果（脚本 `assert.*` 与声明式断言产出同一模型）。
public struct AssertionOutcome: Equatable, Sendable, Codable {
    /// 断言名：脚本断言是 `jsonPath($.code)` 这类标签；声明式断言取规则的自定义名或类型名。
    public let name: String
    public let kind: AssertionKind
    public let passed: Bool
    /// 中文说明（通过说明或失败原因）。
    public let message: String
    /// 实际值（字符串化；拿不到时为 nil）。
    public let actual: String?
    /// 期望值（字符串化；存在性断言为 nil）。
    public let expected: String?
    /// JSONPath 断言的路径（其它断言为 nil）。
    public let path: String?

    public init(
        name: String,
        kind: AssertionKind,
        passed: Bool,
        message: String,
        actual: String? = nil,
        expected: String? = nil,
        path: String? = nil
    ) {
        self.name = name
        self.kind = kind
        self.passed = passed
        self.message = message
        self.actual = actual
        self.expected = expected
        self.path = path
    }
}

/// 声明式断言规则（可 Codable 写进项目 JSON）。
///
/// 容忍解码：缺字段 / 未知字段 / 未知 `type` 都不崩（未知类型保留成 `.unknown`，执行时产出失败结果提醒用户）。
public struct AssertionRule: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var type: AssertionKind
    /// 自定义展示名；nil 时用类型名。
    public var name: String?
    public var enabled: Bool
    /// `statusEquals`：期望状态码。
    public var status: Int?
    /// `statusInRange`：最小状态码（含）。
    public var minStatus: Int?
    /// `statusInRange`：最大状态码（含）。
    public var maxStatus: Int?
    /// `jsonPathExists` / `jsonPathEquals`：JSONPath 表达式。
    public var path: String?
    /// `jsonPathEquals` / `headerEquals`：期望值（字符串；比较时数字 / 布尔按字符串形式兜底）。
    public var expected: String?
    /// `headerExists` / `headerEquals`：响应头名（不区分大小写）。
    public var header: String?
    /// `responseTimeLessThan`：耗时阈值（毫秒，含等于算通过）。
    public var maxMs: Double?
    /// `bodyContains`：响应体要包含的文本。
    public var text: String?

    public init(
        id: UUID = UUID(),
        type: AssertionKind,
        name: String? = nil,
        enabled: Bool = true,
        status: Int? = nil,
        minStatus: Int? = nil,
        maxStatus: Int? = nil,
        path: String? = nil,
        expected: String? = nil,
        header: String? = nil,
        maxMs: Double? = nil,
        text: String? = nil
    ) {
        self.id = id
        self.type = type
        self.name = name
        self.enabled = enabled
        self.status = status
        self.minStatus = minStatus
        self.maxStatus = maxStatus
        self.path = path
        self.expected = expected
        self.header = header
        self.maxMs = maxMs
        self.text = text
    }

    enum CodingKeys: String, CodingKey {
        case id, type, name, enabled, status, minStatus, maxStatus, path, expected, header, maxMs, text
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let rawID = try? container.decodeIfPresent(String.self, forKey: .id),
           let parsed = UUID(uuidString: rawID) {
            id = parsed
        } else {
            id = UUID()
        }
        let rawType = (try? container.decodeIfPresent(String.self, forKey: .type)) ?? ""
        type = AssertionKind(rawValue: rawType)
        name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? nil
        enabled = (try? container.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        status = (try? container.decodeIfPresent(Int.self, forKey: .status)) ?? nil
        minStatus = (try? container.decodeIfPresent(Int.self, forKey: .minStatus)) ?? nil
        maxStatus = (try? container.decodeIfPresent(Int.self, forKey: .maxStatus)) ?? nil
        path = (try? container.decodeIfPresent(String.self, forKey: .path)) ?? nil
        expected = (try? container.decodeIfPresent(String.self, forKey: .expected)) ?? nil
        header = (try? container.decodeIfPresent(String.self, forKey: .header)) ?? nil
        maxMs = (try? container.decodeIfPresent(Double.self, forKey: .maxMs)) ?? nil
        text = (try? container.decodeIfPresent(String.self, forKey: .text)) ?? nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id.uuidString, forKey: .id)
        try container.encode(type.rawValue, forKey: .type)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encode(enabled, forKey: .enabled)
        try container.encodeIfPresent(status, forKey: .status)
        try container.encodeIfPresent(minStatus, forKey: .minStatus)
        try container.encodeIfPresent(maxStatus, forKey: .maxStatus)
        try container.encodeIfPresent(path, forKey: .path)
        try container.encodeIfPresent(expected, forKey: .expected)
        try container.encodeIfPresent(header, forKey: .header)
        try container.encodeIfPresent(maxMs, forKey: .maxMs)
        try container.encodeIfPresent(text, forKey: .text)
    }
}
