import XCTest
@testable import TRequestCore

final class CodeGeneratorTests: XCTestCase {

    // MARK: - 辅助

    private func environment(_ pairs: [(String, String)]) -> APIEnvironment {
        APIEnvironment(
            name: "Test",
            variables: pairs.map { KeyValueItem(key: $0.0, value: $0.1) }
        )
    }

    private func gen(_ language: CodeSnippetLanguage, _ request: APIRequest, _ env: APIEnvironment? = nil) -> CodeGeneration {
        CodeGenerator.generateDetailed(language: language, request: request, environment: env)
    }

    // MARK: - 语言枚举

    func testLanguageEnumCoversFourTargets() {
        XCTAssertEqual(CodeSnippetLanguage.allCases, [.curl, .swift, .python, .javascript])
        XCTAssertEqual(CodeSnippetLanguage.curl.displayName, "cURL")
        XCTAssertEqual(CodeSnippetLanguage.swift.displayName, "Swift")
        XCTAssertEqual(CodeSnippetLanguage.python.displayName, "Python")
        XCTAssertEqual(CodeSnippetLanguage.javascript.displayName, "JavaScript")
        XCTAssertEqual(CodeSnippetLanguage.python.fileExtension, "py")
        XCTAssertEqual(CodeSnippetLanguage(rawValue: "swift"), .swift)
    }

    // MARK: - GET（无请求体）

    func testCurlGetHasNoMethodOrBody() {
        let request = APIRequest(method: .get, url: "https://api.example.com/users")
        let snippet = gen(.curl, request).snippet
        XCTAssertEqual(snippet, "curl 'https://api.example.com/users'")
        XCTAssertFalse(snippet.contains("-X"))
        XCTAssertFalse(snippet.contains("-d"))
    }

    func testSwiftGetHasNoBodyAndUsesAsyncURLSession() {
        let request = APIRequest(
            method: .get,
            url: "https://api.example.com/users",
            headers: [KeyValueItem(key: "Accept", value: "application/json")]
        )
        let snippet = gen(.swift, request).snippet
        XCTAssertTrue(snippet.contains("import Foundation"))
        XCTAssertTrue(snippet.contains("var request = URLRequest(url: URL(string: \"https://api.example.com/users\")!)"))
        XCTAssertTrue(snippet.contains("request.httpMethod = \"GET\""))
        XCTAssertTrue(snippet.contains("request.setValue(\"application/json\", forHTTPHeaderField: \"Accept\")"))
        XCTAssertTrue(snippet.contains("let (data, response) = try await URLSession.shared.data(for: request)"))
        XCTAssertTrue(snippet.contains("print(\"HTTP \\(http.statusCode)\")"))
        XCTAssertFalse(snippet.contains("httpBody"))
    }

    func testPythonGetUsesRequestsGet() {
        let request = APIRequest(method: .get, url: "https://api.example.com/users")
        let snippet = gen(.python, request).snippet
        XCTAssertTrue(snippet.contains("import requests"))
        XCTAssertTrue(snippet.contains("url = \"https://api.example.com/users\""))
        XCTAssertTrue(snippet.contains("response = requests.get(url)"))
        XCTAssertTrue(snippet.contains("print(response.status_code)"))
        XCTAssertTrue(snippet.contains("print(response.text)"))
        XCTAssertFalse(snippet.contains("headers ="))
        XCTAssertFalse(snippet.contains("data="))
    }

    func testJavaScriptGetUsesFetchInAsyncMain() {
        let request = APIRequest(method: .get, url: "https://api.example.com/users")
        let snippet = gen(.javascript, request).snippet
        XCTAssertTrue(snippet.contains("// Node 18+"))
        XCTAssertTrue(snippet.contains("async function main() {"))
        XCTAssertTrue(snippet.contains("const url = \"https://api.example.com/users\";"))
        XCTAssertTrue(snippet.contains("const response = await fetch(url, {"))
        XCTAssertTrue(snippet.contains("method: \"GET\","))
        XCTAssertTrue(snippet.contains("console.log(await response.text());"))
        XCTAssertTrue(snippet.contains("main().catch((error) => {"))
        XCTAssertFalse(snippet.contains("body:"))
        XCTAssertFalse(snippet.contains("readFile"))
    }

