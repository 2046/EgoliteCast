# viewer — 观众端页面

Vue 3 + Vite，构建产物是静态文件，由 relay 直接 serve（不装客户端，手机优先）。

- `npm ci && npm run build` → `dist/`（`make viewer` 会自动做）
- relay 的 `-web` 指向 `dist`：`/` 读 `dist/index.html`，`/s/<id>` 读 `dist/session.html`，`/assets/*` 是打包产物
- 源码：`index.html`（首页入口）/ `session.html`（实时页入口）/ `src/`（App.vue、views/、components/、styles/）
- `src/session-client.js` 是连接 + 输入的共享模块（WebRTC / data channel / 指针 / 键盘 / IME / 剪贴板），首页浮层和实时页共用

- `/` 索引：只列当前身份可见的会话
- `/s/<id>` 会话页：看 / 接管 / 交还
- 输入事件格式见 `protocol/schema/input.schema.json`，坐标归一化
- 中文输入：本地输入框承接系统输入法，只在组合确认后发 `text.insert`
- 拿不到 secure context（内网 HTTP）时禁用剪贴板、通知等能力，不要整页失败
