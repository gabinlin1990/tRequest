# 安全基线（结论版）

tRequest 是本机运行、本地优先的 API 调试工具：请求、凭证、脚本、历史都在本机；除用户显式发起的请求、用户配置的凭证端点、用户触发的更新检查 / 下载外不发任何网络请求，不收集遥测。本文只写「什么会被拒绝 / 什么会被脱敏 / 什么已知接受」，实现细节与测试见 `docs/ARCHITECTURE.md` §12 与 CHANGELOG「安全加固」。

## 会拒绝（不发送）

- **非法请求头**：头名必须是 RFC 7230 token（不能有空名、空格、冒号、CR / LF、控制字符、非 ASCII）；头值不能含 CR / LF / NUL / 其它控制字符（HTAB 允许）。解析后的请求头（含环境变量、脚本 `env.set`、`{{cred:…}}`、认证注入、`Content-Type`）统一校验，非法的**跳过**并记进 `RequestPreparation.warnings`；脚本 `request.setHeader` / `setHeaders` 直接报错；cURL `-H` 记 warning 忽略。
- **非 http / https 协议**：`file:` / `ftp:` / `gopher:` / `data:` 等在准备阶段与发送前直接报 `unsupportedScheme`；重定向到非 http(s) 目标不跟随（3xx 原样返回）；cURL 导入给 warning。唯一例外：`RequestMode.websocket`（非 `.http` / `.sse`）额外允许 `ws` / `wss`（`http` / `https` 映射成 `ws` / `wss` 握手），其它协议仍拒；`HTTPClient.send` 仍只放行 http(s)（`ws://` URL 不会被 HTTP 层发出去）；WebSocket 模式忽略请求体、不列 multipart 外部文件。
- **跨 origin 重定向的凭据**：目标 host / 端口 / 协议与初始请求不同（含 `https → http` 降级）时剥离 `Authorization` / `Proxy-Authorization` / `Cookie`；同源保留（URLSession 会清掉凭据头，由初始请求补回）。
- **脚本超出保护能力**：`ScriptLimits.requireTimeoutEnforcement`（默认开）下，拿不到 / 设不上执行超时上限时**拒绝执行脚本**（不会静默无超时地跑）；脚本源码超过 `maxScriptCharacters`（默认 200 000 字符）拒绝执行；日志条数 200 / 单条 4000 / 总长 20 000 封顶。
- **脚本 `require` 白名单**：`require(name)` 只接受 6 个内置模块（`crypto-js` / `crypto` / `assert` / `url` / `jsonpath` / `querystring`；`node:` 前缀剥掉后按同一名单匹配）；`require('fs')` / `require('child_process')` / `require('lodash')` / 相对路径等一律抛错（错误消息列出可用模块，脚本不继续执行）。模块对象都在预置 JS 层用 `Object.create(null)` 现造、只经现有桥接操作取值，不返回任何宿主对象；没有文件 / 进程 / 网络 / 动态加载。摘要 / HMAC / 字节输入上限 4 MiB（超了报错不截断）、`jsonpath.query` 的 JSON 上限 8 MiB、`randomBytes` 上限 1 MiB。
- **Git 参数注入 / 交互式凭据提示**：`GitClient` 调 `/usr/bin/git` 一律 argv 数组（不经 shell）；分支名在调用前校验（拒绝 `-` 开头、空白 / 控制字符 / `..` / `@{` 等），路径必须是仓库内相对路径且命令带 `--` 与 `--literal-pathspecs`（`-x`、`--force`、`:()` 魔法都只会被当普通名字或被拒绝）；子进程环境固定 `GIT_TERMINAL_PROMPT=0` + `GIT_ASKPASS=/usr/bin/true`（需要凭据直接失败报 `authFailed`，不弹终端 / 不等待输入），不提供 `--force` 推送，`diff` 关掉 `--no-ext-diff --no-textconv`（不执行仓库配置里的外部命令），超时 30 秒自动终止子进程。
- **非法 multipart 文件路径**：为空、含 NUL、指向目录时报 `invalidFilePath`；multipart 的 `Content-Type` / 字段名 / 文件名去掉 CR / LF 与控制字符（引号、反斜杠转义），`Content-Type` 只保留第一个 CR/LF 之前的部分。

## 会脱敏 / 收紧权限

