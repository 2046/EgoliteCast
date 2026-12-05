# viewer — 观众端页面

静态页。未实现。手机优先，不装客户端。

- `/` 索引：只列当前身份可见的会话
- `/s/<id>` 会话页：看 / 接管 / 交还
- 输入事件格式见 `protocol/schema/input.schema.json`，坐标归一化
- 中文输入：本地输入框承接系统输入法，只在组合确认后发 `text.insert`
- 拿不到 secure context（内网 HTTP）时禁用剪贴板、通知等能力，不要整页失败
