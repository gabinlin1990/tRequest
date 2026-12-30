# 立项需求文档 — tRequest（本地优先 Mac API 测试客户端）

> 产品名称（暂定）：tRequest
> 平台：仅 macOS，Swift 原生开发，不使用 Electron / Tauri 等跨端壳
> 核心定位：面向后端、集成测试工程师，轻量、本地优先、可 Git 版本管理；不做云强制同步、不做重型协作、不做压测。
> 分发路线：独立发布（Apple Development 签名 + Hardened Runtime，不公证；以后有 Developer ID 证书再升级），App 内自研 appcast 更新（Ed25519 验签），不引入 Sparkle，不上 App Store。
> 协议范围：HTTP/REST 为主，GraphQL、SSE、WebSocket、gRPC 均在规划范围内（排期见 `docs/ARCHITECTURE.md` 里程碑）。
> 开源与许可证：Apache License 2.0（根目录 `LICENSE`），核心功能开源。
> 界面语言：现阶段仅简体中文。

## 一、核心原则（优先级最高，所有功能服从这条）

1. 所有请求执行、凭证解析、脚本运行、断言、HTTP 收发全部在本机；
2. 敏感凭证（token、密钥、密码）默认不提交到 Git；配置只保存「凭证引用 ID、获取规则」，不保存明文凭证；
3. 响应体、大返回内容、临时缓存、调试原始报文默认加入 `.gitignore`，防止仓库膨胀；
4. 软件是测试调试工具，不是 RPA、不是浏览器自动化工具、不是性能压测工具；
5. 沙箱脚本做安全隔离，脚本不能随意访问本地文件、执行系统命令；
6. 同步 = Git 版本管理，由用户自主选择远端仓库，软件不提供自研中央同步服务器。

## 二、功能清单

### 1. 底层 HTTP 能力

- 支持 GET / POST / PUT / DELETE / PATCH 等标准方法；
- **SSE（Server-Sent Events）**：归 REST 侧顺带支持，响应体按事件流逐条展示，可随时停止；
- 支持 raw JSON / XML / 文本、form-urlencoded、multipart/form-data 文件上传、二进制 body；
- 支持流式下载、进度展示、请求随时取消；
- 支持超时配置、自定义请求头、客户端证书、代理配置、重定向策略；
- 保存请求历史（历史缓存不走 Git）。

### 1.1 REST 之外的其他协议

协议范围不限于 REST：**GraphQL、WebSocket、gRPC** 都在规划内，分阶段落地（排期见 `docs/ARCHITECTURE.md` 里程碑）。

- **GraphQL**（紧随 REST，排在凭证仓库之后）：query / mutation 编辑（独立编辑区 + variables + operationName，JSON 校验），响应按 `data` / `errors` 分区展示；schema 内省与字段补全可后置。
- **SSE**：归 REST 侧顺带支持（见上一节）。
- **WebSocket**（后期里程碑）：建立/断开连接、发送文本/二进制帧、消息时间线（收/发方向、时间、大小），二进制可预览/保存。
- **gRPC**（后期里程碑）：按 `.proto` 定义或服务端反射发起一元调用，响应按 JSON 展示状态码与 metadata；流式、TLS 细节视实现情况取舍。

### 2. OpenAPI 导入 & 导出

- 支持 OpenAPI 3.0 / 3.1 导入；导入时依据 `tags` 自动分组；
- 自动分组仅为初始布局，用户可自由拖拽重组分组；
- 支持导出项目内集合为 OpenAPI 规范子集；
- 容错：非标准扩展字段尽量跳过，给出警告，不直接崩溃。

### 3. 项目模型（Git 项目为单元）

- 一个项目 = 一个本地文件夹，内置 Git 仓库；
- 项目目录自动生成规范 `.gitignore`，自动排除响应缓存、大返回、临时文件；
- 软件提供基础 Git 操作入口：提交、拉取、推送、切换分支；冲突只提示，不自动合并；
- 项目内结构：集合、环境、凭证引用、断言套件、测试用例配置。

### 4. 授权体系（差异化重点）

- 内置基础授权：Basic Auth、API Key、Bearer Token；
- 内置标准 OAuth2（授权码模式 + PKCE，使用系统 WebView）；
- 支持【自定义 HTTP 凭证提供者】：配置本地端点（127.0.0.1），请求该接口，通过 JSONPath 提取 token、过期时间；用于对接用户自研、RPA 本地服务，处理内部非标准 SSO；
- 独立凭证仓库：凭证按 ID 管理，请求、环境、脚本只引用凭证 ID；修改凭证一处，所有引用自动生效；
- 凭证本地加密存储；凭证明文默认不写入 Git。

### 5. 前置 / 后置脚本 + 断言

- 脚本语言：JavaScript，隔离沙箱；
- 前置脚本：动态计算参数、调用凭证中心、填充 Header；
- 后置脚本：提取响应字段、设置上下文变量、编写断言；
- 断言能力：状态码校验、JSONPath 校验、响应时间阈值、字段存在性校验；
- 变量上下文：支持链式调用，上一个请求输出变量给下一个请求使用。

