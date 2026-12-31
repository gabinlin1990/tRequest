import XCTest
import CryptoKit
@testable import TRequestCore

/// Insomnia 导入脚本的 `require` 白名单判定（`Insomnia/InsomniaScriptAnalysis.swift`）：
/// 只 require 沙箱内置模块（`ScriptStdlib.moduleNames`）的脚本照搬；不在白名单的模块 / 动态 require /
/// `insomnia.*` / `module.exports` / `__dirname` / `__filename` 仍然跳过并 warning。
final class InsomniaScriptAnalysisTests: XCTestCase {

    private func analyze(_ script: String) -> InsomniaScriptCompatibility {
        InsomniaScriptAnalyzer.analyze(script)
    }

    private func assertImportable(_ script: String, modules: [String], file: StaticString = #filePath, line: UInt = #line) {
        let result = analyze(script)
        XCTAssertEqual(result, .importable(modules: modules), "\(script)", file: file, line: line)
        XCTAssertEqual(result.modules, modules, file: file, line: line)
        XCTAssertTrue(result.isImportable, file: file, line: line)
        XCTAssertNil(result.incompatibility, file: file, line: line)
    }

    private func assertIncompatible(_ script: String, _ expected: InsomniaScriptIncompatibility, file: StaticString = #filePath, line: UInt = #line) {
        let result = analyze(script)
        XCTAssertEqual(result, .incompatible(expected), "\(script)", file: file, line: line)
        XCTAssertFalse(result.isImportable, file: file, line: line)
        XCTAssertEqual(result.modules, [], file: file, line: line)
        XCTAssertEqual(result.incompatibility, expected, file: file, line: line)
    }

    // MARK: - 白名单单模块

    func testEachWhitelistedModuleIsImportableOnItsOwn() {
        XCTAssertEqual(InsomniaScriptAnalyzer.whitelist, ["crypto-js", "crypto", "assert", "url", "jsonpath", "querystring"])
        assertImportable("const CryptoJS = require('crypto-js');", modules: ["crypto-js"])
        assertImportable("const crypto = require('crypto');", modules: ["crypto"])
        assertImportable("const assert = require('assert');", modules: ["assert"])
        assertImportable("const url = require('url');", modules: ["url"])
        assertImportable("const jsonpath = require('jsonpath');", modules: ["jsonpath"])
        assertImportable("const qs = require('querystring');", modules: ["querystring"])
        // 双引号 / 括号内空白 / 分号省略
        assertImportable("const qs = require(\"querystring\")\nqs.stringify({ a: 1 })", modules: ["querystring"])
        assertImportable("require( 'assert' );", modules: ["assert"])
        // 纯 JS（不 require）照旧可导入
        assertImportable("console.log(response.status);", modules: [])
        assertImportable("pm.test('ok', function () { pm.expect(true).to.be.true; });", modules: [])
    }

    func testNodePrefixIsStrippedBeforeWhitelistMatch() {
        assertImportable("const crypto = require('node:crypto');", modules: ["crypto"])
        assertImportable("const assert = require(\"node:assert\");", modules: ["assert"])
        assertImportable("const url = require('node:url'); const qs = require('querystring');", modules: ["url", "querystring"])
        // node: 前缀不能把非白名单模块洗白
        assertIncompatible("const fs = require('node:fs');", .unsupportedModule("node:fs"))
    }

    func testMultipleModulesKeepFirstAppearanceOrderWithoutDuplicates() {
        let script = """
        const CryptoJS = require('crypto-js');
        const crypto = require('crypto');
        const assert = require('assert');
        const again = require('crypto-js');
        const nodeCrypto = require('node:crypto');
        console.log(CryptoJS, crypto, assert, again, nodeCrypto);
        """
        assertImportable(script, modules: ["crypto-js", "crypto", "assert"])
    }

    // MARK: - 注释 / 字符串 / 模板字符串 / 正则里的 require 不算

    func testRequireInsideCommentsIsIgnored() {
        let script = """
        // const fs = require('fs');
        /* const lodash = require('lodash');
           require('child_process') */
        const CryptoJS = require('crypto-js'); // require('fs')
        console.log(CryptoJS);
        """
        assertImportable(script, modules: ["crypto-js"])
    }

