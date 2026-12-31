import XCTest
@testable import TRequestCore

/// 「GET 带请求体」限制：请求检测矩阵（`GETBodyLimit.applies(to:)`）+ 系统错误 -1103 的识别与双语人话
/// （`isSystemRejection` / `readableMessage`）+ Runner / CLI 的传输错误分类走同一份映射。
final class GETBodyLimitTests: XCTestCase {

    // MARK: - 辅助

    private func request(
        method: HTTPMethod = .get,
        body: RequestBody = .none,
        mode: RequestMode = .http,
        graphQL: GraphQLRequest? = nil
    ) -> APIRequest {
        APIRequest(method: method, url: "https://api.test/thing", body: body, requestMode: mode, graphQL: graphQL)
    }

    /// 真实的 `NSURLErrorDomain` -1103（`URLError.dataLengthExceedsMaximum`，系统文案 "resource exceeds maximum size"）。
    private var urlError1103: Error { URLError(.dataLengthExceedsMaximum) }

    /// 底层 `kCFErrorDomainCFNetwork` -1103（URLSession 常把它包在 `NSUnderlyingErrorKey` 里）。
    private var cfNetwork1103: NSError {
        NSError(
            domain: GETBodyLimit.cfNetworkErrorDomain,
            code: GETBodyLimit.dataLengthExceedsMaximumCode,
            userInfo: [NSLocalizedDescriptionKey: "resource exceeds maximum size"]
        )
    }

    // MARK: - 请求检测：GET + 非空请求体 → 会带 body

    func testGetWithBodyIsFlaggedForEveryBodyKind() {
        XCTAssertTrue(GETBodyLimit.applies(to: request(body: .rawJSON("{\"a\":1}"))), "raw JSON")
        XCTAssertTrue(GETBodyLimit.applies(to: request(body: .rawText("hello"))), "raw text")
        XCTAssertTrue(GETBodyLimit.applies(to: request(body: .raw(text: "   ", contentType: "text/plain"))), "空白也算非空 raw")
        XCTAssertTrue(GETBodyLimit.applies(to: request(body: .formUrlEncoded([KeyValueItem(key: "a", value: "1")]))), "urlencoded")
        XCTAssertTrue(
            GETBodyLimit.applies(to: request(body: .multipart([.text(name: "field", value: "v")]))),
            "multipart 文本分片"
        )
        XCTAssertTrue(
            GETBodyLimit.applies(to: request(body: .multipart([.file(name: "f", path: "/tmp/a.txt", contentType: nil)]))),
            "multipart 文件分片"
        )
        XCTAssertTrue(GETBodyLimit.applies(to: request(body: .binary(data: Data("bin".utf8)))), "binary")
        XCTAssertTrue(
            GETBodyLimit.applies(to: request(body: .binaryFile(path: "files/abc.bin", byteCount: 16, sha256: "deadbeef"))),
            "binaryFile"
        )
    }

    // MARK: - 请求检测：空 body / 非 GET / 不发 body 的模式 → 不算

    func testGetWithoutBodyIsNotFlagged() {
        XCTAssertFalse(GETBodyLimit.applies(to: request(body: .none)), "GET 无请求体")
        XCTAssertFalse(GETBodyLimit.applies(to: request(body: .raw(text: "", contentType: "application/json"))), "空 raw")
        XCTAssertFalse(
            GETBodyLimit.applies(to: request(body: .formUrlEncoded([KeyValueItem(key: "a", value: "1", enabled: false)]))),
            "urlencoded 全是禁用条目"
        )
        XCTAssertFalse(GETBodyLimit.applies(to: request(body: .formUrlEncoded([]))), "urlencoded 空列表")
        XCTAssertFalse(GETBodyLimit.applies(to: request(body: .multipart([]))), "multipart 空")
        XCTAssertFalse(GETBodyLimit.applies(to: request(body: .binary(base64: ""))), "空 binary")
        XCTAssertFalse(
            GETBodyLimit.applies(to: request(body: .binaryFile(path: "files/abc.bin", byteCount: 0, sha256: ""))),
            "0 字节 binaryFile"
        )
    }

