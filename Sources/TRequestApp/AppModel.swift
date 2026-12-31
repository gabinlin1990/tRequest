import SwiftUI
import AppKit
import TRequestCore

/// 侧栏一行（一条请求）。
struct SidebarRequest: Identifiable, Hashable {
    let id: UUID
    let name: String
    let method: HTTPMethod
    /// 所在分组路径（不在分组里为空）。
    let path: [String]
}

/// 侧栏里的一个分组节点（可嵌套）。
struct SidebarGroup: Identifiable, Hashable {
    let id: UUID
    let name: String
    let children: [SidebarNode]
}

/// 侧栏树的节点：请求或分组（分组按层级渲染，不再拍平）。
indirect enum SidebarNode: Identifiable, Hashable {
    case request(SidebarRequest)
    case group(SidebarGroup)

    var id: UUID {
        switch self {
        case .request(let request): return request.id
        case .group(let group): return group.id
        }
    }
}

/// 侧栏一组（一个集合）。
struct SidebarSection: Identifiable, Hashable {
    let id: UUID
    let title: String
    /// 展开后的全部请求（按树顺序）：选区排序、批量操作用它。
    let requests: [SidebarRequest]
    /// 树形结构（分组不拍平），侧栏按层级渲染。
    let nodes: [SidebarNode]
}

/// 请求继承到的认证摘要（请求自身 `auth` 为 `.none` 时显示在认证 tab 的小字）。
struct InheritedAuthSummary: Equatable {
    /// 来源层名字（集合名或分组名）。
    let sourceName: String
    /// true = 来自分组；false = 来自集合。
    let isGroup: Bool
    let auth: APIAuthRef
}

/// 「导入 cURL」的结果（导入窗口据此显示状态）。
enum CurlImportOutcome: Equatable {
    case imported(requestID: UUID, requestName: String, collectionName: String, warnings: [String])
    case failed([String])
}

/// 响应体文本区当前显示的一份状态（Raw/Text 原文或 Pretty 后的文本，只保留一份）。
///
/// 大文本（超过 `ResponseTextRenderPolicy.virtualizationThreshold`）不再把正文留在内存里：
/// `text` 为空、`displayFileURL` 指向响应缓存目录里的 UTF-8 显示文本临时文件（虚拟化视图按可见行
/// `pread` 读取）；小文本内联在 `text`。换状态 / 清空响应时 AppModel 删除显示文件。
struct ResponseTextViewState: Equatable {
    /// 小文本的内联正文；大文本（虚拟化）为空串（正文在 `displayFileURL`）。
    var text: String
    /// 当前显示的是否是 Pretty 格式化后的结果。
    var isPretty: Bool
    /// 是否因为超过 `bodyPreviewLimit` 只读/显示了前缀。
    var isTruncated: Bool
    /// 响应体完整字节数（footer 提示用）。
    var totalByteCount: Int
    /// 用户切到 Pretty，但响应声明 JSON 却解析失败（界面按原文显示并给提示）。
    var prettyFailed: Bool
    /// 显示文本的字符总数（内联和虚拟化都有效；空文本为 0）。
    var characterCount: Int
    /// 大文本虚拟化时显示文本的落盘文件（小文本为 nil）。
    var displayFileURL: URL?
    /// 是否走虚拟化（正文落盘、按可见行读）。
    var isVirtualized: Bool { displayFileURL != nil }

    init(
        text: String,
        isPretty: Bool,
        isTruncated: Bool,
        totalByteCount: Int,
        prettyFailed: Bool,
        characterCount: Int? = nil,
        displayFileURL: URL? = nil
    ) {
        self.text = text
        self.isPretty = isPretty
        self.isTruncated = isTruncated
        self.totalByteCount = totalByteCount
        self.prettyFailed = prettyFailed
        self.characterCount = characterCount ?? text.count
        self.displayFileURL = displayFileURL
    }
}

/// 响应体 JSON 树（「树状」显示模式）的加载状态。只有用户主动切「树状」才构建（默认 `.idle`，不解析）。
enum ResponseTreeState: Equatable {
    /// 还没请求构建（没切到树状 / 已切走 / 还没有响应）。
    case idle
    /// 后台读取 + 解析中。
    case loading
    /// 构建成功（`document.isLenient` = 走了宽松预处理）。
    case ready(JSONTreeDocument)
    /// 响应过大（原始字节 > `JSONTreeLimits.maxSourceBytes` 或文本超过字符上限）：不做树状解析。
    case tooLarge(byteCount: Int)
    /// 响应声明为 JSON 但不是合法 JSON（严格与宽松解析都失败）。
    case invalid(line: Int, column: Int, message: String)
}

/// 界面状态（全部在 MainActor 上）。所有错误只提示，不崩。
@MainActor
final class AppModel: ObservableObject {
    // MARK: - 界面语言（i18n）

    /// 当前界面语言设置（读 `UserDefaults.appLanguage`；由设置窗 `setAppLanguage` 改写）。
    /// `@Published`：语言一变，观察 AppModel 的 SwiftUI 视图（主窗 / 设置 / 各辅助窗）全部重算文案。
    @Published var appLanguage: AppLanguage = L10n.language
    /// 监听 `L10n.didChangeNotification`（UserDefaults / 测试 override 变化）的观察者。
    @MainActor private var languageObserver: NSObjectProtocol?

    // MARK: - 欢迎页 / 首次引导 / 最近项目（只在 App 层本机偏好里，不写项目目录）

    /// 本机偏好（最近项目 `recentProjects`、首次引导已读 `onboardingSeen`）；默认 `.standard`，单测注入独立 suite。
    let preferences: UserDefaults
    /// 最近打开的项目（新的在前，最多 `RecentProjectsStore.maxCount` 条；`preferences` 里 JSON）。
    @Published private(set) var recentProjects: [RecentProject] = []
    /// 入门引导 sheet 是否显示（启动时未看过自动弹一次；帮助菜单 / 欢迎页随时可再打开）。
    @Published var onboardingPresented = false
    /// 启动时只判断一次「要不要自动弹引导」。
    private var didEvaluateOnboarding = false

    // MARK: - 项目

    @Published var projectURL: URL?
    @Published var projectName: String = L10n.t("未打开项目", "No Project")
    @Published var collections: [CollectionGroup] = []
    @Published var sidebarSections: [SidebarSection] = []
    @Published var environments: [APIEnvironment] = []
    /// 当前环境 id（nil = 无环境）。切换后立即生效，并记到项目的 `.trequest/state.json`（不进 Git）。
    @Published var selectedEnvironmentID: UUID? {
        didSet {
            guard oldValue != selectedEnvironmentID else { return }
            scheduleVariableHintRefresh()
            guard !isApplyingProjectState else { return }
            persistSelectedEnvironment()
        }
    }

    /// 侧栏里被折叠起来的集合 / 分组（顶层集合和分组共用一套，都按 CollectionGroup id 记）。
    @Published var collapsedCollectionIDs: Set<UUID> = []

    /// 侧栏多选：选中的全部请求 id。
    /// 用户点击 / ⌘-click / Shift-click / ⌘A 由 SwiftUI 的 List(selection:) 直接写这里；
    /// 程序化设置请走 `applySelection(_:primary:)`。
    @Published var selectedRequestIDs: Set<UUID> = [] {
        didSet {
            guard !isApplyingSelection, oldValue != selectedRequestIDs else { return }
            // 选区变了：按 mac 列表习惯反推主项（最后点的那条）
            let ordered = sidebarSections.flatMap { $0.requests.map(\.id) }
            let resolved = RequestSelectionResolver.resolvePrimary(
                oldSelection: oldValue,
                newSelection: selectedRequestIDs,
                oldPrimary: primaryRequestID,
                orderedIDs: ordered
            )
            if resolved != primaryRequestID {
                primaryRequestID = resolved
            }
        }
    }

    /// 主选中项：编辑器里显示的那条（多个选中时也显示它）。
    /// 草稿只在主项变化时重新加载，多选集合变化不会冲掉正在编辑的草稿。
    @Published var primaryRequestID: UUID? {
        didSet {
            guard oldValue != primaryRequestID else { return }
            loadDraftFromSelection()
        }
    }

    /// 侧栏里正在行内改名的条目 id（请求 / 分组 / 集合共用；nil 表示没在改名）。
    @Published var editingSidebarID: UUID?

    /// 侧栏「删除集合… / 删除分组…」的确认弹窗内容（SidebarView 绑 `.alert` 展示；nil = 不显示）。
    /// 由 `performSidebarAction(.deleteCollection / .deleteGroup)` → `requestSidebarDeletion` 填上，
    /// 确认后 `confirmPendingSidebarDeletion()` 执行删除，取消 / 关闭清掉。
    @Published var pendingSidebarDeletion: SidebarDeleteConfirmation?

    // MARK: - 撤销 / 重做菜单状态

    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    @Published private(set) var undoMenuTitle = L10n.t("撤销", "Undo")
    @Published private(set) var redoMenuTitle = L10n.t("重做", "Redo")

    // MARK: - 草稿（当前编辑中的请求）

    @Published var draftID: UUID = UUID()
    @Published var draftName: String = L10n.t("新请求", "New Request")
    @Published var draftMethod: HTTPMethod = .get
    /// 请求模式：HTTP（普通请求）或 SSE（Server-Sent Events 事件流）。跟随草稿自动保存进请求模型。
    @Published var draftRequestMode: RequestMode = .http
    /// GraphQL 模式开关（与 `draftRequestMode` 互斥：true 时 `draftRequestMode` 恒为 `.http`）。
    /// 打开时 `draftRequest()` 带 `graphQL`（非 nil → 按 GraphQL over HTTP 发送，Core 忽略 `body`）；
    /// 关掉时写回 `request.graphQL = nil`。各模式自己的草稿缓冲（body / GraphQL 字段）切走不丢。
    @Published var draftGraphQLEnabled: Bool = false
    /// GraphQL query / mutation 文档文本（支持 `{{变量}}`）。
    @Published var draftGraphQLQuery: String = ""
    /// GraphQL variables 的 JSON 对象文本（空 / 空白 / `null` 发送时按 `{}`；支持 `{{变量}}`）。
    @Published var draftGraphQLVariables: String = ""
    /// GraphQL operationName（空 = 不发送 `operationName` 键）。
    @Published var draftGraphQLOperationName: String = ""
    /// 请求级超时覆盖（秒；nil = 用全局超时）；随草稿写回请求模型。
    @Published var draftTimeoutOverride: Double? = nil
    /// 请求级重定向策略覆盖（nil = 默认跟随）；随草稿写回请求模型。
    @Published var draftRedirectPolicyOverride: RedirectPolicyOverride? = nil
    @Published var draftURL: String = "https://httpbin.org/get"

    /// 主窗口宽度（pt）：由 `ProjectWindowAccessor` 在挂上窗口 / 缩放窗口时回调，
    /// 主工具栏据此自适应 URL 输入框宽度（`RequestToolbarLayout.adaptiveURLWidth`）。
    /// 0 = 还没拿到窗口宽度（首次布局前），工具栏按默认 ideal 宽排。
    @Published var windowWidth: CGFloat = 0
    @Published var draftQueryItems: [KeyValueItem] = []
    @Published var draftHeaders: [KeyValueItem] = []
    /// 请求级变量（多级变量作用域的最高层；条目可标 `isSecret`，真值只落本机 `.trequest/secrets.json`）。
    @Published var draftVariables: [KeyValueItem] = []
    @Published var draftBodyKind: DraftBodyKind = .none
    /// raw 请求体文本：JSON 与文本类型共用这一个编辑缓冲（两者互切不丢文字）。
    @Published var draftBodyText: String = ""
    /// 文本类型的 Content-Type（JSON 类型固定 application/json，不用这个字段）。
    @Published var draftTextContentType: String = RequestBody.defaultTextContentType
    /// form-urlencoded 的字段行（复用 KeyValueItem：启用 / 字段名 / 值）。
    @Published var draftFormItems: [KeyValueItem] = []
    /// multipart 的分片行（文本 / 文件）。
    @Published var draftMultipartParts: [DraftMultipartPart] = []
    /// binary 请求体的 base64 内容。
    /// 变化时算一次字节数缓存（`draftBinaryByteCount`）：视图只读缓存，不在 SwiftUI body 里
    /// 对整串 base64 `trim` + `Data(base64Encoded:)` 解密一遍（审计 Q4）。
    @Published var draftBinaryBase64: String = "" {
        didSet {
            guard oldValue != draftBinaryBase64 else { return }
            updateDraftBinaryByteCount()
        }
    }
    /// 当前二进制请求体的字节数（`draftBinaryBase64` 变化时算一次，视图直接读）。
    @Published private(set) var draftBinaryByteCount: Int = 0
    /// 二进制文件当前的文件名（只在本次会话展示用，不进模型）。
    @Published var draftBinaryFileName: String = ""
    /// 二进制请求体是项目文件引用但文件不可用（缺失 / 校验失败）时保留的原引用（`.binaryFile`）：
    /// 编辑时草稿缓冲里没有数据，保存时原样写回引用，不把请求体悄悄清成 none。
    @Published var draftBinaryFileRef: RequestBody?
    /// 读二进制文件时的内联错误（太大 / 读不了 / 空文件）。
    @Published var draftBinaryError: String?
    /// 是否正在后台读取二进制文件。
    @Published var draftBinaryLoading: Bool = false
    @Published var draftAuth: APIAuthRef = .none
    /// 前置脚本（JavaScript 源码；空串 = 没写）。
    @Published var draftPreRequestScript: String = ""
    /// 后置脚本（JavaScript 源码；空串 = 没写）。
    @Published var draftPostResponseScript: String = ""
    /// 声明式断言规则（顺序即执行顺序）。
    @Published var draftAssertions: [AssertionRule] = []
    /// 当前草稿请求保存的响应示例（`APIRequest.examples` 的草稿副本；增删改走 `applyCollectionChange`，可撤销 + 落盘）。
    @Published var draftExamples: [ResponseExample] = []
    /// 响应区「示例」里当前选中的示例 id（nil = 没选，展示时回退到第一条）。
    @Published var selectedResponseExampleID: UUID?

    /// 当前草稿是否对应项目里的某条已保存请求。
    @Published private(set) var draftIsPersisted: Bool = false

    // MARK: - 运行时上下文（脚本 context；`.trequest/state.json` 持久化，不进 Git）

    /// 跨请求运行时上下文变量：后置脚本 `context.set` 写入，下一个请求的脚本 / `{{变量}}` 都能用；
    /// 与选中环境一起存在项目 `.trequest/state.json`（不进 Git），重启后恢复。
    @Published private(set) var contextVariables: [String: String] = [:]

    // MARK: - 响应

    @Published var response: HTTPResponse? {
        didSet {
            guard response != oldValue else { return }
            // 只清派生缓存（不预计算）：分类 / 文本 / Pretty / GraphQL 解析都由视图按需触发。
            clearResponseDerivedState()
            if response == nil { responseIsGraphQL = false }
        }
    }
    /// 当前响应是否来自 GraphQL 请求（响应区据此显示 GraphQL 结果条）。
    @Published private(set) var responseIsGraphQL: Bool = false
    /// GraphQL 响应解析 + 展示模型缓存（`ensureGraphQLResponseParsed()` 按需算一次；换响应清空）。
    @Published private(set) var graphQLResponsePresentation: GraphQLResponsePresentation?
    /// GraphQL 解析缓存对应的响应体文件（同一响应只解析一次）。
    private var graphQLResponseForFile: URL?
    /// 响应体分类（Content-Type + 头 4 KB 嗅探；视图需要时由 `ensureResponseDisplayLoaded()` 按需算）。
    @Published private(set) var responseDisplay: ResponseBodyDisplay?
    /// 当前显示的一份响应文本（Raw/Text 原文或 Pretty 结果；同一时间只留一份）。
    @Published private(set) var responseTextView: ResponseTextViewState?
    /// 当前响应文本状态持有的落盘显示文件（`deinit` 兜底清理；正常换状态 / 清空时已在 `replaceResponseTextView` 删掉）。
    private var ownedDisplayFilePath: URL?
    /// 响应体 JSON 树的加载状态（「树状」显示模式专用；切到树状才懒解析，换响应 / 切回文本清空）。
    @Published private(set) var responseTreeState: ResponseTreeState = .idle
    /// GraphQL 响应的树以什么为根：`.data`（默认，data 内容作为树根，路径 `$...`）/ `.full`（整包响应，路径 `$.data...`）。
    /// 每次新响应（`clearResponseDerivedState`）回到 `.data`；`.data` 请求下响应没有非 null 的 data 时由
    /// `GraphQLResultTreeSource` 自动回退整包。只在树状模式的结果条上显示切换（`hasGraphQLResultData`）。
    @Published private(set) var graphQLTreeMode: GraphQLResultTreeMode = .data
    /// 单测可注入的树构建器（默认 `AppModel.buildResponseTree`；用来模拟慢解析 / 竞态）。
    var responseTreeBuilder: ((ResponseBody) -> ResponseTreeState)?
    /// 下载进度（`isSending` 时由进度回调驱动；完成 / 失败 / 取消清空）。
    @Published var downloadProgress: HTTPDownloadProgress?
    @Published var responseError: String?
    /// 最近一次发送「请求准备」阶段的告警（非法请求头被跳过、脱敏占位符被跳过等，来自 `RequestPreparation.warnings`）。
    /// 小字提示、不弹窗、不拦发送；开始新发送 / 换请求 / 取消时清空。
    @Published private(set) var preparationWarnings: [String] = []
    @Published var isSending: Bool = false
    /// 当前响应 / 最近一次发送的执行结果（脚本日志、脚本错误、断言结果、context 变更）；
    /// 开始新发送、切换请求、换项目、取消 / 网络失败时清掉（前置脚本中止发送时保留，用来展示脚本错误）。
    @Published private(set) var executionResult: ExecutionResult?

    /// 响应体分类缓存对应的响应体文件（换响应即失效）。
    private var responseDisplayForFile: URL?
    /// 树状态对应的响应体文件（换响应即失效）。
    private var responseTreeForFile: URL?
    /// 树构建代次：换响应 / 切回文本 / 再次加载都 +1，迟到的后台解析结果据此丢弃。
    private var responseTreeGeneration = 0
    /// 发送代次：每次开始 / 取消 / 结束 +1，迟到的进度回调据此丢弃（WebSocket 状态机在 AppModel+WebSocket.swift 也要读写）。
    var sendGeneration = 0

    // MARK: - SSE 事件流（`requestMode == .sse` 的请求）

    /// 当前 SSE 事件流的状态（nil = 当前不是 SSE 流）。非 nil 时响应区显示事件流视图（替代响应体 / 头 / 耗时 / 测试）。
    /// 完整事件流不落盘、不进历史；只保留最近若干条（`SSEEventBuffer` / `SSEModelLimits`）。
    @Published private(set) var sseStream: SSEStreamState?
    /// SSE 消费任务（停止 / 切换选中 / 换项目时取消）。
    private var sseTask: Task<Void, Never>?
    /// SSE 保留事件缓冲（最新状态同步到 `sseStream`）。
    private var sseBuffer = SSEEventBuffer(
        maxEvents: SSEModelLimits.maxRetainedEvents,
        maxDataBytes: SSEModelLimits.maxRetainedDataBytes
    )

    // MARK: - WebSocket（`requestMode == .websocket` 的请求；状态机 / 发送 / 历史在 AppModel+WebSocket.swift）

    /// 当前 WebSocket 连接的状态 + 消息时间线（nil = 当前不是 WebSocket）。非 nil 时响应区显示 WS 视图
    ///（替代 SSE / 常规响应 tab）。完整消息流不落盘、不进历史；只保留最近若干条（`WebSocketMessageBuffer`）。
    @Published var wsStream: WebSocketStreamState?
    /// WebSocket 消费任务（停止 / 切走 / 换项目 / 新发送时取消）。
    var wsTask: Task<Void, Never>?
    /// 当前 WebSocket 会话（Core `WebSocketSession` 或单测注入的 fake）。
    var wsSession: WebSocketSessionProtocol?
    /// 时间线缓冲（最近 500 条 / 文本 2 MB；超了丢最旧并计 `droppedCount`）。单测可预先换成小上限。
    var wsMessageBuffer = WebSocketMessageBuffer()
    /// WebSocket 客户端上限（发送 256 KB 等；默认 `WebSocketLimits.default`，单测可调）。
    var webSocketLimits = WebSocketLimits.default
    /// 单测注入：建 WebSocket 会话（默认 nil → 走 Core `WebSocketClient.connect`，用当前网络设置 / 会话配置 / Cookie Jar）。
    var webSocketConnector: ((RequestPreparation, TimeInterval, CookieJar?) throws -> WebSocketSessionProtocol)?

    // WebSocket 后置脚本 / 断言求值（每条入站文本消息跑一次；逻辑在 AppModel+WebSocket.swift）
    /// 求值队列的尾巴（串行：上一条消息的脚本跑完才跑下一条，结果按到达顺序挂回消息）。
    var wsEvaluationTail: Task<Void, Never>?
    /// 正在排队 / 执行的求值数（上限 `wsEvaluationLimits.maxPendingEvaluations`，超出的消息记跳过）。
    var wsEvaluationPendingCount = 0
    /// 求值代次：清空时间线 / 新连接 / 清空 WS 状态时 +1，迟到结果按代次丢弃（清空后消息 id 会复用）。
    var wsEvaluationEpoch = 0
    /// 本次连接求值用的有效请求（前置脚本应用后；`postResponseScript` / `assertions` 取自这里）。
    var wsEvaluationRequest: APIRequest?
    /// 跨消息累积的后置脚本变量（上一条消息脚本的 env / context 变更喂给下一条）。
    var wsEvaluationEnvironment: [String: String] = [:]
    var wsEvaluationContext: [String: String] = [:]
    var wsEvaluationCollectionVariables: [String: String] = [:]
    var wsEvaluationCredentialProvider: (@Sendable (String) -> String?)?
    var wsEvaluationHandshakeStatusCode = 101
    var wsEvaluationHandshakeHeaders: [String: String] = [:]
    var wsEvaluationStartedAt: Date?
    /// 求值结果存储上限（默认 `WSEvaluationLimits.default`；单测可调小）。
    var wsEvaluationLimits = WSEvaluationLimits.default

    // MARK: - 请求历史（`.trequest/history/history.json`，不进 Git）

    /// 当前项目的历史记录（时间倒序，新 → 旧）。只存请求快照 + 响应预览，不存完整响应体。
    @Published private(set) var historyEntries: [RequestHistoryEntry] = []

    /// 发请求用的 `URLSession` 配置（单测注入 URLProtocol stub 用；默认 ephemeral）。
    var urlSessionConfiguration: URLSessionConfiguration = .ephemeral

    /// 网络设置（代理 / 客户端证书 / TLS 选项）来源：默认读本机设置（`NetworkSettingsStore`：
    /// UserDefaults 非敏感项 + Keychain 密码）。每次发送开始时取一次；单测直接注入闭包，不碰真实 Keychain。
    var networkSettingsProvider: () -> NetworkSettings = { NetworkSettingsStore().load() }

    // MARK: - Cookie Jar（自动管理 Cookie；项目级持久化 `.trequest/cookies.json`，不进 Git）

    /// 「自动管理 Cookie」开关的 UserDefaults 键（默认 **true**）。设置窗口用 `@AppStorage` 读写同一个键。
    static let cookieJarEnabledKey = "cookieJarEnabled"
    /// 开关 / 偏好读写用的 UserDefaults（单测注入独立 suite，不碰真实偏好）。
    var cookieDefaults: UserDefaults = .standard
    /// 项目级 Cookie Jar（内存常驻；打开 / 换项目时从 `.trequest/cookies.json` 载入，写盘走 `saveCookieJar()`）。
    /// 没打开项目时 jar 只在内存里（不落盘）。
    let cookieJar = CookieJar()
    /// 当前 jar 里存着的条数（界面显示用：设置里的「清空 Cookie（N）」；含会话 cookie）。
    @Published private(set) var cookieCount: Int = 0
    /// Cookie 写盘失败只提示一次，下次写成功复位（不反复打断）。
    private var cookiePersistFailureAnnounced = false

    /// 「自动管理 Cookie」：开了（默认）→ 发送时把项目 jar 交给 HTTP / SSE / Runner（Core 负责带 `Cookie` 头、
    /// 存响应 `Set-Cookie`；**请求手写的 `Cookie` 头仍然优先**）；关掉 → 不传 jar，回到旧行为
    /// （`URLSession` ephemeral 自带的会话内 cookie，不跨请求、不落盘）。
    var cookieJarEnabled: Bool {
        get { cookieDefaults.object(forKey: Self.cookieJarEnabledKey) as? Bool ?? true }
        set { cookieDefaults.set(newValue, forKey: Self.cookieJarEnabledKey) }
    }

    /// 当前项目 jar 的落盘文件（`<项目>/.trequest/cookies.json`；没打开项目 → nil，jar 只在内存里）。
    var cookieJarFileURL: URL? {
        cookieJarFileURL(in: projectURL)
    }

    /// 给定项目目录的 jar 文件路径（nil → nil）。
    func cookieJarFileURL(in projectRoot: URL?) -> URL? {
        projectRoot?.appendingPathComponent(ProjectTemplates.Directory.local, isDirectory: true)
            .appendingPathComponent(ProjectTemplates.cookieJarFileName)
    }

