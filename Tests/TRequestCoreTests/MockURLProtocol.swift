import Foundation
import XCTest
@testable import TRequestCore

/// 挂在注入的 `URLSessionConfiguration` 上的 URLProtocol stub：不绑真实 socket。
final class MockURLProtocol: URLProtocol {
    struct Stub {
        var statusCode: Int = 200
        var headers: [String: String] = ["Content-Type": "application/json"]
        var body: Data = Data()
        var delay: TimeInterval = 0
        var error: Error?
        /// 分块下发（覆盖 `body`）：用于进度回调 / 取消半截文件测试。
        var chunks: [Data] = []
        /// 分块之间的间隔（秒）。
        var chunkInterval: TimeInterval = 0
    }

    private static let lock = NSLock()
    private static var storedStub = Stub()
    private static var storedRequests: [URLRequest] = []
    private static var storedBodies: [Data?] = []

    private let stateLock = NSLock()
    private var stopped = false

    // MARK: - 测试侧接口

    static func reset(stub: Stub = Stub()) {
        lock.lock()
        storedStub = stub
        storedRequests = []
        storedBodies = []
        lock.unlock()
    }

    static func setStub(_ stub: Stub) {
        lock.lock()
        storedStub = stub
        lock.unlock()
    }

    static var stub: Stub {
        lock.lock()
        defer { lock.unlock() }
        return storedStub
    }

    static var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return storedRequests
    }

    static var bodies: [Data?] {
        lock.lock()
        defer { lock.unlock() }
        return storedBodies
    }

    /// 用 stub 配置一份可注入的 `URLSessionConfiguration`。
    static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return configuration
    }

    // MARK: - URLProtocol

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let stub = MockURLProtocol.stub
        let body = request.bodyData
        MockURLProtocol.lock.lock()
        MockURLProtocol.storedRequests.append(request)
        MockURLProtocol.storedBodies.append(body)
        MockURLProtocol.lock.unlock()

        if let error = stub.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }

        let deliver: () -> Void = { [weak self] in
            guard let self, !self.isStopped else { return }
            guard let url = self.request.url,
                  let response = HTTPURLResponse(
                      url: url,
                      statusCode: stub.statusCode,
                      httpVersion: "HTTP/1.1",
                      headerFields: stub.headers
                  ) else {
                return
            }
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !stub.chunks.isEmpty {
                self.deliverChunks(stub.chunks, index: 0, interval: stub.chunkInterval)
            } else {
                if !stub.body.isEmpty {
                    self.client?.urlProtocol(self, didLoad: stub.body)
                }
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }

        if stub.delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + stub.delay, execute: deliver)
        } else {
            // 异步投递：URLSession 委托式回调在 startLoading 同步投递时可能被丢弃
            DispatchQueue.global().async(execute: deliver)
        }
    }

    private func deliverChunks(_ chunks: [Data], index: Int, interval: TimeInterval) {
        guard index < chunks.count else {
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let deliver: () -> Void = { [weak self] in
            guard let self, !self.isStopped else { return }
            self.client?.urlProtocol(self, didLoad: chunks[index])
            self.deliverChunks(chunks, index: index + 1, interval: interval)
        }
        if interval > 0 && index > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + interval, execute: deliver)
        } else {
            deliver()
        }
    }

    override func stopLoading() {
        stateLock.lock()
        stopped = true
        stateLock.unlock()
    }

    private var isStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }
}

extension URLRequest {
    /// URLProtocol 里请求体可能在 `httpBody`，也可能已被转成 `httpBodyStream`。
    var bodyData: Data? {
        if let httpBody { return httpBody }
        guard let stream = httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
