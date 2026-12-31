import XCTest
import CryptoKit
@testable import TRequestCore

/// 脚本沙箱内置模块（`Scripting/ScriptStdlib.swift`）：`require()` 白名单 + crypto-js / crypto / assert / url / jsonpath / querystring。
final class ScriptStdlibTests: XCTestCase {

    // MARK: - 辅助

    private func makeRequest() -> ScriptRequest {
        ScriptRequest(method: "GET", url: "https://api.test/v1/items")
    }

    @discardableResult
    private func runPre(
        _ script: String,
        environment: [String: String] = [:],
        context: [String: String] = [:],
        limits: ScriptLimits = .default
    ) -> PreRequestScriptResult {
        ScriptEngine.runPreRequest(
            script: script,
            request: makeRequest(),
            environment: environment,
            context: context,
            limits: limits
        )
    }

    /// 大输入上限用例（4 MiB）的脚本超时预算：用例验证的是「上限」语义，不是「默认 2 秒超时」；
    /// 慢机（CI 的 x86 runner）上构造 / 转换 4 MiB 本身就慢，给足时间避免被误判成超时。
    /// 默认 `ScriptLimits.default`（2 秒）不变，生产口径不受影响。
    private var bulkInputLimits: ScriptLimits {
        var limits = ScriptLimits.default
        limits.timeoutMs = 60_000
        return limits
    }

    @discardableResult
    private func runPost(
        _ script: String,
        body: String = "{\"id\":7,\"name\":\"alice\",\"items\":[{\"sku\":\"a\"},{\"sku\":\"b\"}]}",
        environment: [String: String] = [:],
        context: [String: String] = [:]
    ) -> PostResponseScriptResult {
        let snapshot = ScriptResponseSnapshot(
            statusCode: 200,
            headers: ["Content-Type": "application/json"],
            durationMs: 8,
            bodyText: body,
            bodyByteCount: body.utf8.count
        )
        return ScriptEngine.runPostResponse(script: script, response: snapshot, environment: environment, context: context)
    }

    private func logsPre(_ script: String, file: StaticString = #filePath, line: UInt = #line) -> [String] {
        let result = runPre(script)
        XCTAssertNil(result.error, result.error?.message ?? "", file: file, line: line)
        return result.logs
    }

    private func logsPost(_ script: String, file: StaticString = #filePath, line: UInt = #line) -> [String] {
        let result = runPost(script)
        XCTAssertNil(result.error, result.error?.message ?? "", file: file, line: line)
        return result.logs
    }

    // MARK: - crypto-js：摘要标准向量

