import Foundation
import CryptoKit
@testable import TRequestCore

/// 测试用本地 WebSocket 服务器（原始 socket）：完成 HTTP Upgrade 握手、解析客户端 masked frames
/// （text / binary / ping / pong / close）、发服务端 frames（不 mask）、记录握手头与收到的消息。
///
/// 每个测试起一个实例（随机端口，绑 127.0.0.1），只接一个客户端连接。
final class WebSocketTestServer: @unchecked Sendable {
    struct Handshake: Sendable {
        /// true = 完成 101 握手；false = 回 `status` 的普通 HTTP 响应（如 401）并关连接。
        var accept: Bool = true
        /// `accept == false` 时回的状态码。
        var status: Int = 401
        /// 101 响应里附加的头（如 `Sec-WebSocket-Protocol` / `Set-Cookie`）。
        var extraHeaders: [String: String] = [:]
        /// true = 读完请求头后完全沉默、不回应（测连接超时）。
        var silent: Bool = false

        static let accept = Handshake()
        static func reject(_ status: Int) -> Handshake { Handshake(accept: false, status: status) }
        static let silent = Handshake(silent: true)
    }

    struct RecordedHandshake: Sendable {
        let method: String
        let target: String
        /// 小写 header 名 → 值。
        let headers: [String: String]
    }

    struct RecordedClose: Sendable, Equatable {
        /// close 帧里的状态码（空 payload 的 close 帧为 nil）。
        let code: UInt16?
        let reason: String
    }

    private static let magic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    let port: UInt16
    private let listenFD: Int32
    private let handshake: Handshake
    /// 收到客户端 ping 时自动回 pong（默认 true；关掉测 ping 超时）。
    private let autoPong: Bool
    private let queue = DispatchQueue(label: "trequest.tests.ws-server")
    private let lock = NSLock()

    private var stopped = false
    private var clientFD: Int32 = -1
    private var handshakes: [RecordedHandshake] = []
    private var texts: [String] = []
    private var binaries: [Data] = []
    private var pings: [Data] = []
    private var pongs: [Data] = []
    private var closes: [RecordedClose] = []
    private var handshakeCompleted = false
    private var clientDisconnected = false
    private var serverClosedSocket = false
    private var closeSentByServer = false
    private var readBuffer = Data()