    // MARK: - POST JSON

    private func jsonRequest() -> APIRequest {
        APIRequest(
            method: .post,
            url: "https://api.example.com/users",
            headers: [KeyValueItem(key: "X-Trace", value: "abc")],
            body: .raw(text: "{\n  \"name\": \"张三\"\n}", contentType: "application/json")
        )
    }

    func testCurlPostJSON() {
        let snippet = gen(.curl, jsonRequest()).snippet
        XCTAssertTrue(snippet.contains("-X POST"))
        XCTAssertTrue(snippet.contains("-H 'Content-Type: application/json'"))
        XCTAssertTrue(snippet.contains("-H 'X-Trace: abc'"))
        XCTAssertTrue(snippet.contains("-d '{\n  \"name\": \"张三\"\n}'"))
        XCTAssertTrue(snippet.contains(" \\\n"))
    }

    func testSwiftPostJSONMultilineBodyLiteral() {
        let snippet = gen(.swift, jsonRequest()).snippet
        XCTAssertTrue(snippet.contains("request.httpMethod = \"POST\""))
        XCTAssertTrue(snippet.contains("request.setValue(\"application/json\", forHTTPHeaderField: \"Content-Type\")"))
        XCTAssertTrue(snippet.contains("request.setValue(\"abc\", forHTTPHeaderField: \"X-Trace\")"))
        XCTAssertTrue(snippet.contains("request.httpBody = Data(\"\"\"\n{\n  \"name\": \"张三\"\n}\n\"\"\".utf8)"))
    }

    func testPythonPostJSONUsesJSONLiteral() {
        let snippet = gen(.python, jsonRequest()).snippet
        XCTAssertTrue(snippet.contains("url = \"https://api.example.com/users\""))
        XCTAssertTrue(snippet.contains("\"Content-Type\": \"application/json\","))
        XCTAssertTrue(snippet.contains("\"X-Trace\": \"abc\","))
        XCTAssertTrue(snippet.contains("payload = {\"name\": \"张三\"}"))
        XCTAssertTrue(snippet.contains("response = requests.post(url, headers=headers, json=payload)"))
    }

    func testJavaScriptPostJSONUsesTemplateLiteral() {
        let snippet = gen(.javascript, jsonRequest()).snippet
        XCTAssertTrue(snippet.contains("const headers = {"))
        XCTAssertTrue(snippet.contains("\"X-Trace\": \"abc\","))
        XCTAssertTrue(snippet.contains("method: \"POST\","))
        XCTAssertTrue(snippet.contains("body: `{\n  \"name\": \"张三\"\n}`,"))
        XCTAssertTrue(snippet.contains("headers,"))
    }

    func testMethodWithoutBodyStillEmitsMethod() {
        let request = APIRequest(method: .post, url: "https://api.example.com/ping")
        let swift = gen(.swift, request).snippet
        XCTAssertTrue(swift.contains("request.httpMethod = \"POST\""))
        XCTAssertFalse(swift.contains("httpBody"))
        let python = gen(.python, request).snippet
        XCTAssertTrue(python.contains("requests.post(url)"))
        let js = gen(.javascript, request).snippet
        XCTAssertTrue(js.contains("method: \"POST\","))
        XCTAssertFalse(js.contains("body:"))
        let curl = gen(.curl, request).snippet
        XCTAssertEqual(curl, "curl -X POST 'https://api.example.com/ping'")
    }

    // MARK: - query + 环境变量解析

