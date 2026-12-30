import Foundation

/// 集合 / 分组这一层能被请求继承的默认值快照（只带 variables / headers / auth，不持有子树）。
public struct InheritedScope: Equatable, Sendable {
    public var id: UUID
    public var name: String
    /// 这一层的变量（nil = 没配置，按空处理）。
    public var variables: [KeyValueItem]?
    /// 这一层的默认请求头（nil = 没配置）。
    public var headers: [KeyValueItem]?
    /// 这一层的认证（nil 或 `.none` = 没配置）。
    public var auth: APIAuthRef?

    public init(
        id: UUID,
        name: String = "",
        variables: [KeyValueItem]? = nil,
        headers: [KeyValueItem]? = nil,
        auth: APIAuthRef? = nil
    ) {
        self.id = id
        self.name = name
        self.variables = (variables?.isEmpty ?? true) ? nil : variables
        self.headers = (headers?.isEmpty ?? true) ? nil : headers
        self.auth = (auth?.isNone ?? true) ? nil : auth
    }

    /// 从集合 / 分组（树节点）生成快照。
    public init(group: CollectionGroup) {
        self.init(
            id: group.id,
            name: group.name,
            variables: group.variables,
            headers: group.headers,
            auth: group.auth
        )
    }

    /// 变量条目（空时为空数组）。
    public var variableItems: [KeyValueItem] { variables ?? [] }
    /// 请求头条目（空时为空数组）。
    public var headerItems: [KeyValueItem] { headers ?? [] }
}

/// 一个请求从所在集合 / 祖先分组继承到的默认值（请求头、认证、变量）。
///
/// 获取方式：`collection.inheritance(forRequestID: request.id)`（纯函数，不碰磁盘 / 凭证）。
/// 传进 `RequestExecution.prepare(..., inheritance:)` 或 `RequestPreparer.prepare(..., inheritance:)` 后生效；
/// 不传 = 旧行为（只用自己的请求头 / 认证 / 环境变量）。
///
/// 规则：
/// - **请求头**（低 → 高）：集合 `headers` → 最外层分组 → … → 直接父分组 → 请求自身 `headers`。
///   同名（原始 key 去空白、不区分大小写）后者覆盖前者，位置保持第一个出现的位置（稳定）；
///   `enabled == false` / 空 key 的条目跳过（不能用来「取消」继承来的同名头）。
///   继承来的头参与后续 AuthInjector 的「显式同名头优先」判断（请求里/继承来的 `Authorization` 都算显式）。
/// - **认证**：请求自己的 `auth` 不是 `.none` 就用它；否则由近及远找分组，再找集合；都没有 → `.none`（不认证）。
/// - **变量**（高 → 低）：请求级 `request.variables` > context > 集合 `variables` > 分组 `variables`（由内向外）> 环境变量，
///   见 `VariableScope.mergedContext`。
public struct RequestInheritance: Equatable, Sendable {
    /// 请求所在集合的集合级默认值。
    public var collection: InheritedScope
    /// 祖先分组，**由近到远**：第一个是请求的直接父分组，最后一个是集合下最外层分组；顶层请求为空数组。
    public var ancestorGroups: [InheritedScope]

    public init(collection: InheritedScope, ancestorGroups: [InheritedScope] = []) {
        self.collection = collection
        self.ancestorGroups = ancestorGroups
    }

    /// 从集合树里找请求所在路径并生成继承信息；请求不在树里返回 nil。
    public static func resolve(in collection: CollectionGroup, requestID: UUID) -> RequestInheritance? {
        guard let chain = groupChain(in: collection, requestID: requestID) else { return nil }
        // groupChain 是由外到内，这里反过来存成「由近到远」。
        return RequestInheritance(
            collection: InheritedScope(group: collection),
            ancestorGroups: chain.reversed().map(InheritedScope.init(group:))
        )
    }

    /// 由外到内的分组链（不含集合自身）；找不到请求返回 nil，顶层请求返回空数组。
    static func groupChain(in group: CollectionGroup, requestID: UUID) -> [CollectionGroup]? {
        for item in group.items {
            switch item {
            case .request(let request):
                if request.id == requestID { return [] }
            case .group(let child):
                if let below = groupChain(in: child, requestID: requestID) {
                    return [child] + below
                }
            }
        }
        return nil
    }

    /// 请求头的合并层（低 → 高）：集合 → 最外层分组 → … → 直接父分组 → 请求自身。
    public func headerLayers(for request: APIRequest) -> [[KeyValueItem]] {
        var layers: [[KeyValueItem]] = [collection.headerItems]
        layers.append(contentsOf: ancestorGroups.reversed().map(\.headerItems))
        layers.append(request.headers)
        return layers
    }

    /// 合并后的有效请求头（同名后者覆盖前者；disabled / 空 key 跳过；位置稳定）。
    ///
    /// 这里用的是**原始** key（`{{变量}}` 还没解析）：同名判断按去空白、不区分大小写比较；
    /// 解析后才发现同名的由 `RequestPreparer` 再次合并（后出现的赢）。
    public func effectiveHeaders(for request: APIRequest) -> [KeyValueItem] {
        RequestInheritance.mergeHeaders(headerLayers(for: request))
    }

    /// 有效认证：请求自己的 `auth` 不是 `.none` 就用它；否则由近及远找分组，再找集合；都没有 → `.none`。
    public func effectiveAuth(for request: APIRequest) -> APIAuthRef {
        if !request.auth.isNone { return request.auth }
        for group in ancestorGroups {
            if let auth = group.auth, !auth.isNone { return auth }
        }
        if let auth = collection.auth, !auth.isNone { return auth }
        return .none
    }

    /// 把继承的请求头 / 认证合并进请求，返回**发送用的有效请求**（值类型副本，不改原请求；不要把结果存回项目）。
    ///
    /// 请求自己的 `headers` / `auth` / `variables` 原样保留在结果里（请求头已按继承规则合并）。
    /// `RequestExecution.prepare` 在前置脚本**之前**调它，所以前置脚本看到的是合并后的请求（脚本可以改 / 删继承来的头）。
    public func applying(to request: APIRequest) -> APIRequest {
        var updated = request
        updated.headers = effectiveHeaders(for: request)
        updated.auth = effectiveAuth(for: request)
        return updated
    }

    /// 多层请求头按「低 → 高」合并：跳过 disabled / 空 key；同名（去空白、不区分大小写）后者覆盖前者，位置保持第一次出现的位置。
    public static func mergeHeaders(_ layers: [[KeyValueItem]]) -> [KeyValueItem] {
        var result: [KeyValueItem] = []
        for layer in layers {
            for item in layer where item.isUsable {
                let key = item.key.trimmingCharacters(in: .whitespaces)
                if let index = result.lastIndex(where: {
                    $0.key.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(key) == .orderedSame
                }) {
                    result[index] = item
                } else {
                    result.append(item)
                }
            }
        }
        return result
    }
}

extension CollectionGroup {
    /// 请求在集合树里的继承信息（祖先分组链 + 集合级默认值）；请求不在树里返回 nil。
    ///
    /// 纯函数、不碰磁盘：App 侧下一轮接线时拿它传给 `RequestExecution.prepare(..., inheritance:)` /
    /// `RequestPreparer.prepare(..., inheritance:)` / `RequestPreparer.diagnose(..., inheritance:)`。
    public func inheritance(forRequestID id: UUID) -> RequestInheritance? {
        RequestInheritance.resolve(in: self, requestID: id)
    }
}
