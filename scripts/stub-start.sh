#!/bin/sh
# stub-start.sh —— 用桩跑一遍 start_service，验证"命令 + 环境变量"契约
#
#   sh scripts/stub-start.sh
#
# CI 用它守住 SPEC.md 的进程环境契约：改了 etc/init.d/magpie 却让服务
# 起不来（端口拼错、env 名写错、参数没传），语法检查看不出来。
#
# 三个用例：serve+lan、web+lan、serve+仅回环。

set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
INITD="$ROOT/etc/init.d/magpie"
[ -f "$INITD" ] || { echo "找不到 $INITD" >&2; exit 1; }

fail=0

run_case() { # $1 = 名称, $2 = mode, $3 = lan(1/0), $4.. = 期望出现的片段
	_name=$1; _mode=$2; _lan=$3
	shift 3
	_out=$(MODE="$_mode" LAN="$_lan" ROOTDIR="$ROOT" sh -c '
		# ---- procd / rc.common 桩 ----
		config_load() { :; }
		config_get() { # var section option default
			case "$3" in
				mode)        eval "$1=\$MODE" ;;
				listen_lan)  eval "$1=\$LAN" ;;
				port)        eval "$1=3430" ;;
				gateway_port) eval "$1=3425" ;;
				data_dir)    eval "$1=/tmp/stub-home" ;;
				cache_dir)   eval "$1=/tmp/stub-cache" ;;
				bin)         eval "$1=/tmp/stub-home/bin/magpie" ;;
				*)           eval "$1=\${4-}" ;;
			esac
		}
		config_get_bool() { config_get "$@"; }
		procd_open_instance() { echo "OPEN $1"; }
		procd_set_param() {
			case "$1" in
				command) shift; echo "CMD: $*" ;;
				env) shift; for e in "$@"; do echo "ENV: $e"; done ;;
				*) : ;;
			esac
		}
		procd_append_param() {
			case "$1" in
				command) shift; echo "CMD+: $*" ;;
				env) shift; for e in "$@"; do echo "ENV: $e"; done ;;
			esac
		}
		procd_close_instance() { echo "CLOSE"; }
		procd_add_reload_trigger() { :; }
		logger() { :; }
		uci() { return 0; }
		# 假二进制要在替身 mkdir 之前建出来，否则 start_service 的 mkdir 是空操作
		mkdir -p /tmp/stub-home/bin /tmp/stub-cache 2>/dev/null
		: > /tmp/stub-home/bin/magpie
		chmod 755 /tmp/stub-home/bin/magpie
		mkdir() { :; }
		. "$ROOTDIR/etc/init.d/magpie"
		start_service
	' 2>&1)

	echo "== 用例 $_name"
	echo "$_out" | sed 's/^/   /'

	_ok=1
	# 1) 子命令
	case "$_mode" in
		web) echo "$_out" | grep -q "CMD: .* web " || _ok=0 ;;
		*)   echo "$_out" | grep -q "CMD: .* serve " || _ok=0 ;;
	esac
	# 2) 页面地址参数
	echo "$_out" | grep -Eq "(--web=|--addr )" || _ok=0
	# 3) 网关地址：lan=1 必须 0.0.0.0，lan=0 必须 127.0.0.1
	if [ "$_lan" = "1" ]; then
		echo "$_out" | grep -q "MAGPIE_ADDR=0.0.0.0:" || _ok=0
	else
		echo "$_out" | grep -q "MAGPIE_ADDR=127.0.0.1:" || _ok=0
	fi
	# 4) 额外期望片段
	for want in "$@"; do
		echo "$_out" | grep -q -- "$want" || { echo "   !! 缺 $want"; _ok=0; }
	done

	if [ "$_ok" = 1 ]; then
		echo "   -> PASS"
	else
		echo "   -> FAIL"
		fail=1
	fi
	echo
}

run_case "serve + 局域网"   serve 1 "HOME=/tmp/stub-home" "XDG_CONFIG_HOME=/tmp/stub-home/.config"
run_case "web + 局域网"     web   1 "--gateway" "--no-open"
run_case "serve + 仅回环"   serve 0

rm -rf /tmp/stub-home /tmp/stub-cache 2>/dev/null

if [ "$fail" != 0 ]; then
	echo "start_service 契约未通过" >&2
	exit 1
fi
echo "start_service 契约全部通过"
