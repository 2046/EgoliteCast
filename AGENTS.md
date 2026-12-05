# EgoliteCast

把 agent 正在操作的浏览器（或任意窗口）投给一个人，接管一步，再交还。

## 部署目标

- **个人 Mini**：`mini`，个人项目，部署目标就是它。
  **不是容器部署。** host 是一个签名过的 macOS App + LaunchAgent，必须跑在登录着的 GUI 会话里——
  ScreenCaptureKit 和辅助功能授权都需要 GUI 会话，纯 SSH 起不来。
- **公司公用 Mini**：公司项目，部署未配置。agent 不部署、不连过去改东西。

同步仍然用 `rsync`，但目标不是 `docker compose`，是 `~/EgoliteCast` 目录 + LaunchAgent。

## 开发环境

开发和调试都在 `work` 上做。mini 不参与日常开发，只在部署和授权验收时出现。

## 运行约束

- 权限（屏幕录制、辅助功能）只在安装时由人在图形界面里授予，不做运行时自动恢复。
- 机器可替换。除 `EGOLITECAST_HOME`（默认 `~/EgoliteCast`）之外，任何东西都必须能从仓库 + 一次安装重造。
- 仓库里不存状态：不存 `data/`、不存 `.app`、不存日志。

## 命令入口

```sh
make doctor    # 工具链 + GUI 会话检查
make check     # schema 校验
make bundle    # 组装 dist/EgoliteCast.app（菜单栏程序 + relay + viewer）
make run       # 打开 dist/EgoliteCast.app
make install   # 装到 ~/Applications 并挂 LaunchAgent
make protocol  # 从 protocol/schema 生成各端类型（待实现）
```

## 目录

顶层目录 = 部署单元：`app/` `capture/` `relay/` `viewer/`，加共享的 `protocol/`。
新增目录前先想清楚它是不是一个独立启动、独立挂的进程。

## 不要做

- 不要把 MVP（ego-relay）的代码拷进来当依赖，`docs/reference/` 只记路径。
- 不要为 tailnet 写特例：身份和通路都是 provider，见 ADR-0001 / 0002。
- 不要用 workspace 工具把四种运行时绑在一起（ADR-0005）。
