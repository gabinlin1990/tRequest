# gRPC 评估（结论：0.3 / 当前不做）

> 相关：[路线图](ROADMAP.md) · [架构](ARCHITECTURE.md) · [需求](PRD.md) · [安全基线](SECURITY.md)
> 性质：**纯评估文档**，没有写任何 gRPC / HTTP/2 代码，也没有做 HTTP/2 协商或真实服务端的实测。文中所有成本数字都是粗估，标了「估算 / 未实测」。
> 评估基线：`main`（`0887299`，0.3 收尾时）。

## 1. 结论先行

**0.3 不做 gRPC，这一版只交付这份评估。**

三条理由，按分量排：

1. **硬约束拦住了现成的路**：项目规定「零第三方运行时依赖」（`AGENTS.md`）、网络只走系统 `URLSession`。Swift 没有随系统提供的 gRPC 客户端，社区方案 `grpc-swift` 要带进 SwiftNIO 那一整串依赖，直接违反这条约束；要破例得用户拍板改约定。
2. **不破例的话，`URLSession` 本身也走不通真 gRPC**：`URLSession` 会自动协商 HTTP/2，但它没有公开 API 拿 HTTP/2 的 **trailer**，而 gRPC 的调用结果（`grpc-status` / `grpc-message`）就在 trailer 里。也就是说就算 `URLSession` 发了 HTTP/2 POST，也读不到 gRPC 的状态码，一元调用都做不完整（按公开 API 判断，未实测）。
3. **自己写一套 HTTP/2 + protobuf 的成本和风险不成比例**：HPACK、流控、多路复用、流状态机、TLS/ALPN 协商……等于在仓库里再养一个网络栈，而且现有代理 / 客户端证书 / TLS 指纹白名单 / Cookie Jar / 请求级超时这一整套都要在它上面再实现一遍。为一个 0.3 里没有明确用户需求的功能不值。

能做的低成本替代有两条（下面 §4）：**gRPC-Web / Connect 协议走现有 HTTP/1.1 层**（成本小、可作 0.4 可选项，但只对实现了这两种协议的服务端有效），**或用外部 `grpcurl` 进程**（要用户自己装第三方工具，只适合做可选集成）。真要完整 gRPC（双向流、反射、`.proto` 编译），就只能走「用户拍板破例引入依赖」那条路。

## 2. 现状（截至 `main` `0887299`）

- 仓库里**没有** gRPC 或 HTTP/2 的实现代码：`Sources/` 里 `http2` 只出现在 cURL 导入「静默忽略的无参数开关」名单里（`CurlParser`：`--http2`、`--http2-prior-knowledge` 等导入时直接略过），`grpc` 只出现在测试用例里当「未知 `requestMode` 字符串」的样例（`RequestModeTests` / `WebSocketTests`）。
- 已支持的协议：HTTP（`URLSession`）、SSE（`URLSessionDataDelegate` 流式）、WebSocket（`URLSessionWebSocketTask`）、GraphQL（编码成 HTTP JSON POST）。请求模式枚举 `RequestMode` 只有 `.http` / `.sse` / `.websocket`（GraphQL 在 App 层映射到 `.http`）。
- 网络能力都建立在 `URLSession` 上：手动 HTTP / SOCKS 代理、p12 客户端证书、TLS 指纹白名单、`allowInsecureTLS`、Cookie Jar、超时 / 重定向覆盖、流式落盘（`HTTPClient` / `SSEClient` 共用 `NetworkSettings`）。
- 强约束（`AGENTS.md`）：零第三方运行时依赖（网络 `URLSession`、脚本 `JavaScriptCore`、加密 `CryptoKit`、Git `/usr/bin/git`）；本地执行；凭证明文不进项目目录 / Git。
- `docs/ROADMAP.md` 里与 gRPC 有关的只剩两行：0.3 的「gRPC 评估」和 §3.1 的「HTTP/2 验证（为 gRPC 铺路，确认 `URLSession` 实际协商结果）」——两件都没动过。本文把前者结掉（结论：不做）；后者仍未做。

