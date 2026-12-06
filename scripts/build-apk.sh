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

set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
ARCH=""
VERSION=""
OUT="$ROOT/dist"
APK=${APK_STATIC:-}

while [ $# -gt 0 ]; do
	case "$1" in
		--arch) shift; ARCH="${1:-}" ;;
		--arch=*) ARCH="${1#*=}" ;;
		--version) shift; VERSION="${1:-}" ;;
		--version=*) VERSION="${1#*=}" ;;
		--out) shift; OUT="${1:-}" ;;
		--out=*) OUT="${1#*=}" ;;
		--apk-static) shift; APK="${1:-}" ;;
		--apk-static=*) APK="${1#*=}" ;;
		-h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
		*) echo "build-apk.sh: 未知参数 $1" >&2; exit 2 ;;
	esac
	shift
done

[ -n "$VERSION" ] || VERSION=$(head -1 "$ROOT/VERSION" | tr -d ' \r\n')
[ -n "$ARCH" ] || ARCH=aarch64_cortex-a53
[ -n "$VERSION" ] || { echo "没有版本号：给 --version 或写 VERSION" >&2; exit 1; }

if [ -z "$APK" ]; then
	for c in "$ROOT/.tools/apk.static" /tmp/apts/sbin/apk.static /usr/bin/apk.static /sbin/apk.static; do
		[ -x "$c" ] && { APK="$c"; break; }
	done
fi
[ -n "$APK" ] && [ -x "$APK" ] || { echo "缺 apk.static（见脚本头注释），或用 APK_STATIC= 指定" >&2; exit 1; }

mkdir -p "$OUT"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/magpie-apk.XXXXXX")
trap 'rm -rf "$WORK"' EXIT INT TERM

# ---------- magpie ----------
S="$WORK/magpie"
mkdir -p "$S/usr/bin" "$S/usr/sbin" "$S/usr/share/magpie" "$S/etc/config" "$S/etc/init.d"

install -m 0755 "$ROOT/usr/bin/magpie"        "$S/usr/bin/magpie"
install -m 0755 "$ROOT/usr/sbin/magpie-fetch" "$S/usr/sbin/magpie-fetch"
# doctor 的源在 scripts/，装成 magpie-doctor 进 PATH
if [ -f "$ROOT/scripts/doctor.sh" ]; then
	install -m 0755 "$ROOT/scripts/doctor.sh" "$S/usr/sbin/magpie-doctor"
fi
install -m 0644 "$ROOT/etc/config/magpie"     "$S/etc/config/magpie"
install -m 0755 "$ROOT/etc/init.d/magpie"     "$S/etc/init.d/magpie"
printf '%s\n' "$VERSION" > "$S/usr/share/magpie/VERSION"
chmod 0644 "$S/usr/share/magpie/VERSION"

# 分发包里绝不能带本机密钥
if grep -qE "^[[:space:]]*option web_key '[^']+'" "$S/etc/config/magpie"; then
	sed -i "s/^\([[:space:]]*option web_key\).*/\1 ''/" "$S/etc/config/magpie"
	echo "! 已清空配置模板里的 web_key"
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
	-F "$S" -o "$OUT/magpie-$VERSION-r0.apk"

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
	-F "$L" -o "$OUT/luci-app-magpie-$VERSION-r0.apk"

echo
echo "产物："
ls -l "$OUT"/magpie-"$VERSION"-r0.apk "$OUT"/luci-app-magpie-"$VERSION"-r0.apk 2>/dev/null | awk '{print "  " $5 "\t" $9}'
echo
echo "装："
echo "  apk add --allow-untrusted --force-non-repository \\"
echo "    $OUT/magpie-$VERSION-r0.apk $OUT/luci-app-magpie-$VERSION-r0.apk"
