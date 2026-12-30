import XCTest
@testable import TRequestCore

/// Cookie Jar（Core）：`SetCookieParser` / `Cookie` / `CookieJar` / `SetCookieHeaders` + `HTTPClient` / `SSEClient` 集成。
final class CookieTests: XCTestCase {

    private let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

    private func url(_ string: String) -> URL {
        URL(string: string)!
    }

    private func makeTempDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-cookie-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    // MARK: - Set-Cookie 解析

    func testParseBasicNameValueAndDefaults() throws {
        let cookie = try XCTUnwrap(SetCookieParser.parse(
            headerValue: "sid=abc123",
            requestURL: url("http://example.com/app/page"),
            now: fixedNow
        ))
        XCTAssertEqual(cookie.name, "sid")
        XCTAssertEqual(cookie.value, "abc123")
        XCTAssertEqual(cookie.domain, "example.com")
        XCTAssertTrue(cookie.hostOnly, "没写 Domain → host-only")
        XCTAssertEqual(cookie.path, "/app", "默认 path = 请求路径的目录")
        XCTAssertNil(cookie.expiresAt)
        XCTAssertTrue(cookie.isSessionCookie)
        XCTAssertFalse(cookie.secure)
        XCTAssertFalse(cookie.httpOnly)
        XCTAssertNil(cookie.sameSite)
        XCTAssertEqual(cookie.createdAt, fixedNow)
        XCTAssertEqual(cookie.raw, "sid=abc123")
    }

    func testParseValueWithEqualsAndQuotes() throws {
        let quoted = try XCTUnwrap(SetCookieParser.parse(
            headerValue: "token=\"a=b=c\"; Path=/",
            requestURL: url("https://example.com/"),
            now: fixedNow
        ))
        XCTAssertEqual(quoted.value, "a=b=c", "外层双引号去掉，里面等号保留")

        let unquoted = try XCTUnwrap(SetCookieParser.parse(
            headerValue: "t=a=b",
            requestURL: url("https://example.com/"),
            now: fixedNow
        ))
        XCTAssertEqual(unquoted.value, "a=b")

        let semicolonInQuotes = try XCTUnwrap(SetCookieParser.parse(
            headerValue: "a=\"x;y\"; Path=/",
            requestURL: url("https://example.com/"),
            now: fixedNow
        ))
        XCTAssertEqual(semicolonInQuotes.value, "x;y", "引号里的分号不切段")
    }

    func testParseAllAttributes() throws {
        let cookie = try XCTUnwrap(SetCookieParser.parse(
            headerValue: "sid=abc; Path=/api; Domain=.Example.COM; Expires=Wed, 21 Oct 2035 07:28:00 GMT; Secure; HttpOnly; SameSite=Lax",
            requestURL: url("https://www.example.com/login"),
            now: fixedNow
        ))
        XCTAssertEqual(cookie.domain, "example.com", "Domain 去前导点 + 小写")
        XCTAssertFalse(cookie.hostOnly)
        XCTAssertEqual(cookie.path, "/api")
        XCTAssertEqual(cookie.expiresAt, Date(timeIntervalSince1970: 2_076_564_480), "2035-10-21T07:28:00Z")
        XCTAssertTrue(cookie.secure)
        XCTAssertTrue(cookie.httpOnly)
        XCTAssertEqual(cookie.sameSite, "Lax")
    }

    func testParseDomainWithoutLeadingDotAndUppercaseHost() throws {
        let cookie = try XCTUnwrap(SetCookieParser.parse(
            headerValue: "a=1; Domain=example.com",
            requestURL: url("https://WWW.Example.com/x"),
            now: fixedNow
        ))
        XCTAssertEqual(cookie.domain, "example.com")
        XCTAssertFalse(cookie.hostOnly)
    }

    func testParseExpiresOldDateFormats() {
        let expected = Date(timeIntervalSince1970: 784_111_777) // 1994-11-06T08:49:37Z
        XCTAssertEqual(SetCookieParser.parseDate("Sun, 06 Nov 1994 08:49:37 GMT"), expected, "IMF-fixdate")
        XCTAssertEqual(SetCookieParser.parseDate("Sunday, 06-Nov-94 08:49:37 GMT"), expected, "RFC 850")
        XCTAssertEqual(SetCookieParser.parseDate("Sun Nov  6 08:49:37 1994"), expected, "asctime")
        XCTAssertEqual(SetCookieParser.parseDate("Sun, 06-Nov-1994 08:49:37 GMT"), expected, "RFC 1123 带横杠")
    }

    func testParseDateTwoDigitYearRules() {
        XCTAssertEqual(
            SetCookieParser.parseDate("Sun, 06 Nov 69 08:49:37 GMT"),
            SetCookieParser.parseDate("Sun, 06 Nov 2069 08:49:37 GMT"),
            "69 → 2069"
        )
        XCTAssertEqual(
            SetCookieParser.parseDate("Sun, 06 Nov 70 08:49:37 GMT"),
            SetCookieParser.parseDate("Sun, 06 Nov 1970 08:49:37 GMT"),
            "70 → 1970"
        )
        XCTAssertNil(SetCookieParser.parseDate("not a date"))
        XCTAssertNil(SetCookieParser.parseDate(""))
        XCTAssertNil(SetCookieParser.parseDate("Mon, 31 Feb 2025 00:00:00 GMT"), "2 月 31 日不认")
        XCTAssertNil(SetCookieParser.parseDate("Sun, 06 Nov 1994 25:00:00 GMT"), "小时越界不认")
    }

    func testParseInvalidExpiresIgnoredSoCookieIsSessionCookie() throws {
        let cookie = try XCTUnwrap(SetCookieParser.parse(
            headerValue: "a=1; Expires=not-a-date; Path=/",
            requestURL: url("https://example.com/"),
            now: fixedNow
        ))
        XCTAssertNil(cookie.expiresAt)
    }

