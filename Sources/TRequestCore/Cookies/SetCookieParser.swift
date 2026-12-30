import Foundation

/// `Set-Cookie` 响应头解析（RFC 6265 §5.2）+ 默认 path（§5.1.4）+ cookie-date 解析（§5.1.1）。
///
/// 纯函数、无状态、不抛错：非法头返回 `nil`（调用方跳过），不崩。
///
/// 规则摘要：
/// - `name=value; Attr=...`，按 `;` 分段（引号内的 `;` 不切）；值可以带引号（外层双引号去掉）、可以含 `=`；
/// - `Expires`：支持 IMF-fixdate（`Sun, 06 Nov 1994 08:49:37 GMT`）、RFC 850（`Sunday, 06-Nov-94 08:49:37 GMT`）、
///   asctime（`Sun Nov  6 08:49:37 1994`）及常见变体，按 RFC 6265 §5.1.1 的 token 算法解析（2 位年份：
///   70–99 → 19xx，0–69 → 20xx）；
/// - `Max-Age`：整数秒；**优先于 `Expires`**；`<= 0` → 立即过期（`expiresAt` = 1970-01-01，由 `CookieJar` 删旧 cookie）；
///   非法 `Max-Age` 忽略（退回 `Expires`）；
/// - `Domain`：前导点去掉、转小写；**主机是 IP 时 `Domain` 属性忽略**（保持 host-only）；
///   不是请求主机的后缀（`host == domain` 或 `host` 以 `.domain` 结尾）→ 整个 cookie 拒绝（返回 nil）；
/// - `Path`：非空且以 `/` 开头才用，否则用默认 path（请求 URL 的目录，RFC 6265 §5.1.4）；
/// - `Secure` / `HttpOnly` 是开关属性（不看值）；`SameSite` 原样保留成字符串；未知属性忽略。
///
/// 不做 public suffix 检查（没有 PSL）：`Domain=com` 这种只要后缀匹配就会收下——本地调试工具够用，文档写明。
public enum SetCookieParser {

    /// 解析一条 `Set-Cookie` 头。非法（空名 / 非法名 / 含控制字符 / Domain 不匹配请求主机 …）返回 nil。
    public static func parse(headerValue: String, requestURL: URL, now: Date = Date()) -> Cookie? {
        guard let rawHost = requestURL.host, !rawHost.isEmpty else { return nil }
        let host = normalizeHost(rawHost)
        guard !host.isEmpty else { return nil }

        let trimmedHeader = headerValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHeader.isEmpty else { return nil }

        let segments = splitOnSemicolon(trimmedHeader)
        guard let nameValueSegment = segments.first else { return nil }
        guard let equalsIndex = nameValueSegment.firstIndex(of: "=") else { return nil }

        let name = nameValueSegment[..<equalsIndex].trimmingCharacters(in: .whitespaces)
        guard isValidCookieName(name) else { return nil }

        var value = String(nameValueSegment[nameValueSegment.index(after: equalsIndex)...])
            .trimmingCharacters(in: .whitespaces)
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
            value = String(value.dropFirst().dropLast())
        }
        guard !value.containsControlCharacters else { return nil }

        var domain = host
        var hostOnly = true
        var path: String?
        var expiresAt: Date?
        var maxAge: Int?
        var secure = false
        var httpOnly = false
        var sameSite: String?