    init(handshake: Handshake = .accept, autoPong: Bool = true) throws {
        self.handshake = handshake
        self.autoPong = autoPong
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "WebSocketTestServer", code: Int(errno)) }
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
            throw NSError(domain: "WebSocketTestServer", code: Int(code))
        }
        guard listen(fd, 8) == 0 else {
            let code = errno
            close(fd)
            throw NSError(domain: "WebSocketTestServer", code: Int(code))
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
            throw NSError(domain: "WebSocketTestServer", code: Int(code))
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: actual.sin_port)
        queue.async { [weak self] in self?.acceptLoop() }
    }

    deinit {
        stop()
    }

    /// `ws://127.0.0.1:<port>`
    var baseURL: String { "ws://127.0.0.1:\(port)" }
    /// `http://127.0.0.1:<port>`（HTTP 响应那侧的 URL；cookie 匹配用）。
    var httpBaseURL: String { "http://127.0.0.1:\(port)" }

    // MARK: - 记录读取

    var recordedHandshakes: [RecordedHandshake] {
        lock.lock()
        defer { lock.unlock() }
        return handshakes
    }

    /// 第一次握手请求的头（小写名字）。
    var handshakeHeaders: [String: String] {
        recordedHandshakes.first?.headers ?? [:]
    }

    var isHandshakeCompleted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return handshakeCompleted
    }

    var receivedTexts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return texts
    }

    var receivedBinaries: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return binaries
    }

    var receivedPings: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return pings
    }

    var receivedPongs: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return pongs
    }

    var receivedCloses: [RecordedClose] {
        lock.lock()
        defer { lock.unlock() }
        return closes
    }

    /// 客户端主动断开（读到 EOF）时为 true。
    var isClientDisconnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return clientDisconnected
    }

    // MARK: - 服务端主动动作

    /// 发一条文本消息（服务端帧不 mask）。
    func sendText(_ text: String) {
        sendFrame(opcode: 0x1, payload: Data(text.utf8))
    }

    /// 发一条二进制消息。
    func sendBinary(_ data: Data) {
        sendFrame(opcode: 0x2, payload: data)
    }

    /// 发一个 ping 帧（payload 默认 "hi"）。
    func sendPing(_ payload: Data = Data("hi".utf8)) {
        sendFrame(opcode: 0x9, payload: payload)
    }

    /// 发 close 帧并（在客户端回应后）由读循环收尾。
    func sendClose(code: UInt16, reason: String = "") {
        var payload = Data()
        payload.append(UInt8((code >> 8) & 0xff))
        payload.append(UInt8(code & 0xff))
        payload.append(Data(reason.utf8))
        lock.lock()
        closeSentByServer = true
        lock.unlock()
        sendFrame(opcode: 0x8, payload: payload)
    }

    /// 不发 close 帧直接断开 TCP（模拟服务器异常掉线）。
    func closeConnection() {
        lock.lock()
        serverClosedSocket = true
        let fd = clientFD
        lock.unlock()
        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
        }
    }

    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        let client = clientFD
        lock.unlock()
        shutdown(listenFD, SHUT_RDWR)
        close(listenFD)
        if client >= 0 {
            shutdown(client, SHUT_RDWR)
        }
    }

    // MARK: - 等待辅助

    @discardableResult
    func waitUntil(timeout: TimeInterval = 3, _ condition: @escaping @Sendable () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(10_000)
        }
        return condition()
    }

    @discardableResult
    func waitForHandshakeCompleted(timeout: TimeInterval = 3) -> Bool {
        waitUntil(timeout: timeout) { [self] in isHandshakeCompleted }
    }

    @discardableResult
    func waitForClientDisconnect(timeout: TimeInterval = 3) -> Bool {
        waitUntil(timeout: timeout) { [self] in isClientDisconnected }
    }

    @discardableResult
    func waitForTextCount(_ count: Int, timeout: TimeInterval = 3) -> Bool {
        waitUntil(timeout: timeout) { [self] in receivedTexts.count >= count }
    }

    @discardableResult
    func waitForBinaryCount(_ count: Int, timeout: TimeInterval = 3) -> Bool {
        waitUntil(timeout: timeout) { [self] in receivedBinaries.count >= count }
    }

    @discardableResult
    func waitForPingCount(_ count: Int, timeout: TimeInterval = 3) -> Bool {
        waitUntil(timeout: timeout) { [self] in receivedPings.count >= count }
    }

    @discardableResult
    func waitForCloseCount(_ count: Int, timeout: TimeInterval = 3) -> Bool {
        waitUntil(timeout: timeout) { [self] in receivedCloses.count >= count }
    }

    // MARK: - 接受连接 / 处理连接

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
            // 对端先关时写 socket 返回 EPIPE 而不是给测试进程发 SIGPIPE（否则整个 xctest 被杀）。
            var noSigPipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            lock.lock()
            clientFD = client
            lock.unlock()
            handleClient(client)
            lock.lock()
            clientFD = -1
            lock.unlock()
            close(client)
            if isStopped { break }
        }
    }

    private func handleClient(_ client: Int32) {
        // 1. 读请求头。
        let terminator = Data("\r\n\r\n".utf8)
        var buffer = Data()
        var headerEnd: Range<Data.Index>?
        while headerEnd == nil {
            if isStopped || serverDidClose { return }
            guard let piece = pollRead(client, timeout: 1.0) else {
                if isStopped || serverDidClose { return }
                continue
            }
            if piece.isEmpty { return } // EOF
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
        let target = String(parts[1])
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        lock.lock()
        handshakes.append(RecordedHandshake(method: method, target: target, headers: headers))
        lock.unlock()
        // 请求头之后可能已经带着客户端帧的字节。
        readBuffer = Data(buffer[headerEnd.upperBound...])

        // 2. 静默模式：读完请求后什么也不回，等测试 stop() 或客户端断开。
        if handshake.silent {
            while !isStopped && !serverDidClose {
                if let piece = pollRead(client, timeout: 0.05), piece.isEmpty { break }
            }
            return
        }

        // 3. 拒绝握手：回普通 HTTP 响应并关连接。
        if !handshake.accept {
            let response = "HTTP/1.1 \(handshake.status) \(reasonPhrase(handshake.status))\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            _ = sendAll(client, Data(response.utf8))
            // 给客户端一点时间读响应再关。
            usleep(100_000)
            return
        }

        // 4. 101 握手响应。
        guard let key = headers["sec-websocket-key"], !key.isEmpty else { return }
        let accept = Data(Insecure.SHA1.hash(data: Data((key + Self.magic).utf8))).base64EncodedString()
        var response = "HTTP/1.1 101 Switching Protocols\r\n"
        response += "Upgrade: websocket\r\n"
        response += "Connection: Upgrade\r\n"
        response += "Sec-WebSocket-Accept: \(accept)\r\n"
        for (name, value) in handshake.extraHeaders {
            response += "\(name): \(value)\r\n"
        }
        response += "\r\n"
        lock.lock()
        let lockedHead = response
        lock.unlock()
        guard sendAll(client, Data(lockedHead.utf8)) else { return }
        lock.lock()
        handshakeCompleted = true
        lock.unlock()

        // 5. 帧循环：解析客户端 masked frames。
        while !isStopped && !serverDidClose {
            while let frame = nextFrame() {
                process(frame, client: client)
            }
            if let piece = pollRead(client, timeout: 0.05) {
                if piece.isEmpty {
                    // 客户端关连接（EOF）。
                    lock.lock()
                    clientDisconnected = true
                    lock.unlock()
                    return
                }
                readBuffer.append(piece)
                while let frame = nextFrame() {
                    process(frame, client: client)
                }
            }
        }
    }

    private var serverDidClose: Bool {
        lock.lock()
        defer { lock.unlock() }
        return serverClosedSocket
    }

    /// 非阻塞（最多 `timeout` 秒）读一段数据：返回 nil = 暂时没数据；空 Data = 对端关闭（EOF）。
    private func pollRead(_ client: Int32, timeout: TimeInterval) -> Data? {
        var pfd = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
        let ready = poll(&pfd, 1, Int32(timeout * 1000))
        guard ready > 0 else { return nil }
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        let n = recv(client, &chunk, chunk.count, 0)
        if n < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK { return nil }
            return Data()
        }
        if n == 0 { return Data() }
        return Data(chunk[0..<n])
    }

    // MARK: - 客户端帧解析

    private struct ClientFrame {
        let opcode: UInt8
        let payload: Data
    }

    /// 从 `readBuffer` 取出一帧完整（已 unmask）的客户端帧；不够一帧返回 nil。
    private func nextFrame() -> ClientFrame? {
        let data = readBuffer
        guard data.count >= 2 else { return nil }
        let start = data.startIndex
        let first = data[start]
        let second = data[start + 1]
        let opcode = first & 0x0f
        let masked = (second & 0x80) != 0
        var length = Int(second & 0x7f)
        var offset = 2
        if length == 126 {
            guard data.count >= offset + 2 else { return nil }
            length = (Int(data[start + offset]) << 8) | Int(data[start + offset + 1])
            offset += 2
        } else if length == 127 {
            guard data.count >= offset + 8 else { return nil }
            var value: UInt64 = 0
            for i in 0..<8 {
                value = (value << 8) | UInt64(data[start + offset + i])
            }
            guard value <= UInt64(Int.max) else { return nil }
            length = Int(value)
            offset += 8
        }
        var maskKey: [UInt8] = []
        if masked {
            guard data.count >= offset + 4 else { return nil }
            maskKey = (0..<4).map { data[start + offset + $0] }
            offset += 4
        }
        guard data.count >= offset + length else { return nil }
        var payload = Data(data[start + offset ..< start + offset + length])
        if masked {
            for i in 0..<payload.count {
                payload[i] ^= maskKey[i % 4]
            }
        }
        readBuffer = Data(data[(start + offset + length)..<data.endIndex])
        return ClientFrame(opcode: opcode, payload: payload)
    }

    private func process(_ frame: ClientFrame, client: Int32) {
        switch frame.opcode {
        case 0x1:
            let text = String(decoding: frame.payload, as: UTF8.self)
            lock.lock()
            texts.append(text)
            lock.unlock()
        case 0x2:
            lock.lock()
            binaries.append(frame.payload)
            lock.unlock()
        case 0x9:
            lock.lock()
            pings.append(frame.payload)
            lock.unlock()
            if autoPong {
                sendFrame(opcode: 0xA, payload: frame.payload)
            }
        case 0xA:
            lock.lock()
            pongs.append(frame.payload)
            lock.unlock()
        case 0x8:
            var code: UInt16?
            var reason = ""
            if frame.payload.count >= 2 {
                let p = Data(frame.payload)
                code = (UInt16(p[p.startIndex]) << 8) | UInt16(p[p.startIndex + 1])
                if frame.payload.count > 2 {
                    reason = String(decoding: frame.payload.dropFirst(2), as: UTF8.self)
                }
            }
            lock.lock()
            closes.append(RecordedClose(code: code, reason: reason))
            let shouldEcho = !closeSentByServer
            if shouldEcho { closeSentByServer = true }
            lock.unlock()
            if shouldEcho {
                // 客户端先发 close：按协议回一个 close 帧。
                var payload = Data()
                let echoCode = code ?? 1000
                payload.append(UInt8((echoCode >> 8) & 0xff))
                payload.append(UInt8(echoCode & 0xff))
                sendFrame(opcode: 0x8, payload: payload)
            }
        default:
            break
        }
    }

    // MARK: - 发送

    private func sendFrame(opcode: UInt8, payload: Data) {
        lock.lock()
        let fd = clientFD
        lock.unlock()
        guard fd >= 0 else { return }
        let frame = Self.makeFrame(opcode: opcode, payload: payload)
        lock.lock()
        _ = sendAll(fd, frame)
        lock.unlock()
    }

    /// 服务端帧：FIN=1、不 mask。
    static func makeFrame(opcode: UInt8, payload: Data) -> Data {
        var out = Data()
        out.append(0x80 | opcode)
        let count = payload.count
        if count < 126 {
            out.append(UInt8(count))
        } else if count < 65536 {
            out.append(126)
            out.append(UInt8((count >> 8) & 0xff))
            out.append(UInt8(count & 0xff))
        } else {
            out.append(127)
            let value = UInt64(count)
            for i in (0..<8).reversed() {
                out.append(UInt8((value >> (UInt64(8 * i))) & 0xff))
            }
        }
        out.append(payload)
        return out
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

    private func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 101: return "Switching Protocols"
        case 200: return "OK"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 500: return "Internal Server Error"
        default: return "Status"
        }
    }
}

/// 线程安全的事件收集器（消费 `WebSocketSession.events` 的测试用）。
final class WebSocketEventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [WebSocketEvent] = []
    private var finished = false

    func append(_ event: WebSocketEvent) {
        lock.lock()
        stored.append(event)
        lock.unlock()
    }

    func markFinished() {
        lock.lock()
        finished = true
        lock.unlock()
    }

    var events: [WebSocketEvent] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    var texts: [String] {
        events.compactMap {
            if case .text(let text) = $0 { return text }
            return nil
        }
    }

    var last: WebSocketEvent? { events.last }

    /// 在后台任务里把事件流收集进本对象（流结束 / 出错后 `isFinished == true`）。
    static func collect(_ stream: AsyncStream<WebSocketEvent>) -> WebSocketEventCollector {
        let collector = WebSocketEventCollector()
        Task.detached {
            for await event in stream {
                collector.append(event)
            }
            collector.markFinished()
        }
        return collector
    }
}

/// 异步轮询等待（测试用）：条件满足或超时返回。
@discardableResult
func wsWaitUntil(_ timeout: TimeInterval = 3, _ condition: @escaping @Sendable () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}
