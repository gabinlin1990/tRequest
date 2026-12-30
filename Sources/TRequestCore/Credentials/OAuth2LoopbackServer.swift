import Foundation
import Darwin

/// OAuth2 本机回调服务（RFC 8252 原生 App 推荐的 loopback 重定向）。
///
/// - 只绑 `127.0.0.1` 的**随机端口**（`port = 0`，由内核分配），不对外暴露；
/// - 只接受**一次** `GET <callbackPath>?code=…&state=…`：校验 `state`、返回一个简单 HTML「登录完成，可关闭此窗口」；
/// - `state` 不匹配 → 400 + `stateMismatch`；回调带 `error` → 400 + `authorizationDenied`；缺 `code` → 400 + `missingAuthorizationCode`；
/// - 超时 / 取消 → 关闭监听并抛 `timedOut` / `cancelled`；
/// - 其他路径 → 404，继续等回调（浏览器可能会请求 `/favicon.ico`）。
///
/// 使用流程（loopback redirect）：
/// 1. `let server = try OAuth2LoopbackServer(expectedState: state)` → `server.redirectURI` 形如 `http://127.0.0.1:51234/callback`；
/// 2. 用这个 `redirectURI` 调 `OAuth2Client.authorizationURL(configuration:pkce:state:redirectURI:)` 并打开授权页；
/// 3. `let code = try await server.waitForAuthorizationCode(timeout: 300)` → 再 `exchangeCode(..., redirectURI: server.redirectURI)`。
public final class OAuth2LoopbackServer: @unchecked Sendable {
    public let port: UInt16
    public let callbackPath: String
    public let expectedState: String

    private let listenFD: Int32
    private let queue = DispatchQueue(label: "trequest.oauth2.loopback")
    private let lock = NSLock()
    private var stopped = false
    private var resolved = false
    private var outcome: Result<String, OAuth2Error>?
    private var continuation: CheckedContinuation<String, Error>?
    private var timeoutScheduled = false