    func testEnvironmentResolutionMergesQueryIntoURL() {
        let request = APIRequest(
            method: .get,
            url: "{{baseUrl}}/users",
            queryItems: [
                KeyValueItem(key: "page", value: "{{page}}"),
                KeyValueItem(key: "disabled", value: "x", enabled: false)
            ]
        )
        let env = environment([("baseUrl", "https://api.example.com"), ("page", "2")])
        let swift = gen(.swift, request, env).snippet
        XCTAssertTrue(swift.contains("URL(string: \"https://api.example.com/users?page=2\")!"))
        XCTAssertFalse(swift.contains("{{"))
        XCTAssertFalse(swift.contains("disabled="))
        let python = gen(.python, request, env).snippet
        XCTAssertTrue(python.contains("url = \"https://api.example.com/users?page=2\""))
        let js = gen(.javascript, request, env).snippet
        XCTAssertTrue(js.contains("const url = \"https://api.example.com/users?page=2\";"))
        let curl = gen(.curl, request, env).snippet
        XCTAssertTrue(curl.contains("'https://api.example.com/users?page=2'"))
        XCTAssertTrue(gen(.curl, request, env).warnings.isEmpty)
    }

    func testUnresolvedPlaceholdersKeptWithWarning() {
        let request = APIRequest(
            method: .get,
            url: "https://api.example.com/{{missing}}",
            headers: [KeyValueItem(key: "Authorization", value: "Bearer {{token}}")]
        )
        for language in CodeSnippetLanguage.allCases {
            let result = gen(language, request)
            XCTAssertTrue(result.snippet.contains("Bearer {{token}}"), "\(language) 应原样保留未解析占位符")
            XCTAssertTrue(result.warnings.contains { $0.contains("未解析占位符") }, "\(language) 应提示未解析占位符")
            XCTAssertTrue(result.warnings.contains { $0.contains("Authorization") && $0.contains("脱敏") }, "\(language) 应提示明文凭证")
        }
    }

    // MARK: - 请求头转义

    func testHeaderValueEscapingPerLanguage() {
        let tricky = "a \"quoted\" \\ value"
        let request = APIRequest(
            method: .get,
            url: "https://api.example.com/h",
            headers: [KeyValueItem(key: "X-Note", value: tricky)]
        )
        let swift = gen(.swift, request).snippet
        XCTAssertTrue(swift.contains("request.setValue(\"a \\\"quoted\\\" \\\\ value\", forHTTPHeaderField: \"X-Note\")"))
        let python = gen(.python, request).snippet
        XCTAssertTrue(python.contains("\"X-Note\": \"a \\\"quoted\\\" \\\\ value\","))
        let js = gen(.javascript, request).snippet
        XCTAssertTrue(js.contains("\"X-Note\": \"a \\\"quoted\\\" \\\\ value\","))
        let curl = gen(.curl, request).snippet
        XCTAssertTrue(curl.contains("-H 'X-Note: a \"quoted\" \\ value'"))
    }

    // MARK: - 请求体文本转义

    func testMultilineTextBodyEscapingPerLanguage() {
        let text = "line1 \"quoted\" \\ backslash\nline2"
        let request = APIRequest(
            method: .post,
            url: "https://api.example.com/raw",
            body: .raw(text: text, contentType: "text/plain")
        )
        let swift = gen(.swift, request).snippet
        // 多行字面量里反斜杠要翻倍（顺带挡住 \( 插值），引号不用转义
        XCTAssertTrue(swift.contains("request.httpBody = Data(\"\"\"\nline1 \"quoted\" \\\\ backslash\nline2\n\"\"\".utf8)"))
        let python = gen(.python, request).snippet
        XCTAssertTrue(python.contains("data = \"line1 \\\"quoted\\\" \\\\ backslash\\nline2\""))
        let js = gen(.javascript, request).snippet
        XCTAssertTrue(js.contains("body: `line1 \"quoted\" \\\\ backslash\nline2`,"))
        let curl = gen(.curl, request).snippet
        XCTAssertTrue(curl.contains("-d 'line1 \"quoted\" \\ backslash\nline2'"))
    }

