# AppCast

把 agent 正在操作的浏览器投给一个人，让他看一眼、接管一步，再交还。

两个部署点：

- **个人 Mini**（tailnet）：Codex 操作 Ego，需要确认时投到手机 / MBA。
- **公司公用 Mini**（内网）：每个账户一个 Ego 实例，各自看自己那份。

看的人不装任何东西，用浏览器打开一个地址。App 只装在 host 上。

## 现在的状态

骨架已建，`capture/` 和 `relay/` 已经打通：ScreenCaptureKit → VideoToolbox → Unix socket → pion WebRTC → 浏览器 `<video>`。

还没做：输入、身份、会话注册表、手机端验证。

## 先读什么

| 文件 | 内容 |
|---|---|
| `docs/adr/` | 决策记录，改动前先看这里 |
| `AGENTS.md` | 部署目标、运行约束、命令入口 |
| `docs/runbook-rebuild.md` | 换机器时照着做 |
| `protocol/` | capture / relay / viewer 三端共享的契约 |

## 命令

```sh
make doctor    # 本机工具链与 GUI 会话检查
make check     # schema 校验
```
