import Foundation

/// 把一条请求生成等价的目标语言代码片段（cURL / Swift / Python / JavaScript）。
///
/// 两个入口：
/// - **已解析请求**：`generate(language:preparation:)` / `generateDetailed(language:preparation:)`
///   用 `RequestPreparer.prepare` 的产物（最终 URL、最终请求头含认证注入、已编码请求体）。
///   请求体已落盘（`preparation.bodyFile`，大请求体 / 含文件的 multipart / 大 base64）时**不读回文件**，
///   只给字节数占位注释；multipart 已编码字节按原文（含随机 boundary）交给各语言，不做还原。
/// - **请求 + 环境**：`generate(language:request:environment:)` /
///   `generateDetailed(language:request:environment:)`，参照 `CurlGenerator.generateDetailed`：
///   自己用 `VariableResolver` 解析 `{{变量}}`、合并 query、按 `RequestBody` 形态生成更地道的代码
///   （Python `files=`、JS `FormData`、Swift 手写 multipart、form 字段 dict 等）。不读 multipart 文件、
///   不落临时文件；二进制请求体只在不超过 `CodeGenLimits.maxInlineBinaryBytes` 时内联 base64。
///
/// 通用规则：
/// - 未解析的占位符原样保留在代码里，并在 warnings 里提示；
/// - 含 `Authorization` / `Proxy-Authorization` 请求头时提示脱敏；
/// - 没有请求体就不生成请求体相关行（GET / HEAD / OPTIONS 等）；
/// - 生成的片段只读，不联网、不写文件。
public enum CodeGenerator {

    // MARK: - 公开入口（RequestPreparation）

    /// 用已经解析好的请求生成代码（只要片段字符串）。
    public static func generate(language: CodeSnippetLanguage, preparation: RequestPreparation) -> String {
        generateDetailed(language: language, preparation: preparation).snippet
    }

    /// 用已经解析好的请求生成代码 + 提醒。
    public static func generateDetailed(language: CodeSnippetLanguage, preparation: RequestPreparation) -> CodeGeneration {
        let model = model(from: preparation)
        return produce(language: language, model: model, unresolvedHint: preparation.unresolvedHint)
    }

    // MARK: - 公开入口（APIRequest + 环境）

    /// 便捷入口：直接给请求和环境变量，内部解析变量后生成代码（只要片段字符串）。
    public static func generate(
        language: CodeSnippetLanguage,
        request: APIRequest,
        environment: APIEnvironment? = nil
    ) -> String {
        generateDetailed(language: language, request: request, environment: environment).snippet
    }

    /// 便捷入口：直接给请求和环境变量，生成代码 + 提醒。
    public static func generateDetailed(
        language: CodeSnippetLanguage,
        request: APIRequest,
        environment: APIEnvironment? = nil
    ) -> CodeGeneration {
        let (model, hint) = model(from: request, environment: environment)
        return produce(language: language, model: model, unresolvedHint: hint)
    }

    // MARK: - 组装

    private static func produce(
        language: CodeSnippetLanguage,
        model: CodeGenRequest,
        unresolvedHint: String?
    ) -> CodeGeneration {
        let snippet: String
        switch language {
        case .curl: snippet = CodeGenRenderers.curl(model)
        case .swift: snippet = CodeGenRenderers.swift(model)
        case .python: snippet = CodeGenRenderers.python(model)
        case .javascript: snippet = CodeGenRenderers.javascript(model)
        }
        let warnings = warnings(for: language, model: model, unresolvedHint: unresolvedHint)
        return CodeGeneration(language: language, snippet: snippet, warnings: warnings)
    }

