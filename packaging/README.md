# packaging — 签名、安装、自启

已落地的部分：

- `make bundle`：组装 `dist/EgoliteCast.app`，优先用自签身份 `EgoliteCast Dev` 签名
  （`scripts/dev-sign-identity.sh` 创建），没有则退回 ad-hoc
- `make install`：装到 `~/Applications`，写并加载 `com.egolitecast.host` LaunchAgent
- LaunchAgent 用 `KeepAlive`，App 崩了会被拉起；relay 作为子进程由 App 管理，
  父进程消失时自己退出，不留占端口的孤儿

还没做：

- Developer ID 签名 + 公证 + staple：ad-hoc 签名重编会掉 TCC 授权，产品里不能有这个问题
- `install.sh`：幂等安装，装 App、起 LaunchAgent、检查两项授权
- LaunchAgent：登录后自启，运行在 GUI 会话里
- 不提交任何已签名的产物到仓库（见 ADR-0004）
