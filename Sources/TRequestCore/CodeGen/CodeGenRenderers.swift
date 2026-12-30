import Foundation

/// 各语言的代码渲染（输入 = 与语言无关的 `CodeGenRequest`）。
enum CodeGenRenderers {

    // MARK: - cURL

    static func curl(_ model: CodeGenRequest) -> String {
        let isMultipart: Bool
        if case .multipart = model.body { isMultipart = true } else { isMultipart = false }

        var headerArgs: [String] = []
        for header in filteredHeaders(model) {
            headerArgs.append(headerArgument(header))
        }
        _ = isMultipart

        var bodyArgs: [String] = []
        switch model.body {
        case .none:
            break
        case .json(let text), .text(let text):
            bodyArgs.append(dataArgument(text))
        case .form(let fields):
            bodyArgs.append(dataArgument(encodeForm(fields)))
        case .multipart(let parts):
            for part in parts {
                switch part {
                case .text(let name, let value):
                    // 以 @ / < 开头的文本值会被 curl 当成文件：用双引号包起来表示字面文本。
                    var text = value
                    if text.hasPrefix("@") || text.hasPrefix("<") {
                        text = "\"\(text)\""
                    }
                    bodyArgs.append("-F \(CurlGenerator.shellQuote("\(name)=\(text)"))")
                case .file(let name, let path, let contentType):
                    var spec = "\(name)=@\(path)"
                    if let contentType, !contentType.isEmpty {
                        spec += ";type=\(contentType)"
                    }
                    bodyArgs.append("-F \(CurlGenerator.shellQuote(spec))")
                }
            }
        case .binary(let byteCount, _):
            bodyArgs.append("--data-binary \(CurlGenerator.shellQuote("<二进制请求体 \(byteCount) 字节（未包含）>"))")
        case .fileBacked(let byteCount):
            bodyArgs.append("--data-binary \(CurlGenerator.shellQuote("<请求体 \(byteCount) 字节已落盘，未包含>"))")
        }

        let methodFragment: String?
        switch model.method {
        case .get:
            methodFragment = bodyArgs.isEmpty ? nil : "-X GET"
        case .head:
            methodFragment = "-I"
        default:
            methodFragment = "-X \(model.method.rawValue)"
        }
        var headParts: [String] = []
        if let methodFragment { headParts.append(methodFragment) }
        headParts.append(CurlGenerator.shellQuote(model.urlString))
        let head = "curl " + headParts.joined(separator: " ")
        let rest = headerArgs + bodyArgs
        guard !rest.isEmpty else { return head }
        return head + " \\\n" + rest.map { "  \($0)" }.joined(separator: " \\\n")
    }

    private static func headerArgument(_ field: HeaderField) -> String {
        if field.value.isEmpty {
            return "-H \(CurlGenerator.shellQuote("\(field.name);"))"
        }
        return "-H \(CurlGenerator.shellQuote("\(field.name): \(field.value)"))"
    }

    private static func dataArgument(_ text: String) -> String {
        if text.hasPrefix("@") {
            return "--data-raw \(CurlGenerator.shellQuote(text))"
        }
        return "-d \(CurlGenerator.shellQuote(text))"
    }

    // MARK: - Swift（Foundation URLSession async/await）

