#!/bin/sh
#
# doctor.sh — openwrt-magpie 八项自检
#
# 纯 POSIX sh，busybox ash / dash 都能跑。设备上装好的版本在 /usr/sbin/magpie-doctor，
# 与本文件同一套检查。只读，不改任何配置、不重启服务。
#
#   sh doctor.sh           # 八项全跑
#   sh doctor.sh --quiet   # 只打印结论行（跳过下一步提示）
#
# 退出码：0 全 OK / 1 有 WARN / 2 有 FAIL
#
# 所有配置都从 uci 读，缺项按 /etc/config/magpie 的默认值兜底。

LC_ALL=C
export LC_ALL

CONF=/etc/config/magpie
QUIET=0
SHOW_KEY=0
for _arg in "$@"; do
    case "$_arg" in
        --quiet|-q) QUIET=1 ;;
        --show-key) SHOW_KEY=1 ;;
        -h|--help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    esac
done

N_OK=0
N_WARN=0
N_FAIL=0

# ---------------------------------------------------------------- 输出

report() { # report <OK|WARN|FAIL> <序号/标题> <结论> <下一步>
    case "$1" in
        OK)   N_OK=$((N_OK + 1)) ;;
        WARN) N_WARN=$((N_WARN + 1)) ;;
        FAIL) N_FAIL=$((N_FAIL + 1)) ;;
    esac
    case "$1" in
        OK)   _tag='[ OK ]' ;;
        WARN) _tag='[WARN]' ;;
        *)    _tag='[FAIL]' ;;
    esac
    printf '%s %s  %s\n' "$_tag" "$2" "$3"
    if [ "$QUIET" -eq 0 ] && [ -n "$4" ]; then
        printf '       下一步：%s\n' "$4"
    fi
}

hdr() {
    printf '\n'
    printf '== %s\n' "$1"
}

# ---------------------------------------------------------------- 读配置

uget() { # uget <键> <默认值>
    _v=$(uci -q get "magpie.main.$1" 2>/dev/null)
    [ -n "$_v" ] || _v=$2
    printf '%s' "$_v"
}

have() { command -v "$1" >/dev/null 2>&1; }

# 十进制端口 → 4 位大写十六进制（/proc/net/tcp 里的写法）
port_hex() {
    printf '%04X' "$1" 2>/dev/null
}

# 端口监听在哪些地址：输出 "0.0.0.0" / "127.0.0.1" / "::" / 混合，判断不了时输出空
port_binds() { # port_binds <port>
    _p=$1
    if have netstat; then
        # 本地地址可能是 0.0.0.0:3430、127.0.0.1:3430，也可能是 tcp6 的 :::3430。
        # 去掉最后的 :端口 再打印，别用 split 取 a[1]（:::3430 会取到空串）。
        netstat -ltn 2>/dev/null | awk -v p=":$_p" '
            $4 ~ p "$" {
                addr = $4
                sub(/:[0-9]+$/, "", addr)
                if (addr == "") addr = "::"
                print addr
            }' | sort -u | tr '\n' ' '
        return 0
    fi
    _hex=$(port_hex "$_p")
    [ -n "$_hex" ] || return 1
    for _f in /proc/net/tcp /proc/net/tcp6; do
        [ -r "$_f" ] || continue
        awk -v p=":$_hex\$" '$4 == "0A" && $2 ~ p { print $2 }' "$_f" 2>/dev/null |
            while read -r addr; do
                case "$addr" in
                    00000000:*) echo "0.0.0.0" ;;
                    0100007F:*) echo "127.0.0.1" ;;
                    *00000000000000000000000000000000:*) echo "::" ;;
                    *0000000000000000FFFF00000100007F:*) echo "127.0.0.1" ;;
                    *) echo "other" ;;
                esac
            done | sort -u | tr '\n' ' '
    done
    return 0
}