    func testSwiftFallsBackToEscapedLiteralWhenMultilineUnsafe() {
        let text = "has \"\"\" triple and \r carriage"
        let request = APIRequest(
            method: .post,
            url: "https://api.example.com/raw",
            body: .raw(text: text, contentType: "text/plain")
        )
        let snippet = gen(.swift, request).snippet
        XCTAssertTrue(snippet.contains("request.httpBody = Data(\"has \\\"\\\"\\\" triple and \\r carriage\".utf8)"))
        XCTAssertFalse(snippet.contains("\"\"\"\n"))
    }

    // MARK: - form-urlencoded

    func testFormUrlEncodedBodyPerLanguage() {
        let request = APIRequest(
            method: .post,
            url: "https://api.example.com/login",
            body: .formUrlEncoded([
                KeyValueItem(key: "user", value: "a b"),
                KeyValueItem(key: "note", value: "x&y=z"),
                KeyValueItem(key: "off", value: "1", enabled: false),
                KeyValueItem(key: "   ", value: "empty-key")
            ])
        )
        let python = gen(.python, request).snippet
        XCTAssertTrue(python.contains("\"Content-Type\": \"application/x-www-form-urlencoded; charset=utf-8\","))
        XCTAssertTrue(python.contains("data = {\"user\": \"a b\", \"note\": \"x&y=z\"}"))
        XCTAssertTrue(python.contains("response = requests.post(url, headers=headers, data=data)"))
        XCTAssertFalse(python.contains("off"))

        let swift = gen(.swift, request).snippet
        XCTAssertTrue(swift.contains("request.httpBody = Data(\"user=a%20b&note=x%26y%3Dz\".utf8)"))

        let js = gen(.javascript, request).snippet
        XCTAssertTrue(js.contains("body: \"user=a%20b&note=x%26y%3Dz\","))

        let curl = gen(.curl, request).snippet
        XCTAssertTrue(curl.contains("-d 'user=a%20b&note=x%26y%3Dz'"))
    }

    // MARK: - multipart

    private func multipartRequest() -> APIRequest {
        APIRequest(
            method: .post,
            url: "https://api.example.com/upload",
            headers: [KeyValueItem(key: "X-Trace", value: "t1")],
            body: .multipart([
                .text(name: "title", value: "hello \"world\""),
                .file(name: "file", path: "/tmp/uploads/report.pdf", contentType: "application/pdf"),
                .file(name: "blob", path: "/tmp/uploads/data.bin", contentType: nil)
            ])
        )
    }

    func testSwiftMultipartBuildsBoundaryBody() {
        let snippet = gen(.swift, multipartRequest()).snippet
        XCTAssertTrue(snippet.hasPrefix("import Foundation\n\n"), "multipart 片段也要带 import Foundation")
        XCTAssertTrue(snippet.contains("let boundary = \"Boundary-\\(UUID().uuidString)\""))
        XCTAssertTrue(snippet.contains("request.setValue(\"multipart/form-data; boundary=\\(boundary)\", forHTTPHeaderField: \"Content-Type\")"))
        XCTAssertTrue(snippet.contains("request.setValue(\"t1\", forHTTPHeaderField: \"X-Trace\")"))
        XCTAssertTrue(snippet.contains("Content-Disposition: form-data; name=\\\"title\\\"\\r\\n\\r\\n"))
        XCTAssertTrue(snippet.contains("appendBody(\"hello \\\"world\\\"\\r\\n\")"))
        XCTAssertTrue(snippet.contains("Content-Disposition: form-data; name=\\\"file\\\"; filename=\\\"report.pdf\\\"\\r\\nContent-Type: application/pdf\\r\\n\\r\\n"))
        XCTAssertTrue(snippet.contains("body.append(try Data(contentsOf: URL(fileURLWithPath: \"/tmp/uploads/report.pdf\")))"))
        // 没给 contentType 的文件分片默认 application/octet-stream
        XCTAssertTrue(snippet.contains("Content-Type: application/octet-stream\\r\\n\\r\\n"))
        XCTAssertTrue(snippet.contains("appendBody(\"--\" + boundary + \"--\\r\\n\")"))
        XCTAssertTrue(snippet.contains("request.httpBody = body"))
        XCTAssertTrue(snippet.contains("URLSession.shared.data(for: request)"))
    }