        for segment in segments.dropFirst() {
            let part = segment.trimmingCharacters(in: .whitespaces)
            guard !part.isEmpty else { continue }
            let attrName: String
            let attrValue: String
            if let eq = part.firstIndex(of: "=") {
                attrName = part[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
                attrValue = part[part.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            } else {
                attrName = part.lowercased()
                attrValue = ""
            }
            switch attrName {
            case "expires":
                if let date = parseDate(attrValue) {
                    expiresAt = date
                }
            case "max-age":
                if let seconds = parseMaxAge(attrValue) {
                    maxAge = seconds
                }
            case "domain":
                var candidate = attrValue
                while candidate.hasPrefix(".") { candidate.removeFirst() }
                while candidate.hasSuffix(".") { candidate.removeLast() }
                candidate = candidate.lowercased()
                guard !candidate.isEmpty else { continue }
                if isIPAddress(host) {
                    // RFC 6265 §5.3 step 6：请求主机是 IP → Domain 属性忽略，保持 host-only。
                    continue
                }
                // 后缀匹配（点边界）；不匹配请求主机 → 整个 cookie 拒绝。
                guard domainMatches(host: host, domain: candidate) else { return nil }
                domain = candidate
                hostOnly = false
            case "path":
                if attrValue.hasPrefix("/") {
                    path = attrValue
                }
            case "secure":
                secure = true
            case "httponly":
                httpOnly = true
            case "samesite":
                let normalized = attrValue.trimmingCharacters(in: .whitespaces)
                if !normalized.isEmpty { sameSite = normalized }
            default:
                continue
            }
        }

        // Max-Age 优先于 Expires。
        if let maxAge {
            expiresAt = maxAge <= 0 ? Date(timeIntervalSince1970: 0) : now.addingTimeInterval(TimeInterval(maxAge))
        }

        return Cookie(
            name: name,
            value: value,
            domain: domain,
            hostOnly: hostOnly,
            path: path ?? defaultPath(for: requestURL),
            expiresAt: expiresAt,
            secure: secure,
            httpOnly: httpOnly,
            sameSite: sameSite,
            createdAt: now,
            raw: trimmedHeader
        )
    }

    /// 默认 cookie-path（RFC 6265 §5.1.4）：请求 URL 路径的「目录」部分。
    ///
    /// `/a/b/c` → `/a/b`；`/a/` → `/a`；`/a` → `/`；`/` → `/`；空 / 不以 `/` 开头 → `/`。
    public static func defaultPath(for url: URL) -> String {
        let requestPath = requestPath(of: url)
        guard requestPath.hasPrefix("/"), !requestPath.isEmpty else { return "/" }
        guard let lastSlash = requestPath.lastIndex(of: "/") else { return "/" }
        if lastSlash == requestPath.startIndex { return "/" }
        let directory = String(requestPath[requestPath.startIndex..<lastSlash])
        return directory.isEmpty ? "/" : directory
    }

    /// 请求 URL 的路径（保留末尾斜杠；`URL.path` 会吃掉 `/a/` 的尾斜杠，`/api/` 这种 path 匹配会错）。
    /// 空路径归一成 `/`。
    static func requestPath(of url: URL) -> String {
        let path = url.path(percentEncoded: false)
        return path.isEmpty ? "/" : path
    }

    // MARK: - cookie-date（RFC 6265 §5.1.1）

    /// 解析 `Expires` 的日期字符串；认不出来返回 nil。
    public static func parseDate(_ raw: String) -> Date? {
        let tokens = tokenizeDate(raw)
        guard !tokens.isEmpty else { return nil }

        var hour: Int?
        var minute: Int?
        var second: Int?
        var day: Int?
        var month: Int?
        var year: Int?

        for token in tokens {
            if hour == nil, let time = parseTimeToken(token) {
                (hour, minute, second) = time
            } else if day == nil, let numeric = parseNumberToken(token), numeric.count <= 2, let d = Int(numeric), (1...31).contains(d) {
                day = d
            } else if month == nil, let m = parseMonthToken(token) {
                month = m
            } else if year == nil, let numeric = parseNumberToken(token), numeric.count >= 2, numeric.count <= 4, let y = Int(numeric) {
                year = y
            }
        }

        guard let hour, let minute, let second, let day, let month, var year else { return nil }
        guard hour <= 23, minute <= 59, second <= 59, day >= 1, day <= 31 else { return nil }
        if year >= 70, year <= 99 {
            year += 1900
        } else if year >= 0, year <= 69 {
            year += 2000
        }
        guard year >= 1601 else { return nil }

        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        components.timeZone = TimeZone(secondsFromGMT: 0)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let date = calendar.date(from: components) else { return nil }
        // 2024-02-31 这种「校准后月份变了」的日期不认。
        let check = calendar.dateComponents([.year, .month, .day], from: date)
        guard check.year == year, check.month == month, check.day == day else { return nil }
        return date
    }

    private static func isDateDelimiter(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return v == 0x09 || (0x20...0x2F).contains(v) || (0x3B...0x40).contains(v) || (0x5B...0x60).contains(v) || (0x7B...0x7E).contains(v)
    }

    private static func tokenizeDate(_ raw: String) -> [String] {
        var tokens: [String] = []
        var current = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            if isDateDelimiter(scalar) {
                if !current.isEmpty {
                    tokens.append(String(current))
                    current = String.UnicodeScalarView()
                }
            } else {
                current.append(scalar)
            }
        }
        if !current.isEmpty { tokens.append(String(current)) }
        return tokens
    }