    func testNonGetMethodsAreNeverFlagged() {
        for method in HTTPMethod.allCases where method != .get {
            XCTAssertFalse(
                GETBodyLimit.applies(to: request(method: method, body: .rawJSON("{\"a\":1}"))),
                "\(method.rawValue) 带请求体系统接受，不该提示"
            )
        }
        // 特别确认：POST / HEAD 带 body 都不算（只有 GET 被系统拒）。
        XCTAssertFalse(GETBodyLimit.applies(to: request(method: .post, body: .rawJSON("{}"))))
        XCTAssertFalse(GETBodyLimit.applies(to: request(method: .head, body: .rawJSON("{}"))))
    }

    func testGraphQLOverGetIsFlaggedEvenWithNoRawBody() {
        let graphQL = GraphQLRequest(query: "{ viewer { id } }")
        XCTAssertTrue(
            GETBodyLimit.applies(to: request(method: .get, body: .none, graphQL: graphQL)),
            "GET + GraphQL：Core 总是生成 JSON 请求体"
        )
        XCTAssertFalse(
            GETBodyLimit.applies(to: request(method: .post, body: .none, graphQL: graphQL)),
            "POST + GraphQL：正常用法，不提示"
        )
    }

    func testModesThatDoNotSendBodyAreNotFlagged() {
        XCTAssertFalse(
            GETBodyLimit.applies(to: request(body: .rawJSON("{}"), mode: .websocket)),
            "WebSocket 握手固定 GET、不发请求体"
        )
        XCTAssertFalse(
            GETBodyLimit.applies(to: request(body: .rawJSON("{}"), mode: .sse)),
            "SSE 不发送请求体"
        )
        // 同一份 body 切回普通 HTTP 就要提示（body 还在）。
        XCTAssertTrue(GETBodyLimit.applies(to: request(body: .rawJSON("{}"), mode: .http)))
    }

    // MARK: - 错误识别：NSURLErrorDomain / CFNetwork -1103（含 underlying 包装）

    func testRecognizesNSURLError1103() {
        XCTAssertEqual(URLError.Code.dataLengthExceedsMaximum.rawValue, -1103, "前提：-1103 = dataLengthExceedsMaximum")
        XCTAssertTrue(GETBodyLimit.isSystemRejection(urlError1103))
        let nsError = NSError(domain: NSURLErrorDomain, code: -1103, userInfo: nil)
        XCTAssertTrue(GETBodyLimit.isSystemRejection(nsError))
    }

