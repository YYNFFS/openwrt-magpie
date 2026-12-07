#!/bin/sh
# build-apk.sh —— 打两个 apk（magpie / luci-app-magpie）
#
#   scripts/build-apk.sh --arch aarch64_cortex-a53 --version 0.1.5856 --out dist
#   APK_STATIC=/path/apk.static scripts/build-apk.sh ...
#
# 需要 apk-tools 3.x 的静态版（含 mkpkg）：
#   curl -LO https://dl-cdn.alpinelinux.org/alpine/edge/main/x86_64/apk-tools-static-3.0.11-r0.apk
#   tar xzf apk-tools-static-*.apk sbin/apk.static
#
# 包里不含 magpie 二进制（93MB 装不进 128MB flash），只装脚本与配置。
# 未签名 → 安装要 --allow-untrusted。
#
# 输出是原子的：两个包都成功才替换 --out 里的旧文件。

set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
ARCH=""
VERSION=""
OUT="$ROOT/dist"
APK=${APK_STATIC:-}

# 只认这三种；拼错一个字符就装不上目标机，不要在构建时放行
valid_arch() {
	case "$1" in
		aarch64_cortex-a53|aarch64_generic|x86_64) return 0 ;;
	esac
	return 1
}

valid_version() {
	case "$1" in
		''|*[!0-9.]*) return 1 ;;
		.*|*.|*..*) return 1 ;;
	esac
	# 严格 x.y.z：多一段或少一段都不认（CI 的 tag 正则也是三段）
	[ "$(echo "$1" | tr -cd '.' | wc -c)" -eq 2 ]
}

while [ $# -gt 0 ]; do
	case "$1" in
		--arch)
			[ $# -ge 2 ] || { echo "build-apk.sh: --arch 需要参数" >&2; exit 2; }
			shift; ARCH="$1" ;;
		--arch=*) ARCH="${1#*=}" ;;
		--version)
			[ $# -ge 2 ] || { echo "build-apk.sh: --version 需要参数" >&2; exit 2; }
			shift; VERSION="$1" ;;
		--version=*) VERSION="${1#*=}" ;;
		--out)
			[ $# -ge 2 ] || { echo "build-apk.sh: --out 需要参数" >&2; exit 2; }
			shift; OUT="$1" ;;
		--out=*) OUT="${1#*=}" ;;
		--apk-static)
			[ $# -ge 2 ] || { echo "build-apk.sh: --apk-static 需要参数" >&2; exit 2; }
			shift; APK="$1" ;;
		--apk-static=*) APK="${1#*=}" ;;
		-h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
		*) echo "build-apk.sh: 未知参数 $1" >&2; exit 2 ;;
	esac
	shift
done

[ -n "$VERSION" ] || VERSION=$(head -1 "$ROOT/VERSION" | tr -d ' \r\n')
[ -n "$ARCH" ] || ARCH=aarch64_cortex-a53

valid_version "$VERSION" || { echo "版本号不合法：$VERSION（要 x.y.z）" >&2; exit 1; }
valid_arch "$ARCH" || {
	echo "架构不支持：$ARCH" >&2
	echo "  可用：aarch64_cortex-a53 / aarch64_generic / x86_64" >&2
	exit 1
}

if [ -z "$APK" ]; then
	for c in "$ROOT/.tools/apk.static" /tmp/apts/sbin/apk.static /usr/bin/apk.static /sbin/apk.static; do
		[ -x "$c" ] && { APK="$c"; break; }
	done
