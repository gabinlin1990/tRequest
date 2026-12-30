# Changelog

本项目遵循语义化版本（[SemVer](https://semver.org/lang/zh-CN/)）。日期为 Asia/Shanghai。
这里记开发者技术明细；面向用户的发版说明写在 `docs/RELEASE_NOTES.md`（GitHub Release 正文与 `appcast.json` 的出处）。

## [Unreleased]

### 新增（请求历史：记录 / 历史窗口 / 重放）

- **`TRequestCore/History/RequestHistoryEntry.swift`（新，纯逻辑）**：`RequestHistoryEntry`（Codable / Identifiable / Hashable）——一条历史记录 = `id` + `timestamp` + `method` + `url`（原 URL，可能含 `{{变量}}`）+ `request`（**发送那一刻的 `APIRequest` 快照**：方法 / 参数 / 请求头 / 请求体 / 认证引用）+ `finalURL`（变量解析 + query 合并后实际发出的 URL，准备失败为 nil）+ `environmentID` / `environmentName` + `statusCode` / `durationMs` / `byteCount` / `errorMessage` + `responsePreview`（文本预览）+ `responseContentType`。**不存完整响应体、不存响应头**。自定义 `init(from:)` 容忍缺字段 / 坏值 / 未知字段（缺 `request` 时用顶层 `method` / `url` 兜底合成一条，不抛错）。
  - 工厂方法：`RequestHistoryEntry.success(request:response:environment:timestamp:)`（任意状态码都算「拿到响应」，4xx/5xx 记在 `statusCode`；`byteCount` 记完整响应体大小；`responsePreview` 只留预览）与 `.failure(request:errorMessage:durationMs:environment:finalURL:timestamp:)`（`statusCode` 为 nil）。
  - `RequestHistoryPreview.make(contentType:body:characterLimit:)`：响应预览生成器——空 body / 二进制（NUL / 控制字符）/ 非法 UTF-8 → nil；文本最多 4096 个字符（`RequestHistoryEntry.previewCharacterLimit`，按 `Character` 截断）；只在最多 `limit × 4` 字节的前缀上解码（20MB 响应体也只解前 16KB），不把整个大响应拷成字符串。
  - `RequestHistoryEntry.displayURL`（`finalURL` → `url` 兜底）、`isSuccessStatus`（2xx）、`isFailure`（有 `errorMessage`）、`matches(searchText:)`（方法 / 请求名 / 原 URL / 最终 URL / 环境名 / 状态码 / 错误信息，大小写不敏感）。
  - `RequestHistoryEditing.uniqueRequestName(_:existing:)`：「载入到编辑器」新建请求时名字去重（「 2」「 3」…；空名回退「历史请求」）。
- **`TRequestCore/History/RequestHistoryStore.swift`（新）**：`.trequest/history/history.json`（`.trequest/` 已 gitignore，**不进 Git**）。
  - 格式：单个 JSON 文件 `{ "schemaVersion": 1, "entries": [ … ] }`，条目按时间倒序（新 → 旧）；编码沿用 `JSONCoding`（格式化、键排序、ISO8601 日期、不转义斜杠）。
  - 上限：`limit` 默认 **200** 条（`RequestHistoryStore.defaultLimit`），`append` / `save` 超出丢最旧；单条只存请求快照 + ≤ 4096 字符预览，不存完整响应体，所以文件大小有上界（一般几百 KB 量级），不随响应体大小膨胀。
  - API：`load()`（缺失 / 损坏 / 结构不对 → 空数组，不抛错；`{schemaVersion,entries}` 和裸数组都认；逐条解码，坏条目 / 非对象条目跳过，好条目保留；读回按时间倒序）、`append(_:) -> [RequestHistoryEntry]`（插最前、同 id 替换、裁剪、原子写）、`remove(id:)`、`clear()`（删文件）、`save(_:)`；原子写 = 同目录临时文件 + `replaceItemAt`（同 `ProjectStore` 做法）。写入失败抛 `RequestHistoryStoreError.writeFailed`。
- **App / `AppModel.swift`**：
  - `@Published private(set) var historyEntries: [RequestHistoryEntry]` + `historyStore`；`apply(store:)` 打开项目时载入（换项目跟着换），`historyLimit` 给界面文案；`urlSessionConfiguration`（默认 `.ephemeral`，单测注入 URLProtocol stub）。
  - `send()` 拆成 `startSend(request:environment:persistDraftAfterSuccess:)`：**发送成功 / 网络失败 / 请求准备失败都记一条历史**，用的是发送那一刻的 `draftRequest()` 快照（之后再改草稿不影响）；成功记状态码 / 耗时 / 字节数 / 最终 URL / 环境 / 响应预览，失败记 `errorMessage` + 墙钟耗时；**取消不记**。历史写入失败只把 `message` 改成「历史记录写入失败：…」，不打断发送（响应照常显示）。
  - `replayHistoryEntry(id:) -> Bool`：用**当前环境**重新准备并发送历史里的请求快照（不碰当前草稿），结果写进主窗口响应区并照常记一条新历史（置顶）。
  - `loadHistoryEntryIntoEditor(id:) -> UUID?`：「载入到编辑器」= 把快照作为**新请求**（新 UUID、重名自动编号）加进当前集合（主选中所在集合 → 第一个集合 → 新建「默认集合」，同「导入 cURL」规则），写盘、可 ⌘Z 撤销，选中并切到它。
  - `deleteHistoryEntry(id:)` / `clearHistory()`：写盘成功才改内存，失败只在 `message` 提示。
- **`TRequestApp/HistoryView.swift`（新）**：独立「请求历史」窗口（`HistoryWindow.show(model:)`，菜单 **显示 → 显示历史…** ⇧⌘H；写法同 `EnvironmentManagerWindow`：单例 NSWindow、关闭不释放）。
  - 左侧列表（时间倒序）：方法色块 + URL（等宽、中间截断）+ 状态码胶囊（2xx 绿 / 3xx 蓝 / 4xx·5xx 红 / 无状态码失败灰「失败」）+ 耗时 + 环境名 + 时间（今天 `HH:mm:ss` / 昨天 `昨天 HH:mm` / 今年 `M月d日 HH:mm` / 更早 `yyyy年M月d日 HH:mm`）；顶部搜索框过滤（方法 / URL / 状态码 / 环境 / 错误信息），⌘F 聚焦搜索框；空状态「还没有历史记录」；没有项目时提示先打开项目。
  - 右侧详情：请求快照（请求名 / 方法 / 原 URL / 最终 URL / 参数 / 请求头 / 请求体只读预览：raw 文本、form、multipart 分段、binary 占位）+ 响应摘要（状态码 / 耗时 / 大小 / Content-Type / 响应预览只读文本；失败显示 `errorMessage`）+ 按钮「重新发送」「载入到编辑器」。
  - 右键菜单：重新发送 / 载入到编辑器 / 删除此条 / 清空历史…；底部工具条：删除选中、清空全部（`alert` 先确认，说明文件位置与不可撤销）、计数 +「最多保留 200 条 · .trequest/history/（不进 Git）」。
  - 重放后新记录到达时自动选中列表第一条。`HistoryFormatting`（App 侧纯逻辑，单测覆盖）：时间 / 字节 / 状态色 / 请求体摘要。
- **`TRequestApp/TRequestApp.swift`**：`CommandGroup(after: .toolbar)` 在「显示」菜单加「显示历史…」（⇧⌘H，未打开项目时禁用）；`AppWindows.swift` 快捷键帮助补「显示历史… ⇧⌘H」。
- **测试**：`Tests/TRequestCoreTests/RequestHistoryStoreTests.swift` 22 项（追加倒序 + 落盘 + 重开读回、字段往返、同 id 替换、上限裁剪 3 条 / 默认 200 条、save 裁剪、坏文件 / 结构不对回退空、坏条目跳过好条目保留、缺字段容忍、裸数组、乱序文件按时间倒序、删除单条、清空删文件、预览截断 4096 / 按 Character 切 emoji / 空 / 二进制 / 非法 UTF-8、20MB 大响应性能、success 工厂（4xx、二进制、50KB 响应体文件 < 20KB）、failure 工厂、搜索匹配、请求名去重）；`Tests/TRequestAppTests/HistoryAppModelTests.swift` 12 项（发送成功记录摘要 + 预览 + 落盘 + 环境、发送时刻快照不受后续草稿改动影响、网络失败记 errorMessage、准备失败不发网络也记、取消不记、重开项目恢复历史 + 换项目隔离、重放用当前环境 + 记新历史 + 不动草稿、载入到编辑器新建请求 + 重名编号 + 落盘 + 撤销、空集合载入、删除 / 清空写盘、历史写入失败不打断发送且 message 提示、显示格式化辅助）。合计 311 → **345**（Core 280 → 302，App 31 → 43）。
- **文档**：README 增加「请求历史」一节；`docs/ARCHITECTURE.md` 新增 §10「请求历史（M1 落地）」（存储位置 / 格式 / 上限 / 不存完整响应体）。
- 验证：`bash scripts/test.sh` 345/345 绿；`xcodebuild -scheme TRequestApp build` BUILD SUCCEEDED（0 warning）。**未实机**（未启动任何 GUI）：历史窗口的列表 / 详情绘制、搜索框 ⌘F 聚焦、右键菜单与底部按钮、清空确认 alert、菜单「显示 → 显示历史…」与 ⇧⌘H 快捷键、重放后主窗口响应区刷新只能编译推断。

### 新增（cURL 导入与复制为 cURL）

- **`TRequestCore/Curl/CurlParser.swift`（新，纯逻辑、不联网、不读文件）**：`CurlParser.parse(_:) -> CurlParseResult`（`request: APIRequest?` + `warnings` + `errors`；`isSuccess`）。解析一条 `curl …` 命令成请求草稿；另有 `suggestedName(for:)`（`host/path` 摘要，解析不出 host 退回「导入的请求」）。
  - shell 词法：多行反斜杠续行（CRLF 也认），单引号、双引号（`\"` `\\` `\$` 转义，其余反斜杠原样保留）、`'\''` 转义引号、bash `$'…'` ANSI-C 引号（`\n \r \t \xHH \uHHHH \0nn` 等）、反斜杠转义、`#` 注释行、容忍开头多一个 `$ ` 提示符。
  - 支持：`-X/--request`（只认 GET / POST / PUT / PATCH / DELETE / HEAD / OPTIONS，其他方法警告忽略）；`-H/--header`（`Name: value`、`Name;` 与 `Name:` 空值、同名头都保留）；`-d/--data/--data-ascii/--data-raw/--data-binary`（字符串作为 body，多个用 `&` 连接，`@file` / 标准输入警告忽略，`--data-raw` 的 `@` 是字面量）；`--data-urlencode`（`content` / `name=content` / `=content`，百分号编码，`@file` / `name@file` 忽略）；`-F/--form`（`key=value` 文本、`key="@…"` 字面文本、`key=@path` 文件分片可带 `;type=`，`filename=` 与 `key=<file` 警告忽略）；`-G/--get`（data 拼进 URL query）；`--json`（JSON body；content-type 取显式头或 `application/json`）；`-u/--user`；`-A/--user-agent`、`-e/--referer`；`--url`；`-I/--head`；`-m/--max-time`（警告忽略）；`--compressed` / `-k/--insecure` / `-L/--location`（警告忽略）；短选项连写（`-sS`）、带值短选项贴值（`-XPOST` `-H'…'`）、长选项 `--opt=value`。
  - 不支持但认得的选项：`-o/--output` `-x/--proxy` `-U` `-E/--cert` `-b/--cookie` `-c` `-T` `-w` `-D` `-K` `--cacert` `--connect-timeout` `--retry` `--resolve` `--limit-rate` 等 → `warnings` 并跳过它的参数；未知选项也记 `warnings`（下一个参数既不是选项也不像 URL 时一并跳过）。
  - 致命错误（`request == nil`）：不是 `curl` 开头、空命令、引号/反斜杠没闭合、没有 URL、选项缺参数。
  - 方法推断：显式 `-X` > `-I` → HEAD > `-G` → GET > 有 `-d`/`-F` → POST > 默认 GET；`-d` 没带 `Content-Type` 时 body 的 contentType 记 `application/x-www-form-urlencoded`；URL 没写 scheme 自动补 `http://`；多个 URL 只用第一个并警告。
  - **`-u user:pass` 的处理**：模型里 `APIAuthRef` 只能存凭证引用 ID（M2 凭证仓库还没有地方放凭证真值），所以 `-u` 转成 `Authorization: Basic <base64(user:pass)>` 请求头（`-u user` 按 `user:` 处理）并加一条警告：base64 解码就是明文账号密码、会随请求存进项目文件，建议导入后改成 `{{变量}}` 引用。
- **`TRequestCore/Curl/CurlGenerator.swift`（新）**：`CurlGenerator.generate(_:environment:) -> String` / `generateDetailed(_:environment:) -> CurlGeneration`（`command` + `warnings`）；另有 `generate(_:preparation:)` 重载（用已解析的 `RequestPreparation`）。全部参数单引号包裹、`'` → `'\''`；首行 `curl -X POST 'url'`，其后每个头/体一行、` \` + 换行、两空格缩进；GET 无 body 省 `-X`，HEAD 用 `-I`，GET 带 body 显式 `-X GET`；不传 `environment` 用草稿原值（`{{var}}` 原样保留），传 `environment` 用变量解析后的值，没解析出来的占位符在 warnings 里提示；没显式 `Content-Type` 时补上请求体会带的那一个（multipart 不补，boundary 由 curl 生成）；`formUrlEncoded` 生成 `-d '<urlencoded 串>'`（与 tRequest 实际发出的字节一致）；`multipart` 用 `-F 'key=value'` / `-F 'file=@path;type=…'`（文本值以 `@` / `<` 开头时用双引号包住）；`binary` 用 `--data-binary '<二进制请求体 N 字节（未包含）>'` 占位并警告；`-d` 的值以 `@` 开头改用 `--data-raw`；`Authorization` / `Proxy-Authorization` 头原样带出并警告含明文凭证；空值头生成 `-H 'Name;'`。
- **App**：
  - `CurlImportView.swift`（新）：菜单「文件 → 导入 cURL…」（⇧⌘I）打开的独立窗口（参考 `EnvironmentManagerWindow` 的 NSWindow 写法）：多行 `CodeEditor` 粘贴框（等宽、占位示例）+「导入」按钮 + 状态区（错误红字 / 已导入 + 警告橙字，可选中复制）。
  - `AppModel.importCurl(_:) -> CurlImportOutcome`：解析 → 加进「当前集合」（主选中请求 / 第一条选中请求所在集合 → 第一个集合 → 新建「默认集合」），写盘、记撤销（动作名「导入 cURL」）、展开所在集合、选中并切到它（草稿载入）；解析失败或没有项目不动项目。`message` 显示「已导入「…」到集合「…」（N 条提示）」。
  - 复制为 cURL：`AppModel.curlGeneration(for:)`（按当前环境解析）、`copyRequestAsCurl(id:)`（侧栏右键单选时可用；当前草稿就是它时用编辑器里最新内容）、`copyDraftAsCurl()`（编辑器最新草稿）；写 `NSPasteboard.general`，`message` 里带第一条提醒。入口：侧栏右键「复制为 cURL」（多选时隐藏）、请求编辑区右上角「复制为 cURL」按钮、菜单「编辑 → 复制为 cURL」（⇧⌘C）。
  - **顺带修数据丢失**：草稿编辑器只支持 raw 正文，之前选中 `formUrlEncoded` / `multipart` / `binary` 请求时会把 `kindName` 当文本装进 `draftBodyText`，自动保存落盘会把请求体冲成 `"multipart"` 这类占位文本。现在 `AppModel.draftPreservedBody` 原样保留这类请求体（`draftRequest()` 原样写回），请求体 tab 对该类型显示说明（不支持在编辑器里改，会原样保存和发送）而不是可编辑框——cURL 导入的 `-F` multipart 请求靠这个不被自动保存破坏。
  - `AppWindows.swift`：快捷键帮助补「导入 cURL… ⇧⌘I」「复制为 cURL ⇧⌘C」。
- **测试**：`Tests/TRequestCoreTests/CurlParserTests.swift` 51 项（各选项组合、多行、引号/`$'…'` 转义、-G、-F、--json、--data-urlencode、-u、未知/不支持选项 warnings 与跳参数、非 curl / 空 / 未闭合引号 / 缺 URL / 缺参数报错、-X TRACE 警告、URL 补 scheme、多 URL、`--` 后位置参数、粘值短选项、`--opt=value`）；`CurlGeneratorTests.swift` 28 项（单行/多行排版、推断 Content-Type、单引号转义、query 拼接、空值头、HEAD/GET 带 body、`--data-raw`、环境解析与未解析提示、Authorization 警告、multipart / formUrlEncoded / binary、Preparation 重载与环境生成一致、生成→再解析往返 7 例：JSON POST / GET+query / multipart / form / 带环境 / 引号换行 body / 全部方法）；`Tests/TRequestAppTests/CurlImportAppModelTests.swift` 10 项（空项目新建默认集合、加到主选中请求所在集合、无选中落第一个集合、JSON 导入后草稿状态、警告透传、失败不动项目、无项目失败、multipart 草稿保存不被冲掉、按当前环境解析 / 无环境保留占位符、草稿最新编辑）。合计 222 → **311**（Core 201 → 280，App 21 → 31）。
- **文档**：README 增加「cURL 导入与复制为 cURL」一节；`docs/ARCHITECTURE.md` 补 `TRequestCore/Curl/` 目录与 M1 进度。
- 验证：`bash scripts/test.sh` 311/311 绿；`xcodebuild -scheme TRequestApp build` BUILD SUCCEEDED（0 warning）。**未实机**（未启动任何 GUI）：导入窗口的实际绘制与 Return 键行为、剪贴板写入、侧栏右键 / 菜单快捷键触发、菜单项禁用状态只做编译推断。

### 新增（JSON 请求体编辑器与响应体查看器）

- **`TRequestCore/JSON/`（新，纯逻辑、全部可单测）**：
  - `JSONTokens.swift`：`JSONTokenKind`（key / string / number / bool / null / punctuation / whitespace / invalid）、`JSONToken`（`range` 为 UTF-16 码元偏移，直接当 `NSRange` 用）、`JSONValidationResult`（`.ok` / `.error(message:line:column:)`，行列 1-based）。
  - `JSONScanner.swift`：`JSONTools.tokenize(_:)` 容错词法扫描——处理 `\"` `\\` `\/` `\b\f\n\r\t` `\uXXXX` 转义、数字文法（`-?(0|[1-9]\d*)(\.\d+)?([eE][+-]?\d+)?`）、嵌套；字符串后跟冒号判为 key；不完整 / 非法 JSON 也返回已有 token，token 首尾相接覆盖整段输入（不抛错、不崩），裸换行会把未闭合字符串截在行尾以免后续行全被染成字符串。
  - `JSONTools.swift`：**不走 `JSONSerialization`**（不重排键序、不丢数字原文/转义）——自写递归下降解析 + 序列化：`prettyJSON(_:) -> String?`（2 空格缩进、`"key": value`、空对象/数组写 `{}` `[]`、键序与重复键保留、字面量逐字保留）、`minifyJSON(_:) -> String?`（单行、字符串内部空白保留）、`validateJSON(_:) -> JSONValidationResult`（第一处错误的说明 + 行列；空内容、尾逗号、缺冒号/逗号/括号、未闭合字符串、裸控制字符、坏转义 / 坏 `\u`、坏数字、坏字面量、多余内容；嵌套上限 256 层）、`isJSONContentType(_:)`、`containsVariablePlaceholders(_:)`。
  - `ResponseBodyDisplay.swift`：`ResponseBodyDisplay.make(contentType:body:characterLimit:)` 把响应体分成 JSON / HTML / XML / 文本 / 二进制（UTF-8 解不出或有控制字符 / NUL → 二进制，`text == nil` 不显示乱码；Content-Type 含 `json` 或内容校验通过 → JSON）；截断阈值 `defaultCharacterLimit = 200_000` 字符（约 200 KB）；`prettyText` 只在「JSON + 未截断 + 校验通过」时给出；`HTTPResponse.contentType` / `headerValue(_:)` 大小写不敏感取响应头。
- **`TRequestApp/CodeTextEditor.swift`（新）**：统一代码编辑器 / 只读查看器组件——`NSTextView` 包在 `NSScrollView` 里（`CodeTextEditor: NSViewRepresentable`）：等宽字体、行号尺（`LineNumberRuler`，只画可见行、`secondaryLabelColor`、宽度按行数位数）、关掉智能引号 / 智能破折号 / 文本替换 / 自动纠错 / 拼写检查 / 自动补全 / smart insert-delete、Tab 插 2 空格（`CodeTextView.insertTab`）、系统原生选中与 `usesFindBar` 查找条（编辑器聚焦时 ⌘F 由 `performKeyEquivalent` 兜底弹查找条、⌘⇧F 触发 `onFormat`）、自带 `UndoManager`、可编辑或只读、不折行横向滚动或自动折行。
  - 绑定同步：只在 `NSTextViewDelegate.textDidChange` 把输入回写 SwiftUI 绑定；`updateNSView` 只在 `textView.string != text`（格式化 / 压缩 / 换请求 / 换响应）才重设 string 并清掉旧撤销栈，不会每敲一个字重置光标。
  - 高亮：`JSONTools.tokenize` 结果给 `textStorage` 的 attributes 上色（key 蓝 / 字符串红 / 数字紫 / 布尔橙 / null 青 / 标点次要色；系统语义色，浅深色自适应），**只改 attributes 不替换字符**、不动选区、不进撤销栈；编辑时 0.12s 防抖；中文输入法组字（`hasMarkedText`）期间跳过；文本含 `{{` 时非法 token 不染红；文本 > 200,000 UTF-16 码元（`CodeTextLimits.highlightCharacterLimit`）不做高亮，只留等宽纯文本。
  - `Components.swift`：`CodeEditor` 改为 `CodeTextEditor` 的 SwiftUI 便利包装（占位文字 + 圆角描边 + 可选 JSON 高亮 / `onFormat`）；移除旧的 `LineNumberedText`（响应体改用 `CodeTextEditor` 只读模式）。
- **请求体 JSON 编辑器（`RequestEditorView.swift`）**：请求体类型选「JSON」时——编辑器带 JSON 高亮；顶部一行小工具条「格式化（提示 ⌘⇧F）」「压缩」+ 右侧状态：`✓ JSON 有效` / `⚠ 第 n 行：错误信息`（行内小字，不弹窗；空内容不提示）；⌘⇧F 在编辑器聚焦时格式化。格式化 / 压缩直接改 `model.draftBodyText`（走现有 0.5s 防抖自动保存草稿）。**含 `{{变量}}` 占位符**（`contains("{{")`）：状态换成「含变量占位符，暂不校验」，格式化 / 压缩禁用、⌘⇧F 不生效，但高亮照常（占位符附近不染红）——占位符本来就过不了 JSON 校验，不误报。非 JSON 的纯文本请求体仍是 `CodeEditor`（等宽 + 行号 + 关智能替换，不高亮）。`DraftBodyJSONStatus` 为纯逻辑（App 侧单测）。
- **响应体查看器（`ResponsePanelView.swift`）**：响应体 tab 顶部工具条——显示方式分段（JSON 响应：`Pretty / Raw`，默认 Pretty；非 JSON：`Text / Raw`，默认 Text；换响应时重置为默认）、Content-Type 小标签（JSON / HTML / XML / Text / Binary，悬停看完整头）、右侧「复制」（复制当前显示文本）与「另存为…」（`NSSavePanel` 写响应**原始字节**，默认文件名按 Content-Type 给扩展名）。
  - Pretty：格式化文本 + JSON 高亮 + 行号（可关）；Raw：原始文本、等宽、不格式化、不高亮、带行号；Text：纯文本、等宽、自动折行、无行号、无高亮；二进制响应显示「二进制响应，N 字节」占位（不刷乱码）；空响应体显示「响应体为空」。
  - 大响应：`AppModel.bodyPreviewLimit` 20,000 → **200,000 字符**（与 `ResponseBodyDisplay.defaultCharacterLimit` 一致），超过只显示前 200,000 字符并在底部提示「仅显示前 200,000 个字符（约 200 KB，总大小 …），完整响应可点「另存为…」保存；被截断的内容不做格式化」；Pretty 只对显示出来的这段做（截断的 JSON 给不出 Pretty → 按原文显示 + JSON 高亮仍可用）。响应声明 JSON 但内容非法时 Pretty 回退原文并提示。`AppModel.responseDisplay` 在响应到达时算一次（`response` 的 `didSet`），视图 body 不重复扫描大文本；移除 `responsePreview()` / `responseWasTruncated()`。
- **测试**：`Tests/TRequestCoreTests/JSONToolsTests.swift` 33 项（保序 pretty、嵌套、空容器、数字原文 `1.0` / `1e5` / 30 位整数、转义与 Unicode 原样、重复键、幂等、minify、validate 各错误行列、token 类型 / UTF-16 偏移 / 转义 / 不完整与非法输入不崩覆盖输入、40KB 文档性能 sanity）；`ResponseBodyDisplayTests.swift` 15 项（JSON / HTML / XML / 文本 / 二进制 / 截断 / 按 Character 截断 / 响应头大小写不敏感）；`Tests/TRequestAppTests/JSONEditorSupportTests.swift` 8 项（`DraftBodyJSONStatus` 空 / 合法 / 非法行列 / 变量占位符、`bodyPreviewLimit == 200_000`、`AppModel.responseDisplay` 跟随 `response`、另存为 MIME 与默认文件名）。合计 166 → **222**（Core 153 → 201，App 13 → 21）。
- **文档**：README 增加「JSON 编辑器与响应体查看器」一节；`docs/ARCHITECTURE.md` 补代码编辑器组件 / JSON 工具所在文件的说明。
- 验证：`bash scripts/test.sh` 222/222 绿；`xcodebuild -scheme TRequestApp build` BUILD SUCCEEDED（0 warning）。**未实机**（未启动任何 GUI）：编辑器高亮 / 行号尺绘制、光标与撤销行为、⌘F 查找条、⌘⇧F 格式化、Tab 插空格、工具条按钮与 NSSavePanel、Pretty/Raw/Text 切换、中文输入法组字均只编译 + 纯逻辑单测通过。

### 新增（环境切换、变量解析与环境编辑器）### 新增（环境切换、变量解析与环境编辑器）

- **`TRequestCore/Variables/VariableResolver.swift`**：
  - 新增 `resolveDetailed(_:) -> VariableResolution`（替换文本 + `missingVariables` + `missingCredentials`，纯函数）与 `VariableDiagnostics` 收集器（`resolve` 时顺便攒未解析占位符，供 `RequestPreparer` 用）；`resolve(_:)` 行为不变（老测试全过）。
  - **`cred:` 命名的变量单独处理**：`{{cred:<id>}}` 绝不从普通变量上下文取（就算环境里手写了 key 叫 `cred:xxx` 也没用），只交给 `extraProvider`（M2 凭证仓库）；没 provider / provider 返回 nil 时原样保留并记为「未解析凭证」。
  - 边界定死：占位符两端空白裁掉（`{{ var }}`）；环境变量值为空 / 纯空白算「已定义」（替换成空串）；`enabled=false` 等于没定义；`{{}}` 仍按老规矩查 `context[""]`，查不到时不报未定义（没名字）；单遍替换（环境值里的 `{{cred:…}}` 不会被二次解析）；未定义变量原样保留。
- **`TRequestCore/Variables/RequestPreparer.swift`**（新）：`RequestPreparer.prepare` 把 `APIRequest` + 环境（+ 可选 `overrides` 覆盖变量，优先级最高；集合 / 项目 / 全局级以后从这里接）解析成 `RequestPreparation`（method / 最终 URL / 最终请求头 `[HeaderField]` / 请求体字节 / `unresolved: UnresolvedPlaceholders`）；`unresolved.hint` 给出一句话提示（如「未定义变量：userId、query；未解析凭证：sso」）。`diagnose` 只扫占位符、不编码 body、不读 multipart 文件，给界面实时提示用。未定义变量**不拦发送**，原样保留（与旧行为一致），同时上报给界面。
- **`HTTPClient`**：`buildURLRequest` 改为委托 `RequestPreparer`（行为不变）；`send(_:variables:timeout:)` 签名不变、内部走 `prepare`；新增 `send(_ preparation: RequestPreparation, timeout:)` 直接发已准备好的请求（App 用这条）。
- **环境存储**：`ProjectStore.delete(environmentID:)`（删 `environments/<id>.json`，不存在时静默）；新增本地状态 `ProjectStore.loadLocalState()/saveLocalState(_:)` 读写 `.trequest/state.json`（`ProjectLocalState.selectedEnvironmentID`，容忍缺字段 / 未知字段 / 坏值；`.trequest/` 已在 `.gitignore` 里，不进 Git）。
- **`TRequestCore/Models/EnvironmentEditing.swift`**（新）：环境列表纯逻辑——`uniqueName` / `makeEnvironment` / `addEnvironment` / `renameEnvironment`（重名自动加「 2」「 3」，空名忽略，id 与文件名不变）/ `removeEnvironment` / `sorted` / `restoredSelection`（存着的环境已被删 → 无环境，不乱选）。
- **App**：
  - `AppModel`：`selectedEnvironmentID` 切换后立即生效并写 `.trequest/state.json`；打开项目按本地状态恢复（没有记录 → 「无环境」）；新增 `addEnvironment / renameEnvironment / deleteEnvironment / setEnvironmentVariables`（结构操作立即写盘，变量表编辑 0.5s 防抖自动保存，`flushEnvironmentSaves` 在关窗 / 换项目前落盘；删掉当前环境回到「无环境」）；`send()` 用 `RequestPreparer.prepare(environment:)` + `HTTPClient.send(preparation)`；新增 `draftVariableHint`（实时诊断，给请求区提示条）。
  - `EnvironmentManagerView.swift`（新）：环境编辑窗口（菜单「环境 → 管理环境…」）——左侧环境列表（+ 新建 / 铅笔重命名（alert 输入，重名自动编号）/ 垃圾桶删除（先确认）/ 右键菜单、当前环境带 ✓、可「设为当前环境」），右侧复用 `KeyValueEditor` 编变量（key / value / 启用勾选 / 删除行 / + 添加）。⌘Z 在环境窗口里文本框优先，没有文本可撤销时不误撤主窗口集合操作。
  - `TRequestApp.swift`：菜单「环境」重做——「无环境」+ 动态环境列表（Toggle 打勾当前环境）+「管理环境…」。
  - `RequestEditorView.swift`：分段 tab 下方一行小字提示未定义变量 / 未解析凭证（不弹窗、不拦发送）。
  - `Package.swift`：`TRequestAppTests` 增加 `TRequestCore` 依赖（AppModel 环境行为测试要构造模型类型）。
- **测试**：`TRequestCoreTests` 105 → 153（变量解析诊断 13、`RequestPreparerTests` 18、`EnvironmentEditingTests` 6、`EnvironmentStoreTests` 10、HTTPClient `send(preparation)` 1）；`TRequestAppTests` 6 → 13（`EnvironmentAppModelTests` 7：选中环境持久化 / 恢复 / 已删回退、环境增删改落盘、变量 flush、草稿提示）。合计 111 → 166。
- **文档**：`docs/ARCHITECTURE.md` 新增 §9「变量与环境（M1 落地）」；README 补「环境与变量」一节。
- 验证：`bash scripts/test.sh` 166/166 绿；`xcodebuild -scheme TRequestApp build` BUILD SUCCEEDED（0 warning）。**未实机**（未启动任何 GUI）：菜单打勾外观、环境编辑窗、提示条、Picker 切换、debounce 落盘时机均只编译 + 逻辑单测通过。

### 变更（AppUpdater 改为 GitHub URL 依赖）

- **`Package.swift`**：`.package(path: "../AppUpdater")` 换成 `.package(url: "https://github.com/gabinlin1990/AppUpdater.git", from: "0.1.0")`，product 引用不变；别人 clone 后可直接解析编译，不再要求本地同级放 AppUpdater。新增并入库 `Package.resolved`（锁定 `AppUpdater` `0.1.0` / `a6d0a66`）。
- **文档**：README / AGENTS / `docs/ARCHITECTURE.md` / `docs/RELEASE.md` / `UpdateSupport.swift` 注释改为 URL 依赖表述，补本地同时改 AppUpdater 的做法（`swift package edit AppUpdater --path ../AppUpdater` / `unedit`）；发版清单里「换 URL 依赖」一项勾掉。

### 新增（接入 AppUpdater 更新器）

- **`Package.swift`**：`TRequestApp` 增加本地路径依赖 `.package(path: "../AppUpdater")`（`AppUpdaterCore` + `AppUpdaterUI`，单独仓库）；新增 `Tests/TRequestAppTests`（依赖 `TRequestApp` + `AppUpdaterCore`）。本地开发要求 AppUpdater 与 tRequest 同级，worktree 里需在上一级放软链接；正式发布前换 GitHub URL 依赖 / submodule（见 README 与 `docs/ARCHITECTURE.md`「AppUpdater 集成」）。
- **`Sources/TRequestApp/UpdateSupport.swift`**：更新器唯一接入点。配置：`appName = tRequest`、bundle id `io.github.gabinlin1990.trequest`、签名域 `tRequest-appcast-v1`、公钥 `/KUX5CRzkScizdF1GwI97SQ7nJrfpiuXbDhSz2CbqMQ=`（`scripts/appcast-public-key.txt`）、GitHub 源 `gabinlin1990/tRequest`（`.github(owner:repo:)`；Gitee 暂不启用）、Team `47P7D42GZW`、默认中文文案；DEBUG 下 `allowAdHocInstall = true` + 回环 appcast 覆盖（`-TREQUESTAppcastURL` / `-TREQUESTReleasesPageURL`），Release 保持 fail-closed（`allowAdHocInstall = false`、无覆盖）。启动后延迟 1.5s 调 `autoCheckIfDue()`（24h 内最多一次，失败静默）。
- **菜单 / 设置**：应用菜单「关于 tRequest」下加「检查更新…」（`AppUpdaterSupport.shared.checkForUpdates()`）；设置窗新增「更新」区：`UpdaterSettingsModel` 的「自动检查更新」开关（默认开，对应 AppUpdater 偏好 `tRequest.update.preferences.v1` 的 `autoRemindersDisabled` 反向）、当前版本、检查更新按钮。更新面板 / HUD / 进度窗全用 AppUpdaterUI，自身不画更新窗口。
- **测试**：`Tests/TRequestAppTests/UpdaterConfigTests.swift` 6 项（配置值、GitHub 源 URL、公钥与脚本一致且是合法 Ed25519 公钥、签名域与 `make-release.sh` 一致、仓库名 / GITEE_REPO 与 `release.conf` 一致、`autoCheckIsDue` / 偏好间隔）。
- **文档**：README / AGENTS / `docs/ARCHITECTURE.md` / `docs/RELEASE.md` 补「AppUpdater 集成」说明与发版前清单更新。
- 验证：`scripts/test.sh` 111/111 绿（105 + 6）；xcodebuild `TRequestApp` BUILD SUCCEEDED；`build-app.sh` / `make-release.sh` 产物自包含（AppUpdater 静态编进可执行文件，`otool -L` 只有系统库；release 通用二进制 x86_64+arm64）；生成的 `appcast.json` 用 AppUpdaterCore 的 `AppcastVerifier` 以 App 内配置的公钥 / 签名域验签通过。

### 新增（签名 / 打包 / 发版管线，照 tShot）

- **`tRequest.entitlements`**（仓库根）：只给需要的三项 + 书签——`com.apple.security.app-sandbox`、`com.apple.security.network.client`、`com.apple.security.files.user-selected.read-write`、`com.apple.security.files.bookmarks.app-scope`（记用户授权过的项目文件夹）。不含麦克风 / 摄像头 / 下载目录等 tRequest 用不到的权限。
- **`scripts/build-app.sh`（开发用）改进**：默认工具链是 CommandLineTools 时自动优先用 `/Applications/Xcode.app/Contents/Developer`（CLT 的 swift 编 `Sources/TRequestApp/SidebarView.swift` 会误报 “cannot assign to property: 'self' is immutable” 与类型检查超时，Xcode 工具链正常）；仍产出 `build/tRequest.app`（**ad-hoc 签名、不开沙盒**，方便用 `TREQUEST_PROJECT_PATH` 指任意目录调试），并校验签名为 adhoc、不带沙盒 / get-task-allow entitlements。
- **`scripts/make-release.sh`**（SwiftPM 版，对照 tShot 的 xcodebuild 版改写）：
  - 版本号：`RELEASE_VERSION` 环境变量优先，否则读 `Config/Info.plist` 的 `CFBundleShortVersionString`；
  - 构建：Xcode 工具链 `swift build -c release --arch arm64 --arch x86_64` 出通用二进制（实测可用；失败时退回本机单架构并警告）；
  - 组装 `build/release/tRequest.app`：`Contents/MacOS/tRequest`（SwiftPM 可执行文件叫 `TRequestApp`，装进 app 改名为 `tRequest`，与 Info.plist 的 `CFBundleExecutable` 一致）、`Info.plist`、`PkgInfo`、`Resources/AppIcon.icns`（`Config/AppIcon.icns` 存在才带）；
  - 签名：自动挑本机 `Apple Development` 身份（默认 Team `47P7D42GZW`，`TREQUEST_SIGN_IDENTITY` / `TREQUEST_DEVELOPMENT_TEAM` 可覆盖；`TREQUEST_ADHOC=1` 退回 ad-hoc），`--options runtime` + `--entitlements tRequest.entitlements`，先签主可执行文件再签 bundle（不用 `--deep`）；
  - 发版断言（在打 zip 之前）：`codesign --verify --deep --strict` 通过；entitlements 不含 `com.apple.security.get-task-allow`、含 app-sandbox / network.client / files.user-selected.read-write；flags 带 `runtime`；`TeamIdentifier=47P7D42GZW`、`Authority=Apple Development`；
  - 打包：`ditto -c -k --keepParent` → `build/release/tRequest-<版本>.zip` + `sha256`；`appcast.json` 字段与 tShot 相同（`version` / `minOS` / `zipURL` / `sha256` / `notes` / `zipMirrors`（配置了 `GITEE_REPO` 才有）/ `history`（从 `docs/RELEASE_NOTES.md` 的 `## [x.y.z]` 段生成）/ `signature`）；签名原文与 tShot 的 `UpdateFeed.signingPayload()` 同构，域分隔符换成 `tRequest-appcast-v1`；
  - 签名私钥 `~/.config/trequest/appcast-signing-key`（`TREQUEST_APPCAST_SIGNING_KEY` 可覆盖），签完用仓库里的公钥 `scripts/appcast-public-key.txt` 自检（`appcast-sign.swift verify`），验不过不产出 `appcast.json`。
- **`scripts/appcast-sign.swift`**：从 tShot 拷贝，新增 `verify <公钥 base64> <原文> <签名>` 子命令（签名自检用）。
- **`scripts/release.sh` + `scripts/release.conf`**：从 tShot 拷贝并泛化——版本号文件支持 plist（`VERSION_FORMAT=plist`：XML plist 做文本级替换，只改目标字段的值，`Config/Info.plist` 的注释 / 排版 / 字段顺序原样保留；读值用 `/usr/libexec/PlistBuddy`，二进制 plist 写走 `plistlib`；`json` 模式仍走原正则）；Gitee 令牌路径改配置项 `GITEE_TOKEN_FILE`；错误提示用配置里的 `$RELEASE_NOTES_FILE`；⚠️ 提醒词表去掉 tShot 专属 token。tRequest 配置：`REPO=gabinlin1990/tRequest`（仓库未建，待核对）、`GITEE_REPO=""`（先不镜像）、`VERSION_FILE=Config/Info.plist`、`TEST_CMD='bash scripts/test.sh'`。
- **新 Ed25519 密钥对**（tRequest 专用，不复用 tShot 的）：私钥 `~/.config/trequest/appcast-signing-key`（0600，不进仓库），公钥 `/KUX5CRzkScizdF1GwI97SQ7nJrfpiuXbDhSz2CbqMQ=`（记在 `scripts/appcast-public-key.txt` 与 `docs/RELEASE.md`）。
- **文档**：新增 `docs/RELEASE.md`、`docs/RELEASE_NOTES.md`、`CHANGELOG.md`；`docs/PRD.md` / `docs/ARCHITECTURE.md` / `AGENTS.md` 里“Developer ID 公证 + Sparkle”改为实际路线（Apple Development 签名 + Hardened Runtime、不公证；自研 appcast 更新器，不引入 Sparkle）。

验证：见 `docs/RELEASE.md`；`bash scripts/test.sh` 全绿；`scripts/build-app.sh` 在默认 CLT 下自动切 Xcode 工具链成功；`scripts/make-release.sh --notes-file docs/RELEASE_NOTES.md` 产出 zip + appcast 并通过签名 / 验签断言；`scripts/release.sh --dry-run` 通过（未真发版、未 push）。