    func testRecognizesCFNetwork1103AndWrappedUnderlyingError() {
        XCTAssertTrue(GETBodyLimit.isSystemRejection(cfNetwork1103))
        let wrapped = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorUnknown,
            userInfo: [NSUnderlyingErrorKey: cfNetwork1103]
        )
        XCTAssertTrue(GETBodyLimit.isSystemRejection(wrapped), "URLSession 把 CFNetwork 错误包在 underlying 里也认")
        let doublyWrapped = NSError(
            domain: "SomeOtherDomain",
            code: 1,
            userInfo: [NSUnderlyingErrorKey: wrapped]
        )
        XCTAssertTrue(GETBodyLimit.isSystemRejection(doublyWrapped), "多层包装也认")
    }

    func testOtherErrorsAreNotMistakenFor1103() {
        XCTAssertFalse(GETBodyLimit.isSystemRejection(URLError(.timedOut)), "超时 -1001")
        XCTAssertFalse(GETBodyLimit.isSystemRejection(URLError(.cannotConnectToHost)), "连不上 -1004")
        XCTAssertFalse(GETBodyLimit.isSystemRejection(URLError(.cancelled)), "取消 -999")
        XCTAssertFalse(GETBodyLimit.isSystemRejection(CancellationError()))
        XCTAssertFalse(GETBodyLimit.isSystemRejection(HTTPClientError.invalidURL("x")), "App 自己的错误")
        XCTAssertFalse(
            GETBodyLimit.isSystemRejection(NSError(domain: NSURLErrorDomain, code: -1104, userInfo: nil)),
            "同域相邻错误码（-1104 fileOutsideSafeArea）不算"
        )
        XCTAssertFalse(
            GETBodyLimit.isSystemRejection(NSError(domain: "NSPOSIXErrorDomain", code: -1103, userInfo: nil)),
            "别的域里同码不算"
        )
    }

    // MARK: - 人话文案（双语）

    func testReadableMessageIsBilingualAndOnlyFor1103() {
        let zh = GETBodyLimit.readableMessage(for: urlError1103)
        XCTAssertEqual(zh, GETBodyLimit.messageChinese)
        XCTAssertTrue(zh?.contains("GET") ?? false)
        XCTAssertTrue(zh?.contains("-1103") ?? false)
        XCTAssertTrue(zh?.contains("POST") ?? false, "中文文案要给出改 POST 的出路")
        XCTAssertTrue(zh?.contains("cURL") ?? false, "中文文案要给出复制为 cURL 的出路")

        let en = GETBodyLimit.readableMessage(for: urlError1103, english: true)
        XCTAssertEqual(en, GETBodyLimit.messageEnglish)
        XCTAssertEqual(GETBodyLimit.message(english: false), GETBodyLimit.messageChinese)
        XCTAssertEqual(GETBodyLimit.message(english: true), GETBodyLimit.messageEnglish)
        XCTAssertTrue(en?.contains("POST") ?? false)
        XCTAssertTrue(en?.contains("cURL") ?? false)

        XCTAssertNil(GETBodyLimit.readableMessage(for: URLError(.timedOut)), "其它错误不接管，照旧用系统文案")
        XCTAssertNil(GETBodyLimit.readableMessage(for: HTTPClientError.invalidURL("x")))
        XCTAssertNil(GETBodyLimit.readableMessage(for: CancellationError()))
    }

    func testReadableMessageAlsoCoversCFNetworkAndWrapped1103() {
        XCTAssertEqual(GETBodyLimit.readableMessage(for: cfNetwork1103), GETBodyLimit.messageChinese)
        let wrapped = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorUnknown,
            userInfo: [NSUnderlyingErrorKey: cfNetwork1103]
        )
        XCTAssertEqual(GETBodyLimit.readableMessage(for: wrapped, english: true), GETBodyLimit.messageEnglish)
    }

    // MARK: - Runner / CLI：传输错误分类用同一份映射，分类关键字不变

    func testRunnerTransportClassificationUsesReadableGuidance() {
        let classification = RunnerText.classifyTransportError(urlError1103)
        XCTAssertEqual(classification.status, .failed)
        XCTAssertEqual(classification.category, .network, "分类仍是 .network（不改报告 JSON 的关键字）")
        XCTAssertEqual(classification.message, "请求失败：\(GETBodyLimit.messageChinese)")
    }

    func testRunnerTransportClassificationAlsoMapsWrappedCFNetwork1103() {
        let classification = RunnerText.classifyTransportError(cfNetwork1103)
        XCTAssertEqual(classification.status, .failed)
        XCTAssertEqual(classification.category, .network)
        XCTAssertEqual(classification.message, "请求失败：\(GETBodyLimit.messageChinese)")
    }

    func testRunnerTransportClassificationLeavesOtherErrorsAlone() {
        let timedOut = RunnerText.classifyTransportError(URLError(.timedOut))
        XCTAssertEqual(timedOut.status, .failed)
        XCTAssertEqual(timedOut.category, .timeout)
        XCTAssertTrue(timedOut.message.hasPrefix("请求超时："), timedOut.message)

        let cancelled = RunnerText.classifyTransportError(CancellationError())
        XCTAssertEqual(cancelled.status, .cancelled)
        XCTAssertNil(cancelled.category)

        let refused = RunnerText.classifyTransportError(URLError(.cannotConnectToHost))
        XCTAssertEqual(refused.status, .failed)
        XCTAssertEqual(refused.category, .network)
        XCTAssertTrue(refused.message.hasPrefix("网络错误："), refused.message)
    }
}