fi
[ -n "$APK" ] && [ -x "$APK" ] || { echo "缺 apk.static（见脚本头注释），或用 APK_STATIC= 指定" >&2; exit 1; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/magpie-apk.XXXXXX")
trap 'rm -rf "$WORK"' EXIT INT TERM

# 先在 WORK 里出包，两个都成功后再搬去 OUT
STAGE_OUT="$WORK/out"
mkdir -p "$STAGE_OUT"

# ---------- magpie ----------
S="$WORK/magpie"
mkdir -p "$S/usr/bin" "$S/usr/sbin" "$S/usr/share/magpie" "$S/etc/config" "$S/etc/init.d" "$S/etc/uci-defaults"

install -m 0755 "$ROOT/usr/bin/magpie"        "$S/usr/bin/magpie"
install -m 0755 "$ROOT/usr/sbin/magpie-fetch" "$S/usr/sbin/magpie-fetch"
[ -f "$ROOT/scripts/doctor.sh" ] && install -m 0755 "$ROOT/scripts/doctor.sh" "$S/usr/sbin/magpie-doctor"
install -m 0644 "$ROOT/etc/config/magpie"     "$S/etc/config/magpie"
install -m 0755 "$ROOT/etc/init.d/magpie"     "$S/etc/init.d/magpie"
printf '%s\n' "$VERSION" > "$S/usr/share/magpie/VERSION"
chmod 0644 "$S/usr/share/magpie/VERSION"

# 首次开机把服务挂进 /etc/rc.d（apk 没有 post-install，OpenWrt 用 uci-defaults）
cat > "$S/etc/uci-defaults/90-magpie" <<'UCI'
#!/bin/sh
# 只跑一次：把 magpie 加进开机启动
/etc/init.d/magpie enable >/dev/null 2>&1
exit 0
UCI
chmod 0755 "$S/etc/uci-defaults/90-magpie"

# 分发包里绝不能带本机密钥。用 uci 语义判断：单引号、双引号、无引号都算有值。
if command -v uci >/dev/null 2>&1; then
	_kv=$(uci -c "$S/etc/config" -q get magpie.main.web_key 2>/dev/null || true)
else
	_kv=$(sed -n "s/^[[:space:]]*option[[:space:]]\{1,\}web_key[[:space:]]\{1,\}['\"]\{0,1\}\([^'\"]*\)['\"]\{0,1\}[[:space:]]*$/\1/p" \
		"$S/etc/config/magpie" | head -1)
fi
if [ -n "${_kv:-}" ]; then
	sed -i "s/^\([[:space:]]*option[[:space:]]\{1,\}web_key\).*/\1 ''/" "$S/etc/config/magpie"
	echo "! 已清空配置模板里的 web_key"
	# 再确认一次：清洗后必须为空
	_left=$(sed -n "s/^[[:space:]]*option[[:space:]]\{1,\}web_key[[:space:]]\{1,\}['\"]\{0,1\}\([^'\"]*\)['\"]\{0,1\}[[:space:]]*$/\1/p" \
		"$S/etc/config/magpie" | head -1)
	[ -z "${_left:-}" ] || { echo "web_key 清洗失败，仍为 $_left" >&2; exit 1; }
fi

"$APK" mkpkg \
	-I name:magpie \
	-I version:"$VERSION-r0" \
	-I arch:"$ARCH" \
	-I description:"Magpie AI gateway: OpenAI-compatible gateway + web console (CLI build, binary fetched to storage)" \
	-I url:https://github.com/yetone/magpie \
	-I license:MIT \
	-I origin:magpie \
	-I maintainer:"openwrt-magpie" \
	-I depends:ca-bundle \
	-F "$S" -o "$STAGE_OUT/magpie-$VERSION-r0.apk"

# ---------- luci-app-magpie ----------
L="$WORK/luci"
mkdir -p "$L/usr/lib/lua/luci/controller" "$L/usr/lib/lua/luci/view/magpie" "$L/usr/share/rpcd/acl.d"
install -m 0644 "$ROOT/usr/lib/lua/luci/controller/magpie.lua" "$L/usr/lib/lua/luci/controller/magpie.lua"
install -m 0644 "$ROOT/usr/lib/lua/luci/view/magpie/overview.htm" "$L/usr/lib/lua/luci/view/magpie/overview.htm"
[ -f "$ROOT/usr/share/rpcd/acl.d/luci-app-magpie.json" ] && \
	install -m 0644 "$ROOT/usr/share/rpcd/acl.d/luci-app-magpie.json" "$L/usr/share/rpcd/acl.d/luci-app-magpie.json"

"$APK" mkpkg \
	-I name:luci-app-magpie \
	-I version:"$VERSION-r0" \
	-I arch:"$ARCH" \
	-I description:"LuCI console for Magpie AI gateway (status, keys, ports, start/stop)" \
	-I url:https://github.com/yetone/magpie \
	-I license:MIT \
	-I origin:magpie \
	-I maintainer:"openwrt-magpie" \
	-I depends:"magpie luci-compat luci-lua-runtime" \
	-F "$L" -o "$STAGE_OUT/luci-app-magpie-$VERSION-r0.apk"

# ---------- 两个都成了才替换 OUT ----------
mkdir -p "$OUT"
for f in "magpie-$VERSION-r0.apk" "luci-app-magpie-$VERSION-r0.apk"; do
	[ -s "$STAGE_OUT/$f" ] || { echo "缺产物 $f" >&2; exit 1; }
	mv -f "$STAGE_OUT/$f" "$OUT/$f"
done
# 同目录里同名但不同版本的旧包清掉，避免手工安装时装错
find "$OUT" -maxdepth 1 -name 'magpie-*-r0.apk' ! -name "magpie-$VERSION-r0.apk" -delete 2>/dev/null || true
find "$OUT" -maxdepth 1 -name 'luci-app-magpie-*-r0.apk' ! -name "luci-app-magpie-$VERSION-r0.apk" -delete 2>/dev/null || true

echo
echo "产物："
ls -l "$OUT/magpie-$VERSION-r0.apk" "$OUT/luci-app-magpie-$VERSION-r0.apk" 2>/dev/null | awk '{print "  " $5 "\t" $9}'
echo
echo "装："
echo "  apk add --allow-untrusted --force-non-repository \\"
echo "    $OUT/magpie-$VERSION-r0.apk $OUT/luci-app-magpie-$VERSION-r0.apk"