    /// 发送路径用：开关开了给项目 jar，关掉给 nil（nil = 不自动管 Cookie）。
    func cookieJarForSending() -> CookieJar? {
        cookieJarEnabled ? cookieJar : nil
    }

    /// 把 jar 写回当前项目的 `.trequest/cookies.json`，并刷新 `cookieCount`（每次发送 / SSE / Runner 收尾、清空、
    /// 换项目前调）。没打开项目 → 不落盘（只更新计数）。写失败只在 `message` 里提示一次，不打断流程。
    func saveCookieJar() {
        cookieCount = cookieJar.count
        guard let url = cookieJarFileURL else { return }
        // 空 jar 且项目里还没有 cookies.json：不凭空建文件（没存过 cookie 的发送 / 批量运行不碰项目目录）。
        if cookieJar.count == 0, !FileManager.default.fileExists(atPath: url.path) { return }
        do {
            try cookieJar.save(to: url)
            cookiePersistFailureAnnounced = false
        } catch {
            if !cookiePersistFailureAnnounced {
                cookiePersistFailureAnnounced = true
                message = L10n.t("Cookie 写入失败：\(describe(error))", "Failed to write cookies: \(describe(error))")
            }
        }
    }

    /// 换项目时载入该项目的 jar（文件不存在 / 坏文件 → 空 jar，`CookieJar.load` 已容错）。
    private func loadCookieJar(for projectRoot: URL?) {
        if let url = cookieJarFileURL(in: projectRoot) {
            cookieJar.load(from: url)
        } else {
            cookieJar.removeAll()
        }
        cookieCount = cookieJar.count
        cookiePersistFailureAnnounced = false
    }

    /// 清空当前项目的全部 Cookie（内存 jar + `.trequest/cookies.json`）；返回清掉多少条。
    /// 破坏性小、不做撤销；设置里的按钮先弹确认再调这里。
    @discardableResult
    func clearCookies() -> Int {
        let removed = cookieJar.count
        cookieJar.removeAll()
        saveCookieJar()
        cookieCount = 0
        message = removed > 0
            ? L10n.t("已清空 \(removed) 条 Cookie", "Cleared \(removed) cookie(s)")
            : L10n.t("Cookie 已经是空的", "The cookie jar is already empty")
        return removed
    }

    // MARK: - 凭证（用户级加密仓库 + 项目 credentials/refs.json）

    /// 本项目 `credentials/refs.json` 里的凭证引用（只有元数据；绝无明文）。
    @Published private(set) var credentialRefs: [CredentialRef] = []
    /// 本机凭证仓库里的凭证元数据（名字 / 类型 / 上次更新；无明文）。
    @Published private(set) var credentialSummaries: [CredentialSummary] = []
    /// 读取凭证仓库时的告警（坏文件 / 跳过条目等）。
    @Published private(set) var credentialWarnings: [String] = []
    /// 「新建凭证」请求令牌：每次 +1，已打开的凭证管理窗口据此切到新建草稿。
    @Published var newCredentialRequestToken: Int = 0

    /// 凭证仓库目录（默认 `~/Library/Application Support/tRequest/vault`）。
    /// 单测在读写凭证之前用 `configureCredentialVault` 换成临时目录 + 内存主密钥（绝不碰真实 Keychain）。
    private var credentialVaultDirectory: URL = CredentialVault.defaultDirectoryURL
    /// 主密钥来源（默认系统钥匙串；真实 Keychain 只编译验证，单测一律注入 `InMemoryMasterKeyProvider`）。
    private var credentialMasterKeyProvider: MasterKeyProviding = KeychainMasterKeyProvider()
    /// OAuth2 / 自定义 HTTP 凭证端点的 HTTP 传输（默认 URLSession；单测注入假响应，不发真实网络）。
    var credentialHTTPTransport: CredentialHTTPTransport = CredentialHTTP.urlSessionTransport(timeout: 15)
    /// OAuth2 系统登录回调（默认 `OAuth2Authorizer` 起 `ASWebAuthenticationSession`；单测注入假回调，不启 GUI）。
    var oauth2AuthorizeHandler: ((URL, String) async throws -> URL)?
    /// 凭证过期判断 / 刷新用的时钟（单测可固定）。
    var credentialClock: @Sendable () -> Date = { Date() }

    /// 历史最多保留条数（给界面文案用）。
    var historyLimit: Int { historyStore?.limit ?? RequestHistoryStore.defaultLimit }

    // MARK: - 提示

    @Published var message: String?
    @Published var warnings: [String] = []

    // MARK: - OpenAPI / Postman 导入导出（实现在 AppModel+ImportExport.swift）

    /// 导入预览 sheet 的当前计划（nil = 不显示）。
    @Published var importPlan: ImportPlan?
    /// 导出 OpenAPI sheet 的当前状态（nil = 不显示）。
    @Published var exportSheet: OpenAPIExportSheetState?

    // MARK: - 批量运行（Collection Runner；实现在 AppModel+Runner.swift）

    /// 批量运行状态机：idle / running(进度) / finished(报告) / cancelled(报告) / failed(说明)。
    @Published var runnerState: RunnerRunState = .idle
    /// 运行中的进度快照（done / total / 最近完成项名字；运行结束清空）。
    @Published var runnerProgress: RunnerProgressSnapshot?
    /// 最近一次批量运行报告（只在本次会话内存里，不写项目文件；取消的报告也在）。
    @Published var runnerReport: RunnerReport?
    /// 报告表格里选中的行（= `RunnerItemResult.index`，报告里的固定位置）。
    @Published var runnerSelectedItemID: Int?
    /// 配置草稿：选中的集合（nil = 未选）。变更即写进 `.trequest/state.json`（`RunnerDraftState`）。
    @Published var runnerSelectedCollectionID: UUID? {
        didSet {
            guard oldValue != runnerSelectedCollectionID else { return }
            persistRunnerDraftIfReady()
        }
    }
    /// 配置草稿：勾选的请求 id（执行时按集合树顺序展开，SSE 请求由 Core 记跳过）。
    @Published var runnerSelectedRequestIDs: Set<UUID> = [] {
        didSet {
            guard oldValue != runnerSelectedRequestIDs else { return }
            persistRunnerDraftIfReady()
        }
    }
    /// 配置草稿：运行用环境 id（nil = 无环境；首次打开面板沿用当前选中环境）。
    @Published var runnerEnvironmentID: UUID? {
        didSet {
            guard oldValue != runnerEnvironmentID else { return }
            persistRunnerDraftIfReady()
        }
    }
    /// 配置草稿：并发数（1...32，默认 4）。
    @Published var runnerConcurrency: Int = RunnerConfiguration.defaultConcurrency {
        didSet {
            guard oldValue != runnerConcurrency else { return }
            persistRunnerDraftIfReady()
        }
    }
    /// 配置草稿：某一项失败后不再开始新项。
    @Published var runnerStopOnFirstFailure: Bool = false {
        didSet {
            guard oldValue != runnerStopOnFirstFailure else { return }
            persistRunnerDraftIfReady()
        }
    }
    /// 配置草稿：数据源（nil = 单次迭代）。
    @Published var runnerDataSource: RunnerDataSource?
    /// 数据源文件名（界面显示用）。
    @Published var runnerDataSourceFileName: String?
    /// 数据源类型（CSV / JSON）。
    @Published var runnerDataSourceKind: RunnerDataSourceKind?
    /// 数据源加载错误（内联显示；非 nil 时不允许开始运行）。
    @Published var runnerDataSourceError: String?
    /// 批量运行面板的状态条消息（导出结果 / 数据源载入结果等）。
    @Published var runnerStatusMessage: String?
    /// 是否已请求停止（运行中；取消生效前显示「正在停止…」）。
    @Published var runnerCancelRequested: Bool = false

    /// 配置草稿是否已初始化（首次打开面板时用当前选区 / 环境预填）。实现在 AppModel+Runner.swift。
    var runnerDraftInitialized = false
    /// 当前批量运行任务（运行中才非 nil）。
    var runnerTask: Task<Void, Never>?
    /// 批量运行代次：每次开始 +1；迟到的进度 / 结果回调据此丢弃。
    var runnerGeneration = 0

    // MARK: - 本地版本历史（`.trequest/versions/`；逻辑在 AppModel+VersionHistory.swift，界面在 VersionHistoryViews.swift）

    /// 当前项目的版本历史存储（没打开项目为 nil；换项目时重建）。
    var versionStore: VersionHistoryStore?
    /// 版本历史策略（单测可缩小上限；默认 `VersionHistoryPolicy.default`）。
    var versionHistoryPolicy: VersionHistoryPolicy = .default
    /// 可注入时钟（单测控制自动保存合并窗口 / 保留年龄；默认 `Date.init`）。
    var versionHistoryClock: () -> Date = Date.init
    /// 自动保存类快照（`coalescable`）走后台串行队列，不阻塞主线程（扫盘 + sha256 + 写 blob）。
    /// 显式动作（打开项目 / 保存 / 删除前 / 撤销 / 恢复 …）仍在主线程同步抓，结果马上可用；
    /// 单测想同步断言自动保存快照时把它设 false。
    var versionSnapshotCapturesInBackground = true
    /// 当前项目的快照总数（侧栏「版本历史」条 / 窗口统计用；捕获后轻量刷新）。
    @Published var versionSnapshotCount = 0
    /// 最近一次快照时间（同上）。
    @Published var versionLatestSnapshotAt: Date?
    /// 每次快照库变化 +1（打开中的版本历史窗口据此刷新列表 / 统计）。
    @Published var versionRevision = 0

    // MARK: - 内部

    private(set) var store: ProjectStore?
    private var historyStore: RequestHistoryStore?
    private var sendTask: Task<Void, Never>?
    private var autosaveTask: Task<Void, Never>?
    /// 变量提示的 0.3 秒防抖任务（Q2：不在 SwiftUI body 里逐键重算）。
    private var variableHintTask: Task<Void, Never>?
    /// 程序化改选区时跳过「按选区变化猜主项」的启发式。
    private var isApplyingSelection = false
    /// 载入项目 / 恢复本地状态期间改 `selectedEnvironmentID` 不回写磁盘。
    /// 载入项目 / 恢复本地状态期间为 true：`selectedEnvironmentID` / 批量运行草稿的 didSet 不回写磁盘。
    var isApplyingProjectState = false
    /// 环境变量编辑的防抖保存：攒着待写的环境 id，0.5 秒后一起落盘。
    private var pendingEnvironmentSaveIDs: Set<UUID> = []
    private var environmentSaveTask: Task<Void, Never>?

    /// 集合级快照式撤销：只做纯逻辑，写盘/刷新界面走 `restore(_:)`。
    private lazy var history: WorkspaceUndoHistory = WorkspaceUndoHistory(
        current: { [weak self] in
            guard let self else { return WorkspaceSnapshot(collections: []) }
            return WorkspaceSnapshot(
                collections: self.collections,
                selectedRequestIDs: self.selectedRequestIDs,
                primaryRequestID: self.primaryRequestID
            )
        },
        restore: { [weak self] snapshot in
            self?.restore(snapshot)
        }
    )

