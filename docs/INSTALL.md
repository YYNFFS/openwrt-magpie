# 安装 / 升级 / 卸载

面向 ImmortalWrt / OpenWrt **25.12+（apk-tools 3）**。主例：Cudy TR3000 v1 (ubootmod) / mediatek-filogic / aarch64_cortex-a53 / 128MB flash + 256MB RAM。

包是两个 apk：

| 包 | 内容 | 依赖 |
| --- | --- | --- |
| `magpie-<版本>-r0.apk` | init 脚本、UCI 模板、`/usr/bin/magpie` wrapper、`magpie-fetch`、`magpie-doctor`、`/usr/share/magpie/VERSION` | `ca-bundle` |
| `luci-app-magpie-<版本>-r0.apk` | LuCI 控制器 / 视图 / rpcd ACL | `magpie luci-compat luci-lua-runtime` |

两个包都**不含 magpie 二进制**。二进制 93MB，128MB flash 装不下，由 `magpie-fetch` 下到 `data_dir`。

---

## 0. 前置检查

在路由器上：

```sh
# 必须是 apk 系（25.12+）。opkg 系（24.10 及更早）用不了这两个包
apk --version
cat /etc/openwrt_release
apk --print-arch          # 期望 aarch64_cortex-a53

# flash 与内存
df -h /overlay
free -m

# 外置存储挂上了吗（data_dir 默认落在 /mnt/magpie/home）
mount | grep /mnt
df -h /mnt 2>/dev/null
```

`/mnt` 没挂载就先挂 U 盘或做 extroot。**不要**把 `data_dir` 留在 `/overlay`：93MB 会直接写满，之后 `apk` 和 `uci commit` 都会失败。
留 **200MB** 余量：升级时需要新版 93MB + 回滚备份 93MB；不够时 `magpie-fetch` 会拒绝升级（保留可用的旧版本）。

---

## 1. 传包

本地机器（在 apk 所在目录）：

```sh
scp magpie-0.1.5856-r0.apk luci-app-magpie-0.1.5856-r0.apk root@192.168.1.1:/tmp/
```

或者路由器上直接拉：

```sh
cd /tmp
wget -O magpie-0.1.5856-r0.apk        https://<你的发布地址>/magpie-0.1.5856-r0.apk
wget -O luci-app-magpie-0.1.5856-r0.apk https://<你的发布地址>/luci-app-magpie-0.1.5856-r0.apk
```

`/tmp` 是 RAM（256MB 内存的机器上约一半可用），两个包合计几十 KB，放得下。校验一下：

```sh
sha256sum /tmp/magpie-0.1.5856-r0.apk /tmp/luci-app-magpie-0.1.5856-r0.apk
```

---

## 2. 安装

包未签名，两个开关都要带：`--allow-untrusted`（不验签）、`--force-non-repository`（不在任何 apk 源里）。

```sh
apk add --allow-untrusted --force-non-repository \
  /tmp/magpie-0.1.5856-r0.apk /tmp/luci-app-magpie-0.1.5856-r0.apk
```

只装后端、不要 LuCI 面板：

```sh
apk add --allow-untrusted --force-non-repository /tmp/magpie-0.1.5856-r0.apk
```

确认装上了：

```sh
apk info -e magpie luci-app-magpie
apk info -L magpie
```

`apk info -L magpie` 应该列出 `/etc/config/magpie`、`/etc/init.d/magpie`、`/usr/bin/magpie`、`/usr/sbin/magpie-fetch`、`/usr/sbin/magpie-doctor`、`/usr/share/magpie/VERSION`。**不应该**有任何 `bin/magpie` —— 二进制不随包走。

---

## 3. 配 uci（逐项）

先看模板：

```sh
uci show magpie
```

默认值已经可用。逐项改的时候按需挑，不要整块复制（`web_key` 要留给首启生成）：

```sh
# 开机自启
uci set magpie.main.enabled='1'

# 运行模式：serve（默认，纯网关 + 页面，内存最省）/ web（裁剪过的网关界面）
uci set magpie.main.mode='serve'

# 端口
uci set magpie.main.port='3430'            # 网页
uci set magpie.main.gateway_port='3425'    # OpenAI / Anthropic 兼容网关

# 1 = 局域网可达（默认）；0 = 只监听 127.0.0.1
uci set magpie.main.listen_lan='1'

# 仅 mode=web 生效：隐藏 Agents / 会话页
uci set magpie.main.gateway_only='1'

# 数据目录：必须在真实挂载的外置存储上
uci set magpie.main.data_dir='/mnt/magpie/home'

# 可重下的缓存：/tmp 是 RAM，重启清空，不占 flash
uci set magpie.main.cache_dir='/tmp/magpie/cache'

# 二进制路径：留空 = $data_dir/bin/magpie（推荐留空，magpie update 才生效）
uci set magpie.main.bin=''

# musl 版 Bun：文件存在且可执行才注入 MAGPIE_BUN
uci set magpie.main.bun_path='/mnt/magpie/bun/magpie-bun'

# 1 = Bun / 插件走 npmmirror
uci set magpie.main.mirrors='1'

# 1 = MAGPIE_NO_ACCOUNTS=1
uci set magpie.main.no_accounts='1'

# 网关客户端白名单（逗号分隔），空 = 不限
uci set magpie.main.allow_ips=''

# 反代代签头，空 = 不信任
uci set magpie.main.trust_proxy=''    # 反代场景设 '1'；MAGPIE_TRUST_PROXY 只认布尔

# SIGTERM 排空时长，空 = magpie 自己决定
uci set magpie.main.drain=''

# 两个都填才走 https
uci set magpie.main.tls_cert=''
uci set magpie.main.tls_key=''

# 追加参数
uci set magpie.main.extra_args=''

uci commit magpie
```

