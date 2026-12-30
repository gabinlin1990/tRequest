import Foundation

/// `CurlGenerator` 的完整产物：可以直接粘贴到 shell 的命令 + 生成时的提醒（明文凭证、未解析占位符、二进制占位等）。
public struct CurlGeneration: Equatable, Sendable {
    public var command: String
    public var warnings: [String]

    public init(command: String, warnings: [String] = []) {
        self.command = command
        self.warnings = warnings
    }
}

/// 把 `APIRequest` 生成等价的可粘贴 cURL 命令（纯逻辑、不联网、不读文件）。
///
/// - 传 `environment`：先用环境变量把 `{{变量}}` 解析成最终值（未定义的原样保留并在 warnings 里提示）；
///   不传：草稿原值（含 `{{var}}`）原样带出。
/// - 全部参数用单引号包住，值里的 `'` 转义成 `'\''`；有多行参数时用 ` \` + 换行排版。
/// - 有请求头 / 请求体时多行，只有 URL（GET）时单行 `curl 'https://…'`。
/// - `GET` 不带 body 时省 `-X`；`HEAD` 用 `-I`；其余方法 `-X <METHOD>`；GET 带 body 时显式 `-X GET`。
/// - 请求头里的 `Authorization` / `Proxy-Authorization` 原样带出，并在 warnings 里提醒含明文凭证。
/// - `formUrlEncoded` 生成 `-d '<urlencoded 串>'`（与 tRequest 实际发出的字节一致）；
///   `multipart` 用 `-F 'key=value'` / `-F 'file=@path;type=…'`；
///   `binary` 用 `--data-binary` 占位文本（shell 里放不了二进制）并警告。
public enum CurlGenerator {

    // MARK: - 公开入口

    /// 生成 cURL 命令（只要命令字符串，不要 warnings）。
    public static func generate(_ request: APIRequest, environment: APIEnvironment? = nil) -> String {
        generateDetailed(request, environment: environment).command
    }

