#!/bin/sh
#
# get-bun-musl.sh — 取 musl 版 Bun，装成 magpie 能用的 $bun_path
#
#   sh get-bun-musl.sh [版本] [目标目录]
#
#   版本      默认 1.4.2（bun-v1.4.2）
#   目标目录  默认 /mnt/magpie/bun，产物是 <目标目录>/magpie-bun
#
# 为什么必须 musl：OpenWrt / ImmortalWrt 是 musl libc，glibc 版 Bun 在设备上
# 会报 "Error relocating" / "GLIBC_2.xx not found" / "Exec format error"。
#
# 下载顺序（任何一步成功就停）：
#   1. 直连 https://github.com/oven-sh/bun/releases/download/bun-v<ver>/<name>.zip
#   2. 回退 https://gh-proxy.com/https://github.com/...（国内直连 github 常常超时）
#   3. 回退 https://registry.npmmirror.com/-/binary/bun/bun-v<ver>/<name>.zip
#
# 解压优先 unzip；没有就用 python3 的 zipfile；都没有就报错并给出 apk add unzip。
# 装完自动跑一次 --version 自检，最后打印要执行的 uci 命令（本脚本不自己改配置）。

LC_ALL=C
export LC_ALL

VER=${1:-1.4.2}
DEST=${2:-/mnt/magpie/bun}

have() { command -v "$1" >/dev/null 2>&1; }

die() {
    printf '错误：%s\n' "$1" >&2
    shift
    for _l in "$@"; do printf '      %s\n' "$_l" >&2; done
    exit 1
}

# ---------------------------------------------------------------- 参数检查

case "$VER" in
    ''|*[!0-9.]*)
        die "版本号不合法：$VER" "用法：sh get-bun-musl.sh [版本] [目标目录]" "例：sh get-bun-musl.sh 1.4.2 /mnt/magpie/bun" ;;
esac

printf '目标版本：bun v%s\n' "$VER"
printf '安装目录：%s\n' "$DEST"

# ---------------------------------------------------------------- 选包

ARCH=$(uname -m 2>/dev/null)
case "$ARCH" in
    aarch64|arm64)
        PKG=bun-linux-aarch64-musl ;;
    x86_64|amd64)
        # x64 走 baseline，避开部分老 CPU 缺 AVX2 直接 SIGILL
        PKG=bun-linux-x64-musl-baseline ;;
    *)
        die "不支持的架构：${ARCH:-未知}" \
            "本脚本只处理 aarch64 / x86_64（mips 系上游没有 Bun 移植）" \
            "手工装的话把 musl 版 bun 放到 $DEST/magpie-bun 并 chmod 755" ;;
esac

ZIPNAME=$PKG.zip
printf '架构：%s → %s\n' "$ARCH" "$ZIPNAME"

URL_GH="https://github.com/oven-sh/bun/releases/download/bun-v$VER/$ZIPNAME"
URL_PROXY="https://gh-proxy.com/https://github.com/oven-sh/bun/releases/download/bun-v$VER/$ZIPNAME"
URL_NPM="https://registry.npmmirror.com/-/binary/bun/bun-v$VER/$ZIPNAME"

# ---------------------------------------------------------------- 下载器

fetch() { # fetch <url> <输出文件>；成功返回 0
    if have wget; then
        wget -O "$2" -T 60 "$1" >/dev/null 2>&1 && return 0
        return 1
    fi
    if have uclient-fetch; then
        uclient-fetch -O "$2" "$1" >/dev/null 2>&1 && return 0
        return 1
    fi
    if have curl; then
        curl -fL --retry 2 --connect-timeout 20 -o "$2" "$1" >/dev/null 2>&1 && return 0
        return 1
    fi
    return 127
}

is_zip() { # 真的 zip 才认（防止把 404 页面当包解压）
    [ -s "$1" ] || return 1
    _magic=$(head -c 2 "$1" 2>/dev/null)
    [ "$_magic" = "PK" ]
}

# ---------------------------------------------------------------- 解压器

extract_zip() { # extract_zip <zip> <目标目录>；成功返回 0
    if have unzip; then
        unzip -o -q "$1" -d "$2" >/dev/null 2>&1 && return 0
        return 1
    fi
    if have python3; then
        python3 - "$1" "$2" <<'PY'
import sys, zipfile
src, dst = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(src) as z:
    z.extractall(dst)
PY
        return $?
    fi
    return 127
}

if ! have unzip && ! have python3; then
    die "既没有 unzip 也没有 python3，解不开 zip" \
        "apk add unzip" \
        "或者：apk add python3"
fi

# ---------------------------------------------------------------- 临时目录

WORK=$(mktemp -d 2>/dev/null)
if [ -z "$WORK" ] || [ ! -d "$WORK" ]; then
    WORK=/tmp/get-bun-musl.$$
    mkdir -p "$WORK" || die "建不了临时目录：$WORK" "检查 /tmp 是否可写、是否已满（df -h /tmp）"
