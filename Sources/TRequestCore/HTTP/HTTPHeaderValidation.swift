import Foundation

/// 请求头校验（RFC 7230）：主请求路径、脚本桥接、cURL 解析共用**同一个**校验入口。
///
/// - **请求头名**（field-name）必须是 RFC 7230 §3.2.6 的 token：只允许 `tchar`
///   （`! # $ % & ' * + - . ^ _ ` | ~`、数字、大小写字母）；空名、空格、冒号、CR/LF、其它控制字符、
///   非 ASCII 字符一律非法。
/// - **请求头值**（field-value）不能含 CR / LF / NUL / 其它控制字符（`0x00...0x1F` 里只允许 HTAB `0x09`，
///   以及 DEL `0x7F`）；非 ASCII 可见字符放行（变量展开出的中文等）。
/// - 非法请求头**不发送**：`RequestPreparer` 解析后统一校验，非法的跳过并记进 `RequestPreparation.warnings`；
///   脚本 `request.setHeader` / `request.setHeaders` 直接报错（保持原有行为）；cURL `-H` 记 warning 并忽略。
///
/// 这是防 CRLF 请求头注入（例如环境变量里写 `x = "1\r\nX-Forwarded-For: 127.0.0.1"`）的唯一判定处，
/// 改规则只改这里。
public enum HTTPHeaderValidation {

    /// RFC 7230 `tchar`。
    private static let tokenCharacters: CharacterSet = {
        var set = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~")
        set.insert(charactersIn: "0123456789")
        set.insert(charactersIn: "abcdefghijklmnopqrstuvwxyz")
        set.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        return set
    }()

    /// 请求头名是否是合法 token（非空、只含 `tchar`）。
    public static func isValidName(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        return name.unicodeScalars.allSatisfy { tokenCharacters.contains($0) }
    }

    /// 请求头值是否合法：不含 CR / LF / NUL / 其它控制字符（HTAB 例外）。
    public static func isValidValue(_ value: String) -> Bool {
        for scalar in value.unicodeScalars {
            if scalar.value == 0x09 { continue } // HTAB 允许
            if scalar.value < 0x20 || scalar.value == 0x7F { return false }
        }
        return true
    }

    /// 是否含 CR 或 LF（注意 Swift 里 `"\r\n"` 是单个 Character，不能用 `contains("\r")`）。
    public static func containsLineBreak(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value == 0x0A || $0.value == 0x0D }
    }

    /// 校验一对请求头名 / 值；合法返回 nil，否则返回中文问题说明（界面 / 告警 / 脚本报错共用）。
    ///
    /// 调用方负责先按各自规则 trim 名字（`RequestPreparer` / 脚本都只 trim 名字里的空格）。
    public static func issue(name: String, value: String) -> String? {
        if name.isEmpty {
            return "请求头名称不能为空"
        }
        if containsLineBreak(name) {
            return "请求头名称不能包含换行或控制字符"
        }
        if !isValidName(name) {
            return "请求头名称含非法字符「\(safeDisplay(name))」（只允许 RFC 7230 token 字符，不能有空格、冒号或控制字符）"
        }
        if containsLineBreak(value) {
            return "请求头值不能包含换行或控制字符"
        }
        if !isValidValue(value) {
            return "请求头值包含非法控制字符"
        }
        return nil
    }

    /// 把可能含换行 / 控制字符的名字或值变成可安全写进告警 / 日志的短文本（控制字符转义成 `\r` `\n` `\xNN`）。
    public static func safeDisplay(_ text: String, limit: Int = 60) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0D: out += "\\r"
            case 0x0A: out += "\\n"
            case 0x09: out += "\\t"
            case 0x00..<0x20, 0x7F:
                out += String(format: "\\x%02X", scalar.value)
            default:
                out.unicodeScalars.append(scalar)
            }
            if out.count > limit {
                out += "…"
                break
            }
        }
        return out
    }
}

/// 发送请求时的 URL 协议白名单（安全审计 L2）。
///
/// 普通模式只允许 `http` / `https`：`file://`（本地文件读进响应体）、`ftp://`、`gopher://`、`data:` 等一律不发送。
/// WebSocket 模式（`RequestMode.websocket`）额外允许 `ws` / `wss`（`http` / `https` 照样接受，由
/// `WebSocketClient` 映射成 `ws` / `wss` 再握手）。`HTTPClient.send` / 重定向代理用的仍是 `isAllowed` /
/// `isAllowedScheme(_:)` 的 http(s) 白名单——WebSocket 的 `ws://` URL 不会被 HTTP 层发出去。
public enum HTTPURLPolicy {
    /// 允许的 URL 协议（全小写）。
    public static let allowedSchemes: Set<String> = ["http", "https"]
    /// WebSocket 握手额外允许的协议（只在 `RequestMode.websocket` 下放行）。
    public static let webSocketSchemes: Set<String> = ["ws", "wss"]

    /// 某个请求模式允许的协议：`.websocket` = `http` / `https` / `ws` / `wss`；其它模式 = `http` / `https`。
    public static func allowedSchemes(for mode: RequestMode) -> Set<String> {
        mode == .websocket ? allowedSchemes.union(webSocketSchemes) : allowedSchemes
    }

    public static func isAllowedScheme(_ scheme: String?) -> Bool {
        guard let scheme else { return false }
        return allowedSchemes.contains(scheme.lowercased())
    }

    /// 按请求模式判断协议：只有 `.websocket` 模式接受 `ws` / `wss`。
    public static func isAllowedScheme(_ scheme: String?, mode: RequestMode) -> Bool {
        guard let scheme else { return false }
        return allowedSchemes(for: mode).contains(scheme.lowercased())
    }

    public static func isAllowed(_ url: URL?) -> Bool {
        isAllowedScheme(url?.scheme)
    }

    /// 给错误 / 告警文案用。
    public static var allowedSchemesText: String { "http / https" }
}