    func testParseMaxAgeTakesPrecedenceOverExpires() throws {
        let cookie = try XCTUnwrap(SetCookieParser.parse(
            headerValue: "a=1; Expires=Wed, 21 Oct 2015 07:28:00 GMT; Max-Age=60",
            requestURL: url("https://example.com/"),
            now: fixedNow
        ))
        XCTAssertEqual(cookie.expiresAt, fixedNow.addingTimeInterval(60), "Max-Age 优先于 Expires")
        XCTAssertFalse(cookie.isExpired(at: fixedNow))
        XCTAssertTrue(cookie.isExpired(at: fixedNow.addingTimeInterval(61)))
    }

    func testParseMaxAgeZeroOrNegativeExpiresImmediately() throws {
        for value in ["0", "-1", "-9999"] {
            let cookie = try XCTUnwrap(SetCookieParser.parse(
                headerValue: "a=1; Max-Age=\(value)",
                requestURL: url("https://example.com/"),
                now: fixedNow
            ))
            XCTAssertEqual(cookie.expiresAt, Date(timeIntervalSince1970: 0), "Max-Age=\(value) → 立即过期")
            XCTAssertTrue(cookie.isExpired(at: fixedNow))
        }
    }

    func testParseInvalidMaxAgeFallsBackToExpires() throws {
        let cookie = try XCTUnwrap(SetCookieParser.parse(
            headerValue: "a=1; Max-Age=abc; Expires=Wed, 21 Oct 2035 07:28:00 GMT",
            requestURL: url("https://example.com/"),
            now: fixedNow
        ))
        XCTAssertEqual(cookie.expiresAt, Date(timeIntervalSince1970: 2_076_564_480))
    }

    func testParseDomainNotMatchingHostIsRejected() {
        XCTAssertNil(
            SetCookieParser.parse(headerValue: "a=1; Domain=example.com", requestURL: url("https://evil.com/"), now: fixedNow),
            "Domain 不是请求主机的后缀 → 拒绝整条 cookie"
        )
        XCTAssertNil(
            SetCookieParser.parse(headerValue: "a=1; Domain=ample.com", requestURL: url("https://example.com/"), now: fixedNow),
            "后缀必须落在点边界上"
        )
    }

    func testParseIPHostIgnoresDomainAttribute() throws {
        let withoutDomain = try XCTUnwrap(SetCookieParser.parse(
            headerValue: "a=1",
            requestURL: url("http://127.0.0.1:8080/x"),
            now: fixedNow
        ))
        XCTAssertTrue(withoutDomain.hostOnly)
        XCTAssertEqual(withoutDomain.domain, "127.0.0.1")

        let withDomain = try XCTUnwrap(SetCookieParser.parse(
            headerValue: "a=1; Domain=127.0.0.1",
            requestURL: url("http://127.0.0.1:8080/x"),
            now: fixedNow
        ))
        XCTAssertTrue(withDomain.hostOnly, "IP 主机：Domain 属性忽略，保持 host-only")
        XCTAssertEqual(withDomain.domain, "127.0.0.1")

        let otherDomain = try XCTUnwrap(SetCookieParser.parse(
            headerValue: "a=1; Domain=example.com",
            requestURL: url("http://127.0.0.1:8080/x"),
            now: fixedNow
        ))
        XCTAssertTrue(otherDomain.hostOnly)
        XCTAssertEqual(otherDomain.domain, "127.0.0.1")
    }

    func testParseSecureAndHttpOnlyAreValuedAttributes() throws {
        let cookie = try XCTUnwrap(SetCookieParser.parse(
            headerValue: "a=1; secure; HTTPONLY",
            requestURL: url("https://example.com/"),
            now: fixedNow
        ))
        XCTAssertTrue(cookie.secure)
        XCTAssertTrue(cookie.httpOnly)
    }

    func testParseSameSiteKeptAsString() throws {
        let lax = try XCTUnwrap(SetCookieParser.parse(
            headerValue: "a=1; SameSite=strict",
            requestURL: url("https://example.com/"),
            now: fixedNow
        ))
        XCTAssertEqual(lax.sameSite, "strict", "解析保留原样字符串")
        let none = try XCTUnwrap(SetCookieParser.parse(
            headerValue: "a=1; SameSite=None; Secure",
            requestURL: url("https://example.com/"),
            now: fixedNow
        ))
        XCTAssertEqual(none.sameSite, "None")
    }

    func testParsePathNotStartingWithSlashUsesDefaultPath() throws {
        let cookie = try XCTUnwrap(SetCookieParser.parse(
            headerValue: "a=1; Path=relative",
            requestURL: url("https://example.com/dir/page"),
            now: fixedNow
        ))
        XCTAssertEqual(cookie.path, "/dir")
    }

    func testParseInvalidHeadersReturnNil() {
        let u = url("https://example.com/")
        XCTAssertNil(SetCookieParser.parse(headerValue: "", requestURL: u, now: fixedNow))
        XCTAssertNil(SetCookieParser.parse(headerValue: "   ", requestURL: u, now: fixedNow))
        XCTAssertNil(SetCookieParser.parse(headerValue: "noequals", requestURL: u, now: fixedNow))
        XCTAssertNil(SetCookieParser.parse(headerValue: "=value", requestURL: u, now: fixedNow))
        XCTAssertNil(SetCookieParser.parse(headerValue: "bad name=1", requestURL: u, now: fixedNow))
        XCTAssertNil(SetCookieParser.parse(headerValue: "a=1\r\nX-Evil: 1", requestURL: u, now: fixedNow), "控制字符")
        XCTAssertNil(SetCookieParser.parse(headerValue: "a=\"line\nbreak\"", requestURL: u, now: fixedNow))
        XCTAssertNil(SetCookieParser.parse(headerValue: "a=1", requestURL: url("about:blank"), now: fixedNow), "没有主机")
    }

    func testParseUnknownAttributesIgnored() throws {
        let cookie = try XCTUnwrap(SetCookieParser.parse(
            headerValue: "a=1; Priority=High; Partitioned; Foo=bar; Path=/",
            requestURL: url("https://example.com/"),
            now: fixedNow
        ))
        XCTAssertEqual(cookie.value, "1")
        XCTAssertEqual(cookie.path, "/")
    }

