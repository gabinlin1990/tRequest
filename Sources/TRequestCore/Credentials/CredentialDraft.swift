import Foundation

/// 凭证编辑草稿（界面编辑缓冲，纯逻辑可测）：与 `StoredCredential` 互相转换 + 校验。
///
/// 只支持 M2 第一版的内置三种类型（Basic / Bearer / API Key）；OAuth2 / 自定义 HTTP 不接受。
public struct CredentialDraft: Equatable, Sendable {
    public var id: String
    public var name: String
    public var kind: CredentialKind
    /// Basic：用户名 / 密码。
    public var username: String
    public var password: String
    /// Bearer：token。
    public var token: String
    /// API Key：名称（请求头名或 query 参数名）、位置、值。
    public var apiKeyName: String
    public var apiKeyLocation: CredentialAPIKeyLocation
    public var apiKeyValue: String
    /// 还没保存过的新凭证（`updatedAt == nil`）。
    public var isNew: Bool
    public var updatedAt: Date?

    public static let defaultAPIKeyName = AuthInjector.defaultAPIKeyHeaderName

    public init(
        id: String = UUID().uuidString,
        name: String = "",
        kind: CredentialKind = .bearer,
        username: String = "",
        password: String = "",
        token: String = "",
        apiKeyName: String = CredentialDraft.defaultAPIKeyName,
        apiKeyLocation: CredentialAPIKeyLocation = .header,
        apiKeyValue: String = "",
        isNew: Bool = true,
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.username = username
        self.password = password
        self.token = token
        self.apiKeyName = apiKeyName
        self.apiKeyLocation = apiKeyLocation
        self.apiKeyValue = apiKeyValue
        self.isNew = isNew
        self.updatedAt = updatedAt
    }

    /// 新建空白草稿。
    public static func newDraft(kind: CredentialKind = .bearer) -> CredentialDraft {
        CredentialDraft(kind: kind)
    }

    /// 从已保存的凭证（含明文 secret）生成草稿。
    public init(credential: StoredCredential) {
        self.init(
            id: credential.id,
            name: credential.name,
            kind: credential.kind,
            isNew: false,
            updatedAt: credential.updatedAt
        )
        switch credential.secret {
        case .basic(let username, let password):
            self.username = username
            self.password = password
        case .bearer(let token):
            self.token = token
        case .apiKey(let key):
            self.apiKeyValue = key
        }
        if let query = StoredCredential.trimmedNonEmpty(credential.queryParamName) {
            self.apiKeyLocation = .query
            self.apiKeyName = query
        } else if let header = StoredCredential.trimmedNonEmpty(credential.headerName) {
            self.apiKeyLocation = .header
            self.apiKeyName = header
        }
    }

    /// 从元数据摘要生成草稿（密文读不出来 / 主密钥不匹配时的兜底：secret 字段留空，保存即重写密文）。
    public init(summary: CredentialSummary) {
        self.init(
            id: summary.id,
            name: summary.name,
            kind: summary.kind,
            isNew: false,
            updatedAt: summary.updatedAt
        )
        if let query = StoredCredential.trimmedNonEmpty(summary.queryParamName) {
            self.apiKeyLocation = .query
            self.apiKeyName = query
        } else if let header = StoredCredential.trimmedNonEmpty(summary.headerName) {
            self.apiKeyLocation = .header
            self.apiKeyName = header
        }
    }

    /// 校验不通过时的人话原因；nil = 可以保存。
    public var validationMessage: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "名称不能为空"
        }
        switch kind {
        case .basic, .bearer:
            return nil
        case .apiKey:
            if apiKeyName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "API Key 的名称（请求头名或 query 参数名）不能为空"
            }
            return nil
        case .oauth2, .customHTTP:
            return "暂不支持保存 \(kind.displayName) 凭证（OAuth2 / 自定义 HTTP 留到后续版本）"
        }
    }

    /// 转成可写进 vault 的 `StoredCredential`；校验不通过返回 nil（原因见 `validationMessage`）。
    public func makeCredential(now: Date = Date()) -> StoredCredential? {
        guard validationMessage == nil else { return nil }
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let credentialID = trimmedID.isEmpty ? UUID().uuidString : trimmedID
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .basic:
            return StoredCredential(
                id: credentialID,
                name: trimmedName,
                kind: .basic,
                secret: .basic(username: username.trimmingCharacters(in: .whitespacesAndNewlines), password: password),
                updatedAt: now
            )
        case .bearer:
            return StoredCredential(
                id: credentialID,
                name: trimmedName,
                kind: .bearer,
                secret: .bearer(token: token.trimmingCharacters(in: .whitespacesAndNewlines)),
                updatedAt: now
            )
        case .apiKey:
            let keyName = apiKeyName.trimmingCharacters(in: .whitespacesAndNewlines)
            return StoredCredential(
                id: credentialID,
                name: trimmedName,
                kind: .apiKey,
                secret: .apiKey(key: apiKeyValue.trimmingCharacters(in: .whitespacesAndNewlines)),
                headerName: apiKeyLocation == .header ? keyName : nil,
                queryParamName: apiKeyLocation == .query ? keyName : nil,
                updatedAt: now
            )
        case .oauth2, .customHTTP:
            return nil
        }
    }
}
