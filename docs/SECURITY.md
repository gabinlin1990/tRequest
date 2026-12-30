# 安全基线（结论版）

tRequest 是本机运行、本地优先的 API 调试工具：请求、凭证、脚本、历史都在本机；除用户显式发起的请求、用户配置的凭证端点、用户触发的更新检查 / 下载外不发任何网络请求，不收集遥测。本文只写「什么会被拒绝 / 什么会被脱敏 / 什么已知接受」，实现细节与测试见 `docs/ARCHITECTURE.md` §12 与 CHANGELOG「安全加固」。

## 会拒绝（不发送）

- **非法请求头**：头名必须是 RFC 7230 token（不能有空名、空格、冒号、CR / LF、控制字符、非 ASCII）；头值不能含 CR / LF / NUL / 其它控制字符（HTAB 允许）。解析后的请求头（含环境变量、脚本 `env.set`、`{{cred:…}}`、认证注入、`Content-Type`）统一校验，非法的**跳过**并记进 `RequestPreparation.warnings`；脚本 `request.setHeader` / `setHeaders` 直接报错；cURL `-H` 记 warning 忽略。
- **非 http / https 协议**：`file:` / `ftp:` / `gopher:` / `data:` 等在准备阶段与发送前直接报 `unsupportedScheme`；重定向到非 http(s) 目标不跟随（3xx 原样返回）；cURL 导入给 warning。
- **跨 origin 重定向的凭据**：目标 host / 端口 / 协议与初始请求不同（含 `https → http` 降级）时剥离 `Authorization` / `Proxy-Authorization` / `Cookie`；同源保留（URLSession 会清掉凭据头，由初始请求补回）。
- **脚本超出保护能力**：`ScriptLimits.requireTimeoutEnforcement`（默认开）下，拿不到 / 设不上执行超时上限时**拒绝执行脚本**（不会静默无超时地跑）；脚本源码超过 `maxScriptCharacters`（默认 200 000 字符）拒绝执行；日志条数 200 / 单条 4000 / 总长 20 000 封顶。
- **非法 multipart 文件路径**：为空、含 NUL、指向目录时报 `invalidFilePath`；multipart 的 `Content-Type` / 字段名 / 文件名去掉 CR / LF 与控制字符（引号、反斜杠转义），`Content-Type` 只保留第一个 CR/LF 之前的部分。

## 会脱敏 / 收紧权限

- **历史（`.trequest/history/history.json`）**：敏感请求头（`Authorization`、`Proxy-Authorization`、`Cookie`、`Set-Cookie`、`X-Api-Key` 等名字任意分段命中 `authorization / cookie(s) / token(s) / secret(s) / password / passwd / pwd / apikey / key / credential(s) / signature / sig / auth / bearer / session / sessionid`）的值、URL 里敏感 query 参数的值、URL userinfo 密码 → `••••`（构造条目时脱敏，读 / 写各再兜一次）。旧版本的明文历史读出来就是脱敏值，下一次写盘即清掉磁盘明文。
  - 不脱敏：请求体、响应预览（只是响应体文本，不含响应头所以不含 `Set-Cookie`）、环境名。
  - **重放 / 载入编辑器**：历史文件里没有凭据可带。App 的重放与「载入到编辑器」都走 `RequestHistoryEntry.replayRequest`（去掉值为 `••••` 的敏感头与 query 项，占位符既不发出去也不存回项目）；`RequestPreparer` 作为兜底也会跳过这些占位符并给 warning（不会把 `••••` 当真实值发出去）。需要认证的请求请用「认证」里的凭证引用或环境变量重新补齐；URL 里被掩码的 `?api_key=••••` 仍需手动改回真实值（准备阶段会给 warning）。
- **本地文件权限**：`.trequest/` 与子目录 0700、其下文件（`state.json`、`history.json`、缓存）0600；首次打开项目 / 历史读写时顺手修正旧权限；`$TMPDIR` 的响应 / 请求体缓存在 0700 目录、文件 0600。仓库根 `.gitignore` 含 `.trequest/`（生成的项目 `.gitignore` 也一直有）。
- **multipart 外部文件确认**：项目目录之外的 multipart 文件（含 `../` 穿越、符号链接指向外部）会列进 `RequestPreparation.externalFilePaths`（规范化路径 + 字节数 + 字段名）。App 在发送前弹 `NSAlert` 列出路径 / 大小 / 字段名，**默认按钮是「取消」**（回车 = 取消），「仍要发送」是次要按钮；用户取消 → 不发送、不记历史。请求里的文件都在项目目录内时不弹。cURL `-F @绝对路径` / `..` 导入时给 warning。

## 已知接受 / 待产品决策

| 项 | 现状 | 说明 |
|---|---|---|
| 凭证 vault 主密钥常驻内存 | 接受 | 主密钥读出后缓存在进程内不 zeroize，`AfterFirstUnlockThisDeviceOnly`（锁屏后仍可取）；本机单用户工具可接受 |
| 响应体落盘无大小上限 | 待做 | 恶意 / 故障服务器可把 `.trequest/cache/` 或 `$TMPDIR` 写满；计划加可配置上限 |
| cURL `-u user:pass` 写入明文 Authorization | 已有警告，待产品决策 | 模型里没有存凭证真值的位置，解析与「复制为 cURL」都提示；计划提供「改为新建凭证引用」 |
| ATS 全局放开（`NSAllowsArbitraryLoads`） | 设计取舍 | API 调试工具必须能请求任意 http 目标；更新器自身强制 https |
| 发布签名不公证 | 分发取舍 | Apple Development + Hardened Runtime + App Sandbox；更新包靠 appcast Ed25519 验签 + Team 校验 |
| URLSession 会话内 cookie | 待确认 | ephemeral 配置无持久存储，但同一会话内可能自动带上 cookie |
| 脚本无 JS 堆内存上限 | 接受（中期改进） | JavaScriptCore 无公开 API；中期走 XPC / 子进程隔离 |

## 报告问题

本仓库本地优先、单人维护；发现安全问题请直接在 GitHub 仓库提 issue（不要贴真实凭证）。