    func testCryptoJSSha256KnownVector() {
        let logs = logsPre(#"""
        var CryptoJS = require('crypto-js');
        console.log(CryptoJS.SHA256('abc').toString());
        console.log(CryptoJS.SHA256('').toString());
        console.log(CryptoJS.SHA256('abc').toString(CryptoJS.enc.Hex));
        console.log(CryptoJS.SHA256('{\"id\":7,\"name\":\"alice\"}').toString());
        """#)
        XCTAssertEqual(logs, [
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            "b670fcd318d0ae49928e5fe6a6436c1a5a181a258a559872486d2375f5f6fc9e"
        ])
    }

    func testCryptoJSMd5Sha1Sha512KnownVectors() {
        let logs = logsPre(#"""
        var CryptoJS = require('crypto-js');
        console.log(CryptoJS.MD5('abc').toString());
        console.log(CryptoJS.SHA1('abc').toString());
        console.log(CryptoJS.SHA512('abc').toString());
        """#)
        XCTAssertEqual(logs, [
            "900150983cd24fb0d6963f7d28e17f72",
            "a9993e364706816aba3e25717850c26c9cd0d89d",
            "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"
        ])
    }

    func testCryptoJSHmacKnownVectors() {
        let logs = logsPre(#"""
        var CryptoJS = require('crypto-js');
        var message = 'what do ya want for nothing?';
        console.log(CryptoJS.HmacSHA256(message, 'Jefe').toString());
        console.log(CryptoJS.HmacSHA1(message, 'Jefe').toString());
        console.log(CryptoJS.HmacSHA512(message, 'Jefe').toString());
        var key = CryptoJS.enc.Hex.parse('0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b');
        console.log(CryptoJS.HmacSHA256('Hi There', key).toString());
        """#)
        XCTAssertEqual(logs, [
            "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843",
            "effcdf6ae5eb2fa2d27416d5f184df9c259a7c79",
            "164b7a7bfcf819e2e395fbe73b56e0a387bd64222e831fd610270cd7ea2505549758bf75c05a994a6d034f65f8f0e6fdcaeab1a34d4a6b4b636e070a38bce737",
            "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"
        ])
    }

    func testCryptoJSBase64OutputAndEncoders() {
        let logs = logsPre(#"""
        var CryptoJS = require('crypto-js');
        console.log(CryptoJS.SHA256('abc').toString(CryptoJS.enc.Base64));
        var parsed = CryptoJS.enc.Base64.parse('YWJj');
        console.log(parsed.toString(CryptoJS.enc.Utf8) + ',' + parsed.toString() + ',' + parsed.sigBytes);
        console.log(CryptoJS.enc.Base64.stringify(CryptoJS.enc.Utf8.parse('你好')));
        console.log(CryptoJS.enc.Utf8.stringify(CryptoJS.enc.Base64.parse('5L2g5aW9')));
        console.log(CryptoJS.enc.Hex.parse('0a0bff').toString(CryptoJS.enc.Hex) + ',' + CryptoJS.enc.Hex.stringify(CryptoJS.enc.Utf8.parse('AB')));
        """#)
        XCTAssertEqual(logs, [
            "ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0=",
            "abc,616263,3",
            "5L2g5aW9",
            "你好",
            "0a0bff,4142"
        ])
    }

    func testCryptoJSWordArrayCreateConcatAndPartialWords() {
        let logs = logsPre(#"""
        var CryptoJS = require('crypto-js');
        var bytes = new Uint8Array([97, 98, 99]);
        var fromBytes = CryptoJS.lib.WordArray.create(bytes);
        console.log(fromBytes.sigBytes + ',' + fromBytes.toString());
        var fromWords = CryptoJS.lib.WordArray.create([0x61626300], 3);
        console.log(fromWords.sigBytes + ',' + fromWords.toString(CryptoJS.enc.Utf8));
        var joined = CryptoJS.enc.Utf8.parse('ab').concat(CryptoJS.enc.Utf8.parse('c'));
        console.log(joined.sigBytes + ',' + joined.toString());
        var cloned = joined.clone();
        cloned.words[0] = 0;
        console.log(joined.toString() + ',' + cloned.toString());
        console.log(CryptoJS.SHA256(fromWords).toString());
        """#)
        XCTAssertEqual(logs, [
            "3,616263",
            "3,abc",
            "3,616263",
            "616263,000000",
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        ])
    }

    func testCryptoJSAlgoHasherAndHMAC() {
        let logs = logsPre(#"""
        var CryptoJS = require('crypto-js');
        var hasher = CryptoJS.algo.SHA256.create();
        hasher.update('ab');
        hasher.update('c');
        console.log(hasher.finalize().toString());
        var hmac = CryptoJS.algo.HMAC.create(CryptoJS.algo.SHA256, 'Jefe');
        hmac.update('what do ya want ');
        hmac.update('for nothing?');
        console.log(hmac.finalize().toString());
        """#)
        XCTAssertEqual(logs, [
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
        ])
    }

    func testCryptoJSWordArrayRandomAndInputTypes() {
        let logs = logsPre(#"""
        var CryptoJS = require('crypto-js');
        var random = CryptoJS.lib.WordArray.random(16);
        console.log(random.sigBytes + ',' + /^[0-9a-f]{32}$/.test(random.toString()));
        var fromHex = CryptoJS.SHA256(CryptoJS.enc.Hex.parse('616263'));
        console.log(fromHex.toString());
        var fromNode = require('crypto').createHash('sha256').update('abc').digest('hex');
        console.log(fromHex.toString() === fromNode);
        """#)
        XCTAssertEqual(logs, [
            "16,true",
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            "true"
        ])
    }

    // MARK: - Node crypto 子集

    func testNodeCryptoCreateHashChainedUpdatesAndEncodings() {
        let logs = logsPre(#"""
        const crypto = require('crypto');
        const hash = crypto.createHash('sha256');
        const chained = hash.update('ab').update('c');
        console.log(chained === hash);
        console.log(hash.digest('hex'));
        console.log(crypto.createHash('SHA-256').update('abc').digest('base64'));
        const bytes = crypto.createHash('sha256').update('abc').digest();
        console.log(bytes instanceof Uint8Array, bytes.length, bytes[0]);
        console.log(crypto.createHash('sha1').update('abc').digest('hex'));
        console.log(crypto.createHash('md5').update('abc').digest('hex'));
        console.log(crypto.createHash('sha512').update('abc').digest('hex'));
        """#)
        XCTAssertEqual(logs, [
            "true",
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            "ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0=",
            "true 32 186",
            "a9993e364706816aba3e25717850c26c9cd0d89d",
            "900150983cd24fb0d6963f7d28e17f72",
            "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"
        ])
    }

    func testNodeCryptoHashInputsStringsHexBase64Bytes() {
        let logs = logsPre(#"""
        const crypto = require('crypto');
        console.log(crypto.createHash('sha256').update('616263', 'hex').digest('hex'));
        console.log(crypto.createHash('sha256').update('YWJj', 'base64').digest('hex'));
        console.log(crypto.createHash('sha256').update(new Uint8Array([97, 98, 99])).digest('hex'));
        console.log(crypto.createHash('sha256').update([97, 98, 99]).digest('hex'));
        console.log(crypto.createHash('sha256').update('abc', 'utf8').digest('hex'));
        """#)
        let expected = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        XCTAssertEqual(logs, Array(repeating: expected, count: 5))
    }

    func testNodeCryptoCreateHmacVectors() {
        let logs = logsPre(#"""
        const crypto = require('crypto');
        console.log(crypto.createHmac('sha256', 'Jefe').update('what do ya want for nothing?').digest('hex'));
        console.log(crypto.createHmac('sha1', 'Jefe').update('what do ya want ').update('for nothing?').digest('hex'));
        console.log(crypto.createHmac('sha512', 'Jefe').update('what do ya want for nothing?').digest('hex'));
        const key = crypto.createHash('sha256').update('k').digest();
        const hmacBytes = crypto.createHmac('sha256', key).update('abc').digest();
        console.log(hmacBytes instanceof Uint8Array, hmacBytes.length);
        """#)
        XCTAssertEqual(logs, [
            "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843",
            "effcdf6ae5eb2fa2d27416d5f184df9c259a7c79",
            "164b7a7bfcf819e2e395fbe73b56e0a387bd64222e831fd610270cd7ea2505549758bf75c05a994a6d034f65f8f0e6fdcaeab1a34d4a6b4b636e070a38bce737",
            "true 32"
        ])
    }

    func testNodeCryptoRandomUUIDAndRandomBytes() {
        let logs = logsPre(#"""
        const crypto = require('crypto');
        const uuid = crypto.randomUUID();
        console.log(/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(uuid));
        console.log(uuid !== crypto.randomUUID());
        const bytes = crypto.randomBytes(8);
        console.log(bytes instanceof Uint8Array, bytes.length);
        console.log(crypto.randomBytes(0).length);
        """#)
        XCTAssertEqual(logs, ["true", "true", "true 8", "0"])
    }

    func testNodeCryptoErrors() {
        let unknownAlgorithm = runPre("const crypto = require('crypto'); crypto.createHash('sha3-256').update('x');")
        XCTAssertEqual(unknownAlgorithm.error?.kind, .runtime)
        XCTAssertTrue(unknownAlgorithm.error?.message.contains("不支持的摘要算法") ?? false, unknownAlgorithm.error?.message ?? "")

        let doubleDigest = runPre("""
        const crypto = require('crypto');
        const hash = crypto.createHash('sha256').update('a');
        hash.digest('hex');
        hash.digest('hex');
        """)
        XCTAssertEqual(doubleDigest.error?.kind, .runtime)
        XCTAssertTrue(doubleDigest.error?.message.contains("digest() 只能调用一次") ?? false, doubleDigest.error?.message ?? "")

        let badOutput = runPre("require('crypto').createHash('sha256').update('a').digest('ucs2');")
        XCTAssertEqual(badOutput.error?.kind, .runtime)
        XCTAssertTrue(badOutput.error?.message.contains("不支持的输出编码") ?? false, badOutput.error?.message ?? "")
    }

    // MARK: - assert 模块

    func testAssertModulePassesAndFailuresBecomeScriptErrors() {
        let passing = runPre("""
        var assert = require('assert');
        assert(true);
        assert.ok(1, 'msg');
        assert.equal(1, '1');
        assert.strictEqual(2, 2);
        assert.notEqual(1, 2);
        assert.notStrictEqual(1, '1');
        assert.deepEqual({a: [1, 2]}, {a: [1, 2]});
        assert.deepStrictEqual([1, {b: 2}], [1, {b: 2}]);
        assert.notDeepEqual({a: 1}, {a: 2});
        assert.ifError(null);
        console.log('all-pass');
        """)
        XCTAssertNil(passing.error, passing.error?.message ?? "")
        XCTAssertEqual(passing.logs, ["all-pass"])

        let failing = runPre("""
        var assert = require('assert');
        console.log('before');
        assert.equal(1, 2, '数值不相等');
        console.log('after');
        """)
        XCTAssertEqual(failing.error?.kind, .runtime)
        XCTAssertTrue(failing.error?.message.contains("AssertionError [ERR_ASSERTION]") ?? false, failing.error?.message ?? "")
        XCTAssertTrue(failing.error?.message.contains("数值不相等") ?? false, failing.error?.message ?? "")
        XCTAssertEqual(failing.logs, ["before"])
        XCTAssertNotNil(failing.error?.line)
    }

    func testAssertModuleStrictEqualityAndFalsyValue() {
        let strict = runPre("require('assert').strictEqual(1, '1');")
        XCTAssertEqual(strict.error?.kind, .runtime)
        XCTAssertTrue(strict.error?.message.contains("===") ?? false, strict.error?.message ?? "")

        let falsy = runPre("require('assert')(0, '必须是真值');")
        XCTAssertEqual(falsy.error?.kind, .runtime)
        XCTAssertTrue(falsy.error?.message.contains("必须是真值") ?? false, falsy.error?.message ?? "")

        let deepFail = runPre("require('assert').deepEqual({a: 1}, {a: '1'});")
        XCTAssertEqual(deepFail.error?.kind, .runtime)
        XCTAssertTrue(deepFail.error?.message.contains("深度等于") ?? false, deepFail.error?.message ?? "")
    }

    func testAssertModuleThrowsAndFail() {
        let logs = logsPre("""
        var assert = require('assert');
        assert.throws(function () { throw new Error('boom 123'); });
        assert.throws(function () { throw new TypeError('bad'); }, TypeError);
        assert.throws(function () { throw new Error('boom 123'); }, /boom \\d+/);
        assert.throws(function () { throw new Error('boom 123'); }, '应当抛错');
        console.log('throws-ok');
        """)
        XCTAssertEqual(logs, ["throws-ok"])

        let noThrow = runPre("require('assert').throws(function () { return 1; });")
        XCTAssertEqual(noThrow.error?.kind, .runtime)
        XCTAssertTrue(noThrow.error?.message.contains("期望函数抛出异常") ?? false, noThrow.error?.message ?? "")

        let wrongType = runPre("require('assert').throws(function () { throw new TypeError('bad'); }, RangeError);")
        XCTAssertEqual(wrongType.error?.kind, .runtime)
        XCTAssertTrue(wrongType.error?.message.contains("RangeError") ?? false, wrongType.error?.message ?? "")

        let wrongMessage = runPre("require('assert').throws(function () { throw new Error('boom'); }, /nope/);")
        XCTAssertEqual(wrongMessage.error?.kind, .runtime)
        XCTAssertTrue(wrongMessage.error?.message.contains("匹配") ?? false, wrongMessage.error?.message ?? "")

        let explicitFail = runPre("require('assert').fail('手动失败');")
        XCTAssertEqual(explicitFail.error?.kind, .runtime)
        XCTAssertTrue(explicitFail.error?.message.contains("手动失败") ?? false, explicitFail.error?.message ?? "")
    }

    func testAssertFailureInsidePmTestIsRecordedAsFailedAssertion() {
        let result = runPost("""
        var assert = require('assert');
        pm.test('assert 通过', function () {
          assert.strictEqual(pm.response.json().id, 7);
        });
        pm.test('assert 失败', function () {
          assert.equal(pm.response.json().id, 8, 'id 应当是 8');
        });
        console.log('continued');
        """)
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, ["continued"])
        XCTAssertEqual(result.assertions.count, 2)
        XCTAssertEqual(result.assertions.first?.passed, true)
        XCTAssertEqual(result.assertions.last?.passed, false)
        XCTAssertTrue(result.assertions.last?.message.contains("id 应当是 8") ?? false, result.assertions.last?.message ?? "")
    }

    // MARK: - url 模块

    func testUrlParseFields() {
        let logs = logsPre(#"""
        var url = require('url');
        var parsed = url.parse('https://user:pass@api.test:8443/v1/items%20a?x=1&y=two%20three#frag');
        console.log([parsed.protocol, parsed.slashes, parsed.auth, parsed.host, parsed.hostname, parsed.port].join('|'));
        console.log([parsed.pathname, parsed.search, parsed.query, parsed.hash, parsed.path].join('|'));
        var plain = url.parse('https://api.test/v1/items');
        console.log([plain.protocol, plain.auth, plain.host, plain.port, plain.pathname, plain.search, plain.query, plain.hash].join('|'));
        """#)
        XCTAssertEqual(logs, [
            "https:|true|user:pass|api.test:8443|api.test|8443",
            "/v1/items%20a|?x=1&y=two%20three|x=1&y=two%20three|#frag|/v1/items%20a?x=1&y=two%20three",
            "https:||api.test||/v1/items|||"
        ])
    }

    func testUrlParseQueryStringOption() {
        let logs = logsPre(#"""
        var url = require('url');
        var parsed = url.parse('https://api.test/search?q=a+b&tag=one&tag=two', true);
        console.log(parsed.query.q + '|' + parsed.query.tag.length + '|' + parsed.query.tag[1]);
        var raw = url.parse('https://api.test/search?q=a+b', false);
        console.log(typeof raw.query + '|' + raw.query);
        """#)
        XCTAssertEqual(logs, ["a b|2|two", "string|q=a+b"])
    }

    func testUrlClassAndSearchParams() {
        let logs = logsPre(#"""
        var url = require('url');
        var u = new url.URL('https://api.test:8443/v1/items?tag=a&tag=b&q=x+y#top');
        console.log([u.protocol, u.hostname, u.port, u.host, u.pathname, u.search, u.hash].join('|'));
        console.log([u.origin, u.href, u.toString()].join('|'));
        console.log([u.searchParams.get('tag'), u.searchParams.has('q'), u.searchParams.getAll('tag').join(','), u.searchParams.get('missing')].join('|'));
        var relative = new url.URL('/v2/other', 'https://api.test/v1/items');
        console.log(relative.href);
        """#)
        XCTAssertEqual(logs, [
            "https:|api.test|8443|api.test:8443|/v1/items|?tag=a&tag=b&q=x+y|#top",
            "https://api.test:8443|https://api.test:8443/v1/items?tag=a&tag=b&q=x+y#top|https://api.test:8443/v1/items?tag=a&tag=b&q=x+y#top",
            "a|true|a,b|",
            "https://api.test/v2/other"
        ])
    }

    func testUrlFormatAndResolve() {
        let logs = logsPre(#"""
        var url = require('url');
        console.log(url.resolve('https://api.test/v1/items', '../v2/users?page=2'));
        console.log(url.format({ protocol: 'https', hostname: 'api.test', port: 8443, pathname: '/v1/items', query: { a: '1', b: 'x y' }, hash: 'top' }));
        console.log(url.format({ protocol: 'http:', host: 'api.test', pathname: '/a', search: '?q=1' }));
        console.log(url.escape === undefined ? 'no-escape' : url.escape('a b'));
        """#)
        XCTAssertEqual(logs, [
            "https://api.test/v2/users?page=2",
            "https://api.test:8443/v1/items?a=1&b=x%20y#top",
            "http://api.test/a?q=1",
            "no-escape"
        ])
    }

    // MARK: - jsonpath 模块

    func testJsonPathQueryBasicWildcardRecursive() {
        let logs = logsPre(#"""
        var jsonpath = require('jsonpath');
        var data = { store: { book: [{ title: 'A', price: 5 }, { title: 'B', price: 8 }], name: 'shop' }, id: 1 };
        console.log(JSON.stringify(jsonpath.query(data, '$.store.book[0].title')));
        console.log(JSON.stringify(jsonpath.query(data, '$.store.book[*].price')));
        console.log(JSON.stringify(jsonpath.query(data, '$..title')));
        console.log(JSON.stringify(jsonpath.query(data, '$.store.missing')));
        console.log(JSON.stringify(jsonpath.query(data, '$')));
        """#)
        XCTAssertEqual(logs, [
            "[\"A\"]",
            "[5,8]",
            "[\"A\",\"B\"]",
            "[]",
            "[{\"id\":1,\"store\":{\"book\":[{\"price\":5,\"title\":\"A\"},{\"price\":8,\"title\":\"B\"}],\"name\":\"shop\"}}]"
        ])
    }

    func testJsonPathQueryErrorsAndPmResponseObject() {
        let logs = logsPost(#"""
        var jsonpath = require('jsonpath');
        var data = pm.response.json();
        console.log(jsonpath.query(data, '$.items[*].sku').join(','));
        var message = '';
        try {
          jsonpath.query(data, '$.items[?(@.sku)]');
        } catch (error) {
          message = error.message;
        }
        console.log(message.indexOf('jsonpath 路径无效') >= 0);
        """#)
        XCTAssertEqual(logs, ["a,b", "true"])

        let nullInput = runPre("require('jsonpath').query(null, '$.a');")
        XCTAssertEqual(nullInput.error?.kind, .runtime)
        XCTAssertTrue(nullInput.error?.message.contains("不能为 null") ?? false, nullInput.error?.message ?? "")
    }

    // MARK: - querystring 模块

    func testQuerystringParseStringifyRoundtrip() {
        let logs = logsPre(#"""
        var qs = require('querystring');
        var parsed = qs.parse('a=1&b=hello+world&c=%E4%BD%A0%E5%A5%BD&tag=one&tag=two&empty=');
        console.log([parsed.a, parsed.b, parsed.c, parsed.tag.length, parsed.tag[1], parsed.empty].join('|'));
        console.log(qs.stringify({ a: '1', b: 'x y', tag: ['one', 'two'], skip: undefined }));
        console.log(qs.stringify({ a: '1', b: '2' }, ';', ':'));
        console.log(qs.parse('k:1;m:2', ';', ':').m);
        console.log(qs.parse('').a === undefined, qs.escape('a b&c'), qs.unescape('a%20b'));
        """#)
        XCTAssertEqual(logs, [
            "1|hello world|你好|2|two|",
            "a=1&b=x%20y&tag=one&tag=two&skip=",
            "a:1;b:2",
            "2",
            "true a%20b%26c a b"
        ])
    }

    func testQuerystringPrototypeKeysStayOnNullObject() {
        let logs = logsPre(#"""
        var qs = require('querystring');
        var parsed = qs.parse('__proto__=polluted&constructor=x');
        console.log(typeof ({}).polluted, ({}).constructor === Object, parsed['__proto__'], parsed['constructor']);
        console.log(Object.getPrototypeOf(parsed) === null);
        """#)
        XCTAssertEqual(logs, ["undefined true polluted x", "true"])
    }

    // MARK: - require 白名单与拒绝

    func testRequireRejectsDangerousAndUnknownModulesWithHelpfulMessage() {
        for name in ["fs", "child_process", "lodash", "net", "http", "os", "path", "worker_threads", "vm", "node:fs", "fs/promises", "./local", "crypto-js/evil"] {
            let result = runPre("""
            console.log('before');
            require('\(name)');
            console.log('after');
            """)
            XCTAssertEqual(result.error?.kind, .runtime, name)
            let message = result.error?.message ?? ""
            XCTAssertTrue(message.contains("沙箱不支持 require('\(name.replacingOccurrences(of: "node:", with: ""))')"), "\(name): \(message)")
            XCTAssertTrue(message.contains(ScriptStdlib.moduleNames.joined(separator: ", ")), "\(name): \(message)")
            XCTAssertEqual(result.logs, ["before"], name)
        }
    }

    func testRequireRejectsUnknownModuleAtUserScriptLine() {
        let result = runPre("""
        var ok = true;

        require('fs');
        """)
        XCTAssertEqual(result.error?.kind, .runtime)
        XCTAssertTrue(result.error?.message.contains("第 3 行") ?? false, result.error?.message ?? "")
        XCTAssertEqual(result.error?.line, 3)
    }

    func testRequireAcceptsNodePrefixAndCachingWithinRun() {
        let logs = logsPre("""
        var a = require('crypto');
        var b = require('node:crypto');
        var c = require(' crypto-js ');
        console.log(a === b);
        console.log(a.createHash('sha256').update('abc').digest('hex'));
        console.log(c.SHA256('abc').toString());
        console.log(typeof require('assert') === 'function' && typeof require('url').parse === 'function' && typeof require('jsonpath').query === 'function' && typeof require('querystring').parse === 'function');
        """)
        XCTAssertEqual(logs, [
            "true",
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            "true"
        ])
    }

    func testRequireStateDoesNotLeakBetweenRuns() {
        let first = runPre("var crypto = require('crypto'); crypto.leaked = 1; console.log(typeof crypto.createHash);")
        XCTAssertNil(first.error, first.error?.message ?? "")
        XCTAssertEqual(first.logs, ["function"])
        let second = runPre("var crypto = require('crypto'); console.log(typeof crypto.leaked, typeof crypto.createHash);")
        XCTAssertNil(second.error, second.error?.message ?? "")
        XCTAssertEqual(second.logs, ["undefined function"])
    }

    func testRequireModuleGraphHasNoNativeOrHostLeak() {
        let logs = logsPre(#"""
        var names = ['crypto-js', 'crypto', 'assert', 'url', 'jsonpath', 'querystring'];
        var suspicious = [];
        var seen = [];
        function inspect(value, path, depth) {
          if (value === null || (typeof value !== 'object' && typeof value !== 'function')) return;
          if (depth > 6) return;
          for (var s = 0; s < seen.length; s++) if (seen[s] === value) return;
          seen.push(value);
          var own = [];
          var keys = Object.getOwnPropertyNames(value);
          for (var k = 0; k < keys.length; k++) own.push(keys[k]);
          for (var i = 0; i < own.length; i++) {
            var key = own[i];
            if (/nativeCall|trequestNative|__trequest|bridge/i.test(key)) suspicious.push(path + '.' + key + '(key)');
            if (key === 'call') suspicious.push(path + '.call');
            var child;
            try { child = value[key]; } catch (ignored) { continue; }
            if (typeof child === 'function') {
              var text = '';
              try { text = Function.prototype.toString.call(child); } catch (ignored2) {}
              if (text.indexOf('[native code]') >= 0) suspicious.push(path + '.' + key + '(native)');
            } else if (typeof child === 'object') {
              inspect(child, path + '.' + key, depth + 1);
            }
          }
        }
        for (var n = 0; n < names.length; n++) {
          var mod = require(names[n]);
          if (typeof mod !== 'function' && Object.getPrototypeOf(mod) !== null) suspicious.push(names[n] + '(proto)');
          inspect(mod, names[n], 0);
        }
        console.log('suspicious=' + suspicious.join(','));
        console.log('host=' + typeof globalThis.process + ',' + typeof globalThis.fetch + ',' + typeof globalThis.fs + ',' + typeof globalThis.__trequestNativeCall + ',' + typeof globalThis.call);
        var mod = require('crypto-js');
        console.log('proto=' + (mod.__proto__ === undefined) + ',' + (mod.constructor === undefined) + ',' + (typeof mod.SHA256.constructor));
        """#)
        XCTAssertEqual(logs.count, 3)
        XCTAssertTrue(logs[0].hasPrefix("suspicious="), logs[0])
        XCTAssertTrue(logs[0] == "suspicious=", logs[0])
        XCTAssertEqual(logs[1], "host=undefined,undefined,undefined,undefined,undefined")
        XCTAssertEqual(logs[2], "proto=true,true,function")
    }

    func testRequireDangerousCallFromInsideFunctionStillRejected() {
        let result = runPre("""
        function attempt(name) {
          try {
            require(name);
            return 'loaded';
          } catch (error) {
            return error.message.indexOf('沙箱不支持') === 0 ? 'rejected' : 'other:' + error.message;
          }
        }
        console.log(attempt('fs') + ',' + attempt('child_process') + ',' + attempt('crypto-js'));
        """)
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, ["rejected,rejected,loaded"])
    }

    // MARK: - 输入上限

    func testCryptoInputLimitRejectsOversizedStrings() {
        let result = runPre(#"""
        var crypto = require('crypto');
        var big = 'a'.repeat(\#(ScriptStdlib.maxCryptoInputBytes + 1));
        crypto.createHash('sha256').update(big);
        console.log('unreachable');
        """#, limits: bulkInputLimits)
        XCTAssertEqual(result.error?.kind, .runtime)
        XCTAssertTrue(result.error?.message.contains("输入过大") ?? false, result.error?.message ?? "")
        XCTAssertTrue(result.emptyLogsForOverlimit, "不应有后续日志")

        let cryptoJS = runPre(#"""
        var CryptoJS = require('crypto-js');
        CryptoJS.SHA256('a'.repeat(\#(ScriptStdlib.maxCryptoInputBytes + 1)));
        """#, limits: bulkInputLimits)
        XCTAssertEqual(cryptoJS.error?.kind, .runtime)
        XCTAssertTrue(cryptoJS.error?.message.contains("输入过大") ?? false, cryptoJS.error?.message ?? "")
    }

    func testCryptoInputAtLimitIsAccepted() {
        let result = runPre(#"""
        var crypto = require('crypto');
        var exact = 'a'.repeat(\#(ScriptStdlib.maxCryptoInputBytes));
        var digest = crypto.createHash('sha256').update(exact).digest('hex');
        console.log(digest.length + ',' + digest);
        """#, limits: bulkInputLimits)
        XCTAssertNil(result.error, result.error?.message ?? "")
        // 正好 4 MiB 的 'a' 摘要值（与 CryptoKit 直接算一致）：上限内不只是「接受」，结果也要对。
        let expected = SHA256.hash(data: Data(repeating: 0x61, count: ScriptStdlib.maxCryptoInputBytes))
            .map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(result.logs, ["64,\(expected)"])
    }

    /// 文本直传通道（`crypto.digestText` / `crypto.hmacText`）：多字节文本的摘要 / HMAC 与 CryptoKit 一致。
    func testCryptoTextPathMatchesCryptoKitForMultibyteText() {
        let text = "你好，世界🙂 café — sha256/hmac"
        let utf8 = Data(text.utf8)
        let sha = SHA256.hash(data: utf8).map { String(format: "%02x", $0) }.joined()
        let key = "密钥🔑"
        let mac = HMAC<SHA256>.authenticationCode(for: utf8, using: SymmetricKey(data: Data(key.utf8)))
            .map { String(format: "%02x", $0) }.joined()
        let logs = logsPre(#"""
        var CryptoJS = require('crypto-js');
        var nodeCrypto = require('crypto');
        console.log(CryptoJS.SHA256('\#(text)').toString());
        console.log(nodeCrypto.createHash('sha256').update('\#(text)').digest('hex'));
        console.log(CryptoJS.HmacSHA256('\#(text)', '\#(key)').toString());
        console.log(nodeCrypto.createHmac('sha256', '\#(key)').update('\#(text)').digest('hex'));
        console.log(CryptoJS.algo.SHA256.create().update('\#(text)').finalize().toString());
        console.log(CryptoJS.algo.HMAC.create(CryptoJS.algo.SHA256, '\#(key)').update('\#(text)').finalize().toString());
        """#)
        XCTAssertEqual(logs, [sha, sha, mac, mac, sha, mac])

        // 落单代理项：文本直传通道走原生 UTF-8 转换 → U+FFFD（与 Node.js 的 Buffer.from(str, 'utf8') 一致）。
        let replacement = SHA256.hash(data: Data("a\u{FFFD}b".utf8)).map { String(format: "%02x", $0) }.joined()
        let surrogateLogs = logsPre(#"""
        var nodeCrypto = require('crypto');
        console.log(nodeCrypto.createHash('sha256').update('a' + String.fromCharCode(0xd800) + 'b').digest('hex'));
        """#)
        XCTAssertEqual(surrogateLogs, [replacement])
    }

    // MARK: - 端到端（前置 / 后置脚本 + pm.* + require）

    func testEndToEndPreRequestSignsWithHmacSHA256() {
        let result = runPre(#"""
        const CryptoJS = require('crypto-js');
        const timestamp = '1700000000';
        const signingString = 'GET\n/v1/items\n' + timestamp;
        const signature = CryptoJS.HmacSHA256(signingString, 'secret-key').toString(CryptoJS.enc.Base64);
        request.setHeader('X-Timestamp', timestamp);
        request.setHeader('X-Signature', signature);
        pm.environment.set('signature', signature);
        console.log('signed=' + (signature.length > 0));
        """#)
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, ["signed=true"])
        let expected = expectedSignature(signingString: "GET\n/v1/items\n1700000000", key: "secret-key")
        XCTAssertEqual(result.environment["signature"], expected)
        XCTAssertTrue(result.requestModified)
        XCTAssertEqual(result.request.headers.first { $0.name == "X-Signature" }?.value, expected)
        XCTAssertEqual(result.request.headers.first { $0.name == "X-Timestamp" }?.value, "1700000000")
    }

    func testEndToEndPostResponseAssertionsWithStdlibModules() {
        let result = runPost(#"""
        const CryptoJS = require('crypto-js');
        const jsonpath = require('jsonpath');
        const assert = require('assert');
        const qs = require('querystring');
        const url = require('url');
        const body = pm.response.text();

        pm.test('200 且响应体 SHA256 正确', function () {
          pm.expect(pm.response.code).to.equal(200);
          pm.expect(CryptoJS.SHA256(body).toString()).to.equal('36d0b394bf0cd055dde6d16df44cc94c6f2643bd983fbef5504ee183c1318602');
        });
        pm.test('jsonpath 提取 sku 列表', function () {
          const skus = jsonpath.query(pm.response.json(), '$.items[*].sku');
          assert.deepStrictEqual(skus, ['a', 'b']);
          pm.expect(skus).to.include('b');
        });
        pm.test('url / querystring 解析', function () {
          const parsed = url.parse('https://api.test/v1/items?page=2&size=10', true);
          assert.strictEqual(parsed.query.page, '2');
          pm.expect(qs.stringify({ page: parsed.query.page, size: parsed.query.size })).to.equal('page=2&size=10');
        });
        pm.test('故意失败（assert 抛错被 pm.test 记为失败）', function () {
          assert.equal(pm.response.json().id, 8);
        });
        pm.test('失败后脚本仍继续', function () { pm.expect(true).to.be.true; });
        console.log('done');
        """#)
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, ["done"])
        XCTAssertEqual(result.assertions.map { $0.passed }, [true, true, true, false, true])
        XCTAssertEqual(result.assertions.last?.name, "失败后脚本仍继续")
    }

    // MARK: - 辅助

    private func expectedSignature(signingString: String, key: String) -> String {
        let keyData = Data(key.utf8)
        let messageData = Data(signingString.utf8)
        let code = HMAC<SHA256>.authenticationCode(for: messageData, using: SymmetricKey(data: keyData))
        return Data(code).base64EncodedString()
    }
}

private extension PreRequestScriptResult {
    /// 超限测试里第一行就抛错，不应有任何日志。
    var emptyLogsForOverlimit: Bool { logs.isEmpty }
}