    func testPythonMultipartUsesFilesDict() {
        let snippet = gen(.python, multipartRequest()).snippet
        XCTAssertTrue(snippet.contains("\"X-Trace\": \"t1\","))
        XCTAssertTrue(snippet.contains("data = {\"title\": \"hello \\\"world\\\"\"}"))
        XCTAssertTrue(snippet.contains("files = {"))
        XCTAssertTrue(snippet.contains("\"file\": (\"report.pdf\", open(\"/tmp/uploads/report.pdf\", \"rb\"), \"application/pdf\"),"))
        XCTAssertTrue(snippet.contains("\"blob\": (\"data.bin\", open(\"/tmp/uploads/data.bin\", \"rb\")),"))
        XCTAssertTrue(snippet.contains("response = requests.post(url, headers=headers, data=data, files=files)"))
        XCTAssertFalse(snippet.contains("multipart/form-data"))
    }

    func testPythonMultipartTextOnlyUsesFilesWithNoneMarker() {
        let request = APIRequest(
            method: .post,
            url: "https://api.example.com/form",
            body: .multipart([.text(name: "title", value: "hello")])
        )
        let snippet = gen(.python, request).snippet
        XCTAssertTrue(snippet.contains("files = {"))
        XCTAssertTrue(snippet.contains("\"title\": (None, \"hello\"),"))
        XCTAssertFalse(snippet.contains("data ="))
        XCTAssertTrue(snippet.contains("response = requests.post(url, files=files)"))
    }

    func testJavaScriptMultipartUsesFormDataAndReadFile() {
        let snippet = gen(.javascript, multipartRequest()).snippet
        XCTAssertTrue(snippet.contains("import { readFile } from \"node:fs/promises\";"))
        XCTAssertTrue(snippet.contains("const form = new FormData();"))
        XCTAssertTrue(snippet.contains("form.append(\"title\", \"hello \\\"world\\\"\");"))
        XCTAssertTrue(snippet.contains("form.append(\"file\", new Blob([await readFile(\"/tmp/uploads/report.pdf\")], { type: \"application/pdf\" }), \"report.pdf\");"))
        XCTAssertTrue(snippet.contains("form.append(\"blob\", new Blob([await readFile(\"/tmp/uploads/data.bin\")]), \"data.bin\");"))
        XCTAssertTrue(snippet.contains("body: form,"))
        XCTAssertTrue(snippet.contains("\"X-Trace\": \"t1\","))
        XCTAssertFalse(snippet.contains("multipart/form-data"))
    }

    func testCurlMultipartUsesFormFlag() {
        let snippet = gen(.curl, multipartRequest()).snippet
        XCTAssertTrue(snippet.contains("-F 'title=hello \"world\"'"))
        XCTAssertTrue(snippet.contains("-F 'file=@/tmp/uploads/report.pdf;type=application/pdf'"))
        XCTAssertTrue(snippet.contains("-F 'blob=@/tmp/uploads/data.bin'"))
        XCTAssertFalse(snippet.contains("Content-Type"))
        XCTAssertFalse(snippet.contains("-d "))
    }

    // MARK: - 二进制请求体