    /// 响应体展示上限（字符）：超过就只显示前这么多字符（约 200 KB），完整响应可另存为。
    /// 和 `ResponseBodyDisplay.defaultCharacterLimit` 保持一致；Pretty 只对显示出来的这段做。
    static let bodyPreviewLimit = ResponseBodyDisplay.defaultCharacterLimit

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        recentProjects = RecentProjectsStore.load(from: preferences)
        installLanguageObserver()
        // 开发 / 自动化用：环境变量 TREQUEST_PROJECT_PATH 指到一个项目目录时，启动即打开它
        //（目录里没有 project.json 就新建一个）。不设这个变量时行为和以前一样。
        if let path = ProcessInfo.processInfo.environment["TREQUEST_PROJECT_PATH"], !path.isEmpty {
            openOrCreateProject(at: URL(fileURLWithPath: path))
        }
    }

    deinit {
        if let languageObserver {
            NotificationCenter.default.removeObserver(languageObserver)
        }
        if let displayFileURL = ownedDisplayFilePath {
            try? FileManager.default.removeItem(at: displayFileURL)
        }
    }

    // MARK: - 界面语言切换

    /// 设置窗改语言：写 UserDefaults + 发通知（值真的变了才发）→ 刷新本模型的文案状态。
    func setAppLanguage(_ language: AppLanguage) {
        L10n.language = language
        syncLanguageState()
    }

    /// 挂上 `L10n.didChangeNotification`：不管语言是从设置窗还是外部（UserDefaults / 测试 override）变的，
    /// 本模型的 `appLanguage` 与存下来的文案（未打开项目标题 / 撤销重做菜单标题）都跟着刷新。
    private func installLanguageObserver() {
        appLanguage = L10n.language
        languageObserver = NotificationCenter.default.addObserver(
            forName: L10n.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.syncLanguageState() }
            } else {
                Task { @MainActor in self?.syncLanguageState() }
            }
        }
    }

    /// 文案语言变化后的状态同步（幂等）：`appLanguage`、未打开项目时的占位标题、撤销 / 重做菜单标题。
    /// 已存下的普通状态消息（`message`）按当时语言生成，不重写——切语言后重开或再操作会刷新。
    func syncLanguageState() {
        let current = L10n.language
        if appLanguage != current { appLanguage = current }
        if projectURL == nil, projectName != L10n.t("未打开项目", "No Project") {
            projectName = L10n.t("未打开项目", "No Project")
        }
        refreshUndoState()
    }

    /// `settings-helper` 子进程改了偏好（`settingsChanged(keys:)`）后主进程调用：
    /// - 语言键 → 清 `L10n` 生效语言缓存 + 发通知（`appLanguage` / 占位标题 / 撤销菜单标题跟着重算）；
    /// - 任何键 → `externalSettingsRevision` +1，让观察本模型的视图重新求值（重读 `@AppStorage` 里的
    ///   超时 / 字号 / 行号 / Cookie 开关等 —— 跨进程改的 UserDefaults 值）。
    @Published private(set) var externalSettingsRevision: Int = 0

    func applyExternalSettingsChange(keys: [String]) {
        let effects = SettingsHelperChangeEffects.effects(for: keys)
        if effects.reloadLanguage {
            L10n.externalChangeNotification()
        }
        externalSettingsRevision += 1
    }

    /// 打开已有项目；目录还是空的就新建（不弹面板）。
    func openOrCreateProject(at url: URL) {
        do {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("project.json").path) {
                apply(store: try ProjectStore.loadProject(at: url))
            } else {
                apply(store: try ProjectStore.createProject(at: url, name: url.lastPathComponent, initGit: false))
            }
        } catch {
            message = L10n.t("打开项目失败：\(describe(error))", "Failed to open project: \(describe(error))")
        }
    }

    // MARK: - 项目操作

    /// 新建项目（NSSavePanel 选目录）。
    func createProject() {
        let panel = NSSavePanel()
        panel.title = L10n.t("新建 tRequest 项目", "New tRequest Project")
        panel.message = L10n.t("选择新项目的文件夹位置与名称", "Choose the folder and name for the new project")
        panel.nameFieldStringValue = "tRequestProject"
        panel.canCreateDirectories = true
        panel.prompt = L10n.t("创建", "Create")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let store = try ProjectStore.createProject(at: url, name: url.lastPathComponent, initGit: true)
            apply(store: store)
            message = L10n.t("已创建项目：\(url.path)", "Created project: \(url.path)")
        } catch {
            message = L10n.t("创建项目失败：\(describe(error))", "Failed to create project: \(describe(error))")
        }
    }

    /// 打开已有项目（NSOpenPanel 选目录）。
    func openProject() {
        let panel = NSOpenPanel()
        panel.title = L10n.t("打开 tRequest 项目", "Open tRequest Project")
        panel.message = L10n.t("选择包含 project.json 的项目目录", "Choose the project folder that contains project.json")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = L10n.t("打开", "Open")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let store = try ProjectStore.loadProject(at: url)
            apply(store: store)
            message = L10n.t("已打开项目：\(url.path)", "Opened project: \(url.path)")
        } catch {
            message = L10n.t("打开项目失败：\(describe(error))", "Failed to open project: \(describe(error))")
        }
    }

    func apply(store incoming: ProjectStore, captureVersion: Bool = true) {
        // 换项目前先把上一个项目还没落盘的环境变量改动写掉（写到旧 store）。
        flushEnvironmentSaves()
        // 换项目前把旧项目的 Cookie Jar 落盘（写到旧项目的 `.trequest/cookies.json`），后面再载入新项目的。
        saveCookieJar()

        // 从这里到「恢复本地状态」结束之前不改磁盘（`isApplyingProjectState`）：
        // 下面的清理会把 @Published 属性设回默认值，它们的 didSet 不能把旧 / 新项目的 state.json 写乱。
        isApplyingProjectState = true
        // 换项目：在途请求直接作废（Q9：旧响应不写进新项目的界面）。
        abortInFlightSend()
        // 换项目：批量运行状态 / 报告 / 配置草稿一起清掉（旧项目的报告不能挂在新项目上）。
        resetRunnerForProjectChange()
        // 换项目：版本历史状态先清空（新项目的存储与快照数在下面绑定 / 捕获后刷新）。
        resetVersionHistoryForProjectChange()
        var working = incoming
        projectURL = incoming.rootURL
        warnings = []
        response = nil
        responseError = nil
        executionResult = nil
        preparationWarnings = []

        var meta: ProjectMeta?
        do {
            meta = try working.loadMeta()
        } catch {
            message = L10n.t("读取 project.json 失败：\(describe(error))", "Failed to read project.json: \(describe(error))")
        }
        projectName = meta?.name ?? incoming.rootURL.lastPathComponent

        // 单父树容错：磁盘上的集合可能出现重复 id（同一集合文件复制 / Git 合并 / 早期版本写坏 / 导入撞 id）。
        // 加载时归一（重复的集合 / 分组 / 请求只保留第一处），否则侧栏会把同一条请求显示多处。
        let loadedCollections = working.listCollections()
        let sanitizedCollections = CollectionGroup.dedupedCollections(loadedCollections)
        let repairedOnLoad = sanitizedCollections != loadedCollections
        collections = sanitizedCollections
        environments = working.listEnvironments()
        warnings = working.warnings
        // 归一提示留到 warnings 最终定型后再追加（下面 reload 凭证引用时还会再赋一次 working.warnings）
        let integrityNote: String? = repairedOnLoad
            ? L10n.t(
                "发现重复的集合 / 分组 / 请求条目（同一请求只能属于一个位置），已只保留第一次出现的那处。",
                "Found duplicate collection / group / request entries (a request can only belong to one place); only the first occurrence of each was kept."
            )
            : nil
        self.store = working
        // Cookie Jar（`.trequest/cookies.json`，不进 Git）：换项目重新载入；缺文件 / 坏文件回退空 jar。
        loadCookieJar(for: incoming.rootURL)
        // 请求历史（`.trequest/history/`，不进 Git）：换项目重新载入；坏文件回退空列表。
        historyStore = RequestHistoryStore(projectRootURL: incoming.rootURL)
        historyEntries = historyStore?.load() ?? []
        // 凭证引用（`credentials/refs.json`，只有元数据）+ 本机凭证仓库元数据（不解密、不碰主密钥）。
        credentialRefs = working.loadCredentialRefs()
        warnings = working.warnings
        if let integrityNote, !warnings.contains(integrityNote) {
            warnings.append(integrityNote)
        }
        refreshCredentialState()
        // 恢复上次选中的环境 + 运行时上下文 + 批量运行配置草稿（`.trequest/state.json`，不进 Git）。
        // 存着的环境 / 集合 / 请求已不在 → 当作没存；没记录 → 无环境 / 无草稿。
        let localState = working.loadLocalState()
        selectedEnvironmentID = EnvironmentEditing.restoredSelection(storedID: localState.selectedEnvironmentID, in: environments)
        contextVariables = localState.contextVariables
        restoreRunnerDraft(localState.runnerDraft)
        isApplyingProjectState = false

        // 换项目：清掉撤销栈、折叠状态、行内改名。
        history.removeAllActions()
        refreshUndoState()
        collapsedCollectionIDs = []
        editingSidebarID = nil

        rebuildSidebar()

        if let first = sidebarSections.first?.requests.first {
            applySelection([first.id], primary: first.id)
        } else {
            applySelection([], primary: nil)
        }

        // 最近项目：成功打开 / 新建后记一项（同一路径去重置顶，最多 5 条；只写本机偏好）。
        recordRecentProject(path: incoming.rootURL.path, name: projectName)

        // 本地版本历史：绑定新项目的存储并（内容有变化时）抓一条「打开项目」快照。
        // 从版本快照恢复触发的重载传 captureVersion: false（调用方恢复完再抓「恢复」）。
        bindVersionHistory(for: incoming.rootURL)
        if captureVersion {
            _ = captureVersionSnapshot(action: L10n.t("打开项目", "Open Project"))
        }
    }

    // MARK: - 欢迎页 / 首次引导 / 最近项目

    /// 启动装配时调一次（主窗口 `onAppear`）：没看过入门引导就自动弹一次（之后不再自动弹）。
    /// `--self-test` 与 CLI 子命令在 `TRequestLauncher` 入口就退出、不建窗口，走不到这里。
    func presentOnboardingIfNeeded() {
        guard !didEvaluateOnboarding else { return }
        didEvaluateOnboarding = true
        let seen = preferences.bool(forKey: OnboardingPolicy.seenDefaultsKey)
        guard OnboardingPolicy.shouldPresentOnLaunch(seen: seen) else { return }
        onboardingPresented = true
    }

    /// 帮助菜单 / 欢迎页链接：再次打开入门引导（不重置已读标记）。
    func showOnboarding() {
        didEvaluateOnboarding = true
        onboardingPresented = true
    }

    /// 关掉入门引导；`markSeen`（默认 true）同时记下「已看过」，以后不再自动弹。
    func dismissOnboarding(markSeen: Bool = true) {
        onboardingPresented = false
        if markSeen {
            preferences.set(true, forKey: OnboardingPolicy.seenDefaultsKey)
        }
    }

    /// 打开最近项目列表里的一项：只打开仍然有效的项目（失效路径不新建项目，只提示）。
    func openRecentProject(_ project: RecentProject) {
        guard RecentProjectsStore.isProjectDirectory(atPath: project.path) else {
            message = L10n.t("最近项目已不存在：\(project.path)", "Recent project no longer exists: \(project.path)")
            return
        }
        openOrCreateProject(at: project.url)
    }

    /// 从最近项目列表移除一项（含失效路径）。
    func removeRecentProject(path: String) {
        recentProjects = RecentProjectsStore.remove(path: path, in: preferences)
    }

    /// 清空最近项目列表。
    func clearRecentProjects() {
        RecentProjectsStore.clear(in: preferences)
        recentProjects = []
    }

    /// 成功打开 / 新建项目后记入最近项目（去重置顶，截到 5 条）。
    private func recordRecentProject(path: String, name: String) {
        recentProjects = RecentProjectsStore.record(path: path, name: name, in: preferences)
    }

    // MARK: - 请求操作

    /// 新建请求（放进第一个集合；没有集合就建一个"默认集合"）。
    func newRequest() {
        guard store != nil else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return
        }
        flushDraftQuietly()
        let request = APIRequest(name: L10n.t("新请求", "New Request"), method: .get, url: "https://httpbin.org/get")
        let ok = applyCollectionChange(named: L10n.t("新建请求", "New Request")) { collections in
            if collections.isEmpty {
                collections.append(CollectionGroup(name: L10n.t("默认集合", "Default Collection")))
            }
            collections[0].items.append(.request(request))
            return true
        }
        guard ok else { return }
        if let firstCollectionID = collections.first?.id {
            collapsedCollectionIDs.remove(firstCollectionID)
        }
        applySelection([request.id], primary: request.id)
        message = L10n.t("已新建请求「\(request.name)」", "Created request “\(request.name)”")
    }

    /// 在指定集合（`groupID != nil` 时在该分组末尾）新建请求并选中它；成功返回新请求 id。
    /// 侧栏集合 / 分组标题上的「+」按钮、请求行 ⋯ 菜单、侧栏顶部「新建请求」都走这里。
    @discardableResult
    func newRequest(inCollection collectionID: UUID, groupID: UUID? = nil) -> UUID? {
        guard store != nil else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return nil
        }
        guard collections.contains(where: { $0.id == collectionID }) else { return nil }
        flushDraftQuietly()
        let request = APIRequest(name: L10n.t("新请求", "New Request"), method: .get, url: "https://httpbin.org/get")
        let ok = applyCollectionChange(named: L10n.t("新建请求", "New Request")) { collections in
            guard let index = collections.firstIndex(where: { $0.id == collectionID }) else { return false }
            return collections[index].appendRequest(request, toGroup: groupID)
        }
        guard ok else { return nil }
        collapsedCollectionIDs.remove(collectionID)
        if let groupID { collapsedCollectionIDs.remove(groupID) }
        applySelection([request.id], primary: request.id)
        message = L10n.t("已新建请求「\(request.name)」", "Created request “\(request.name)”")
        return request.id
    }

    /// 在指定集合（或它下面的某个分组）里新建一个空分组，并让新分组立即进入行内改名；成功返回新分组 id。
    /// 名字重名时自动编号（「新建分组 2」…，Core `uniqueGroupName` 处理）。
    @discardableResult
    func newGroup(inCollection collectionID: UUID, parentGroupID: UUID? = nil) -> UUID? {
        guard store != nil else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return nil
        }
        guard collections.contains(where: { $0.id == collectionID }) else { return nil }
        flushDraftQuietly()
        var created: CollectionGroup?
        let ok = applyCollectionChange(named: L10n.t("新建分组", "New Group")) { collections in
            guard let index = collections.firstIndex(where: { $0.id == collectionID }) else { return false }
            let name = collections[index].uniqueGroupName(base: L10n.t("新建分组", "New Group"))
            let group = CollectionGroup(name: name)
            guard collections[index].appendGroup(group, toGroup: parentGroupID) else { return false }
            created = group
            return true
        }
        guard ok, let created else { return nil }
        collapsedCollectionIDs.remove(collectionID)
        if let parentGroupID { collapsedCollectionIDs.remove(parentGroupID) }
        editingSidebarID = created.id
        message = L10n.t("已新建分组「\(created.name)」", "Created group “\(created.name)”")
        return created.id
    }

    /// 「文件 → 新建分组」：有选中请求就用所选请求建分组（包住它们，和右键「新建分组…」一致）；
    /// 没有选中就在第一个集合里新建空分组（没有集合时先建「默认集合」）。
    @discardableResult
    func newGroupFromSelectionOrFirstCollection() -> UUID? {
        guard store != nil else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return nil
        }
        if !selectedRequestIDs.isEmpty, let groupID = groupRequests(ids: selectedRequestIDs) {
            editingSidebarID = groupID
            return groupID
        }
        if let first = collections.first?.id {
            return newGroup(inCollection: first)
        }
        guard let collectionID = newCollection(name: L10n.t("默认集合", "Default Collection")) else { return nil }
        return newGroup(inCollection: collectionID)
    }

    /// 新建一个空集合（名字「新集合」，重名自动编号；可 ⌘Z 撤销）；成功返回新集合 id。
    @discardableResult
    func newCollection(name: String? = nil) -> UUID? {
        guard store != nil else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return nil
        }
        flushDraftQuietly()
        let base = name ?? L10n.t("新集合", "New Collection")
        var created: CollectionGroup?
        let ok = applyCollectionChange(named: L10n.t("新建集合", "New Collection")) { collections in
            let finalName = Self.uniqueName(base: base, taken: collections.map(\.name))
            let collection = CollectionGroup(name: finalName)
            created = collection
            collections.append(collection)
            return true
        }
        guard ok, let created else { return nil }
        collapsedCollectionIDs.remove(created.id)
        message = L10n.t("已新建集合「\(created.name)」", "Created collection “\(created.name)”")
        return created.id
    }

    /// 在 `taken` 里挑一个不重复的名字：`base` 没被占用就用它，否则追加「 2」「 3」…。
    static func uniqueName(base: String, taken: [String]) -> String {
        let stem = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let usable = stem.isEmpty ? "Collection" : stem
        let used = Set(taken)
        if !used.contains(usable) { return usable }
        var suffix = 2
        while used.contains("\(usable) \(suffix)") { suffix += 1 }
        return "\(usable) \(suffix)"
    }

    /// 把草稿写回集合树并落盘；成功返回 true。`announce` 控制是否更新提示文案。
    @discardableResult
    func persistDraft(announce: Bool) -> Bool {
        guard let store else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return false
        }
        guard draftIsPersisted else {
            message = L10n.t("当前没有选中已保存的请求", "No saved request is selected")
            return false
        }
        if draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            message = L10n.t("请求名不能为空", "Request name cannot be empty")
            return false
        }
        let request = draftRequest()
        var updated = collections
        var touched = false
        for index in updated.indices {
            guard updated[index].updateRequest(request) else { continue }
            do {
                try store.save(collection: updated[index])
            } catch {
                message = L10n.t("保存失败：\(describe(error))", "Failed to save: \(describe(error))")
                return false
            }
            touched = true
        }
        guard touched else {
            message = L10n.t("当前请求不在任何集合里，未能保存", "This request is not in any collection, so it could not be saved")
            return false
        }
        collections = updated
        rebuildSidebar()
        if announce { message = L10n.t("已保存「\(request.name)」", "Saved “\(request.name)”") }
        // 版本历史：显式保存（⌘S）立即新建一条；自动保存（0.6 秒防抖）走可合并标记（2 分钟内合并进最近一条）。
        if announce {
            _ = captureVersionSnapshot(action: L10n.t("保存请求", "Save Request"))
        } else {
            _ = captureVersionSnapshot(action: L10n.t("自动保存", "Autosave"), coalescable: true)
        }
        return true
    }

    /// 菜单里的「保存请求」（⌘S）。界面不放保存按钮：草稿改动会自动保存。
    func saveDraft() {
        persistDraft(announce: true)
    }

    /// 草稿字段改动后调用：停 0.6 秒再落盘（自动保存）。
    func scheduleAutosave() {
        guard draftIsPersisted, store != nil else { return }
        autosaveTask?.cancel()
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.draftIsPersisted, self.store != nil else { return }
            guard !self.draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            self.persistDraft(announce: false)
        }
    }

    /// 把还没落盘的草稿改动先写回集合树（静默），让接下来的撤销快照包含最新编辑。
    func flushDraftQuietly() {
        guard store != nil, draftIsPersisted else { return }
        guard !draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let existing = request(withID: draftID), existing != draftRequest() else { return }
        _ = persistDraft(announce: false)
    }

    /// 发送当前草稿：先用当前环境把 `{{变量}}` 解析成最终请求（未定义变量保持原样、由请求区的提示条提示），再发出去。
    ///
    /// 按草稿的 `draftRequestMode` 分流：`.http` 走普通请求（`startSend`），`.sse` 走事件流（`startSSE`）。
    /// 双发策略：`isSending` 期间**禁止并发发送**（这里直接忽略；要重发先 `cancel()` / `stopSSE()`）。
    func send() {
        guard !isSending else { return }
        dispatchSend(request: draftRequest(), environment: selectedEnvironment, persistDraftAfterSuccess: true)
    }

    /// 按请求模式分流：`.http` → `startSend`；`.sse` → `startSSE`（SSE 流进行中也算 `isSending`）。
    private func dispatchSend(request: APIRequest, environment: APIEnvironment?, persistDraftAfterSuccess: Bool) {
        // GraphQL 优先（Core 约定 `graphQL != nil > requestMode`）：走普通 HTTP 发送路径（RequestPreparer 编码 body）。
        if request.isGraphQL {
            startSend(request: request, environment: environment, persistDraftAfterSuccess: persistDraftAfterSuccess)
            return
        }
        switch request.requestMode {
        case .http:
            startSend(request: request, environment: environment, persistDraftAfterSuccess: persistDraftAfterSuccess)
        case .sse:
            startSSE(request: request, environment: environment, persistDraftAfterSuccess: persistDraftAfterSuccess)
        case .websocket:
            // WebSocket：走 `WebSocketClient.connect` 长连接（状态机在 AppModel+WebSocket.swift），不走 HTTPClient。
            startWebSocket(request: request, environment: environment, persistDraftAfterSuccess: persistDraftAfterSuccess)
        }
    }

    /// 发送一条请求并记录历史（成功 / 失败都记一条带结果摘要；取消不记）。
    ///
    /// 走 `RequestExecution` 编排（见 `docs/ARCHITECTURE.md` §3）：
    /// 阶段 1 前置脚本 + 请求准备（**后台线程**：JS 执行、变量解析、multipart 文件分片落盘都不占主线程，Q10）
    /// → 项目外文件确认（安全审计 M3）→ `HTTPClient.send` → 阶段 2 后置脚本 + 声明式断言（后台）。
    ///
    /// 代次（Q1）：每次发送拿一个 `sendGeneration`；成功 / 失败 / 准备失败 / 取消的**所有**回调都先校验
    /// 代次仍是当前代次才改状态——取消后立刻重发、切走请求、换项目，旧任务的迟到结果一律丢弃，
    /// 不会覆写新状态、也不会把 `isSending` 改错。
    ///
    /// - 记录用的是**发送那一刻**的 `request` 快照（不是草稿后续改动）；
    /// - 历史写失败只在 `message` 里提示，不打断发送流程（响应照常显示）；
    /// - 读取项目目录外文件的请求在发送前要确认（默认按钮「取消」）；用户取消 → 不发送、不记历史。
    private func startSend(request: APIRequest, environment: APIEnvironment?, persistDraftAfterSuccess: Bool) {
        // 兜底：调用方（send / replayHistoryEntry）都保证当前没有在途发送；万一有，旧任务直接作废。
        sendTask?.cancel()
        // 普通 HTTP 响应要显示在响应区：清掉当前 SSE 流 / WebSocket 状态（如果上一发是它们）。
        sseTask?.cancel()
        sseTask = nil
        sseStream = nil
        sseBuffer.clear()
        clearWebSocketState()

        sendGeneration &+= 1
        let generation = sendGeneration
        responseError = nil
        responseIsGraphQL = false
        response = nil
        executionResult = nil
        downloadProgress = nil
        preparationWarnings = []
        isSending = true

        // 超时秒数在「设置」里改（@AppStorage 键 requestTimeoutSeconds）。
        let timeout: TimeInterval = RequestTimeoutLimit.effective(
            UserDefaults.standard.double(forKey: "requestTimeoutSeconds")
        )

        let startedAt = Date()
        // 一次发送的凭证解密缓存（Q11 / N3）：同 id 只解一次，发送结束随这次调用释放。
        let tokenService = makeCredentialTokenService()
        let credentials = CredentialCache(credentialVault, tokenService: tokenService)
        let scriptCredentialProvider: (@Sendable (String) -> String?) = { id in
            credentials.credential(id: id)?.secretValue
        }
        let context = contextVariables
        let cacheDirectory = responseCacheDirectory()
        let projectDirectory = projectURL
        let uploadStorage = urlSessionConfiguration
        let networkSettings = networkSettingsProvider()
        // 集合 / 分组继承信息（变量 / 默认请求头 / 默认认证）：按请求 id 在当前集合树里解析（重放历史同理；找不到就不传）。
        let inheritance = inheritance(forRequestID: request.id)
        // 自动管理 Cookie：开关开了就把项目 jar 交给 HTTPClient（发送前补 `Cookie` 头、响应 / 重定向 Set-Cookie 存回 jar；
        // 请求手写 `Cookie` 头仍优先，Core 保证）；关掉传 nil（旧行为：URLSession ephemeral 自带会话内 cookie）。
        let cookieJar = cookieJarForSending()

        sendTask = Task { [weak self] in
            // OAuth2 / 自定义 HTTP 凭证：先把用到的令牌刷新好（single-flight），同步的准备阶段再用新 token。
            let credentialIDs = CredentialReferenceScanner.credentialIDs(in: request)
            await credentials.refreshTokens(for: credentialIDs)
            // 阶段 1：前置脚本 + 变量解析准备（后台线程；取消后结果直接丢弃）。
            let prepareResult: Result<ExecutionPreparation, Error> = await Task.detached(priority: .userInitiated) {
                Result {
                    try RequestExecution.prepare(
                        request,
                        environment: environment,
                        context: context,
                        inheritance: inheritance,
                        credentials: credentials,
                        scriptCredentialProvider: scriptCredentialProvider,
                        limits: .default,
                        bodyStorageDirectory: cacheDirectory,
                        projectDirectory: projectDirectory
                    )
                }
            }.value

            guard let self, self.sendGeneration == generation else { return }

            let scriptPreparation: ExecutionPreparation
            switch prepareResult {
            case .success(let value):
                scriptPreparation = value
            case .failure(let error):
                let errorText = L10n.t("请求失败：\(self.describe(error))", "Request failed: \(self.describe(error))")
                guard self.finishSendAttempt(generation) else { return }
                self.responseError = errorText
                _ = self.appendHistory(RequestHistoryEntry.failure(
                    request: request,
                    errorMessage: errorText,
                    durationMs: nil,
                    environment: environment
                ))
                return
            }

            // 前置脚本已经跑过：先把它对 context 的变更落到运行时上下文（后面发送失败 / 取消也保留）。
            self.applyContext(scriptPreparation.context)

            if scriptPreparation.isAborted {
                // 前置脚本出错（语法 / 运行期 / 超时）→ 中止发送，结果里保留脚本错误与出错前的日志 / context。
                let reason = scriptPreparation.abortedBy?.message ?? L10n.t("未知错误", "Unknown Error")
                let errorText = L10n.t("前置脚本出错，已中止发送：\(reason)", "Pre-request script error — sending aborted: \(reason)")
                guard self.finishSendAttempt(generation) else { return }
                self.responseError = errorText
                self.executionResult = RequestExecution.abortedResult(scriptPreparation)
                self.message = errorText
                let elapsedMs = Date().timeIntervalSince(startedAt) * 1000
                _ = self.appendHistory(RequestHistoryEntry.failure(
                    request: scriptPreparation.request,
                    errorMessage: errorText,
                    durationMs: elapsedMs,
                    environment: environment
                ))
                return
            }
            guard let preparation = scriptPreparation.preparation else {
                _ = self.finishSendAttempt(generation)
                return
            }
            // 准备阶段的告警（非法请求头被跳过、脱敏占位符被跳过等）：小字提示，不弹窗、不拦发送。
            self.preparationWarnings = preparation.warnings

            // 安全（M3）：请求会读项目目录之外的文件 → 发送前确认（默认按钮「取消」）。
            // 用户取消：不发送、不记历史（历史只记真发出去的请求）。
            if !preparation.externalFilePaths.isEmpty,
               !self.confirmExternalFileAccess(preparation.externalFilePaths) {
                let text = L10n.t("已取消发送：请求要读取项目目录外的文件，未确认", "Sending cancelled: the request reads files outside the project folder and was not confirmed")
                guard self.finishSendAttempt(generation) else { return }
                self.responseError = text
                self.message = text
                return
            }

            do {
                // 请求级覆盖：timeoutOverride（>0 有效）优先于全局超时；redirectPolicyOverride 没设时为 nil（用默认跟随）。
                let effectiveTimeout = scriptPreparation.request.effectiveTimeout(default: timeout)
                let redirectPolicy = scriptPreparation.request.effectiveRedirectPolicy
                // 响应体流式落盘到项目 `.trequest/cache/`（没打开项目时落系统临时目录）。
                // 网络设置（代理 / 客户端证书 / TLS 选项）在建 session 时生效。
                let client = HTTPClient(
                    configuration: uploadStorage,
                    storageDirectory: self.responseCacheDirectory(),
                    networkSettings: networkSettings
                )
                let progressHandler: HTTPProgressHandler = { [weak self] bytesReceived, expectedBytes in
                    Task { @MainActor [weak self] in
                        guard let self, self.isSending, self.sendGeneration == generation else { return }
                        self.downloadProgress = HTTPDownloadProgress(
                            bytesReceived: bytesReceived,
                            expectedBytes: expectedBytes
                        )
                    }
                }
                var result = try await client.send(preparation, timeout: effectiveTimeout, redirectPolicy: redirectPolicy, progress: progressHandler, cookieJar: cookieJar)
                // 发送完成后把 jar 落盘（响应 / 重定向里的 Set-Cookie 已由 Core 存进 jar，这里只负责写盘 + 刷新计数）。
                self.saveCookieJar()
                // 发送过程中被取消 / 切走：这次响应作废（Q1 / Q9）——不写 UI、不记历史。
                guard self.sendGeneration == generation else { return }

                // 401 → 强制刷新 OAuth2 / 自定义 HTTP 凭证 → 重放一次（`CredentialAuthRetry` 纯逻辑决策）：
                // - 只对「本次请求用到的凭证里有 OAuth2 / 自定义 HTTP」的 401 触发；Basic / Bearer / API Key 不重试；
                // - 最多一次（刷新后仍 401 就把 401 照常显示）；刷新失败 / 重新准备失败 → 保留原来的 401；
                // - 不重跑前置脚本（沿用第一次的 workingRequest 与变量表，只重新解析凭证 / 变量）；
                // - 只做单发 HTTP：SSE / WebSocket 没有这条重放，Runner（批量）见 `docs/ARCHITECTURE.md` §2。
                if result.statusCode == 401 {
                    let kinds = Dictionary(self.credentialSummaries.map { ($0.id, $0.kind) }, uniquingKeysWith: { _, latest in latest })
                    let retryIDs = CredentialAuthRetry.refreshCandidateIDs(
                        statusCode: result.statusCode,
                        alreadyRetried: false,
                        request: scriptPreparation.request,
                        credentialKinds: kinds
                    )
                    var refreshedAny = false
                    for id in retryIDs {
                        if await credentials.forceRefresh(credentialID: id) { refreshedAny = true }
                    }
                    if refreshedAny {
                        let workingRequest = scriptPreparation.request
                        let variables = VariableScope.mergedContext(
                            environment: scriptPreparation.environment,
                            inheritance: inheritance,
                            context: scriptPreparation.context,
                            requestVariables: workingRequest.variables ?? []
                        )
                        if let retryPreparation = try? RequestPreparer.prepare(
                            workingRequest,
                            variables: variables,
                            credentials: credentials,
                            bodyStorageDirectory: cacheDirectory,
                            projectDirectory: projectDirectory
                        ) {
                            result = try await client.send(retryPreparation, timeout: effectiveTimeout, redirectPolicy: redirectPolicy, progress: progressHandler, cookieJar: cookieJar)
                            self.saveCookieJar()
                            guard self.sendGeneration == generation else { return }
                        }
                    }
                }
                // 阶段 2：后置脚本 + 声明式断言（读响应体前缀 / 跑 JS，离开主线程做）。
                let execution = await Task.detached(priority: .userInitiated) {
                    RequestExecution.complete(scriptPreparation, response: result)
                }.value
                guard self.finishSendAttempt(generation) else { return }
                // 先标 GraphQL（响应 didSet 清派生缓存时不清这个标记；解析仍等响应体 tab 按需触发）。
                self.responseIsGraphQL = request.isGraphQL
                self.response = result
                self.executionResult = execution
                self.applyContext(execution.context)
                self.responseError = nil
                self.message = Self.responseSummary(result: result, execution: execution)
                _ = self.appendHistory(RequestHistoryEntry.success(
                    request: request,
                    response: result,
                    environment: environment
                ))
                // 发送成功后顺手把草稿写回集合（有项目时）。
                if persistDraftAfterSuccess {
                    self.persistDraft(announce: false)
                }
            } catch is CancellationError {
                // 取消不记历史（没有结果的半次请求，留着只会污染列表）。
                // 代次已变（用户取消 / 切走 / 新发送）时这里什么都不做：状态由取消 / 新发送那一方负责。
                guard self.finishSendAttempt(generation) else { return }
                self.executionResult = nil
                self.responseError = L10n.t("请求已取消", "Request cancelled")
                self.saveCookieJar()
            } catch {
                let errorText = L10n.t("请求失败：\(self.describe(error))", "Request failed: \(self.describe(error))")
                guard self.finishSendAttempt(generation) else { return }
                // 失败 / 超时前重定向中间响应的 Set-Cookie 可能已经存进 jar：照样落盘。
                self.saveCookieJar()
                self.executionResult = nil
                self.responseError = errorText
                let elapsedMs = Date().timeIntervalSince(startedAt) * 1000
                _ = self.appendHistory(RequestHistoryEntry.failure(
                    request: request,
                    errorMessage: errorText,
                    durationMs: elapsedMs,
                    environment: environment,
                    finalURL: preparation.url.absoluteString
                ))
            }
        }
    }

    // MARK: - SSE 请求（事件流）

    /// 开始一次 SSE 请求（`request.requestMode == .sse`）。
    ///
    /// 与普通发送共用同一套编排：发送代次（`sendGeneration`）防迟到结果、一次发送一个 `CredentialCache`（N3）、
    /// 后台 `RequestExecution.prepare`（前置脚本 → 变量解析 / 认证注入 / 请求头校验）、项目外文件确认；
    /// 之后再走 `SSEClient.stream` 逐条收事件：
    /// - **不发送请求体**（SSE 一般用 GET；模型里的 body 原样保留在项目里，切回 HTTP 不丢）；
    /// - **事件不落盘**：不写 `ResponseBody`，不跑 `RequestExecution.complete`（后置脚本 / 声明式断言第一版不执行）；
    /// - 状态发布到 `sseStream`：连接中 → 在线（2xx 响应头）→ 已结束 / 出错 / 已停止；
    /// - 历史：流正常结束或出错时记一条（请求快照 + 状态码 / 耗时 / 错误；无响应体预览，不存事件流全文）；
    ///   用户点「停止」/ 被切走取消 / 被前置脚本或准备失败中止前的取消不记（与 HTTP「取消不记」一致；准备失败照记失败）。
    private func startSSE(request: APIRequest, environment: APIEnvironment?, persistDraftAfterSuccess: Bool) {
        sendTask?.cancel()
        sseTask?.cancel()
        sendGeneration &+= 1
        let generation = sendGeneration
        responseError = nil
        response = nil
        executionResult = nil
        downloadProgress = nil
        preparationWarnings = []
        isSending = true
        sseBuffer.clear()
        // 上一发是 WebSocket：清掉它的状态 / 时间线（新 SSE 流接管响应区）。
        clearWebSocketState()

        let timeout: TimeInterval = RequestTimeoutLimit.effective(
            UserDefaults.standard.double(forKey: "requestTimeoutSeconds")
        )

        let startedAt = Date()
        let tokenService = makeCredentialTokenService()
        let credentials = CredentialCache(credentialVault, tokenService: tokenService)
        let scriptCredentialProvider: (@Sendable (String) -> String?) = { id in
            credentials.credential(id: id)?.secretValue
        }
        let context = contextVariables
        let cacheDirectory = responseCacheDirectory()
        let projectDirectory = projectURL
        let configuration = urlSessionConfiguration
        let networkSettings = networkSettingsProvider()
        // 集合 / 分组继承信息（变量 / 默认请求头 / 默认认证）：按请求 id 在当前集合树里解析（找不到就不传）。
        let inheritance = inheritance(forRequestID: request.id)
        // 自动管理 Cookie：与普通发送同一规则（开关开了传项目 jar，响应 / 重定向的 Set-Cookie 存回 jar；手写 Cookie 头优先）。
        let cookieJar = cookieJarForSending()
        // SSE 第一版不带请求体（原请求体留在模型里，切回 HTTP 不丢）。
        var requestForSend = request
        requestForSend.body = .none
        // 请求级覆盖：timeoutOverride（>0 有效）优先于全局超时；redirectPolicyOverride 没设时为 nil。
        let effectiveTimeout = requestForSend.effectiveTimeout(default: timeout)
        let redirectPolicy = requestForSend.effectiveRedirectPolicy

        sseStream = SSEStreamState(phase: .connecting, startedAt: startedAt)

        sseTask = Task { [weak self] in
            // OAuth2 / 自定义 HTTP 凭证：先把用到的令牌刷新好（single-flight），同步的准备阶段再用新 token。
            let credentialIDs = CredentialReferenceScanner.credentialIDs(in: requestForSend)
            await credentials.refreshTokens(for: credentialIDs)
            // 阶段 1：前置脚本 + 变量解析准备（后台线程；取消 / 切走的结果按代次丢弃）。
            let prepareResult: Result<ExecutionPreparation, Error> = await Task.detached(priority: .userInitiated) {
                Result {
                    try RequestExecution.prepare(
                        requestForSend,
                        environment: environment,
                        context: context,
                        inheritance: inheritance,
                        credentials: credentials,
                        scriptCredentialProvider: scriptCredentialProvider,
                        limits: .default,
                        bodyStorageDirectory: cacheDirectory,
                        projectDirectory: projectDirectory
                    )
                }
            }.value

            guard let self, self.sendGeneration == generation else { return }

            let scriptPreparation: ExecutionPreparation
            switch prepareResult {
            case .success(let value):
                scriptPreparation = value
            case .failure(let error):
                let errorText = L10n.t("请求失败：\(self.describe(error))", "Request failed: \(self.describe(error))")
                guard self.finishSSEAttempt(generation) else { return }
                self.failSSE(errorText)
                _ = self.appendHistory(RequestHistoryEntry.failure(
                    request: request,
                    errorMessage: errorText,
                    durationMs: nil,
                    environment: environment
                ))
                return
            }

            self.applyContext(scriptPreparation.context)

            if scriptPreparation.isAborted {
                let reason = scriptPreparation.abortedBy?.message ?? L10n.t("未知错误", "Unknown Error")
                let errorText = L10n.t("前置脚本出错，已中止发送：\(reason)", "Pre-request script error — sending aborted: \(reason)")
                guard self.finishSSEAttempt(generation) else { return }
                self.failSSE(errorText)
                self.executionResult = RequestExecution.abortedResult(scriptPreparation)
                self.message = errorText
                let elapsedMs = Date().timeIntervalSince(startedAt) * 1000
                _ = self.appendHistory(RequestHistoryEntry.failure(
                    request: scriptPreparation.request,
                    errorMessage: errorText,
                    durationMs: elapsedMs,
                    environment: environment
                ))
                return
            }
            guard let preparation = scriptPreparation.preparation else {
                _ = self.finishSSEAttempt(generation)
                return
            }
            self.preparationWarnings = preparation.warnings

            if !preparation.externalFilePaths.isEmpty,
               !self.confirmExternalFileAccess(preparation.externalFilePaths) {
                let text = L10n.t("已取消发送：请求要读取项目目录外的文件，未确认", "Sending cancelled: the request reads files outside the project folder and was not confirmed")
                guard self.finishSSEAttempt(generation) else { return }
                self.failSSE(text)
                self.message = text
                return
            }

            let client = SSEClient(configuration: configuration, networkSettings: networkSettings)
            let stream = client.stream(preparation, timeout: effectiveTimeout, redirectPolicy: redirectPolicy, cookieJar: cookieJar)
            var opened: SSEConnectionInfo?
            do {
                for try await element in stream {
                    guard self.sendGeneration == generation else { return }
                    switch element {
                    case .opened(let info):
                        opened = info
                        self.sseStream?.phase = .open
                        self.sseStream?.statusCode = info.statusCode
                        self.sseStream?.headers = info.headers
                        self.sseStream?.finalURL = info.finalURL?.absoluteString
                        self.message = L10n.t("SSE 已连接 · \(info.statusCode)", "SSE connected · \(info.statusCode)")
                    case .event(let event):
                        self.appendSSEEvent(event, generation: generation)
                    case .skippedEvent(let totalSkipped):
                        self.sseStream?.skippedEventCount = totalSkipped
                    }
                }
                // 服务器关闭了流：正常结束。
                guard self.finishSSEAttempt(generation) else { return }
                // 响应头（含重定向中间响应）里的 Set-Cookie 已由 Core 存进 jar：落盘 + 刷新计数。
                self.saveCookieJar()
                self.sseStream?.phase = .closed
                self.sseStream?.endedAt = Date()
                let count = self.sseStream?.totalEventCount ?? 0
                self.message = L10n.t("SSE 流已结束（共 \(count) 个事件）", "SSE stream ended (\(count) events)")
                self.recordSSEHistory(
                    request: request,
                    snapshot: self.sseStream,
                    opened: opened,
                    errorMessage: nil,
                    environment: environment,
                    startedAt: startedAt
                )
                if persistDraftAfterSuccess {
                    self.persistDraft(announce: false)
                }
            } catch is CancellationError {
                // 停止 / 切走 / 换项目：状态由那一方负责；这里只在代次仍有效时兜底标成已停止。
                guard self.finishSSEAttempt(generation) else { return }
                self.saveCookieJar()
                self.sseStream?.phase = .stopped
                self.sseStream?.endedAt = Date()
            } catch {
                guard self.finishSSEAttempt(generation) else { return }
                self.saveCookieJar()
                let errorText = self.describeSSEError(error)
                self.failSSE(errorText)
                self.recordSSEHistory(
                    request: request,
                    snapshot: self.sseStream,
                    opened: opened,
                    errorMessage: errorText,
                    environment: environment,
                    startedAt: startedAt
                )
            }
        }
    }

    /// 结束一次 SSE 尝试：只有仍是当前代次才生效（清 `isSending` / 任务，并把代次 +1 丢弃迟到事件）。
    @discardableResult
    private func finishSSEAttempt(_ generation: Int) -> Bool {
        guard sendGeneration == generation else { return false }
        isSending = false
        sseTask = nil
        sendGeneration &+= 1
        return true
    }

    /// 把 SSE 状态标成出错（状态行里显示错误文案，不写 `responseError`——SSE 分支的响应区看 `sseStream`）。
    private func failSSE(_ errorText: String) {
        sseStream?.phase = .failed
        sseStream?.errorMessage = errorText
        sseStream?.endedAt = Date()
        message = errorText
    }

    /// 收到一条 SSE 事件：进 `SSEEventBuffer`（只留最近 N 条 / 字节上限内），同步到 `sseStream`。
    private func appendSSEEvent(_ event: SSEEvent, generation: Int) {
        guard sendGeneration == generation, sseStream != nil else { return }
        sseBuffer.append(event)
        sseStream?.events = sseBuffer.events
        sseStream?.totalEventCount = sseBuffer.totalAppended
        sseStream?.droppedEventCount = sseBuffer.droppedCount
    }

    /// SSE 错误文案：`SSEClientError` 用自己的中文说明；其它（URLError 等）走 `describe`。
    private func describeSSEError(_ error: Error) -> String {
        if let sseError = error as? SSEClientError {
            return sseError.description
        }
        return L10n.t("SSE 连接失败：\(describe(error))", "SSE connection failed: \(describe(error))")
    }

    /// 记一条 SSE 请求历史（不存响应体 / 事件流全文：`byteCount` / `responsePreview` 都留空）。
    private func recordSSEHistory(
        request: APIRequest,
        snapshot: SSEStreamState?,
        opened: SSEConnectionInfo?,
        errorMessage: String?,
        environment: APIEnvironment?,
        startedAt: Date
    ) {
        let endedAt = Date()
        let contentType = opened?.headerValue(for: "Content-Type")
        let entry = RequestHistoryEntry(
            method: request.method,
            url: request.url,
            request: request,
            finalURL: opened?.finalURL?.absoluteString,
            environmentID: environment?.id,
            environmentName: environment?.name,
            statusCode: snapshot?.statusCode ?? opened?.statusCode,
            durationMs: endedAt.timeIntervalSince(startedAt) * 1000,
            byteCount: nil,
            errorMessage: errorMessage,
            responsePreview: nil,
            responseContentType: contentType
        )
        _ = appendHistory(entry)
    }

    /// 停止当前 SSE 流（「停止」按钮 / ⌘.）：取消任务、相位变「已停止」，已收到的事件保留；不记历史。
    func stopSSE() {
        guard let current = sseStream, current.isActive else { return }
        sseTask?.cancel()
        sseTask = nil
        sendGeneration &+= 1
        isSending = false
        sseStream?.phase = .stopped
        if sseStream?.endedAt == nil { sseStream?.endedAt = Date() }
        // 连接建立时（2xx 响应头）收到的 Set-Cookie 已存进 jar：停止后落盘。
        saveCookieJar()
        message = L10n.t("已停止 SSE 流", "SSE stream stopped")
    }

    /// 清空当前 SSE 流已显示的事件（不断开连接；计数从 0 重新开始）。
    func clearSSEEvents() {
        guard sseStream != nil else { return }
        sseBuffer.clear()
        sseStream?.events = []
        sseStream?.totalEventCount = 0
        sseStream?.droppedEventCount = 0
        sseStream?.skippedEventCount = 0
        message = L10n.t("已清空 SSE 事件", "Cleared SSE events")
    }

    /// 结束一次发送尝试：只有仍是当前代次才生效（清 `isSending` / 任务 / 进度，并把代次 +1 丢弃迟到回调）。
    /// 返回 false = 这次尝试已被取消 / 被新发送取代，调用方必须原样返回、不要改任何状态（Q1）。
    @discardableResult
    private func finishSendAttempt(_ generation: Int) -> Bool {
        guard sendGeneration == generation else { return false }
        isSending = false
        sendTask = nil
        downloadProgress = nil
        sendGeneration &+= 1
        return true
    }

    /// 中断在途请求（切请求 / 换项目 / 关闭项目 / 重置草稿时调）：任务取消、代次作废、状态清干净。
    /// SSE 流也一样：取消任务并清掉 `sseStream`（旧事件不落到新选中的请求上）。
    /// 不写「请求已取消」之类的错误——调用方紧接着要展示的是新选中的请求（Q9）。
    func abortInFlightSend() {
        guard sendTask != nil || sseTask != nil || wsSession != nil || isSending || sseStream != nil || wsStream != nil else { return }
        sendTask?.cancel()
        sseTask?.cancel()
        sendTask = nil
        sseTask = nil
        sendGeneration &+= 1
        isSending = false
        downloadProgress = nil
        preparationWarnings = []
        sseStream = nil
        sseBuffer.clear()
        clearWebSocketState()
    }

    /// 状态行摘要：响应状态码 + 耗时；有断言 / 脚本错误时补一句。
    private static func responseSummary(result: HTTPResponse, execution: ExecutionResult) -> String {
        var text = L10n.t(
            "响应 \(result.statusCode) · \(String(format: "%.0f", result.durationMs)) ms",
            "Response \(result.statusCode) · \(String(format: "%.0f", result.durationMs)) ms"
        )
        if let summary = execution.assertionSummary {
            text += " · \(summary)"
        }
        if execution.scriptError != nil {
            text += L10n.t(" · 脚本出错", " · Script error")
        }
        return text
    }

    /// 把执行结果里的 context 写回运行时上下文并落盘（只在有变化时写盘）。
    func applyContext(_ updated: [String: String]) {
        guard updated != contextVariables else { return }
        contextVariables = updated
        persistLocalState()
        scheduleVariableHintRefresh()
    }

    /// 清空运行时上下文变量（环境菜单 / 脚本 tab 的「清除上下文变量」；写盘，可重开恢复为空）。
    @discardableResult
    func clearContextVariables() -> Bool {
        guard !contextVariables.isEmpty else { return false }
        contextVariables = [:]
        persistLocalState()
        scheduleVariableHintRefresh()
        message = L10n.t("已清空上下文变量", "Cleared context variables")
        return true
    }

    /// 取消进行中的请求。立即生效：`isSending` 置 false、任务取消、代次 +1（旧任务的一切迟到回调作废）。
    /// SSE 流进行中时等价于「停止 SSE」（`stopSSE`）：相位变「已停止」，已收到的事件保留。
    func cancel() {
        if wsStream?.isActive == true {
            stopWebSocket()
            return
        }
        if sseStream?.isActive == true {
            stopSSE()
            return
        }
        guard sendTask != nil || isSending else { return }
        sendTask?.cancel()
        sendTask = nil
        sendGeneration &+= 1
        isSending = false
        downloadProgress = nil
        executionResult = nil
        responseError = L10n.t("请求已取消", "Request cancelled")
    }

    /// 发送前的「读取项目目录外文件」确认（安全审计 M3）。`externalFilePaths` 非空才会调；
    /// 返回 true = 用户确认「仍要发送」。默认弹 `NSAlert`（默认按钮「取消」）；单测注入闭包。
    var confirmExternalFileAccess: ([ExternalFileReference]) -> Bool = { references in
        AppModel.presentExternalFileAlert(references)
    }

    /// 项目外文件确认弹窗：列出路径 / 大小 / 字段名；**默认按钮是「取消」**，「仍要发送」是次要按钮（极端安全默认）。
    static func presentExternalFileAlert(_ references: [ExternalFileReference]) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.t("请求要读取项目目录之外的文件", "This request reads files outside the project folder")
        var lines = references.prefix(8).map { reference -> String in
            let size = reference.byteCount.map { L10n.t("，\(BodyEditorSupport.formatByteCount($0))", ", \(BodyEditorSupport.formatByteCount($0))") } ?? L10n.t("，文件不存在或不可读", ", file missing or unreadable")
            let field = reference.fieldName.isEmpty ? "" : L10n.t("（字段 \(reference.fieldName)）", " (field \(reference.fieldName))")
            return "• \(reference.path)\(field)\(size)"
        }
        if references.count > 8 {
            lines.append(L10n.t("… 等 \(references.count) 个文件", "… and \(references.count) files in total"))
        }
        alert.informativeText = """
        \(lines.joined(separator: "\n"))

        \(L10n.t("这些文件不在当前项目目录里，发送时会被读出来上传。请确认路径是你想上传的。", "These files are outside the current project folder and will be read and uploaded when sending. Please make sure these are the paths you want to upload."))
        """
        let cancelButton = alert.addButton(withTitle: L10n.t("取消", "Cancel"))
        cancelButton.keyEquivalent = "\r"
        let sendButton = alert.addButton(withTitle: L10n.t("仍要发送", "Send Anyway"))
        sendButton.keyEquivalent = ""
        return alert.runModal() == .alertSecondButtonReturn
    }

    // MARK: - 响应体按需读取（懒分类 / 懒文本 / 懒解析）

    /// 当前项目的响应体缓存目录（`.trequest/cache/`；没打开项目时为 nil → HTTPClient 用系统临时目录）。
    private func responseCacheDirectory() -> URL? {
        store?.cacheDirectoryURL
    }

    private func clearResponseDerivedState() {
        responseDisplay = nil
        responseDisplayForFile = nil
        replaceResponseTextView(nil)
        graphQLResponsePresentation = nil
        graphQLResponseForFile = nil
        graphQLTreeMode = .data
        clearResponseTreeState()
    }

    /// 替换响应文本状态（同一时间只留一份）：先删掉旧状态落盘的虚拟化显示文件，再发布新状态。
    private func replaceResponseTextView(_ newState: ResponseTextViewState?) {
        if let old = responseTextView, let oldFile = old.displayFileURL {
            try? FileManager.default.removeItem(at: oldFile)
        }
        ownedDisplayFilePath = newState?.displayFileURL
        responseTextView = newState
    }

    /// 大文本显示文件放响应体同一个缓存目录（`.trequest/cache/` 或系统临时目录的响应缓存目录）：
    /// 权限和响应体一致 0600，遗留文件按 `ResponseBody.sweepStaleFiles` 的 24 小时规则清。
    private func materializeDisplayTextFile(_ text: String) -> URL? {
        let directory: URL
        if let response {
            directory = response.body.fileURL.deletingLastPathComponent()
        } else {
            directory = ResponseBody.defaultDirectory()
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let url = directory.appendingPathComponent("display-\(UUID().uuidString).txt")
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            SecureFilePermissions.hardenFile(url)
            return url
        } catch {
            return nil
        }
    }

    /// 当前显示文本的完整内容（「复制」按钮用）：小文本直接返回，虚拟化的大文本从显示文件读一次。
    func fullDisplayedResponseText() -> String {
        guard let state = responseTextView else { return "" }
        if let displayFileURL = state.displayFileURL {
            guard let data = try? Data(contentsOf: displayFileURL) else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
        return state.text
    }

    /// 清掉 JSON 树状态并作废进行中的后台构建（换响应 / 切回文本 / 新发送时调）。
    private func clearResponseTreeState() {
        responseTreeGeneration &+= 1
        responseTreeState = .idle
        responseTreeForFile = nil
    }

    /// 按需解析当前 GraphQL 响应（响应体前缀 ≤ `bodyPreviewLimit` 字符，规则同 `ResponseBodyDisplay`；不整块读）。
    /// 同一响应只解析一次（缓存 `graphQLResponsePresentation`；视图在响应体 tab 出现时调一次，不在 body 里重算，Q2）。
    func ensureGraphQLResponseParsed() {
        guard responseIsGraphQL, let response else { return }
        if graphQLResponseForFile == response.body.fileURL, graphQLResponsePresentation != nil { return }
        let slice = ResponseTextSlice.read(from: response.body, characterLimit: Self.bodyPreviewLimit)
        let parsed = GraphQLResponseParser.parse(jsonText: slice.text)
        graphQLResponsePresentation = GraphQLResponsePresentation(response: parsed, isTruncated: slice.isTruncated)
        graphQLResponseForFile = response.body.fileURL
    }

    /// 按需分类当前响应体：只读开头最多 4 KB（Content-Type + 魔数 / 控制字节），
    /// 不解码整段、不解析 JSON。视图在响应变化 / 响应体 tab 出现时调用。
    func ensureResponseDisplayLoaded() {
        guard let response else { return }
        _ = ensureDisplay(for: response)
    }

    @discardableResult
    private func ensureDisplay(for response: HTTPResponse) -> ResponseBodyDisplay {
        if let responseDisplay, responseDisplayForFile == response.body.fileURL { return responseDisplay }
        let display = ResponseBodyDisplay.classify(contentType: response.contentType, body: response.body)
        responseDisplay = display
        responseDisplayForFile = response.body.fileURL
        return display
    }

    /// 按需加载响应体显示文本（同一时间只保留当前模式的一份）：
    /// - `pretty == false`：只从文件读文本前缀（不解析 JSON）；
    /// - `pretty == true`：才对该片段跑 `JSONTools.prettyJSON`（只有 JSON、未截断、且解析成功才用格式化结果；
    ///   否则回退原文并标记 `prettyFailed`）。
    ///
    /// 结果文本超过 `ResponseTextRenderPolicy.virtualizationThreshold` 时不留在内存：
    /// 落到响应缓存目录的显示文件，状态只记文件 URL（虚拟化视图按可见行读）；换状态 / 清空时删旧文件。
    func loadResponseText(pretty: Bool) {
        guard let response else { return }
        let display = ensureDisplay(for: response)
        guard !display.isBinary, !display.isImage else { return }
        // 切回 Pretty / Raw / Text：释放 JSON 树（同一时间只留一种展示数据），也作废进行中的树构建。
        if responseTreeState != .idle || responseTreeForFile != nil {
            clearResponseTreeState()
        }

        if pretty {
            if let state = responseTextView, state.isPretty || state.prettyFailed { return }
            let rawText: String
            let truncated: Bool
            let totalBytes: Int
            if let state = responseTextView, !state.isPretty, state.displayFileURL == nil {
                // Raw 是内联的小文本：直接复用，不再读一次响应体。
                rawText = state.text
                truncated = state.isTruncated
                totalBytes = state.totalByteCount
            } else {
                let slice = ResponseTextSlice.read(from: response.body, characterLimit: Self.bodyPreviewLimit)
                rawText = slice.text
                truncated = slice.isTruncated
                totalBytes = slice.totalByteCount
            }
            if display.isJSON, !truncated, let pretty = JSONTools.prettyJSON(rawText) {
                replaceResponseTextView(makeResponseTextViewState(
                    text: pretty,
                    isPretty: true,
                    isTruncated: false,
                    totalByteCount: totalBytes,
                    prettyFailed: false
                ))
            } else {
                replaceResponseTextView(makeResponseTextViewState(
                    text: rawText,
                    isPretty: false,
                    isTruncated: truncated,
                    totalByteCount: totalBytes,
                    prettyFailed: display.isJSON && !truncated
                ))
            }
            return
        }

        // Raw / Text：已经有一份非 Pretty 的文本就直接用。
        if let state = responseTextView, !state.isPretty { return }
        let slice = ResponseTextSlice.read(from: response.body, characterLimit: Self.bodyPreviewLimit)
        replaceResponseTextView(makeResponseTextViewState(
            text: slice.text,
            isPretty: false,
            isTruncated: slice.isTruncated,
            totalByteCount: slice.totalByteCount,
            prettyFailed: false
        ))
    }

    /// 按 `ResponseTextRenderPolicy` 生成响应文本状态：小文本内联；大文本把显示文本落盘（内存里不留正文）。
    private func makeResponseTextViewState(
        text: String,
        isPretty: Bool,
        isTruncated: Bool,
        totalByteCount: Int,
        prettyFailed: Bool
    ) -> ResponseTextViewState {
        let characterCount = text.count
        if ResponseTextRenderPolicy.shouldVirtualize(characterCount: characterCount),
           let fileURL = materializeDisplayTextFile(text) {
            return ResponseTextViewState(
                text: "",
                isPretty: isPretty,
                isTruncated: isTruncated,
                totalByteCount: totalByteCount,
                prettyFailed: prettyFailed,
                characterCount: characterCount,
                displayFileURL: fileURL
            )
        }
        return ResponseTextViewState(
            text: text,
            isPretty: isPretty,
            isTruncated: isTruncated,
            totalByteCount: totalByteCount,
            prettyFailed: prettyFailed,
            characterCount: characterCount
        )
    }

    // MARK: - 响应体 JSON 树（「树状」显示模式，按需构建）

    /// 切换 GraphQL 树的根（Data / 完整）：树已加载 / 正在加载时清掉旧树并用新口径重新构建；
    /// 树没激活（idle / 换响应后）只记下偏好，等下次 `loadResponseTree()` 用。
    func setGraphQLTreeMode(_ mode: GraphQLResultTreeMode) {
        guard graphQLTreeMode != mode else { return }
        graphQLTreeMode = mode
        guard responseTreeForFile != nil, responseTreeState != .idle else { return }
        clearResponseTreeState()
        loadResponseTree()
    }

    /// GraphQL 结果条上有没有可单独展示的 data（树状模式 Data / 完整分段的显示条件；
    /// 解析缓存 `graphQLResponsePresentation` 由 `ensureGraphQLResponseParsed()` 准备）。
    var hasGraphQLResultData: Bool {
        responseIsGraphQL && graphQLResponsePresentation?.dataText != nil
    }

    /// 按需构建当前响应的 JSON 树（只有用户切到「树状」才调用；默认不解析）。
    /// - 非 JSON / 二进制 / 图片直接忽略；
    /// - 原始字节 > `JSONTreeLimits.maxSourceBytes` 同步给 `.tooLarge`（不读文件）；
    /// - 读取前缀 + 解析都在后台 `Task.detached`（不卡主线程），回主线程前核对代次 ——
    ///   换响应 / 切回文本 / 再次加载都会让迟到的结果失效；
    /// - 同一响应只构建一次（`.ready` / `.tooLarge` / `.invalid` 不重复解析）。
    func loadResponseTree() {
        guard let response else { return }
        let display = ensureDisplay(for: response)
        guard display.isJSON, !display.isBinary, !display.isImage else { return }
        let fileURL = response.body.fileURL
        if responseTreeForFile == fileURL, responseTreeState != .idle { return }
        // 切到树状：丢掉当前文本那份（同一时间只留一种展示数据），顺手删掉虚拟化显示文件。
        replaceResponseTextView(nil)
        let generation = responseTreeGeneration &+ 1
        responseTreeGeneration = generation
        responseTreeForFile = fileURL
        let body = response.body
        if body.byteCount > JSONTreeLimits.maxSourceBytes {
            responseTreeState = .tooLarge(byteCount: body.byteCount)
            return
        }
        responseTreeState = .loading
        // GraphQL 命中（responseIsGraphQL 且有非 null 的 data）才按 Data / 完整 口径解析；
        // 没有 data（null / 缺失 / 解析失败）走普通整包树（结果条也不显示 Data | 完整 分段）。
        if responseIsGraphQL { ensureGraphQLResponseParsed() }
        let graphQLMode: GraphQLResultTreeMode? = hasGraphQLResultData ? graphQLTreeMode : nil
        let builder = responseTreeBuilder ?? { body in
            AppModel.buildResponseTree(body: body, graphQLMode: graphQLMode)
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            let state = builder(body)
            await MainActor.run { [weak self] in
                guard let self,
                      self.responseTreeGeneration == generation,
                      self.responseTreeForFile == fileURL else { return }
                self.responseTreeState = state
            }
        }
    }

    /// 后台构建（不碰 UI 状态，单测可直接断言）：先按字节上限拒绝，再读文本前缀（不超过字符上限），
    /// 最后严格解析（失败时宽松预处理回退）。
    /// `graphQLMode` 非 nil = GraphQL 响应：走 `GraphQLResultTreeSource.resolve`（Data 模式以 data 为树根；
    /// data 缺失 / null 自动回退整包；`.full` 与普通 JSON 树同一路径）。nil = 普通响应，整包解析。
    nonisolated static func buildResponseTree(body: ResponseBody, graphQLMode: GraphQLResultTreeMode? = nil) -> ResponseTreeState {
        guard body.byteCount <= JSONTreeLimits.maxSourceBytes else {
            return .tooLarge(byteCount: body.byteCount)
        }
        let slice = ResponseTextSlice.read(from: body, characterLimit: JSONTreeLimits.maxSourceCharacters)
        if slice.isTruncated {
            return .tooLarge(byteCount: body.byteCount)
        }
        if let graphQLMode {
            return GraphQLResultTreeSource.resolve(responseText: slice.text, requestedMode: graphQLMode).state
        }
        return parseResponseTree(slice.text)
    }

    /// 解析一段 JSON 文本成树（严格 RFC 8259；失败时宽松预处理回退）。
    nonisolated static func parseResponseTree(_ text: String) -> ResponseTreeState {
        switch JSONTreeParser.parse(text) {
        case .success(let document):
            return .ready(document)
        case .failure(let error):
            return .invalid(line: error.line, column: error.column, message: error.message)
        }
    }

    // MARK: - 保存的响应示例（`APIRequest.examples`）

    /// 当前草稿是不是 SSE / WebSocket 长连接模式（这些模式的响应不落盘成 HTTPResponse，不能保存为示例）。
    /// GraphQL 走普通 HTTP，不算（仍然可以保存）。
    private var draftIsStreamingMode: Bool {
        guard !draftGraphQLEnabled else { return false }
        return draftRequestMode == .sse || draftRequestMode == .websocket
    }

    /// 当前能不能把响应保存为示例：nil = 可以；非 nil = 不能的原因（按钮禁用提示 / 直接调用时的反馈）。
    var responseExampleBlockReason: String? {
        if draftIsStreamingMode {
            return draftRequestMode == .sse
                ? L10n.t("SSE 事件流不能保存为响应示例", "SSE event streams can't be saved as response examples")
                : L10n.t("WebSocket 消息不能保存为响应示例", "WebSocket messages can't be saved as response examples")
        }
        if isSending {
            return L10n.t("请求进行中，等响应完成后再保存示例", "A request is in flight; wait for the response before saving an example")
        }
        if responseError != nil {
            return L10n.t("请求没有成功，没有可保存的响应", "The request did not succeed, so there is no response to save")
        }
        if response == nil {
            return L10n.t("还没有响应，先发送一次请求", "No response yet — send the request first")
        }
        if !draftIsPersisted {
            return L10n.t("请先保存请求，再保存响应示例", "Save the request before saving a response example")
        }
        return nil
    }

    /// 响应区「示例」tab 当前要展示的示例（没选 / 选中的已删 → 回退第一条；没有示例 → nil）。
    var responseExamplePresentation: ResponseExamplePresentation? {
        ResponseExampleSupport.resolve(examples: draftExamples, selectedID: selectedResponseExampleID)
    }

    /// 把当前响应保存为示例（保存到当前草稿请求的 `APIRequest.examples`，走 `applyCollectionChange` 落盘 + 记撤销）。
    ///
    /// - 只对普通 HTTP 响应（含 GraphQL：它就是 HTTP + JSON）生效；SSE / WebSocket / 发送中 / 失败 / 没有响应 → 拒绝并写 `message`；
    /// - 响应体从 `response.body` 按需读前缀（最多 16 KB，不依赖界面已加载的响应文本）；敏感响应头不存、二进制只存元信息；
    /// - 单请求最多 20 条 / 100 KB：超了自动淘汰最旧的，`message` 里说明淘汰条数。
    @discardableResult
    func saveDraftResponseExample(name: String? = nil) -> Bool {
        guard store != nil else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return false
        }
        if let reason = responseExampleBlockReason {
            message = reason
            return false
        }
        guard let response else {
            message = L10n.t("还没有响应，先发送一次请求", "No response yet — send the request first")
            return false
        }
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let exampleName = trimmedName.isEmpty ? ResponseExampleSupport.defaultExampleName(existing: draftExamples) : trimmedName
        let built = ResponseExampleBuilder.make(
            from: response,
            name: exampleName,
            requestMethod: draftMethod.rawValue,
            requestURL: response.finalURL?.absoluteString ?? draftURL,
            display: responseDisplay
        )
        let outcome = ResponseExampleManager.add(built, to: draftExamples)
        let updated = outcome.examples
        guard commitDraftExamples(updated, actionName: L10n.t("保存响应示例", "Save Response Example")) else { return false }
        draftExamples = updated
        selectedResponseExampleID = outcome.added.id
        if outcome.evictedCount > 0 {
            message = L10n.t(
                "已保存为示例：\(outcome.added.name)（超出上限，已自动淘汰最旧的 \(outcome.evictedCount) 条）",
                "Saved as example: \(outcome.added.name) (over the limit, so \(outcome.evictedCount) oldest example(s) were dropped)"
            )
        } else {
            message = L10n.t("已保存为示例：\(outcome.added.name)", "Saved as example: \(outcome.added.name)")
        }
        return true
    }

    /// 删除一条示例（可撤销 + 落盘）。
    @discardableResult
    func deleteResponseExample(id: UUID) -> Bool {
        guard store != nil else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return false
        }
        guard draftIsPersisted else {
            message = L10n.t("当前没有选中已保存的请求", "No saved request is selected")
            return false
        }
        guard let target = draftExamples.first(where: { $0.id == id }) else {
            message = L10n.t("这条示例已经不在了", "That example no longer exists")
            return false
        }
        let updated = ResponseExampleManager.remove(id: id, from: draftExamples)
        guard commitDraftExamples(updated, actionName: L10n.t("删除响应示例", "Delete Response Example")) else { return false }
        draftExamples = updated
        if selectedResponseExampleID == id {
            selectedResponseExampleID = updated.first?.id
        }
        message = L10n.t("已删除示例「\(target.name)」", "Deleted example “\(target.name)”")
        return true
    }

    /// 重命名示例（可撤销 + 落盘；名字去首尾空白后为空拒绝，允许与其它示例重名）。
    @discardableResult
    func renameResponseExample(id: UUID, name: String) -> Bool {
        guard store != nil else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return false
        }
        guard draftIsPersisted else {
            message = L10n.t("当前没有选中已保存的请求", "No saved request is selected")
            return false
        }
        guard draftExamples.contains(where: { $0.id == id }) else {
            message = L10n.t("这条示例已经不在了", "That example no longer exists")
            return false
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            message = L10n.t("示例名不能为空", "Example name cannot be empty")
            return false
        }
        guard let updated = ResponseExampleManager.rename(id: id, name: trimmed, in: draftExamples) else { return false }
        guard updated != draftExamples else { return true }
        guard commitDraftExamples(updated, actionName: L10n.t("重命名响应示例", "Rename Response Example")) else { return false }
        draftExamples = updated
        message = L10n.t("已重命名为「\(trimmed)」", "Renamed to “\(trimmed)”")
        return true
    }

    /// 选中要查看的示例（nil = 取消选中，展示回退到第一条；不存在的 id 忽略）。
    func selectResponseExample(id: UUID?) {
        guard let id else {
            selectedResponseExampleID = nil
            return
        }
        guard draftExamples.contains(where: { $0.id == id }) else { return }
        selectedResponseExampleID = id
    }

    /// 把草稿示例列表写进当前请求（`applyCollectionChange`：落盘 + 记撤销 + 刷新侧栏）；不成功时保持原状。
    private func commitDraftExamples(_ updated: [ResponseExample], actionName: String) -> Bool {
        var request = draftRequest()
        request.examples = updated
        let messageBefore = message
        let ok = applyCollectionChange(named: actionName) { collections in
            var touched = false
            for index in collections.indices where collections[index].updateRequest(request) {
                touched = true
            }
            return touched
        }
        if !ok, message == messageBefore {
            message = L10n.t("当前请求不在任何集合里，未能保存示例", "This request is not in any collection, so the example could not be saved")
        }
        return ok
    }

    // MARK: - 请求历史（记录 / 重放 / 载入 / 删除 / 清空）

    /// 把一条记录追加进历史并落盘（`.trequest/history/history.json`）。写失败只更新 `message`，不打断调用方。
    @discardableResult
    func appendHistory(_ entry: RequestHistoryEntry) -> Bool {
        guard let historyStore else { return true }
        do {
            // Q3 / N4：用内存里的列表追加，不再每次 `load()` 整份重读历史文件（写一次盘，读 0 次）。
            historyEntries = try historyStore.append(entry, to: historyEntries)
            return true
        } catch {
            message = L10n.t("历史记录写入失败：\(describe(error))", "Failed to write history: \(describe(error))")
            return false
        }
    }

    /// 用**当前环境**重新发送一条历史里的请求快照：不改动当前草稿，结果照常记一条新历史（置顶）。
    /// 结果同时写进主窗口的响应区（`response` / `responseError`），和普通发送一样。发送中 / 找不到记录返回 false。
    ///
    /// 请求体快照被截断 / 二进制数据没存（`entry.isRequestBodyTruncated`）时**不重放**：
    /// 不会在用户不知情时发出被截断的 body；给一条 `message` 提示改用「载入到编辑器」后补全。
    @discardableResult
    func replayHistoryEntry(id: UUID) -> Bool {
        guard !isSending, let entry = historyEntries.first(where: { $0.id == id }) else { return false }
        guard !entry.isRequestBodyTruncated else {
            let bytes = entry.requestBodyInfo?.bodyByteCount.map { BodyEditorSupport.formatByteCount($0) }
            if entry.requestBodyInfo?.binaryStripped == true {
                message = bytes.map {
                    L10n.t("这条历史的二进制请求体（\($0)）没有保存数据，无法直接重发；请用「载入到编辑器」后重新选择文件", "This history entry's binary body (\($0)) is not stored, so it cannot be resent directly — load it into the editor and choose the file again")
                } ?? L10n.t("这条历史的二进制请求体没有保存数据，无法直接重发；请用「载入到编辑器」后重新选择文件", "This history entry's binary body is not stored, so it cannot be resent directly — load it into the editor and choose the file again")
            } else {
                message = bytes.map {
                    L10n.t("这条历史的请求体快照被截断（原约 \($0)，历史只存预览），无法直接重发；请用「载入到编辑器」后补全请求体", "This history entry's body snapshot was truncated (about \($0) originally; only a preview is kept), so it cannot be resent directly — load it into the editor and complete the body")
                } ?? L10n.t("这条历史的请求体快照被截断（历史只存预览），无法直接重发；请用「载入到编辑器」后补全请求体", "This history entry's body snapshot was truncated (only a preview is kept), so it cannot be resent directly — load it into the editor and complete the body")
            }
            return false
        }
        // 脱敏历史：`request` 快照里敏感头 / query 是占位符（••••），重放要用 `replayRequest`（去掉这些占位符，
        // 别把「••••」当真实值发出去）——凭证靠请求里的凭证引用 / 用户补上。
        // 请求快照带着 `requestMode`：SSE 请求重放时照样走 SSE 事件流。
        dispatchSend(request: entry.replayRequest, environment: selectedEnvironment, persistDraftAfterSuccess: false)
        return true
    }

    /// 把一条历史里的请求快照载入编辑器：作为**新请求**加进当前集合（与「导入 cURL」同规则：
    /// 主选中请求所在集合 → 第一个集合 → 新建「默认集合」），保存到项目、可 ⌘Z 撤销，然后选中它。
    /// 不复用旧请求 id；请求名重名时自动加「 2」「 3」。返回新请求 id。
    @discardableResult
    func loadHistoryEntryIntoEditor(id: UUID) -> UUID? {
        guard store != nil else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return nil
        }
        guard let entry = historyEntries.first(where: { $0.id == id }) else { return nil }
        flushDraftQuietly()

        let anchorID = primaryRequestID ?? selectedRequestIDs.first
        // 与重放一致：用脱敏快照的 `replayRequest`（去掉值为「••••」的敏感头 / query 参数，别把占位符存回项目）。
        let snapshot = entry.replayRequest
        var createdID: UUID?
        var createdName = snapshot.name
        let ok = applyCollectionChange(named: L10n.t("从历史载入请求", "Load from History")) { collections in
            let index: Int
            if collections.isEmpty {
                collections.append(CollectionGroup(name: L10n.t("默认集合", "Default Collection")))
                index = 0
            } else if let anchorID, let found = collections.firstIndex(where: { $0.request(withID: anchorID) != nil }) {
                index = found
            } else {
                index = 0
            }
            let existingNames = Set(collections[index].flattenedRequests().map(\.request.name))
            var request = snapshot
            request.id = UUID()
            request.name = RequestHistoryEditing.uniqueRequestName(snapshot.name, existing: existingNames)
            createdName = request.name
            collections[index].items.append(.request(request))
            createdID = request.id
            return true
        }
        guard ok, let createdID else {
            return nil
        }
        if let collectionID = collectionID(containing: createdID) {
            collapsedCollectionIDs.remove(collectionID)
        }
        applySelection([createdID], primary: createdID)
        if entry.isRequestBodyTruncated {
            message = L10n.t("已从历史载入为新请求「\(createdName)」（请求体快照不完整：只载入了预览 / 引用，请补全后再发送）", "Loaded from history as a new request “\(createdName)” (the body snapshot is incomplete — only a preview / reference was loaded; complete it before sending)")
        } else {
            message = L10n.t("已从历史载入为新请求「\(createdName)」", "Loaded from history as a new request “\(createdName)”")
        }
        return createdID
    }

    /// 删除一条历史（写盘失败只在 message 里提示，内存与磁盘保持一致）。
    @discardableResult
    func deleteHistoryEntry(id: UUID) -> Bool {
        guard let historyStore, historyEntries.contains(where: { $0.id == id }) else { return false }
        do {
            historyEntries = try historyStore.remove(id: id)
            return true
        } catch {
            message = L10n.t("删除历史失败：\(describe(error))", "Failed to delete the history entry: \(describe(error))")
            return false
        }
    }

    /// 清空当前项目的全部历史（删 `.trequest/history/history.json`；调用方先确认）。
    @discardableResult
    func clearHistory() -> Bool {
        guard let historyStore else { return false }
        do {
            try historyStore.clear()
            historyEntries = []
            return true
        } catch {
            message = L10n.t("清空历史失败：\(describe(error))", "Failed to clear history: \(describe(error))")
            return false
        }
    }

    // MARK: - 草稿 ↔ 模型

    private func resetDraft() {
        abortInFlightSend()
        preparationWarnings = []
        draftID = UUID()
        draftName = L10n.t("新请求", "New Request")
        draftMethod = .get
        draftRequestMode = .http
        draftGraphQLEnabled = false
        draftGraphQLQuery = ""
        draftGraphQLVariables = ""
        draftGraphQLOperationName = ""
        draftTimeoutOverride = nil
        draftRedirectPolicyOverride = nil
        draftURL = "https://httpbin.org/get"
        draftQueryItems = []
        draftHeaders = []
        draftVariables = []
        draftBodyKind = .none
        resetDraftBodyBuffers()
        draftAuth = .none
        draftPreRequestScript = ""
        draftPostResponseScript = ""
        draftAssertions = []
        draftExamples = []
        selectedResponseExampleID = nil
        draftIsPersisted = false
        refreshVariableHintNow()
    }

    /// 清掉各请求体类型的编辑缓冲（重新载入草稿 / 重置草稿时调，避免上一条请求的内容串进来）。
    private func resetDraftBodyBuffers() {
        draftBodyText = ""
        draftTextContentType = RequestBody.defaultTextContentType
        draftFormItems = []
        draftMultipartParts = []
        draftBinaryBase64 = ""
        draftBinaryFileName = ""
        draftBinaryFileRef = nil
        draftBinaryError = nil
        draftBinaryLoading = false
    }

    /// 草稿当前类型对应的请求体（各类型空内容按 `.none` 处理，与旧的 raw 空文本规则一致）。
    /// - JSON：去掉首尾空白后为空 → none，否则 `raw(text, application/json)`
    /// - 文本：空串 → none，否则 `raw(text, Content-Type 输入框，留空回退 text/plain)`
    /// - 表单：字段行列表为空 → none（全禁用 / 空字段名也照样存下来，发送时由编码器只取启用且字段名非空的）；
    /// - multipart：分片行为空 → none（字段名 / 路径没填完的行也照常保留、随项目保存，发送时由编码器按实际内容处理）；
    /// - 二进制：base64 为空 → none，否则 `binary(base64)`。
    func draftBody() -> RequestBody {
        switch draftBodyKind {
        case .none:
            return .none
        case .json:
            return draftBodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? .none
                : .raw(text: draftBodyText, contentType: RequestBody.jsonContentType)
        case .text:
            guard !draftBodyText.isEmpty else { return .none }
            let contentType = draftTextContentType.trimmingCharacters(in: .whitespacesAndNewlines)
            return .raw(
                text: draftBodyText,
                contentType: contentType.isEmpty ? RequestBody.defaultTextContentType : contentType
            )
        case .form:
            return draftFormItems.isEmpty ? .none : .formUrlEncoded(draftFormItems)
        case .multipart:
            return draftMultipartParts.isEmpty ? .none : .multipart(draftMultipartParts.map(\.multipartPart))
        case .binary:
            // Q4：不每次 `trim` 整串（20 MB base64 每次调用都复制一份）。空判定只看首字节，
            // 首 / 尾真有空白才裁；正常路径零复制（COW 共享）。
            let base64 = draftBinaryBase64
            guard let first = base64.utf8.first else {
                // 文件引用不可用（缺失 / 校验失败）时保留原引用，不把请求体悄悄清成 none。
                return draftBinaryFileRef ?? .none
            }
            let trailing = base64.utf8.last ?? first
            if Self.isASCIIWhitespace(first) || Self.isASCIIWhitespace(trailing) {
                let trimmed = base64.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? .none : .binary(base64: trimmed)
            }
            return .binary(base64: base64)
        }
    }

    /// ASCII 空白字节（base64 文本里可能出现的 `trim` 目标）。
    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0B || byte == 0x0C
    }

    // MARK: - 请求体：二进制文件选择

    /// 二进制请求体单文件上限（20 MB，与 `BodyEditorSupport.binaryFileSizeLimit` 一致）。
    static let binaryFileSizeLimit = BodyEditorSupport.binaryFileSizeLimit

    /// 当前二进制请求体的字节数（缓存：由 `draftBinaryBase64.didSet` 算一次，视图只读它）。
    private func updateDraftBinaryByteCount() {
        let count: Int
        if draftBinaryBase64.isEmpty {
            if case .binaryFile(_, let byteCount, _)? = draftBinaryFileRef {
                count = byteCount
            } else {
                count = 0
            }
        } else {
            count = BodyEditorSupport.base64DecodedByteCount(draftBinaryBase64)
        }
        if draftBinaryByteCount != count { draftBinaryByteCount = count }
    }

    /// 选文件（NSOpenPanel）→ 后台读盘转 base64。
    /// 非沙盒的开发构建直接可读；发布版用 `user-selected.read-only` 授权读用户选的文件。
    func chooseBinaryFile() {
        let panel = NSOpenPanel()
        panel.title = L10n.t("选择二进制请求体文件", "Choose a Binary Request Body File")
        panel.message = L10n.t("上限 20 MB；小文件内联进请求 JSON，大文件存到项目 .trequest/files/", "Up to 20 MB; small files are stored inline in the request JSON, larger ones under .trequest/files/")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.t("选择", "Choose")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await loadBinaryFile(at: url) }
    }

    /// 读文件进草稿：读盘 + base64 在后台线程做，回主线程更新草稿。
    /// 失败（太大 / 读不了 / 空文件）只设 `draftBinaryError` 内联提示，不动已有的二进制内容。
    func loadBinaryFile(at url: URL) async {
        draftBinaryLoading = true
        draftBinaryError = nil
        let maxBytes = AppModel.binaryFileSizeLimit
        let outcome = await Task.detached(priority: .userInitiated) {
            BodyEditorSupport.loadBinaryFile(at: url, maxBytes: maxBytes)
        }.value
        draftBinaryLoading = false
        switch outcome {
        case .loaded(let base64, let fileName, let byteCount):
            draftBinaryFileRef = nil
            draftBinaryBase64 = base64
            draftBinaryFileName = fileName
            draftBinaryError = nil
            message = L10n.t("已选择文件：\(fileName)（\(BodyEditorSupport.formatByteCount(byteCount))）", "File chosen: \(fileName) (\(BodyEditorSupport.formatByteCount(byteCount)))")
            scheduleAutosave()
        case .tooLarge(let fileName, let byteCount, let limit):
            draftBinaryError = L10n.t(
                "文件太大：\(fileName)（\(BodyEditorSupport.formatByteCount(byteCount))），上限 \(BodyEditorSupport.formatByteCount(limit))。可以改用 multipart 文件分片（发送时才读盘，文件不进项目 JSON）。",
                "File too large: \(fileName) (\(BodyEditorSupport.formatByteCount(byteCount))) — the limit is \(BodyEditorSupport.formatByteCount(limit)). Use a multipart file part instead: it is read from disk when sending and never stored in the project JSON."
            )
            message = L10n.t("二进制请求体文件太大：\(fileName)", "Binary request body file is too large: \(fileName)")
        case .unreadable(let fileName, let detail):
            draftBinaryError = L10n.t("读不了文件：\(fileName)（\(detail)）", "Cannot read file: \(fileName) (\(detail))")
            message = L10n.t("读取文件失败：\(fileName)", "Failed to read file: \(fileName)")
        }
    }

    /// 清掉已选的二进制文件。
    func clearBinaryFile() {
        draftBinaryFileRef = nil
        draftBinaryBase64 = ""
        draftBinaryFileName = ""
        draftBinaryError = nil
        updateDraftBinaryByteCount()
        scheduleAutosave()
    }

    /// 用草稿构造一条 `APIRequest`。
    func draftRequest() -> APIRequest {
        let body = draftBody()
        let headers = draftHeaders.filter { !($0.key.trimmingCharacters(in: .whitespaces).isEmpty && $0.value.isEmpty) }
        let queryItems = draftQueryItems.filter { !($0.key.trimmingCharacters(in: .whitespaces).isEmpty && $0.value.isEmpty) }
        // GraphQL 模式：带 `graphQL`（Core 发送时忽略 body）；`requestMode` 归 `.http` 与 SSE 互斥。
        // 其余模式 `graphQL` 为 nil（不写 `graphQL` 键）。草稿缓冲里的 GraphQL 字段保留在内存里，切回不丢。
        let graphQL: GraphQLRequest? = draftGraphQLEnabled
            ? GraphQLRequest(
                query: draftGraphQLQuery,
                variables: draftGraphQLVariables,
                operationName: draftGraphQLOperationName
            )
            : nil
        return APIRequest(
            id: draftID,
            name: draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? L10n.t("未命名请求", "Untitled Request") : draftName,
            method: draftMethod,
            url: draftURL,
            queryItems: queryItems,
            headers: headers,
            body: body,
            auth: draftAuth,
            preRequestScript: draftPreRequestScript,
            postResponseScript: draftPostResponseScript,
            assertions: draftAssertions,
            requestMode: graphQL != nil ? .http : draftRequestMode,
            timeoutOverride: draftTimeoutOverride,
            redirectPolicyOverride: draftRedirectPolicyOverride,
            variables: draftVariables,
            graphQL: graphQL,
            examples: draftExamples
        )
    }

    /// 主项变了 / 外部恢复后重新载入草稿。
    private func loadDraftFromSelection() {
        // 切选中要取消在途请求（Q9）：旧响应不写到新选中的请求上。
        abortInFlightSend()
        preparationWarnings = []
        guard let selected = primaryRequestID else {
            resetDraft()
            return
        }
        guard let request = findRequest(id: selected) else {
            resetDraft()
            return
        }
        draftID = request.id
        draftName = request.name
        draftMethod = request.method
        draftRequestMode = request.requestMode
        draftGraphQLEnabled = request.graphQL != nil
        draftGraphQLQuery = request.graphQL?.query ?? ""
        draftGraphQLVariables = request.graphQL?.variables ?? ""
        draftGraphQLOperationName = request.graphQL?.operationName ?? ""
        draftTimeoutOverride = request.timeoutOverride
        draftRedirectPolicyOverride = request.redirectPolicyOverride
        draftURL = request.url
        draftQueryItems = request.queryItems
        draftHeaders = request.headers
        draftVariables = request.variables ?? []
        draftAuth = request.auth
        draftPreRequestScript = request.preRequestScript
        draftPostResponseScript = request.postResponseScript
        draftAssertions = request.assertions
        draftExamples = request.examples
        selectedResponseExampleID = nil
        resetDraftBodyBuffers()
        draftBodyKind = BodyEditorSupport.kind(for: request.body)
        switch request.body {
        case .none:
            break
        case .raw(let text, let contentType):
            draftBodyText = text
            if draftBodyKind == .text {
                draftTextContentType = contentType
            }
        case .formUrlEncoded(let items):
            draftFormItems = items
        case .multipart(let parts):
            draftMultipartParts = parts.map(DraftMultipartPart.init)
        case .binary(let base64):
            draftBinaryBase64 = base64
        case .binaryFile(let path, _, _):
            // 项目文件引用不可用（缺失 / 校验失败）：草稿里没有数据，但保留引用（保存时原样写回，不丢引用）。
            draftBinaryFileRef = request.body
            draftBinaryFileName = URL(fileURLWithPath: path).lastPathComponent
            updateDraftBinaryByteCount()
        }
        draftIsPersisted = true
        response = nil
        responseError = nil
        executionResult = nil
        preparationWarnings = []
        refreshVariableHintNow()
    }

    func findRequest(id: UUID) -> APIRequest? {
        for collection in collections {
            if let match = collection.request(withID: id) {
                return match
            }
        }
        return nil
    }

    /// 某条请求在当前集合树里的继承信息（集合 / 分组默认值：变量 / 请求头 / 认证）。
    /// 请求不在树里（比如历史里的旧快照）返回 nil → 不传 `inheritance:`，按旧行为发送。
    func inheritance(forRequestID requestID: UUID) -> RequestInheritance? {
        for collection in collections {
            if let inheritance = collection.inheritance(forRequestID: requestID) {
                return inheritance
            }
        }
        return nil
    }

    /// 请求自身 `auth` 为 `.none` 时继承到的认证来自哪一层（集合 / 分组名字）；自身有 auth 或都没配置返回 nil。
    func inheritedAuthSummary(for requestID: UUID) -> InheritedAuthSummary? {
        guard let collection = collections.first(where: { $0.request(withID: requestID) != nil }),
              let request = collection.request(withID: requestID),
              request.auth.isNone,
              let inheritance = collection.inheritance(forRequestID: requestID) else { return nil }
        for group in inheritance.ancestorGroups {
            if let auth = group.auth, !auth.isNone {
                return InheritedAuthSummary(sourceName: group.name, isGroup: true, auth: auth)
            }
        }
        if let auth = inheritance.collection.auth, !auth.isNone {
            return InheritedAuthSummary(sourceName: inheritance.collection.name, isGroup: false, auth: auth)
        }
        return nil
    }

    func requestExists(id: UUID) -> Bool {
        findRequest(id: id) != nil
    }

    /// 程序化设置选区与主项（不触发「按选区变化猜主项」的启发式）。
    func applySelection(_ ids: Set<UUID>, primary: UUID?) {
        let validIDs = ids.filter { requestExists(id: $0) }
        let resolvedPrimary: UUID? = {
            if let primary, validIDs.contains(primary) { return primary }
            let ordered = sidebarSections.flatMap { $0.requests.map(\.id) }
            return ordered.first(where: { validIDs.contains($0) })
        }()
        isApplyingSelection = true
        if selectedRequestIDs != validIDs {
            selectedRequestIDs = validIDs
        }
        isApplyingSelection = false

        if primaryRequestID != resolvedPrimary {
            // didSet → loadDraftFromSelection()
            primaryRequestID = resolvedPrimary
        } else if let resolvedPrimary, let request = findRequest(id: resolvedPrimary) {
            if draftID == resolvedPrimary, draftIsPersisted {
                // 主项没变：只同步名字（撤销重命名等外部改动），不冲掉正在编辑的草稿字段
                if draftName != request.name { draftName = request.name }
            } else {
                loadDraftFromSelection()
            }
        } else {
            resetDraft()
        }
    }

    /// 按侧栏顺序排好的选中请求 id（忽略不在侧栏里的 id）。
    private func orderedRequestIDs(from ids: Set<UUID>) -> [UUID] {
        sidebarSections.flatMap { $0.requests.map(\.id) }.filter { ids.contains($0) }
    }

    /// 把选区切到单独一条请求（右键未选中的行、Return 改名等用）。
    func selectOnly(_ id: UUID) {
        guard requestExists(id: id) else { return }
        applySelection([id], primary: id)
    }

    /// 动作（分组 / 移动 / 移出分组）完成后把选区切到受影响的请求上。
    private func selectAfterAction(_ ids: [UUID], preferredPrimary: UUID? = nil) {
        let valid = ids.filter { requestExists(id: $0) }
        guard !valid.isEmpty else { return }
        let preferred: UUID? = {
            if let preferredPrimary, valid.contains(preferredPrimary) { return preferredPrimary }
            return valid.first
        }()
        applySelection(Set(valid), primary: preferred)
    }

    private func rebuildSidebar() {
        sidebarSections = collections.map { collection in
            let built = Self.buildSidebarTree(collection.items, path: [])
            return SidebarSection(
                id: collection.id,
                title: collection.name,
                requests: built.requests,
                nodes: built.nodes
            )
        }
    }

    /// 把集合的 items 转成侧栏树 + 展开后的请求列表（分组不拍平）。
    private static func buildSidebarTree(
        _ items: [CollectionItem],
        path: [String]
    ) -> (nodes: [SidebarNode], requests: [SidebarRequest]) {
        var nodes: [SidebarNode] = []
        var flat: [SidebarRequest] = []
        for item in items {
            switch item {
            case .request(let request):
                let entry = SidebarRequest(id: request.id, name: request.name, method: request.method, path: path)
                nodes.append(.request(entry))
                flat.append(entry)
            case .group(let group):
                let sub = buildSidebarTree(group.items, path: path + [group.name])
                nodes.append(.group(SidebarGroup(id: group.id, name: group.name, children: sub.nodes)))
                flat.append(contentsOf: sub.requests)
            }
        }
        return (nodes, flat)
    }

    // MARK: - 派生选区

    /// 当前选中的请求（按侧栏顺序）。
    var selectedRequests: [SidebarRequest] {
        guard !selectedRequestIDs.isEmpty else { return [] }
        return sidebarSections.flatMap { $0.requests }.filter { selectedRequestIDs.contains($0.id) }
    }

    var selectedCount: Int { selectedRequestIDs.count }

    // MARK: - 侧栏操作（重命名 / 复制 / 删除 / 分组 / 拖拽 / Finder）

    /// 侧栏条目（请求 / 集合 / 分组）的当前显示名；给行内改名取初始文本用。
    func sidebarItemName(for id: UUID) -> String? {
        if let request = request(withID: id) { return request.name }
        return currentGroupName(for: id)
    }

    /// 侧栏里的 id 是不是一条请求（false = 集合或分组标题）。
    func sidebarItemIsRequest(id: UUID) -> Bool {
        request(withID: id) != nil
    }

    /// 切换侧栏集合 / 分组的折叠状态（标题单击折叠用）。
    func toggleSidebarCollapsed(id: UUID) {
        if collapsedCollectionIDs.contains(id) {
            collapsedCollectionIDs.remove(id)
        } else {
            collapsedCollectionIDs.insert(id)
        }
    }

    /// 让侧栏里的某个条目（请求 / 集合 / 分组）进入行内改名（请求先选中）；条目不存在返回 false。
    /// 行内改名的初始文本由 `SidebarView` 监听 `editingSidebarID` 后用 `sidebarItemName(for:)` 补上。
    @discardableResult
    func beginRenameItem(id: UUID) -> Bool {
        guard sidebarItemName(for: id) != nil else { return false }
        if request(withID: id) != nil, !selectedRequestIDs.contains(id) {
            selectOnly(id)
        }
        editingSidebarID = id
        return true
    }

    /// 「文件 → 重命名」：让当前选中的请求进入行内改名；没有选中返回 false。
    @discardableResult
    func renameSelectedItem() -> Bool {
        guard let target = primaryRequestID ?? selectedRequestIDs.first else { return false }
        return beginRenameItem(id: target)
    }

    /// 复制项目目录路径到剪贴板（侧栏项目菜单「复制路径」）。
    @discardableResult
    func copyProjectPath() -> Bool {
        guard let url = projectURL else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(url.path, forType: .string)
        message = L10n.t("已复制项目路径", "Copied project path")
        return true
    }

    /// 执行侧栏动作（集合 / 分组标题按钮、请求行 ⋯ 菜单、侧栏顶部项目菜单、「文件」菜单共用；返回是否生效）。
    /// `.copyAsCode` / `.moveToGroup` 在界面里是子菜单（要先选语言 / 目标分组），不从这里分发。
    /// `.delete` / `.duplicate` 对请求是「多选感知」的：点在已选中的行上就作用于整个选区。
    @discardableResult
    func performSidebarAction(_ action: SidebarAction, target: SidebarActionTarget) -> Bool {
        switch action {
        case .newRequest:
            switch target {
            case .project:
                guard store != nil else {
                    message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
                    return false
                }
                newRequest()
                return true
            case .collection(let id):
                return newRequest(inCollection: id) != nil
            case .group(let id, let collectionID):
                return newRequest(inCollection: collectionID, groupID: id) != nil
            case .request(let id):
                guard let collectionID = collectionID(containing: id) else { return false }
                return newRequest(inCollection: collectionID) != nil
            }
        case .newGroup:
            switch target {
            case .collection(let id):
                return newGroup(inCollection: id) != nil
            case .group(let id, let collectionID):
                return newGroup(inCollection: collectionID, parentGroupID: id) != nil
            case .project, .request:
                return false
            }
        case .newCollection:
            return newCollection() != nil
        case .rename:
            switch target {
            case .collection(let id), .group(let id, _):
                return beginRenameItem(id: id)
            case .request(let id):
                return beginRenameItem(id: id)
            case .project:
                return false
            }
        case .duplicate:
            guard case .request(let id) = target else { return false }
            let targets = selectedRequestIDs.contains(id) ? selectedRequestIDs : [id]
            return duplicateRequests(ids: targets)
        case .delete:
            guard case .request(let id) = target else { return false }
            let targets = selectedRequestIDs.contains(id) ? selectedRequestIDs : [id]
            return deleteRequests(ids: targets)
        case .settings:
            switch target {
            case .collection(let id):
                ScopeSettingsWindow.showCollection(model: self, collectionID: id)
                return true
            case .group(let id, let collectionID):
                ScopeSettingsWindow.showGroup(model: self, collectionID: collectionID, groupID: id)
                return true
            case .project, .request:
                return false
            }
        case .runCollection:
            switch target {
            case .collection(let id):
                RunnerWindow.show(model: self, collectionID: id)
            case .group(_, let collectionID):
                RunnerWindow.show(model: self, collectionID: collectionID)
            case .project:
                RunnerWindow.show(model: self)
            case .request(let id):
                guard let collectionID = collectionID(containing: id) else { return false }
                RunnerWindow.show(model: self, collectionID: collectionID)
            }
            return true
        case .revealInFinder:
            switch target {
            case .project:
                revealProjectInFinder()
            case .collection(let id):
                revealInFinder(collectionID: id)
            case .group(_, let collectionID):
                revealInFinder(collectionID: collectionID)
            case .request(let id):
                if !selectedRequestIDs.contains(id) { selectOnly(id) }
                revealInFinder(requestID: id)
            }
            return true
        case .exportOpenAPI:
            guard store != nil else { return false }
            switch target {
            case .collection(let id):
                beginOpenAPIExport(scopeCollectionID: id)
            case .group(_, let collectionID):
                beginOpenAPIExport(scopeCollectionID: collectionID)
            case .project, .request:
                beginOpenAPIExport()
            }
            return true
        case .copyAsCurl:
            guard case .request(let id) = target else { return false }
            return copyRequestAsCurl(id: id) != nil
        case .toggleCollapse:
            switch target {
            case .collection(let id), .group(let id, _):
                toggleSidebarCollapsed(id: id)
                return true
            case .project, .request:
                return false
            }
        case .revealProject:
            guard projectURL != nil else { return false }
            revealProjectInFinder()
            return true
        case .copyProjectPath:
            return copyProjectPath()
        case .deleteCollection, .deleteGroup:
            // 破坏性操作：不直接删，先弹确认（SidebarView 的 alert），确认后才真正删。
            return requestSidebarDeletion(target)
        case .copyAsCode, .moveToGroup:
            return false
        }
    }

    /// 集合 / 分组的当前名字（找不到返回 nil）。
    func currentGroupName(for id: UUID) -> String? {
        for collection in collections {
            if collection.id == id { return collection.name }
            if let group = collection.group(withID: id) { return group.name }
        }
        return nil
    }

    /// 提交侧栏行内改名：请求改请求名，集合 / 分组改分组名。空名字直接结束编辑（保留原名）。
    func commitSidebarRename(id: UUID, to newName: String) {
        editingSidebarID = nil
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if request(withID: id) != nil {
            renameRequest(id: id, to: trimmed)
        } else {
            renameGroup(id: id, to: trimmed)
        }
    }

    /// 重命名一条已保存的请求（可撤销，动作名「重命名」）。空名字 / 名字没变不产生改动。
    func renameRequest(id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            message = L10n.t("请求名不能为空", "Request name cannot be empty")
            return
        }
        guard let existing = request(withID: id), existing.name != trimmed else { return }
        flushDraftQuietly()
        let ok = applyCollectionChange(named: L10n.t("重命名", "Rename")) { collections in
            for index in collections.indices {
                guard let current = collections[index].request(withID: id) else { continue }
                var updated = current
                updated.name = trimmed
                return collections[index].updateRequest(updated)
            }
            return false
        }
        guard ok else { return }
        if draftID == id { draftName = trimmed }
        message = L10n.t("已重命名为「\(trimmed)」", "Renamed to “\(trimmed)”")
    }

    /// 重命名集合或分组（可撤销，动作名「重命名」）。空名字 / 名字没变不产生改动。
    @discardableResult
    func renameGroup(id: UUID, to newName: String) -> Bool {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard currentGroupName(for: id) != trimmed else { return false }
        flushDraftQuietly()
        let ok = applyCollectionChange(named: L10n.t("重命名", "Rename")) { collections in
            for index in collections.indices {
                if collections[index].renameGroup(id: id, to: trimmed) {
                    return true
                }
            }
            return false
        }
        guard ok else { return false }
        message = L10n.t("已重命名为「\(trimmed)」", "Renamed to “\(trimmed)”")
        return true
    }

    /// 复制选中的请求：副本插在各自原请求后面、名字加「副本」，完成后选中全部新副本。
    @discardableResult
    func duplicateRequests(ids: Set<UUID>) -> Bool {
        let ordered = orderedRequestIDs(from: ids)
        guard !ordered.isEmpty else { return false }
        let singleName = ordered.count == 1 ? (request(withID: ordered[0])?.name ?? L10n.t("请求", "Request")) : ""
        flushDraftQuietly()
        let actionName = ordered.count > 1
            ? L10n.t("复制 \(ordered.count) 项", "Duplicate \(ordered.count) Items")
            : L10n.t("制作副本", "Duplicate")
        var newIDs: [UUID] = []
        let ok = applyCollectionChange(named: actionName) { collections in
            var changed = false
            for id in ordered {
                guard let index = collections.firstIndex(where: { $0.request(withID: id) != nil }),
                      let original = collections[index].request(withID: id) else { continue }
                var copy = original
                copy.id = UUID()
                copy.name = L10n.t("\(original.name) 副本", "\(original.name) Copy")
                guard collections[index].insertRequest(copy, after: id) else { continue }
                newIDs.append(copy.id)
                changed = true
            }
            return changed
        }
        guard ok else { return false }
        applySelection(Set(newIDs), primary: newIDs.first)
        message = ordered.count > 1
            ? L10n.t("已复制 \(newIDs.count) 个请求", "Duplicated \(newIDs.count) requests")
            : L10n.t("已复制「\(singleName)」", "Duplicated “\(singleName)”")
        return true
    }

    /// 复制一条请求（`duplicateRequests(ids:)` 的单条入口）。
    func duplicateRequest(id: UUID) {
        duplicateRequests(ids: [id])
    }

    /// 删除选中的请求（直接删，可 ⌘Z 撤销）：清掉选区里的已删 ID；删到主项时把主项切到相邻请求或 nil；
    /// 正在进行的行内改名如果落在被删条目上就结束。
    @discardableResult
    func deleteRequests(ids: Set<UUID>) -> Bool {
        let ordered = orderedRequestIDs(from: ids)
        let targets = Set(ordered)
        guard !targets.isEmpty else { return false }
        flushDraftQuietly()
        // 版本历史：删除前先把当前状态抓一条（内容与最近快照一致时不重复建），确保可恢复。
        _ = captureVersionSnapshot(action: L10n.t("删除前", "Before Delete"))

        let oldSelection = selectedRequestIDs
        let oldPrimary = primaryRequestID
        let orderedBefore = sidebarSections.flatMap { $0.requests.map(\.id) }
        let firstDeletedIndex = orderedBefore.firstIndex(where: { targets.contains($0) }) ?? 0
        let singleName = ordered.count == 1 ? (request(withID: ordered[0])?.name ?? L10n.t("请求", "Request")) : ""
        let actionName = ordered.count > 1
            ? L10n.t("删除 \(ordered.count) 项", "Delete \(ordered.count) Items")
            : L10n.t("删除请求", "Delete Request")

        let ok = applyCollectionChange(named: actionName) { collections in
            var changed = false
            for index in collections.indices {
                for id in targets {
                    if collections[index].removeRequest(id: id) != nil {
                        changed = true
                    }
                }
            }
            return changed
        }
        guard ok else { return false }

        // 关掉落在已删条目上的行内改名（分组 / 集合不会在这里被删，按名字查不到也算已失效）
        if let editing = editingSidebarID, targets.contains(editing) || sidebarItemName(for: editing) == nil {
            editingSidebarID = nil
        }

        let orderedAfter = sidebarSections.flatMap { $0.requests.map(\.id) }
        let surviving = Set(orderedAfter)
        // 「相邻请求」：原列表里第一条被删项之后最近的幸存者，没有就取前一个（有序列表的末尾兜底）
        let neighbor: UUID? = orderedAfter.isEmpty
            ? nil
            : orderedAfter[min(firstDeletedIndex, orderedAfter.count - 1)]
        let remaining = oldSelection.subtracting(targets).intersection(surviving)
        let primaryDeleted = oldPrimary.map { targets.contains($0) } ?? false
        let newPrimary: UUID?
        if primaryDeleted {
            newPrimary = neighbor
        } else if let oldPrimary, surviving.contains(oldPrimary) {
            newPrimary = oldPrimary
        } else {
            newPrimary = neighbor ?? remaining.first
        }
        let newSelection: Set<UUID> = remaining.isEmpty ? (neighbor.map { [$0] } ?? []) : remaining
        applySelection(newSelection, primary: newPrimary)
        message = ordered.count > 1
            ? L10n.t("已删除 \(ordered.count) 个请求", "Deleted \(ordered.count) requests")
            : L10n.t("已删除「\(singleName)」", "Deleted “\(singleName)”")
        return true
    }

    /// 删除一条请求（`deleteRequests(ids:)` 的单条入口）。
    func deleteRequest(id: UUID) {
        deleteRequests(ids: [id])
    }

    // MARK: - 删除集合 / 分组（确认弹窗 → 撤销栈 + 版本快照）

    /// 删除集合 / 分组前的确认弹窗内容（按当前集合树统计请求 / 子分组数）；目标不存在返回 nil。
    func deleteConfirmation(for target: SidebarActionTarget) -> SidebarDeleteConfirmation? {
        switch target {
        case .collection(let id):
            guard let collection = collections.first(where: { $0.id == id }) else { return nil }
            return SidebarActions.deleteCollectionConfirmation(
                collectionID: id,
                name: collection.name,
                requestCount: collection.flattenedRequests().count,
                groupCount: collection.groupPaths().count
            )
        case .group(let id, let collectionID):
            guard let collection = collections.first(where: { $0.id == collectionID }),
                  let group = collection.group(withID: id) else { return nil }
            return SidebarActions.deleteGroupConfirmation(
                groupID: id,
                collectionID: collectionID,
                name: group.name,
                requestCount: group.flattenedRequests().count,
                groupCount: group.groupPaths().count
            )
        case .project, .request:
            return nil
        }
    }

    /// 侧栏「删除集合… / 删除分组…」：不直接删，先把确认弹窗内容挂到 `pendingSidebarDeletion`
    /// （SidebarView 绑 `.alert` 展示）；确认后由 `confirmPendingSidebarDeletion()` 执行。
    @discardableResult
    func requestSidebarDeletion(_ target: SidebarActionTarget) -> Bool {
        guard let confirmation = deleteConfirmation(for: target) else { return false }
        pendingSidebarDeletion = confirmation
        return true
    }

    /// 关掉确认弹窗（取消 / 弹窗关闭时清空）。
    func cancelPendingSidebarDeletion() {
        pendingSidebarDeletion = nil
    }

    /// 确认弹窗点「删除」：执行对应删除（可撤销 + 版本快照；返回是否删成功）。
    @discardableResult
    func confirmPendingSidebarDeletion() -> Bool {
        guard let pending = pendingSidebarDeletion else { return false }
        pendingSidebarDeletion = nil
        switch pending.target {
        case .collection(let id):
            return deleteCollection(id: id)
        case .group(let id, let collectionID):
            return deleteGroup(id: id, inCollection: collectionID)
        case .project, .request:
            return false
        }
    }

    /// 删除一个集合，并把集合文件从磁盘移除（可 ⌘Z 撤销：撤销时按撤销快照写回集合文件）。
    /// - 删除前抓一条「删除集合前」版本快照；删除动作（动作名「删除集合」）经 `applyCollectionChange`
    ///   写盘 + 进撤销栈 + 抓版本快照；
    /// - 集合不存在 / 没打开项目返回 false（不弹确认由调用方负责）；
    /// - 被删集合里的二进制 blob（`.trequest/files/`）不立即删，留给 `cleanupOrphanBinaryFiles`；
    ///   `.trequest/versions/` 不碰。
    @discardableResult
    func deleteCollection(id: UUID) -> Bool {
        guard store != nil else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return false
        }
        guard let index = collections.firstIndex(where: { $0.id == id }) else { return false }
        flushDraftQuietly()
        let collection = collections[index]
        let name = collection.name
        let removedRequests = Set(collection.flattenedRequests().map { $0.request.id })
        let removedItems = Set([collection.id] + collection.groupPaths().map { $0.id })
        // 版本历史：删除前先把当前状态抓一条（内容与最近快照一致时不重复建），确保可恢复。
        _ = captureVersionSnapshot(action: L10n.t("删除集合前", "Before Deleting Collection"))
        let firstRemovedIndex = firstRemovedIndex(of: removedRequests)
        let ok = applyCollectionChange(named: L10n.t("删除集合", "Delete Collection")) { collections in
            guard let idx = collections.firstIndex(where: { $0.id == id }) else { return false }
            collections.remove(at: idx)
            return true
        }
        guard ok else { return false }
        reconcileAfterRemoval(removedRequests: removedRequests, removedItems: removedItems, firstRemovedIndex: firstRemovedIndex)
        message = L10n.t("已删除集合「\(name)」", "Deleted collection “\(name)”")
        return true
    }

    /// 删除一个分组（连同嵌套子分组与其中的请求；可 ⌘Z 撤销）。删除前抓「删除分组前」版本快照；
    /// 删除经 `applyCollectionChange`（动作名「删除分组」）落盘集合文件 + 进撤销栈 + 抓版本快照。
    /// 分组不存在 / 没打开项目返回 false。
    @discardableResult
    func deleteGroup(id groupID: UUID, inCollection collectionID: UUID) -> Bool {
        guard store != nil else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return false
        }
        guard let collection = collections.first(where: { $0.id == collectionID }),
              let group = collection.group(withID: groupID) else { return false }
        flushDraftQuietly()
        let name = group.name
        let removedRequests = Set(group.flattenedRequests().map { $0.request.id })
        let removedItems = Set([groupID] + group.groupPaths().map { $0.id })
        _ = captureVersionSnapshot(action: L10n.t("删除分组前", "Before Deleting Group"))
        let firstRemovedIndex = firstRemovedIndex(of: removedRequests)
        let ok = applyCollectionChange(named: L10n.t("删除分组", "Delete Group")) { collections in
            guard let index = collections.firstIndex(where: { $0.id == collectionID }) else { return false }
            return collections[index].removeGroup(id: groupID) != nil
        }
        guard ok else { return false }
        reconcileAfterRemoval(removedRequests: removedRequests, removedItems: removedItems, firstRemovedIndex: firstRemovedIndex)
        message = L10n.t("已删除分组「\(name)」", "Deleted group “\(name)”")
        return true
    }

    /// 被删请求在原侧栏顺序里的第一个位置（给「删到主项就选相邻请求」用；没有删请求时为 0）。
    private func firstRemovedIndex(of removedRequests: Set<UUID>) -> Int {
        let ordered = sidebarSections.flatMap { $0.requests.map(\.id) }
        return ordered.firstIndex(where: { removedRequests.contains($0) }) ?? 0
    }

    /// 删除集合 / 分组后的善后：清掉被删条目的折叠 / 行内改名状态，把选区 / 主项挪到还活着的请求上
    /// （主项被删 → 原位置最近的幸存请求；没有 → nil 并 resetDraft）。
    private func reconcileAfterRemoval(removedRequests: Set<UUID>, removedItems: Set<UUID>, firstRemovedIndex: Int) {
        collapsedCollectionIDs.subtract(removedItems)
        if let editing = editingSidebarID, removedItems.contains(editing) || sidebarItemName(for: editing) == nil {
            editingSidebarID = nil
        }
        let orderedAfter = sidebarSections.flatMap { $0.requests.map(\.id) }
        let surviving = Set(orderedAfter)
        let oldPrimary = primaryRequestID
        let primaryRemoved = oldPrimary.map { removedRequests.contains($0) || !surviving.contains($0) } ?? true
        let neighbor: UUID? = orderedAfter.isEmpty
            ? nil
            : orderedAfter[min(firstRemovedIndex, orderedAfter.count - 1)]
        let remaining = selectedRequestIDs.subtracting(removedRequests).intersection(surviving)
        let newPrimary: UUID?
        if let oldPrimary, !primaryRemoved {
            newPrimary = oldPrimary
        } else {
            newPrimary = neighbor ?? remaining.first
        }
        let newSelection: Set<UUID> = remaining.isEmpty ? (neighbor.map { [$0] } ?? []) : remaining
        applySelection(newSelection, primary: newPrimary)
    }

    /// 用所选请求新建分组并包住它们（可撤销）。
    /// 目标集合取主项所在集合（没有主项就取第一条选中项所在集合）；其它集合里选中的请求会被移过来。
    /// 返回新分组 id（失败 nil）；名字空回退「新建分组」，重名自动编号（Core 处理）。
    @discardableResult
    func groupRequests(ids: Set<UUID>, name: String = CollectionGroup.defaultGroupName) -> UUID? {
        let ordered = orderedRequestIDs(from: ids)
        guard let firstID = ordered.first else { return nil }
        let anchorID: UUID
        if let primary = primaryRequestID, ordered.contains(primary) {
            anchorID = primary
        } else {
            anchorID = firstID
        }
        guard let targetIndex = collectionIndex(containing: anchorID) else { return nil }
        let targetCollectionID = collections[targetIndex].id
        flushDraftQuietly()

        var createdID: UUID?
        var createdName: String?
        let ok = applyCollectionChange(named: L10n.t("新建分组", "New Group")) { collections in
            guard let targetIdx = collections.firstIndex(where: { $0.id == targetCollectionID }) else { return false }
            // 其它集合里选中的请求先移进目标集合顶层末尾，再一起包进新分组
            for index in collections.indices where index != targetIdx {
                for id in ordered {
                    if let removed = collections[index].removeRequest(id: id) {
                        _ = collections[targetIdx].appendRequest(removed, toGroup: nil)
                    }
                }
            }
            guard let group = collections[targetIdx].groupRequests(ids: ids, name: name) else { return false }
            createdID = group.id
            createdName = group.name
            return true
        }
        guard ok, let createdID else { return nil }
        collapsedCollectionIDs.remove(targetCollectionID)
        // 新建分组后把选区切到被包进去的请求上（右键未选中的行时也顺手选中）
        selectAfterAction(ordered, preferredPrimary: anchorID)
        message = L10n.t("已新建分组「\(createdName ?? "")」", "Created group “\(createdName ?? "")”")
        return createdID
    }

    /// 把若干请求移动进某个分组（`groupID == nil` 表示移到 `collectionID` 的顶层末尾）。
    /// 跨集合选择也能用：其它集合里选中的请求会被移过来。
    @discardableResult
    func moveRequests(ids: Set<UUID>, intoGroup groupID: UUID?, inCollection collectionID: UUID) -> Bool {
        let ordered = orderedRequestIDs(from: ids)
        guard !ordered.isEmpty, store != nil else { return false }
        guard let sourceTarget = collections.first(where: { $0.id == collectionID }) else { return false }
        if let groupID, sourceTarget.group(withID: groupID) == nil { return false }
        flushDraftQuietly()

        let actionName = groupID == nil ? L10n.t("移动请求", "Move Request") : L10n.t("移动到分组", "Move to Group")
        let ok = applyCollectionChange(named: actionName) { collections in
            guard let targetIdx = collections.firstIndex(where: { $0.id == collectionID }) else { return false }
            var moved = false
            // 先把其它集合里选中的请求摘出来（按侧栏顺序）
            var carried: [APIRequest] = []
            for id in ordered {
                for index in collections.indices where index != targetIdx {
                    if let removed = collections[index].removeRequest(id: id) {
                        carried.append(removed)
                        break
                    }
                }
            }
            // 目标集合里选中的请求交给 Core 移动（树内移除再追加到目标分组末尾）
            if collections[targetIdx].move(requests: Set(ordered), intoGroup: groupID) {
                moved = true
            }
            for request in carried {
                if collections[targetIdx].appendRequest(request, toGroup: groupID) {
                    moved = true
                }
            }
            return moved
        }
        guard ok else { return false }
        if let groupID {
            collapsedCollectionIDs.remove(groupID)
            let groupName = collections.first(where: { $0.id == collectionID })?.group(withID: groupID)?.name
            message = groupName.map { L10n.t("已移动到分组「\($0)」", "Moved to group “\($0)”") } ?? L10n.t("已移动到分组", "Moved to group")
        } else {
            collapsedCollectionIDs.remove(collectionID)
            let collectionName = collections.first(where: { $0.id == collectionID })?.name ?? ""
            message = L10n.t("已移动到集合「\(collectionName)」", "Moved to collection “\(collectionName)”")
        }
        selectAfterAction(ordered, preferredPrimary: primaryRequestID.flatMap { ordered.contains($0) ? $0 : nil })
        return true
    }

    /// 把选中的请求移出所在分组（回到分组所在的层级，只上移一层；可撤销）。
    @discardableResult
    func ungroupRequests(ids: Set<UUID>) -> Bool {
        guard !ids.isEmpty, store != nil else { return false }
        let ordered = orderedRequestIDs(from: ids)
        flushDraftQuietly()
        let ok = applyCollectionChange(named: L10n.t("移出分组", "Remove from Group")) { collections in
            var changed = false
            for index in collections.indices {
                if collections[index].ungroup(ids: ids) {
                    changed = true
                }
            }
            return changed
        }
        if ok {
            message = L10n.t("已移出分组", "Removed from group")
            selectAfterAction(ordered, preferredPrimary: primaryRequestID.flatMap { ordered.contains($0) ? $0 : nil })
        }
        return ok
    }

    /// 拖拽排序：把若干请求插到 `targetID` 前面（同集合或跨集合都行；可撤销）。
    @discardableResult
    func moveRequests(ids: Set<UUID>, before targetID: UUID) -> Bool {
        let ordered = orderedRequestIDs(from: ids).filter { $0 != targetID }
        guard !ordered.isEmpty, store != nil else { return false }
        flushDraftQuietly()
        let ok = applyCollectionChange(named: L10n.t("移动请求", "Move Request")) { collections in
            guard let targetIdx = collections.firstIndex(where: { $0.request(withID: targetID) != nil }) else { return false }
            var movedAny = false
            for id in ordered {
                var carried: APIRequest?
                for index in collections.indices {
                    if let removed = collections[index].removeRequest(id: id) {
                        carried = removed
                        break
                    }
                }
                guard let request = carried else { continue }
                if collections[targetIdx].insertRequest(request, before: targetID) {
                    movedAny = true
                } else {
                    // 兜底：目标突然不见了就放目标集合顶层末尾，别把请求弄丢
                    _ = collections[targetIdx].appendRequest(request, toGroup: nil)
                    movedAny = true
                }
            }
            return movedAny
        }
        if ok {
            selectAfterAction(ordered, preferredPrimary: primaryRequestID.flatMap { ordered.contains($0) ? $0 : nil })
        }
        return ok
    }

    /// 拖拽排序：把一条请求插到 `targetID` 前面（`moveRequests(ids:before:)` 的单条入口）。
    @discardableResult
    func moveRequest(id: UUID, before targetID: UUID) -> Bool {
        moveRequests(ids: [id], before: targetID)
    }

    /// 拖到集合标题上：把一条请求移到该集合顶层末尾。
    @discardableResult
    func moveRequest(id: UUID, toEndOfCollection collectionID: UUID) -> Bool {
        moveRequests(ids: [id], intoGroup: nil, inCollection: collectionID)
    }

    /// 选中的请求里有没有在分组里的（决定「移出分组」是否可用）。
    func hasGroupedSelection(_ ids: Set<UUID>) -> Bool {
        guard !ids.isEmpty else { return false }
        for collection in collections {
            for entry in collection.flattenedRequests()
            where ids.contains(entry.request.id) && !entry.path.isEmpty {
                return true
            }
        }
        return false
    }

    /// 某条请求所在集合的 id。
    func collectionID(containing requestID: UUID) -> UUID? {
        guard let index = collectionIndex(containing: requestID) else { return nil }
        return collections[index].id
    }

    /// 某个集合里的全部分组路径（给「移动到分组 ▸」菜单）。
    func groupPaths(inCollection collectionID: UUID) -> [GroupPath] {
        collections.first(where: { $0.id == collectionID })?.groupPaths() ?? []
    }

    /// 在 Finder 里显示项目目录。
    func revealProjectInFinder() {
        guard let url = projectURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// 在 Finder 里显示这条请求所在的集合文件；找不到就退回显示项目目录。
    func revealInFinder(requestID: UUID) {
        guard let store, let index = collectionIndex(containing: requestID) else {
            revealProjectInFinder()
            return
        }
        let file = store.collectionFileURL(id: collections[index].id)
        if FileManager.default.fileExists(atPath: file.path) {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } else {
            revealProjectInFinder()
        }
    }

    /// 在 Finder 里显示某个集合文件。
    func revealInFinder(collectionID: UUID) {
        guard let store, let index = collections.firstIndex(where: { $0.id == collectionID }) else {
            revealProjectInFinder()
            return
        }
        let file = store.collectionFileURL(id: collections[index].id)
        if FileManager.default.fileExists(atPath: file.path) {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } else {
            revealProjectInFinder()
        }
    }

    // MARK: - 撤销 / 重做

    /// 撤销一步集合操作（可多步）。
    func undo() {
        guard history.canUndo else { return }
        history.undo()
        refreshUndoState()
        _ = captureVersionSnapshot(action: L10n.t("撤销", "Undo"))
    }

    /// 重做一步集合操作（可多步）。
    func redo() {
        guard history.canRedo else { return }
        history.redo()
        refreshUndoState()
        _ = captureVersionSnapshot(action: L10n.t("重做", "Redo"))
    }

    /// 菜单「撤销」：焦点在可编辑文本上时先让文本框自己撤销（保留系统「撤销键入」），
    /// 没有文本可撤销（或焦点不在文本上）才撤销集合操作。
    func performUndo() {
        if performTextUndo(redoing: false) { return }
        // 环境编辑 / 凭证管理窗口在前台时，没有文本可撤销就什么都不做，别误撤主窗口的集合操作。
        if isAuxiliaryEditorKeyWindow { return }
        undo()
    }

    /// 菜单「重做」：同上，文本框优先。
    func performRedo() {
        if performTextUndo(redoing: true) { return }
        if isAuxiliaryEditorKeyWindow { return }
        redo()
    }

    /// 所有辅助窗口的 identifier（除主窗口外的独立窗口：历史 / 凭证 / 环境 / 集合·分组设置 / 导入 cURL / 帮助 / Git / 批量运行）。
    /// 在这些窗口里没有文本可撤销时，菜单 ⌘Z / ⇧⌘Z 不该去撤主窗口的集合操作（审计 Q16）。
    static let auxiliaryWindowIdentifiers: Set<String> = [
        HistoryWindow.windowIdentifier,
        CredentialManagerWindow.windowIdentifier,
        EnvironmentManagerWindow.windowIdentifier,
        HelpWindow.windowIdentifier,
        CurlImportWindow.windowIdentifier,
        VersionHistoryWindow.windowIdentifier,
        RunnerWindow.windowIdentifier,
        ScopeSettingsWindow.collectionWindowIdentifier,
        ScopeSettingsWindow.groupWindowIdentifier
    ]

    /// 纯逻辑：给定 key window 的标识，判断它是不是辅助窗口（nil / 未知标识 → false）。
    static func isAuxiliaryWindowIdentifier(_ identifier: String?) -> Bool {
        guard let identifier else { return false }
        return auxiliaryWindowIdentifiers.contains(identifier)
    }

    /// 当前 key window 是不是辅助窗口（不在辅助窗口里时菜单撤销才落到主窗口集合操作）。
    private var isAuxiliaryEditorKeyWindow: Bool {
        Self.isAuxiliaryWindowIdentifier(NSApp.keyWindow?.identifier?.rawValue)
    }

    private func performTextUndo(redoing: Bool) -> Bool {
        guard let textView = NSApp.keyWindow?.firstResponder as? NSTextView,
              textView.isEditable,
              let manager = textView.undoManager else { return false }
        if redoing {
            guard manager.canRedo else { return false }
            manager.redo()
        } else {
            guard manager.canUndo else { return false }
            manager.undo()
        }
        return true
    }

    private func refreshUndoState() {
        canUndo = history.canUndo
        canRedo = history.canRedo
        let undoName = history.undoActionName
        let redoName = history.redoActionName
        undoMenuTitle = canUndo && !undoName.isEmpty
            ? L10n.t("撤销\(undoName)", "Undo \(undoName)")
            : L10n.t("撤销", "Undo")
        redoMenuTitle = canRedo && !redoName.isEmpty
            ? L10n.t("重做\(redoName)", "Redo \(redoName)")
            : L10n.t("重做", "Redo")
    }

    // MARK: - 单父树不变量（同一请求 / 分组只能属于一个位置）

    /// 当前内存里全部集合树的完整性告警（空数组 = 单父树完好）。测试 / 自检用。
    func treeIntegrityIssues() -> [TreeIntegrityIssue] {
        CollectionGroup.treeIntegrityIssues(in: collections)
    }

    /// 归一修复时给用户的提示（进 `warnings`，界面上方的告警条会显示）。
    private func noteIntegrityRepair() {
        let text = L10n.t(
            "发现重复的分组 / 请求条目（同一请求只能属于一个位置），已只保留第一次出现的那处。",
            "Found duplicate group / request entries (a request can only belong to one place); only the first occurrence of each was kept."
        )
        if !warnings.contains(text) { warnings.append(text) }
    }

    /// DEBUG 断言：树是单父树（重复 id / 多父 / 分组请求撞 id 都会触发断言）。
    private func assertTreeIntegrity(_ collections: [CollectionGroup], file: StaticString = #fileID, line: UInt = #line) {
        #if DEBUG
        let issues = CollectionGroup.treeIntegrityIssues(in: collections)
        assert(issues.isEmpty, "集合树不是单父树：\(issues.map(\.description).joined(separator: "; "))", file: file, line: line)
        #endif
    }

    /// 集合 / 分组设置的完整路径文本（面包屑）：「集合 / 分组 / 子分组」；集合目标就是集合名。
    /// 找不到集合 / 分组返回 nil。
    func scopeBreadcrumb(collectionID: UUID, groupID: UUID? = nil) -> String? {
        guard let collection = collections.first(where: { $0.id == collectionID }) else { return nil }
        guard let groupID else { return collection.name }
        guard let names = collection.pathOfGroup(id: groupID) else { return nil }
        return ([collection.name] + names).joined(separator: " / ")
    }

    // MARK: - 集合树改动的公共流程

    /// 执行一次可撤销的集合树改动：改动成功后写盘、记录撤销快照（改动前的状态）、刷新侧栏。
    /// `body` 返回是否改了东西；改完和原来一样（比如原地移动）不算成功，不记撤销。
    @discardableResult
    func applyCollectionChange(named actionName: String, _ body: (inout [CollectionGroup]) -> Bool) -> Bool {
        guard let store else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return false
        }
        var updated = collections
        guard body(&updated), updated != collections else { return false }
        // 单父树不变量（最后一道闸）：任何操作的结果都归一成"每个分组 / 请求只出现在一处"，
        // 重复的只保留第一次出现（正常操作走不到这里；走到了说明某条路径有 bug，见 DEBUG 断言）。
        let normalized = CollectionGroup.dedupedCollections(updated)
        if normalized != updated {
            noteIntegrityRepair()
            updated = normalized
        }
        assertTreeIntegrity(updated)
        // 只保存内容有变化的集合；全部写盘成功才提交到内存，避免内存和磁盘不一致
        do {
            for collection in updated {
                if let old = collections.first(where: { $0.id == collection.id }), old == collection { continue }
                try store.save(collection: collection)
            }
            // 被整个移除的集合（删除集合）：把集合文件从磁盘删掉，否则重开项目又会被读回来；
            // 撤销时 restore() 按撤销快照写回集合文件（省了这里的逆操作）。写盘失败时不动磁盘。
            let updatedIDs = Set(updated.map(\.id))
            for collection in collections where !updatedIDs.contains(collection.id) {
                try store.delete(collectionID: collection.id)
            }
        } catch {
            message = L10n.t("保存失败：\(describe(error))", "Failed to save: \(describe(error))")
            return false
        }
        let snapshot = WorkspaceSnapshot(
            collections: collections,
            selectedRequestIDs: selectedRequestIDs,
            primaryRequestID: primaryRequestID
        )
        history.record(snapshot, actionName: actionName)
        collections = updated
        rebuildSidebar()
        refreshUndoState()
        // 版本历史：每个明确动作（导入 / 删除 / 重命名 / 移动 …）立即新建一条带动作名的快照。
        _ = captureVersionSnapshot(action: actionName)
        return true
    }

    /// 撤销 / 重做恢复快照：写回有变化的集合文件、恢复选区和主项、同步草稿、刷新侧栏。
    private func restore(_ snapshot: WorkspaceSnapshot) {
        guard let store else { return }
        // 撤销 / 重做恢复的快照也过一遍单父归一（快照本身来自已归一的 in-memory 状态，正常是幂等的）
        let snapshotCollections = CollectionGroup.dedupedCollections(snapshot.collections)
        var writeError: String?
        for collection in snapshotCollections {
            if let current = collections.first(where: { $0.id == collection.id }), current == collection { continue }
            do {
                try store.save(collection: collection)
            } catch {
                writeError = describe(error)
            }
        }
        // 快照里没有的集合（撤销「导入 OpenAPI / 导入 Postman」这类新增集合的操作）连文件一起删掉，
        // 否则重新打开项目时 listCollections 又会把它读回来。写快照失败时不动磁盘，避免丢数据。
        if writeError == nil {
            for collection in collections where !snapshotCollections.contains(where: { $0.id == collection.id }) {
                try? store.delete(collectionID: collection.id)
            }
        }
        collections = snapshotCollections
        editingSidebarID = nil
        rebuildSidebar()
        if let writeError {
            message = L10n.t("撤销后保存失败：\(writeError)", "Failed to save after undo: \(writeError)")
        }

        let validIDs = snapshot.selectedRequestIDs.filter { requestExists(id: $0) }
        let restoredPrimary: UUID? = {
            if let primary = snapshot.primaryRequestID, validIDs.contains(primary) { return primary }
            let ordered = sidebarSections.flatMap { $0.requests.map(\.id) }
            return ordered.first(where: { validIDs.contains($0) })
        }()

        isApplyingSelection = true
        if selectedRequestIDs != validIDs {
            selectedRequestIDs = validIDs
        }
        isApplyingSelection = false

        if primaryRequestID != restoredPrimary {
            primaryRequestID = restoredPrimary   // didSet → loadDraftFromSelection()
        } else if let restoredPrimary, let restored = request(withID: restoredPrimary) {
            if draftID == restoredPrimary, draftIsPersisted {
                if draftName != restored.name { draftName = restored.name }
                // 撤销 / 重做可能把示例改回去了（保存 / 删除 / 重命名示例都记撤销）：草稿的示例列表跟着集合树同步。
                if draftExamples != restored.examples { draftExamples = restored.examples }
                if let selected = selectedResponseExampleID, !draftExamples.contains(where: { $0.id == selected }) {
                    selectedResponseExampleID = nil
                }
            } else {
                loadDraftFromSelection()
            }
        } else if restoredPrimary == nil {
            resetDraft()
        }
        // 撤销后同样触发自动保存（草稿与集合状态对齐）
        scheduleAutosave()
        // 集合 / 分组默认值（变量 / 请求头 / 认证）可能被撤销改了：变量提示重算。
        scheduleVariableHintRefresh()
        refreshUndoState()
    }

    // MARK: - 集合 / 分组设置（变量 / 默认请求头 / 默认认证）

    /// 保存集合级默认值（变量 / 默认请求头 / 默认认证）：走 `applyCollectionChange`（可撤销 + 落盘），
    /// secret 变量由 `ProjectStore.save(collection:)` 自动拆分到本机 `.trequest/secrets.json`。
    /// nil / 空数组 / `.none` 归一成 nil（编码不写键）。没有实际改动时返回 false。
    @discardableResult
    func saveCollectionSettings(
        collectionID: UUID,
        variables: [KeyValueItem],
        headers: [KeyValueItem],
        auth: APIAuthRef
    ) -> Bool {
        let ok = applyCollectionChange(named: L10n.t("修改集合设置", "Change Collection Settings")) { collections in
            guard let index = collections.firstIndex(where: { $0.id == collectionID }) else { return false }
            collections[index].variables = variables.isEmpty ? nil : variables
            collections[index].headers = headers.isEmpty ? nil : headers
            collections[index].auth = auth.isNone ? nil : auth
            return true
        }
        if ok { scheduleVariableHintRefresh() }
        return ok
    }

    /// 保存分组级默认值（变量 / 默认请求头 / 默认认证）：写进递归分组载荷，走 `applyCollectionChange` 可撤销。
    @discardableResult
    func saveGroupSettings(
        collectionID: UUID,
        groupID: UUID,
        variables: [KeyValueItem],
        headers: [KeyValueItem],
        auth: APIAuthRef
    ) -> Bool {
        let ok = applyCollectionChange(named: L10n.t("修改分组设置", "Change Group Settings")) { collections in
            guard let index = collections.firstIndex(where: { $0.id == collectionID }) else { return false }
            return collections[index].updateGroupSettings(
                id: groupID,
                variables: variables,
                headers: headers,
                auth: auth
            )
        }
        if ok { scheduleVariableHintRefresh() }
        return ok
    }

    // MARK: - 集合树内部工具

    private func request(withID id: UUID) -> APIRequest? {
        for collection in collections {
            if let match = collection.request(withID: id) {
                return match
            }
        }
        return nil
    }

    private func collectionIndex(containing requestID: UUID) -> Int? {
        collections.firstIndex { collection in
            collection.request(withID: requestID) != nil
        }
    }

    // MARK: - 环境（切换 / 增删改 / 变量）

    /// 当前环境。
    var selectedEnvironment: APIEnvironment? {
        guard let id = selectedEnvironmentID else { return nil }
        return environments.first { $0.id == id }
    }

    /// 当前草稿 + 当前环境下没解析出来的占位符（**缓存值**；nil 表示全都能解析）。
    ///
    /// 靠 `scheduleVariableHintRefresh()` 在草稿 / 环境 / 上下文 / 凭证列表变化后 0.3 秒防抖算一次
    /// （`refreshVariableHintNow()` 立刻算），视图只读这个缓存值——不在 SwiftUI `body` 里逐键重算（审计 Q2）。
    ///
    /// 诊断走 `presence:`（`credentialSummaries` 的内存快照）：只判凭证在不在 / 类型能不能注入，
    /// **不解密**（不读 vault 文件、不碰主密钥，N3）。运行时上下文覆盖同名环境变量（context > 环境）。
    @Published private(set) var draftVariableHint: String?

    /// 凭证存在性表（内存元数据，`refreshCredentialState()` 时更新；不解密）。
    var credentialPresence: CredentialPresenceProviding {
        CredentialPresenceTable(summaries: credentialSummaries)
    }

    /// 立刻重算变量提示（载入草稿 / 换环境 / 单测用）。
    func refreshVariableHintNow() {
        variableHintTask?.cancel()
        variableHintTask = nil
        let hint = RequestPreparer.diagnose(
            draftRequest(),
            environment: selectedEnvironment,
            overrides: contextVariables,
            inheritance: draftIsPersisted ? inheritance(forRequestID: draftID) : nil,
            presence: credentialPresence
        ).hint
        if draftVariableHint != hint { draftVariableHint = hint }
    }

    /// 0.3 秒防抖重算变量提示（草稿字段 / 环境 / 上下文 / 凭证变化后调）。
    func scheduleVariableHintRefresh() {
        variableHintTask?.cancel()
        variableHintTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self else { return }
            self.refreshVariableHintNow()
        }
    }

    // MARK: - 凭证（用户级 vault + 项目 refs.json）

    /// 单测 / 内嵌用：换掉凭证仓库目录与主密钥来源（在读写凭证之前调用；不会碰真实 Keychain）。
    func configureCredentialVault(directory: URL, masterKeyProvider: MasterKeyProviding) {
        credentialVaultDirectory = directory
        credentialMasterKeyProvider = masterKeyProvider
        refreshCredentialState()
    }

    /// 当前凭证仓库（轻量对象，无内部缓存；主密钥由 provider 自己缓存）。
    private var credentialVault: CredentialVault {
        CredentialVault(directoryURL: credentialVaultDirectory, keyProvider: credentialMasterKeyProvider)
    }

    /// 给 `RequestPreparer` / `AuthInjector` 用的凭证来源（按 id 解密取真值）。
    var credentialLookup: CredentialProviding { credentialVault }

    /// 重新读一遍凭证仓库元数据（不需要主密钥）。
    func refreshCredentialState() {
        let snapshot = credentialVault.snapshot()
        credentialSummaries = snapshot.credentials
        credentialWarnings = snapshot.warnings
        scheduleVariableHintRefresh()
    }

    func credentialSummary(id: String) -> CredentialSummary? {
        credentialSummaries.first { $0.id == id }
    }

    func credentialRef(id: String) -> CredentialRef? {
        credentialRefs.first { $0.id == id }
    }

    /// 凭证仓库里有没有这个凭证（只看元数据，不解密、不碰主密钥）。
    func hasCredential(id: String) -> Bool {
        credentialSummaries.contains { $0.id == id }
    }

    /// 凭证管理窗口编辑用：按 id 解密取完整凭证（含明文 secret；读不出来返回 nil）。
    func credentialForEditing(id: String) -> StoredCredential? {
        credentialVault.credential(id: id)
    }

    // MARK: - OAuth2 / 自定义 HTTP 凭证（令牌刷新、系统登录、测试获取）

    /// 当前凭证（OAuth2 / 自定义 HTTP）的令牌状态摘要（**不含 token 明文**；界面显示用）。
    struct CredentialTokenStatus: Equatable {
        var hasToken: Bool
        var expiresAt: Date?
        var hasRefreshToken: Bool
        var updatedAt: Date?
        var isExpired: Bool
    }

    func credentialTokenStatus(id: String) -> CredentialTokenStatus? {
        guard let credential = credentialVault.credential(id: id) else { return nil }
        let now = credentialClock()
        switch credential.secret {
        case .oauth2(let state):
            guard let token = state.token, !token.accessToken.isEmpty else {
                return CredentialTokenStatus(hasToken: false, expiresAt: nil, hasRefreshToken: false, updatedAt: nil, isExpired: false)
            }
            return CredentialTokenStatus(
                hasToken: true,
                expiresAt: token.expiresAt,
                hasRefreshToken: (token.refreshToken?.isEmpty == false),
                updatedAt: token.updatedAt,
                isExpired: token.isExpired(now: now)
            )
        case .customHTTP(let state):
            guard let cached = state.cachedToken, !cached.accessToken.isEmpty else {
                return CredentialTokenStatus(hasToken: false, expiresAt: nil, hasRefreshToken: false, updatedAt: nil, isExpired: false)
            }
            return CredentialTokenStatus(
                hasToken: true,
                expiresAt: cached.expiresAt,
                hasRefreshToken: false,
                updatedAt: cached.fetchedAt,
                isExpired: cached.isExpired(now: now)
            )
        default:
            return nil
        }
    }

    private func makeCredentialTokenService() -> CredentialTokenService {
        CredentialTokenService(
            store: credentialVault,
            transport: credentialHTTPTransport,
            clock: credentialClock
        )
    }

    /// 批量运行用的凭证缓存（一次运行一个；与单发一致：先刷新令牌，再逐项解密，N3）。
    func makeRunnerCredentialCache() -> CredentialCache {
        CredentialCache(credentialVault, tokenService: makeCredentialTokenService())
    }

    /// 保存令牌后的刷新（更新摘要 + 变量提示；不动 `message` 以外的状态）。
    private func persistTokenUpdate(_ updated: StoredCredential) -> Bool {
        do {
            try credentialVault.save(updated)
        } catch {
            message = L10n.t("保存令牌失败：\(describe(error))", "Failed to save the token: \(describe(error))")
            return false
        }
        refreshCredentialState()
        return true
    }

    /// 发起 OAuth2 授权码 + PKCE 登录：生成 PKCE / state → 系统登录（默认 `OAuth2Authorizer`，单测注入
    /// `oauth2AuthorizeHandler`）→ 校验 state 取 code → token 端点换令牌 → 写回 vault。
    /// 回调方式：默认自定义 scheme（`trequest://oauth/callback`）；不启系统登录的自动化测试注入假回调。
    @discardableResult
    func authorizeOAuth2Credential(id: String) async -> Bool {
        guard let credential = credentialVault.credential(id: id) else {
            message = L10n.t("OAuth2 授权失败：找不到凭证", "OAuth2 authorization failed: credential not found")
            return false
        }
        guard case .oauth2(var state) = credential.secret else {
            message = L10n.t("OAuth2 授权失败：这不是 OAuth2 凭证", "OAuth2 authorization failed: this is not an OAuth2 credential")
            return false
        }
        let configuration = state.configuration
        if let issue = configuration.validationError {
            message = L10n.t("OAuth2 授权失败：\(issue)", "OAuth2 authorization failed: \(issue)")
            return false
        }
        let redirect = configuration.redirectURI.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let callbackScheme = OAuth2Redirect.callbackScheme(for: redirect) else {
            message = L10n.t(
                "OAuth2 授权失败：界面授权目前使用自定义 scheme 回调（例如 trequest://oauth/callback）；loopback HTTP 回调请用 OAuth2LoopbackServer",
                "OAuth2 authorization failed: interactive authorization currently uses a custom-scheme callback (for example trequest://oauth/callback); use OAuth2LoopbackServer for a loopback HTTP callback"
            )
            return false
        }
        let pkce = OAuth2PKCE.generate()
        let stateToken = OAuth2PKCE.generateState()
        let authorizationURL: URL
        do {
            authorizationURL = try OAuth2Client.authorizationURL(
                configuration: configuration,
                codeChallenge: pkce.codeChallenge,
                state: stateToken
            )
        } catch {
            message = L10n.t("OAuth2 授权失败：\(describe(error))", "OAuth2 authorization failed: \(describe(error))")
            return false
        }
        let callbackURL: URL
        do {
            if let handler = oauth2AuthorizeHandler {
                callbackURL = try await handler(authorizationURL, callbackScheme)
            } else {
                let authorizer = OAuth2Authorizer()
                callbackURL = try await authorizer.authorize(authorizationURL: authorizationURL, callbackURLScheme: callbackScheme)
            }
        } catch {
            message = L10n.t("OAuth2 授权失败：\(describe(error))", "OAuth2 authorization failed: \(describe(error))")
            return false
        }
        let code: String
        do {
            code = try OAuth2Callback.parse(callbackURL: callbackURL, expectedState: stateToken)
        } catch {
            message = L10n.t("OAuth2 授权失败：\(describe(error))", "OAuth2 authorization failed: \(describe(error))")
            return false
        }
        let client = OAuth2Client(transport: credentialHTTPTransport, clock: credentialClock)
        do {
            let token = try await client.exchangeCode(
                configuration: configuration,
                code: code,
                codeVerifier: pkce.codeVerifier,
                redirectURI: redirect
            )
            state.token = token
            var updated = credential
            updated.secret = .oauth2(state)
            updated.updatedAt = credentialClock()
            guard persistTokenUpdate(updated) else { return false }
            let suffix = token.expiresAt.map { L10n.t("，有效期至 \(CredentialFormatting.timestamp($0))", ", valid until \(CredentialFormatting.timestamp($0))") } ?? ""
            message = L10n.t("OAuth2 授权成功，令牌已保存\(suffix)", "OAuth2 authorization succeeded — the token has been saved\(suffix)")
            return true
        } catch {
            message = L10n.t("OAuth2 换取令牌失败：\(describe(error))", "OAuth2 token exchange failed: \(describe(error))")
            return false
        }
    }

    /// 强制刷新 OAuth2 / 自定义 HTTP 凭证的令牌（OAuth2 需要 refresh_token；自定义 HTTP 重新请求本地端点）。
    @discardableResult
    func refreshOAuth2Credential(id: String) async -> Bool {
        guard let credential = credentialVault.credential(id: id) else {
            message = L10n.t("刷新令牌失败：找不到凭证", "Failed to refresh the token: credential not found")
            return false
        }
        guard credential.kind == .oauth2 || credential.kind == .customHTTP else {
            message = L10n.t("只有 OAuth2 / 自定义 HTTP 凭证可以刷新令牌", "Only OAuth2 and custom HTTP credentials can refresh tokens")
            return false
        }
        let service = makeCredentialTokenService()
        if let updated = await service.refresh(credential: credential) {
            refreshCredentialState()
            let name = credential.name.isEmpty ? id : credential.name
            let status = credentialTokenStatus(id: id)
            var suffix = ""
            if let expiresAt = status?.expiresAt ?? nil {
                suffix = L10n.t("，有效期至 \(CredentialFormatting.timestamp(expiresAt))", ", valid until \(CredentialFormatting.timestamp(expiresAt))")
            }
            message = L10n.t("已刷新凭证「\(name)」的令牌\(suffix)", "Refreshed the token for credential “\(name)”\(suffix)")
            _ = updated
            return true
        }
        let reason = await service.lastError(for: id) ?? L10n.t("刷新失败", "Refresh failed")
        message = L10n.t("刷新令牌失败：\(reason)", "Failed to refresh the token: \(reason)")
        return false
    }

    /// 清除 OAuth2 / 自定义 HTTP 凭证缓存的令牌（保留配置）。
    @discardableResult
    func clearCredentialToken(id: String) -> Bool {
        guard let credential = credentialVault.credential(id: id) else {
            message = L10n.t("清除令牌失败：找不到凭证", "Failed to clear the token: credential not found")
            return false
        }
        var updated = credential
        switch credential.secret {
        case .oauth2(var state):
            state.token = nil
            updated.secret = .oauth2(state)
        case .customHTTP(var state):
            state.cachedToken = nil
            updated.secret = .customHTTP(state)
        default:
            message = L10n.t("这种凭证没有可清除的令牌", "This kind of credential has no token to clear")
            return false
        }
        updated.updatedAt = credentialClock()
        guard persistTokenUpdate(updated) else { return false }
        let name = credential.name.isEmpty ? id : credential.name
        message = L10n.t("已清除凭证「\(name)」的令牌", "Cleared the token for credential “\(name)”")
        return true
    }

    /// 自定义 HTTP 凭证「测试获取」：请求本地端点拉一次 token，成功就把 token 缓存写回 vault；
    /// 提示只显示过期时间，绝不显示 token 明文。
    @discardableResult
    func testFetchCustomHTTPCredential(id: String) async -> Bool {
        guard let credential = credentialVault.credential(id: id) else {
            message = L10n.t("测试获取失败：找不到凭证", "Test fetch failed: credential not found")
            return false
        }
        guard case .customHTTP(var state) = credential.secret else {
            message = L10n.t("测试获取失败：这不是自定义 HTTP 凭证", "Test fetch failed: this is not a custom HTTP credential")
            return false
        }
        let fetcher = CustomHTTPCredentialFetcher(transport: credentialHTTPTransport, clock: credentialClock)
        do {
            let token = try await fetcher.fetchToken(configuration: state.configuration, now: credentialClock())
            state.cachedToken = token
            var updated = credential
            updated.secret = .customHTTP(state)
            updated.updatedAt = credentialClock()
            guard persistTokenUpdate(updated) else { return false }
            if let expiresAt = token.expiresAt {
                message = L10n.t("成功（token 已存，过期时间 \(CredentialFormatting.timestamp(expiresAt))）", "Success (token stored, expires \(CredentialFormatting.timestamp(expiresAt)))")
            } else {
                message = L10n.t("成功（token 已存，无过期时间）", "Success (token stored, no expiry)")
            }
            return true
        } catch {
            message = L10n.t("测试获取失败：\(describe(error))", "Test fetch failed: \(describe(error))")
            return false
        }
    }

    /// 按当前环境 + 凭证仓库准备当前草稿（发送前走同一条路；单测可直接调，不发网络）。
    func preparedDraft() throws -> RequestPreparation {
        try RequestPreparer.prepare(
            draftRequest(),
            environment: selectedEnvironment,
            overrides: contextVariables,
            inheritance: draftIsPersisted ? inheritance(forRequestID: draftID) : nil,
            credentials: CredentialCache(credentialVault),
            bodyStorageDirectory: responseCacheDirectory(),
            projectDirectory: projectURL
        )
    }

    /// 保存凭证：写用户级 vault；有打开项目时把元数据引用写进 `credentials/refs.json`（无明文）。
    @discardableResult
    func saveCredential(_ credential: StoredCredential) -> Bool {
        do {
            try credentialVault.save(credential)
        } catch {
            message = L10n.t("保存凭证失败：\(describe(error))", "Failed to save credential: \(describe(error))")
            return false
        }
        var updatedRefs = credentialRefs
        let ref = credential.ref
        if let index = updatedRefs.firstIndex(where: { $0.id == credential.id }) {
            updatedRefs[index] = ref
        } else {
            updatedRefs.append(ref)
        }
        if let store {
            do {
                try store.save(credentialRefs: updatedRefs)
            } catch {
                refreshCredentialState()
                message = L10n.t("凭证已保存，但更新项目凭证引用失败：\(describe(error))", "The credential was saved, but updating the project's credential references failed: \(describe(error))")
                return false
            }
            credentialRefs = updatedRefs
        }
        refreshCredentialState()
        message = L10n.t("已保存凭证「\(credential.name)」", "Saved credential “\(credential.name)”")
        return true
    }

    /// 删除凭证：从 vault 删密文，并从本项目 `credentials/refs.json` 移除引用。
    /// 引用它的请求（`APIAuthRef.credentialRef(id)`）保留原 id，界面显示「凭证已删除」，可改选别的。
    @discardableResult
    func deleteCredential(id: String) -> Bool {
        let displayName = credentialSummary(id: id)?.name ?? credentialRef(id: id)?.name ?? id
        do {
            try credentialVault.delete(id: id)
        } catch {
            message = L10n.t("删除凭证失败：\(describe(error))", "Failed to delete credential: \(describe(error))")
            return false
        }
        var updatedRefs = credentialRefs
        updatedRefs.removeAll { $0.id == id }
        if let store, updatedRefs != credentialRefs {
            do {
                try store.save(credentialRefs: updatedRefs)
            } catch {
                refreshCredentialState()
                message = L10n.t("凭证已删除，但更新项目凭证引用失败：\(describe(error))", "The credential was deleted, but updating the project's credential references failed: \(describe(error))")
                return false
            }
            credentialRefs = updatedRefs
        }
        refreshCredentialState()
        message = L10n.t("已删除凭证「\(displayName)」", "Deleted credential “\(displayName)”")
        return true
    }

    /// 打开凭证管理窗口并新建一条空白凭证草稿。
    func requestNewCredential() {
        newCredentialRequestToken += 1
        CredentialManagerWindow.show(model: self)
    }

    func environment(withID id: UUID) -> APIEnvironment? {
        environments.first { $0.id == id }
    }

    /// 切换当前环境（nil = 无环境）。立即生效并记住（写 `.trequest/state.json`）。
    func selectEnvironment(_ id: UUID?) {
        if let id, !environments.contains(where: { $0.id == id }) { return }
        selectedEnvironmentID = id
    }

    private func persistSelectedEnvironment() {
        persistLocalState()
    }

    /// 把 `.trequest/state.json` 里的本地状态整份写盘：选中环境 + 运行时上下文变量 + 批量运行配置草稿（互不覆盖）。
    func persistLocalState() {
        guard !isApplyingProjectState, let store else { return }
        do {
            try store.saveLocalState(ProjectLocalState(
                selectedEnvironmentID: selectedEnvironmentID,
                contextVariables: contextVariables,
                runnerDraft: runnerDraftInitialized ? currentRunnerDraftState() : nil
            ))
        } catch {
            message = L10n.t("记住环境选择失败：\(describe(error))", "Failed to remember the environment selection: \(describe(error))")
        }
    }

    /// 新建环境（默认名，重名自动编号）：写 `environments/<id>.json`、加进列表并返回新环境 id。
    @discardableResult
    func addEnvironment(named name: String = EnvironmentEditing.defaultName) -> UUID? {
        guard let store else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return nil
        }
        var updated = environments
        let environment = EnvironmentEditing.addEnvironment(named: name, to: &updated)
        do {
            try store.save(environment: environment)
        } catch {
            message = L10n.t("保存环境失败：\(describe(error))", "Failed to save environment: \(describe(error))")
            return nil
        }
        environments = EnvironmentEditing.sorted(updated)
        message = L10n.t("已新建环境「\(environment.name)」", "Created environment “\(environment.name)”")
        _ = captureVersionSnapshot(action: L10n.t("新建环境", "New Environment"))
        return environment.id
    }

    /// 重命名环境：id 与文件名不变；重名自动编号；名字没变 / 空名返回 false。
    @discardableResult
    func renameEnvironment(id: UUID, to newName: String) -> Bool {
        guard let store else { return false }
        var updated = environments
        guard EnvironmentEditing.renameEnvironment(id: id, to: newName, in: &updated),
              let renamed = updated.first(where: { $0.id == id }) else { return false }
        do {
            try store.save(environment: renamed)
        } catch {
            message = L10n.t("保存环境失败：\(describe(error))", "Failed to save environment: \(describe(error))")
            return false
        }
        pendingEnvironmentSaveIDs.remove(id)
        environments = EnvironmentEditing.sorted(updated)
        message = L10n.t("已重命名为「\(renamed.name)」", "Renamed to “\(renamed.name)”")
        _ = captureVersionSnapshot(action: L10n.t("重命名环境", "Rename Environment"))
        return true
    }

    /// 删除环境：删 `environments/<id>.json`、从列表移除；删的是当前环境就回到「无环境」并记住。
    @discardableResult
    func deleteEnvironment(id: UUID) -> Bool {
        guard let store else { return false }
        var updated = environments
        guard let removed = EnvironmentEditing.removeEnvironment(id: id, from: &updated) else { return false }
        _ = captureVersionSnapshot(action: L10n.t("删除前", "Before Delete"))
        do {
            try store.delete(environmentID: id)
        } catch {
            message = L10n.t("删除环境失败：\(describe(error))", "Failed to delete environment: \(describe(error))")
            return false
        }
        pendingEnvironmentSaveIDs.remove(id)
        environments = EnvironmentEditing.sorted(updated)
        if selectedEnvironmentID == id {
            selectedEnvironmentID = nil
        }
        message = L10n.t("已删除环境「\(removed.name)」", "Deleted environment “\(removed.name)”")
        _ = captureVersionSnapshot(action: L10n.t("删除环境", "Delete Environment"))
        return true
    }

    /// 环境变量表改了：立刻更新内存（界面即时反映），0.5 秒防抖后写盘（自动保存，同草稿的 autosave 思路）。
    func setEnvironmentVariables(id: UUID, _ variables: [KeyValueItem]) {
        guard let index = environments.firstIndex(where: { $0.id == id }),
              environments[index].variables != variables else { return }
        environments[index].variables = variables
        scheduleEnvironmentSave(id: id)
    }

    private func scheduleEnvironmentSave(id: UUID) {
        guard store != nil else { return }
        pendingEnvironmentSaveIDs.insert(id)
        environmentSaveTask?.cancel()
        environmentSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let self else { return }
            self.flushEnvironmentSaves()
        }
    }

    /// 立刻把还没落盘的环境变量改动写掉（关编辑窗口 / 换项目前调用）。
    func flushEnvironmentSaves() {
        environmentSaveTask?.cancel()
        environmentSaveTask = nil
        let ids = pendingEnvironmentSaveIDs
        pendingEnvironmentSaveIDs.removeAll()
        guard let store, !ids.isEmpty else { return }
        var didWrite = false
        for id in ids {
            // 已经删掉的环境不写；以内存里的最新内容为准。
            guard let environment = environments.first(where: { $0.id == id }) else { continue }
            do {
                try store.save(environment: environment)
                didWrite = true
            } catch {
                message = L10n.t("保存环境失败：\(describe(error))", "Failed to save environment: \(describe(error))")
            }
        }
        if didWrite {
            _ = captureVersionSnapshot(action: L10n.t("修改环境", "Edit Environment"), coalescable: true)
        }
    }

    // MARK: - cURL 导入 / 复制为 cURL

    /// 解析 cURL 命令并导入成一条请求：
    /// - 加进「当前集合」——主选中请求（没有就取第一条选中的）所在集合 → 第一个集合 → 新建「默认集合」；
    /// - 导入后选中它（编辑器切到它、展开所在集合），写入项目文件、可 ⌘Z 撤销；
    /// - 解析提示（不支持的选项、-u 明文提醒等）放在返回值的 warnings 里，由导入窗口显示。
    /// 解析失败 / 没有打开项目时不动项目，返回 `.failed(错误列表)`。
    @discardableResult
    func importCurl(_ text: String) -> CurlImportOutcome {
        let parsed = CurlParser.parse(text)
        guard parsed.errors.isEmpty, let parsedRequest = parsed.request else {
            return .failed(parsed.errors.isEmpty ? [L10n.t("无法解析这条 cURL 命令", "Could not parse this cURL command")] : parsed.errors)
        }
        guard store != nil else {
            return .failed([L10n.t("请先新建或打开一个项目", "Create or open a project first")])
        }
        flushDraftQuietly()

        let anchorID = primaryRequestID ?? selectedRequestIDs.first
        let request = parsedRequest
        var targetCollectionID: UUID?
        let ok = applyCollectionChange(named: L10n.t("导入 cURL", "Import cURL")) { collections in
            let index: Int
            if collections.isEmpty {
                collections.append(CollectionGroup(name: L10n.t("默认集合", "Default Collection")))
                index = 0
            } else if let anchorID, let found = collections.firstIndex(where: { $0.request(withID: anchorID) != nil }) {
                index = found
            } else {
                index = 0
            }
            collections[index].items.append(.request(request))
            targetCollectionID = collections[index].id
            return true
        }
        guard ok, let targetCollectionID else {
            return .failed([message ?? L10n.t("导入失败：没能把请求写进集合", "Import failed: the request could not be written to the collection")])
        }
        let collectionName = collections.first(where: { $0.id == targetCollectionID })?.name ?? ""
        collapsedCollectionIDs.remove(targetCollectionID)
        applySelection([request.id], primary: request.id)
        var summary = L10n.t("已导入「\(request.name)」到集合「\(collectionName)」", "Imported “\(request.name)” into collection “\(collectionName)”")
        if !parsed.warnings.isEmpty {
            summary += L10n.t("（\(parsed.warnings.count) 条提示）", " (\(parsed.warnings.count) note(s))")
        }
        message = summary
        return .imported(
            requestID: request.id,
            requestName: request.name,
            collectionName: collectionName,
            warnings: parsed.warnings
        )
    }

    /// 一条请求按当前环境解析后的 cURL 命令 + 提醒（不写剪贴板）。没有当前环境时保留 `{{变量}}` 原样。
    func curlGeneration(for request: APIRequest) -> CurlGeneration {
        CurlGenerator.generateDetailed(request, environment: selectedEnvironment)
    }

    /// 把一条已保存请求复制为 cURL 命令（用当前环境解析变量）并放到剪贴板。
    /// 如果它就是当前草稿，用编辑器里的最新内容（不必等自动保存落盘）。找不到请求返回 nil。
    @discardableResult
    func copyRequestAsCurl(id: UUID) -> CurlGeneration? {
        let request: APIRequest?
        if id == draftID, draftIsPersisted {
            request = draftRequest()
        } else {
            request = findRequest(id: id)
        }
        guard let request else { return nil }
        return copyCurlToPasteboard(curlGeneration(for: request), name: request.name)
    }

    /// 把当前草稿（编辑器里最新内容）复制为 cURL 命令并放到剪贴板。
    @discardableResult
    func copyDraftAsCurl() -> CurlGeneration? {
        guard draftIsPersisted else { return nil }
        let request = draftRequest()
        return copyCurlToPasteboard(curlGeneration(for: request), name: request.name)
    }

    /// 当前草稿是不是「GET 带请求体」——macOS 的 URLSession 会在发送前拒绝（-1103，见 `GETBodyLimit`）。
    /// 请求编辑区的提示条按它显示（GET + 非空请求体；SSE / WebSocket / GraphQL 规则见 `GETBodyLimit.applies(to:)`）。
    var draftGETBodyLimitApplies: Bool {
        guard draftIsPersisted else { return false }
        return GETBodyLimit.applies(to: draftRequest())
    }

    /// 「GET 带请求体」提示条的一键台阶：把当前草稿方法切成 POST 并立刻发送。
    ///
    /// 方法改动和工具栏的方法下拉一样直接改 `draftMethod`（不另记撤销快照），由草稿自动保存落盘；
    /// 发送中忽略（和 `send()` 的双发策略一致），按钮处也会 disable。
    func convertDraftToPostAndSend() {
        guard draftMethod == .get, !isSending else { return }
        draftMethod = .post
        scheduleAutosave()
        send()
    }

    @discardableResult
    private func copyCurlToPasteboard(_ generation: CurlGeneration, name: String) -> CurlGeneration {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(generation.command, forType: .string)
        var text = L10n.t("已复制「\(name)」的 cURL 命令", "Copied the cURL command for “\(name)”")
        if let warning = generation.warnings.first {
            text += " · \(warning)"
        }
        message = text
        return generation
    }

    // MARK: - 便利

    func describe(_ error: Error) -> String {
        // 已知传输错误（GET 带请求体被系统网络栈拒绝，-1103）→ 双语人话（含「改 POST / 复制为 cURL」的出路）。
        if let guidance = GETBodyLimit.readableMessage(for: error, english: !L10n.isChinese) {
            return guidance
        }
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }
}