`web_key` 不要手动设。留空 → 首次启动生成 32 位随机串并 `uci commit` 写回：

```sh
uci get magpie.main.web_key
```

---

## 4. 装二进制

```sh
magpie-fetch --dry-run     # 只解析版本 / sha256 / size，不落地
magpie-fetch               # 装包记录的那个版本（可复现）
```

`magpie-fetch` 的行为：装最新版时主校验源是 `usemagpie.ai/api/latest` 给的 `sha256` + `size`；装非最新版本（`--version` 指定或包记录的旧版本）时自动改用 GitHub release asset 的 `digest`。两处都拿不到就拒绝安装（`--no-verify` 才放行）。下载到临时文件、比对大小、比对 sha256、跑一次 `--version` 确认能执行，再原子替换 `$data_dir/bin/magpie`，上一份留档为 `magpie.prev` 供 `--rollback`。装完它自己会 `/etc/init.d/magpie restart`（`--no-restart` 关掉）。

其余参数：

```sh
magpie-fetch --version v0.1.5856   # 装指定版本
magpie-fetch --no-restart          # 装完不动服务
magpie-fetch --mirror https://gh-proxy.com   # 给 github 地址加前缀
```

直连 GitHub 失败时它会自己退到 `gh-proxy.com` 再试一次。环境变量 `MAGPIE_MANIFEST_URL` / `MAGPIE_DL_MIRROR` / `MAGPIE_ASSET` 可以换清单、换镜像、换资产名。

追最新版：

```sh
magpie-fetch --latest
```

退回到上一份：

```sh
magpie-fetch --rollback
```

装完确认：

```sh
ls -l "$(uci get magpie.main.data_dir)/bin/magpie"
"$(uci get magpie.main.data_dir)/bin/magpie" --version
magpie --version            # 走 /usr/bin/magpie wrapper，应该同一个号
```

可选：装 musl 版 Bun（插件要用）：

```sh
# 脚本不在包里，从仓库传上去
scp scripts/get-bun-musl.sh root@192.168.1.1:/tmp/

# 路由器上：版本 / 目标目录都可省，默认 1.4.2 与 /mnt/magpie/bun
sh /tmp/get-bun-musl.sh 1.4.2 /mnt/magpie/bun

# 脚本末尾会打印要执行的 uci 命令
uci set magpie.main.bun_path='/mnt/magpie/bun/magpie-bun'
uci commit magpie
/etc/init.d/magpie restart
```

---

## 5. 启动与验证

```sh
/etc/init.d/magpie enable
/etc/init.d/magpie start
/etc/init.d/magpie status
```

逐项验证：

```sh
# 1) 配置能解析
uci show magpie | head -n 30

# 2) 进程在跑（procd 托管，命令是 magpie serve 或 magpie web）
pgrep -f 'magpie (serve|web)'
ps w | grep -E 'magpie (serve|web)' | grep -v grep

# 3) 端口在听（设备上没有 ss）
netstat -ltn | grep -E ':(3425|3430)'
awk '$4=="0A" && index($2,":0D61")' /proc/net/tcp   # 3425
awk '$4=="0A" && index($2,":0D66")' /proc/net/tcp   # 3430

# 4) 网关回 HTTP
wget -qO- http://127.0.0.1:3425/ ; echo
# 没有 wget 时：
uclient-fetch -q -O - http://127.0.0.1:3425/ ; echo

# 5) 页面 + 密钥（不带 k 是 401，带上才是 200）
WEBKEY=$(uci get magpie.main.web_key)      # 只用于网页登录
KEY=$(magpie gateway-key add laptop)       # 客户端调网关用这个
wget -qO- "http://127.0.0.1:3430/?k=$KEY" >/dev/null && echo "page ok"

# 6) 日志
logread -e magpie | tail -n 30

# 7) 八项自检
magpie-doctor
```

浏览器打开 `http://192.168.1.1:3430/?k=$KEY`。客户端按下面接：

```sh
# OpenAI 兼容
export OPENAI_BASE_URL="http://192.168.1.1:3425/v1"
export OPENAI_API_KEY="$KEY"     # 网关密钥，不是 $WEBKEY

# Anthropic 兼容
export ANTHROPIC_BASE_URL="http://192.168.1.1:3425"
export ANTHROPIC_AUTH_TOKEN="$KEY"
```