fi
trap 'rm -rf "$WORK"' EXIT INT TERM

ZIP="$WORK/$ZIPNAME"

# ---------------------------------------------------------------- 下载

GOT=0
for url in "$URL_GH" "$URL_PROXY" "$URL_NPM"; do
    printf '下载：%s\n' "$url"
    if fetch "$url" "$ZIP" && is_zip "$ZIP"; then
        SZ=$(wc -c <"$ZIP" 2>/dev/null | tr -d ' ')
        [ -n "$SZ" ] || SZ=0
        printf '  ok，%s MB\n' "$((SZ / 1048576))"
        GOT=1
        break
    fi
    printf '  失败，换下一个源\n'
    rm -f "$ZIP"
done

if [ "$GOT" -ne 1 ]; then
    die "三个源都没下到 $ZIPNAME" \
        "1) 先确认能上网：nslookup github.com" \
        "2) https 报证书错：apk add ca-bundle" \
        "3) 版本号对不对：bun v$VER 是否已发布（试 sh get-bun-musl.sh 1.4.2）" \
        "4) 空间不够也会失败：df -h /tmp" \
        "临时目录已清理，没有留下半截文件。"
fi

# ---------------------------------------------------------------- 解压

printf '解压：%s\n' "$ZIP"
extract_zip "$ZIP" "$WORK/x"
rc=$?
if [ "$rc" -eq 127 ]; then
    die "没有可用的解压工具" "apk add unzip"
fi
if [ "$rc" -ne 0 ]; then
    die "解压失败（zip 可能不完整）" \
        "重跑一次本脚本换源下载" \
        "或手工：unzip -o $ZIPNAME -d /tmp/bunx"
fi

SRC=$(find "$WORK/x" -type f -name bun 2>/dev/null | head -n 1)
if [ -z "$SRC" ] || [ ! -f "$SRC" ]; then
    # 有些镜像把顶层目录改过，退一步按大小找最大的可执行文件
    SRC=$(find "$WORK/x" -type f -size +10M 2>/dev/null | head -n 1)
fi
[ -n "$SRC" ] && [ -f "$SRC" ] || die "解压出来的包里找不到 bun 二进制" \
    "zip 内容异常，换源重下：sh get-bun-musl.sh $VER $DEST"

printf '二进制：%s（%s MB）\n' "$SRC" "$(($(wc -c <"$SRC" | tr -d ' ') / 1048576))"

# ---------------------------------------------------------------- 安装

mkdir -p "$DEST" || die "建不了目标目录：$DEST" \
    "确认父目录可写；/mnt 必须是真挂载（mount | grep /mnt），否则会写进 flash"

TARGET="$DEST/magpie-bun"
cp "$SRC" "$TARGET" || die "复制到 $TARGET 失败" "检查空间：df -h $DEST"
chmod 755 "$TARGET" || die "chmod 755 $TARGET 失败" "手工执行：chmod 755 $TARGET"

# ---------------------------------------------------------------- 自检

printf '自检：%s --version\n' "$TARGET"
if have timeout; then
    OUT=$(timeout 30 "$TARGET" --version 2>&1)
else
    OUT=$(cd "$DEST" && ./magpie-bun --version 2>&1)
fi
rc=$?

printf '%s\n' "$OUT" | head -n 3

case "$rc$OUT" in
    0*1.*) ;;
    *)
        printf '\n' >&2
        printf '警告：--version 没跑出正常版本号（退出码 %s）\n' "$rc" >&2
        printf '  %s\n' "$OUT" >&2
        printf '常见原因：\n' >&2
        printf '  - 下到的不是 musl 版（报 GLIBC_ 或 Error relocating）→ 确认 PKG=%s\n' "$PKG" >&2
        printf '  - 目录挂了 noexec → mount | grep %s，去掉 noexec 重挂\n' "$DEST" >&2
        printf '  - 存储满了写坏 → df -h %s 后重下\n' "$DEST" >&2
        ;;
esac

# ---------------------------------------------------------------- 收尾

printf '\n'
printf '装好了：%s\n' "$TARGET"
printf '\n'
printf '接着在设备上执行（本脚本不改配置）：\n'
printf '\n'
printf "  uci set magpie.main.bun_path='%s'\n" "$TARGET"
printf '  uci commit magpie\n'
printf '  /etc/init.d/magpie restart\n'
printf '\n'
printf '确认生效：\n'
printf '\n'
printf '  uci get magpie.main.bun_path\n'
printf '  logread -e magpie | tail -n 20\n'
printf '\n'
printf '插件仍报 libc 不匹配时，先确认服务读到的是这一份：\n'
printf '  uci get magpie.main.bun_path      # 必须等于 %s\n' "$TARGET"
printf '  %s --version\n' "$TARGET"