    func testDefaultPathRules() {
        XCTAssertEqual(SetCookieParser.defaultPath(for: url("http://h/a/b/c")), "/a/b")
        XCTAssertEqual(SetCookieParser.defaultPath(for: url("http://h/a/")), "/a")
        XCTAssertEqual(SetCookieParser.defaultPath(for: url("http://h/a")), "/")
        XCTAssertEqual(SetCookieParser.defaultPath(for: url("http://h/")), "/")
        XCTAssertEqual(SetCookieParser.defaultPath(for: url("http://h")), "/")
        XCTAssertEqual(SetCookieParser.defaultPath(for: url("http://h/a/b?x=1")), "/a", "query 不参与")
    }

    // MARK: - Set-Cookie 多条收集

    func testCollectFromAllHeaderFieldsCaseInsensitive() {
        let fields: [AnyHashable: Any] = [
            "content-type": "text/plain",
            "SET-COOKIE": "a=1; Path=/",
            "set-cookie": "b=2; Path=/"
        ]
        let collected = SetCookieHeaders.collect(from: fields)
        XCTAssertEqual(SetCookieHeaders.collect(from: fields).count, 2, "两个不同大小写的 Set-Cookie key 都算")
        XCTAssertTrue(collected.contains("a=1; Path=/"))
        XCTAssertTrue(collected.contains("b=2; Path=/"))
        XCTAssertTrue(SetCookieHeaders.collect(from: ["Content-Type": "text/plain"]).isEmpty)
    }

    func testSplitCombinedSetCookieHeaderSkipsExpiresComma() {
        let combined = "a=1; Expires=Wed, 21 Oct 2015 07:28:00 GMT; Path=/, b=2; Path=/"
        XCTAssertEqual(SetCookieHeaders.splitCombined(combined), [
            "a=1; Expires=Wed, 21 Oct 2015 07:28:00 GMT; Path=/",
            "b=2; Path=/"
        ])
        XCTAssertEqual(SetCookieHeaders.splitCombined("only=1; Path=/"), ["only=1; Path=/"])
        XCTAssertEqual(
            SetCookieHeaders.splitCombined("x=1; Expires=Thu, 01 Jan 1970 00:00:00 GMT, y=\"a,b\"; Path=/"),
            ["x=1; Expires=Thu, 01 Jan 1970 00:00:00 GMT", "y=\"a,b\"; Path=/"],
            "引号里的逗号不切"
        )
    }

    // MARK: - CookieJar：存 / 取

    func testJarStoreAndCookieHeaderBasic() {
        let jar = CookieJar(clock: { [fixedNow] in fixedNow })
        XCTAssertEqual(jar.store(setCookieHeaders: ["sid=abc"], for: url("http://example.com/app/set")), 1)
        XCTAssertEqual(jar.cookieHeader(for: url("http://example.com/app/get")), "sid=abc")
        XCTAssertEqual(jar.cookieHeader(for: url("http://example.com/app/deep/x")), "sid=abc")
        XCTAssertNil(jar.cookieHeader(for: url("http://example.com/other")), "path 默认是 /app")
        XCTAssertEqual(jar.cookies(for: nil).map(\.name), ["sid"])
    }

    func testJarReplacesSameNameDomainPath() {
        let jar = CookieJar(clock: { [fixedNow] in fixedNow })
        jar.store(setCookieHeaders: ["a=1; Path=/"], for: url("http://example.com/"))
        jar.store(setCookieHeaders: ["a=2; Path=/"], for: url("http://example.com/"))
        XCTAssertEqual(jar.count, 1, "name + domain + path 相同 → 覆盖")
        XCTAssertEqual(jar.cookieHeader(for: url("http://example.com/")), "a=2")
    }

    func testJarSameNameDifferentPathKeptSeparately() {
        let jar = CookieJar(clock: { [fixedNow] in fixedNow })
        let clock = MutableClock(fixedNow)
        let jarWithClock = CookieJar(clock: { clock.now })
        jarWithClock.store(setCookieHeaders: ["a=root; Path=/"], for: url("http://example.com/"))
        clock.advance(1)
        jarWithClock.store(setCookieHeaders: ["a=api; Path=/api"], for: url("http://example.com/"))
        XCTAssertEqual(jarWithClock.count, 2)
        XCTAssertEqual(jarWithClock.cookieHeader(for: url("http://example.com/api/x")), "a=api; a=root", "长 path 在前")
        XCTAssertEqual(jarWithClock.cookieHeader(for: url("http://example.com/other")), "a=root")
        XCTAssertEqual(jar.cookieHeader(for: url("http://example.com/")), nil)
    }

    func testJarExpiredCookieNotStored() {
        let jar = CookieJar(clock: { [fixedNow] in fixedNow })
        jar.store(setCookieHeaders: ["a=1; Expires=Thu, 01 Jan 1970 00:00:00 GMT"], for: url("https://example.com/"))
        XCTAssertEqual(jar.count, 0)
        XCTAssertNil(jar.cookieHeader(for: url("https://example.com/")))
        XCTAssertNil(jar.cookieHeader(for: url("https://example.com/")))
    }

    func testJarMaxAgeZeroDeletesExistingCookie() {
        let jar = CookieJar(clock: { [fixedNow] in fixedNow })
        jar.store(setCookieHeaders: ["sid=abc; Path=/"], for: url("https://example.com/"))
        XCTAssertEqual(jar.count, 1)
        let accepted = jar.store(setCookieHeaders: ["sid=; Max-Age=0; Path=/"], for: url("https://example.com/"))
        XCTAssertEqual(accepted, 1)
        XCTAssertEqual(jar.count, 0, "Max-Age=0 删掉同身份旧 cookie")
        XCTAssertNil(jar.cookieHeader(for: url("https://example.com/")))
    }