# 端口是否在 LISTEN：0 = 在听，1 = 没在听，2 = 判断不了。
# 优先 netstat，没有就读 /proc/net/tcp，不依赖 ss。
port_listening() { # port_listening <port>
    _port=$1
    if have netstat; then
        if netstat -ltn 2>/dev/null | awk -v p="$_port" '
            index($0, ":" p " ") > 0 || index($0, "." p " ") > 0 { hit = 1 }
            END { exit !hit }'; then
            return 0
        fi
        return 1
    fi
    _hex=$(port_hex "$_port")
    [ -n "$_hex" ] || return 2
    _probed=0
    for _f in /proc/net/tcp /proc/net/tcp6; do
        [ -r "$_f" ] || continue
        _probed=1
        if awk -v p=":$_hex" '
            $4 == "0A" && index($2, p) > 0 { hit = 1 }
            END { exit !hit }' "$_f" 2>/dev/null; then
            return 0
        fi
    done
    [ "$_probed" -eq 1 ] || return 2
    return 1
}

# 取 LAN 侧地址（用于拼页面 URL）
lan_ip() {
    _ip=$(uci -q get network.lan.ipaddr 2>/dev/null)
    [ -n "$_ip" ] || _ip=$(uci -q get network.lan.ip6addr 2>/dev/null)
    if [ -z "$_ip" ] && have ip; then
        _ip=$(ip -4 addr show br-lan 2>/dev/null | awk '/inet /{ sub(/\/.*/, "", $2); print $2; exit }')
    fi
    [ -n "$_ip" ] || _ip=192.168.1.1
    # uci 的 ipaddr 可能是 "192.168.1.1/24" 或列表，先去掩码再取第一个
    _ip=$(printf '%s' "$_ip" | tr ' ,' '\n\n' | head -1 | sed 's|/.*||')
    case "$_ip" in
        *:*) case "$_ip" in \[*);; *) _ip="[$_ip]";; esac ;;
    esac
    printf '%s' "$_ip"
}

# HTTP 状态码探测：输出状态码（000 = 连不上），正文留在 HTTP_BODY。
# 只看"有没有响应"会把 401 也算成功，正好漏掉"密钥失效"这种高频故障。
http_probe() { # http_probe <url> → 状态码
    HTTP_BODY=
    if have curl; then
        _code=$(curl -sS -o /tmp/doctor.body -w '%{http_code}' --max-time 5 "$1" 2>/dev/null) || _code=000
        HTTP_BODY=$(cat /tmp/doctor.body 2>/dev/null | head -c 4096)
        rm -f /tmp/doctor.body
        printf '%s' "$_code"
        return 0
    fi
    if have wget; then
        HTTP_BODY=$(wget -q -O - -T 5 "$1" 2>/dev/null)
        _hdr=$(wget -S -q -O /dev/null -T 5 "$1" 2>&1 | sed -n 's/.*HTTP\/[0-9.]* \([0-9][0-9][0-9]\).*/\1/p' | head -1)
        if [ -n "$_hdr" ]; then printf '%s' "$_hdr"; return 0; fi
        [ -n "$HTTP_BODY" ] && { printf '200'; return 0; }
        printf '000'
        return 0
    fi
    if have uclient-fetch; then
        HTTP_BODY=$(timeout 8 uclient-fetch -q -O - "$1" 2>/dev/null)
        [ -n "$HTTP_BODY" ] && { printf '200'; return 0; }
        printf '000'
        return 0
    fi
    printf '000'
    return 0
}

http_client_name() {
    if have wget; then printf 'wget'
    elif have uclient-fetch; then printf 'uclient-fetch'
    elif have curl; then printf 'curl'
    else printf ''
    fi
}

# ---------------------------------------------------------------- 头部

printf 'magpie-doctor — openwrt-magpie 八项自检\n'
printf '时间：%s\n' "$(date 2>/dev/null)"
printf '主机：%s\n' "$(uname -n 2>/dev/null)"
printf '内核：%s\n' "$(uname -sr 2>/dev/null)"
printf '架构：%s\n' "$(uname -m 2>/dev/null)"

