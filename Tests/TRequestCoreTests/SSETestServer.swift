import Foundation
import Darwin
import TRequestCore

/// 测试用的本地 SSE 服务器（只绑 `127.0.0.1` 随机端口，不对外暴露、不联网）。
///
/// 真实走 TCP socket（`URLProtocol` stub 会把 `didLoad` 攒到 finish 才交给 delegate，测不了 SSE 的增量流）：
/// 按脚本发响应头 + 分块（每块可带延迟），可保持连接不关（取消 / 超时测试），并记录收到的请求头 / 请求体、
/// 客户端是否主动断开。
final class SSETestServer: @unchecked Sendable {
    struct Script: Sendable {
        var status: Int = 200
        var headers: [String: String] = ["Content-Type": "text/event-stream"]
        /// 依次发送的响应体分块。
        var chunks: [Data] = []
        /// 每个分块发送前的等待（秒）；下标越界按 0 算。
        var chunkDelays: [TimeInterval] = []
        /// 发完所有分块后保持连接不关（等客户端断开或 `stop()`）。
        var holdOpenAfterChunks: Bool = false
        /// 读完请求头后完全静默（不回响应头：测超时 / 取消）。
        var silent: Bool = false

        init(
            status: Int = 200,
            headers: [String: String] = ["Content-Type": "text/event-stream"],
            chunks: [Data] = [],
            chunkDelays: [TimeInterval] = [],
            holdOpenAfterChunks: Bool = false,
            silent: Bool = false
        ) {
            self.status = status
            self.headers = headers
            self.chunks = chunks
            self.chunkDelays = chunkDelays
            self.holdOpenAfterChunks = holdOpenAfterChunks
            self.silent = silent
        }

        /// 便捷：把几段文本当分块（utf8）。
        static func text(
            _ parts: [String],
            delays: [TimeInterval] = [],
            status: Int = 200,
            headers: [String: String] = ["Content-Type": "text/event-stream"],
            holdOpen: Bool = false,
            silent: Bool = false
        ) -> Script {
            Script(
                status: status,
                headers: headers,
                chunks: parts.map { Data($0.utf8) },
                chunkDelays: delays,
                holdOpenAfterChunks: holdOpen,
                silent: silent
            )
        }
    }

    struct RecordedRequest: Sendable {
        let method: String
        let path: String
        /// 小写 header 名 → 值。
        let headers: [String: String]
        let body: Data
    }

    let port: UInt16
    private let listenFD: Int32
    private let script: Script
    private let queue = DispatchQueue(label: "trequest.tests.sse-server")
    private let lock = NSLock()
    private var stopped = false
    private var currentClient: Int32 = -1
    private var storedRequests: [RecordedRequest] = []
    private var disconnectedByClientCount = 0
    private var completedConnections = 0

