#!/bin/zsh
# 本机工具链与运行环境检查。
set -u

missing=0

probe() {
	local name=$1 cmd=$2 ver=${3:---version}
	if command -v "$cmd" >/dev/null 2>&1; then
		printf '  ok    %-10s %s\n' "$name" "$("$cmd" $ver 2>&1 | head -1)"
	else
		printf '  MISS  %-10s 未安装\n' "$name"
		missing=1
	fi
}

echo "工具链"
probe swift swift
probe go go version
probe node node
probe python3 python3
probe tailscale tailscale

echo
echo "运行环境"
if launchctl print "gui/$(id -u)" >/dev/null 2>&1; then
	echo "  ok    GUI 会话存在（采集与授权可用）"
else
	echo "  MISS  没有 GUI 会话：纯 SSH 下采集和 TCC 授权都做不了"
	missing=1
fi

if [ ! -t 0 ]; then :; fi

echo
echo "数据目录"
home=${EGOLITECAST_HOME:-$HOME/EgoliteCast}
if [ -d "$home" ]; then
	echo "  ok    EGOLITECAST_HOME=$home"
else
	echo "  --    EGOLITECAST_HOME=$home 还不存在（首次安装时创建）"
fi

exit $missing
