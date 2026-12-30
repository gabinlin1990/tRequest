import Foundation

/// Insomnia 导出文件（Kong / Insomnia 的 JSON 导出，`_type: "export"`，`__export_format` 3 / 4 / 5）导入结果。
///
/// 形状与 `PostmanImportResult` 保持一致（App 侧 `ImportPlan` 一次转换即可复用预览 / 确认 / 撤销流程）；
/// 映射取舍写在 `InsomniaImporter` 的文档注释里，测试逐条覆盖：
/// - **workspace → 集合**：每个 workspace 一个 `CollectionGroup`（名称取 `workspace.name`，重名自动追加「 2」…）；
///   整个文件没有 workspace 时，请求挂进默认集合「导入的 Insomnia」。
/// - **request_group → 分组**：按 `parentId` 递归嵌套；找不到父级（parentId 指向不认识的 id 或成环）的分组 / 请求
///   挂到根并 warning；嵌套超过 `maxNestingDepth` 层跳过并 warning。
/// - **request → APIRequest**：`{{ _.var }}` 变量语法转成 tRequest 的 `{{var}}`；Insomnia 的 `{% … %}` 模板标签
///   （引用其它响应 / 动态值等）不转换，原文保留 + warning。
/// - **认证**：沿用 Postman 导入的安全策略——值为 `{{变量}}` 占位符的 bearer / apikey 保留成请求头 / query 参数；
///   字面明文凭证不写入项目文件（warning 提示去凭证仓库配置）；basic / digest / oauth2 / … 不导入明文，只给 warning
///   （OAuth2 的非敏感配置摘要写进 warning，凭证本身要用户在凭证仓库建）。
/// - **环境**：`_type: "environment"` 的 `data` → `APIEnvironment.variables`；空的 base environment 跳过；
///   `isPrivate: true` 的整份跳过并 warning；键名疑似凭证（token / password / secret / api_key…）的值留空 + warning。
/// - **脚本**：纯 JS 的 `preRequestScript` / `afterResponseScript`（或 `events` 数组）照搬为前置 / 后置脚本；
///   含 `insomnia.` / `require(` / `module.exports` 等 Insomnia / Node 专属 API 的不导入，只给 warning。
/// - **未知 `_type`**（cookie_jar / api_spec / unit_test_suite / …）跳过，按类型汇总 warning。
/// - **ID 稳定**：与 Postman 导入一致，UUID 由种子字符串 SHA-256 派生，同一份导出重复解析得到同一组 ID。
public struct InsomniaImportResult: Equatable, Sendable {
    /// 导入的集合（每个 workspace 一个；没有可导入内容时为空）。
    public var collections: [CollectionGroup]
    /// 全部请求的平铺列表（与集合树一致，深度优先 / 文档顺序）。
    public var requests: [APIRequest]
    /// 由 environment 资源生成的环境（`data` 为空的 base environment 跳过）。
    public var environments: [APIEnvironment]
    /// 不致命的问题：跳过的资源 / 被跳过的认证 / 留空的敏感变量 / 被保留的模板标签 / 未导入的脚本等（已去重、有上限）。
    public var warnings: [String]
    /// 致命错误：超过 10 MB、坏 JSON、顶层不是对象、不是 Insomnia 导出（缺 `_type: "export"` 或 `resources`）、没有任何可导入内容。
    public var errors: [String]

    public init(
        collections: [CollectionGroup] = [],
        requests: [APIRequest] = [],
        environments: [APIEnvironment] = [],
        warnings: [String] = [],
        errors: [String] = []
    ) {
        self.collections = collections
        self.requests = requests
        self.environments = environments
        self.warnings = warnings
        self.errors = errors
    }

    /// 第一个导入的集合。
    public var collection: CollectionGroup? { collections.first }
    /// 解析成功：没有致命错误，且至少导入了一个集合或一个环境（只导环境、没有工作区的导出也允许）。
    public var isSuccess: Bool { errors.isEmpty && !(collections.isEmpty && environments.isEmpty) }
}
