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
- 输入：观众端点击 → DataChannel → relay → CDP `Input.dispatchMouseEvent`，
  目标页计数从 `clicks:1` 到 `clicks:2`
- 多会话：`/sessions` 返回 live 会话，`/s/<id>` 各自独立

## 还没做

- **身份与权限**：现在 `/sessions` 对所有访问者列出全部会话，`/s/<id>` 也不校验。
  ADR-0001 的 `whois` / `capability` 还没落地。
- 多观众、控制权状态机、PLI 主动请求关键帧
- CDP 断线不自动重连，要重启 relay
- 键盘只映射 Enter/Tab/Backspace/Escape/Delete/方向键/Home/End

## 已知取舍

- 坐标映射靠"采集高度 − 页面视口高度"推算浏览器 chrome 高度，要求页面内容横向铺满窗口；
  换窗口尺寸靠每 3 秒刷新度量自愈。
- 默认 MediaEngine 的 H.264 fmtp 是 `profile-level-id=42e01f`，实际流是 baseline 4.2。
  Chromium 接受；Safari 和移动端要单独验。
- 非 trickle 信令：局域网够用，广域链路多等一轮 RTT。
- 帧时长固定 33ms，没有按实际 PTS 计算抖动。
