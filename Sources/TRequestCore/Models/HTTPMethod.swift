import Foundation

/// HTTP 方法。解码时遇到未知方法回退到 `GET`（配置容忍）。
public enum HTTPMethod: String, Codable, CaseIterable, Hashable, Sendable {
    case get = "GET"
    case post = "POST"
    case put = "PUT"
    case delete = "DELETE"
    case patch = "PATCH"
    case head = "HEAD"
    case options = "OPTIONS"

    /// 界面显示名（与线上方法名一致，避免歧义）。
    public var displayName: String { rawValue }

    /// 该方法是否通常带请求体（用于界面提示，不做强制限制）。
    public var allowsBody: Bool {
        switch self {
        case .get, .head, .options:
            return false
        case .post, .put, .patch, .delete:
            return true
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? "GET"
        // 大小写/空白不敏感，未知方法回退 GET。
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        self = HTTPMethod(rawValue: normalized) ?? .get
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}
