# relay — 会话注册表、信令、WebRTC

Go + pion。已可运行：**多会话、单向视频 + CDP 输入**。还没有身份、权限过滤、多观众仲裁。

## 用法

采集进程和 relay 通过 Unix socket 连接；每个采集连接先发一个 hello，带 session id
（见 `protocol/README.md`）。

```sh
cd relay
go build -o appcast-relay .

# 会话配置，3 秒轮询 mtime，改完自动生效
cat > /tmp/appcast-sessions.json <<'EOF'
[ { "id": "me", "account": "me", "cdp": "http://127.0.0.1:9333" } ]
EOF

./appcast-relay -listen 127.0.0.1:8787 -web ../viewer \
  -authn capability \
  -sessions /tmp/appcast-sessions.json \
  -socket /tmp/appcast-capture.sock
```

另一个终端：

```sh
capture/.build/release/appcast-capture --pid <ego-pid> --session me --account me \
  --seconds 300 --socket /tmp/appcast-capture.sock
```

浏览器打开 `http://127.0.0.1:8787/` 看会话列表，点进去是 `/s/me`。

单会话快速跑，不用配置文件：`-cdp http://127.0.0.1:9333 -session s1`。

## 身份（ADR-0001）

`-authn` 三选一：

| 模式 | 行为 | 用在 |
|---|---|---|
| `none` | 谁都能看 | 本机开发 |
| `whois` | 用来源 IP 跑 `tailscale whois`，与会话的 `owner` 比对 | 个人 Mini |
| `capability` | `/s/<id>?t=<token>` 一次性换设备 cookie，之后按 cookie 放行 | 公司内网 |

`whois` 的结果按 IP 缓存 60 秒。`capability` 模式下，会话配置里没写 `token` 时启动会生成一个并打进日志；
设备凭证目前只在内存里，重启要重新配对（持久化还没做）。

## 接口

| 路径 | 说明 |
|---|---|
| `/` | 会话索引页 |
| `/s/<id>` | 观众端 |
| `/sessions` | 会话列表 JSON |
| `POST /offer?session=<id>` | 信令，非 trickle |
| `/health` | 会话总数与在线数 |

## 实测（2026-12-05）

- 视频：1054×1200，30fps，Chromium 里 `readyState=4`，连续出画
- 新观众加入时 relay 向采集端发 `force-key`，不用等 2 秒 GOP
- 输入：观众端点击 → DataChannel → relay → CDP `Input.dispatchMouseEvent`，
  目标页计数从 `clicks:1` 到 `clicks:2`
- 多会话：`/sessions` 返回 live 会话，`/s/<id>` 各自独立
- 统计：视频上右键出本机菜单，选「统计信息」开浮层；采集侧每 2 秒经 DataChannel 发一条 `stats`
  （窗口、源尺寸、fps、编码 p50/p95、出帧/关键帧），与本机 `getStats()` 并排显示。
  `⌘/Ctrl + 右键` 直接把右键转发给远端页面，不弹菜单。

## 还没做

- 多观众、控制权状态机
- 设备凭证持久化与撤销接口（ADR-0004 里的 `devices.json` 还没落）
- 断网后的 ICE restart（现在断线要刷新页面）
- 键盘只映射 Enter/Tab/Backspace/Escape/Delete/方向键/Home/End/PageUp/PageDown

## 已知取舍

- 坐标映射靠"采集高度 − 页面视口高度"推算浏览器 chrome 高度，要求页面内容横向铺满窗口；
  换窗口尺寸靠每 3 秒刷新度量自愈。
- 默认 MediaEngine 的 H.264 fmtp 是 `profile-level-id=42e01f`，实际流是 baseline 4.2。
  Chromium 接受；Safari 和移动端要单独验。
- 非 trickle 信令：局域网够用，广域链路多等一轮 RTT。
- CDP 断开后每 3 秒重连；重连期间输入被丢弃，画面不受影响。
- `whois` 模式没有在真实 tailnet 上验证过（本机回环查不到身份）。
- 帧时长固定 33ms，没有按实际 PTS 计算抖动。