## 3. 技术评估

### 3.1 grpc-swift 为什么不能直接用

- Swift 没有随 macOS / Xcode 提供的 gRPC 客户端。社区实现是 `grpc-swift`（grpc/grpc-swift），它不是系统框架。
- `grpc-swift`（2.x）基于 SwiftNIO 构建，公开仓库里的依赖包括 `swift-nio`、`swift-nio-http2`、`swift-nio-ssl`、`swift-nio-transport-services`、`swift-protobuf` 等（按 grpc-swift 公开仓库的 `Package.swift` 记述，未在本机拉取验证）。这是完整的一套异步网络栈 + HTTP/2 实现 + protobuf 运行时。
- 引入它们意味着：`AGENTS.md`、`README.md`、`docs/PRD.md` 写的「零第三方运行时依赖」这条硬约束被推翻；除 AppUpdater（同作者、自研、同样零第三方依赖）之外第一次有了外部依赖树；构建时间、包体积、依赖升级与安全公告都要跟着管。
- 而且 `grpc-swift` 不走 `URLSession`：现有的网络设置（代理、客户端证书、TLS 指纹白名单）、Cookie Jar、超时 / 重定向覆盖、流式落盘、历史 / 重放、重定向安全剥离、请求头校验（`HTTPHeaderValidation`）全都要在 NIO 那套上重做一份，等于维护两套网络层。

### 3.2 自研 HTTP/2 + protobuf 的成本（估算，未实测）

要做「真 gRPC」（哪怕只做一元调用），至少得自己实现：

| 层 | 要做的事 | 难点 / 风险 |
|---|---|---|
| TLS 与协议协商 | ALPN 协商 `h2`；证书校验与现有 `allowInsecureTLS` / 指纹白名单语义对齐 | `URLSession` 不暴露底层连接，得换 `Network.framework` 或 `Security` 自己搭 TLS；与现有网络设置全部重接 |
| HTTP/2 帧层 | 9 字节帧头、DATA / HEADERS / CONTINUATION / SETTINGS / PING / WINDOW_UPDATE / RST_STREAM / GOAWAY / PRIORITY 的收发与校验 | 流状态机（idle / open / half-closed / closed）与并发流管理 |
| HPACK | 静态表 + 动态表 + Huffman 编解码 | 动态表大小与解压炸弹防护；表状态与流顺序严格同步 |
| 流控 | 连接级与流级窗口、`WINDOW_UPDATE`、发送阻塞 / 唤醒 | 写错就是死锁或内存被对端拖爆；需要多轮的对抗性测试 |
| 多路复用与连接复用 | 同一连接上多请求、GOAWAY 后重试语义 | 与「每个请求一个 ephemeral session」的现架构冲突 |
| gRPC 层 | 5 字节长度前缀帧、压缩标志（identity / gzip / deflate）、trailers 里的 `grpc-status` / `grpc-message` / `grpc-status-details-bin`、`grpc-timeout` 截止时间、metadata | 截止时间与取消要贯穿帧层 |
| protobuf | 要么解析 `.proto` 并做动态消息编解码（含 `import`、well-known types），要么只用「手写二进制 / JSON 映射」的窄路径 | 动态 proto 解析是另一个编译器级别的活；只想做窄路径的话，那还不如走 §4 的 B 路线 |

**粗估**（不是报价，只是量级判断，未实测）：

- 自研 HTTP/2 客户端核心（帧层 + HPACK + 流控 + 流状态机，够覆盖一元调用和基本流式）＋ gRPC 层 + 最小的 proto / 编解码路径：**数千行 Swift + 大量边界测试**，按本仓以往节奏（WebSocket 第一版 Core 44 项测试、SSE 第一版 36 项测试）看，是**数周量级**的工作，而且以后长期背着维护和安全修补。
- 对照一下：本仓 0.3 一整版（WebSocket Core+UI、CLI runner、i18n、CI、性能收尾、质量审计）也才这个量级的数倍。为一个没有明确需求的功能单独立项，性价比很低。