if have uci; then
    printf 'uci ：%s\n' "$(command -v uci)"
else
    printf 'uci ：未找到（非 OpenWrt 环境？后面几项会因此判 FAIL）\n'
fi

# ---------------------------------------------------------------- 1 配置

hdr '1/8 UCI 配置'

if [ ! -e "$CONF" ]; then
    report FAIL '1/8' "$CONF 不存在" \
        "重装 magpie 包；或从只读层恢复：cp /rom/etc/config/magpie /etc/config/magpie"
elif [ ! -r "$CONF" ]; then
    report FAIL '1/8' "$CONF 存在但不可读（权限问题）" \
        "chmod 644 /etc/config/magpie"
elif ! have uci; then
    report FAIL '1/8' "$CONF 存在，但本机没有 uci，无法解析" \
        "确认是 OpenWrt 25.12+（apk 系）；本脚本要在设备上跑"
elif uci -q show magpie >/dev/null 2>&1; then
    _sect=$(uci -q show magpie 2>/dev/null | grep -c '^magpie\.')
    report OK '1/8' "$CONF 可读，uci 解析通过（$_sect 个 section）" ''
else
    report FAIL '1/8' "$CONF 语法错误，uci 解析失败" \
        "uci show magpie 看报错行；或用 cp /rom/etc/config/magpie /etc/config/magpie 复原后重配"
fi

# ---------------------------------------------------------------- 2 二进制

hdr '2/8 magpie 二进制'

DATA_DIR=$(uget data_dir '/mnt/magpie/home')
BIN=$(uget bin '')
[ -n "$BIN" ] || BIN="$DATA_DIR/bin/magpie"

if [ ! -e "$BIN" ]; then
    report FAIL '2/8' "找不到二进制：$BIN" \
        "跑一次 magpie-fetch（默认装包记录的版本）；data_dir 必须在已挂载的外置存储上"
elif [ ! -f "$BIN" ]; then
    report FAIL '2/8' "$BIN 不是普通文件" \
        "uci set magpie.main.bin='' 让路径回落 $DATA_DIR/bin/magpie，再 magpie-fetch"
elif [ ! -x "$BIN" ]; then
    report FAIL '2/8' "$BIN 存在但不可执行" \
        "chmod 755 $BIN；若仍失败，magpie-fetch --rollback 换一份"
else
    if have timeout; then
        _ver=$(timeout 20 "$BIN" --version 2>&1 | head -n 1)
    else
        _ver=$("$BIN" --version 2>&1 | head -n 1)
    fi
    case "$_ver" in
        ''|*'not found'*|*'Permission denied'*|*'Exec format error'*|*'No such file'*)
            report FAIL '2/8' "$BIN 存在，但 --version 跑不起来：${_ver:-无输出}" \
                "看 logread -e magpie；架构不符或依赖缺失时重装对应架构的包并 magpie-fetch" ;;
        *)
            _sz=$(wc -c <"$BIN" 2>/dev/null | tr -d ' ')
            [ -n "$_sz" ] || _sz=0
            report OK '2/8' "$BIN 可执行，--version = $_ver（$((_sz / 1048576))MB）" '' ;;
    esac
fi

# ---------------------------------------------------------------- 3 进程

hdr '3/8 进程'

_pid=''
if have pgrep; then
    _pid=$(pgrep -f 'magpie (serve|web)' 2>/dev/null | head -n 1)
fi
if [ -z "$_pid" ]; then
    # busybox pgrep 缺 -f 时兜底
    _pid=$(ps w 2>/dev/null | grep -E 'magpie (serve|web)' | grep -v grep | awk 'NR==1{print $1}')
fi

MODE=$(uget mode 'serve')

if [ -n "$_pid" ]; then
    report OK '3/8' "进程在跑，pid=$_pid（mode=$MODE）" ''