回环调用免密钥，非回环必须带（`remoteKeyed()`）。

---

## 6. 升级

包版本跟上游走，升级 = 装新 apk + 重装二进制。

```sh
# 本地
scp magpie-0.1.5900-r0.apk luci-app-magpie-0.1.5900-r0.apk root@192.168.1.1:/tmp/
```

```sh
# 路由器：apk add 对已装的包就是升级，配置是 conffile 会保留
apk add --allow-untrusted --force-non-repository \
  /tmp/magpie-0.1.5900-r0.apk /tmp/luci-app-magpie-0.1.5900-r0.apk

# 装新二进制（默认装新包里记录的版本）
magpie-fetch

# 或者直接追上游最新
magpie-fetch --latest

/etc/init.d/magpie restart
magpie --version
```

只换二进制、不换包（上游发了新版但包还没跟上）：

```sh
magpie-fetch --latest
/etc/init.d/magpie restart
```

回滚：

```sh
magpie-fetch --rollback
/etc/init.d/magpie restart
```

升级前留个备份：

```sh
cp /etc/config/magpie /tmp/magpie.uci.bak
```

---

## 7. 卸载

```sh
# 停服务并取消自启
/etc/init.d/magpie stop
/etc/init.d/magpie disable

# 卸包（先卸 luci 面板再卸后端）
apk del luci-app-magpie magpie
```

`data_dir` 里的东西（二进制、provider、密钥、用量）**不会被删**，确认不要了再手动清：

```sh
rm -rf /mnt/magpie/home
rm -rf /mnt/magpie/bun
```

留在 `/overlay` 上的残留：

```sh
ls -l /etc/config/magpie
rm -f /etc/config/magpie        # 只在 apk 没带走时手动删
rm -rf /tmp/magpie
```

---

## 8. 从旧机器迁移（providers.json）

从 opkg 时代或另一台机器搬过来，**只搬 providers 配置**：

```sh
# 旧机器上
OLD=/mnt/magpie/home
# magpie 的 provider 不在 data_dir 根目录，而在 $data_dir/.config/magpie/
tar -C "$OLD/.config/magpie" -cf /tmp/magpie-migrate.tar providers.json plugins.yml

# 传到新机器
scp /tmp/magpie-migrate.tar root@192.168.1.1:/tmp/
```

```sh
# 新机器：先停服务，搬文件，再起
/etc/init.d/magpie stop
DATA=$(uci get magpie.main.data_dir)
mkdir -p "$DATA"
tar -C "$DATA" -xf /tmp/magpie-migrate.tar
mkdir -p "$DATA/.config/magpie"
tar -C "$DATA/.config/magpie" -xf /tmp/magpie-migrate.tar
chmod 600 "$DATA/.config/magpie/providers.json"
/etc/init.d/magpie start
logread -e magpie | tail -n 20
```

### 不要搬这三个

| 文件 | 为什么不搬 |
| --- | --- |
| `gateway.json` | 里面写死了旧机器的监听地址、端口和网关密钥。搬过来会和 `/etc/config/magpie` 的 `listen_lan` / `gateway_port` / `web_key` 打架，出现「uci 改了没反应」「页面密钥对不上」。网关配置一律用 uci 重设。 |
| `caller-keys.json` | 这是旧机签发给调用方的密钥表。搬过来等于把旧设备的授权原样复制到新设备，旧机器上已吊销的调用方在新机器上照样能用。调用方按新机器的 `web_key` 重新发。 |
| `install-id` | 设备身份。两台机器共用一个 `install-id`，上游的用量统计和去重会把它们当成同一台，数据互相污染，也没法单独排查某一台。让新机器自己生成。 |

搬完确认：

```sh
DATA=$(uci get magpie.main.data_dir)
ls -la "$DATA"
uci get magpie.main.web_key
```

新机器的 `web_key` 是新的，客户端要换 key。`providers.json` 里的 provider 凭据可以继续用，但 `base_url` 之类指向旧机器的字段要改成新机器地址（`http://192.168.1.1:3425`）。

---

## 附：常见安装错误

| 报错 | 原因 | 处理 |
| --- | --- | --- |
| `ERROR: ... is not installable` / arch 冲突 | 包架构和 `apk --print-arch` 不一致 | 换对应架构的包；`mips` 系没有包 |
| `UNTRUSTED signature` | 没带 `--allow-untrusted` | 加上 |
| `... not in any repository` | 没带 `--force-non-repository` | 加上 |
| 装完 `magpie` 报 `No such file or directory` | 二进制还没下 | `magpie-fetch` |
| `uci: Parse error` | 手改 `/etc/config/magpie` 语法坏了 | `cp /rom/etc/config/magpie /etc/config/magpie` 复原后重配 |
| `uci commit` 失败 / `apk add` 报 No space | overlay 满 | `df -h /overlay`，把 `data_dir` 挪到 `/mnt` |
