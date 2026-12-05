# app — macOS host

菜单栏程序（个人）或 LaunchAgent（公司）。未实现。

职责：

- 拉起和管理 Ego 实例（一个账户一个 profile）
- 维护 `账户 → profile → PID → 窗口 → 会话` 映射
- 选择窗口、开/关会话
- 展示当前连接者，提供"踢出"
- 安装时引导两项权限

不做：采集和编码（在 `capture/`），传输（在 `relay/`），页面（在 `viewer/`）。