- **历史（`.trequest/history/history.json`）**：敏感请求头（`Authorization`、`Proxy-Authorization`、`Cookie`、`Set-Cookie`、`X-Api-Key` 等名字任意分段命中 `authorization / cookie(s) / token(s) / secret(s) / password / passwd / pwd / apikey / key / credential(s) / signature / sig / auth / bearer / session / sessionid`）的值、URL 里敏感 query 参数的值、URL userinfo 密码 → `••••`（构造条目时脱敏，读 / 写各再兜一次）。旧版本的明文历史读出来就是脱敏值，下一次写盘即清掉磁盘明文。
  - 不脱敏：请求体、响应预览（只是响应体文本，不含响应头所以不含 `Set-Cookie`）、环境名。
  - **重放 / 载入编辑器**：历史文件里没有凭据可带。App 的重放与「载入到编辑器」都走 `RequestHistoryEntry.replayRequest`（去掉值为 `••••` 的敏感头与 query 项，占位符既不发出去也不存回项目）；`RequestPreparer` 作为兜底也会跳过这些占位符并给 warning（不会把 `••••` 当真实值发出去）。需要认证的请求请用「认证」里的凭证引用或环境变量重新补齐；URL 里被掩码的 `?api_key=••••` 仍需手动改回真实值（准备阶段会给 warning）。
- **本地文件权限**：`.trequest/` 与子目录 0700、其下文件（`state.json`、`history.json`、`secrets.json`、`cookies.json`、缓存）0600；首次打开项目 / 历史读写时顺手修正旧权限；`$TMPDIR` 的响应 / 请求体缓存在 0700 目录、文件 0600。仓库根 `.gitignore` 含 `.trequest/`（生成的项目 `.gitignore` 也一直有）。
- **secret 变量（`KeyValueItem.isSecret`）**：真值只在本机 `.trequest/secrets.json`（0600、目录 0700、已 gitignore，不进 Git）；环境 / 集合仓库文件里 secret 条目的 `value` 写空串（只留 `isSecret` 与条目 id），载入时按条目 id 从本机 secrets 合并；导出 / 分享用 `strippingSecrets()` 去掉 secret 值（明文不进导出 JSON）。删环境 / 删集合连带清 secrets 作用域。旧文件里已手写的明文 secret 会在下次保存时挪进 secrets.json（在那之前文件里仍有明文，需用户提交前自查历史提交）。
- **multipart 外部文件确认**：项目目录之外的 multipart 文件（含 `../` 穿越、符号链接指向外部）会列进 `RequestPreparation.externalFilePaths`（规范化路径 + 字节数 + 字段名）。App 在发送前弹 `NSAlert` 列出路径 / 大小 / 字段名，**默认按钮是「取消」**（回车 = 取消），「仍要发送」是次要按钮；用户取消 → 不发送、不记历史。请求里的文件都在项目目录内时不弹。cURL `-F @绝对路径` / `..` 导入时给 warning。

## 凭证提供者（OAuth2 / 自定义 HTTP）

- **OAuth2 授权码 + PKCE**：`code_verifier` 用 `SecRandomCopyBytes` 生成 43 个 URL-safe 字符，`code_challenge = BASE64URL(SHA256(verifier))`（S256）；`state` 同样随机且回调必须严格匹配（`OAuth2Callback.parse` / `OAuth2LoopbackServer` 的 state 不匹配直接拒绝 400）。loopback 回调服务只绑 `127.0.0.1` 随机端口、只接一次 `GET`、超时 / 取消 / 完成即关；界面授权用 `ASWebAuthenticationSession`（`prefersEphemeralWebBrowserSession=true`，不共享浏览器登录态）截获自定义 scheme 回调。token / refresh_token / client_secret 只存在 vault 的 AES-256-GCM 密文载荷里（`CredentialSecret.oauth2`），项目 `refs.json` 只有 id / name / kind；OAuth2 错误只解析 `error` / `error_description`（截 300 字），不把原始响应体、token 或 secret 写进错误文案 / 界面提示 / 历史。
- **自定义 HTTP 凭证提供者（SSRF 限制）**：端点只允许 `http` / `https` 且 host 必须是回环（`127.0.0.1` / `localhost` / `[::1]`）——配置校验与构造请求双重检查；拒绝 `example.com`、`127.0.0.2`、`file:`、`ftp:`、公网 / 链路本地 IP 等。超时 5 秒、响应体上限 1 MB、只接受 2xx；错误文案不含响应体 / token / 模板变量值；配置（含模板变量里的密码）与缓存 token 加密存在 vault 密文里，密文文件不含明文。
- **刷新与提示**：令牌过期前 60 秒提前刷新、并发刷新 single-flight（同一凭证只发一次请求）；刷新失败记未解析凭证（不拦发送、不加认证头）；界面「测试获取」/「刷新令牌」提示只显示过期时间与错误，绝不显示 token 明文。

