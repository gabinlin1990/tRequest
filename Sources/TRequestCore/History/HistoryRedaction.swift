import Foundation

/// 历史记录（`.trequest/history/history.json`）的敏感信息脱敏（安全审计 M2）。
///
/// 历史是明文 JSON、落在项目目录下的 `.trequest/history/`（不进 Git，但同一台机器上其他人可读）。
/// 一条历史里的请求快照可能带着用户手写的 `Authorization` / `Cookie` 头，或变量解析后的 `finalURL`
///（`?api_key=…`、`{{cred:…}}` 展开的值）。脱敏规则：
///
/// 1. **请求头**：头名「敏感」时只保留字段名，值替换成 `redactedValue`（`••••`）；
///    空值不替换（没有可泄露的内容）。
/// 2. **query 参数**（`finalURL`、`request.url`、`request.queryItems`）：参数名敏感时值替换成 `redactedValue`，
///    其它参数原样保留（顺序、编码都不动）。
/// 3. **URL 里的 userinfo 密码**（`https://user:pass@host/`）：密码替换成 `redactedValue`。
/// 4. 其它字段原样保留（方法、请求名、环境名、状态码、耗时、响应预览……）。
///
/// 「敏感名」判定（`isSensitiveName`，大小写不敏感）：把名字按非字母数字字符切成段
///（`-` / `_` / `.` 等），**任意一段**命中下列词就算敏感——
/// `authorization` `cookie(s)` `token(s)` `secret(s)` `password` `passwd` `pwd` `apikey`
/// `key` `credential(s)` `signature` `sig` `auth` `bearer` `session` `sessionid`。
/// 这样 `Authorization`、`Proxy-Authorization`、`Cookie`、`Set-Cookie`、`X-Api-Key`、`api-key`、`X-Auth-Token`、
/// `X-Amz-Security-Token`、`X-Client-Secret`、`X-Session-Id` 都会命中；`Content-Type`、`X-Trace`、
/// `X-Request-Id`、`X-Monkey` 这类不含独立 `key` / `token` 段的不会误伤。
///
/// **不做脱敏**（写清边界）：请求体（可能是任意文本 / 表单里的 password 字段）、响应预览（只是响应体文本，
/// 不含响应头，所以不含 `Set-Cookie`）、环境名。需要更严格时请用凭证仓库而不是手写头。
///
/// **重放语义**：`.trequest/history/history.json` 里存的快照已脱敏 —— 重放历史**不会**带上旧凭据。
/// 值为 `redactedValue` 的敏感头：
/// - `RequestPreparer` 准备阶段会跳过并记一条 warning（不会把占位符当请求头发出去）；
/// - `RequestHistoryEntry.replayRequest`（App 重放 / 载入编辑器时用）会直接去掉这些头，由凭证引用或用户补上。
public enum HistoryRedaction {

    /// 脱敏后的占位值（历史文件里 / 界面里看到的就是它）。
    public static let redactedValue = "••••"

    /// 判定为敏感的名字段（全小写）。
    private static let sensitiveSegments: Set<String> = [
        "authorization", "cookie", "cookies", "token", "tokens", "secret", "secrets",
        "password", "passwd", "pwd", "apikey", "key", "credential", "credentials",
        "signature", "sig", "auth", "bearer", "session", "sessionid"
    ]

    /// 名字（请求头名 / query 参数名）是否敏感。按非字母数字切段，任意一段命中敏感词即算。
    public static func isSensitiveName(_ name: String) -> Bool {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        let segments = normalized.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return segments.contains { sensitiveSegments.contains($0) }
    }

    /// `name: value` 是不是「已脱敏的敏感头」（敏感名 + 值为占位符）。
    public static func isRedactedPlaceholder(name: String, value: String) -> Bool {
        isSensitiveName(name) && value == redactedValue
    }

    // MARK: - URL / query

    /// 把 URL 字符串里敏感 query 参数的值、以及 userinfo 里的密码替换成 `redactedValue`；其余原样保留。
    public static func maskURL(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        let userInfoMasked = maskUserInfoPassword(raw)

        guard let questionMark = userInfoMasked.firstIndex(of: "?") else { return userInfoMasked }
        let prefix = userInfoMasked[..<questionMark]
        var rest = userInfoMasked[userInfoMasked.index(after: questionMark)...]
        var fragment = ""
        if let hash = rest.firstIndex(of: "#") {
            fragment = String(rest[hash...])
            rest = rest[..<hash]
        }
        let maskedQuery = rest.split(separator: "&", omittingEmptySubsequences: false).map { pair -> String in
            guard let equals = pair.firstIndex(of: "=") else { return String(pair) }
            let name = String(pair[..<equals])
            let decodedName = name.removingPercentEncoding ?? name
            guard isSensitiveName(decodedName) else { return String(pair) }
            return name + "=" + redactedValue
        }.joined(separator: "&")
        return String(prefix) + "?" + maskedQuery + fragment
    }

    /// 把 `scheme://user:password@host…` 里的 password 替换成 `redactedValue`（没有 userinfo 密码时原样返回）。
    private static func maskUserInfoPassword(_ raw: String) -> String {
        guard let schemeRange = raw.range(of: "://") else { return raw }
        let afterScheme = raw[schemeRange.upperBound...]
        let authorityEnd = afterScheme.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? afterScheme.endIndex
        let authority = afterScheme[..<authorityEnd]
        guard let at = authority.lastIndex(of: "@") else { return raw }
        let userInfo = authority[..<at]
        guard let colon = userInfo.firstIndex(of: ":") else { return raw }
        let maskedAuthority = userInfo[..<colon] + ":" + redactedValue + authority[at...]
        return String(raw[..<schemeRange.upperBound]) + maskedAuthority + afterScheme[authorityEnd...]
    }

    // MARK: - 请求快照

    /// 返回脱敏后的请求快照副本（原对象不变）。幂等：已脱敏的值再脱敏一次结果相同。
    public static func redact(_ request: APIRequest) -> APIRequest {
        var copy = request
        copy.url = maskURL(request.url)
        copy.headers = request.headers.map { item in
            guard isSensitiveName(item.key), !item.value.isEmpty, item.value != redactedValue else { return item }
            var redacted = item
            redacted.value = redactedValue
            return redacted
        }
        copy.queryItems = request.queryItems.map { item in
            guard isSensitiveName(item.key), !item.value.isEmpty, item.value != redactedValue else { return item }
            var redacted = item
            redacted.value = redactedValue
            return redacted
        }
        return copy
    }

    /// 返回脱敏后的历史条目副本（`request` 快照、`url`、`finalURL` 都脱敏；其余字段原样）。
    public static func sanitize(_ entry: RequestHistoryEntry) -> RequestHistoryEntry {
        var copy = entry
        copy.request = redact(entry.request)
        copy.url = maskURL(entry.url)
        if let finalURL = entry.finalURL {
            copy.finalURL = maskURL(finalURL)
        }
        return copy
    }
}