else
    _en=$(uget enabled '1')
    if [ "$_en" = '0' ]; then
        report WARN '3/8' "进程没在跑，但 enabled=0（被主动关了）" \
            "要启用：uci set magpie.main.enabled='1'; uci commit magpie; /etc/init.d/magpie start"
    else
        report FAIL '3/8' "进程没在跑（enabled=$_en，mode=$MODE）" \
            "/etc/init.d/magpie restart，然后 logread -e magpie | tail -n 40 看退出原因（多半是二进制缺失或 data_dir 不可写）"
    fi
fi

# ---------------------------------------------------------------- 4 端口

hdr '4/8 端口监听'

GW_PORT=$(uget gateway_port '3425')
WEB_PORT=$(uget port '3430')
LISTEN_LAN=$(uget listen_lan '1')

_gw_l=no
_web_l=no
port_listening "$GW_PORT"
case $? in 0) _gw_l=yes ;; 2) _gw_l=unknown ;; esac
port_listening "$WEB_PORT"
case $? in 0) _web_l=yes ;; 2) _web_l=unknown ;; esac

if [ "$_gw_l" = unknown ] || [ "$_web_l" = unknown ]; then
    report WARN '4/8' "本机读不到监听表（没有 netstat，且 /proc/net/tcp 不可读），无法判断端口" \
        "手工确认：netstat -ltn | grep -E ':(3425|3430)'；或从另一台机器试 telnet $(lan_ip) $GW_PORT"
elif [ "$_gw_l" = yes ] && [ "$_web_l" = yes ]; then
    _binds="$(port_binds "$GW_PORT")$(port_binds "$WEB_PORT")"
    if [ "$LISTEN_LAN" = '1' ]; then
        case "$_binds" in
            *0.0.0.0*|*":: "*|*"::")
                report OK '4/8' "网关 $GW_PORT 与网页 $WEB_PORT 都在 LISTEN（listen_lan=1，局域网可达）" '' ;;
            *)
                report WARN '4/8' "listen_lan=1，但端口只绑在回环（$_binds）" \
                    "检查 uci get magpie.main.listen_lan 是否真的提交了：uci commit magpie; /etc/init.d/magpie restart" ;;
        esac
    else
        # listen_lan=0 却监听 0.0.0.0：说明配置没生效或进程用的是旧环境，安全结论会反
        case "$_binds" in
            *0.0.0.0*|*":: "*|*"::")
                report FAIL '4/8' "listen_lan=0，但端口仍监听在 0.0.0.0（$_binds）：局域网可访问" \
                    "配置没生效。uci show magpie.main.listen_lan 后 /etc/init.d/magpie restart；仍不行就 ps 看进程环境里的 MAGPIE_ADDR" ;;
            *)
                report OK '4/8' "网关 $GW_PORT 与网页 $WEB_PORT 都在 LISTEN（listen_lan=0，仅回环）" \
                    "要让局域网用：uci set magpie.main.listen_lan='1'; uci commit magpie; /etc/init.d/magpie restart" ;;
        esac
    fi
elif [ "$_gw_l" = yes ] || [ "$_web_l" = yes ]; then
    report WARN '4/8' "只有一个端口在听（网关=$_gw_l，网页=$_web_l）" \
        "/etc/init.d/magpie restart；两个端口由同一次启动拉起，缺一个通常是启动半途失败，看 logread -e magpie"
else
    report FAIL '4/8' "网关 $GW_PORT 与网页 $WEB_PORT 都没在 LISTEN" \
        "先看第 3 项进程；进程在跑就查监听地址（uci get magpie.main.listen_lan）与端口是否被占：netstat -ltn"
fi

# ---------------------------------------------------------------- 5 网关 HTTP

hdr '5/8 网关 HTTP'

