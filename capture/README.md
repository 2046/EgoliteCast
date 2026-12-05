# capture — 采集与编码 shim

Swift。已可运行。

- 输入：一个窗口（ScreenCaptureKit `SCContentFilter(desktopIndependentWindow:)`）
- 输出：H.264 Annex B，每个关键帧前重贴 SPS/PPS，可直接 `ffprobe` / VLC 打开
- 编码：VideoToolbox 硬件，baseline，无 B 帧，实时模式

## 用法

```sh
cd capture
swift build -c release

# 列出可采集窗口
.build/release/appcast-capture --list

# 采 Ego 5 秒
.build/release/appcast-capture --bundle-id com.citrolabs.ego.lite --seconds 5

# 指定 PID，限制尺寸和码率，结果另存
.build/release/appcast-capture --pid 1234 --seconds 10 --fps 30 \
  --max-width 1920 --max-height 1200 --bitrate-bps 8000000 \
  --out /tmp/x.h264 --metrics /tmp/x.json

# 直接投给 relay（帧封装见 protocol/README.md）
.build/release/appcast-capture --bundle-id com.citrolabs.ego.lite \
  --seconds 300 --socket /tmp/appcast-capture.sock
```

同 bundle 有多个窗口时取面积最大的，并把候选打印出来；想固定就传 `--pid`。

## 实测（2026-12-05, work, M 系列）

Chrome 窗口 2560×1410 pt → 1920×1058 px，30fps，3.2 秒：

| 指标 | 值 |
|---|---|
| 采集 / 输出帧率 | 28.2 / 28.2 fps |
| 帧数 | 91 进 91 出 |
| 编码延迟 p50 / p95 | 13.7 / 16.0 ms |
| CPU | 4% |
| 码率 | 1.96 MB / 3.2s ≈ 4.9 Mbps |

这是"能跑"的证据，不是基准。场景（YouTube 视频）、分辨率、网络都没固定。

## 已知限制

- 窗口最小化或不在当前 Space 时采不到帧（`isOnScreen=false`）。选择窗口时优先在屏上的，
  并打印候选；`--list` 每行会标 `on` / `off`。
- 同一实例可能有多个同尺寸窗口（一个在屏上、一个在屏外），不带 `--pid` 时按"在屏优先 + 面积最大"选。
- 命令行工具直接调用需要先 `NSApplication.shared` 初始化，否则崩在 `CGS_REQUIRE_INIT`。
- 屏幕录制权限：开发时授予终端即可；部署时授予 .app（见 packaging/）。
- 硬件编码不可用时会退回软件编码并在 stderr 提示。

## 下一步

- 帧时间戳按编码包 PTS 走，已做；RTP 时间戳留给 relay 的 pion 处理
- 输出侧加背压：socket 写不动时丢非关键帧，不要排队
- 支持按 profile 起 Ego 实例（ADR-0003）