    static func swift(_ model: CodeGenRequest) -> String {
        var lines: [String] = []
        lines.append("import Foundation")
        lines.append("")

        if case .multipart(let parts) = model.body, !parts.isEmpty {
            return swiftMultipart(model, parts: parts)
        }

        lines.append("var request = URLRequest(url: URL(string: \(CodeGenEscaping.swiftLiteral(model.urlString)))!)")
        lines.append("request.httpMethod = \(CodeGenEscaping.swiftLiteral(model.method.rawValue))")
        for header in filteredHeaders(model) {
            lines.append("request.setValue(\(CodeGenEscaping.swiftLiteral(header.value)), forHTTPHeaderField: \(CodeGenEscaping.swiftLiteral(header.name)))")
        }

        switch model.body {
        case .none, .multipart:
            break
        case .json(let text), .text(let text):
            lines.append("request.httpBody = Data(\(CodeGenEscaping.swiftLiteral(text)).utf8)")
        case .form(let fields):
            let encoded = encodeForm(fields)
            if !encoded.isEmpty {
                lines.append("request.httpBody = Data(\(CodeGenEscaping.swiftLiteral(encoded)).utf8)")
            }
        case .binary(let byteCount, let base64):
            if let base64 {
                lines.append("request.httpBody = Data(base64Encoded: \(CodeGenEscaping.swiftLiteral(base64)))")
            } else {
                lines.append("// 二进制请求体 \(byteCount) 字节（未内联）：请把它保存为本地文件后读取")
                lines.append("// request.httpBody = try Data(contentsOf: URL(fileURLWithPath: \"body.bin\"))")
            }
        case .fileBacked(let byteCount):
            lines.append("// 请求体较大（\(byteCount) 字节，已落盘，未内联）：请把它保存为本地文件后读取")
            lines.append("// request.httpBody = try Data(contentsOf: URL(fileURLWithPath: \"body.bin\"))")
            lines.append("// 更大的文件建议直接上传：URLSession.shared.upload(for: request, fromFile: URL(fileURLWithPath: \"body.bin\"))")
        }

        lines.append("")
        lines.append("let (data, response) = try await URLSession.shared.data(for: request)")
        lines.append("if let http = response as? HTTPURLResponse {")
        lines.append("    print(\"HTTP \\(http.statusCode)\")")
        lines.append("}")
        lines.append("print(String(data: data, encoding: .utf8) ?? \"\")")
        return lines.joined(separator: "\n")
    }

    private static func swiftMultipart(_ model: CodeGenRequest, parts: [CodeGenMultipartPart]) -> String {
        var lines: [String] = []
        lines.append("import Foundation")
        lines.append("")
        lines.append("let boundary = \"Boundary-\\(UUID().uuidString)\"")
        lines.append("var request = URLRequest(url: URL(string: \(CodeGenEscaping.swiftLiteral(model.urlString)))!)")
        lines.append("request.httpMethod = \(CodeGenEscaping.swiftLiteral(model.method.rawValue))")
        lines.append("request.setValue(\"multipart/form-data; boundary=\\(boundary)\", forHTTPHeaderField: \"Content-Type\")")
        for header in filteredHeaders(model) {
            lines.append("request.setValue(\(CodeGenEscaping.swiftLiteral(header.value)), forHTTPHeaderField: \(CodeGenEscaping.swiftLiteral(header.name)))")
        }
        lines.append("var body = Data()")
        lines.append("func appendBody(_ string: String) { body.append(Data(string.utf8)) }")
        for part in parts {
            switch part {
            case .text(let name, let value):
                lines.append("appendBody(\"--\" + boundary + \"\\r\\n\")")
                let disposition = "Content-Disposition: form-data; name=\"\(BodyEncoder.escapeHeaderValue(name))\"\r\n\r\n"
                lines.append("appendBody(\(CodeGenEscaping.swiftLiteral(disposition)))")
                lines.append("appendBody(\(CodeGenEscaping.swiftLiteral(value + "\r\n")))")
            case .file(let name, let path, let contentType):
                let resolvedCT = (contentType?.isEmpty ?? true) ? "application/octet-stream" : contentType!
                let filename = (path as NSString).lastPathComponent
                lines.append("appendBody(\"--\" + boundary + \"\\r\\n\")")
                let disposition = "Content-Disposition: form-data; name=\"\(BodyEncoder.escapeHeaderValue(name))\"; filename=\"\(BodyEncoder.escapeHeaderValue(filename))\"\r\nContent-Type: \(resolvedCT)\r\n\r\n"
                lines.append("appendBody(\(CodeGenEscaping.swiftLiteral(disposition)))")
                lines.append("body.append(try Data(contentsOf: URL(fileURLWithPath: \(CodeGenEscaping.swiftLiteral(path)))))")
                lines.append("appendBody(\"\\r\\n\")")
            }
        }
        lines.append("appendBody(\"--\" + boundary + \"--\\r\\n\")")
        lines.append("request.httpBody = body")
        lines.append("")
        lines.append("let (data, response) = try await URLSession.shared.data(for: request)")
        lines.append("if let http = response as? HTTPURLResponse {")
        lines.append("    print(\"HTTP \\(http.statusCode)\")")
        lines.append("}")
        lines.append("print(String(data: data, encoding: .utf8) ?? \"\")")
        return lines.joined(separator: "\n")
    }

    // MARK: - Python（requests）

