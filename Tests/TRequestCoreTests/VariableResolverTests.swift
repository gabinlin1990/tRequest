import XCTest
@testable import TRequestCore

final class VariableResolverTests: XCTestCase {

    func testSubstitutesKnownVariables() {
        let resolver = VariableResolver(context: ["baseUrl": "https://api.example.com", "id": "42"])
        XCTAssertEqual(resolver.resolve("{{baseUrl}}/users/{{id}}"), "https://api.example.com/users/42")
        XCTAssertEqual(resolver.resolve("{{ baseUrl }}/x"), "https://api.example.com/x", "占位符两端空白应被裁掉")
        XCTAssertEqual(resolver.resolve("{{id}}{{id}}"), "4242")
    }

    func testUnknownPlaceholderIsLeftUntouched() {
        let resolver = VariableResolver(context: ["known": "1"])
        XCTAssertEqual(resolver.resolve("{{unknown}}/{{known}}"), "{{unknown}}/1")
        XCTAssertEqual(resolver.resolve("no placeholders"), "no placeholders")
        XCTAssertEqual(resolver.resolve("unterminated {{known"), "unterminated {{known")
    }

    func testEnvironmentVariablesWinOverExtraProvider() {
        let resolver = VariableResolver(context: ["token": "env-value"]) { key in
            key == "token" ? "provider-value" : nil
        }
        XCTAssertEqual(resolver.resolve("{{token}}"), "env-value", "环境变量优先级最高")
    }

    func testCredentialPlaceholdersAreLeftAloneByDefault() {
        let resolver = VariableResolver(context: ["baseUrl": "https://x"])
        XCTAssertEqual(resolver.resolve("Bearer {{cred:sso}}"), "Bearer {{cred:sso}}")
    }

    func testCredentialPlaceholdersGoThroughPluggableProvider() {
        let resolver = VariableResolver(context: [:]) { key in
            key == "cred:sso" ? "resolved-token" : nil
        }
        XCTAssertEqual(resolver.resolve("Bearer {{cred:sso}}"), "Bearer resolved-token")
    }

    func testProviderSeesTrimmedKeyAndCanDecline() {
        let seen = LockedStringList()
        let resolver = VariableResolver(context: [:]) { key in
            seen.append(key)
            return nil
        }
        XCTAssertEqual(resolver.resolve("{{  spaced  }}"), "{{  spaced  }}", "provider 拒绝时原样保留")
        XCTAssertEqual(seen.values, ["spaced"])
    }

    func testNestedBracesDoNotSwallowText() {
        let resolver = VariableResolver(context: ["b": "B", "a": "A"])
        // 没有闭口的外层 `{{` 原样保留，内层变量照常替换，后面的文本不丢。
        XCTAssertEqual(resolver.resolve("{{a{{b}}c}}"), "{{aBc}}")
        XCTAssertEqual(resolver.resolve("{{{{b}}"), "{{B")
    }

    func testMultipleAndEmptyPlaceholders() {
        let resolver = VariableResolver(context: ["": "empty", "a": "1"])
        XCTAssertEqual(resolver.resolve("{{}}"), "empty", "空 key 也走同一套查找")
        XCTAssertEqual(resolver.resolve("x{{a}}y{{missing}}z"), "x1y{{missing}}z")
    }

    func testResolveKeyValueItems() {
        let resolver = VariableResolver(context: ["host": "api.example.com"])
        let items = [
            KeyValueItem(key: "Host", value: "{{host}}"),
            KeyValueItem(key: "X-Static", value: "plain")
        ]
        let resolved = resolver.resolve(items)
        XCTAssertEqual(resolved.map { $0.value }, ["api.example.com", "plain"])
        XCTAssertEqual(resolved.map { $0.key }, ["Host", "X-Static"])
        XCTAssertEqual(resolved.map { $0.id }, items.map { $0.id }, "id 不应被改变")
    }