    private let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    func testBinaryBodyInlineBase64PerLanguage() {
        let request = APIRequest(
            method: .post,
            url: "https://api.example.com/bin",
            body: .binary(data: pngBytes)
        )
        let swift = gen(.swift, request).snippet
        XCTAssertTrue(swift.contains("request.setValue(\"application/octet-stream\", forHTTPHeaderField: \"Content-Type\")"))
        XCTAssertTrue(swift.contains("request.httpBody = Data(base64Encoded: \"iVBORw0KGgo=\")"))
        XCTAssertTrue(gen(.swift, request).warnings.isEmpty)

        let python = gen(.python, request).snippet
        XCTAssertTrue(python.contains("data = b\"\\x89PNG\\r\\n\\x1a\\n\""))
        XCTAssertTrue(python.contains("response = requests.post(url, headers=headers, data=data)"))

        let js = gen(.javascript, request).snippet
        XCTAssertTrue(js.contains("body: Buffer.from(\"iVBORw0KGgo=\", \"base64\"),"))
        XCTAssertFalse(js.contains("import { readFile }"))

        let curl = gen(.curl, request)
        XCTAssertTrue(curl.snippet.contains("--data-binary '<二进制请求体 8 字节（未包含）>'"))
        XCTAssertTrue(curl.warnings.contains { $0.contains("二进制请求体无法在 shell 命令里还原") })
    }

    func testLargeBinaryBodyFallsBackToPlaceholderWithWarning() {
        var bytes = Data(count: 5000)
        for i in 0..<bytes.count { bytes[i] = UInt8(i % 251) }
        let request = APIRequest(
            method: .post,
            url: "https://api.example.com/bin",
            body: .binary(data: bytes)
        )
        let python = gen(.python, request)
        XCTAssertTrue(python.snippet.contains("# 二进制请求体 5000 字节（未内联）"))
        XCTAssertTrue(python.snippet.contains("data = b\"\""))
        XCTAssertTrue(python.snippet.contains("data=data"))
        XCTAssertTrue(python.warnings.contains { $0.contains("超过内联上限") })

        let swift = gen(.swift, request)
        XCTAssertTrue(swift.snippet.contains("// 二进制请求体 5000 字节（未内联）"))
        XCTAssertFalse(swift.snippet.contains("base64Encoded"))
        XCTAssertTrue(swift.warnings.contains { $0.contains("占位注释") })

        let js = gen(.javascript, request)
        XCTAssertTrue(js.snippet.contains("import { readFile } from \"node:fs/promises\";"))
        XCTAssertTrue(js.snippet.contains("body: new Uint8Array(),"))
        XCTAssertTrue(js.warnings.contains { $0.contains("占位注释") })
        XCTAssertFalse(js.snippet.contains("Buffer.from"))
    }

    // MARK: - RequestPreparation 入口

    func testPreparationEntryProducesFinalURLAndHeaders() throws {
        let request = APIRequest(
            method: .post,
            url: "{{baseUrl}}/v1/items",
            queryItems: [KeyValueItem(key: "q", value: "{{term}}")],
            headers: [KeyValueItem(key: "X-Env", value: "{{env}}")],
            body: .raw(text: "{\"a\":1}", contentType: "application/json")
        )
        let env = environment([("baseUrl", "https://api.example.com"), ("term", "hello"), ("env", "prod")])
        let preparation = try RequestPreparer.prepare(request, environment: env)

        let swift = CodeGenerator.generate(language: .swift, preparation: preparation)
        XCTAssertTrue(swift.contains("URL(string: \"https://api.example.com/v1/items?q=hello\")!"))
        XCTAssertTrue(swift.contains("request.setValue(\"prod\", forHTTPHeaderField: \"X-Env\")"))
        XCTAssertTrue(swift.contains("request.setValue(\"application/json\", forHTTPHeaderField: \"Content-Type\")"))
        XCTAssertTrue(swift.contains("request.httpBody = Data(\"{\\\"a\\\":1}\".utf8)"))
        XCTAssertFalse(swift.contains("{{"))

        let python = CodeGenerator.generate(language: .python, preparation: preparation)
        XCTAssertTrue(python.contains("url = \"https://api.example.com/v1/items?q=hello\""))
        XCTAssertTrue(python.contains("payload = {\"a\": 1}"))
        XCTAssertTrue(python.contains("response = requests.post(url, headers=headers, json=payload)"))

        let js = CodeGenerator.generate(language: .javascript, preparation: preparation)
        XCTAssertTrue(js.contains("const url = \"https://api.example.com/v1/items?q=hello\";"))
        XCTAssertTrue(js.contains("body: \"{\\\"a\\\":1}\","))
        XCTAssertTrue(js.contains("method: \"POST\","))

        let curl = CodeGenerator.generate(language: .curl, preparation: preparation)
        XCTAssertTrue(curl.contains("curl -X POST 'https://api.example.com/v1/items?q=hello'"))
        XCTAssertTrue(curl.contains("-H 'X-Env: prod'"))
        XCTAssertTrue(curl.contains("-d '{\"a\":1}'"))
    }

