#!/bin/sh
# 取 apk-tools 静态版（含 mkpkg）并校验，解出 sbin/apk.static。
#
# 为什么需要这个脚本：旧写法把 APK_TOOLS_URL 硬编码成
#   https://dl-cdn.alpinelinux.org/alpine/edge/main/x86_64/apk-tools-static-3.0.11-r0.apk
# edge 是滚动仓库，apk-tools 一升到 3.0.12-r0，3.0.11-r0 的文件就从 CDN 消失，
# curl -fsSL 拿到 404 → set -e 直接中止，出包 job 全红。
#
# 取值顺序（三层，前一层成功就不再往下走）：
#   1) pin     固定 URL + 固定 sha256，严格匹配；不一致直接失败（不自动信任）
#   2) index   固定 URL 取不到时，从 APKINDEX.tar.gz 解析 apk-tools-static 的当前
#              版本名与包大小，拼 URL 下载，比对大小、解包、跑 --version 冒烟，
#              同时打 warning 提示回填新的 sha256（下次运行回到第 1 层严格路径）
#              注：索引里 C: 字段的 Q1 是包内数据流校验，不等于整包 sha1/sha256，
#              拿它比对整包一定不符，所以这里只取 V 与 S
#   3) 两层都失败 → 退出码 1（fail-closed）
#
# 用法：
#   APK_TOOLS_URL=https://.../apk-tools-static-3.0.12-r0.apk \
#   APK_TOOLS_SHA256=fcae26... \
#   APK_TOOLS_INDEX_URL=https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64 \
#   sh scripts/fetch-apk-tools.sh --out /tmp/apts
#
# 环境变量：
#   APK_TOOLS_URL        必填，固定下载地址
#   APK_TOOLS_SHA256     64 位小写 hex；非该形状视为未 pin
#   APK_TOOLS_INDEX_URL  可选，自愈来源目录（含 APKINDEX.tar.gz 与 apk 文件）
#   APK_TOOLS_NAME       默认 apk-tools-static
#   APK_TOOLS_SKIP_EXEC  1 = 不执行 apk.static --version（非 x86_64 主机自测用）
#   GITHUB_STEP_SUMMARY  存在时追加 Markdown 摘要

set -eu

OUT_DIR=/tmp/apts
while [ $# -gt 0 ]; do
	case $1 in
		--out) [ $# -ge 2 ] || { echo "fetch-apk-tools.sh: --out 需要参数" >&2; exit 2; }; OUT_DIR=$2; shift 2 ;;
		--out=*) OUT_DIR=${1#*=}; shift ;;
		-h|--help) sed -n '2,30p' "$0"; exit 0 ;;
		*) echo "fetch-apk-tools.sh: 未知参数 $1" >&2; exit 2 ;;
	esac
done

URL=${APK_TOOLS_URL:?缺 APK_TOOLS_URL}
PIN=${APK_TOOLS_SHA256:-}
INDEX_URL=${APK_TOOLS_INDEX_URL:-}
NAME=${APK_TOOLS_NAME:-apk-tools-static}
TMP=${TMPDIR:-/tmp}
APK_FILE=$TMP/apk-tools-static.apk
WORK=$TMP/apk-tools-fetch.$$

mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM

is_sha256() { printf '%s' "$1" | grep -Eq '^[0-9a-f]{64}$'; }
sha256_of() { sha256sum "$1" | awk '{print $1}'; }

# 从 APKINDEX 里读 apk-tools-static 的 V / S
index_meta() {
	python3 - "$NAME" "$1" <<'PY'
import sys

name, path = sys.argv[1], sys.argv[2]
raw = open(path, encoding="utf-8", errors="replace").read()
for block in raw.split("\n\n"):
    fields = {}
    for line in block.splitlines():
        if len(line) > 2 and line[1] == ":":
            fields.setdefault(line[0], line[2:])
    if fields.get("P") != name:
        continue
    ver = fields.get("V", "").strip()
    size = fields.get("S", "").strip()
    if not ver:
        sys.exit("索引里 %s 缺 V 字段" % name)
    print("V=%s" % ver)
    print("S=%s" % size)
    break
else:
    sys.exit("索引里没有 %s" % name)
PY
}

SRC=pin
FETCHED_URL=$URL
SHA_EXPECT=$PIN
INDEX_VER=""

rm -f "$APK_FILE"

if curl -fsSL -m 180 -o "$APK_FILE" "$URL"; then
	echo "下载成功（pin）：$URL"