    func testJarPastExpiresDeletesExistingCookie() {
        let jar = CookieJar(clock: { [fixedNow] in fixedNow })
        jar.store(setCookieHeaders: ["sid=abc; Path=/"], for: url("https://example.com/"))
        jar.store(setCookieHeaders: ["sid=x; Expires=Wed, 21 Oct 2015 07:28:00 GMT; Path=/"], for: url("https://example.com/"))
        XCTAssertEqual(jar.count, 0)
        XCTAssertEqual(jar.store(setCookieHeaders: ["sid=x; Max-Age=0; Path=/other"], for: url("https://example.com/")), 1)
        XCTAssertEqual(jar.count, 0)
    }

    func testJarHostOnlyCookieNotSentToSubdomain() {
        let jar = CookieJar(clock: { [fixedNow] in fixedNow })
        jar.store(setCookieHeaders: ["a=1"], for: url("http://example.com/"))
        XCTAssertEqual(jar.cookieHeader(for: url("http://example.com/")), "a=1")
        XCTAssertNil(jar.cookieHeader(for: url("http://api.example.com/")), "host-only 只发给这个主机")
        XCTAssertNil(jar.cookieHeader(for: url("http://notexample.com/")))
    }

    func testJarDomainCookieSentToApexAndSubdomains() {
        let jar = CookieJar(clock: { [fixedNow] in fixedNow })
        jar.store(setCookieHeaders: ["d=1; Domain=example.com; Path=/"], for: url("http://www.example.com/"))
        XCTAssertEqual(jar.cookieHeader(for: url("http://example.com/")), "d=1")
        XCTAssertEqual(jar.cookieHeader(for: url("http://api.example.com/")), "d=1")
        XCTAssertEqual(jar.cookieHeader(for: url("http://a.b.example.com/")), "d=1")
        XCTAssertNil(jar.cookieHeader(for: url("http://notexample.com/")), "后缀不带点边界不算")
        XCTAssertNil(jar.cookieHeader(for: url("http://evil.com/example.com")))
    }

    func testJarSecureCookieOnlySentOverHTTPS() {
        let jar = CookieJar(clock: { [fixedNow] in fixedNow })
        jar.store(setCookieHeaders: ["s=1; Secure; Path=/"], for: url("https://example.com/"))
        XCTAssertEqual(jar.cookieHeader(for: url("https://example.com/x")), "s=1")
        XCTAssertNil(jar.cookieHeader(for: url("http://example.com/x")), "Secure 只给 https")
    }

    func testJarPathMatchingRules() {
        let jar = CookieJar(clock: { [fixedNow] in fixedNow })
        jar.store(setCookieHeaders: ["a=1; Path=/api"], for: url("http://example.com/"))
        XCTAssertEqual(jar.cookieHeader(for: url("http://example.com/api")), "a=1")
        XCTAssertEqual(jar.cookieHeader(for: url("http://example.com/api/users")), "a=1")
        XCTAssertEqual(jar.cookieHeader(for: url("http://example.com/api/users?x=1")), "a=1")
        XCTAssertNil(jar.cookieHeader(for: url("http://example.com/apix")), "点边界：/api 不匹配 /apix")
        XCTAssertNil(jar.cookieHeader(for: url("http://example.com/other")))

        let jar2 = CookieJar(clock: { [fixedNow] in fixedNow })
        jar2.store(setCookieHeaders: ["b=2; Path=/api/"], for: url("http://example.com/"))
        XCTAssertEqual(jar2.cookieHeader(for: url("http://example.com/api/")), "b=2")
        XCTAssertEqual(jar2.cookieHeader(for: url("http://example.com/api/x")), "b=2")
        XCTAssertNil(jar2.cookieHeader(for: url("http://example.com/api")))
    }

    func testJarCookieHeaderOrderLongestPathFirst() {
        let jar = CookieJar(clock: { [fixedNow] in fixedNow })
        jar.store(setCookieHeaders: ["root=1; Path=/"], for: url("http://example.com/"))
        jar.store(setCookieHeaders: ["api=2; Path=/api"], for: url("http://example.com/"))
        jar.store(setCookieHeaders: ["users=3; Path=/api/users"], for: url("http://example.com/"))
        XCTAssertEqual(jar.cookieHeader(for: url("http://example.com/api/users/list")), "users=3; api=2; root=1")

        // 同 path 长度：createdAt 早的在前
        let early = Date(timeIntervalSince1970: 1_600_000_000)
        let jar2 = CookieJar(clock: { [fixedNow] in fixedNow })
        jar2.store(Cookie(name: "later", value: "1", domain: "example.com", createdAt: early.addingTimeInterval(10)))
        jar2.store(Cookie(name: "earlier", value: "2", domain: "example.com", createdAt: early))
        XCTAssertEqual(jar2.cookieHeader(for: url("http://example.com/")), "earlier=2; later=1")
    }

    func testJarCookieHeaderNilWhenNothingMatches() {
        let jar = CookieJar(clock: { [fixedNow] in fixedNow })
        XCTAssertNil(jar.cookieHeader(for: url("http://example.com/")))
        jar.store(setCookieHeaders: ["s=1; Secure; Path=/"], for: url("https://example.com/"))
        XCTAssertNil(jar.cookieHeader(for: url("http://example.com/")))
        XCTAssertNil(jar.cookieHeader(for: url("https://other.com/")))
    }

    func testJarCookiesForHost() {
        let jar = CookieJar(clock: { [fixedNow] in fixedNow })
        jar.store(setCookieHeaders: ["a=1"], for: url("http://example.com/"))
        jar.store(setCookieHeaders: ["d=2; Domain=example.com"], for: url("http://www.example.com/"))
        jar.store(setCookieHeaders: ["x=3"], for: url("http://other.com/"))

        XCTAssertEqual(Set(jar.cookies(for: nil).map(\.name)), ["a", "d", "x"])
        XCTAssertEqual(Set(jar.cookies(for: "example.com").map(\.name)), ["a", "d"])
        XCTAssertEqual(Set(jar.cookies(for: "api.example.com").map(\.name)), ["d"], "host-only 的 a 不给子域")
        XCTAssertEqual(Set(jar.cookies(for: "OTHER.com").map(\.name)), ["x"], "host 大小写不敏感")
    }

