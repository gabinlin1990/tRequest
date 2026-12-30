# tRequest

本地优先的 macOS 原生 API 测试客户端。请求、凭证解析、脚本、断言全部在本机完成；项目就是一个 Git 仓库。

- 需求：`docs/PRD.md`
- 架构与项目目录模型：`docs/ARCHITECTURE.md`
- 开发须知（给 AI / 协作者）：`AGENTS.md`

## 命令

```bash
swift build                 # 编译
swift test                  # 跑单测
bash scripts/test.sh        # 类型检查 + 编译 + 单测（提交前必跑）
bash scripts/build-app.sh   # 组装 build/tRequest.app（本地签名）
```