## 脚本沙箱内置模块白名单（0.4）

`require('<name>')` 只认下表白名单；`node:` 前缀剥掉再匹配；模块对象是预置 JS 层现造的 null 原型对象，函数都是 JS 闭包，宿主运算通过既有桥接函数完成（`crypto.digest` / `crypto.hmac` / `crypto.digestText` / `crypto.hmacText` / `crypto.randomBytes` / `crypto.randomUUID` / `url.parse` / `url.resolve` / `jsonpath.query`；`*Text` 两个是 utf8 字符串直传通道，原生侧按 UTF-8 转字节并做同样的 4 MiB 上限检查），不把 Swift / 宿主对象暴露给脚本。

| `require(name)` | 能力 | 宿主运算 | 上限 / 拒绝 |
|---|---|---|---|
| `crypto-js` | CryptoJS 子集：`MD5` / `SHA1` / `SHA256` / `SHA512`、`HmacMD5` / `HmacSHA1` / `HmacSHA256` / `HmacSHA512`（返回 WordArray，`.toString()` 默认 hex、`.toString(CryptoJS.enc.Base64)`）、`enc.Hex/Base64/Utf8/Latin1` 的 `parse` / `stringify`、`lib.WordArray.create/random`、`algo.*.create()`、`algo.HMAC.create()` | CryptoKit `SHA256` / `SHA512` / `HMAC` + `Insecure.MD5` / `Insecure.SHA1` | 输入 > 4 MiB 报错（不截断） |
| `crypto` | `createHash(alg).update(x[, enc]).digest('hex'\|'base64'\|无参→Uint8Array)`、`createHmac(alg, key)`、`randomUUID()`、`randomBytes(n)` | 同上 + `SecRandomCopyBytes` | 算法仅 md5 / sha1 / sha256 / sha512；输入 > 4 MiB；`randomBytes` > 1 MiB |
| `assert` | `assert(value[, msg])`、`ok`、`equal`、`strictEqual`、`notEqual`、`notStrictEqual`、`deepEqual`、`deepStrictEqual`、`notDeepEqual`、`throws(fn[, RegExp\|构造函数\|对象\|msg])`（同步）、`ifError`、`fail(msg)` | 纯 JS | 失败抛 Error：脚本顶层 → 脚本错误（中止发送 / 后置出错）；`pm.test` 回调里 → 该条测试失败（不中止脚本） |
| `url` | `parse(str, parseQueryString?)`、`format(obj)`、`resolve(from, to)`、`new URL(str[, base])`（只读 `searchParams.get/has/getAll/keys/toString`）、`URLSearchParams` | Foundation `URLComponents` / `URL` | 无法解析的 URL 报错 |
| `jsonpath` | `query(obj, path)` 返回数组（`$.a.b[0]`、`[*]`、`..`；过滤 / 切片 / 并集不支持） | Core `JSONPath`（纯 Core 求值器） | 非法路径 / 输入非 JSON / 输入 > 8 MiB 报错；无匹配返回 `[]` |
| `querystring` | `parse(str[, sep, eq])`、`stringify(obj[, sep, eq])`、`escape`、`unescape` | 纯 JS | null 原型对象，`__proto__` 不污染 `Object.prototype` |
| 其它任何名字（`fs`、`child_process`、`http`、`net`、`lodash`、`./local`…） | **拒绝** | — | 抛错并列出可用模块（`crypto-js, crypto, assert, url, jsonpath, querystring`），脚本不继续执行 |

## 网络设置（代理 / 客户端证书 / TLS）

