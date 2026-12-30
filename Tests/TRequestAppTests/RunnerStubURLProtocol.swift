import Foundation

/// App 侧批量运行测试用的 `URLProtocol` stub：按请求返回可配状态码 / 响应体 / 延迟 / 错误，
/// 记录收到的请求与同时在途峰值。只在本机内存里，不发真实网络。
final class RunnerStubURLProtocol: URLProtocol {
    struct Stub {
        var status: Int
        var headers: [String: String]
        var body: Data
        var delay: TimeInterval
        var error: Error?

        init(
            status: Int = 200,
            headers: [String: String] = ["Content-Type": "text/plain"],
            body: Data = Data("ok".utf8),
            delay: TimeInterval = 0,
            error: Error? = nil
        ) {
            self.status = status
            self.headers = headers
            self.body = body
            self.delay = delay
            self.error = error
        }
    }

    typealias Handler = @Sendable (URLRequest) -> Stub

    private static let lock = NSLock()
    private static var handler: Handler = { _ in Stub() }
    private static var storedRequests: [URLRequest] = []
    private static var activeCount = 0
    private static var peakCount = 0

    private let stateLock = NSLock()
    private var stopped = false
    private var completed = false

    /// 重置 stub（默认全部 200 "ok"）并清空记录。
    static func reset(_ handler: @escaping Handler = { _ in Stub() }) {
        lock.lock()
        self.handler = handler
        storedRequests = []
        activeCount = 0
        peakCount = 0
        lock.unlock()
    }

    /// 到目前为止收到的请求（按到达顺序）。
    static var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return storedRequests
    }

    /// 同时在途的最大请求数。
    static var peakConcurrent: Int {
        lock.lock()
        defer { lock.unlock() }
        return peakCount
    }

    static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RunnerStubURLProtocol.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let stub: Stub
        RunnerStubURLProtocol.lock.lock()
        RunnerStubURLProtocol.storedRequests.append(request)
        RunnerStubURLProtocol.activeCount += 1
        if RunnerStubURLProtocol.activeCount > RunnerStubURLProtocol.peakCount {
            RunnerStubURLProtocol.peakCount = RunnerStubURLProtocol.activeCount
        }
        stub = RunnerStubURLProtocol.handler(request)
        RunnerStubURLProtocol.lock.unlock()

        if let error = stub.error {
            complete()
            client?.urlProtocol(self, didFailWithError: error)
            return
        }

        let deliver: () -> Void = { [weak self] in
            guard let self else { return }
            self.complete()
            guard !self.isStopped else { return }
            guard let url = self.request.url,
                  let response = HTTPURLResponse(
                      url: url,
                      statusCode: stub.status,
                      httpVersion: "HTTP/1.1",
                      headerFields: stub.headers
                  ) else { return }
            guard !self.isStopped else { return }
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !stub.body.isEmpty {
                self.client?.urlProtocol(self, didLoad: stub.body)
            }
            guard !self.isStopped else { return }
            self.client?.urlProtocolDidFinishLoading(self)
        }

        if stub.delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + stub.delay, execute: deliver)
        } else {
            deliver()
        }
    }

    override func stopLoading() {
        stateLock.lock()
        stopped = true
        stateLock.unlock()
        complete()
    }

    /// 在途计数减一（只减一次）。
    private func complete() {
        stateLock.lock()
        let first = !completed
        completed = true
        stateLock.unlock()
        guard first else { return }
        RunnerStubURLProtocol.lock.lock()
        RunnerStubURLProtocol.activeCount = max(0, RunnerStubURLProtocol.activeCount - 1)
        RunnerStubURLProtocol.lock.unlock()
    }

    private var isStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }
}
