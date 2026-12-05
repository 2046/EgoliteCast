# packaging — 签名、安装、自启

未实现。

- Developer ID 签名 + 公证 + staple：ad-hoc 签名重编会掉 TCC 授权，产品里不能有这个问题
- `install.sh`：幂等安装，装 App、起 LaunchAgent、检查两项授权
- LaunchAgent：登录后自启，运行在 GUI 会话里
- 不提交任何已签名的产物到仓库（见 ADR-0004）