    /// 生成 cURL 命令 + 提醒。`environment` 传当前环境（用解析后的值）；`nil` 用草稿原值。
    public static func generateDetailed(_ request: APIRequest, environment: APIEnvironment? = nil) -> CurlGeneration {
        let resolver = VariableResolver(context: environment?.variableContext ?? [:])
        var warnings: [String] = []
        if let hint = RequestPreparer.diagnose(request, environment: environment).hint {
            warnings.append("含未解析占位符——\(hint)；命令里原样保留")
        }

        // URL（+ 启用的 query 参数）
        var urlString = resolver.resolve(request.url).trimmingCharacters(in: .whitespacesAndNewlines)
        let queryPairs: [(String, String)] = request.queryItems.compactMap { item in
            guard item.isUsable else { return nil }
            return (resolver.resolve(item.key), resolver.resolve(item.value))
        }
        if !queryPairs.isEmpty {
            if var components = URLComponents(string: urlString) {
                components.queryItems = (components.queryItems ?? []) + queryPairs.map {
                    URLQueryItem(name: $0.0, value: $0.1)
                }
                if let composed = components.url?.absoluteString {
                    urlString = composed
                }
            } else {
                let suffix = queryPairs.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
                urlString = CurlParser.appendQuery(suffix, to: urlString)
            }
        }

        // 请求头（同名头后者覆盖前者，与 RequestPreparer 一致）
        var headerFields: [HeaderField] = []
        for item in request.headers where item.isUsable {
            let key = resolver.resolve(item.key).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            let field = HeaderField(name: key, value: resolver.resolve(item.value))
            if let index = headerFields.lastIndex(where: { $0.name.caseInsensitiveCompare(field.name) == .orderedSame }) {
                headerFields[index] = field
            } else {
                headerFields.append(field)
            }
        }
        let hasExplicitContentType = headerFields.contains { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }

        // 请求体
        var bodyArgs: [String] = []
        var inferredContentType: String?
        switch request.body {
        case .none:
            break
        case .raw(let text, let contentType):
            let resolvedText = resolver.resolve(text)
            let resolvedContentType = resolver.resolve(contentType).trimmingCharacters(in: .whitespacesAndNewlines)
            if !resolvedContentType.isEmpty {
                inferredContentType = resolvedContentType
            }
            bodyArgs.append(dataArgument(resolvedText))
        case .formUrlEncoded(let items):
            let encoded = BodyEncoder.formURLEncodedString(items: items, resolver: resolver)
            inferredContentType = "application/x-www-form-urlencoded; charset=utf-8"
            bodyArgs.append(dataArgument(encoded))
        case .multipart(let parts):
            for part in parts {
                switch part {
                case .text(let name, let value):
                    let resolvedName = resolver.resolve(name)
                    var resolvedValue = resolver.resolve(value)
                    // curl 的 -F 里值以 @ / < 开头会被当成文件：用双引号包起来表示字面文本
                    if resolvedValue.hasPrefix("@") || resolvedValue.hasPrefix("<") {
                        resolvedValue = "\"\(resolvedValue)\""
                    }
                    bodyArgs.append("-F \(shellQuote("\(resolvedName)=\(resolvedValue)"))")
                case .file(let name, let path, let contentType):
                    let resolvedName = resolver.resolve(name)
                    let resolvedPath = resolver.resolve(path)
                    var spec = "\(resolvedName)=@\(resolvedPath)"
                    if let contentType {
                        let resolvedContentType = resolver.resolve(contentType).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !resolvedContentType.isEmpty {
                            spec += ";type=\(resolvedContentType)"
                        }
                    }
                    bodyArgs.append("-F \(shellQuote(spec))")
                }
            }
        case .binary(let base64):
            let cleaned = base64.trimmingCharacters(in: .whitespacesAndNewlines)
            let byteCount = Data(base64Encoded: cleaned, options: [.ignoreUnknownCharacters])?.count ?? 0
            inferredContentType = "application/octet-stream"
            bodyArgs.append("--data-binary \(shellQuote("<二进制请求体 \(byteCount) 字节（未包含）>"))")
            warnings.append("二进制请求体无法在 shell 命令里还原（\(byteCount) 字节）：已用占位文本代替，这条命令不能直接发原请求")
        case .binaryFile(let path, let byteCount, _):
            inferredContentType = "application/octet-stream"
            bodyArgs.append("--data-binary \(shellQuote("<二进制请求体 \(byteCount) 字节，文件 .trequest/\(path)>"))")
            warnings.append("二进制请求体是项目文件引用（.trequest/\(path)，\(byteCount) 字节）：已用占位文本代替，可改成 --data-binary @<文件路径>")
        }

        // 请求头参数（没显式写 Content-Type 时补上请求体实际会带的那个；multipart 由 curl 自己生成 boundary，不补）
        var headerArgs: [String] = headerFields.map(headerArgument)
        if !hasExplicitContentType, let inferredContentType, !inferredContentType.isEmpty {
            headerArgs.append(headerArgument(HeaderField(name: "Content-Type", value: inferredContentType)))
        }

        if headerFields.contains(where: { isAuthorizationHeader($0.name) }) {
            warnings.append("命令含 Authorization 请求头（明文凭证）：分享、贴 issue 或提交到仓库前请先脱敏")
        }

        let command = assemble(
            method: request.method,
            urlString: urlString,
            headerArgs: headerArgs,
            bodyArgs: bodyArgs
        )
        return CurlGeneration(command: command, warnings: CurlParser.dedupe(warnings))
    }

    /// 用已经解析好的 `RequestPreparation` 生成 cURL（变量已解析、query 已合并、body 已编码）。
    /// 注意：multipart 请求体的字节里带随机 boundary，会以 `--data-binary` 原文/占位形式带出——想生成 `-F` 形式请用带 `environment` 的重载。
    public static func generate(_ request: APIRequest, preparation: RequestPreparation) -> String {
        generateDetailed(request, preparation: preparation).command
    }

