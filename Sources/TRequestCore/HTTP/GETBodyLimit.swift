import Foundation

/// 「GET 带请求体」限制：macOS 的 URLSession / CFNetwork 在把请求发出去之前就直接拒绝
/// `GET` + 非空请求体（`NSURLErrorDomain` / `kCFErrorDomainCFNetwork` 错误码 -1103 `dataLengthExceedsMaximum`；
/// 系统文案「资源大小超过了最大值 / resource exceeds maximum size」，日志 `GET method must not have a body`）。
/// POST / PUT / PATCH / DELETE / OPTIONS / HEAD 带请求体不受影响，只有 GET 被拒。
///
/// tRequest 的取舍（不引 libcurl 兜底、不改「网络 = URLSession」）：**不拦发送**，只做两件事——
/// 1. 请求检测 `applies(to:)`：方法 == GET 且真的会带非空请求体（App 在请求编辑区显示一条轻提示 + 两个台阶按钮）；
/// 2. 错误识别 / 人话文案 `isSystemRejection(_:)` / `readableMessage(for:english:)`：App（`AppModel.describe`）、
///    Runner / CLI（`RunnerText.classifyTransportError`）共用，失败时把 -1103 翻成人话而不是系统那句「资源大小超过了最大值」。
public enum GETBodyLimit {

    // MARK: - 请求检测

    /// `request` 发出去时是不是「GET 带请求体」——会被系统网络栈拒绝。
    ///
    /// - 只有 `method == .get` 才算（其它 HTTP 方法带请求体系统都接受，HTML 规范里 GET 的体没有定义语义）；
    /// - 请求体要**真的非空**（`.none`、空 raw 文本、全是禁用条目的 urlencoded、空 multipart、空 binary 都不算，见 `RequestBody.isEmpty`）；
    /// - GraphQL over HTTP 总是生成 JSON 请求体（忽略 `request.body`），GET + GraphQL 同样算；
    /// - `.websocket` 握手固定 GET 且不发请求体、`.sse` 不发送请求体（App 发送前清空 body）→ 都不算。
    public static func applies(to request: APIRequest) -> Bool {
        guard request.method == .get else { return false }
        switch request.requestMode {
        case .websocket, .sse:
            return false
        case .http:
            break
        }
        if request.graphQL != nil { return true }
        return !request.body.isEmpty
    }

    // MARK: - 系统错误识别（-1103）

    /// `NSURLErrorDataLengthExceedsMaximum` / `kCFURLErrorDataLengthExceedsMaximum`（-1103）。
    public static let dataLengthExceedsMaximumCode = -1103

    /// CFNetwork 的错误域（`kCFErrorDomainCFNetwork` 的字面值）。
    public static let cfNetworkErrorDomain = "kCFErrorDomainCFNetwork"

    /// 错误链里是否有「系统网络栈拒绝 GET 带请求体」的 -1103。
    ///
    /// 认 `NSURLErrorDomain`（`URLError.Code.dataLengthExceedsMaximum`）与底层 `kCFErrorDomainCFNetwork`
    /// 两个域，并沿 `NSUnderlyingErrorKey` 往下找（URLSession 常把 CFNetwork 错误包在 underlying 里）。
    public static func isSystemRejection(_ error: Error) -> Bool {
        isSystemRejection(error as NSError)
    }

    private static func isSystemRejection(_ error: NSError) -> Bool {
        if error.code == dataLengthExceedsMaximumCode,
           error.domain == NSURLErrorDomain || error.domain == cfNetworkErrorDomain {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isSystemRejection(underlying)
        }
        return false
    }

    // MARK: - 人话文案（双语；Core 其它位置默认中文，App 按 `L10n.isChinese` 选语言）

    /// 中文文案：说明原因 + 两条出路（改 POST 重发 / 复制为 cURL 在终端发）。
    public static let messageChinese = "系统网络栈不支持 GET 带请求体（macOS URLSession 限制，错误 -1103）。可改为 POST 重发，或复制为 cURL 后在终端发送。"

    /// 英文文案（意思与中文一致）。
    public static let messageEnglish = "The system network stack does not allow a request body on GET (a macOS URLSession limitation, error -1103). Switch to POST and resend, or copy as cURL and send it from a terminal."

    /// 按语言取人话文案（`english == false` → 中文）。
    public static func message(english: Bool) -> String {
        english ? messageEnglish : messageChinese
    }

    /// 已知传输错误 → 人话；不是 -1103 返回 nil（调用方照旧走 `LocalizedError` / `localizedDescription`）。
    public static func readableMessage(for error: Error, english: Bool = false) -> String? {
        isSystemRejection(error) ? message(english: english) : nil
    }
}