    func testPreparationEntryFormUrlEncodedBecomesDataDict() throws {
        let request = APIRequest(
            method: .post,
            url: "https://api.example.com/login",
            body: .formUrlEncoded([
                KeyValueItem(key: "user", value: "a b"),
                KeyValueItem(key: "pass", value: "p&w=1")
            ])
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil)
        let python = CodeGenerator.generate(language: .python, preparation: preparation)
        XCTAssertTrue(python.contains("data = {\"user\": \"a b\", \"pass\": \"p&w=1\"}"))
        XCTAssertTrue(python.contains("data=data"))
        let swift = CodeGenerator.generate(language: .swift, preparation: preparation)
        XCTAssertTrue(swift.contains("request.httpBody = Data(\"user=a%20b&pass=p%26w%3D1\".utf8)"))
    }

    func testPreparationEntryBinaryDataInlineOrPlaceholder() throws {
        let small = APIRequest(method: .post, url: "https://api.example.com/bin", body: .binary(data: pngBytes))
        let smallPrep = try RequestPreparer.prepare(small, environment: nil)
        XCTAssertNotNil(smallPrep.body)
        let python = CodeGenerator.generate(language: .python, preparation: smallPrep)
        XCTAssertTrue(python.contains("data = b\"\\x89PNG\\r\\n\\x1a\\n\""))

        var bigBytes = Data(count: 6000)
        for i in 0..<bigBytes.count { bigBytes[i] = UInt8(i % 256) }
        let big = APIRequest(method: .post, url: "https://api.example.com/bin", body: .binary(data: bigBytes))
        let bigPrep = try RequestPreparer.prepare(big, environment: nil)
        XCTAssertNotNil(bigPrep.body)
        XCTAssertNil(bigPrep.bodyFile)
        let bigResult = CodeGenerator.generateDetailed(language: .python, preparation: bigPrep)
        XCTAssertTrue(bigResult.snippet.contains("data = b\"\""))
        XCTAssertTrue(bigResult.warnings.contains { $0.contains("超过内联上限") })
    }

    func testPreparationEntryBodyFileGivesPlaceholderWithoutReadingFile() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codegen-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let uploadURL = tempDir.appendingPathComponent("upload.txt")
        let payload = String(repeating: "a", count: 300 * 1024)
        try payload.write(to: uploadURL, atomically: true, encoding: .utf8)

        let request = APIRequest(
            method: .post,
            url: "https://api.example.com/upload",
            body: .multipart([
                .text(name: "note", value: "hi"),
                .file(name: "file", path: uploadURL.path, contentType: "text/plain")
            ])
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil)
        // 含文件分片的 multipart 总是落盘
        XCTAssertNotNil(preparation.bodyFile)
        XCTAssertNil(preparation.body)
        let byteCount = try XCTUnwrap(preparation.bodyFile?.byteCount)
        XCTAssertGreaterThan(byteCount, 300 * 1024)

