import Foundation

/// `CurlParser.parse(_:)` 的结果。
public struct CurlParseResult: Equatable, Sendable {
    /// 解析出的请求草稿；命令完全不是 curl 或有语法错误时为 nil。
    public var request: APIRequest?
    /// 不致命的问题（不支持的选项、被忽略的参数、-u 明文提醒等）：请求照样可用。
    public var warnings: [String]
    /// 致命错误：不是 curl 命令 / 引号没闭合 / 缺 URL / 选项缺参数等。
    public var errors: [String]

    public init(request: APIRequest? = nil, warnings: [String] = [], errors: [String] = []) {
        self.request = request
        self.warnings = warnings
        self.errors = errors
    }

    /// 解析成功（有请求、无致命错误）。
    public var isSuccess: Bool { request != nil && errors.isEmpty }
}

/// 把一条 `curl …` 命令解析成 `APIRequest` 草稿（纯逻辑、不联网、不读文件）。
///
/// 支持：多行反斜杠续行；shell 单引号 / 双引号 / `$'…'` ANSI-C 引号 / 反斜杠转义（含 `'\''`）；
/// `-X/--request`、`-H/--header`（`Name: value`、`Name;` / `Name:` 空值）、
/// `-d/--data/--data-ascii/--data-raw/--data-binary`（`@file` 忽略并警告，多个值用 `&` 连接）、
/// `--data-urlencode`、`-F/--form`（文本 / `@path` 文件 / `;type=`）、`-G/--get`（data 拼进 URL query）、
/// `--json`、`-u/--user`、`-A/--user-agent`、`-e/--referer`、`--url`、`-I/--head`、
/// `--max-time/-m`（警告忽略）、`--compressed` / `-k/--insecure` / `-L/--location`（警告忽略）。
///
/// 不支持的选项（`-o/--output`、`--proxy`、`--cert`、`--cookie` 等）只记 `warnings` 并尽量跳过它的参数，
/// 不当作错误。`-u user:pass` 因为模型里只有凭证引用 ID（没有存放凭证真值的地方），会转成
/// `Authorization: Basic <base64(user:pass)>` 请求头并附一条「明文会存进项目文件」的警告。
public enum CurlParser {

    // MARK: - 公开入口

    public static func parse(_ text: String) -> CurlParseResult {
        let normalized = CurlShellTokenizer.normalize(text)
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return CurlParseResult(errors: ["命令是空的：先粘贴一条 curl 命令"])
        }
        let tokenized = CurlShellTokenizer.tokenize(normalized)
        if !tokenized.errors.isEmpty {
            return CurlParseResult(errors: tokenized.errors)
        }
        var tokens = tokenized.tokens
        // 容忍文档里复制来的命令前面带个 `$ ` 提示符
        if tokens.first == "$" {
            tokens.removeFirst()
        }
        guard let first = tokens.first else {
            return CurlParseResult(errors: ["命令是空的：先粘贴一条 curl 命令"])
        }
        let executable = (first as NSString).lastPathComponent.lowercased()
        guard executable == "curl" || executable == "curl.exe" else {
            return CurlParseResult(errors: ["不是 curl 命令：应以 curl 开头（现在是「\(first)」）"])
        }

        var warnings: [String] = []
        var errors: [String] = []
        var method: HTTPMethod?
        var headMode = false
        var useGet = false
        var jsonRequested = false
        var hasDataOption = false
        var dataPieces: [String] = []
        var multipartParts: [MultipartPart] = []
        var headers: [KeyValueItem] = []
        var urlString: String?
        var extraURLCount = 0

        let args = Array(tokens.dropFirst())
        var index = 0

        // MARK: 小工具

        func addWarning(_ text: String) {
            warnings.append(text)
        }

        /// 校验并追加请求头（M1：与主路径 / 脚本共用 `HTTPHeaderValidation`）。非法头记 warning 并忽略。
        func appendHeader(name: String, value: String) {
            if let issue = HTTPHeaderValidation.issue(name: name, value: value) {
                addWarning("忽略非法请求头（\(issue)）：\(HTTPHeaderValidation.safeDisplay(name + ": " + value))")
                return
            }
            headers.append(KeyValueItem(key: name, value: value))
        }