    private static func warnings(
        for language: CodeSnippetLanguage,
        model: CodeGenRequest,
        unresolvedHint: String?
    ) -> [String] {
        var warnings: [String] = []
        if let unresolvedHint {
            warnings.append("含未解析占位符——\(unresolvedHint)；代码里原样保留")
        }
        if model.headers.contains(where: { isAuthorizationHeader($0.name) }) {
            warnings.append("代码含 Authorization 请求头（明文凭证）：分享、贴 issue 或提交到仓库前请先脱敏")
        }
        switch model.body {
        case .binary(let byteCount, let base64):
            if language == .curl {
                warnings.append("二进制请求体无法在 shell 命令里还原（\(byteCount) 字节）：已用占位文本代替，这条命令不能直接发原请求")
            } else if base64 == nil {
                warnings.append("二进制请求体 \(byteCount) 字节超过内联上限（\(CodeGenLimits.maxInlineBinaryBytes) 字节）：代码里只给了占位注释，请按注释从文件读取")
            }
        case .fileBacked(let byteCount):
            warnings.append("请求体较大（\(byteCount) 字节，已落盘）：代码里用占位注释代替，请按注释从文件读取")
        case .none, .json, .text, .form, .multipart:
            break
        }
        return CurlParser.dedupe(warnings)
    }

    // MARK: - 模型：RequestPreparation

    static func model(from preparation: RequestPreparation) -> CodeGenRequest {
        let body: CodeGenBody
        if let file = preparation.bodyFile {
            body = .fileBacked(byteCount: file.byteCount)
        } else if let data = preparation.body {
            body = classify(data: data, contentType: preparation.headerValue(for: "Content-Type"))
        } else {
            body = .none
        }
        return CodeGenRequest(
            method: preparation.method,
            urlString: preparation.url.absoluteString,
            headers: preparation.headers,
            body: body,
            unresolvedHint: preparation.unresolvedHint
        )
    }

    /// 从已编码的请求体字节推断代码生成形态（不读文件）。
    static func classify(data: Data, contentType: String?) -> CodeGenBody {
        guard !data.isEmpty else { return .none }
        let ct = (contentType ?? "").lowercased()
        if ct.contains("multipart/form-data") {
            // 已编码 multipart 带随机 boundary：按原始字节（UTF-8 文本）交给各语言，请求头里已有 Content-Type。
            if let text = String(data: data, encoding: .utf8) { return .text(text) }
        } else if let text = String(data: data, encoding: .utf8) {
            if ct.contains("application/x-www-form-urlencoded") {
                return .form(parseFormFields(text))
            }
            if JSONTools.isJSONContentType(ct) || ct.isEmpty {
                if JSONTools.validateJSON(text).isValid { return .json(text) }
            }
            return .text(text)
        }
        if data.count <= CodeGenLimits.maxInlineBinaryBytes {
            return .binary(byteCount: data.count, base64: data.base64EncodedString())
        }
        return .binary(byteCount: data.count, base64: nil)
    }

    /// 解析 `application/x-www-form-urlencoded` 字符串成字段列表（解码 `+` 与 `%XX`）。
    static func parseFormFields(_ text: String) -> [CodeGenFormField] {
        guard !text.isEmpty else { return [] }
        var fields: [CodeGenFormField] = []
        for pair in text.split(separator: "&", omittingEmptySubsequences: true) {
            let raw = String(pair)
            let parts = raw.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = decodeFormComponent(String(parts.first ?? ""))
            let value = decodeFormComponent(parts.count > 1 ? String(parts[1]) : "")
            if name.isEmpty && value.isEmpty { continue }
            fields.append(CodeGenFormField(name: name, value: value))
        }
        return fields
    }

    private static func decodeFormComponent(_ component: String) -> String {
        let plusDecoded = component.replacingOccurrences(of: "+", with: " ")
        return plusDecoded.removingPercentEncoding ?? plusDecoded
    }

    // MARK: - 模型：APIRequest + 环境