### 3.3 安全注意（无论走哪条路）

- **ALPN / TLS**：必须真正协商 `h2`，证书校验不得因为「gRPC 调试」另开一个默认不校验的口子；`allowInsecureTLS` 与指纹白名单的语义要和 HTTP 侧完全一致。
- **HPACK 解压**：限制动态表大小与解压后头部总长度，防解压炸弹。
- **流控与内存**：连接 / 流窗口设上限；对端不回 `WINDOW_UPDATE` 不能把内存拖爆；响应消息超上限要流式落盘或中止。
- **压缩炸弹**：gRPC 的 `grpc-encoding: gzip` 等要限解压后大小。
- **metadata**：头名校验复用手写的 `HTTPHeaderValidation`（拒绝 CR/LF 与控制字符）。
- **截止时间**：`grpc-timeout` 必须映射成真实的取消，防止挂死。
- **外部进程路线**：凭据 / token 绝不能放进命令行参数（`ps` 可见），要走 stdin 或环境；也不能进日志 / 历史。

## 4. 替代路径

### A. 外部进程代理：`grpcurl`（或 `curl --http2`）

- `curl --http2` **不实用**：`curl` 不会做 gRPC 的 5 字节帧、trailers 解析和 protobuf 编解码，最多只能发 HTTP/2 二进制 POST，算不上「支持 gRPC」。
- `grpcurl` 是真能用的：支持服务端反射、`.proto` 文件、一元与流式、输出 JSON。做法是 App 起来子进程调用它、把输出展示出来。
- 问题一：**`grpcurl` 不是 macOS 自带**。项目确实会起外部进程（`/usr/bin/git`），但 `git` 是系统自带的；`grpcurl` 要用户自己装（Homebrew / 下载二进制），这跟「零第三方依赖、开箱即用」的定位相悖，也把「装没装、装哪了、版本对不对」变成 App 的运行时假设。
- 问题二：**凭据传递**。要带 Authorization metadata 就得把 token 交给子进程——只能用 stdin / 环境变量，不能用参数；同时 App 的 vault 体系对它不起作用（等于绕开了凭证仓库）。
- 问题三：**输出是 JSON 文本**，展示和断言都只能基于 JSON，拿不到原始帧；流式输出还要做进程存活与管道解析。
- 结论：**不进 0.3**。如果将来有用户明确说「我机器上有 grpcurl，想用 tRequest 管请求」，可以考虑做成**可选的、检测到才出现的「外部工具」集成**，而不是内置协议支持。

### B. gRPC-Web / Connect over HTTP/1.1（请求级支持，复用现有 HTTP 层）

这是**成本最低、最值得留作 0.4 可选项**的一条路。

- **gRPC-Web**：`POST` 到 `/包名.服务/方法`，`Content-Type: application/grpc-web+proto`（或 `+json`），请求体就是 gRPC 的 5 字节长度前缀帧（`1 字节压缩标志 + 4 字节大端长度 + 载荷`）；因为 HTTP/1.1 没有 trailer，状态与 `grpc-status` 放在响应体里的 **trailer 帧**（最高位 `0x80` 标记）里。浏览器里靠这层绕开 HTTP/2 限制，服务端需要原生支持 gRPC-Web 或加一个代理（Envoy 之类）。
- **Connect 协议**：`POST /包名.服务/方法`，`Content-Type: application/json`（或 `application/proto`）；一元调用就是普通 HTTP/1.1 请求 / 响应，错误是 JSON 对象里的 `code` / `message`；流式用带 5 字节信封的 `application/connect+json` / `application/connect+proto`。Connect 生态（Buf 等）的服务端直接支持，**不需要代理**。
- **为什么成本小**：请求就是带几个特定头和二进制 / JSON 体的普通 POST——`HTTPClient` 已经能发任意 `Data` / 文件请求体、流式落盘响应、走代理 / 证书 / TLS 设置、进历史与重放；要新写的主要是：
  - 信封帧的编解码（5 字节头、`0x80` trailer 帧，几十行级别）；
  - Connect JSON 编码 / 解码（字段名小驼峰、64 位整数按字符串、枚举按名字等映射；或者第一版只做「手写 JSON 体 + 原样展示」）；
  - 一个响应展示（状态 / headers / body / 错误码映射），可复用响应面板和结果条。