        func noteURL(_ raw: String) {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return }
            if urlString == nil {
                urlString = value
            } else {
                extraURLCount += 1
            }
        }

        func addDataPiece(_ raw: String) {
            dataPieces.append(raw)
            hasDataOption = true
        }

        /// 取选项的参数（没有就用下一个 token）；缺参数记致命错误。
        func takeValue(for optionName: String) -> String? {
            guard index < args.count else {
                errors.append("选项 \(optionName) 缺少参数")
                return nil
            }
            let value = args[index]
            index += 1
            return value
        }

        func applyMethod(_ raw: String) {
            let upper = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if let parsed = HTTPMethod(rawValue: upper) {
                method = parsed
            } else {
                addWarning("不支持的 HTTP 方法「\(upper)」：已忽略 -X（tRequest 支持 GET / POST / PUT / PATCH / DELETE / HEAD / OPTIONS）")
            }
        }

        func applyHeader(_ raw: String) {
            let value = raw
            if value.hasPrefix("@") {
                addWarning("-H @文件 不受支持（不读取文件），已忽略：\(value)")
                return
            }
            if let colon = value.firstIndex(of: ":") {
                let name = String(value[..<colon]).trimmingCharacters(in: .whitespaces)
                let headerValue = String(value[value.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if name.isEmpty {
                    addWarning("忽略无效请求头：\(value)")
                } else {
                    appendHeader(name: name, value: headerValue)
                }
                return
            }
            if value.hasSuffix(";") {
                let name = String(value.dropLast()).trimmingCharacters(in: .whitespaces)
                if name.isEmpty {
                    addWarning("忽略无效请求头：\(value)")
                } else {
                    appendHeader(name: name, value: "")
                }
                return
            }
            addWarning("请求头缺少冒号，已忽略：\(value)")
        }

        /// `-d` 家族。`allowFileSyntax` 为 true 时 `@file` 按 curl 语法当文件（不支持，警告忽略）。
        func applyData(_ raw: String, allowFileSyntax: Bool, label: String) {
            if raw == "-" {
                addWarning("\(label) 从标准输入读数据不受支持，已忽略")
                return
            }
            if allowFileSyntax, raw.hasPrefix("@") {
                addWarning("\(label) 从文件读取不受支持（\(raw)），已忽略；请直接贴入文本")
                return
            }
            addDataPiece(raw)
        }

        func percentEncode(_ text: String) -> String {
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~")
            return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
        }

        /// `--data-urlencode`：`content` / `name=content` / `=content`；`@file`、`name@file` 不支持。
        func applyURLEncoded(_ raw: String) {
            let firstAt = raw.firstIndex(of: "@")
            let firstEq = raw.firstIndex(of: "=")
            if let firstAt, firstEq == nil || firstAt < firstEq! {
                addWarning("--data-urlencode 从文件读取不受支持（\(raw)），已忽略")
                return
            }
            if let eq = firstEq {
                let name = String(raw[..<eq])
                let content = String(raw[raw.index(after: eq)...])
                let encoded = percentEncode(content)
                addDataPiece(name.isEmpty ? encoded : "\(name)=\(encoded)")
            } else {
                addDataPiece(percentEncode(raw))
            }
        }

        /// `-F`：`key=value` 文本、`key=@path` 文件（可带 `;type=…`）；`key=<file` 不支持。
        func applyForm(_ raw: String) {
            guard let eq = raw.firstIndex(of: "=") else {
                addWarning("-F 需要 key=value 形式，已忽略：\(raw)")
                return
            }
            let name = String(raw[..<eq]).trimmingCharacters(in: .whitespaces)
            let content = String(raw[raw.index(after: eq)...])
            guard !name.isEmpty else {
                addWarning("-F 的字段名是空的，已忽略：\(raw)")
                return
            }
            if content.hasPrefix("@") {
                let spec = String(content.dropFirst())
                let fields = spec.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
                var path = fields.first ?? ""
                if path.count >= 2, path.hasPrefix("\""), path.hasSuffix("\"") {
                    path = String(path.dropFirst().dropLast())
                }
                var contentType: String?
                for field in fields.dropFirst() {
                    let trimmed = field.trimmingCharacters(in: .whitespaces)
                    let lower = trimmed.lowercased()
                    if lower.hasPrefix("type=") {
                        var ct = String(trimmed.dropFirst("type=".count)).trimmingCharacters(in: .whitespaces)
                        if ct.count >= 2, ct.hasPrefix("\""), ct.hasSuffix("\"") {
                            ct = String(ct.dropFirst().dropLast())
                        }
                        contentType = ct.isEmpty ? nil : ct
                    } else if lower.hasPrefix("filename=") {
                        addWarning("-F 的 filename= 参数已忽略（\(trimmed)）：文件分片用路径里的文件名")
                    } else if !trimmed.isEmpty {
                        addWarning("-F 的参数 \(trimmed) 不受支持，已忽略")
                    }
                }
                guard !path.isEmpty else {
                    addWarning("-F 的文件路径是空的，已忽略：\(raw)")
                    return
                }
                // M3：绝对路径 / `..` 穿越的文件片段要提醒（发送时会读取该文件；共享的 cURL 可能借此外传本机文件）。
                let isAbsolutePath = path.hasPrefix("/") || path.hasPrefix("~")
                let hasParentTraversal = path.split(separator: "/").contains("..")
                if isAbsolutePath || hasParentTraversal {
                    let kind = isAbsolutePath ? "绝对路径" : "上级目录（..）"
                    addWarning("-F 文件片段「\(name)」引用了\(kind)：\(path)——发送时会读取该文件内容，请确认来源可信")
                }
                multipartParts.append(.file(name: name, path: path, contentType: contentType))
            } else if content.hasPrefix("<") {
                addWarning("-F 的 name=<file（读文件当文本）不受支持，已忽略：\(raw)")
            } else {
                var value = content
                if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                    value = String(value.dropFirst().dropLast())
                }
                multipartParts.append(.text(name: name, value: value))
            }
        }

        func applyUser(_ raw: String) {
            var pair = raw
            if !raw.contains(":") {
                pair = raw + ":"
                addWarning("-u 没有带密码部分，按「user:」处理")
            }
            let token = Data(pair.utf8).base64EncodedString()
            headers.append(KeyValueItem(key: "Authorization", value: "Basic \(token)"))
            addWarning("-u 已转成 Authorization: Basic 请求头：base64 解码后就是明文账号密码，会随请求存进项目文件（项目约定凭证不落明文，建议导入后改用凭证引用：认证 tab → 新建凭证）")
        }

        func applyMaxTime(_ value: String) {
            addWarning("-m/--max-time \(value) 已忽略：超时时间在「设置」里统一配置（默认 60 秒）")
        }

        func applyInsecure() {
            addWarning("-k/--insecure 已忽略：tRequest 使用系统证书校验，不支持跳过证书验证")
        }

        func applyLocation() {
            addWarning("-L/--location 已忽略：tRequest 默认跟随重定向")
        }

        // MARK: 短选项

        /// curl 里要带一个参数的短选项（前 7 个支持；其余是已知但不支持的：警告并跳过参数）。
        let shortValueOptions: Set<Character> = [
            "X", "H", "d", "F", "u", "A", "e", "m",
            "o", "x", "U", "E", "b", "c", "T", "w", "D", "K", "C", "Y", "y", "z", "r", "Q", "t", "P"
        ]

        func applyShortValue(_ ch: Character, _ value: String) {
            switch ch {
            case "X": applyMethod(value)
            case "H": applyHeader(value)
            case "d": applyData(value, allowFileSyntax: true, label: "-d")
            case "F": applyForm(value)
            case "u": applyUser(value)
            case "A": appendHeader(name: "User-Agent", value: value)
            case "e": appendHeader(name: "Referer", value: value)
            case "m": applyMaxTime(value)
            case "o": addWarning("-o/--output \(value) 不受支持（响应直接显示在 tRequest 里），已忽略")
            case "x": addWarning("-x/--proxy \(value) 不受支持，已忽略：tRequest 走系统网络设置")
            case "U": addWarning("-U/--proxy-user 不受支持，已忽略")
            case "E": addWarning("-E/--cert \(value) 不受支持（客户端证书配置尚未接入），已忽略")
            case "b": addWarning("-b/--cookie \(value) 不受支持，已忽略；请改用 -H 'Cookie: …'")
            case "c": addWarning("-c/--cookie-jar \(value) 不受支持，已忽略")
            case "T": addWarning("-T/--upload-file \(value) 不受支持，已忽略")
            case "w": addWarning("-w/--write-out \(value) 不受支持，已忽略")
            case "D": addWarning("-D/--dump-header \(value) 不受支持，已忽略")
            case "K": addWarning("-K/--config \(value) 不受支持，已忽略")
            default: addWarning("选项 -\(ch) 不受支持（参数 \(value)），已忽略")
            }
        }

        func applyShortFlag(_ ch: Character) {
            switch ch {
            case "I": headMode = true
            case "G": useGet = true
            case "k": applyInsecure()
            case "L": applyLocation()
            case "s", "S", "v", "i", "f", "g", "N", "O", "J", "0", "4", "6", "Z", "#", "q", "j", "R", "n", "B", "a", "l":
                // 常见开关：对「发出什么请求」没有影响，静默忽略
                break
            default:
                addWarning("不支持的选项 -\(ch)，已忽略")
            }
        }

        func handleShortCluster(_ body: String, tokenLabel: String) {
            var position = body.startIndex
            while position < body.endIndex {
                let ch = body[position]
                if shortValueOptions.contains(ch) {
                    let remainder = String(body[body.index(after: position)...])
                    let value: String
                    if !remainder.isEmpty {
                        value = remainder
                    } else if let next = takeValue(for: tokenLabel) {
                        value = next
                    } else {
                        return
                    }
                    applyShortValue(ch, value)
                    return
                }
                applyShortFlag(ch)
                position = body.index(after: position)
            }
        }

        // MARK: 长选项

        /// curl 里有这些长选项、但 tRequest 不支持：警告并跳过它的参数。
        let unsupportedLongWithValue: Set<String> = [
            "output", "proxy", "proxy-user", "cert", "key", "cacert", "capath", "cookie", "cookie-jar",
            "connect-timeout", "retry", "retry-delay", "retry-max-time", "resolve", "interface",
            "limit-rate", "max-redirs", "max-filesize", "write-out", "output-dir", "dump-header",
            "config", "upload-file", "request-target", "trace", "trace-ascii", "netrc-file",
            "cert-type", "key-type", "pass", "ciphers", "aws-sigv4", "oauth2-bearer", "unix-socket",
            "abstract-unix-socket", "dns-servers", "local-port", "range", "continue-at", "time-cond",
            "keepalive-time", "expect100-timeout", "happy-eyeballs-timeout-ms", "noproxy", "preproxy",
            "socks4", "socks4a", "socks5", "socks5-hostname", "telnet-option", "ftp-port", "quote",
            "stderr", "variable"
        ]

        func handleLong(_ body: String) {
            let parts = body.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0]).lowercased()
            let inline: String? = parts.count > 1 ? String(parts[1]) : nil

            func value() -> String? {
                if let inline { return inline }
                return takeValue(for: "--\(name)")
            }

            func consumeValue() -> String? {
                if let inline { return inline }
                guard index < args.count else { return nil }
                let next = args[index]
                index += 1
                return next
            }

            switch name {
            case "request":
                if let v = value() { applyMethod(v) }
            case "header":
                if let v = value() { applyHeader(v) }
            case "data", "data-ascii":
                if let v = value() { applyData(v, allowFileSyntax: true, label: "--data") }
            case "data-raw":
                if let v = value() { applyData(v, allowFileSyntax: false, label: "--data-raw") }
            case "data-binary":
                if let v = value() { applyData(v, allowFileSyntax: true, label: "--data-binary") }
            case "data-urlencode":
                if let v = value() { applyURLEncoded(v) }
            case "json":
                jsonRequested = true
                if let v = value() { applyData(v, allowFileSyntax: true, label: "--json") }
            case "form":
                if let v = value() { applyForm(v) }
            case "get":
                useGet = true
            case "head":
                headMode = true
            case "user":
                if let v = value() { applyUser(v) }
            case "user-agent":
                if let v = value() { appendHeader(name: "User-Agent", value: v) }
            case "referer":
                if let v = value() { appendHeader(name: "Referer", value: v) }
            case "url":
                if let v = value() { noteURL(v) }
            case "max-time":
                if let v = value() { applyMaxTime(v) }
            case "compressed":
                addWarning("--compressed 已忽略：tRequest 会自动协商并解压响应压缩")
            case "location", "location-trusted":
                applyLocation()
            case "insecure":
                applyInsecure()
            // 静默忽略的无参数开关（对「发出什么请求」没有影响）
            case "silent", "show-error", "verbose", "include", "fail", "fail-with-body", "globoff",
                 "no-buffer", "progress-bar", "http1.0", "http1.1", "http2", "http2-prior-knowledge",
                 "http3", "http3-only", "tlsv1.0", "tlsv1.1", "tlsv1.2", "tlsv1.3", "ipv4", "ipv6",
                 "ipv4v6", "ipv6v4", "raw", "tr-encoding", "path-as-is", "ssl-no-revoke", "disable",
                 "styled-output", "basic", "remote-name", "remote-header-name", "junk-session-cookies",
                 "tcp-nodelay", "no-keepalive", "no-sessionid", "false-start", "suppress-connect-headers":
                break
            default:
                if unsupportedLongWithValue.contains(name) {
                    _ = consumeValue()
                    addWarning("不支持的选项 --\(name)，已忽略（连同它的参数）")
                } else if inline == nil, index < args.count {
                    // 未知选项：下一个参数既不是选项也不像 URL 时，当作它的参数跳掉
                    let next = args[index]
                    if !next.hasPrefix("-"), !CurlParser.looksLikeURL(next) {
                        index += 1
                        addWarning("不支持的选项 --\(name)，已忽略（连同它的参数 \(next)）")
                    } else {
                        addWarning("不支持的选项 --\(name)，已忽略")
                    }
                } else {
                    addWarning("不支持的选项 --\(name)，已忽略")
                }
            }
        }

        // MARK: 主循环

        while index < args.count {
            let token = args[index]
            index += 1

            if token == "--" {
                while index < args.count {
                    noteURL(args[index])
                    index += 1
                }
                break
            }
            if token.hasPrefix("--"), token.count > 2 {
                handleLong(String(token.dropFirst(2)))
            } else if token.hasPrefix("-"), token.count > 1, token != "-" {
                handleShortCluster(String(token.dropFirst()), tokenLabel: String(token.prefix(2)))
            } else {
                noteURL(token)
            }
        }

        // MARK: 收尾

        if errors.isEmpty {
            if urlString == nil {
                errors.append("没有找到 URL：curl 命令里要带要请求的地址")
            }
            if let method, method != .get, headMode, method != .head {
                addWarning("-I/--head 与 -X \(method.rawValue) 同时出现：按 -X \(method.rawValue) 处理")
            }
        }
        guard errors.isEmpty, var url = urlString?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty else {
            return CurlParseResult(request: nil, warnings: CurlParser.dedupe(warnings), errors: errors)
        }

        if extraURLCount > 0 {
            addWarning("一次只导入一个 URL：后面的 \(extraURLCount) 个 URL 已忽略")
        }
        if !url.contains("://") {
            url = "http://" + url
        } else if let schemeRange = url.range(of: "://") {
            // L2：协议白名单提醒（发送前 RequestPreparer 会直接拒绝非 http / https）。
            let scheme = String(url[..<schemeRange.lowerBound]).lowercased()
            if !HTTPURLPolicy.allowedSchemes.contains(scheme) {
                addWarning("URL 的协议「\(scheme)」不受支持：tRequest 只发送 \(HTTPURLPolicy.allowedSchemesText) 请求，请改成 http / https 后再发送")
            }
        }

        let explicitContentType = headers.last {
            $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame
        }?.value

        var body: RequestBody = .none
        if !multipartParts.isEmpty {
            if hasDataOption {
                addWarning("同时出现 -d/--data 和 -F：已按 -F 的 multipart 导入，-d 的数据被忽略")
            }
            if useGet {
                addWarning("-G/--get 与 -F 同时出现：multipart 请求体保持原样，没有拼进 URL")
            }
            body = .multipart(multipartParts)
        } else if hasDataOption {
            let joined = dataPieces.joined(separator: "&")
            if useGet {
                url = CurlParser.appendQuery(joined, to: url)
            } else {
                let contentType = explicitContentType
                    ?? (jsonRequested ? "application/json" : "application/x-www-form-urlencoded")
                body = .raw(text: joined, contentType: contentType)
            }
        }

        let resolvedMethod: HTTPMethod
        if let method {
            resolvedMethod = method
        } else if headMode {
            resolvedMethod = .head
        } else if useGet {
            resolvedMethod = .get
        } else if !multipartParts.isEmpty || hasDataOption {
            resolvedMethod = .post
        } else {
            resolvedMethod = .get
        }

        let request = APIRequest(
            name: CurlParser.suggestedName(for: url),
            method: resolvedMethod,
            url: url,
            queryItems: [],
            headers: headers,
            body: body,
            auth: .none
        )
        return CurlParseResult(request: request, warnings: CurlParser.dedupe(warnings), errors: [])
    }

    // MARK: - 工具

    /// 导入后的默认请求名：`host/path` 摘要（没有路径就只用 host）；解析不出 host 时退回「导入的请求」。
    public static func suggestedName(for url: String) -> String {
        guard let components = URLComponents(string: url), let host = components.host, !host.isEmpty else {
            return "导入的请求"
        }
        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        if path.isEmpty {
            return host
        }
        return host + path
    }

    /// 把一段 query 字符串接到 URL 后面（保留已有参数；处理末尾的 `?` / `&`）。
    static func appendQuery(_ query: String, to url: String) -> String {
        guard !query.isEmpty else { return url }
        if url.hasSuffix("?") || url.hasSuffix("&") { return url + query }
        if url.contains("?") { return url + "&" + query }
        return url + "?" + query
    }

    private static func looksLikeURL(_ token: String) -> Bool {
        if token.contains("://") { return true }
        if token.hasPrefix("/") || token.hasPrefix("www.") || token.hasPrefix("localhost") { return true }
        if let first = token.first, first.isLetter || first.isNumber {
            // `example.com/path` 这种省略 scheme 的地址也不当参数
            return token.contains(".") || token.contains("/")
        }
        return false
    }

    /// 去重保序（同名警告只说一次）。
    static func dedupe(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.filter { seen.insert($0).inserted }
    }
}