if [ -z "$(http_client_name)" ]; then
    report WARN '5/8' "本机没有 wget / uclient-fetch / curl，无法探测" \
        "apk add ca-bundle 通常会带上 uclient-fetch；或手工 wget -qO- http://127.0.0.1:$GW_PORT/"
else
    _code=$(http_probe "http://127.0.0.1:$GW_PORT/")
    case "$_code" in
        2*)
            _snip=$(printf '%s' "$HTTP_BODY" | head -c 60 | tr -d '\r\n')
            report OK '5/8' "127.0.0.1:$GW_PORT 返回 $_code：$_snip" '' ;;
        401|403)
            report WARN '5/8' "127.0.0.1:$GW_PORT 返回 $_code：服务在跑，但要求网关密钥" \
                "这是正常的（局域网共享要求密钥）。本机回环通常免密钥，出现 401 说明 MAGPIE_ADDR 绑到了 0.0.0.0 且被当作远端：确认 uci get magpie.main.listen_lan" ;;
        000|'')
            report FAIL '5/8' "127.0.0.1:$GW_PORT 没有 HTTP 响应（连接被拒或超时）" \
                "确认第 4 项端口；端口在听但连不上，检查 magpie 是否卡在启动（logread -e magpie | tail -n 40）" ;;
        *)
            report WARN '5/8' "127.0.0.1:$GW_PORT 返回 $_code" \
                "非 2xx/401：看 logread -e magpie | tail -n 40，多半是配置或 provider 问题" ;;
    esac
fi

# ---------------------------------------------------------------- 6 页面 + 密钥

hdr '6/8 网页与密钥'

KEY=$(uget web_key '')
IP=$(lan_ip)

if [ -z "$KEY" ]; then
    report FAIL '6/8' "web_key 为空，页面与网关都无法鉴权（打开就是 401）" \
        "/etc/init.d/magpie restart 让首启生成 32 位并 uci commit 写回；仍为空则 df -h /overlay 看是不是写不进去"
else
    _masked=$(printf '%s' "$KEY" | cut -c1-4)
    if [ -z "$(http_client_name)" ]; then
        report WARN '6/8' "web_key 已设置（${_masked}…，${#KEY} 位），但本机无 HTTP 客户端，没验证" \
            "浏览器打开：http://$IP:$WEB_PORT/?k=$KEY"
    else
        _code=$(http_probe "http://127.0.0.1:$WEB_PORT/?k=$KEY")
        case "$_code" in
            2*|3*)
                report OK '6/8' "带 k 的页面返回 $_code，密钥有效（${_masked}…，${#KEY} 位）" '' ;;
            401|403)
                report FAIL '6/8' "带 k 的页面返回 $_code：web_key 没被接受（密钥已失效或没写进配置）" \
                    "uci get magpie.main.web_key 看值；/etc/init.d/magpie restart 重新生成；页面用 http://$IP:$WEB_PORT/?k=<当前 key>" ;;
            *)
                report WARN '6/8' "带 k 取页面返回 ${_code:-000}" \
                    "先看第 4 项网页端口；端口在听就重启服务后重试：/etc/init.d/magpie restart" ;;
        esac
    fi
    if [ "$QUIET" -eq 0 ]; then
        if [ "${SHOW_KEY:-0}" = "1" ]; then
            printf '       页面地址：http://%s:%s/?k=%s\n' "$IP" "$WEB_PORT" "$KEY"
        else
            printf '       页面地址：http://%s:%s/?k=%s…（完整 key 用 --show-key，或 uci get magpie.main.web_key）\n' \
                "$IP" "$WEB_PORT" "$_masked"
        fi
        printf '       网关地址：http://%s:%s（客户端要用 magpie gateway-key add 签发的密钥，不是上面这个）\n' \
            "$IP" "$GW_PORT"
    fi
fi

# ---------------------------------------------------------------- 7 CA 证书

hdr '7/8 CA 证书包'