    static func python(_ model: CodeGenRequest) -> String {
        var lines: [String] = []
        lines.append("import requests")
        lines.append("")
        lines.append("url = \(CodeGenEscaping.pythonLiteral(model.urlString))")

        var callArgs: [String] = ["url"]
        let headers = filteredHeaders(model)
        if !headers.isEmpty {
            lines.append("headers = {")
            for header in headers {
                lines.append("    \(CodeGenEscaping.pythonLiteral(header.name)): \(CodeGenEscaping.pythonLiteral(header.value)),")
            }
            lines.append("}")
            callArgs.append("headers=headers")
        }

        switch model.body {
        case .none:
            break
        case .json(let text):
            if let literal = CodeGenEscaping.pythonJSONLiteral(text) {
                lines.append("payload = \(literal)")
                callArgs.append("json=payload")
            } else {
                lines.append("data = \(CodeGenEscaping.pythonLiteral(text))")
                callArgs.append("data=data")
            }
        case .text(let text):
            lines.append("data = \(CodeGenEscaping.pythonLiteral(text))")
            callArgs.append("data=data")
        case .form(let fields):
            lines.append("data = \(pythonDictLiteral(fields))")
            callArgs.append("data=data")
        case .binary(let byteCount, let base64):
            if let base64, let data = Data(base64Encoded: base64) {
                lines.append("data = \(CodeGenEscaping.pythonBytesLiteral(data))")
            } else {
                lines.append("# 二进制请求体 \(byteCount) 字节（未内联）：请把它保存为 body.bin 后取消下一行注释")
                lines.append("# data = open(\"body.bin\", \"rb\").read()")
                lines.append("data = b\"\"")
            }
            callArgs.append("data=data")
        case .fileBacked(let byteCount):
            lines.append("# 请求体较大（\(byteCount) 字节，已落盘，未内联）：请把它保存为 body.bin 后取消下一行注释")
            lines.append("# data = open(\"body.bin\", \"rb\").read()")
            lines.append("data = b\"\"")
            callArgs.append("data=data")
        case .multipart(let parts):
            let textParts = parts.compactMap { part -> CodeGenFormField? in
                if case .text(let name, let value) = part { return CodeGenFormField(name: name, value: value) }
                return nil
            }
            let fileParts = parts.compactMap { part -> (name: String, path: String, contentType: String?)? in
                if case .file(let name, let path, let contentType) = part { return (name, path, contentType) }
                return nil
            }
            if fileParts.isEmpty {
                // 纯文本分片：requests 里用 files 带 (None, value) 才会发 multipart/form-data。
                lines.append("files = {")
                for field in textParts {
                    lines.append("    \(CodeGenEscaping.pythonLiteral(field.name)): (None, \(CodeGenEscaping.pythonLiteral(field.value))),")
                }
                lines.append("}")
                callArgs.append("files=files")
            } else {
                if !textParts.isEmpty {
                    lines.append("data = \(pythonDictLiteral(textParts))")
                    callArgs.append("data=data")
                }
                lines.append("files = {")
                for file in fileParts {
                    let filename = (file.path as NSString).lastPathComponent
                    var entry = "(\(CodeGenEscaping.pythonLiteral(filename)), open(\(CodeGenEscaping.pythonLiteral(file.path)), \"rb\")"
                    if let contentType = file.contentType, !contentType.isEmpty {
                        entry += ", \(CodeGenEscaping.pythonLiteral(contentType))"
                    }
                    entry += ")"
                    lines.append("    \(CodeGenEscaping.pythonLiteral(file.name)): \(entry),")
                }
                lines.append("}")
                callArgs.append("files=files")
            }
        }

        lines.append("response = requests.\(model.method.rawValue.lowercased())(\(callArgs.joined(separator: ", ")))")
        lines.append("print(response.status_code)")
        lines.append("print(response.text)")
        return lines.joined(separator: "\n")
    }

    private static func pythonDictLiteral(_ fields: [CodeGenFormField]) -> String {
        "{" + fields.map { "\(CodeGenEscaping.pythonLiteral($0.name)): \(CodeGenEscaping.pythonLiteral($0.value))" }.joined(separator: ", ") + "}"
    }

    // MARK: - JavaScript（Node 18+ fetch）

