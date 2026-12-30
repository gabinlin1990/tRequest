import Foundation
import TRequestCore

/// 响应头 tab 里「Set-Cookie（N 条）」小节的一行（纯数据；界面只负责渲染）。
struct ResponseCookieRow: Identifiable, Equatable {
    /// 在这一批 `Set-Cookie` 头里的序号（0 起，列表 id 用）。
    let id: Int
    /// true = `SetCookieParser` 解析成功；false = 解析失败（或拿不到请求 URL），按 `raw` 原样显示。
    let parsed: Bool
    /// cookie 名（解析失败为空串）。
    let name: String
    /// cookie 完整值（解析失败为空串）。
    let value: String
    /// 给界面用的值（太长时截断加省略号；完整值在 `value` / 悬停提示的 `raw` 里）。
    let displayValue: String
    /// 属性摘要（`Path=/`、`Domain=example.com`、`过期 2027-01-01 00:00:00`、`Secure`、`HttpOnly`、`SameSite=Lax`）。
    let attributes: [String]
    /// 原始 `Set-Cookie` 头值。
    let raw: String
}

/// 响应 Cookie 展示的纯逻辑（响应头 tab 顶部小节用）：从 `HTTPResponse.setCookieHeaders` 生成可渲染的行。
/// 只读、不写盘、不碰 jar；不弹窗不联网，单测直接调。
enum ResponseCookieSupport {
    /// 值显示的最大字符数：超过就截断加「…」。
    static let maxValueLength = 80

    /// 小节标题：「Set-Cookie（N 条）」。
    static func title(count: Int) -> String {
        L10n.t("Set-Cookie（\(count) 条）", "Set-Cookie (\(count))")
    }

    /// 把响应头里的全部 `Set-Cookie` 原始值解析成展示行。
    ///
    /// - Parameters:
    ///   - setCookieHeaders: `HTTPResponse.setCookieHeaders`（CFNetwork 合并值已由 Core 拆好）。
    ///   - requestURL: 响应最终 URL（`HTTPResponse.finalURL`）；nil 时无法判定 domain / 默认 path → 按原文显示。
    ///   - now: 判断「已过期」用的当前时间（单测固定）。
    /// - Returns: 每条 `Set-Cookie` 一行（保持原顺序）；空输入 → 空数组（界面不显示小节）。
    static func rows(
        setCookieHeaders: [String],
        requestURL: URL?,
        now: Date = Date()
    ) -> [ResponseCookieRow] {
        setCookieHeaders.enumerated().map { index, raw in
            guard let requestURL,
                  let cookie = SetCookieParser.parse(headerValue: raw, requestURL: requestURL, now: now) else {
                return ResponseCookieRow(
                    id: index,
                    parsed: false,
                    name: "",
                    value: "",
                    displayValue: raw,
                    attributes: [],
                    raw: raw
                )
            }
            return ResponseCookieRow(
                id: index,
                parsed: true,
                name: cookie.name,
                value: cookie.value,
                displayValue: truncatedValue(cookie.value),
                attributes: attributes(for: cookie, now: now),
                raw: raw
            )
        }
    }

    /// 值太长时截断（`limit` 字符以内原样；超过 → 前缀 + 「…」）。
    static func truncatedValue(_ value: String, limit: Int = maxValueLength) -> String {
        guard value.count > limit, limit > 0 else { return value }
        return String(value.prefix(limit)) + "…"
    }

    /// 属性摘要（按固定顺序：Path → Domain → 过期 → Secure → HttpOnly → SameSite）。
    static func attributes(for cookie: Cookie, now: Date) -> [String] {
        var items: [String] = ["Path=\(cookie.path)"]
        items.append(cookie.hostOnly
            ? L10n.t("Domain=\(cookie.domain)（仅主机）", "Domain=\(cookie.domain) (host-only)")
            : "Domain=\(cookie.domain)")
        if let expiresAt = cookie.expiresAt {
            if expiresAt <= now {
                items.append(L10n.t("已过期（\(formatDate(expiresAt))）", "Expired (\(formatDate(expiresAt)))"))
            } else {
                items.append(L10n.t("过期 \(formatDate(expiresAt))", "Expires \(formatDate(expiresAt))"))
            }
        } else {
            items.append(L10n.t("会话 Cookie", "Session Cookie"))
        }
        if cookie.secure { items.append("Secure") }
        if cookie.httpOnly { items.append("HttpOnly") }
        if let sameSite = cookie.sameSite, !sameSite.isEmpty { items.append("SameSite=\(sameSite)") }
        return items
    }

    /// 过期时间显示格式（本地时区 `yyyy-MM-dd HH:mm:ss`）。
    static func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }
}