    func testResolverFromEnvironmentUsesOnlyEnabledVariables() {
        let environment = APIEnvironment(
            name: "E",
            variables: [
                KeyValueItem(key: "on", value: "yes"),
                KeyValueItem(key: "off", value: "no", enabled: false),
                KeyValueItem(key: "  spaced  ", value: "v")
            ]
        )
        let resolver = VariableResolver(environment: environment)
        XCTAssertEqual(resolver.resolve("{{on}}/{{off}}/{{spaced}}"), "yes/{{off}}/v")
    }

    // MARK: - 诊断：未定义变量 / 未解析凭证

    func testResolveDetailedCollectsMissingVariablesInOrderDeduplicated() {
        let resolver = VariableResolver(context: ["known": "1"])
        let result = resolver.resolveDetailed("{{a}} {{known}} {{b}} {{ a }} {{ c }} {{a}}")
        XCTAssertEqual(result.text, "{{a}} 1 {{b}} {{ a }} {{ c }} {{a}}", "未知占位符原样保留")
        XCTAssertEqual(result.missingVariables, ["a", "b", "c"], "按出现顺序去重，名字去掉两端空白")
        XCTAssertEqual(result.missingCredentials, [])
        XCTAssertTrue(result.hasMissing)
    }

    func testResolveDetailedWithNothingMissing() {
        let resolver = VariableResolver(context: ["host": "api.test"])
        let result = resolver.resolveDetailed("https://{{ host }}/x")
        XCTAssertEqual(result.text, "https://api.test/x")
        XCTAssertEqual(result, VariableResolution(text: "https://api.test/x"))
        XCTAssertFalse(result.hasMissing)
    }

    func testSpacedPlaceholdersAreTrimmed() {
        let resolver = VariableResolver(context: ["baseUrl": "https://api.example.com", "id": "7"])
        XCTAssertEqual(resolver.resolve("{{  baseUrl  }}/users/{{ id }}"), "https://api.example.com/users/7")
        XCTAssertEqual(resolver.resolveDetailed("{{  missing  }}").missingVariables, ["missing"])
    }

    func testEmptyValueCountsAsDefined() {
        let resolver = VariableResolver(context: ["empty": "", "blank": "   "])
        let result = resolver.resolveDetailed("a{{empty}}b{{blank}}c")
        XCTAssertEqual(result.text, "ab   c", "空值 / 纯空白值也算已定义，替换成原值")
        XCTAssertFalse(result.hasMissing)
    }

    func testEnvironmentEmptyValueIsDefinedAndDisabledIsUndefined() {
        let environment = APIEnvironment(
            name: "E",
            variables: [
                KeyValueItem(key: "empty", value: ""),
                KeyValueItem(key: "off", value: "no", enabled: false),
                KeyValueItem(key: "   ", value: "nameless")
            ]
        )
        let resolver = VariableResolver(environment: environment)
        let result = resolver.resolveDetailed("[{{empty}}]{{off}}")
        XCTAssertEqual(result.text, "[]{{off}}")
        XCTAssertEqual(result.missingVariables, ["off"], "禁用的环境变量等同未定义")
    }

    func testEmptyPlaceholderIsNotReportedAsMissing() {
        let resolver = VariableResolver(context: [:])
        let result = resolver.resolveDetailed("{{}}")
        XCTAssertEqual(result.text, "{{}}")
        XCTAssertEqual(result.missingVariables, [], "空占位符没有名字，不算未定义变量")
        XCTAssertTrue(resolver.resolveDetailed("{{}}").missingVariables.isEmpty)
    }

    func testCredentialNamespaceNeverReadsPlainContext() {
        // 就算环境 / 上下文里有人写了叫 `cred:sso` 的 key，也不能当普通变量替换。
        let resolver = VariableResolver(context: ["cred:sso": "leaked", "sso": "plain"])
        let result = resolver.resolveDetailed("Bearer {{cred:sso}}")
        XCTAssertEqual(result.text, "Bearer {{cred:sso}}", "凭证命名空间只走 provider")
        XCTAssertEqual(result.missingVariables, [], "不能把 cred: 当成未定义的普通变量")
        XCTAssertEqual(result.missingCredentials, ["sso"])
    }