// MARK: - WebSocket 发送前的簿记（状态机在 AppModel+WebSocket.swift；这里只为读 AppModel 的私有成员）

/// `beginWebSocketSend` 给 `AppModel+WebSocket.swift` 的一次 WebSocket 发送快照
///（凭证缓存 / 后台准备目录 / 网络设置 / 继承 / Cookie Jar 都在主线程取一次，不跨 await 读 AppModel）。
struct WebSocketSendEnvironment {
    let generation: Int
    let startedAt: Date
    /// 生效的超时（请求级 `timeoutOverride` > 全局设置 > 60 秒；作为握手超时）。
    let timeout: TimeInterval
    let credentials: CredentialCache
    let scriptCredentialProvider: @Sendable (String) -> String?
    let context: [String: String]
    let cacheDirectory: URL?
    let projectDirectory: URL?
    let configuration: URLSessionConfiguration
    let networkSettings: NetworkSettings
    let inheritance: RequestInheritance?
    let cookieJar: CookieJar?
}

extension AppModel {
    /// 开始一次 WebSocket 连接前的簿记：作废在途 HTTP / SSE / 旧 WS，递增发送代次，清上次响应与旧时间线，
    /// 状态置「连接中」，返回这一次发送的环境快照。逻辑本体在 `AppModel+WebSocket.swift`。
    func beginWebSocketSend(request: APIRequest) -> WebSocketSendEnvironment {
        // 兜底：调用方（send / replayHistoryEntry）都保证当前没有在途发送；万一有，旧任务直接作废。
        sendTask?.cancel()
        sendTask = nil
        sseTask?.cancel()
        sseTask = nil
        wsTask?.cancel()
        wsTask = nil
        wsSession?.cancel()
        wsSession = nil
        sendGeneration &+= 1
        let generation = sendGeneration
        responseError = nil
        response = nil
        executionResult = nil
        downloadProgress = nil
        preparationWarnings = []
        sseStream = nil
        sseBuffer.clear()
        wsMessageBuffer.clear()
        resetWebSocketEvaluation(keepingConfiguration: false)
        let startedAt = Date()
        wsStream = WebSocketStreamState(phase: .connecting, url: request.url, startedAt: startedAt)
        isSending = true

        // 超时秒数在「设置」里改（@AppStorage 键 requestTimeoutSeconds）；WS 用它当握手超时。
        let defaultTimeout: TimeInterval = RequestTimeoutLimit.effective(
            UserDefaults.standard.double(forKey: "requestTimeoutSeconds")
        )
        // 一次发送的凭证解密缓存（Q11 / N3）：同 id 只解一次，发送结束随这次调用释放。
        let tokenService = makeCredentialTokenService()
        let credentials = CredentialCache(credentialVault, tokenService: tokenService)
        let scriptCredentialProvider: @Sendable (String) -> String? = { id in
            credentials.credential(id: id)?.secretValue
        }
        return WebSocketSendEnvironment(
            generation: generation,
            startedAt: startedAt,
            timeout: request.effectiveTimeout(default: defaultTimeout),
            credentials: credentials,
            scriptCredentialProvider: scriptCredentialProvider,
            context: contextVariables,
            cacheDirectory: responseCacheDirectory(),
            projectDirectory: projectURL,
            configuration: urlSessionConfiguration,
            networkSettings: networkSettingsProvider(),
            inheritance: inheritance(forRequestID: request.id),
            cookieJar: cookieJarForSending()
        )
    }

    /// WebSocket 事件循环里发布准备阶段告警（`preparationWarnings` 的 setter 是 private）。
    func setWebSocketPreparationWarnings(_ warnings: [String]) {
        preparationWarnings = warnings
    }

    /// WebSocket 前置脚本中止时发布执行结果（`executionResult` 的 setter 是 private）。
    func setWebSocketExecutionResult(_ result: ExecutionResult?) {
        executionResult = result
    }
}
