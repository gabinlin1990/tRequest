import Foundation

/// 请求模式：普通 HTTP 请求、Server-Sent Events（事件流），或 WebSocket（长连接消息通道）。
///
/// 存在 `APIRequest.requestMode` 里（随 `collections/<id>.json` 进 Git）：
/// - 缺字段 / 未知值 → 回退 `.http`（旧项目文件行为不变）；
/// - 为 `.http` 时编码不写 `requestMode` 键（旧 JSON 字节不变，`schemaVersion` 不变）；
/// - 为 `.sse` 时写 `"requestMode": "sse"`；为 `.websocket` 时写 `"requestMode": "websocket"`。
///
/// `.sse` 只改「怎么发 / 怎么展示响应」：还是 GET 等普通 HTTP 方法、照样走变量解析 / 凭证注入 / 前置脚本；
/// 响应按事件流逐条解析展示、不落盘、不执行后置脚本与声明式断言（见 `SSEClient`）。
///
/// `.websocket` 同样复用变量解析 / 请求头 / 凭证注入 / 继承 / Cookie 流程（全部进握手请求），
/// URL 额外允许 `ws` / `wss`（`http` / `https` 映射成 `ws` / `wss`），忽略请求体、握手固定 GET；
/// 连接之后的消息收发见 `WebSocketClient`（`TRequestCore/WebSocket/`）。
public enum RequestMode: String, Codable, CaseIterable, Sendable {
    /// 普通 HTTP 请求（默认；旧项目没有这个字段时按它算）。
    case http
    /// Server-Sent Events：响应是 `text/event-stream` 事件流。
    case sse
    /// WebSocket：握手升级后收发文本 / 二进制消息（`TRequestCore/WebSocket/`）。
    case websocket

    /// 界面上的短名（分段选择器用）。
    public var displayName: String {
        switch self {
        case .http: return "HTTP"
        case .sse: return "SSE"
        case .websocket: return "WebSocket"
        }
    }

    /// 容忍解码：未知字符串回退 `.http`（不抛错）。
    public init(looseValue: String?) {
        self = looseValue.flatMap(RequestMode.init(rawValue:)) ?? .http
    }
}
