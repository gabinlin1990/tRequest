import Foundation

/// 一条请求定义。可单独存在于集合树的叶子节点。
public struct APIRequest: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var method: HTTPMethod
    public var url: String
    public var queryItems: [KeyValueItem]
    public var headers: [KeyValueItem]
    public var body: RequestBody
    public var auth: APIAuthRef

    public init(
        id: UUID = UUID(),
        name: String = "New Request",
        method: HTTPMethod = .get,
        url: String = "",
        queryItems: [KeyValueItem] = [],
        headers: [KeyValueItem] = [],
        body: RequestBody = .none,
        auth: APIAuthRef = .none
    ) {
        self.id = id
        self.name = name
        self.method = method
        self.url = url
        self.queryItems = queryItems
        self.headers = headers
        self.body = body
        self.auth = auth
    }

    enum CodingKeys: String, CodingKey {
        case id, name, method, url, queryItems, headers, body, auth
    }

    /// 容忍解码：缺字段给默认值，未知字段忽略。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? "New Request"
        self.method = (try? container.decodeIfPresent(HTTPMethod.self, forKey: .method)) ?? .get
        self.url = (try? container.decodeIfPresent(String.self, forKey: .url)) ?? ""
        self.queryItems = (try? container.decodeIfPresent([KeyValueItem].self, forKey: .queryItems)) ?? []
        self.headers = (try? container.decodeIfPresent([KeyValueItem].self, forKey: .headers)) ?? []
        self.body = (try? container.decodeIfPresent(RequestBody.self, forKey: .body)) ?? .none
        self.auth = (try? container.decodeIfPresent(APIAuthRef.self, forKey: .auth)) ?? .none
    }
}
