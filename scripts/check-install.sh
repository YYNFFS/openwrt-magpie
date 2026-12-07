#!/bin/sh
# check-install.sh —— 把刚打出来的包装进临时 root，验证元数据、依赖与文件
#
#   ./scripts/check-install.sh [arch] [版本] [产物目录]
#
# 依赖解析：临时 root 里没有软件源，apk 无法在线拉 ca-bundle/luci-*。
# 这里先给每个依赖造一个空的同名包一起安装（apk 会从命令行上的包满足依赖），
# 再单独核对依赖名在目标发行版里真的存在。
#
# 需要 apk.static（APK_STATIC= 或 .tools/apk.static 或 /tmp/apts/sbin/apk.static）

set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
ARCH=${1:-${ARCH:-aarch64_cortex-a53}}
VER=${2:-${VERSION:-$(head -1 "$ROOT/VERSION" | tr -d ' \r\n')}}
OUTDIR=${3:-${OUT:-$ROOT/dist}}
APK=${APK_STATIC:-}

if [ -z "$APK" ]; then
	for c in "$ROOT/.tools/apk.static" /tmp/apts/sbin/apk.static /usr/bin/apk.static; do
		[ -x "$c" ] && { APK="$c"; break; }
	done
fi
[ -n "$APK" ] && [ -x "$APK" ] || { echo "缺 apk.static" >&2; exit 1; }

MAGPIE_APK="$OUTDIR/magpie-$VER-r0.apk"
LUCI_APK="$OUTDIR/luci-app-magpie-$VER-r0.apk"
for f in "$MAGPIE_APK" "$LUCI_APK"; do
	[ -f "$f" ] || { echo "缺包：$f（先 make apk，或传对 OUT）" >&2; exit 1; }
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
		echo "   ??  $d 在 $BASE 里没找到（离线或路径变了）"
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
# 注意：不要把 apk 的输出接进管道。以前 `apk ... | grep -v ...` 让管道最后一个命令
# 的退出码成为整条命令的退出码，apk 失败也会被判成功。
if ! "$APK" --root "$R" --initdb $USERMODE --arch "$ARCH" --allow-untrusted --force-non-repository add \
	"$WORK"/deps/*.apk "$MAGPIE_APK" "$LUCI_APK" > "$WORK/install.log" 2>&1
then
	echo "   !! apk add 失败：" >&2
	sed 's/^/      /' "$WORK/install.log" >&2
	exit 1
fi
grep -v "failed to preserve" "$WORK/install.log" | sed 's/^/   /' || true

echo "== 关键文件"
for f in usr/bin/magpie usr/sbin/magpie-fetch usr/sbin/magpie-doctor usr/share/magpie/VERSION \
	etc/config/magpie etc/init.d/magpie etc/uci-defaults/90-magpie \
	usr/lib/lua/luci/controller/magpie.lua usr/lib/lua/luci/view/magpie/overview.htm \
	usr/share/rpcd/acl.d/luci-app-magpie.json; do
	if [ -e "$R/$f" ]; then
		echo "   ok  $f"
	else
		echo "   !!  缺 $f" >&2
		exit 1
	fi
done

echo "== 包内 VERSION 必须等于参数"
GOT_VER=$(head -1 "$R/usr/share/magpie/VERSION" | tr -d ' \r\n')
if [ "$GOT_VER" != "$VER" ]; then
	echo "   !! 包内 VERSION=$GOT_VER，期望 $VER（magpie-fetch 会去拉错版本）" >&2
	exit 1
fi
echo "   ok  $GOT_VER"

echo "== 分发包里不得有密钥（单/双/无引号都算）"
if sed -n "s/^[[:space:]]*option[[:space:]]\{1,\}web_key[[:space:]]\{1,\}['\"]\{0,1\}\([^'\"]*\)['\"]\{0,1\}[[:space:]]*$/\1/p" \
	"$R/etc/config/magpie" | grep -q .; then
	echo "   !! 分发包里带了 web_key" >&2
	exit 1
fi
echo "   ok  web_key 为空"

echo "== 可执行位"
for f in usr/bin/magpie usr/sbin/magpie-fetch etc/init.d/magpie etc/uci-defaults/90-magpie; do
	[ -x "$R/$f" ] || { echo "   !! $f 不可执行" >&2; exit 1; }
	echo "   ok  $f"
done

echo "== 包元数据"
"$APK" info --root "$R" -e magpie >/dev/null 2>&1 && echo "   ok  magpie 已注册"
"$APK" info --root "$R" -e luci-app-magpie >/dev/null 2>&1 && echo "   ok  luci-app-magpie 已注册"

echo
echo "全部通过：$ARCH / $VER（来自 $OUTDIR）"
