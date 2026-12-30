import Foundation
import Darwin

/// Runner 测试用的**并发**本地 HTTP 服务（只绑 `127.0.0.1` 随机端口，不对外暴露、不联网）。
///
/// 跟 `LocalHTTPTestServer`（串行处理连接）不同：这里每条连接在并发队列上单独处理，
/// 能同时接住多个在途请求——用来测并发上限、延迟、超时、取消。
/// 统计服务端侧「同时在处理的请求数」峰值（`peakConcurrent`），验证客户端并发没有超限。
final class RunnerTestServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let query: String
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
    private let acceptQueue = DispatchQueue(label: "trequest.tests.runner-server.accept")
    private let connectionQueue = DispatchQueue(label: "trequest.tests.runner-server.connections", attributes: .concurrent)
    private let lock = NSLock()
    private var stopped = false
    private var storedRequests: [Request] = []
    private var activeConnections = 0
    private var peak = 0
    private let delay: @Sendable (Request) -> TimeInterval
    private let handler: @Sendable (Request) -> Response

    init(
        delay: @escaping @Sendable (Request) -> TimeInterval = { _ in 0 },
        handler: @escaping @Sendable (Request) -> Response
    ) throws {
        self.delay = delay
        self.handler = handler

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "RunnerTestServer", code: Int(errno)) }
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
            throw NSError(domain: "RunnerTestServer", code: Int(code))
        }
        guard listen(fd, 128) == 0 else {
            let code = errno
            close(fd)
            throw NSError(domain: "RunnerTestServer", code: Int(code))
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
            throw NSError(domain: "RunnerTestServer", code: Int(code))
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: actual.sin_port)
    }

    deinit {
        stop()
        close(listenFD)
    }

    var baseURL: String { "http://127.0.0.1:\(port)" }

    var requests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return storedRequests
    }

    var peakConcurrent: Int {
        lock.lock()
        defer { lock.unlock() }
        return peak
    }

    var currentActive: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeConnections
    }

    func start() {
        acceptQueue.async { [weak self] in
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
            connectionQueue.async { [weak self] in
                self?.handle(client: client)
                close(client)
            }
        }
    }

    private func handle(client: Int32) {
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var noSigPipe: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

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
        let pathAndQuery = rawTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = String(pathAndQuery.first ?? "")
        let query = pathAndQuery.count > 1 ? String(pathAndQuery[1]) : ""

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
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
        }
        if body.count > contentLength {
            body = body.prefix(contentLength)
        }

        let request = Request(method: method, path: path, query: query, headers: headers, body: body)
        lock.lock()
        storedRequests.append(request)
        activeConnections += 1
        if activeConnections > peak { peak = activeConnections }
        lock.unlock()

        defer {
            lock.lock()
            activeConnections -= 1
            lock.unlock()
        }

        let wait = delay(request)
        if wait > 0 {
            // 取消 / 客户端断开后服务端延迟照样走完（只影响测试收尾，不影响客户端）。
            Thread.sleep(forTimeInterval: wait)
        }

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
        case 204: reason = "No Content"
        case 302: reason = "Found"
        case 400: reason = "Bad Request"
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
