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
        var seen: [String] = []
        let resolver = VariableResolver(context: [:]) { key in
            seen.append(key)
            return nil
        }
        XCTAssertEqual(resolver.resolve("{{  spaced  }}"), "{{  spaced  }}", "provider 拒绝时原样保留")
        XCTAssertEqual(seen, ["spaced"])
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
}