    func testRequireInsideStringsAndTemplateLiteralsIsIgnored() {
        let script = #"""
        const a = "require('lodash')";
        const b = 'const fs = require("fs")';
        const c = `require('child_process')`;
        const d = "it's require('fs') here";
        console.log(a, b, c, d);
        """#
        assertImportable(script, modules: [])
    }

    func testInsomniaTokenInsideStringsAndCommentsIsIgnored() {
        let script = """
        // insomnia.environment.get('id')
        const note = "insomnia.environment.get is not available";
        const marker = 'module.exports';
        console.log(note, marker);
        """
        assertImportable(script, modules: [])
    }

    func testRegexLiteralAndDivisionSlashDoNotHideRealCode() {
        XCTAssertEqual(analyze(#"const re = /require\('lodash'\)/;"#), .importable(modules: []))
        XCTAssertEqual(analyze("const re = /insomnia\\.environment/gi;"), .importable(modules: []))
        // 前面是除号（`a / b`）的 `/` 不该被当正则吞掉后面的 require
        assertImportable("const x = a / b; const crypto = require('crypto'); const y = x / 2;", modules: ["crypto"])
        // 正则后面紧跟的真 require 照样被看见
        XCTAssertEqual(analyze("const re = /a\\/b/; const fs = require('fs');"), .incompatible(.unsupportedModule("fs")))
    }

    // MARK: - 非白名单模块

    func testNonWhitelistedModulesAreIncompatible() {
        assertIncompatible("const _ = require('lodash');", .unsupportedModule("lodash"))
        assertIncompatible("const fs = require('fs');", .unsupportedModule("fs"))
        assertIncompatible("const cp = require('child_process');", .unsupportedModule("child_process"))
        assertIncompatible("const env = require('insomnia-environment');", .unsupportedModule("insomnia-environment"))
        assertIncompatible("const local = require('./helpers');", .unsupportedModule("./helpers"))
        assertIncompatible("const mod = require('../lib/sign');", .unsupportedModule("../lib/sign"))
        // 白名单和非白名单混用：整段脚本跳过
        assertIncompatible("const CryptoJS = require('crypto-js'); const fs = require('fs');", .unsupportedModule("fs"))
    }

    func testUnsupportedModuleSummaryNamesTheModuleAndWhitelist() {
        let reason = InsomniaScriptIncompatibility.unsupportedModule("lodash")
        let summary = reason.summary
        XCTAssertTrue(summary.contains("require('lodash')"), summary)
        XCTAssertTrue(summary.contains("不在沙箱内置模块白名单"), summary)
        for name in ScriptStdlib.moduleNames {
            XCTAssertTrue(summary.contains(name), "白名单应列全（缺 \(name)）：\(summary)")
        }
    }

    // MARK: - 动态 require

    func testDynamicRequireIsIncompatible() {
        assertIncompatible("const m = require(name);", .dynamicRequire)
        assertIncompatible("const m = require('crypto' + '-js');", .dynamicRequire)
        assertIncompatible("const m = require();", .dynamicRequire)
        assertIncompatible("const prefix = 'crypto'; const m = require(prefix);", .dynamicRequire)
        assertIncompatible("const m = require('crypto-js', 'extra');", .dynamicRequire)
        // 带插值的模板字符串不是静态模块名
        assertIncompatible("const m = require(`cr${'ypto'}`);", .dynamicRequire)
        // require 被当值用 / 调用 .resolve
        assertIncompatible("const r = require;", .dynamicRequire)
        assertIncompatible("const p = require.resolve('crypto-js');", .dynamicRequire)
        // 没闭合的字符串不算字面量
        assertIncompatible("const m = require('crypto\nconsole.log(m);", .dynamicRequire)
    }

    // MARK: - Insomnia / Node 宿主 API 仍然跳过

    func testInsomniaHostAPIIsStillIncompatible() {
        assertIncompatible("const id = insomnia.environment.get('id');", .hostAPI(.insomnia))
        assertIncompatible("const { environment } = insomnia;", .hostAPI(.insomnia))
        assertIncompatible("const CryptoJS = require('crypto-js'); const id = insomnia.environment.get('id');", .hostAPI(.insomnia))
    }

    func testNodeModuleExportsAndDirnameAreStillIncompatible() {
        assertIncompatible("module.exports = function () {};", .hostAPI(.moduleExports))
        assertIncompatible("module.exports = { sign: sign };", .hostAPI(.moduleExports))
        assertIncompatible("console.log(__dirname);", .hostAPI(.dirname))
        assertIncompatible("const p = __filename;", .hostAPI(.filename))
        assertIncompatible("const CryptoJS = require('crypto-js'); module.exports = CryptoJS;", .hostAPI(.moduleExports))
    }

    func testPropertyAccessIsNotMistakenForHostAPIOrRequire() {
        // 对象属性名 / 属性访问里出现 insomnia / require / __dirname 字样不算宿主 API
        assertImportable("const o = { insomnia: 1 }; console.log(o.insomnia);", modules: [])
        assertImportable("const o = { a: 1, require: 2 }; console.log(o.require);", modules: [])
        assertImportable("const lib = tool.require('lodash'); console.log(lib);", modules: [])
        assertImportable("const s = helpers.__dirname; console.log(s);", modules: [])
        // 标识符里的子串也不算
        assertImportable("const myrequire = 1; const requireX = 2; const insomniaLike = 3; console.log(myrequire, requireX, insomniaLike);", modules: [])
    }

    // MARK: - usesInsomniaOnlyAPI 兼容入口

    func testUsesInsomniaOnlyAPIMatchesAnalyzer() {
        XCTAssertFalse(InsomniaImporter.usesInsomniaOnlyAPI("console.log(1);"))
        XCTAssertFalse(InsomniaImporter.usesInsomniaOnlyAPI("const CryptoJS = require('crypto-js');"))
        XCTAssertFalse(InsomniaImporter.usesInsomniaOnlyAPI("const c = require('node:crypto');"))
        XCTAssertTrue(InsomniaImporter.usesInsomniaOnlyAPI("insomnia.variables.get('x')"))
        XCTAssertTrue(InsomniaImporter.usesInsomniaOnlyAPI("const lib = require('lodash');"))
        XCTAssertTrue(InsomniaImporter.usesInsomniaOnlyAPI("module.exports = function () {};"))
    }

    // MARK: - 导入接线（InsomniaImporter）

    private func importResult(_ requests: [[String: Any]]) throws -> InsomniaImportResult {
        let payload: [String: Any] = [
            "_type": "export",
            "__export_format": 4,
            "resources": [
                ["_id": "wrk_1", "_type": "workspace", "name": "Scripts"]
            ] + requests
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        return InsomniaImporter.parse(jsonData: json)
    }

    private func request(
        id: String,
        name: String,
        pre: String? = nil,
        post: String? = nil
    ) -> [String: Any] {
        var dict: [String: Any] = [
            "_id": id, "_type": "request", "parentId": "wrk_1", "name": name,
            "method": "GET", "url": "https://api.test/\(id)"
        ]
        if let pre { dict["preRequestScript"] = pre }
        if let post { dict["afterResponseScript"] = post }
        return dict
    }

    func testImportKeepsWhitelistedRequireScriptsAndSkipsOthersWithReasons() throws {
        let result = try importResult([
            request(
                id: "req_ok", name: "Signed",
                pre: "const CryptoJS = require('crypto-js');\r\nrequest.setHeader('X-Sig', CryptoJS.MD5('a').toString());",
                post: "const crypto = require('node:crypto');\r\nconsole.log(crypto.randomUUID());"
            ),
            request(id: "req_lodash", name: "Lodash", pre: "const _ = require('lodash');\n_.chunk([1, 2], 1);"),
            request(id: "req_dynamic", name: "Dynamic", post: "const name = 'crypto'; const m = require(name);"),
            request(id: "req_host", name: "Host", pre: "const id = insomnia.environment.get('id');"),
            request(id: "req_module", name: "ModuleExports", post: "module.exports = function () {};")
        ])
        let byName = Dictionary(uniqueKeysWithValues: result.requests.map { ($0.name, $0) })
        let warnings = result.warnings.joined(separator: "\n")

        // 白名单 require 的脚本照搬（CRLF → LF），warning 里写明用到的内置模块
        let ok = try XCTUnwrap(byName["Signed"])
        XCTAssertEqual(
            ok.preRequestScript,
            "const CryptoJS = require('crypto-js');\nrequest.setHeader('X-Sig', CryptoJS.MD5('a').toString());"
        )
        XCTAssertEqual(ok.postResponseScript, "const crypto = require('node:crypto');\nconsole.log(crypto.randomUUID());")
        XCTAssertTrue(warnings.contains("Signed") && warnings.contains("前置脚本已按原样导入（使用沙箱内置模块：crypto-js"), warnings)
        XCTAssertTrue(warnings.contains("Signed") && warnings.contains("后置脚本已按原样导入（使用沙箱内置模块：crypto"), warnings)

        // 非白名单模块：整段跳过，warning 点名模块与白名单
        let lodash = try XCTUnwrap(byName["Lodash"])
        XCTAssertEqual(lodash.preRequestScript, "")
        XCTAssertTrue(warnings.contains("Lodash") && warnings.contains("require('lodash') 不在沙箱内置模块白名单"), warnings)

        // 动态 require：整段跳过
        let dynamic = try XCTUnwrap(byName["Dynamic"])
        XCTAssertEqual(dynamic.postResponseScript, "")
        XCTAssertTrue(warnings.contains("Dynamic") && warnings.contains("动态 require"), warnings)

        // insomnia.* / module.exports：仍然跳过
        let host = try XCTUnwrap(byName["Host"])
        XCTAssertEqual(host.preRequestScript, "")
        XCTAssertTrue(warnings.contains("Host") && warnings.contains("前置脚本用到了 Insomnia / Node 专属 API（insomnia.*）"), warnings)
        let moduleExports = try XCTUnwrap(byName["ModuleExports"])
        XCTAssertEqual(moduleExports.postResponseScript, "")
        XCTAssertTrue(warnings.contains("ModuleExports") && warnings.contains("后置脚本用到了 Insomnia / Node 专属 API（module.exports）"), warnings)
    }

    // MARK: - 端到端：导入出来的白名单 require 脚本直接丢给 ScriptEngine 能跑通

    func testImportedWhitelistedScriptsRunThroughScriptEngine() throws {
        let body = #"{"id":7,"name":"alice"}"#
        let bodyDigest = SHA256.hash(data: Data(body.utf8)).map { String(format: "%02x", $0) }.joined()
        let pre = #"""
        const CryptoJS = require('crypto-js');
        const timestamp = '1700000000';
        const signingString = 'GET\n/v1/items\n' + timestamp;
        const signature = CryptoJS.HmacSHA256(signingString, 'secret-key').toString(CryptoJS.enc.Base64);
        request.setHeader('X-Timestamp', timestamp);
        request.setHeader('X-Signature', signature);
        pm.environment.set('signature', signature);
        """#
        let post = #"""
        const CryptoJS = require('crypto-js');
        const crypto = require('node:crypto');
        const assert = require('assert');
        pm.test('200 且响应摘要正确', function () {
          pm.expect(pm.response.code).to.equal(200);
          pm.expect(CryptoJS.SHA256(pm.response.text()).toString()).to.equal('\#(bodyDigest)');
          assert.strictEqual(crypto.createHash('sha256').update(pm.response.text()).digest('hex'), '\#(bodyDigest)');
          pm.expect(CryptoJS.HmacSHA256('hello', 'key').toString().length).to.equal(64);
        });
        """#

        let result = try importResult([request(id: "req_e2e", name: "E2E", pre: pre, post: post)])
        let imported = try XCTUnwrap(result.requests.first { $0.name == "E2E" })
        XCTAssertEqual(imported.preRequestScript, pre)
        XCTAssertEqual(imported.postResponseScript, post)

        // 前置：HmacSHA256 签名写进请求头 + 环境变量
        let preResult = ScriptEngine.runPreRequest(
            script: imported.preRequestScript,
            request: ScriptRequest(method: "GET", url: "https://api.test/v1/items")
        )
        XCTAssertNil(preResult.error, preResult.error?.message ?? "")
        let expectedSignature = hmacBase64(message: "GET\n/v1/items\n1700000000", key: "secret-key")
        XCTAssertEqual(preResult.request.headers.first { $0.name == "X-Signature" }?.value, expectedSignature)
        XCTAssertEqual(preResult.request.headers.first { $0.name == "X-Timestamp" }?.value, "1700000000")
        XCTAssertEqual(preResult.environment["signature"], expectedSignature)

        // 后置：crypto-js + node:crypto + assert 的 pm.test 断言通过
        let snapshot = ScriptResponseSnapshot(
            statusCode: 200,
            headers: ["Content-Type": "application/json"],
            durationMs: 5,
            bodyText: body,
            bodyByteCount: body.utf8.count
        )
        let postResult = ScriptEngine.runPostResponse(script: imported.postResponseScript, response: snapshot)
        XCTAssertNil(postResult.error, postResult.error?.message ?? "")
        XCTAssertEqual(postResult.assertions.map { $0.name }, ["200 且响应摘要正确"])
        XCTAssertEqual(postResult.assertions.map { $0.passed }, [true])
        XCTAssertFalse(postResult.hasFailedAssertions)
    }

    private func hmacBase64(message: String, key: String) -> String {
        let code = HMAC<SHA256>.authenticationCode(
            for: Data(message.utf8),
            using: SymmetricKey(data: Data(key.utf8))
        )
        return Data(code).base64EncodedString()
    }
}