- **只存本机，不进项目文件 / Git**：`NetworkSettings` 的非敏感字段（代理模式 / 类型 / 主机 / 端口 / 用户名、p12 路径、`allowInsecureTLS`、证书指纹白名单）以 JSON 存 `UserDefaults` 键 `networkSettings.v1`；**代理密码与 p12 密码不属于 `NetworkSettings` 的 Codable 编码**（`JSONEncoder` 永远不写、解码恒为 nil），单独存系统钥匙串（`KeychainNetworkSecretStore`，service `io.github.gabinlin1990.trequest.settings`，account `proxy-password` / `p12-password`，`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`）。改回系统代理 / 清掉证书时对应密钥从钥匙串删除。设置界面里密码用 `SecureField`；错误文案不回显密码。
- **TLS 默认安全**：`allowInsecureTLS` 默认 `false`，不配置时不改系统信任评估（`performDefaultHandling`）。打开后接受任意服务端证书（自签 / 过期 / 主机名不匹配）——设置界面有红色警示「仅用于调试自签证书：会跳过证书校验，明显降低安全性」。更安全的选择是「证书指纹白名单」（叶子证书 DER 的 SHA-256）：**白名单非空时严格按白名单**（指纹命中才接受、不命中直接拒绝，优先于 `allowInsecureTLS`，即使系统信任链有效但指纹不在白名单也会拒绝）。
- **客户端证书**：`p12Path` 可指向项目目录外；只在真正收到 `NSURLAuthenticationMethodClientCertificate` 挑战时才用 `SecPKCS12Import` 读盘（不提前加载、不缓存身份）；`SecIdentity` / 证书链以 `.forSession` 凭据应答（不写钥匙串、不跨 session 复用）；读取失败 / 密码错取消本次挑战（错误文案只给 OSStatus 与通用原因，不含密码）。每次请求新建 ephemeral session、用完 `invalidateAndCancel()`，不做跨请求 session 复用 / 缓存。
- **代理**：`system`（默认）不写 `connectionProxyDictionary`（跟随系统设置）；`direct` 显式关掉系统代理；`manual` 按类型写 HTTP+HTTPS 或 SOCKS 代理字典。代理认证：HTTPS `CONNECT` 的 407 走认证挑战（用配置的用户名 / 密码、`.forSession`）；**明文 HTTP 经手动 HTTP 代理**时 URLSession 不把 407 当认证挑战，`HTTPClient` / `SSEClient` 在“有用户名”时预置 `Proxy-Authorization: Basic …`（只对 `http://` 目标；`https://` 不预置，避免代理凭据进隧道内层请求发给目标站；已手写该头不覆盖）。服务端 401 的 HTTP Basic 挑战不会拿代理凭据应答。SOCKS 用户名 / 密码认证未实现（只写代理字典）。
- **请求级覆盖**：`APIRequest.timeoutOverride`（>0 且有限才生效）与 `redirectPolicyOverride`（`follow` / `none`）跟请求一起存在项目 JSON 里（非敏感）；nil 时不写键。重定向的安全行为不变：跨 origin 剥离 `Authorization` / `Proxy-Authorization` / `Cookie`、非 http(s) 不跟随（`HTTPRedirectSecurity`）。

## 已知接受 / 待产品决策

| 项 | 现状 | 说明 |
|---|---|---|
| 凭证 vault 主密钥常驻内存 | 接受 | 主密钥读出后缓存在进程内不 zeroize，`AfterFirstUnlockThisDeviceOnly`（锁屏后仍可取）；本机单用户工具可接受 |
| 响应体落盘无大小上限 | 待做 | 恶意 / 故障服务器可把 `.trequest/cache/` 或 `$TMPDIR` 写满；计划加可配置上限 |
| cURL `-u user:pass` 写入明文 Authorization | 已有警告，待产品决策 | 模型里没有存凭证真值的位置，解析与「复制为 cURL」都提示；计划提供「改为新建凭证引用」 |
| ATS 全局放开（`NSAllowsArbitraryLoads`） | 设计取舍 | API 调试工具必须能请求任意 http 目标；更新器自身强制 https |
| 发布签名不公证 | 分发取舍 | Apple Development + Hardened Runtime + App Sandbox；更新包靠 appcast Ed25519 验签 + Team 校验 |
| Cookie Jar 落盘为明文 | 接受 | 「自动管理 Cookie」（默认开）把持久 cookie（带 `Expires` / `Max-Age`）明文写入项目 `.trequest/cookies.json`（目录 0700 / 文件 0600，`.trequest/` 已 gitignore，不进 Git / 不进历史；会话 cookie 不落盘）。保存 cookie 等于保存会话凭据，项目目录别公开；设置里可一键清空。关掉开关则不传 jar，回到 `URLSession` ephemeral 自带的会话内 cookie（同一会话内可能自动带上 cookie） |
| 脚本无 JS 堆内存上限 | 接受（中期改进） | JavaScriptCore 无公开 API；中期走 XPC / 子进程隔离 |

## 报告问题

本仓库本地优先、单人维护；发现安全问题请直接在 GitHub 仓库提 issue（不要贴真实凭证）。
