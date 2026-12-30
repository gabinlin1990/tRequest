import Foundation

/// Postman Collection v2.1 导入结果。
///
/// 映射约定（设计取舍写在这里，测试逐条覆盖）：
/// - **文件夹 → 分组**：Postman 的 `item` 树里带 `item` 数组的节点映射为 `CollectionGroup`，
///   带 `request` 的叶子映射为 `APIRequest`；平铺列表另存 `requests`（文档顺序）。
/// - **集合级变量 `variable` → 环境**：生成一个名为「<集合名> 变量」的 `APIEnvironment`
///   （`variables` 里保留启停状态；`type: "secret"` 的值**不导入**，避免明文凭证写进项目文件，并给 warning）。
/// - **认证**：bearer / apiKey / basic 都**不写明文**；值为 `{{变量}}` 占位符的保留成请求头 / query 参数
///   （发给时由环境变量解析），字面明文只给 warning。`APIAuthRef` 只支持凭证仓库引用，不做猜测式映射。
/// - **脚本 `event`**：Postman 的 `pm.*` API 与 tRequest 的 JSBridge 不兼容，不启用；
///   原文注释后保留在 `preRequestScript` / `postResponseScript` 里，并给 warning。
/// - **ID 稳定**：集合 / 分组 / 请求 / 条目 / 环境的 UUID 都由「集合名 + 路径 + 名称」SHA-256 派生，
///   同一份 Postman JSON 重复导入得到同一组 ID。
public struct PostmanImportResult: Equatable, Sendable {
    /// 导入的集合（成功解析时 1 个；错误时为 0 个）。
    public var collections: [CollectionGroup]
    /// 全部请求的平铺列表（与集合树一致，文档顺序）。
    public var requests: [APIRequest]
    /// 由集合级变量生成的环境（没有变量时为空）。
    public var environments: [APIEnvironment]
    /// 集合级变量原样条目（含 disabled 的 enabled=false）。
    public var variables: [KeyValueItem]
    /// 不致命的问题：不支持的字段 / 被跳过的项 / 需手动配置的认证 / 被注释保留的脚本等（已去重、有上限）。
    public var warnings: [String]
    /// 致命错误：坏 JSON、顶层不是对象、不是 Postman 集合、不支持的 schema 版本。
    public var errors: [String]

    public init(
        collections: [CollectionGroup] = [],
        requests: [APIRequest] = [],
        environments: [APIEnvironment] = [],
        variables: [KeyValueItem] = [],
        warnings: [String] = [],
        errors: [String] = []
    ) {
        self.collections = collections
        self.requests = requests
        self.environments = environments
        self.variables = variables
        self.warnings = warnings
        self.errors = errors
    }

    /// 第一个导入的集合（正常只有 1 个）。
    public var collection: CollectionGroup? { collections.first }
    /// 解析成功：没有致命错误且有集合。
    public var isSuccess: Bool { errors.isEmpty && !collections.isEmpty }
}