    private static func isDigit(_ scalar: Unicode.Scalar) -> Bool { (0x30...0x39).contains(scalar.value) }

    /// 数字 token？（全数字，返回原串）
    private static func parseNumberToken(_ token: String) -> String? {
        guard !token.isEmpty, token.unicodeScalars.allSatisfy({ isDigit($0) }) else { return nil }
        return token
    }

    /// `H+:M+:S+`（允许前面有非数字前缀、后面有非数字尾巴，RFC 6265 的宽松规则）。
    private static func parseTimeToken(_ token: String) -> (Int, Int, Int)? {
        let scalars = Array(token.unicodeScalars)
        var index = 0
        while index < scalars.count, !isDigit(scalars[index]) { index += 1 }
        func readNumber() -> Int? {
            var digits = 0
            var value = 0
            while index < scalars.count, isDigit(scalars[index]), digits < 2 {
                value = value * 10 + Int(scalars[index].value - 0x30)
                index += 1
                digits += 1
            }
            return digits > 0 ? value : nil
        }
        guard let hour = readNumber() else { return nil }
        guard index < scalars.count, scalars[index] == ":" else { return nil }
        index += 1
        guard let minute = readNumber() else { return nil }
        guard index < scalars.count, scalars[index] == ":" else { return nil }
        index += 1
        guard let second = readNumber() else { return nil }
        return (hour, minute, second)
    }

    private static let monthNames = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    private static func parseMonthToken(_ token: String) -> Int? {
        let prefix = token.lowercased().prefix(3)
        guard prefix.count == 3, let index = monthNames.firstIndex(of: String(prefix)) else { return nil }
        return index + 1
    }

    /// `Max-Age`：可选 `-` + 数字（RFC 6265 §5.2.2）。合法返回整数（可能为负），非法 nil。
    private static func parseMaxAge(_ raw: String) -> Int? {
        var text = raw.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        var negative = false
        if text.hasPrefix("-") {
            negative = true
            text.removeFirst()
        }
        guard !text.isEmpty, text.unicodeScalars.allSatisfy({ isDigit($0) }) else { return nil }
        // 溢出按饱和处理：超大正数 = 永不过期（远期），超大负数 = 立即过期。
        let value = Int(text) ?? Int.max / 2
        return negative ? -value : value
    }

    // MARK: - 小工具

    /// 主机规范化：小写、去掉末尾的点。
    static func normalizeHost(_ host: String) -> String {
        var normalized = host.lowercased()
        while normalized.hasSuffix(".") { normalized.removeLast() }
        return normalized
    }

    /// 域名后缀匹配（RFC 6265 §5.1.3）：`host == domain` 或 `host` 以 `.domain` 结尾。两边都是小写。
    static func domainMatches(host: String, domain: String) -> Bool {
        if host == domain { return true }
        return host.hasSuffix("." + domain)
    }

    /// 是不是 IP 字面量（IPv4 四段数字，或含 `:` 的 IPv6）。
    static func isIPAddress(_ host: String) -> Bool {
        if host.contains(":") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.count <= 3 && part.unicodeScalars.allSatisfy { isDigit($0) } && (Int(part) ?? 999) <= 255
        }
    }

    /// Cookie 名：RFC 6265 token（`!#$%&'*+-.^_`|~` + 字母数字），非空。
    static func isValidCookieName(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        for scalar in name.unicodeScalars {
            let v = scalar.value
            let isAlphaNumeric = (0x30...0x39).contains(v) || (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v)
            if isAlphaNumeric { continue }
            switch scalar {
            case "!", "#", "$", "%", "&", "'", "*", "+", "-", ".", "^", "_", "`", "|", "~":
                continue
            default:
                return false
            }
        }
        return true
    }

    /// 按 `;` 切段，但不在双引号内切。
    private static func splitOnSemicolon(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        for char in text {
            if char == "\"" {
                inQuotes.toggle()
                current.append(char)
            } else if char == ";", !inQuotes {
                result.append(current)
                current = ""
            } else {
                current.append(char)
            }
        }
        result.append(current)
        return result
    }
}

private extension String {
    /// 是否含控制字符（NUL / CR / LF / 其它 C0 与 DEL）。
    var containsControlCharacters: Bool {
        unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }
}
