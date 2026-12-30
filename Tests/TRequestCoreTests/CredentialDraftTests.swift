import XCTest
@testable import TRequestCore

/// 凭证编辑草稿（`CredentialDraft`）：界面输入 → `StoredCredential` 的转换与校验（纯逻辑）。
final class CredentialDraftTests: XCTestCase {

    func testNewDraftDefaults() {
        let draft = CredentialDraft.newDraft()
        XCTAssertTrue(draft.isNew)
        XCTAssertEqual(draft.kind, .bearer)
        XCTAssertEqual(draft.apiKeyLocation, .header)
        XCTAssertEqual(draft.apiKeyName, "X-API-Key")
        XCTAssertNil(draft.updatedAt)
        XCTAssertNotNil(draft.validationMessage, "空名称校验不通过")
        XCTAssertNil(draft.makeCredential())
    }

    func testBearerDraftMakesCredential() throws {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        var draft = CredentialDraft.newDraft()
        draft.name = "  Prod Token  "
        draft.kind = .bearer
        draft.token = "  tok-123  "
        XCTAssertNil(draft.validationMessage)
        let credential = try XCTUnwrap(draft.makeCredential(now: now))
        XCTAssertEqual(credential.id, draft.id)
        XCTAssertEqual(credential.name, "Prod Token")
        XCTAssertEqual(credential.kind, .bearer)
        XCTAssertEqual(credential.secret, .bearer(token: "tok-123"))
        XCTAssertNil(credential.headerName)
        XCTAssertNil(credential.queryParamName)
        XCTAssertEqual(credential.updatedAt, now)
    }

    func testBasicDraftMakesCredentialAndKeepsPasswordWhitespace() throws {
        var draft = CredentialDraft.newDraft(kind: .basic)
        draft.name = "Basic 账号"
        draft.username = "  alice  "
        draft.password = " p@ss word "
        let credential = try XCTUnwrap(draft.makeCredential())
        XCTAssertEqual(credential.kind, .basic)
        XCTAssertEqual(credential.secret, .basic(username: "alice", password: " p@ss word "))
    }

    func testAPIKeyHeaderDraftMakesCredential() throws {
        var draft = CredentialDraft.newDraft(kind: .apiKey)
        draft.name = "API Key"
        draft.apiKeyName = " X-Custom-Key "
        draft.apiKeyLocation = .header
        draft.apiKeyValue = " key-1 "
        let credential = try XCTUnwrap(draft.makeCredential())
        XCTAssertEqual(credential.kind, .apiKey)
        XCTAssertEqual(credential.secret, .apiKey(key: "key-1"))
        XCTAssertEqual(credential.headerName, "X-Custom-Key")
        XCTAssertNil(credential.queryParamName)
        XCTAssertEqual(credential.apiKeyLocation, .header)
    }

    func testAPIKeyQueryDraftMakesCredential() throws {
        var draft = CredentialDraft.newDraft(kind: .apiKey)
        draft.name = "Query Key"
        draft.apiKeyName = "api_key"
        draft.apiKeyLocation = .query
        draft.apiKeyValue = "key-2"
        let credential = try XCTUnwrap(draft.makeCredential())
        XCTAssertNil(credential.headerName)
        XCTAssertEqual(credential.queryParamName, "api_key")
        XCTAssertEqual(credential.apiKeyLocation, .query)
    }

    func testAPIKeyRequiresName() {
        var draft = CredentialDraft.newDraft(kind: .apiKey)
        draft.name = "API Key"
        draft.apiKeyName = "   "
        XCTAssertNotNil(draft.validationMessage)
        XCTAssertTrue(draft.validationMessage?.contains("API Key 的名称") == true)
        XCTAssertNil(draft.makeCredential())
    }