        let swift = CodeGenerator.generateDetailed(language: .swift, preparation: preparation)
        XCTAssertTrue(swift.snippet.contains("请求体较大（\(byteCount) 字节，已落盘，未内联）"))
        XCTAssertFalse(swift.snippet.contains("httpBody = Data("))
        XCTAssertTrue(swift.warnings.contains { $0.contains("已落盘") })

        let python = CodeGenerator.generateDetailed(language: .python, preparation: preparation)
        XCTAssertTrue(python.snippet.contains("# 请求体较大（\(byteCount) 字节，已落盘，未内联）"))
        XCTAssertTrue(python.snippet.contains("data = b\"\""))
        XCTAssertTrue(python.warnings.contains { $0.contains("已落盘") })

        let js = CodeGenerator.generateDetailed(language: .javascript, preparation: preparation)
        XCTAssertTrue(js.snippet.contains("请求体较大（\(byteCount) 字节，已落盘，未内联）"))
        XCTAssertTrue(js.snippet.contains("body: await readFile(\"body.bin\"),"))
        XCTAssertTrue(js.snippet.contains("import { readFile } from \"node:fs/promises\";"))
        XCTAssertTrue(js.warnings.contains { $0.contains("已落盘") })

        let curl = CodeGenerator.generateDetailed(language: .curl, preparation: preparation)
        XCTAssertTrue(curl.snippet.contains("--data-binary '<请求体 \(byteCount) 字节已落盘，未包含>'"))
        XCTAssertTrue(curl.warnings.contains { $0.contains("已落盘") })
    }

    // MARK: - 其它

    func testEscapingHelpersEdgeCases() {
        XCTAssertEqual(CodeGenEscaping.pythonLiteral("tab\there"), "\"tab\\there\"")
        XCTAssertEqual(CodeGenEscaping.pythonBytesLiteral(Data([0x00, 0x41, 0xFF, 0x22])), "b\"\\x00A\\xff\\\"\"")
        XCTAssertEqual(CodeGenEscaping.pythonJSONLiteral("{\"k\": true, \"n\": null, \"arr\": [1, 2.5], \"s\": \"a\\/b\\u4e2d\"}"),
                       "{\"k\": True, \"n\": None, \"arr\": [1, 2.5], \"s\": \"a/b\\u4e2d\"}")
        XCTAssertNil(CodeGenEscaping.pythonJSONLiteral("{not json"))
        XCTAssertEqual(CodeGenEscaping.jsLiteral("a\nb"), "`a\nb`")
        XCTAssertEqual(CodeGenEscaping.jsLiteral("a${x}\nb"), "\"a${x}\\nb\"")
        XCTAssertEqual(CodeGenEscaping.jsLiteral("tick`here"), "\"tick`here\"")
        XCTAssertEqual(CodeGenEscaping.jsQuoted("a\r\nb\t\"x\""), "\"a\\r\\nb\\t\\\"x\\\"\"")
        XCTAssertEqual(CodeGenEscaping.swiftLiteral("plain"), "\"plain\"")
        XCTAssertEqual(CodeGenEscaping.swiftLiteral("a\nb"), "\"\"\"\na\nb\n\"\"\"")
    }

    func testGenerationIsDeterministic() {
        let request = jsonRequest()
        for language in CodeSnippetLanguage.allCases {
            let first = gen(language, request)
            let second = gen(language, request)
            XCTAssertEqual(first, second)
        }
    }

    func testUnknownMethodAndEmptyBodyProduceValidSnippets() {
        let request = APIRequest(method: .delete, url: "https://api.example.com/users/1")
        let swift = gen(.swift, request).snippet
        XCTAssertTrue(swift.contains("request.httpMethod = \"DELETE\""))
        let python = gen(.python, request).snippet
        XCTAssertTrue(python.contains("requests.delete(url)"))
        let curl = gen(.curl, request).snippet
        XCTAssertEqual(curl, "curl -X DELETE 'https://api.example.com/users/1'")
    }
}
