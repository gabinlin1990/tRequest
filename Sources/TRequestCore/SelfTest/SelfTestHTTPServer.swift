import Foundation
import Darwin

/// 自检用本地 HTTP 服务错误。
public enum SelfTestHTTPServerError: Error, LocalizedError, CustomStringConvertible {
    case socketFailed(Int32)
    case bindFailed(Int32)
    case listenFailed(Int32)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .socketFailed(let code): return "创建 socket 失败（errno=\(code)）"
        case .bindFailed(let code): return "绑定 127.0.0.1 失败（errno=\(code)）"
        case .listenFailed(let code): return "listen 失败（errno=\(code)）"
        }
    }
}

/// 自检用的进程内本地 HTTP 服务。
///
/// 只绑 `127.0.0.1` 的随机端口，不对外暴露、不联网；接口刻意写死：
/// - `GET /hello` → 200 `{"message":"hello","ok":true}`
/// - `POST /echo` → 200，原样回显请求体
/// - 其它 → 404 `{"error":"not found"}`
public final class SelfTestHTTPServer: @unchecked Sendable {
    public let port: UInt16
    private let listenFD: Int32
    private let queue = DispatchQueue(label: "trequest.selftest.http")
    private let lock = NSLock()
    private var stopped = false

    public init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SelfTestHTTPServerError.socketFailed(errno) }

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
            throw SelfTestHTTPServerError.bindFailed(code)
        }

        guard listen(fd, 8) == 0 else {
            let code = errno
            close(fd)
            throw SelfTestHTTPServerError.listenFailed(code)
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
            throw SelfTestHTTPServerError.bindFailed(code)
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: actual.sin_port)
    }

    deinit {
        stop()
    }

    /// 后台线程开始接受连接。
    public func start() {
        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    /// 停止监听并关闭 socket（幂等，可重复调用）。
    public func stop() {
        lock.lock()
        let alreadyStopped = stopped
        stopped = true
        lock.unlock()
        if !alreadyStopped {
            // shutdown 让阻塞中的 poll/accept 立即返回。
            shutdown(listenFD, SHUT_RDWR)
        }
    }

    // MARK: - 内部

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func acceptLoop() {
        while !isStopped {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 100)
            if ready <= 0 {
                if ready < 0 && errno == EINTR { continue }
                continue
            }
            var clientAddr = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &clientAddr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                    accept(listenFD, sockaddrPointer, &length)
                }
            }
            if client < 0 {
                if errno == EINTR { continue }
                if isStopped { break }
                continue
            }
            handle(client: client)
            close(client)
        }
        close(listenFD)
    }

    private func handle(client: Int32) {
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        let separator = Data("\r\n\r\n".utf8)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var headerEnd: Range<Data.Index>?
        var expectedBody = 0

        while true {
            let received = recv(client, &buffer, buffer.count, 0)
            guard received > 0 else { break }
            data.append(buffer, count: received)
            if headerEnd == nil, let range = data.range(of: separator) {
                headerEnd = range
                let head = String(decoding: data[..<range.lowerBound], as: UTF8.self)
                expectedBody = Self.contentLength(in: head)
            }
            if let range = headerEnd, data.count >= range.upperBound + expectedBody {
                break
            }
        }

        guard let range = headerEnd else {
            sendResponse(client: client, status: 400, reason: "Bad Request",
                         body: Data("{\"error\":\"bad request\"}".utf8))
            return
        }

        let head = String(decoding: data[..<range.lowerBound], as: UTF8.self)
        let requestLine = head.components(separatedBy: "\r\n").first ?? ""
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        let method = parts.count > 0 ? String(parts[0]).uppercased() : ""
        let path = parts.count > 1 ? String(parts[1]) : ""
        let bodyEnd = min(data.endIndex, range.upperBound + expectedBody)
        let body = data.subdata(in: range.upperBound..<bodyEnd)

        switch (method, path) {
        case ("GET", "/hello"):
            sendResponse(client: client, status: 200, reason: "OK",
                         body: Data("{\"message\":\"hello\",\"ok\":true}".utf8))
        case ("POST", "/echo"):
            sendResponse(client: client, status: 200, reason: "OK", body: body)
        default:
            sendResponse(client: client, status: 404, reason: "Not Found",
                         body: Data("{\"error\":\"not found\"}".utf8))
        }
    }

    private func sendResponse(client: Int32, status: Int, reason: String, body: Data) {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: application/json\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        payload.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = send(client, base + sent, raw.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private static func contentLength(in head: String) -> Int {
        for line in head.components(separatedBy: "\r\n").dropFirst() {
            let pieces = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pieces.count == 2 else { continue }
            if pieces[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                return Int(pieces[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        return 0
    }
}