    func testJarRemoveExpiredAndRemoveAll() {
        let clock = MutableClock(fixedNow)
        let jar = CookieJar(clock: { clock.now })
        jar.store(setCookieHeaders: ["short=1; Max-Age=10; Path=/"], for: url("http://example.com/"))
        jar.store(setCookieHeaders: ["long=2; Max-Age=1000; Path=/"], for: url("http://example.com/"))
        jar.store(setCookieHeaders: ["session=3; Path=/"], for: url("http://example.com/"))
        XCTAssertEqual(jar.count, 3)

        clock.advance(20)
        XCTAssertEqual(jar.cookieHeader(for: url("http://example.com/")), "long=2; session=3", "过期的不带")
        XCTAssertEqual(jar.removeExpired(), 1)
        XCTAssertEqual(jar.count, 2)

        jar.removeAll()
        XCTAssertEqual(jar.count, 0)
        XCTAssertNil(jar.cookieHeader(for: url("http://example.com/")))
    }

    func testJarEvictsOldestWhenOverMaxCount() {
        let clock = MutableClock(fixedNow)
        let jar = CookieJar(maxCount: 3, clock: { clock.now })
        for (index, name) in ["a", "b", "c", "d"].enumerated() {
            clock.set(fixedNow.addingTimeInterval(Double(index)))
            jar.store(setCookieHeaders: ["\(name)=\(index); Path=/"], for: url("http://example.com/"))
        }
        XCTAssertEqual(jar.count, 3)
        XCTAssertEqual(Set(jar.cookies(for: nil).map(\.name)), ["b", "c", "d"], "淘汰 createdAt 最早的 a")
        XCTAssertEqual(jar.cookieHeader(for: url("http://example.com/")), "b=1; c=2; d=3")
    }

    func testJarDropsOversizedCookie() {
        let jar = CookieJar(maxCookieBytes: 16, clock: { [fixedNow] in fixedNow })
        XCTAssertEqual(jar.store(setCookieHeaders: ["a=1; Path=/"], for: url("http://example.com/")), 1)
        let big = String(repeating: "x", count: 40)
        XCTAssertEqual(jar.store(setCookieHeaders: ["big=\(big); Path=/", "a=\(big); Path=/"], for: url("http://example.com/")), 0)
        XCTAssertEqual(jar.count, 1, "超限的直接丢弃")
        XCTAssertEqual(jar.cookieHeader(for: url("http://example.com/")), "a=1", "超限的同名 cookie 不覆盖 / 不删除旧的")
    }

