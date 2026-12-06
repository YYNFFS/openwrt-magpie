#!/bin/sh
# check-install.sh —— 把刚打出来的包装进临时 root，验证元数据、依赖与文件
#
#   ./scripts/check-install.sh [arch] [版本]
#
# 依赖解析：临时 root 里没有软件源，apk 无法在线拉 ca-bundle/luci-*。
# 这里先给每个依赖造一个空的同名包一起安装（apk 会从命令行上的包满足依赖），
# 再单独核对依赖名在目标发行版里真的存在。
#
# 需要 apk.static（APK_STATIC= 或 .tools/apk.static 或 /tmp/apts/sbin/apk.static）

set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
ARCH=${1:-aarch64_cortex-a53}
VER=${2:-$(head -1 "$ROOT/VERSION" | tr -d ' \r\n')}
APK=${APK_STATIC:-}

if [ -z "$APK" ]; then
	for c in "$ROOT/.tools/apk.static" /tmp/apts/sbin/apk.static /usr/bin/apk.static; do
		[ -x "$c" ] && { APK="$c"; break; }
	done
fi
[ -n "$APK" ] && [ -x "$APK" ] || { echo "缺 apk.static" >&2; exit 1; }

MAGPIE_APK="$ROOT/dist/magpie-$VER-r0.apk"
LUCI_APK="$ROOT/dist/luci-app-magpie-$VER-r0.apk"
for f in "$MAGPIE_APK" "$LUCI_APK"; do
	[ -f "$f" ] || { echo "缺包：$f（先 make apk）" >&2; exit 1; }
done

WORK=$(mktemp -d "${TMPDIR:-/tmp}/magpie-check.XXXXXX")
trap 'rm -rf "$WORK"' EXIT INT TERM
R="$WORK/root"
mkdir -p "$R" "$WORK/empty" "$WORK/deps"

echo "== 依赖名在目标发行版里存在吗"
BASE="https://downloads.immortalwrt.org/snapshots/packages/$ARCH"
for d in ca-bundle luci-compat luci-lua-runtime; do
	hit=""
	for repo in base luci packages; do
		[ -n "$hit" ] && break
		if curl -fsSL --max-time 25 "$BASE/$repo/" 2>/dev/null | grep -q "href=\"$d-[^\"]*\.apk\""; then
			hit="$repo"
		fi
	done
	if [ -n "$hit" ]; then
		echo "   ok  $d（$hit）"
	else
		echo "   ??  $d 在 $BASE 里没找到（离线或路径变了；不阻断安装验证）"
	fi
done

echo "== 造依赖桩（只为让 apk 能解析依赖）"
for d in ca-bundle luci-compat luci-lua-runtime; do
	"$APK" mkpkg -I name:"$d" -I version:0-r0 -I arch:"$ARCH" -I description:"check stub" -I license:MIT \
		-F "$WORK/empty" -o "$WORK/deps/$d-0-r0.apk" >/dev/null
done

# apk 以非 root 身份建库要 --usermode（GitHub runner 就是非 root）
USERMODE=""
[ "$(id -u)" = "0" ] || USERMODE="--usermode"

echo "== 装 $ARCH / $VER 到临时 root"
"$APK" --root "$R" --initdb $USERMODE --arch "$ARCH" --allow-untrusted --force-non-repository add \
	"$WORK"/deps/*.apk "$MAGPIE_APK" "$LUCI_APK" 2>&1 | grep -v "failed to preserve" | sed 's/^/   /'

echo "== 关键文件"
for f in usr/bin/magpie usr/sbin/magpie-fetch usr/sbin/magpie-doctor usr/share/magpie/VERSION \
	etc/config/magpie etc/init.d/magpie \
	usr/lib/lua/luci/controller/magpie.lua usr/lib/lua/luci/view/magpie/overview.htm \
	usr/share/rpcd/acl.d/luci-app-magpie.json; do
	if [ -e "$R/$f" ]; then
		echo "   ok  $f"
	else
		echo "   !!  缺 $f" >&2
		exit 1
	fi
done

echo "== 分发包里不得有密钥"
if grep -qE "^[[:space:]]*option web_key '[^']+'" "$R/etc/config/magpie"; then
	echo "   !! 带了 web_key" >&2
	exit 1
fi
echo "   ok  web_key 为空"

echo "== 可执行位"
for f in usr/bin/magpie usr/sbin/magpie-fetch etc/init.d/magpie; do
	[ -x "$R/$f" ] || { echo "   !! $f 不可执行" >&2; exit 1; }
	echo "   ok  $f"
done

echo "== 包内 VERSION"
sed 's/^/   /' "$R/usr/share/magpie/VERSION"

echo
echo "全部通过：$ARCH / $VER"