    public init(expectedState: String, callbackPath: String = "/callback") throws {
        self.expectedState = expectedState
        self.callbackPath = callbackPath.hasPrefix("/") ? callbackPath : "/" + callbackPath

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw OAuth2Error.loopbackBindFailed("socket 失败（errno \(errno)）")
        }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let code = errno
            Darwin.close(fd)
            throw OAuth2Error.loopbackBindFailed("绑定 127.0.0.1 失败（errno \(code)）")
        }
        guard listen(fd, 8) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw OAuth2Error.loopbackBindFailed("listen 失败（errno \(code)）")
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                getsockname(fd, sockaddrPointer, &length)
            }
        }
        guard nameResult == 0 else {
            let code = errno
            Darwin.close(fd)
            throw OAuth2Error.loopbackBindFailed("读取端口失败（errno \(code)）")
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: actual.sin_port)
    }

    deinit {
        Darwin.close(listenFD)
    }

    /// 回调地址：`http://127.0.0.1:<随机端口>/callback`。
    public var redirectURI: String {
        "http://127.0.0.1:\(port)\(callbackPath)"
    }

    /// 开始监听（在后台队列里 accept）。
    public func start() {
        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    /// 等待浏览器回调，返回授权码 `code`；超时 / 取消 / state 不匹配等抛 `OAuth2Error`。
    public func waitForAuthorizationCode(timeout: TimeInterval = 300) async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                lock.lock()
                if let outcome {
                    lock.unlock()
                    continuation.resume(with: outcome)
                    return
                }
                self.continuation = continuation
                let shouldSchedule = !timeoutScheduled
                timeoutScheduled = true
                lock.unlock()
                if shouldSchedule {
                    let delay = max(0.01, timeout)
                    DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
                        self?.finish(.failure(.timedOut))
                    }
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    /// 取消等待并关闭监听。
    public func cancel() {
        finish(.failure(.cancelled))
    }

    /// 主动关闭（不产生结果）；已完成的等待不受影响。
    public func close() {
        stopListening()
    }

    // MARK: - 内部

    private func finish(_ result: Result<String, OAuth2Error>) {
        lock.lock()
        if resolved {
            lock.unlock()
            return
        }
        resolved = true
        outcome = result
        let waiting = continuation
        continuation = nil
        lock.unlock()
        stopListening()
        if let waiting {
            switch result {
            case .success(let code):
                waiting.resume(returning: code)
            case .failure(let error):
                waiting.resume(throwing: error)
            }
        }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func stopListening() {
        lock.lock()
        let already = stopped
        stopped = true
        lock.unlock()
        if !already {
            shutdown(listenFD, SHUT_RDWR)
        }
    }

    private func acceptLoop() {
        while !isStopped, !isResolved {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 50)
            if ready <= 0 { continue }
            var clientAddr = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &clientAddr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                    accept(listenFD, sockaddrPointer, &length)
                }
            }
            if client < 0 { continue }
            handle(client: client)
            Darwin.close(client)
            if isResolved || isStopped { break }
        }
    }

    private var isResolved: Bool {
        lock.lock()
        defer { lock.unlock() }
        return resolved
    }

    private func handle(client: Int32) {
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        // 读到请求头结束（\r\n\r\n），上限 32 KB。
        let terminator = Data("\r\n\r\n".utf8)
        var buffer = Data()
        var headerEnd: Range<Data.Index>?
        while headerEnd == nil {
            var chunk = [UInt8](repeating: 0, count: 4096)
            let n = recv(client, &chunk, chunk.count, 0)
            guard n > 0 else { return }
            buffer.append(contentsOf: chunk[0..<n])
            headerEnd = buffer.range(of: terminator)
            if buffer.count > 32 * 1024 { return }
        }
        guard let headerEnd else { return }
        let headText = String(decoding: buffer[buffer.startIndex..<headerEnd.lowerBound], as: UTF8.self)
        guard let requestLine = headText.components(separatedBy: "\r\n").first else { return }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2, parts[0].uppercased() == "GET" else {
            send(text: Self.simplePage(title: "不支持的请求", body: "OAuth2 回调只接受 GET。"), status: 405, to: client)
            return
        }
        let target = String(parts[1])
        let pieces = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = String(pieces[0])
        let query = pieces.count > 1 ? String(pieces[1]) : ""
        guard path == callbackPath else {
            send(text: Self.simplePage(title: "404", body: "没有这个页面。"), status: 404, to: client)
            return
        }
        let params = Self.parseQuery(query)

        if let error = params["error"], !error.isEmpty {
            let description = OAuth2Callback.truncated(params["error_description"])
            send(text: Self.simplePage(title: "授权失败", body: "授权被拒绝，请回到 tRequest 查看详情。"), status: 400, to: client)
            finish(.failure(.authorizationDenied(error: error, errorDescription: description)))
            return
        }
        if !expectedState.isEmpty {
            guard let state = params["state"], state == expectedState else {
                send(text: Self.simplePage(title: "校验失败", body: "登录状态校验失败（state 不匹配），请回到 tRequest 重新发起授权。"), status: 400, to: client)
                finish(.failure(.stateMismatch))
                return
            }
        }
        guard let code = params["code"], !code.isEmpty else {
            send(text: Self.simplePage(title: "缺少参数", body: "回调里缺少授权码 code。"), status: 400, to: client)
            finish(.failure(.missingAuthorizationCode))
            return
        }
        send(text: Self.simplePage(title: "登录完成", body: "登录完成，可关闭此窗口。"), status: 200, to: client)
        finish(.success(code))
    }

    private func send(text: String, status: Int, to client: Int32) {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 405: reason = "Method Not Allowed"
        default: reason = "Not Found"
        }
        let body = Data(text.utf8)
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: text/html; charset=utf-8\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n"
        head += "Cache-Control: no-store\r\n\r\n"
        var data = Data(head.utf8)
        data.append(body)
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(client, base + sent, raw.count - sent, 0)
                if n <= 0 { return }
                sent += n
            }
        }
    }

    private static func simplePage(title: String, body: String) -> String {
        """
        <!doctype html>
        <html lang="zh-CN"><head><meta charset="utf-8"><title>\(title) · tRequest</title>
        <style>body{font-family:-apple-system,sans-serif;display:flex;align-items:center;justify-content:center;height:100vh;margin:0;background:#f5f5f7;color:#1d1d1f}main{text-align:center;padding:32px 40px;background:#fff;border-radius:14px;box-shadow:0 4px 24px rgba(0,0,0,.08)}h1{font-size:18px;margin:0 0 8px}p{font-size:13px;color:#6e6e73;margin:0}</style>
        </head><body><main><h1>\(title)</h1><p>\(body)</p></main></body></html>
        """
    }

    /// 解析 `application/x-www-form-urlencoded` query（`+` → 空格，再做 percent-decoding）。
    static func parseQuery(_ query: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in query.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let rawName = parts.first else { continue }
            let rawValue = parts.count > 1 ? String(parts[1]) : ""
            let name = decodeComponent(String(rawName))
            let value = decodeComponent(rawValue)
            if result[name] == nil { result[name] = value }
        }
        return result
    }

    private static func decodeComponent(_ raw: String) -> String {
        let spaced = raw.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }
}