    func testJarThreadSafeUnderConcurrentStoreAndRead() {
        let jar = CookieJar()
        let target = url("http://example.com/path")
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            if index % 2 == 0 {
                _ = jar.store(setCookieHeaders: ["c\((index / 2) % 10)=v\(index); Path=/"], for: target)
            } else {
                _ = jar.cookieHeader(for: target)
                _ = jar.cookies(for: "example.com")
                _ = jar.removeExpired()
            }
        }
        XCTAssertEqual(jar.count, 10, "10 个不同名字，各自被覆盖多次，最后剩 10 条")
        let header = jar.cookieHeader(for: target)
        XCTAssertNotNil(header)
        XCTAssertEqual(header?.split(separator: ";").count, 10)
    }

    // MARK: - 持久化

    func testPersistenceRoundTrip() throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("cookies.json")
        let expiry = Date(timeIntervalSince1970: 2_000_000_000)

        let jar = CookieJar(clock: { [fixedNow] in fixedNow })
        jar.store(setCookieHeaders: [
            "a=1; Path=/; Expires=Fri, 18 May 2033 03:33:20 GMT; Secure; HttpOnly; SameSite=Lax",
            "b=2; Path=/api; Domain=example.com; Max-Age=3600",
            "session=3; Path=/"
        ], for: url("https://example.com/"))
        try jar.save(to: fileURL)

        let data = try Data(contentsOf: fileURL)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"schemaVersion\""))
        XCTAssertFalse(text.contains("session=3"), "会话 cookie 不落盘")
        XCTAssertEqual(SecureFilePermissions.permissions(of: directory), 0o700, "目录 0700")
        XCTAssertEqual(SecureFilePermissions.permissions(of: fileURL), 0o600, "文件 0600")

        let loaded = CookieJar(clock: { [fixedNow] in fixedNow })
        loaded.load(from: fileURL)
        XCTAssertEqual(Set(loaded.cookies(for: nil).map(\.name)), ["a", "b"])
        let a = try XCTUnwrap(loaded.cookies(for: nil).first { $0.name == "a" })
        XCTAssertEqual(a.value, "1")
        XCTAssertEqual(a.expiresAt, expiry, "日期按 ISO8601 往返")
        XCTAssertTrue(a.secure)
        XCTAssertTrue(a.httpOnly)
        XCTAssertEqual(a.sameSite, "Lax")
        XCTAssertEqual(a.domain, "example.com")
        XCTAssertEqual(a.hostOnly, true)
        let b = try XCTUnwrap(loaded.cookies(for: nil).first { $0.name == "b" })
        XCTAssertEqual(b.path, "/api")
        XCTAssertFalse(b.hostOnly)
        XCTAssertEqual(b.expiresAt, fixedNow.addingTimeInterval(3600))
        XCTAssertEqual(loaded.cookieHeader(for: url("https://example.com/api/x")), "b=2; a=1", "长 path 在前")
    }

    func testLoadIgnoresMissingOrCorruptFile() throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("cookies.json")

        let jar = CookieJar()
        jar.store(setCookieHeaders: ["a=1; Path=/"], for: url("http://example.com/"))
        jar.load(from: fileURL)
        XCTAssertEqual(jar.count, 0, "文件不存在 → 空表（替换内存内容）")

        try Data("{ not json".utf8).write(to: fileURL)
        jar.store(setCookieHeaders: ["a=1; Path=/"], for: url("http://example.com/"))
        jar.load(from: fileURL)
        XCTAssertEqual(jar.count, 0, "坏 JSON → 空表，不崩")

        try Data("{\"schemaVersion\": 1, \"cookies\": \"oops\"}".utf8).write(to: fileURL)
        jar.store(setCookieHeaders: ["a=1; Path=/"], for: url("http://example.com/"))
        jar.load(from: fileURL)
        XCTAssertEqual(jar.count, 0, "cookies 不是数组 → 空表")
    }

    func testLoadIsTolerantToPartialEntries() throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("cookies.json")
        let json = """
        {
          "schemaVersion": 99,
          "cookies": [
            {"name": "good", "value": "1", "domain": "Example.COM", "hostOnly": false, "path": "/", "expiresAt": "2033-05-18T03:33:20Z", "secure": false, "httpOnly": false, "createdAt": "2024-01-01T00:00:00Z"},
            {"name": "", "value": "x", "domain": "example.com", "expiresAt": "2033-05-18T03:33:20Z"},
            {"name": "expired", "value": "x", "domain": "example.com", "expiresAt": "2000-01-01T00:00:00Z"},
            {"name": "badtype", "value": 5, "domain": "example.com", "secure": "yes", "expiresAt": "2033-05-18T03:33:20Z", "createdAt": "2024-01-01T00:00:00Z"}
          ]
        }
        """
        try Data(json.utf8).write(to: fileURL)
        let jar = CookieJar(clock: { [fixedNow] in fixedNow })
        jar.load(from: fileURL)
        let names = Set(jar.cookies(for: nil).map(\.name))
        XCTAssertTrue(names.contains("good"), "未知 schemaVersion 也尽量读")
        XCTAssertTrue(names.contains("badtype"), "字段类型不对回退默认值")
        XCTAssertFalse(names.contains("expired"), "过期条目载入时丢掉")
        XCTAssertEqual(jar.cookies(for: nil).count, 2, "空 name 的条目丢掉")
        XCTAssertEqual(jar.cookies(for: nil).first { $0.name == "good" }?.domain, "example.com", "domain 规范化小写")

        // 保存到已存在的文件（覆盖写）
        let saveJar = CookieJar(clock: { [fixedNow] in fixedNow })
        saveJar.store(setCookieHeaders: ["z=9; Path=/; Max-Age=3600"], for: url("http://example.com/"))
        try saveJar.save(to: fileURL)
        try saveJar.save(to: fileURL)
        let reloaded = CookieJar(clock: { [fixedNow] in fixedNow })
        reloaded.load(from: fileURL)
        XCTAssertEqual(reloaded.cookies(for: nil).map(\.name), ["z"])
    }

    // MARK: - HTTPClient 集成（真实本地 socket）

    func testHTTPClientCollectsMultipleSetCookieHeaders() async throws {
        let server = try ScriptedRawHTTPServer(responses: [
            rawResponse(status: 200, headers: [
                ("Set-Cookie", "a=1; Path=/"),
                ("Set-Cookie", "b=2; Path=/"),
                ("Content-Type", "text/plain")
            ], body: "ok")
        ])
        server.start()
        defer { server.stop() }

        let client = HTTPClient()
        let request = APIRequest(name: "cookies", method: .get, url: server.baseURL + "/set")
        let response = try await client.send(request, timeout: 10)

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.setCookieHeaders.count, 2, "两条 Set-Cookie 都收进 setCookieHeaders：\(response.setCookieHeaders)")
        let combined = response.setCookieHeaders.joined(separator: " | ")
        XCTAssertTrue(combined.contains("a=1"), combined)
        XCTAssertTrue(combined.contains("b=2"), combined)
    }

    func testHTTPClientStoresCookiesAndSendsThemOnNextRequest() async throws {
        let server = try ScriptedRawHTTPServer(responses: [
            rawResponse(status: 200, headers: [("Set-Cookie", "sid=abc; Path=/a")], body: "one"),
            rawResponse(status: 200, headers: [], body: "two")
        ])
        server.start()
        defer { server.stop() }

        let jar = CookieJar()
        let client = HTTPClient()
        _ = try await client.send(APIRequest(name: "one", method: .get, url: server.baseURL + "/a/set"), timeout: 10, cookieJar: jar)
        XCTAssertEqual(jar.cookieHeader(for: url(server.baseURL + "/a/x")), "sid=abc", "首次响应的 Set-Cookie 存进 jar")

        _ = try await client.send(APIRequest(name: "two", method: .get, url: server.baseURL + "/a/get"), timeout: 10, cookieJar: jar)
        XCTAssertEqual(server.requests.count, 2)
        XCTAssertNil(server.requests[0].headers["cookie"], "第一次请求没有 cookie")
        XCTAssertEqual(server.requests[1].headers["cookie"], "sid=abc", "第二次请求自动带 Cookie 头")
    }

    func testHTTPClientDefaultPathAppliedForCookieStoredAcrossRequests() async throws {
        let server = try ScriptedRawHTTPServer(responses: [
            rawResponse(status: 200, headers: [("Set-Cookie", "p=1; Path=relative-ignored")], body: "one"),
            rawResponse(status: 200, headers: [], body: "two"),
            rawResponse(status: 200, headers: [], body: "three")
        ])
        server.start()
        defer { server.stop() }

        let jar = CookieJar()
        let client = HTTPClient()
        _ = try await client.send(APIRequest(name: "set", method: .get, url: server.baseURL + "/dir/set"), timeout: 10, cookieJar: jar)
        _ = try await client.send(APIRequest(name: "sameDir", method: .get, url: server.baseURL + "/dir/other"), timeout: 10, cookieJar: jar)
        _ = try await client.send(APIRequest(name: "otherDir", method: .get, url: server.baseURL + "/elsewhere"), timeout: 10, cookieJar: jar)

        XCTAssertEqual(server.requests[1].headers["cookie"], "p=1", "默认 path = /dir")
        XCTAssertNil(server.requests[2].headers["cookie"], "/elsewhere 不匹配 /dir")
    }

    func testHTTPClientManualCookieHeaderTakesPrecedenceButStillStores() async throws {
        let server = try ScriptedRawHTTPServer(responses: [
            rawResponse(status: 200, headers: [("Set-Cookie", "fresh=1; Path=/")], body: "one"),
            rawResponse(status: 200, headers: [], body: "two")
        ])
        server.start()
        defer { server.stop() }

        let jar = CookieJar()
        jar.store(setCookieHeaders: ["jar=1; Path=/"], for: url(server.baseURL + "/"))
        let client = HTTPClient()
        let manual = APIRequest(
            name: "manual",
            method: .get,
            url: server.baseURL + "/one",
            headers: [KeyValueItem(key: "Cookie", value: "manual=1")]
        )
        _ = try await client.send(manual, timeout: 10, cookieJar: jar)

        XCTAssertEqual(server.requests[0].headers["cookie"], "manual=1", "手写 Cookie 头优先，不被 jar 覆盖")
        XCTAssertNotNil(jar.cookies(for: nil).first { $0.name == "fresh" }, "手写 Cookie 也照常存响应里的 Set-Cookie")
        XCTAssertNotNil(jar.cookies(for: nil).first { $0.name == "jar" }, "原有 jar cookie 还在")
    }

    func testHTTPClientWithoutJarStillCollectsSetCookieHeadersAndLeavesJarAlone() async throws {
        // 不传 jar：行为与之前一致（`URLSession` 自己的 ephemeral cookie 处理照旧，这里不去断言它），
        // 只保证 `HTTPResponse.setCookieHeaders` 照样把多条 Set-Cookie 收出来。
        let server = try ScriptedRawHTTPServer(responses: [
            rawResponse(status: 200, headers: [("Set-Cookie", "sid=abc; Path=/"), ("Set-Cookie", "t=2; Path=/")], body: "one")
        ])
        server.start()
        defer { server.stop() }

        let client = HTTPClient()
        let response = try await client.send(APIRequest(name: "one", method: .get, url: server.baseURL + "/one"), timeout: 10)
        XCTAssertEqual(response.setCookieHeaders.count, 2, "没有 jar 也照样收进 setCookieHeaders")
        XCTAssertEqual(response.headers["Set-Cookie"], "sid=abc; Path=/, t=2; Path=/", "headers 字典里是合并后的那条（旧行为）")
    }

    func testHTTPClientWithJarDisablesURLSessionAutomaticCookies() async throws {
        // 传了 jar 时关闭 URLSession 自带的 cookie 存取（不然会话内自动 cookie 会混进来）：
        // 用同一个 HTTPClient（同一个 ephemeral configuration）发两次，jar 为空 → 第二次也不该带 cookie。
        let server = try ScriptedRawHTTPServer(responses: [
            rawResponse(status: 200, headers: [("Set-Cookie", "sid=abc; Path=/")], body: "one"),
            rawResponse(status: 200, headers: [], body: "two")
        ])
        server.start()
        defer { server.stop() }

        let client = HTTPClient()
        let emptyJar = CookieJar()
        _ = try await client.send(APIRequest(name: "one", method: .get, url: server.baseURL + "/one"), timeout: 10, cookieJar: emptyJar)
        let freshJar = CookieJar()
        _ = try await client.send(APIRequest(name: "two", method: .get, url: server.baseURL + "/two"), timeout: 10, cookieJar: freshJar)
        XCTAssertNil(server.requests[0].headers["cookie"])
        XCTAssertNil(server.requests[1].headers["cookie"], "automatic cookie 已关：空 jar 就真的不带 cookie")
        XCTAssertEqual(emptyJar.cookieHeader(for: url(server.baseURL + "/")), "sid=abc", "cookie 只进了传进去的那个 jar")
    }

    func testHTTPClientCookieHeaderSanitizedManualCookieStillStoredInJar() async throws {
        // jar 里的 cookie 手动写进请求头（不是从 jar 自动取的）时，后续请求照常用 jar。
        let server = try ScriptedRawHTTPServer(responses: [
            rawResponse(status: 200, headers: [("Set-Cookie", "sid=1; Path=/")], body: "ok")
        ])
        server.start()
        defer { server.stop() }
        let jar = CookieJar()
        let client = HTTPClient()
        _ = try await client.send(
            APIRequest(name: "s", method: .get, url: server.baseURL + "/x", headers: [KeyValueItem(key: "cookie", value: "h=2")]),
            timeout: 10,
            cookieJar: jar
        )
        XCTAssertEqual(server.requests[0].headers["cookie"], "h=2", "小写 cookie 头也算手写")
        XCTAssertEqual(jar.cookieHeader(for: url(server.baseURL + "/x")), "sid=1")
    }

    func testHTTPClientRedirectStoresIntermediateCookieAndSendsItToFinalURL() async throws {
        let server = try ScriptedRawHTTPServer(responses: [
            rawResponse(status: 302, headers: [("Location", "/final"), ("Set-Cookie", "r=1; Path=/")], body: ""),
            rawResponse(status: 200, headers: [("Set-Cookie", "f=2; Path=/")], body: "final")
        ])
        server.start()
        defer { server.stop() }

        let jar = CookieJar()
        let client = HTTPClient()
        let response = try await client.send(APIRequest(name: "r", method: .get, url: server.baseURL + "/start"), timeout: 10, cookieJar: jar)

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(server.requests.count, 2)
        XCTAssertEqual(response.setCookieHeaders, ["f=2; Path=/"], "最终响应的 Set-Cookie")
        XCTAssertEqual(server.requests[1].headers["cookie"], "r=1", "中间 302 的 Set-Cookie 已存，跟随重定向时带上")
        let stored = Set(jar.cookies(for: nil).map(\.name))
        XCTAssertEqual(stored, ["r", "f"], "中间 + 最终的 cookie 都在 jar 里")
    }

    func testHTTPClientRedirectPolicyNoneStillStoresRedirectResponseCookies() async throws {
        let server = try ScriptedRawHTTPServer(responses: [
            rawResponse(status: 302, headers: [("Location", "/final"), ("Set-Cookie", "r=1; Path=/")], body: ""),
            rawResponse(status: 200, headers: [], body: "final")
        ])
        server.start()
        defer { server.stop() }

        let jar = CookieJar()
        let client = HTTPClient(redirectPolicy: .none)
        let response = try await client.send(APIRequest(name: "r", method: .get, url: server.baseURL + "/start"), timeout: 10, cookieJar: jar)
        XCTAssertEqual(response.statusCode, 302)
        XCTAssertEqual(server.requests.count, 1, "redirectPolicy .none 不跟随")
        XCTAssertEqual(response.setCookieHeaders, ["r=1; Path=/"])
        XCTAssertEqual(jar.cookieHeader(for: url(server.baseURL + "/final")), "r=1", "3xx 响应的 Set-Cookie 也存进 jar")
    }

    // MARK: - SSEClient 集成（可选支持）

    func testSSEClientStoresAndSendsCookiesWithJar() async throws {
        let server = try SSETestServer(script: SSETestServer.Script.text(
            ["data: hello\n\n"],
            headers: ["Content-Type": "text/event-stream", "Set-Cookie": "sse=1; Path=/"]
        ))
        server.start()
        defer { server.stop() }

        let jar = CookieJar()
        let client = SSEClient()
        let request = APIRequest(name: "sse", method: .get, url: server.baseURL + "/events")
        let prepared = try RequestPreparer.prepare(request, variables: [:])
        for try await _ in client.stream(prepared, timeout: 10, cookieJar: jar) {}

        XCTAssertEqual(jar.cookieHeader(for: url(server.baseURL + "/events")), "sse=1", "SSE 响应的 Set-Cookie 存进 jar")
        XCTAssertNil(server.requests[0].headers["cookie"], "第一次没有 cookie")

        let second = try RequestPreparer.prepare(APIRequest(name: "sse2", method: .get, url: server.baseURL + "/events"), variables: [:])
        for try await _ in client.stream(second, timeout: 10, cookieJar: jar) {}
        XCTAssertEqual(server.requests[1].headers["cookie"], "sse=1", "第二次 SSE 请求自动带 Cookie 头")
    }

    func testSSEClientManualCookieHeaderNotOverridden() async throws {
        let server = try SSETestServer(script: SSETestServer.Script.text(["data: x\n\n"]))
        server.start()
        defer { server.stop() }

        let jar = CookieJar()
        jar.store(setCookieHeaders: ["jar=1; Path=/"], for: url(server.baseURL + "/"))
        let client = SSEClient()
        let request = APIRequest(
            name: "sse",
            method: .get,
            url: server.baseURL + "/events",
            headers: [KeyValueItem(key: "Cookie", value: "manual=1")]
        )
        let prepared = try RequestPreparer.prepare(request, variables: [:])
        for try await _ in client.stream(prepared, timeout: 10, cookieJar: jar) {}
        XCTAssertEqual(server.requests[0].headers["cookie"], "manual=1", "SSE 手写 Cookie 头优先")
    }
}