    static func model(from request: APIRequest, environment: APIEnvironment?) -> (CodeGenRequest, String?) {
        let resolver = VariableResolver(context: environment?.variableContext ?? [:])
        let hint = RequestPreparer.diagnose(request, environment: environment).hint

        // URL + 启用的 query 参数（与 CurlGenerator 一致：先 URLComponents，拼不上再手动追加）
        var urlString = resolver.resolve(request.url).trimmingCharacters(in: .whitespacesAndNewlines)
        let queryPairs: [(String, String)] = request.queryItems.compactMap { item in
            guard item.isUsable else { return nil }
            let key = resolver.resolve(item.key)
            guard !key.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return (key, resolver.resolve(item.value))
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

        // 请求头（同名后者覆盖前者，与 RequestPreparer 一致）
        var headers: [HeaderField] = []
        for item in request.headers where item.isUsable {
            let key = resolver.resolve(item.key).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            let field = HeaderField(name: key, value: resolver.resolve(item.value))
            if let index = headers.lastIndex(where: { $0.name.caseInsensitiveCompare(field.name) == .orderedSame }) {
                headers[index] = field
            } else {
                headers.append(field)
            }
        }
        let hasExplicitContentType = headers.contains { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }

        var body: CodeGenBody = .none
        var inferredContentType: String?
        switch request.body {
        case .none:
            break
        case .raw(let text, let contentType):
            let resolvedText = resolver.resolve(text)
            let resolvedCT = resolver.resolve(contentType).trimmingCharacters(in: .whitespacesAndNewlines)
            if !resolvedText.isEmpty {
                if JSONTools.isJSONContentType(resolvedCT) && JSONTools.validateJSON(resolvedText).isValid {
                    body = .json(resolvedText)
                } else {
                    body = .text(resolvedText)
                }
                if !resolvedCT.isEmpty { inferredContentType = resolvedCT }
            }
        case .formUrlEncoded(let items):
            var fields: [CodeGenFormField] = []
            for item in items where item.isUsable {
                let key = resolver.resolve(item.key)
                guard !key.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                fields.append(CodeGenFormField(name: key, value: resolver.resolve(item.value)))
            }
            if !fields.isEmpty {
                body = .form(fields)
                inferredContentType = "application/x-www-form-urlencoded; charset=utf-8"
            }
        case .multipart(let parts):
            var mapped: [CodeGenMultipartPart] = []
            for part in parts {
                switch part {
                case .text(let name, let value):
                    mapped.append(.text(name: resolver.resolve(name), value: resolver.resolve(value)))
                case .file(let name, let path, let contentType):
                    let resolvedCT = contentType.map { resolver.resolve($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    mapped.append(.file(
                        name: resolver.resolve(name),
                        path: resolver.resolve(path),
                        contentType: (resolvedCT?.isEmpty ?? true) ? nil : resolvedCT
                    ))
                }
            }
            if !mapped.isEmpty {
                body = .multipart(mapped)
                // multipart 的 Content-Type（带 boundary）由各语言自己生成（-F / files= / FormData / Swift 手写），不在这里补。
            }
        case .binary(let base64):
            let cleaned = base64.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                if let data = Data(base64Encoded: cleaned, options: [.ignoreUnknownCharacters]) {
                    if !data.isEmpty {
                        if data.count <= CodeGenLimits.maxInlineBinaryBytes {
                            body = .binary(byteCount: data.count, base64: data.base64EncodedString())
                        } else {
                            body = .binary(byteCount: data.count, base64: nil)
                        }
                        inferredContentType = "application/octet-stream"
                    }
                } else {
                    body = .binary(byteCount: 0, base64: nil)
                    inferredContentType = "application/octet-stream"
                }
            }
        case .binaryFile(_, let byteCount, _):
            // 项目文件引用（`.trequest/files/<sha>.bin`）：不在代码里内联，按「超内联上限的二进制」给占位注释。
            body = .binary(byteCount: byteCount, base64: nil)
            inferredContentType = "application/octet-stream"
        }

        if !hasExplicitContentType, let inferredContentType, !inferredContentType.isEmpty {
            headers.append(HeaderField(name: "Content-Type", value: inferredContentType))
        }

        return (
            CodeGenRequest(
                method: request.method,
                urlString: urlString,
                headers: headers,
                body: body,
                unresolvedHint: hint
            ),
            hint
        )
    }

    // MARK: - 内部工具

    private static func isAuthorizationHeader(_ name: String) -> Bool {
        name.caseInsensitiveCompare("Authorization") == .orderedSame
            || name.caseInsensitiveCompare("Proxy-Authorization") == .orderedSame
    }
}
