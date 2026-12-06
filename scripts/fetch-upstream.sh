#!/bin/sh
# fetch-upstream.sh —— 查上游最新版本与资产信息（CI 用）
#
#   scripts/fetch-upstream.sh           人类可读
#   scripts/fetch-upstream.sh --json    {"version":"0.1.5856","asset":"magpie-cli-linux-arm64",
#                                        "sha256":"…","size":93388962,"url":"…"}
#   scripts/fetch-upstream.sh --arch amd64 --json
#
# 清单与 magpie 自己的更新器同源：https://usemagpie.ai/api/latest
# 可用 MAGPIE_MANIFEST_URL 指向自建镜像。

set -u

MANIFEST_URL=${MAGPIE_MANIFEST_URL:-https://usemagpie.ai/api/latest}
GOARCH=arm64
JSON=0

while [ $# -gt 0 ]; do
	case "$1" in
		--json) JSON=1 ;;
		--arch) shift; GOARCH="${1:-arm64}" ;;
		--arch=*) GOARCH="${1#*=}" ;;
		--manifest) shift; MANIFEST_URL="${1:-}" ;;
		--manifest=*) MANIFEST_URL="${1#*=}" ;;
		-h|--help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
		*) echo "fetch-upstream.sh: 未知参数 $1" >&2; exit 2 ;;
	esac
	shift
done

ASSET="magpie-cli-linux-$GOARCH"
TMP=$(mktemp "${TMPDIR:-/tmp}/upstream.XXXXXX") || exit 1
trap 'rm -f "$TMP"' EXIT INT TERM

if ! curl -fsSL --max-time 30 -o "$TMP" "$MANIFEST_URL" 2>/dev/null; then
	if ! wget -q -O "$TMP" "$MANIFEST_URL" 2>/dev/null; then
		echo "fetch-upstream: 取不到 $MANIFEST_URL" >&2
		exit 1
	fi
fi

VER=$(sed -n 's/.*"version":"\([0-9][0-9.]*\)".*/\1/p' "$TMP" | head -1)
BLOCK=$(grep -o "\"$ASSET\":{[^}]*}" "$TMP" | head -1)
SHA=$(printf '%s' "${BLOCK:-}" | sed -n 's/.*"sha256":"\([0-9a-fA-F]\{64\}\)".*/\1/p')
SIZE=$(printf '%s' "${BLOCK:-}" | sed -n 's/.*"size":\([0-9][0-9]*\).*/\1/p')
URL=$(printf '%s' "${BLOCK:-}" | sed -n 's/.*"url":"\([^"]*\)".*/\1/p')
[ -n "$URL" ] || URL="https://github.com/yetone/magpie/releases/download/v$VER/$ASSET"

if [ -z "$VER" ] || [ -z "$SHA" ]; then
	echo "fetch-upstream: 清单里没有 $ASSET 的版本/sha256" >&2
	exit 1
fi

if [ "$JSON" = 1 ]; then
	printf '{"version":"%s","asset":"%s","sha256":"%s","size":%s,"url":"%s"}\n' \
		"$VER" "$ASSET" "$SHA" "${SIZE:-0}" "$URL"
else
	echo "version $VER"
	echo "asset   $ASSET"
	echo "size    ${SIZE:-?}"
	echo "sha256  $SHA"
	echo "url     $URL"
fi