// MARK: - 测试辅助

/// 按脚本依次回原始 HTTP 响应的本地服务器（只绑 127.0.0.1 随机端口）。
/// 用原始字节串是为了能发**多条同名 `Set-Cookie` 头**（`LocalHTTPTestServer` 的 headers 是字典做不到）。
private final class ScriptedRawHTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        /// 小写 header 名 → 值。
        let headers: [String: String]
        let body: Data
    }

    let port: UInt16
    private let listenFD: Int32
    private let queue = DispatchQueue(label: "trequest.tests.cookie-raw-server")
    private let lock = NSLock()
    private var stopped = false
    private var responses: [Data]
    private var cursor = 0
    private var recorded: [Request] = []

    init(responses: [String]) throws {
        self.responses = responses.map { Data($0.utf8) }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "ScriptedRawHTTPServer", code: Int(errno)) }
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
            throw NSError(domain: "ScriptedRawHTTPServer", code: Int(code))
        }
        guard listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            throw NSError(domain: "ScriptedRawHTTPServer", code: Int(code))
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
            throw NSError(domain: "ScriptedRawHTTPServer", code: Int(code))
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: actual.sin_port)
    }

    deinit {
        stop()
        close(listenFD)
    }

    var baseURL: String { "http://127.0.0.1:\(port)" }

    var requests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func start() {
        queue.async { [weak self] in self?.acceptLoop() }
    }

    func stop() {
        lock.lock()
        let alreadyStopped = stopped
        stopped = true
        lock.unlock()
        if !alreadyStopped { shutdown(listenFD, SHUT_RDWR) }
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
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        let terminator = Data("\r\n\r\n".utf8)
        var buffer = Data()
        var headerEnd: Range<Data.Index>?
        while headerEnd == nil {
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            let n = recv(client, &chunk, chunk.count, 0)
            guard n > 0 else { return }
            buffer.append(contentsOf: chunk[0..<n])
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
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            let n = recv(client, &chunk, chunk.count, 0)
            guard n > 0 else { return }
            body.append(contentsOf: chunk[0..<n])
        }

        lock.lock()
        recorded.append(Request(method: method, path: path, headers: headers, body: body))
        let index = min(cursor, responses.count - 1)
        cursor += 1
        let response = responses.isEmpty ? Data() : responses[index]
        lock.unlock()

        response.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = send(client, base + sent, raw.count - sent, 0)
                if n <= 0 { return }
                sent += n
            }
        }
    }
}

private func rawResponse(status: Int, headers: [(String, String)], body: String) -> String {
    let reason: String
    switch status {
    case 200: reason = "OK"
    case 302: reason = "Found"
    default: reason = "Status"
    }
    let bodyData = Data(body.utf8)
    var head = "HTTP/1.1 \(status) \(reason)\r\n"
    for (name, value) in headers {
        head += "\(name): \(value)\r\n"
    }
    head += "Content-Length: \(bodyData.count)\r\n"
    head += "Connection: close\r\n\r\n"
    return head + body
}
