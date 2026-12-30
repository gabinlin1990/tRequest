import Foundation

/// 请求模式：普通 HTTP 请求，或 Server-Sent Events（事件流）。
///
/// 存在 `APIRequest.requestMode` 里（随 `collections/<id>.json` 进 Git）：
/// - 缺字段 / 未知值 → 回退 `.http`（旧项目文件行为不变）；
/// - 为 `.http` 时编码不写 `requestMode` 键（旧 JSON 字节不变，`schemaVersion` 不变）；
/// - 为 `.sse` 时写 `"requestMode": "sse"`。
///
/// `.sse` 只改「怎么发 / 怎么展示响应」：还是 GET 等普通 HTTP 方法、照样走变量解析 / 凭证注入 / 前置脚本；
/// 响应按事件流逐条解析展示、不落盘、不执行后置脚本与声明式断言（见 `SSEClient`）。
public enum RequestMode: String, Codable, CaseIterable, Sendable {
    /// 普通 HTTP 请求（默认；旧项目没有这个字段时按它算）。
    case http
    /// Server-Sent Events：响应是 `text/event-stream` 事件流。
    case sse

    /// 界面上的短名（分段选择器用）。
    public var displayName: String {
        switch self {
        case .http: return "HTTP"
        case .sse: return "SSE"
        }
    }

    /// 容忍解码：未知字符串回退 `.http`（不抛错）。
    public init(looseValue: String?) {
        self = looseValue.flatMap(RequestMode.init(rawValue:)) ?? .http
    }
}
