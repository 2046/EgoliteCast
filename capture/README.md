# capture — 采集与编码

Swift。采集库 + 一个调试用 CLI。

- 输入：一个窗口（ScreenCaptureKit `SCContentFilter(desktopIndependentWindow:)`）
- 输出：H.264 Annex B，每个关键帧前重贴 SPS/PPS，可直接 `ffprobe` / VLC 打开
- 编码：VideoToolbox 硬件，baseline，无 B 帧，实时模式

采集层**不认识任何具体应用**：按 `pid` / `bundle id` / 标题选窗口。
`--cdp` 只是可选的内容区裁剪能力——任何开了 DevTools 端口的 Chromium 都能用，
其他应用整窗采集，行为不变。

## 结构

```
Sources/CastKit/   库：窗口选择、SCStream、编码、socket 帧封装、内容区裁剪
Sources/egolite-capture/  调试用 CLI
```

App（`app/`）链接同一个库，在自己的进程里跑采集——权限只授予一次。

## 用法

```sh
cd capture
swift build -c release

# 列出可采集窗口
.build/release/egolite-capture --list

# 整窗采 Ego 5 秒
.build/release/egolite-capture --bundle-id com.citrolabs.ego.lite --seconds 5

# 只采页面内容区（裁掉工具栏）：给 CDP 地址就会问视口尺寸
.build/release/egolite-capture --pid 1234 --cdp http://127.0.0.1:9333 --seconds 5

# 直接投给 relay（帧封装见 protocol/README.md）
.build/release/egolite-capture --pid 1234 --seconds 300 \
  --cdp http://127.0.0.1:9333 --socket /tmp/egolite-capture.sock
```

同 bundle 有多个窗口时取面积最大的，并优先在屏上的；想固定就传 `--pid`。

## 内容区裁剪

`--cdp http://host:port` 时：

1. 连上该端口的 DevTools，问页面 `innerWidth / innerHeight`；
2. 窗口高（point）减视口高 = 顶部 chrome 高度；
3. 用 `SCStreamConfiguration.sourceRect` 把采集区域裁到内容区。

所以观众端看到的就是页面本身，没有标签栏和地址栏。
换算点击坐标时也不再需要 `devicePixelRatio`：采集画面正好是视口，直接乘视口尺寸。

窗口尺寸变化后裁剪不会自动跟随，重开会话即可（App 里是"重新开始采集"）。

## 实测（2026-12-05, work, M4 Pro）

ego lite 窗口 1200×869 pt → 裁掉顶部 80 pt → 1824×1200 px，30fps：

| 指标 | 值 |
|---|---|
| 采集 / 输出帧率 | 27 / 27 fps（3 秒样本） |
| 编码延迟 p50 / p95 | 5.8 / 6.1 ms |
| 点击映射 | 视口中心 0.500,0.500 → CSS 594,390（视口 1188×781）|

## 已知限制

- 窗口最小化或不在当前 Space 时采不到帧（`isOnScreen=false`）。
- 命令行工具直接调用需要先 `NSApplication.shared` 初始化，否则崩在 `CGS_REQUIRE_INIT`。
- 屏幕录制权限：开发时授予终端即可；部署时授予 .app。
- 硬件编码不可用时会退回软件编码并在 stderr 提示。
- 窗口缩放后裁剪矩形不会自愈，需要重开会话。

## 下一步

- 输出侧加背压：socket 写不动时丢非关键帧，不要排队
- 窗口尺寸变化时自动重建编码会话