    func testOAuth2AndCustomHTTPDraftsRequireValidConfiguration() {
        var oauthDraft = CredentialDraft.newDraft()
        oauthDraft.name = "OAuth 登录"
        oauthDraft.kind = .oauth2
        XCTAssertNotNil(oauthDraft.validationMessage, "空配置校验不通过")
        oauthDraft.oauth2.configuration = OAuth2Configuration(
            authorizationEndpoint: "https://auth.example.com/authorize",
            tokenEndpoint: "https://auth.example.com/token",
            clientID: "client-1"
        )
        XCTAssertNil(oauthDraft.validationMessage)
        let oauthCredential = try? XCTUnwrap(oauthDraft.makeCredential())
        XCTAssertEqual(oauthCredential?.kind, .oauth2)

        var customDraft = CredentialDraft.newDraft()
        customDraft.name = "本地 SSO"
        customDraft.kind = .customHTTP
        XCTAssertNotNil(customDraft.validationMessage, "空端点校验不通过")
        customDraft.customHTTP.configuration.endpoint = "https://example.com/token"
        XCTAssertTrue(customDraft.validationMessage?.contains("127.0.0.1") == true, "非 loopback 端点被拒绝")
        customDraft.customHTTP.configuration = CustomHTTPCredentialConfig(
            endpoint: "http://127.0.0.1:8080/token",
            tokenJSONPath: "$.data.token"
        )
        XCTAssertNil(customDraft.validationMessage)
        XCTAssertEqual(customDraft.makeCredential()?.kind, .customHTTP)
    }

    func testDraftRoundtripsFromStoredCredential() {
        let bearer = StoredCredential(
            id: "cred-b",
            name: "B",
            kind: .bearer,
            secret: .bearer(token: "tok"),
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let bearerDraft = CredentialDraft(credential: bearer)
        XCTAssertEqual(bearerDraft.id, "cred-b")
        XCTAssertFalse(bearerDraft.isNew)
        XCTAssertEqual(bearerDraft.token, "tok")
        XCTAssertEqual(bearerDraft.updatedAt, bearer.updatedAt)

        let queryKey = StoredCredential(
            id: "cred-k",
            name: "K",
            kind: .apiKey,
            secret: .apiKey(key: "key"),
            headerName: "X-Should-Not-Win",
            queryParamName: "api_key"
        )
        let keyDraft = CredentialDraft(credential: queryKey)
        XCTAssertEqual(keyDraft.apiKeyLocation, .query)
        XCTAssertEqual(keyDraft.apiKeyName, "api_key")
        XCTAssertEqual(keyDraft.apiKeyValue, "key")

        let headerKey = StoredCredential(
            id: "cred-h",
            name: "H",
            kind: .apiKey,
            secret: .apiKey(key: "key2"),
            headerName: "X-Key",
            queryParamName: nil
        )
        let headerDraft = CredentialDraft(credential: headerKey)
        XCTAssertEqual(headerDraft.apiKeyLocation, .header)
        XCTAssertEqual(headerDraft.apiKeyName, "X-Key")

        let basic = StoredCredential(
            id: "cred-basic",
            name: "Basic",
            kind: .basic,
            secret: .basic(username: "alice", password: "pw")
        )
        let basicDraft = CredentialDraft(credential: basic)
        XCTAssertEqual(basicDraft.username, "alice")
        XCTAssertEqual(basicDraft.password, "pw")

        // 草稿 → 凭证 往返后 secret 不变。
        XCTAssertEqual(basicDraft.makeCredential()?.secret, basic.secret)
    }

    func testDraftFromSummaryKeepsMetadataWithEmptySecret() throws {
        let summary = CredentialSummary(
            id: "cred-s",
            name: "失败兜底",
            kind: .apiKey,
            headerName: nil,
            queryParamName: "token",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let draft = CredentialDraft(summary: summary)
        XCTAssertFalse(draft.isNew)
        XCTAssertEqual(draft.name, "失败兜底")
        XCTAssertEqual(draft.apiKeyLocation, .query)
        XCTAssertEqual(draft.apiKeyName, "token")
        XCTAssertEqual(draft.apiKeyValue, "")
        let credential = try XCTUnwrap(draft.makeCredential())
        XCTAssertEqual(credential.id, "cred-s")
        XCTAssertEqual(credential.secret, .apiKey(key: ""))
    }

    func testBlankIDGetsGeneratedOnMakeCredential() throws {
        var draft = CredentialDraft.newDraft()
        draft.id = "   "
        draft.name = "无 ID"
        draft.token = "t"
        let credential = try XCTUnwrap(draft.makeCredential())
        XCTAssertFalse(credential.id.trimmingCharacters(in: .whitespaces).isEmpty)
        XCTAssertNotNil(UUID(uuidString: credential.id))
    }
}