    static func javascript(_ model: CodeGenRequest) -> String {
        var lines: [String] = []
        lines.append("// Node 18+（内置 fetch，ESM：保存为 .mjs 或放在 type=module 的工程里）")
        if needsReadFile(model) {
            lines.append("import { readFile } from \"node:fs/promises\";")
        }
        lines.append("")
        lines.append("async function main() {")
        lines.append("  const url = \(CodeGenEscaping.jsLiteral(model.urlString));")

        let headers = filteredHeaders(model)
        if !headers.isEmpty {
            lines.append("  const headers = {")
            for header in headers {
                lines.append("    \(CodeGenEscaping.jsLiteral(header.name)): \(CodeGenEscaping.jsLiteral(header.value)),")
            }
            lines.append("  };")
        }

        var multipartVar: String?
        if case .multipart(let parts) = model.body, !parts.isEmpty {
            lines.append("  const form = new FormData();")
            for part in parts {
                switch part {
                case .text(let name, let value):
                    lines.append("  form.append(\(CodeGenEscaping.jsLiteral(name)), \(CodeGenEscaping.jsLiteral(value)));")
                case .file(let name, let path, let contentType):
                    let filename = (path as NSString).lastPathComponent
                    let blob: String
                    if let contentType, !contentType.isEmpty {
                        blob = "new Blob([await readFile(\(CodeGenEscaping.jsLiteral(path)))], { type: \(CodeGenEscaping.jsLiteral(contentType)) })"
                    } else {
                        blob = "new Blob([await readFile(\(CodeGenEscaping.jsLiteral(path)))])"
                    }
                    lines.append("  form.append(\(CodeGenEscaping.jsLiteral(name)), \(blob), \(CodeGenEscaping.jsLiteral(filename)));")
                }
            }
            multipartVar = "form"
        }

        lines.append("  const response = await fetch(url, {")
        lines.append("    method: \(CodeGenEscaping.jsLiteral(model.method.rawValue)),")
        if !headers.isEmpty {
            lines.append("    headers,")
        }
        if let multipartVar {
            lines.append("    body: \(multipartVar),")
        } else {
            switch model.body {
            case .none, .multipart:
                break
            case .json(let text), .text(let text):
                lines.append("    body: \(CodeGenEscaping.jsLiteral(text)),")
            case .form(let fields):
                lines.append("    body: \(CodeGenEscaping.jsLiteral(encodeForm(fields))),")
            case .binary(let byteCount, let base64):
                if let base64 {
                    lines.append("    body: Buffer.from(\(CodeGenEscaping.jsLiteral(base64)), \"base64\"),")
                } else {
                    lines.append("    // 二进制请求体 \(byteCount) 字节（未内联）：请把它保存为 body.bin 后取消下一行注释")
                    lines.append("    // body: await readFile(\"body.bin\"),")
                    lines.append("    body: new Uint8Array(),")
                }
            case .fileBacked(let byteCount):
                lines.append("    // 请求体较大（\(byteCount) 字节，已落盘，未内联）：请把它保存为 body.bin 后取消下一行注释")
                lines.append("    // 更大的文件建议用流：readFile(\"body.bin\") 会整份读入内存")
                lines.append("    body: await readFile(\"body.bin\"),")
            }
        }
        lines.append("  });")
        lines.append("  console.log(response.status);")
        lines.append("  console.log(await response.text());")
        lines.append("}")
        lines.append("")
        lines.append("main().catch((error) => {")
        lines.append("  console.error(error);")
        lines.append("  process.exit(1);")
        lines.append("});")
        return lines.joined(separator: "\n")
    }

    private static func needsReadFile(_ model: CodeGenRequest) -> Bool {
        switch model.body {
        case .multipart(let parts):
            return parts.contains { if case .file = $0 { return true } else { return false } }
        case .binary(_, let base64):
            return base64 == nil
        case .fileBacked:
            return true
        case .none, .json, .text, .form:
            return false
        }
    }

    // MARK: - 共用

    /// 除 multipart 外的场景原样输出；multipart 时去掉 Content-Type（boundary 由各语言自己生成，避免重复 / 错配）。
    private static func filteredHeaders(_ model: CodeGenRequest) -> [HeaderField] {
        if case .multipart = model.body {
            return model.headers.filter { $0.name.caseInsensitiveCompare("Content-Type") != .orderedSame }
        }
        return model.headers
    }

    private static func encodeForm(_ fields: [CodeGenFormField]) -> String {
        fields.map { field in
            BodyEncoder.percentEncode(field.name) + "=" + BodyEncoder.percentEncode(field.value)
        }.joined(separator: "&")
    }
}