### 6. 批量并发测试 & 报告

- 支持选中一组用例批量运行，可配置并发数；
- 定位：集成测试，不是压测；
- 统计指标：总数量、成功数、成功率、各状态码分布、响应时间：平均值、p70、p95；
- 内置表格报告：单元格支持阈值配色（例如超时标红）；
- 报告先内置展示；后续支持导出 JSON / HTML；原始大响应体不嵌入报告。

### 7. UI 与体验约束

- 遵循 macOS 原生规范，快捷键、菜单、窗口风格保持原生；
- 界面克制，不堆砌非必要功能；主打轻量、低内存占用；
- 区分配置项：【可 Git 同步】请求模板、分组、断言规则、环境定义、凭证获取规则；【禁止提交】明文密钥、响应缓存、临时调试数据。
- 界面语言：现阶段**仅简体中文**，不做 9 语翻译；等界面稳定后再抽 L10n 机制，再扩英文及其他语言（见 `docs/ARCHITECTURE.md` §0）。

### 8. 补充功能（2026-12-30 竞品调研）

来自 6 家主流竞品（Bruno / Hoppscotch / Insomnia / Yaak / Hurl / Restfox）的高频能力，补齐常用工作流：

**核心免费**

- **cURL 导入 + 复制为 cURL**：粘贴 cURL 命令生成请求；任意请求可一键复制成等价 cURL 命令。
- **代码生成**：把当前请求生成 cURL / Swift / Python / JavaScript 片段，只读展示，可复制。
- **响应体阅读器**：JSON 语法高亮、⌘F 查找、JSONPath 过滤、行号、复制与另存为（大响应体仍不嵌入报告、不进 Git）。
- **变量体系增强**：多级变量作用域（全局 / 项目 / 集合 / 环境 / 请求，就近覆盖）+ secret 变量（值只存本地 vault，不写入项目文件、界面打码显示）+ 变量自动补全 + 未定义变量提示。
- **认证与请求头继承**：Collection / Folder 级可配置认证与公共请求头，请求默认继承并可覆盖。
- **请求历史完整 UI**：列表、查看、重放、清空（历史仍存 `.trequest/history/`，进 `.gitignore`）。
- **Postman / Insomnia 导入**：作为迁移入口，导入集合、环境与请求，免费。

**付费增值**（与批量并发测试、报告导出同组）

- **Runner 数据驱动**：用 CSV / JSON 数据集驱动一组请求多次运行（每次迭代取一行/一条数据），套用变量的同款引用方式。
- **JUnit 报告**：测试结果导出 JUnit XML，接入 CI。

## 三、明确不做的范围（边界，防止功能膨胀）

> 协议范围**不是**边界：HTTP/REST、GraphQL、SSE、WebSocket、gRPC 都在范围内，按里程碑分阶段实现；以下限制不变。

1. 不做通用网页 RPA 录制、自动填表、自动过验证码；
2. 不做自研云同步、团队在线协作；
3. 不做高并发压力测试、负载生成；
4. 不做复杂报表图表、大盘可视化；
5. 不支持跨平台（Windows / Linux / iOS）；
6. 不自动合并 Git 冲突；
7. 不存储用户凭证在第三方服务器。

## 四、版本 & 商业化策略

- 开源：项目代码以 **Apache License 2.0** 开源（根目录 `LICENSE`，与 tShot 一致）；**核心功能全部开源且免费**，包括：REST 请求、GraphQL/SSE、OpenAPI 与 Postman/Insomnia 导入导出、cURL 导入/复制、代码生成、响应体阅读器、变量体系与继承、请求历史 UI、基础脚本、本地 Git、基础断言。
- 增值许可（商用付费）：批量并发测试、Runner 数据驱动（CSV/JSON）、报告导出（含 JUnit）、凭证审计日志、高级 OAuth 辅助、批量凭证管理。
- 现阶段**不写 license 校验 / paywall 代码**（免费版与付费版走同一份开源代码、功能不设门槛），等发版节奏稳定、真要收费之前再切付费边界与校验实现。
- 可以同时开启自愿捐赠入口作为补充收入。

## 五、技术栈约束

- 语言：Swift，原生 macOS App；
- 应用配置：包名 / 可执行文件名 `tRequest`，bundle id `io.github.gabinlin1990.trequest`（不计划更改）；开启 **App Sandbox**，授权范围：网络客户端（`network.client`）、用户选择文件读写（`files.user-selected`）、已授权文件夹书签（`files.bookmarks.app-scope`）、Keychain；
- 网络：Foundation URLSession；
- 脚本：JS 沙箱；
- Git：调用系统 Git（或稳定 Git 库）；
- 存储：结构化 JSON 作为项目配置文件；
- 分发：Apple Development 签名 + Hardened Runtime（不公证），自研 appcast 更新器（Ed25519 验签 + zip SHA-256，不引入 Sparkle）；主机在 GitHub Releases，Gitee 镜像可选。发版管线见 `docs/RELEASE.md`。
