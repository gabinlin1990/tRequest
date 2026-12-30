import Foundation
import Darwin

/// 测试用的本地真实 HTTP 服务（只绑 `127.0.0.1` 随机端口，不对外暴露、不联网）。
///
/// 跟 `StreamingTestServer`（只发响应）不同，这里会**完整读请求**（请求头 + `Content-Length` 字节的请求体）
/// 并把收到的请求记下来，由 `handler` 决定回什么：
/// - 上传测试：核对 `uploadTask(with:fromFile:)` 发上来的字节数 / 内容；
/// - 重定向测试：`/start` 回 302 + `Location: /final`，`/final` 回 200。
/// 一次只处理一条连接（串行），每个响应带 `Connection: close`，URLSession 会为下一条请求新建连接。
final class LocalHTTPTestServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        /// 小写 header 名 → 值。
        let headers: [String: String]
        let body: Data
    }

    struct Response: Sendable {
        var status: Int
        var headers: [String: String]
        var body: Data

        init(status: Int = 200, headers: [String: String] = [:], body: Data = Data()) {
            self.status = status
            self.headers = headers
            self.body = body
        }
    }

    let port: UInt16
    private let listenFD: Int32
    private let queue = DispatchQueue(label: "trequest.tests.local-http-server")
    private let handler: @Sendable (Request) -> Response
    /// 读完请求头后、开始读请求体前先睡多久（秒）——取消上传测试用：故意不读，让客户端上传卡住。
    private let bodyReadDelay: TimeInterval
    /// 读请求体时每读一块睡多久（秒）——上传进度测试用：让上传慢下来，逼出多次 didSendBodyData。
    private let bodyReadChunkDelay: TimeInterval

    private let lock = NSLock()
    private var stopped = false
    private var storedRequests: [Request] = []

    init(
        bodyReadDelay: TimeInterval = 0,
        bodyReadChunkDelay: TimeInterval = 0,
        handler: @escaping @Sendable (Request) -> Response
    ) throws {
        self.handler = handler
        self.bodyReadDelay = bodyReadDelay
        self.bodyReadChunkDelay = bodyReadChunkDelay

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "LocalHTTPTestServer", code: Int(errno)) }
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
            close(fd)
            throw NSError(domain: "LocalHTTPTestServer", code: Int(code))
        }
        guard listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            throw NSError(domain: "LocalHTTPTestServer", code: Int(code))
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
            close(fd)
            throw NSError(domain: "LocalHTTPTestServer", code: Int(code))
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: actual.sin_port)
    }

    deinit {
        stop()
        close(listenFD)
    }

    var baseURL: String { "http://127.0.0.1:\(port)" }

    /// 已经完整收到的请求（按到达顺序）。
    var requests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return storedRequests
    }

    func start() {
        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        lock.lock()
        let alreadyStopped = stopped
        stopped = true
        lock.unlock()
        if !alreadyStopped {
            shutdown(listenFD, SHUT_RDWR)
        }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func acceptLoop() {
        while !isStopped {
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
            close(client)
        }
    }

    private func handle(client: Int32) {
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        // 1. 读到请求头结束（\r\n\r\n）。
        let headerTerminator = Data("\r\n\r\n".utf8)
        var buffer = Data()
        var headerEnd: Range<Data.Index>?
        while headerEnd == nil {
            guard let piece = receiveSome(from: client) else { return }
            buffer.append(piece)
            headerEnd = buffer.range(of: headerTerminator)
            if headerEnd == nil, buffer.count > 256 * 1024 { return }
        }
        guard let headerEnd else { return }

        let headerText = String(decoding: buffer[buffer.startIndex..<headerEnd.lowerBound], as: UTF8.self)
        var lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return }
        lines.removeFirst()
        let requestParts = requestLine.split(separator: " ")
        guard requestParts.count >= 2 else { return }
        let method = String(requestParts[0])
        let rawTarget = String(requestParts[1])
        let path = rawTarget.components(separatedBy: "?").first ?? rawTarget

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }

        // 2. 读请求体（Content-Length 字节）。
        if bodyReadDelay > 0 {
            Thread.sleep(forTimeInterval: bodyReadDelay)
        }
        if let expect = headers["expect"], expect.lowercased().contains("100-continue") {
            _ = sendAll(client, Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
        }
        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        var body = Data()
        body.append(buffer[headerEnd.upperBound...])
        while body.count < contentLength {
            guard let piece = receiveSome(from: client) else { return }
            body.append(piece)
            if bodyReadChunkDelay > 0 {
                Thread.sleep(forTimeInterval: bodyReadChunkDelay)
            }
        }
        if body.count > contentLength {
            body = body.prefix(contentLength)
        }

        let request = Request(method: method, path: path, headers: headers, body: body)
        lock.lock()
        storedRequests.append(request)
        lock.unlock()

        let response = handler(request)
        _ = sendAll(client, serialize(response, forRequestMethod: method))
    }

    private func receiveSome(from client: Int32) -> Data? {
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        let n = recv(client, &chunk, chunk.count, 0)
        guard n > 0 else { return nil }
        return Data(chunk[0..<n])
    }

    private func serialize(_ response: Response, forRequestMethod method: String) -> Data {
        let reason: String
        switch response.status {
        case 200: reason = "OK"
        case 201: reason = "Created"
        case 302: reason = "Found"
        case 404: reason = "Not Found"
        case 500: reason = "Internal Server Error"
        default: reason = "Status"
        }
        var head = "HTTP/1.1 \(response.status) \(reason)\r\n"
        var responseHeaders = response.headers
        if !responseHeaders.keys.contains(where: { $0.lowercased() == "content-length" }) {
            responseHeaders["Content-Length"] = "\(response.body.count)"
        }
        responseHeaders["Connection"] = "close"
        for (name, value) in responseHeaders {
            head += "\(name): \(value)\r\n"
        }
        head += "\r\n"
        var data = Data(head.utf8)
        // HEAD 响应不带 body。
        if method.uppercased() != "HEAD" {
            data.append(response.body)
        }
        return data
    }

    private func sendAll(_ client: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            var sent = 0
            while sent < raw.count {
                let n = send(client, base + sent, raw.count - sent, 0)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }
}

/// 线程安全的进度 / 结果收集器（URLSession 回调在 delegate 队列上）。
final class SyncCollector<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Value] = []

    func append(_ value: Value) {
        lock.lock()
        items.append(value)
        lock.unlock()
    }

    func snapshot() -> [Value] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}
