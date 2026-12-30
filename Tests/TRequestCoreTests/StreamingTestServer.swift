import Foundation
import Darwin

/// 测试用的本地流式 HTTP 服务（只绑 `127.0.0.1` 随机端口，不对外暴露、不联网）。
///
/// 真实走 TCP socket：先发响应头 + `Content-Length`，再按节奏分块慢发响应体，
/// 用来验证真实 `URLSession` 流式落盘 / 多块进度回调 / 取消时删除半截临时文件。
/// （`URLProtocol` stub 会把 `didLoad` 攒到 finish 才交给 delegate，测不了流式中途状态。）
final class StreamingTestServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let queue = DispatchQueue(label: "trequest.tests.streaming-server")
    private let lock = NSLock()
    private var stopped = false

    /// 每个分块的字节数。
    let chunkSize: Int
    /// 分块数量。
    let chunkCount: Int
    /// 分块间隔（微秒）。
    let chunkInterval: UInt32

    init(chunkSize: Int = 4096, chunkCount: Int = 6, chunkInterval: UInt32 = 20_000) throws {
        self.chunkSize = chunkSize
        self.chunkCount = chunkCount
        self.chunkInterval = chunkInterval

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "StreamingTestServer", code: Int(errno)) }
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
            throw NSError(domain: "StreamingTestServer", code: Int(code))
        }
        guard listen(fd, 8) == 0 else {
            let code = errno
            close(fd)
            throw NSError(domain: "StreamingTestServer", code: Int(code))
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
            throw NSError(domain: "StreamingTestServer", code: Int(code))
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: actual.sin_port)
    }

    deinit {
        stop()
        close(listenFD)
    }

    var baseURL: String { "http://127.0.0.1:\(port)" }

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
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        // 读掉请求头（只处理一个简单 GET/POST）
        var buffer = [UInt8](repeating: 0, count: 4096)
        let received = recv(client, &buffer, buffer.count, 0)
        guard received > 0 else { return }

        let total = chunkSize * chunkCount
        var head = "HTTP/1.1 200 OK\r\n"
        head += "Content-Type: text/plain\r\n"
        head += "Content-Length: \(total)\r\n"
        head += "Connection: close\r\n\r\n"
        guard sendAll(client, Data(head.utf8)) else { return }

        let chunk = Data(repeating: 0x61, count: chunkSize)
        for index in 0..<chunkCount {
            guard !isStopped else { return }
            guard sendAll(client, chunk) else { return } // 客户端取消 → EPIPE，退出
            if index < chunkCount - 1, chunkInterval > 0 {
                usleep(chunkInterval)
            }
        }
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
