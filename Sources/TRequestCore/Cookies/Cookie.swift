import Foundation

/// 一条 HTTP Cookie（RFC 6265）。
///
/// 由 `SetCookieParser.parse(headerValue:requestURL:)` 从响应头 `Set-Cookie` 解析出来，
/// 存在 `CookieJar` 里，之后由 `CookieJar.cookieHeader(for:)` 拼成请求头 `Cookie: a=1; b=2`。
///
/// - **身份**：`name + domain + path` 唯一（RFC 6265 §5.3）：同身份的新 cookie 覆盖旧的；
/// - **domain**：规范化后的小写域名（去掉前导点）；IP 主机就是 IP 字符串本身；
/// - **hostOnly**：`true` = 请求没有 `Domain` 属性（或主机是 IP 时 `Domain` 被忽略）——只发给这个主机本身，
///   子域不发；`false` = 带 `Domain` 属性——可发给该域及其子域（后缀匹配）；
/// - **expiresAt**：`nil` = 会话 cookie（只在内存，`CookieJar.save` 不写盘）；`<= now` 即过期。
public struct Cookie: Codable, Equatable, Sendable {
    /// Cookie 名（合法的 RFC 6265 token，解析时非法名直接跳过）。
    public var name: String
    /// Cookie 值（已去掉外层的双引号）。
    public var value: String
    /// 规范化域名：小写、无前导点（IP 主机就是 IP 字符串本身）。
    public var domain: String
    /// true = host-only（只发给 `domain` 这个主机本身）；false = 带 `Domain` 属性（可发给子域）。
    public var hostOnly: Bool
    /// 路径（总以 `/` 开头）。
    public var path: String
    /// 过期时间；nil = 会话 cookie（只在内存，不落盘）。`<= now` 即过期。
    public var expiresAt: Date?
    /// `Secure`：只在 https 请求里带上。
    public var secure: Bool
    /// `HttpOnly`：只记录属性（本地调试工具不做脚本访问限制，仅保留语义）。
    public var httpOnly: Bool
    /// `SameSite` 属性的原始值（`Lax` / `Strict` / `None` …，原样保留）；nil = 没写。
    public var sameSite: String?
    /// 写入时间（`CookieJar.cookieHeader` 的同长度 path 排序用：先创建的在前）。
    public var createdAt: Date
    /// 原始 `Set-Cookie` 头（诊断 / 调试用）。
    public var raw: String?

    public init(
        name: String,
        value: String,
        domain: String,
        hostOnly: Bool = true,
        path: String = "/",
        expiresAt: Date? = nil,
        secure: Bool = false,
        httpOnly: Bool = false,
        sameSite: String? = nil,
        createdAt: Date = Date(),
        raw: String? = nil
    ) {
        self.name = name
        self.value = value
        self.domain = domain
        self.hostOnly = hostOnly
        self.path = path
        self.expiresAt = expiresAt
        self.secure = secure
        self.httpOnly = httpOnly
        self.sameSite = sameSite
        self.createdAt = createdAt
        self.raw = raw
    }

    /// 容错解码：缺字段 / 类型不对回退默认值（空的 name / domain 由 `CookieJar` 在载入时丢弃），不抛错。
    public init(from decoder: Decoder) {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        func decode<T: Decodable>(_ key: CodingKeys, default fallback: T) -> T {
            guard let container,
                  let value = try? container.decodeIfPresent(T.self, forKey: key) else {
                return fallback
            }
            return value
        }
        self.name = decode(.name, default: "")
        self.value = decode(.value, default: "")
        self.domain = decode(.domain, default: "")
        self.hostOnly = decode(.hostOnly, default: true)
        self.path = decode(.path, default: "/")
        if let container, let date = try? container.decodeIfPresent(Date.self, forKey: .expiresAt) {
            self.expiresAt = date
        } else {
            self.expiresAt = nil
        }
        self.secure = decode(.secure, default: false)
        self.httpOnly = decode(.httpOnly, default: false)
        if let container, let sameSite = try? container.decodeIfPresent(String.self, forKey: .sameSite) {
            self.sameSite = sameSite
        } else {
            self.sameSite = nil
        }
        self.createdAt = decode(.createdAt, default: Date(timeIntervalSince1970: 0))
        if let container, let raw = try? container.decodeIfPresent(String.self, forKey: .raw) {
            self.raw = raw
        } else {
            self.raw = nil
        }
        if !self.path.hasPrefix("/") { self.path = "/" }
    }

    /// 是否已过期（`expiresAt <= now`；会话 cookie 永不过期）。解析出来的 `Max-Age<=0` 是 1970-01-01。
    public func isExpired(at now: Date) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt <= now
    }

    /// 会话 cookie（没有 `Expires` 也没有 `Max-Age`）。
    public var isSessionCookie: Bool { expiresAt == nil }

    /// 请求头里的一对 `name=value`。
    public var nameValue: String { "\(name)=\(value)" }

    /// `name=value` 的 UTF-8 字节数（`CookieJar` 的单 cookie 4 KB 上限按这个算）。
    public var nameValueByteCount: Int { name.utf8.count + 1 + value.utf8.count }

    /// 「同一条 cookie」：`name + domain + path` 相同（RFC 6265 §5.3 更新 / 删除旧 cookie 的依据）。
    public func hasSameIdentity(as other: Cookie) -> Bool {
        name == other.name && domain == other.domain && path == other.path
    }
}
