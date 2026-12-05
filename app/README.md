# app — macOS host

菜单栏程序。负责起 relay、起采集、显示状态；采集和编码在 `capture/` 库里，传输在 `relay/`，页面在 `viewer/`。

```
Sources/EgoliteCast/main.swift        入口，accessory（无 Dock 图标）
Sources/EgoliteCast/Config.swift      ~/EgoliteCast/config.json
Sources/EgoliteCast/RelaySupervisor.swift  relay 子进程 + 挂了自动重启
Sources/EgoliteCast/SessionRunner.swift    每个会话：找窗口 → 采集 → 断了重来
Sources/EgoliteCast/Menu.swift        菜单栏菜单
```

## 配置

`EGOLITECAST_HOME` 默认 `~/EgoliteCast`：

```json
{
  "listen": "127.0.0.1:8787",
  "authn": "none",
  "defaultBundleID": "com.citrolabs.ego.lite",
  "sessions": [
    { "id": "me", "account": "me", "cdp": "http://127.0.0.1:9333" }
  ]
}
```

- `cdp` 用来（1）找 Ego 进程的 pid（谁在监听这个端口）；（2）取视口尺寸做内容区裁剪。
- 没有 `cdp` 时按 `bundleID` 选窗口，整窗采集。
- `relay-sessions.json` 从这份配置派生，不用手改。

## 打包与运行

```sh
make bundle   # dist/EgoliteCast.app：菜单栏程序 + relay + viewer，ad-hoc 签名
make run      # open dist/EgoliteCast.app
make install  # 装到 ~/Applications 并挂 LaunchAgent（登录自启）
```

## 权限

- 首次从 Finder / LaunchAgent 启动时，系统会要屏幕录制权限，在
  「系统设置 → 隐私与安全性 → 屏幕录制」里勾选 EgoliteCast。
- 开发时直接从终端跑 `dist/EgoliteCast.app/Contents/MacOS/EgoliteCast` 会继承终端的授权，不会弹窗。
- 构建默认用自签身份 `EgoliteCast Dev`（先跑一次 `scripts/dev-sign-identity.sh` 创建）。
  固定证书后重建不会再掉授权；没有这个身份时退回 ad-hoc，每次重建都要重新勾选。
- 正式发布走 Developer ID（见 `docs/adr/0004`）。

## 还没做

- 多账户 / 多 profile 的实例管理（ADR-0003），现在只按配置里的会话起采集
- 踢出观众、控制权仲裁
- 菜单里的会话状态是轮询刷新，没有推送