    public static func generateDetailed(_ request: APIRequest, preparation: RequestPreparation) -> CurlGeneration {
        var warnings: [String] = []
        if let hint = preparation.unresolvedHint {
            warnings.append("含未解析占位符——\(hint)；命令里原样保留")
        }

        var headerArgs: [String] = []
        var hasAuthorization = false
        for header in preparation.headers {
            if isAuthorizationHeader(header.name) { hasAuthorization = true }
            headerArgs.append(headerArgument(header))
        }
        if hasAuthorization {
            warnings.append("命令含 Authorization 请求头（明文凭证）：分享、贴 issue 或提交到仓库前请先脱敏")
        }

        var bodyArgs: [String] = []
        if let body = preparation.body {
            bodyArgs.append(contentsOf: dataArguments(for: body, warnings: &warnings))
        } else if let bodyFile = preparation.bodyFile {
            // 请求体已落盘（大请求体 / 含文件的 multipart / 大 base64）：小文件读回来按原逻辑处理，大文件只给占位。
            if bodyFile.byteCount <= preparationBodyReadLimit, let body = try? bodyFile.readAll() {
                bodyArgs.append(contentsOf: dataArguments(for: body, warnings: &warnings))
            } else {
                bodyArgs.append("--data-binary \(shellQuote("<请求体 \(bodyFile.byteCount) 字节已落盘，未包含>"))")
                warnings.append("请求体较大（\(bodyFile.byteCount) 字节，已落盘）：cURL 命令里用占位文本代替，这条命令不能直接发原请求")
            }
        }

        let command = assemble(
            method: preparation.method,
            urlString: preparation.url.absoluteString,
            headerArgs: headerArgs,
            bodyArgs: bodyArgs
        )
        return CurlGeneration(command: command, warnings: CurlParser.dedupe(warnings))
    }

    /// shell 单引号转义：`it's` → `'it'\''s'`。
    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - 内部

    private static func isAuthorizationHeader(_ name: String) -> Bool {
        name.caseInsensitiveCompare("Authorization") == .orderedSame
            || name.caseInsensitiveCompare("Proxy-Authorization") == .orderedSame
    }

    /// 用 `RequestPreparation` 生成 cURL 时最多读回多少字节的落盘请求体（超过只给占位，避免为一条命令把大文件读进内存）。
    static let preparationBodyReadLimit = 1024 * 1024

    /// 请求体字节 → `-d` / `--data-binary` 占位参数。
    private static func dataArguments(for body: Data, warnings: inout [String]) -> [String] {
        if let text = String(data: body, encoding: .utf8) {
            return [dataArgument(text)]
        }
        warnings.append("请求体不是 UTF-8 文本（\(body.count) 字节）：已用占位文本代替，这条命令不能直接发原请求")
        return ["--data-binary \(shellQuote("<二进制请求体 \(body.count) 字节（未包含）>"))"]
    }

    /// `-d '…'`；值以 `@` 开头时用 `--data-raw`（否则 curl 会当成读文件）。
    private static func dataArgument(_ text: String) -> String {
        if text.hasPrefix("@") {
            return "--data-raw \(shellQuote(text))"
        }
        return "-d \(shellQuote(text))"
    }

    /// 请求头参数：`-H 'Name: value'`；空值用 curl 的 `Name;` 写法（表示发送空值头）。
    private static func headerArgument(_ field: HeaderField) -> String {
        if field.value.isEmpty {
            return "-H \(shellQuote("\(field.name);"))"
        }
        return "-H \(shellQuote("\(field.name): \(field.value)"))"
    }

    private static func assemble(
        method: HTTPMethod,
        urlString: String,
        headerArgs: [String],
        bodyArgs: [String]
    ) -> String {
        let methodFragment: String?
        switch method {
        case .get:
            methodFragment = bodyArgs.isEmpty ? nil : "-X GET"
        case .head:
            methodFragment = "-I"
        default:
            methodFragment = "-X \(method.rawValue)"
        }

        var headParts: [String] = []
        if let methodFragment { headParts.append(methodFragment) }
        headParts.append(shellQuote(urlString))
        let head = headParts.joined(separator: " ")
        let rest = headerArgs + bodyArgs
        guard !rest.isEmpty else {
            return "curl \(head)"
        }
        return "curl \(head) \\\n" + rest.map { "  \($0)" }.joined(separator: " \\\n")
    }
}
