import Foundation
import Darwin

/// App 侧 SSE 测试用的本地服务器（只绑 `127.0.0.1` 随机端口，不对外暴露、不联网）。
///
/// 真实 TCP socket（`URLProtocol` stub 会把数据攒到 finish 才交给 delegate，测不了 SSE 增量流）。
/// 按脚本回响应头 + 分块（可带延迟），可发完保持连接不关（停止 / 切走取消测试），
/// 并记录收到的请求、客户端是否主动断开。
final class SSEAppTestServer: @unchecked Sendable {
    struct Script: Sendable {
        var status: Int = 200
        var headers: [String: String] = ["Content-Type": "text/event-stream"]
        var chunks: [Data] = []
        var chunkDelays: [TimeInterval] = []
        /// 发完分块后保持连接不关（等客户端断开或 `stop()`）。
        var holdOpenAfterChunks: Bool = false

        init(
            status: Int = 200,
            headers: [String: String] = ["Content-Type": "text/event-stream"],
            chunks: [Data] = [],
            chunkDelays: [TimeInterval] = [],
            holdOpenAfterChunks: Bool = false
        ) {
            self.status = status
            self.headers = headers
            self.chunks = chunks
            self.chunkDelays = chunkDelays
            self.holdOpenAfterChunks = holdOpenAfterChunks
        }

        static func text(_ parts: [String], holdOpen: Bool = false, status: Int = 200) -> Script {
            Script(
                status: status,
                chunks: parts.map { Data($0.utf8) },
                holdOpenAfterChunks: holdOpen
            )
        }
    }

    struct RecordedRequest: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    let port: UInt16
    private let listenFD: Int32
    private let script: Script
    private let queue = DispatchQueue(label: "trequest.app-tests.sse-server")
    private let lock = NSLock()
    private var stopped = false
    private var currentClient: Int32 = -1
    private var storedRequests: [RecordedRequest] = []
    private var disconnectedByClientCount = 0

    init(script: Script) throws {
        self.script = script
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "SSEAppTestServer", code: Int(errno)) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bindResult == 0 else {
            let code = errno
            close(fd)
            throw NSError(domain: "SSEAppTestServer", code: Int(code))
        }
        guard listen(fd, 8) == 0 else {
            let code = errno
            close(fd)
            throw NSError(domain: "SSEAppTestServer", code: Int(code))
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard nameResult == 0 else {
            let code = errno
            close(fd)
            throw NSError(domain: "SSEAppTestServer", code: Int(code))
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

    var clientDisconnectCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return disconnectedByClientCount
    }

    func start() {
        queue.async { [weak self] in self?.acceptLoop() }
    }

    func stop() {
        lock.lock()
        let already = stopped
        stopped = true
        let client = currentClient
        lock.unlock()
        if !already {
            shutdown(listenFD, SHUT_RDWR)
            if client >= 0 { shutdown(client, SHUT_RDWR) }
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
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(listenFD, $0, &length) }
            }
            if client < 0 { continue }
            lock.lock()
            currentClient = client
            lock.unlock()
            handle(client: client)
            lock.lock()
            currentClient = -1
            lock.unlock()
            close(client)
        }
    }

    private func handle(client: Int32) {
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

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
        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        var body = Data(buffer[headerEnd.upperBound...])
        while body.count < contentLength {
            guard let piece = receiveSome(from: client) else { return }
            body.append(piece)
        }
        if body.count > contentLength { body = body.prefix(contentLength) }
        lock.lock()
        storedRequests.append(RecordedRequest(method: method, path: path, headers: headers, body: body))
        lock.unlock()

        var head = "HTTP/1.1 \(script.status) \(script.status == 200 ? "OK" : "Status")\r\n"
        for (name, value) in script.headers {
            head += "\(name): \(value)\r\n"
        }
        head += "Connection: close\r\n\r\n"
        guard sendAll(client, Data(head.utf8)) else {
            recordDisconnect()
            return
        }

        for (index, chunk) in script.chunks.enumerated() {
            if isStopped { return }
            let delay = index < script.chunkDelays.count ? script.chunkDelays[index] : 0
            if delay > 0 { usleep(UInt32(delay * 1_000_000)) }
            guard sendAll(client, chunk) else {
                recordDisconnect()
                return
            }
        }

        if script.holdOpenAfterChunks {
            var dropped = false
            while !isStopped {
                var pfd = pollfd(fd: client, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
                if poll(&pfd, 1, 50) > 0 {
                    var byte: UInt8 = 0
                    if recv(client, &byte, 1, 0) <= 0 {
                        dropped = true
                        break
                    }
                }
            }
            if dropped { recordDisconnect() }
        }
    }

    private func recordDisconnect() {
        lock.lock()
        disconnectedByClientCount += 1
        lock.unlock()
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
