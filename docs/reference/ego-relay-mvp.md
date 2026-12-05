# MVP 参照物

不拷代码。需要的时候按下面的路径去看原件。

| 位置 | 内容 |
|---|---|
| https://mini.tail19671a.ts.net/docs/ego-relay-mvp/ | 实验手册（2026-12-05） |
| MBA `/Users/hanfeizi/Studio/projects/ego-relay` | 源码，有版本管理 |
| Work `/Users/abc/ego-relay-test` | 运行副本与已授权的原生组件 |

## 值得参考的部分

- `webrtc_server.py`：H.264 / RTP 时间戳、发送节拍、PLI 的处理
- `control.mjs`：网页输入与中文 IME 的确认时序
- `webrtc.html`：观众端布局与输入框承接
- `media_smoke.py` / `ime_input.test.cjs`：回归检查的做法

## 明确不继承的部分

- 窗口几何匹配、37×43 像素平移、固定 TaskSpace 1 → 见 ADR-0003
- MBA 作为源码源、shell 脚本复制到 Work → 见 AGENTS.md
- 两个终端前台启动、无守护 → 见 ADR-0004

首次引用具体文件时，把当时的 commit 补在这里。
