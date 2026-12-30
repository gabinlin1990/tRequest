import Foundation

/// Cookie Jar 持久化写盘错误。
public enum CookieJarError: Error, LocalizedError, CustomStringConvertible {
    case writeFailed(URL, String)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .writeFailed(let url, let detail):
            return "写入 Cookie 失败：\(url.path)（\(detail)）"
        }
    }
}

/// Cookie Jar 文件结构（`{ "schemaVersion": 1, "cookies": [...] }`）。
public struct CookieJarFile: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var cookies: [Cookie]

    public init(schemaVersion: Int = CookieJar.currentSchemaVersion, cookies: [Cookie] = []) {
        self.schemaVersion = schemaVersion
        self.cookies = cookies
    }

    /// 容错解码：缺字段 / 未知版本回退（`cookies` 不是数组 → 空表），不抛错。
    public init(from decoder: Decoder) {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        if let container, let version = try? container.decodeIfPresent(Int.self, forKey: .schemaVersion) {
            self.schemaVersion = version
        } else {
            self.schemaVersion = CookieJar.currentSchemaVersion
        }
        if let container, let cookies = try? container.decodeIfPresent([Cookie].self, forKey: .cookies) {
            self.cookies = cookies
        } else {
            self.cookies = []
        }
    }
}

/// Cookie 仓库（RFC 6265 风格的轻量实现，Core 纯逻辑、无网络）。
///
/// - **线程安全**：内部一把 `NSLock` 保护全部状态（`HTTPClient` 并发发送可以共用同一个 jar）；
/// - **存**：`store(setCookieHeaders:for:)` 解析并写入（同 `name + domain + path` 覆盖旧的；过期 / `Max-Age<=0` → 删旧不留新）；
/// - **取**：`cookieHeader(for:)` 按 host（host-only 精确 / 带 Domain 的后缀匹配）+ path 前缀 + `Secure` 仅 https + 未过期
///   筛出 cookie，按 path 长度降序、`createdAt` 升序拼成 `a=1; b=2`（没有匹配 → nil）；
/// - **上限**：最多 `maxCount`（默认 1000）条，超了淘汰 `createdAt` 最早的；单条 `name=value` UTF-8 字节数超过
///   `maxCookieBytes`（默认 4096）直接丢弃（不存也不删旧的）；
/// - **持久化**：`save(to:)` 写 JSON（`schemaVersion` + `cookies`，原子写、目录 0700、文件 0600；只写非会话 cookie ——
///   `expiresAt == nil` 的会话 cookie 不落盘）；`load(from:)` 读回并替换内存内容（坏文件 / 缺文件 → 空，不抛错；
///   顺手丢掉过期 / 非法 / 超限的条目）；
/// - **时钟**可注入（单测用），默认 `Date()`。
public final class CookieJar: @unchecked Sendable {
    /// 默认最多存多少条。
    public static let defaultMaxCount = 1000
    /// 单条 cookie 的 `name=value` UTF-8 字节数上限。
    public static let defaultMaxCookieBytes = 4096
    /// 当前文件 schema 版本。
    public static let currentSchemaVersion = 1

    private let lock = NSLock()
    private var stored: [Cookie] = []
    /// 最多保留条数（≥ 1）。
    public let maxCount: Int
    /// 单条 cookie `name=value` 字节数上限（≥ 1）。
    public let maxCookieBytes: Int
    /// 当前时间来源（默认 `Date()`；单测可注入固定时钟）。
    public let clock: @Sendable () -> Date

    public init(
        maxCount: Int = CookieJar.defaultMaxCount,
        maxCookieBytes: Int = CookieJar.defaultMaxCookieBytes,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.maxCount = max(maxCount, 1)
        self.maxCookieBytes = max(maxCookieBytes, 1)
        self.clock = clock
    }

    // MARK: - 存

    /// 存入一组 `Set-Cookie` 头（来自某个响应，`url` 是发出请求的 URL）。
    ///
    /// 每条头按 `SetCookieParser.parse` 解析：非法头跳过；同 `name + domain + path` 覆盖旧的；
    /// 过期 / `Max-Age<=0` → 删掉同身份的旧 cookie、不存新的。返回接受（存入或删除）的条数。
    @discardableResult
    public func store(setCookieHeaders: [String], for url: URL) -> Int {
        let now = clock()
        let parsed = setCookieHeaders.compactMap {
            SetCookieParser.parse(headerValue: $0, requestURL: url, now: now)
        }
        lock.lock()
        defer { lock.unlock() }
        var accepted = 0
        for cookie in parsed {
            guard cookie.nameValueByteCount <= maxCookieBytes else { continue }
            accepted += 1
            if cookie.isExpired(at: now) {
                removeLocked(matching: cookie)
            } else {
                putLocked(cookie)
            }
        }
        removeExpiredLocked(now: now)
        evictOverflowLocked()
        return accepted
    }