// MARK: - shell 词法

/// 按 POSIX shell 的引号 / 转义规则把一个 curl 命令拆成参数（不执行任何东西）。
enum CurlShellTokenizer {
    struct Output {
        var tokens: [String] = []
        var errors: [String] = []
    }

    /// 统一换行（CRLF / CR → LF），再吃掉「反斜杠 + 换行」的多行续行。
    static func normalize(_ input: String) -> String {
        let unified = input
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var result = ""
        result.reserveCapacity(unified.utf8.count)
        let chars = Array(unified)
        var i = 0
        while i < chars.count {
            if chars[i] == "\\", i + 1 < chars.count, chars[i + 1] == "\n" {
                i += 2
                continue
            }
            result.append(chars[i])
            i += 1
        }
        return result
    }

    static func tokenize(_ input: String) -> Output {
        var out = Output()
        let chars = Array(input)
        var i = 0
        var current = ""
        var started = false

        func finishToken() {
            if started {
                out.tokens.append(current)
                current = ""
                started = false
            }
        }

        while i < chars.count {
            let c = chars[i]
            if c == " " || c == "\t" || c == "\n" {
                finishToken()
                i += 1
                continue
            }
            if c == "#" && !started {
                // 注释到行尾
                while i < chars.count, chars[i] != "\n" {
                    i += 1
                }
                continue
            }
            started = true

            switch c {
            case "'":
                i += 1
                var closed = false
                while i < chars.count {
                    if chars[i] == "'" {
                        closed = true
                        i += 1
                        break
                    }
                    current.append(chars[i])
                    i += 1
                }
                if !closed { out.errors.append("单引号没有闭合") }

            case "\"":
                i += 1
                var closed = false
                while i < chars.count {
                    let d = chars[i]
                    if d == "\"" {
                        closed = true
                        i += 1
                        break
                    }
                    if d == "\\", i + 1 < chars.count {
                        let next = chars[i + 1]
                        if next == "\"" || next == "\\" || next == "$" || next == "`" {
                            current.append(next)
                            i += 2
                            continue
                        }
                        // 其余反斜杠原样保留（同 POSIX 双引号规则，Windows 路径不被吃掉）
                        current.append("\\")
                        i += 1
                        continue
                    }
                    current.append(d)
                    i += 1
                }
                if !closed { out.errors.append("双引号没有闭合") }

            case "\\":
                if i + 1 < chars.count {
                    current.append(chars[i + 1])
                    i += 2
                } else {
                    out.errors.append("反斜杠后面没有字符")
                    i += 1
                }

            case "$" where i + 1 < chars.count && chars[i + 1] == "'":
                // bash 的 ANSI-C 引号 $'…'（Chrome「Copy as cURL (bash)」会产出）
                i += 2
                var closed = false
                while i < chars.count {
                    let d = chars[i]
                    if d == "'" {
                        closed = true
                        i += 1
                        break
                    }
                    if d == "\\", i + 1 < chars.count {
                        let decoded = decodeANSIEscape(chars, at: i + 1)
                        current.append(decoded.text)
                        i = decoded.next
                        continue
                    }
                    current.append(d)
                    i += 1
                }
                if !closed { out.errors.append("$'…' 引号没有闭合") }

            default:
                current.append(c)
                i += 1
            }
        }
        finishToken()
        return out
    }

