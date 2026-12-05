# 换机重建

目标：一台全新的 Mini，10 分钟内恢复到一个可用的 host。

前置：能在那台机器上登录图形界面（不是只有 SSH）。

## 1. 装 App 并授权

```sh
rsync -a --exclude .git ./ mini:EgoliteCast-src/
ssh mini 'cd EgoliteCast-src && zsh scripts/install.sh'   # 待实现
```

然后在 **图形界面** 里：

- 系统设置 → 隐私与安全性 → 屏幕录制 → 勾选 EgoliteCast
- 系统设置 → 隐私与安全性 → 辅助功能 → 勾选 EgoliteCast

两项都必须人工点。纯 SSH 下做不了。

## 2. 恢复状态

```sh
rsync -a ~/EgoliteCast/data/ mini:EgoliteCast/data/
```

`data/` 里真正值钱的是 `profiles/`——已经登录过的浏览器状态。其余可重建。

## 3. 起服务

App 登录后自启（LaunchAgent），或手动：

```sh
ssh mini 'open -a EgoliteCast'
```

## 4. 验收

```sh
ssh mini 'cd EgoliteCast-src && make doctor'
```

- `make doctor` 全绿（GUI 会话、工具链、数据目录）
- 浏览器打开 `https://<host>/`，能看到自己的会话
- 投一个窗口，手机上看得到、点得动、中文能提交

四项都过才算重建完成。任何一项不过，先看对应 ADR 里的约束，不要临场改架构。