    init(script: Script) throws {
        self.script = script
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "SSETestServer", code: Int(errno)) }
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
            throw NSError(domain: "SSETestServer", code: Int(code))
        }
        guard listen(fd, 8) == 0 else {
            let code = errno
            close(fd)
            throw NSError(domain: "SSETestServer", code: Int(code))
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
            throw NSError(domain: "SSETestServer", code: Int(code))
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: actual.sin_port)
    }

    deinit {
        stop()
        close(listenFD)
    }

    var baseURL: String { "http://127.0.0.1:\(port)" }

    var requests: [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return storedRequests
    }

    /// 服务器检测到客户端主动断开（取消 / 超时）的累计次数。
    var clientDisconnectCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return disconnectedByClientCount
    }

    /// 已经处理完（连接正常走完）的连接数。
    var completedConnectionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return completedConnections
    }

    func start() {
        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        lock.lock()
        let already = stopped
        stopped = true
        let client = currentClient
        lock.unlock()
        if !already {
            shutdown(listenFD, SHUT_RDWR)
            if client >= 0 {
                shutdown(client, SHUT_RDWR)
            }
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
            lock.lock()
            currentClient = client
            let disconnectsBefore = disconnectedByClientCount
            lock.unlock()
            handle(client: client)
            lock.lock()
            currentClient = -1
            if disconnectedByClientCount == disconnectsBefore {
                completedConnections += 1
            }
            lock.unlock()
            close(client)
        }
    }

    private func handle(client: Int32) {
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        // 1. 读到请求头结束。
        let terminator = Data("\r\n\r\n".utf8)
        var buffer = Data()
        var headerEnd: Range<Data.Index>?
        while headerEnd == nil {
            guard let piece = receiveSome(from: client) else { return }
            buffer.append(piece)
            headerEnd = buffer.range(of: terminator)
            if headerEnd == nil, buffer.count > 256 * 1024 { return }
        }
        guard let headerEnd else { return }
        let headerText = String(decoding: buffer[buffer.startIndex..<headerEnd.lowerBound], as: UTF8.self)
        var lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return }
        lines.removeFirst()
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let method = String(parts[0])
        let rawTarget = String(parts[1])
        let path = rawTarget.components(separatedBy: "?").first ?? rawTarget
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        // 2. 读请求体（Content-Length 字节；没有就不读）。
        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        var body = Data(buffer[headerEnd.upperBound...])
        while body.count < contentLength {
            guard let piece = receiveSome(from: client) else { return }
            body.append(piece)
        }
        if body.count > contentLength {
            body = body.prefix(contentLength)
        }
        lock.lock()
        storedRequests.append(RecordedRequest(method: method, path: path, headers: headers, body: body))
        lock.unlock()

        // 3. 静默模式：不回任何东西，等客户端断开 / 超时。
        if script.silent {
            waitForClientClose(client: client)
            return
        }

        // 4. 响应头。
        var head = "HTTP/1.1 \(script.status) \(reasonPhrase(script.status))\r\n"
        for (name, value) in script.headers {
            head += "\(name): \(value)\r\n"
        }
        head += "Connection: close\r\n\r\n"
        guard sendAll(client, Data(head.utf8)) else {
            recordClientDisconnect()
            return
        }

        // 5. 分块。
        for (index, chunk) in script.chunks.enumerated() {
            if isStopped { return }
            let delay = index < script.chunkDelays.count ? script.chunkDelays[index] : 0
            if delay > 0 {
                // 分段睡，便于 stop() / 断开时尽快退出。
                var remaining = delay
                while remaining > 0 && !isStopped {
                    let step = min(remaining, 0.05)
                    usleep(UInt32(step * 1_000_000))
                    remaining -= step
                }
            }
            guard sendAll(client, chunk) else {
                recordClientDisconnect()
                return
            }
        }

        // 6. 保持连接：等客户端断开或 stop()。
        if script.holdOpenAfterChunks {
            waitForClientClose(client: client)
        }
    }

    /// 一直等到客户端关闭连接或服务器 stop()；检测到客户端断开就记一次。
    private func waitForClientClose(client: Int32) {
        var dropped = false
        while !isStopped {
            var pfd = pollfd(fd: client, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
            let ready = poll(&pfd, 1, 50)
            if ready > 0 {
                var byte: UInt8 = 0
                let n = recv(client, &byte, 1, 0)
                if n <= 0 {
                    dropped = true
                    break
                }
            }
        }
        if dropped {
            recordClientDisconnect()
        }
    }

    private func recordClientDisconnect() {
        lock.lock()
        disconnectedByClientCount += 1
        lock.unlock()
    }

    private func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 302: return "Found"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }

    private func receiveSome(from client: Int32) -> Data? {
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        let n = recv(client, &chunk, chunk.count, 0)
        guard n > 0 else { return nil }
        return Data(chunk[0..<n])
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

/// 线程安全的事件收集器（消费 `SSEClient.stream` 的测试用）。
final class SSEElementCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var elements: [SSEStreamEvent] = []

    func append(_ element: SSEStreamEvent) {
        lock.lock()
        elements.append(element)
        lock.unlock()
    }

    func snapshot() -> [SSEStreamEvent] {
        lock.lock()
        defer { lock.unlock() }
        return elements
    }

    var events: [SSEEvent] {
        snapshot().compactMap {
            if case .event(let event) = $0 { return event }
            return nil
        }
    }
}