    func testCredentialProviderStillWinsOverContextInCredentialNamespace() {
        let resolver = VariableResolver(context: ["cred:sso": "leaked"]) { key in
            key == "cred:sso" ? "from-provider" : nil
        }
        XCTAssertEqual(resolver.resolve("Bearer {{cred:sso}}"), "Bearer from-provider")
    }

    func testMissingCredentialsAreDeduplicatedAndTrimmed() {
        let resolver = VariableResolver(context: [:])
        let result = resolver.resolveDetailed("{{cred:sso}} {{cred: sso }} {{cred:other}} {{cred:sso}}")
        XCTAssertEqual(result.missingCredentials, ["sso", "other"])
        XCTAssertEqual(result.missingVariables, [])
    }

    func testCredentialProviderDecliningCountsAsMissingCredential() {
        let resolver = VariableResolver(context: [:]) { _ in nil }
        let result = resolver.resolveDetailed("{{cred:api-key}}")
        XCTAssertEqual(result.text, "{{cred:api-key}}")
        XCTAssertEqual(result.missingCredentials, ["api-key"])
    }

    func testReplacementIsSinglePass() {
        // 替换值里再出现 `{{...}}` 不会二次解析：单遍替换。
        let resolver = VariableResolver(context: ["token": "{{cred:staging-token}}"])
        let result = resolver.resolveDetailed("Bearer {{token}}")
        XCTAssertEqual(result.text, "Bearer {{cred:staging-token}}")
        XCTAssertTrue(result.missingCredentials.isEmpty, "单遍替换：环境值里的 cred 引用不在本次扫描范围内")
    }

    // MARK: - 诊断收集器

    func testDiagnosticsCollectorRecordsAcrossResolveCalls() {
        let diagnostics = VariableDiagnostics()
        let resolver = VariableResolver(context: ["ok": "1"], diagnostics: diagnostics)
        XCTAssertEqual(resolver.resolve("{{ok}} {{missingA}}"), "1 {{missingA}}")
        XCTAssertEqual(resolver.resolve("{{cred:sso}} {{missingA}} {{missingB}}"), "{{cred:sso}} {{missingA}} {{missingB}}")
        let items = [KeyValueItem(key: "v", value: "{{missingC}}")]
        _ = resolver.resolve(items)
        XCTAssertEqual(diagnostics.unresolvedVariables, ["missingA", "missingB", "missingC"])
        XCTAssertEqual(diagnostics.unresolvedCredentials, ["sso"])
    }

    func testResolveDetailedDoesNotTouchCollector() {
        let diagnostics = VariableDiagnostics()
        let resolver = VariableResolver(context: [:], diagnostics: diagnostics)
        _ = resolver.resolveDetailed("{{missing}}")
        XCTAssertEqual(diagnostics.unresolvedVariables, [], "resolveDetailed 是纯函数，不经过收集器")
        _ = resolver.resolve("{{missing}}")
        XCTAssertEqual(diagnostics.unresolvedVariables, ["missing"])
    }

    func testResolveItemsPassesThroughDiagnostics() {
        let diagnostics = VariableDiagnostics()
        let resolver = VariableResolver(context: ["a": "1"], diagnostics: diagnostics)
        let resolved = resolver.resolve([
            KeyValueItem(key: "X-A", value: "{{a}}"),
            KeyValueItem(key: "X-B", value: "{{b}}")
        ])
        XCTAssertEqual(resolved.map { $0.value }, ["1", "{{b}}"])
        XCTAssertEqual(diagnostics.unresolvedVariables, ["b"])
    }
}


/// 线程安全字符串收集器（`VariableResolver` 的 provider 是 `@Sendable`，测试里不能直接改捕获的 `var`）。
private final class LockedStringList: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    func append(_ value: String) {
        lock.lock()
        items.append(value)
        lock.unlock()
    }

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}