    /// 解码 `$'…'` 里 `\` 后面的一个转义序列；`index` 指向反斜杠后的字符。
    private static func decodeANSIEscape(_ chars: [Character], at index: Int) -> (text: String, next: Int) {
        let c = chars[index]
        switch c {
        case "n": return ("\n", index + 1)
        case "r": return ("\r", index + 1)
        case "t": return ("\t", index + 1)
        case "a": return ("\u{07}", index + 1)
        case "b": return ("\u{08}", index + 1)
        case "f": return ("\u{0C}", index + 1)
        case "v": return ("\u{0B}", index + 1)
        case "e", "E": return ("\u{1B}", index + 1)
        case "\\": return ("\\", index + 1)
        case "'": return ("'", index + 1)
        case "\"": return ("\"", index + 1)
        case "?": return ("?", index + 1)
        case "x":
            return decodeHexOrOctal(chars, start: index + 1, maxDigits: 2, hex: true, fallbackPrefix: "\\x")
        case "u":
            return decodeHexOrOctal(chars, start: index + 1, maxDigits: 4, hex: true, fallbackPrefix: "\\u")
        case "U":
            return decodeHexOrOctal(chars, start: index + 1, maxDigits: 8, hex: true, fallbackPrefix: "\\U")
        case "0"..."7":
            return decodeHexOrOctal(chars, start: index, maxDigits: 3, hex: false, fallbackPrefix: "\\")
        default:
            return (String(c), index + 1)
        }
    }

    private static func decodeHexOrOctal(
        _ chars: [Character],
        start: Int,
        maxDigits: Int,
        hex: Bool,
        fallbackPrefix: String
    ) -> (text: String, next: Int) {
        var digits = ""
        var i = start
        while i < chars.count, digits.count < maxDigits {
            let ch = chars[i]
            if hex {
                if ch.isHexDigit { digits.append(ch); i += 1 } else { break }
            } else {
                if let ascii = ch.asciiValue, ascii >= 48, ascii <= 55 { digits.append(ch); i += 1 } else { break }
            }
        }
        guard !digits.isEmpty else {
            return (fallbackPrefix, start)
        }
        let value = UInt32(digits, radix: hex ? 16 : 8) ?? 0
        if let scalar = UnicodeScalar(value) {
            return (String(Character(scalar)), i)
        }
        return ("", i)
    }
}