CA=/etc/ssl/certs/ca-certificates.crt
if [ -s "$CA" ]; then
    _n=$(grep -c 'BEGIN CERTIFICATE' "$CA" 2>/dev/null)
    [ -n "$_n" ] || _n=0
    report OK '7/8' "$CA 存在（$_n 张根证书，magpie 会拿到 SSL_CERT_FILE）" ''
elif [ -e "$CA" ]; then
    report WARN '7/8' "$CA 存在但是空文件" \
        "apk add --force-reinstall ca-bundle"
else
    report FAIL '7/8' "$CA 不存在，https 下载（magpie-fetch / 上游 API）会报证书错" \
        "apk add ca-bundle；装完重启服务让 SSL_CERT_FILE 生效"
fi

# ---------------------------------------------------------------- 8 磁盘

hdr '8/8 data_dir 空间'

if [ ! -d "$DATA_DIR" ]; then
    report WARN '8/8' "data_dir 不存在：$DATA_DIR" \
        "mkdir -p $DATA_DIR；确认它在已挂载的外置存储上（mount | grep /mnt），再 magpie-fetch"
else
    _avail=$(df -Pk "$DATA_DIR" 2>/dev/null | awk 'NR==2 {print $4}')
    if [ -z "$_avail" ]; then
        report WARN '8/8' "读不到 $DATA_DIR 的剩余空间（df 失败）" \
            "手工 df -h $DATA_DIR 确认；路径不在挂载点上时数据会写进 flash"
    else
        _mb=$((_avail / 1024))
        _mnt=$(df -Pk "$DATA_DIR" 2>/dev/null | awk 'NR==2 {print $6}')
        # 升级峰值 = 新版 93MB + 备份 93MB（.prev），所以门槛是 200MB 而不是 93MB
        if [ "$_avail" -lt 204800 ]; then
            report FAIL '8/8' "只剩 ${_mb}MB（挂载点 ${_mnt:-?}），升级需要约 200MB（新版 + 备份）" \
                "清掉 $DATA_DIR/bin/magpie.prev 或旧版本；把 data_dir 指到大一点的 /mnt：uci set magpie.main.data_dir='/mnt/magpie/home'"
        elif [ "$_avail" -lt 512000 ]; then
            report WARN '8/8' "只剩 ${_mb}MB（挂载点 ${_mnt:-?}），装得下但升级时几乎没余量" \
                "magpie-fetch 峰值约 200MB（93MB 新版 + 93MB .prev）；清掉不要的旧版本再升级"
        else
            report OK '8/8' "剩余 ${_mb}MB（挂载点 ${_mnt:-?}），够放下载与回滚备份" ''
        fi
        _tavail=$(df -Pk /tmp 2>/dev/null | awk 'NR==2 {print $4}')
        if [ -n "${_tavail:-}" ] && [ "$_tavail" -lt 102400 ]; then
            printf '       /tmp 只剩 %sMB：下载临时文件放 %s，够用；但 get-bun 解压需要约 200MB\n' \
                "$((_tavail / 1024))" "$DATA_DIR/bin"
        fi
    fi
fi

# ---------------------------------------------------------------- 汇总

printf '\n'
printf '================================================================\n'
printf '八项完成：OK %d / WARN %d / FAIL %d\n' "$N_OK" "$N_WARN" "$N_FAIL"
printf '================================================================\n'
printf '把以上完整输出贴给维护者（GitHub issue），并附上下面这些：\n'
printf '\n'
printf '  cat /etc/openwrt_release\n'
printf '  apk --print-arch\n'
printf '  uname -a\n'
printf '  uci show magpie\n'
printf '  ls -l %s\n' "$BIN"
printf '  df -h\n'
printf '  logread -e magpie | tail -n 50\n'
printf '\n'
printf 'web_key 和 provider 凭据先打码再贴。\n'

if [ "$N_FAIL" -gt 0 ]; then
    exit 2
elif [ "$N_WARN" -gt 0 ]; then
    exit 1
fi
exit 0