    /// 直接放一条已经构造好的 cookie（同身份覆盖；过期 → 删旧的；超限丢弃）。返回是否被接受。
    @discardableResult
    public func store(_ cookie: Cookie) -> Bool {
        guard cookie.nameValueByteCount <= maxCookieBytes else { return false }
        let now = clock()
        lock.lock()
        defer { lock.unlock() }
        if cookie.isExpired(at: now) {
            removeLocked(matching: cookie)
        } else {
            putLocked(cookie)
        }
        evictOverflowLocked()
        return true
    }

    // MARK: - 取

    /// 给请求 URL 拼 `Cookie` 请求头的值（`a=1; b=2`）；没有匹配的 cookie → nil。
    ///
    /// 匹配：host（host-only 精确 / Domain 后缀）+ path 前缀（点边界，RFC 6265 §5.1.4）+ `Secure` 只给 https + 未过期。
    /// 顺序：path 字节长度降序 → `createdAt` 升序 → name 升序。
    public func cookieHeader(for url: URL) -> String? {
        let now = clock()
        lock.lock()
        defer { lock.unlock() }
        let matching = matchingLocked(for: url, now: now)
        guard !matching.isEmpty else { return nil }
        return matching.map(\.nameValue).joined(separator: "; ")
    }

    /// 列出存着的 cookie（`host` 为 nil → 全部；给了 host → 该 host 能用的：host-only 精确 / 后缀匹配）。
    /// 不含已过期；按 `createdAt` 升序、再按 name 排序。
    public func cookies(for host: String? = nil) -> [Cookie] {
        let now = clock()
        lock.lock()
        defer { lock.unlock() }
        let normalizedHost = host.map { SetCookieParser.normalizeHost($0) }
        return stored
            .filter { cookie in
                guard !cookie.isExpired(at: now) else { return false }
                guard let normalizedHost else { return true }
                return Self.hostMatches(cookie: cookie, host: normalizedHost)
            }
            .sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.name < rhs.name
            }
    }

    /// 清空内存里的全部 cookie（不碰磁盘文件；要落盘请再 `save(to:)`）。
    public func removeAll() {
        lock.lock()
        stored.removeAll()
        lock.unlock()
    }

    /// 删掉已过期的 cookie，返回删掉的条数。
    @discardableResult
    public func removeExpired() -> Int {
        let now = clock()
        lock.lock()
        defer { lock.unlock() }
        return removeExpiredLocked(now: now)
    }

    /// 当前内存里存了多少条（含会话 cookie；不含已被清掉的过期条目）。
    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return stored.count
    }

    // MARK: - 持久化

    /// 从 JSON 文件读回并**替换**内存内容。文件缺失 / 损坏 / 结构不对 → 空表，不抛错。
    ///
    /// 载入时丢掉：过期条目、空 name / 空 domain、`name=value` 超限的条目、重复身份（后来的保留）；
    /// 超过 `maxCount` 时淘汰 `createdAt` 最早的。
    public func load(from url: URL) {
        SecureFilePermissions.hardenFile(url)
        let now = clock()
        var loaded: [Cookie] = []
        if let data = try? Data(contentsOf: url),
           let file = try? JSONCoding.decode(CookieJarFile.self, from: data) {
            loaded = file.cookies
        }
        lock.lock()
        defer { lock.unlock() }
        stored = []
        for var cookie in loaded {
            guard !cookie.name.isEmpty, !cookie.domain.isEmpty else { continue }
            cookie.domain = SetCookieParser.normalizeHost(cookie.domain)
            if !cookie.path.hasPrefix("/") { cookie.path = "/" }
            guard cookie.nameValueByteCount <= maxCookieBytes else { continue }
            guard cookie.expiresAt != nil, !cookie.isExpired(at: now) else { continue }
            if let index = stored.firstIndex(where: { $0.hasSameIdentity(as: cookie) }) {
                stored[index] = cookie
            } else {
                stored.append(cookie)
            }
        }
        evictOverflowLocked()
    }

    /// 写 JSON 文件（`schemaVersion` + `cookies`；只写带 `expiresAt` 的持久 cookie，会话 cookie 不落盘）。
    ///
    /// 原子写（同目录临时文件 + 替换）、目录 0700、文件 0600（`SecureFilePermissions`）。
    public func save(to url: URL) throws {
        lock.lock()
        let snapshot = stored.filter { $0.expiresAt != nil }
        lock.unlock()
        let data: Data
        do {
            data = try JSONCoding.encode(CookieJarFile(schemaVersion: Self.currentSchemaVersion, cookies: snapshot))
        } catch {
            throw CookieJarError.writeFailed(url, error.localizedDescription)
        }
        let fileManager = FileManager.default
        let directory = url.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: SecureFilePermissions.directoryMode]
            )
        } catch {
            throw CookieJarError.writeFailed(url, error.localizedDescription)
        }
        SecureFilePermissions.hardenDirectory(directory)
        let tempURL = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: tempURL, options: .atomic)
            SecureFilePermissions.hardenFile(tempURL)
            if fileManager.fileExists(atPath: url.path) {
                _ = try fileManager.replaceItemAt(url, withItemAt: tempURL)
            } else {
                try fileManager.moveItem(at: tempURL, to: url)
            }
            SecureFilePermissions.hardenFile(url)
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw CookieJarError.writeFailed(url, error.localizedDescription)
        }
    }

    // MARK: - 内部（调用方已持锁）

    private func putLocked(_ cookie: Cookie) {
        if let index = stored.firstIndex(where: { $0.hasSameIdentity(as: cookie) }) {
            stored[index] = cookie
        } else {
            stored.append(cookie)
        }
    }

    private func removeLocked(matching cookie: Cookie) {
        stored.removeAll { $0.hasSameIdentity(as: cookie) }
    }

    @discardableResult
    private func removeExpiredLocked(now: Date) -> Int {
        let before = stored.count
        stored.removeAll { $0.isExpired(at: now) }
        return before - stored.count
    }

    /// 超过 `maxCount`：淘汰 `createdAt` 最早的（同一时刻先插入的先淘汰）。
    private func evictOverflowLocked() {
        while stored.count > maxCount {
            var oldestIndex = 0
            for index in 1..<stored.count where stored[index].createdAt < stored[oldestIndex].createdAt {
                oldestIndex = index
            }
            stored.remove(at: oldestIndex)
        }
    }

    private func matchingLocked(for url: URL, now: Date) -> [Cookie] {
        guard let rawHost = url.host, !rawHost.isEmpty else { return [] }
        let host = SetCookieParser.normalizeHost(rawHost)
        let isHTTPS = url.scheme?.lowercased() == "https"
        let requestPath = SetCookieParser.requestPath(of: url)
        return stored
            .filter { cookie in
                guard !cookie.isExpired(at: now) else { return false }
                if cookie.secure, !isHTTPS { return false }
                guard Self.hostMatches(cookie: cookie, host: host) else { return false }
                return Self.pathMatches(cookiePath: cookie.path, requestPath: requestPath)
            }
            .sorted { lhs, rhs in
                let lhsLength = lhs.path.utf8.count
                let rhsLength = rhs.path.utf8.count
                if lhsLength != rhsLength { return lhsLength > rhsLength }
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.name < rhs.name
            }
    }

    /// host 匹配：host-only 必须精确相等；带 Domain 的允许后缀匹配（`host == domain` 或 `.domain` 结尾）。
    static func hostMatches(cookie: Cookie, host: String) -> Bool {
        if cookie.hostOnly {
            return host == cookie.domain
        }
        return SetCookieParser.domainMatches(host: host, domain: cookie.domain)
    }

    /// path 匹配（RFC 6265 §5.1.4）：相等；或 cookie-path 是 request-path 的前缀且
    /// （cookie-path 以 `/` 结尾，或 request-path 紧接的字符是 `/`）。
    static func pathMatches(cookiePath: String, requestPath: String) -> Bool {
        if cookiePath == requestPath { return true }
        guard requestPath.hasPrefix(cookiePath) else { return false }
        if cookiePath.hasSuffix("/") { return true }
        let nextIndex = requestPath.index(requestPath.startIndex, offsetBy: cookiePath.count)
        return requestPath[nextIndex] == "/"
    }
}
