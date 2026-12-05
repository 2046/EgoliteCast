# EgoliteCast

把 agent 正在操作的浏览器投给一个人，让他看一眼、接管一步，再交还。

两个部署点：

- **个人 Mini**（tailnet）：Codex 操作 Ego，需要确认时投到手机 / MBA。
- **公司公用 Mini**（内网）：每个账户一个 Ego 实例，各自看自己那份。

看的人不装任何东西，用浏览器打开一个地址。App 只装在 host 上。

## 现在的状态

主机侧已经是一个可双击的菜单栏 App：`make bundle` 出一个 `EgoliteCast.app`，菜单栏里能看状态、打开/复制查看链接，relay 和采集都由它拉起。

链路：ScreenCaptureKit（**只采页面内容区**，不含浏览器工具栏）→ VideoToolbox → Unix socket → pion WebRTC → 浏览器 `<video>`；观众端的鼠标和键盘经 DataChannel 走到 CDP `Input`。

采集库不认识任何具体应用，按 pid / bundle id / 标题选窗口；`--cdp` 只是给 Chromium 类应用做内容区裁剪的可选能力。

relay 现在是**多会话**的：每个采集连接用 hello 声明 session id，观众端按 `/s/<id>` 进入，`/` 是会话索引。

身份已经接上：`-authn whois`（tailnet 身份）和 `-authn capability`（一次性 token 换设备 cookie），三个入口都校验。

还没做：mini 真机和手机端验收、多账户/profile 管理、多观众与控制权仲裁、设备凭证持久化。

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