- **粗估**（未实测）：第一版只做**一元调用 + 手写 JSON 体**，Core + App 接线大约 **1–2 人周量级**；再加服务端流式（信封帧增量解析）再翻一点。比 §3.2 低一个数量级。
- **硬限制（必须说清）**：只对**已实现 gRPC-Web / Connect 的服务端**有效；只有原生 gRPC（HTTP/2）的服务端，得先有代理或在服务端加支持，tRequest 自己不会去代理，也不会让用户以为「这就是 gRPC 客户端」。
- 其余：`.proto` 解析 / schema 内省不做（第一版让用户贴 JSON 或原始二进制），不做客户端流 / 双向流。

### C. 引入 SwiftNIO + grpc-swift（需要用户拍板破例）

- 这是唯一能拿到「完整 gRPC」的路：一元 + 三种流式、服务端反射、`.proto` 文件、状态码 + metadata 全套。
- 代价：推翻「零第三方运行时依赖」硬约束（要改 `AGENTS.md`、`README.md`、`docs/PRD.md` 的表述）；引入 SwiftNIO 依赖树；网络设置 / Cookie Jar / 历史 / 重放 / 代理 / 客户端证书 / TLS 指纹白名单要在 NIO 侧再实现一套并长期保持和 `URLSession` 侧一致；构建时间与包体积上升（未实测）。
- 许可：`grpc-swift`、`swift-nio`、`swift-protobuf` 都是 Apache-2.0，和本项目一致。
- 结论：**不主动提，除非用户明确要完整 gRPC 并同意破例**。真要走这条路，应先立项「评估引入依赖」，单独决定，不要在某个小版本里顺手带进来。

## 5. 建议与触发条件

**建议（0.3 及 0.4 的默认选择）**：不做 gRPC；把「gRPC-Web / Connect 一元调用，复用 HTTP 层」记为 0.4 的可选项，有需求再开工。

**什么时候值得重启这条线**（满足任一条即可再看）：

1. 有真实用户需求：你自己或反馈里明确出现了「要调 gRPC 接口」，而且是反复出现的频率（不是「顺便支持一下」）。
2. 要调的服务端支持 Connect 或 gRPC-Web（或者可以加代理）——这是走 B 路线的前提；只有原生 gRPC、又不许加代理的，就只能面对 A 或 C。
3. 有人（用户）明确愿意为「完整 gRPC」推翻零第三方依赖约束——这是走 C 路线的前提。

**开工前的先决验证（未做）**：

- 确认目标服务端是原生 gRPC 还是 Connect / gRPC-Web；
- 用 `curl` 对 `Connect` 一元端点发一次 `application/json` POST，确认 HTTP/1.1 可用（这条路的关键假设）；
- 若考虑 C：在本机 `swift package` 拉一次 `grpc-swift`，实测构建时间、包体积、能否通过现有沙盒 entitlements。

## 6. 未做 / 未测（如实记录）

- 没有写任何 gRPC / HTTP/2 代码，仓库里也没有对应分支。
- 没有做 `URLSession` 的 HTTP/2 协商实测（`ROADMAP` §3.1 的「HTTP/2 验证」一项仍未做）；「`URLSession` 拿不到 trailer」是依据公开 API 的判断，未在真实服务上验证。
- 没有拉取 `grpc-swift` 验证它的依赖列表与构建开销（依赖清单引自其公开仓库）。
- 没有对真实 gRPC / Connect / gRPC-Web 服务发过请求；§3.2 和 §4 的成本都是粗估。
