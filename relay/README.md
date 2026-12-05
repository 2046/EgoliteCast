# relay — 会话、信令、WebRTC

Go + pion。已可运行，v0 范围：**单向视频，无输入、无鉴权、无会话注册表**。

## 用法

```sh
cd relay
go build -o appcast-relay .

./appcast-relay -listen 127.0.0.1:8787 -web ../viewer -socket /tmp/appcast-capture.sock
```

另一个终端投屏：

```sh
capture/.build/release/appcast-capture --bundle-id com.citrolabs.ego.lite \
  --seconds 300 --socket /tmp/appcast-capture.sock
```

浏览器打开 `http://127.0.0.1:8787/`。

## 接口

| 路径 | 说明 |
|---|---|
| `/` | 静态页，来自 `-web` 目录 |
| `POST /offer` | `{"sdp":"…"}` → `{"sdp":"…"}`；非 trickle，等 ICE 收集完再回 |
| `/health` | capture 是否在、帧数、观众数、分辨率、上一帧距今 |

## v0 实测（2026-12-05）

Chrome 窗口 1920×1058，30fps，本机：

- relay 收到 1015 帧，`lastFrameAgoMs` 稳定在 20ms 以内
- Chromium 里 `<video>` `readyState=4`，`videoWidth=1920`
- 画布采样平均亮度 125，86% 像素非黑——确认是真解码，不是黑帧
- 新观众从下一个关键帧开始出画（GOP 2s），目前没有 PLI 请求

## 还没做

- **输入**：观众端事件 → DataChannel → 目标实例（CDP / 合成事件）
- **身份**：`whois` / `capability`（ADR-0001）
- **会话注册表**：现在没有 `/s/<id>`，一个 relay 只服务一路采集
- 多观众、控制权状态机、PLI 主动请求关键帧

## 已知取舍

- 默认 MediaEngine 的 H.264 fmtp 是 `profile-level-id=42e01f`，实际流是 baseline 4.2。
  Chromium 接受；Safari 和移动端要单独验。
- 非 trickle 信令：局域网够用，广域链路上会多等一轮 RTT。
- 帧时长固定 33ms，没有按实际 PTS 计算抖动。