else
	echo "固定 URL 取不到：$URL" >&2
	rm -f "$APK_FILE"
	if [ -z "$INDEX_URL" ]; then
		echo "没有 APK_TOOLS_INDEX_URL，无法自愈，fail-closed 退出" >&2
		exit 1
	fi
	echo "改走 APKINDEX 自愈：$INDEX_URL/APKINDEX.tar.gz" >&2
	SRC=index
	curl -fsSL -m 180 -o "$WORK/APKINDEX.tar.gz" "$INDEX_URL/APKINDEX.tar.gz"
	# 只取 APKINDEX 本身；签名段解析失败不影响
	tar xzf "$WORK/APKINDEX.tar.gz" -C "$WORK" APKINDEX 2>/dev/null \
		|| { echo "APKINDEX.tar.gz 解不开" >&2; exit 1; }
	index_meta "$WORK/APKINDEX" > "$WORK/meta.txt" \
		|| { cat "$WORK/meta.txt" >&2 2>/dev/null || true; echo "解析 APKINDEX 失败" >&2; exit 1; }
	INDEX_VER=$(sed -n 's/^V=//p' "$WORK/meta.txt")
	INDEX_SIZE=$(sed -n 's/^S=//p' "$WORK/meta.txt")
	[ -n "$INDEX_VER" ] || { echo "APKINDEX 里版本为空" >&2; exit 1; }

	FETCHED_URL="$INDEX_URL/$NAME-$INDEX_VER.apk"
	echo "索引里的当前版本：$INDEX_VER（$FETCHED_URL）"
	curl -fsSL -m 180 -o "$APK_FILE" "$FETCHED_URL" \
		|| { echo "索引指向的文件也取不到：$FETCHED_URL" >&2; exit 1; }

	# 索引里的 S 是包大小，比对它可以挡住截断、错版本、错架构
	ACT_SIZE=$(stat -c%s "$APK_FILE")
	case "$INDEX_SIZE" in
		''|*[!0-9]*) echo "索引里没有可用的大小字段（S='$INDEX_SIZE'），fail-closed 退出" >&2; exit 1 ;;
	esac
	if [ "$ACT_SIZE" != "$INDEX_SIZE" ]; then
		echo "大小与索引不符：索引 $INDEX_SIZE 字节，实际 $ACT_SIZE 字节" >&2
		exit 1
	fi
	echo "大小与索引一致（$INDEX_SIZE 字节）"
	SHA_EXPECT=""   # 自愈路径不复用旧 pin
fi

ACTUAL=$(sha256_of "$APK_FILE")
SIZE=$(stat -c%s "$APK_FILE")

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
	{
		echo "### apk-tools-static 内容校验"
		echo ""
		echo "- 来源: \`$SRC\`"
		echo "- URL: \`$FETCHED_URL\`"
		echo "- 实际 sha256: \`$ACTUAL\`"
		echo "- 期望 sha256: \`${SHA_EXPECT:-<未 pin>}\`"
		echo "- 大小: $SIZE 字节"
	} >> "$GITHUB_STEP_SUMMARY"
fi

echo "apk-tools-static 实际 sha256 = $ACTUAL（来源 $SRC，$SIZE 字节）"

if is_sha256 "$SHA_EXPECT"; then
	printf '%s  %s\n' "$SHA_EXPECT" "$APK_FILE" | sha256sum -c - \
		|| { echo "sha256 与 pin 不符，拒绝使用（pin=$SHA_EXPECT actual=$ACTUAL）" >&2; exit 1; }
	echo "sha256 与 pin 一致"
elif [ "$SRC" = "index" ]; then
	echo "::warning title=apk-tools-static 需要回填 pin::索引自愈取到 $INDEX_VER（sha256 $ACTUAL）。把 APK_TOOLS_URL 改成 $FETCHED_URL、APK_TOOLS_SHA256 改成 $ACTUAL，写进 build.yml 与 check.yml 的 env"
else
	echo "APK_TOOLS_SHA256 不是 64 位小写 hex（当前 '$PIN'），fail-closed 退出" >&2
	echo "把实际 sha256 $ACTUAL 填进 build.yml 与 check.yml 的 APK_TOOLS_SHA256" >&2
	exit 1
fi

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"
# apk 是 gzip 流拼接（尾部带签名段），tar 会报 trailing garbage，忽略即可
tar xzf "$APK_FILE" -C "$OUT_DIR" sbin/apk.static 2>/dev/null || true
chmod +x "$OUT_DIR/sbin/apk.static"
test -x "$OUT_DIR/sbin/apk.static" \
	|| { echo "包里没有 sbin/apk.static，解包失败" >&2; exit 1; }

if [ "${APK_TOOLS_SKIP_EXEC:-0}" = 1 ]; then
	echo "跳过 apk.static 冒烟执行（APK_TOOLS_SKIP_EXEC=1）"
	head -c 5 "$OUT_DIR/sbin/apk.static" | grep -q ELF \
		|| { echo "sbin/apk.static 不是 ELF" >&2; exit 1; }
else
	VER_OUT=$("$OUT_DIR/sbin/apk.static" --version 2>&1)
	echo "$VER_OUT"
	printf '%s' "$VER_OUT" | grep -Eq 'apk-tools 3\.[0-9]+' \
		|| { echo "apk.static --version 不像 apk-tools 3.x：'$VER_OUT'" >&2; exit 1; }
fi

echo "apk-tools 就绪：$OUT_DIR/sbin/apk.static"
