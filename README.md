# openwrt-magpie

把 [yetone/magpie](https://github.com/yetone/magpie) 打成 ImmortalWrt / OpenWrt **25.12+（apk-tools 3）** 的系统包：路由器上跑一个 OpenAI / Anthropic 兼容的 LLM 网关，局域网里所有客户端共用一个出口，带网页控制台和 LuCI 面板。
包内**不含二进制**——目标机 Cudy TR3000 v1 只有 128MB flash，93MB 的 Go 单文件写进 overlay 会当场写满，升级和重启都会失败，所以二进制由 `magpie-fetch` 装到外置存储的 `data_dir` 里。
一条命令装（先把两个 apk `scp` 到 `/tmp`）：`apk add --allow-untrusted --force-non-repository /tmp/magpie-*.apk /tmp/luci-app-magpie-*.apk`

---

## 目标设备

| 项 | 值 |
| --- | --- |
| 系统 | ImmortalWrt 25.12-SNAPSHOT（apk-tools 3） |
| 内核 | 6.12.112 |
| 设备 | Cudy TR3000 v1 (ubootmod) |
| target / subtarget | `mediatek` / `filogic` |
| 架构 | `aarch64_cortex-a53` |
| flash / RAM | 128MB / 256MB |
| 安装方式 | `apk add`，包未签名 → `--allow-untrusted --force-non-repository` |

其它 aarch64 与 x86_64 的 OpenWrt 25.12+ 设备同样可用，只是 flash 小的机器更依赖外置存储。

---

## 特性

| 特性 | 说明 |
| --- | --- |
| procd 自启与崩溃重拉 | `/etc/init.d/magpie` 由 procd 托管，`respawn 3600 5 5`，崩溃 5 秒后自动重拉；`term_timeout 15` 配合 magpie 自己的 SIGTERM 排空，`limits nofile=8192 8192`，stdout/stderr 进 logread |
| 局域网网关 | 默认 `MAGPIE_ADDR=0.0.0.0:3425`，局域网直接可达；远端（非回环）调用方**必须**出示网关密钥（magpie 的 `remoteKeyed()` 语义），不会变成裸奔中转；`listen_lan=0` 时两个端口全部回落环 |
| LuCI 控制台 | `luci-app-magpie` 提供状态、内存占用、密钥管理、启停面板；配 `rpcd` ACL，普通 LuCI 会话即可读状态、改密钥 |
| 密钥持久化 | `web_key` 为空时首次启动生成 32 位随机串并 `uci commit` 写回 `/etc/config/magpie`，重启不换密钥，客户端配置不用重发 |
| musl Bun | 插件运行时用 musl 版 Bun（`bun_path`，默认 `/mnt/magpie/bun/magpie-bun`），文件存在且可执行才注入 `MAGPIE_BUN`；`scripts/get-bun-musl.sh` 一条命令装好 |
| CI 自动追上游 | GitHub Actions 定时查上游最新版本与 `sha256`，有新版本就写 `VERSION`、出两个 apk、发 Release，包版本永远跟上游走 |
| magpie-fetch 可回滚 | 下载 / 双源 sha256 校验 / 原子替换 / 上一份留档（`magpie.prev`）；`--latest` 追新，`--version vX` 装指定版，`--rollback` 退回上一份，`--dry-run` 只解析不落地，`--no-restart` 装完不动服务 |

---

## 快速开始

### 1. 装包

```sh
# 本地机器：把两个 apk 传上去
scp magpie-0.1.5856-r0.apk luci-app-magpie-0.1.5856-r0.apk root@192.168.1.1:/tmp/

# 路由器上：装（未签名，两个开关都要带）
apk add --allow-untrusted --force-non-repository \
  /tmp/magpie-0.1.5856-r0.apk /tmp/luci-app-magpie-0.1.5856-r0.apk
```

### 2. 装二进制

包只有几十 KB，真正的 `magpie` 还没下载。装到 `data_dir`（默认 `/mnt/magpie/home`，即 U 盘 / extroot）：

```sh
magpie-fetch
```

它会装包记录的那个版本（`/usr/share/magpie/VERSION`，可复现），校验 `sha256` 与 `size` 后原子替换。`--latest` 追最新，`--rollback` 退回上一份。

### 3. 取密钥

```sh
uci get magpie.main.web_key
```

空的话重启一次服务，首启会生成并写回：

```sh
/etc/init.d/magpie restart
uci get magpie.main.web_key
```

### 4. 打开页面

浏览器访问（`3430` 是网页端口，`k` 必须带，否则 401）：

```
http://192.168.1.1:3430/?k=<上一步的密钥>
```

### 5. 给客户端接上

客户端要用的**不是** `web_key`（那是网页登录口令）。网关有独立的一把密钥，
用 `magpie gateway-key add` 签发：

```sh
export OPENAI_BASE_URL="http://192.168.1.1:3425/v1"
export OPENAI_API_KEY="$(magpie gateway-key add laptop)"   # 打印一次，存好
```

Anthropic 兼容客户端：

```sh
export ANTHROPIC_BASE_URL="http://192.168.1.1:3425"
export ANTHROPIC_AUTH_TOKEN="<key>"
```

回环地址（`127.0.0.1`）调用可免密钥，从局域网或远端进来的一律要带。只给自己机器用就把 `listen_lan` 关掉：

```sh
uci set magpie.main.listen_lan='0'
uci commit magpie
/etc/init.d/magpie restart
```

---

## 和上游 / 其它项目的关系

**和上游 yetone/magpie：** 包版本 = 上游版本。`VERSION` 文件与 `/usr/share/magpie/VERSION` 里是同一个号，CI 每天比对上游，有新版就自动出包。二进制不随包分发，`magpie-fetch` 装到 `$data_dir/bin/magpie`，`/usr/bin/magpie` 只是一个转发到真实二进制的 wrapper —— 所以 `magpie --version`、`magpie update` 这些上游命令照常能用，`magpie update` 更新的是 `data_dir` 里那一份。想让 `magpie update` 的结果生效，把 `bin` 留空（默认即 `$data_dir/bin/magpie`），别把它指到别处。

**和 BadCodeZ/openwrt-magpie：** 吸收了它的 apk 打包、musl Bun、LuCI 控制台（状态 / 内存 / 密钥 / 启停）、首次启动生成并写回 `web_key`、`--gateway` 网关模式。本项目的差别是二进制不落 flash、CI 自动追版本、sha256 双源校验、`magpie-fetch` 可回滚。

**和本项目旧 opkg 版：** `Depends: ca-bundle`、显式声明 `MAGPIE_ADDR`（网关默认局域网可达）、`allow_ips` / `trust_proxy` / `drain` / TLS 旋钮、conffiles 语义、`rpcd` ACL、多架构构建全部保留，只是包格式从 opkg 换成 apk-tools 3。

**和 luci-app-magpie：** 独立包，按目标架构出（避免 arch 不匹配装不上），依赖 `magpie luci-compat luci-lua-runtime`。不想用 LuCI 面板可以只装 `magpie`。

---

## 配置

`/etc/config/magpie`，section `main`。改完 `uci commit magpie && /etc/init.d/magpie restart`。

| 键 | 默认 | 说明 |
| --- | --- | --- |
| `enabled` | `1` | 开机自启 |
| `mode` | `serve` | `serve` 或 `web` |
| `port` | `3430` | 网页端口 |
| `gateway_port` | `3425` | 网关端口 |
| `listen_lan` | `1` | `0` = 只监听回环（两个端口都） |
| `gateway_only` | `1` | 仅 `mode=web` 时生效，隐藏 Agents/会话页 |
| `web_key` | 空 | 空则首启生成 32 位并 `uci commit` 写回 |
| `data_dir` | `/mnt/magpie/home` | magpie 的数据（provider/密钥/用量/二进制） |
| `cache_dir` | `/tmp/magpie/cache` | 可重下的缓存（模型目录、Bun），`/tmp` 是 RAM |
| `bin` | 空 | 空 = `$data_dir/bin/magpie` |
| `bun_path` | `/mnt/magpie/bun/magpie-bun` | musl 版 Bun，存在才注入 |
| `mirrors` | `1` | `1` = `MAGPIE_MIRRORS=on`（Bun/插件走 npmmirror） |
| `no_accounts` | `1` | `1` = `MAGPIE_NO_ACCOUNTS=1` |
| `allow_ips` | 空 | 网关客户端白名单（`MAGPIE_ALLOW_IPS`） |
| `trust_proxy` | 空 | 反代场景设 `1`（`MAGPIE_TRUST_PROXY` 只认布尔值，不是头列表） |
| `drain` | 空 | SIGTERM 排空时长（`MAGPIE_DRAIN`） |
| `tls_cert` / `tls_key` | 空 | 都填则两个端口走 https |
| `extra_args` | 空 | 追加参数 |

两个模式的启动命令：

- `mode=serve`：`magpie serve --web=<web_addr> [--tls-cert … --tls-key …]`（默认，纯网关 + 页面，内存占用最低）
- `mode=web`：`magpie web --addr <web_addr> --no-open [--lan] [--gateway] [--tls-…]`（裁剪过的网关模式界面）

进程环境由 init 脚本按上表拼好：`HOME=$data_dir`、`XDG_CACHE_HOME=$cache_dir`、`TMPDIR=/tmp`、`MAGPIE_ADDR`、`MAGPIE_WEB_KEY`、`MAGPIE_MIRRORS`、`MAGPIE_NO_ACCOUNTS`、`MAGPIE_BUN`，非空的 `MAGPIE_ALLOW_IPS` / `MAGPIE_TRUST_PROXY` / `MAGPIE_DRAIN`，以及存在时的 `SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt`。

### 示例：把数据和 Bun 都放到 U 盘

```sh
uci set magpie.main.data_dir='/mnt/magpie/home'
uci set magpie.main.cache_dir='/tmp/magpie/cache'
uci set magpie.main.bun_path='/mnt/magpie/bun/magpie-bun'
uci commit magpie
/etc/init.d/magpie restart
```

### 示例：只在本机用

```sh
uci set magpie.main.listen_lan='0'
uci commit magpie
/etc/init.d/magpie restart
```

### 示例：反代在 nginx 后面

```sh
uci set magpie.main.trust_proxy='1'    # 只认布尔；填头名列表会被解析成 false，反代后的请求仍 401
uci set magpie.main.allow_ips='127.0.0.1'
uci commit magpie
/etc/init.d/magpie restart
```

---

## 排障

先跑自检，八项一次看完：

```sh
magpie-doctor
# 或者从仓库直接跑
sh scripts/doctor.sh
```

### ① 页面 401 / 空白（缺 `?k=`）

**两把 key，别混：**

| 用途 | 名字 | 在哪 |
| --- | --- | --- |
| 网页登录（`?k=`） | `web_key` | `uci get magpie.main.web_key` |
| 局域网客户端调 `/v1/*` | 网关密钥 | `magpie gateway-key add <名字>` 签发，可单独设额度 |

网页 URL 里没带 `k` 就是 401；网关从**非回环**地址调用时必须带网关密钥，
用 `web_key` 去调网关一样是 401。本机 `127.0.0.1` 免密钥。

```sh
uci get magpie.main.web_key
# 有值 → 用 http://192.168.1.1:3430/?k=<值> 打开
# 没值 → 重启一次让首启生成并写回
/etc/init.d/magpie restart
uci get magpie.main.web_key
```

重启后仍然为空，说明 `uci commit` 没成功（overlay 只读或 flash 满）：`df -h /overlay`，再 `logread -e magpie | tail -n 20` 看报错。

### ② 网关连不上（`listen_lan=0` / 防火墙 / AP 隔离）

```sh
uci get magpie.main.listen_lan          # 0 就是只监听 127.0.0.1，局域网必然连不上
uci set magpie.main.listen_lan='1'
uci commit magpie
/etc/init.d/magpie restart
```

确认端口真的在听（设备上没 `ss` 就用 netstat 或 /proc）：

```sh
netstat -ltn | grep -E ':(3425|3430)'
awk '$4=="0A" && index($2,":0D61")' /proc/net/tcp   # 0D61 = 3425 的十六进制
awk '$4=="0A" && index($2,":0D66")' /proc/net/tcp   # 0D66 = 3430
```

防火墙放行（默认 lan 区域到设备是通的，动过 firewall 才需要加）：

```sh
uci add firewall rule
uci set firewall.@rule[-1].name='Allow-Magpie'
uci set firewall.@rule[-1].src='lan'
uci set firewall.@rule[-1].proto='tcp'
uci set firewall.@rule[-1].dest_port='3425 3430'
uci set firewall.@rule[-1].target='ACCEPT'
uci commit firewall
/etc/init.d/firewall restart
```

AP / 客户端隔离：SSID 上开了 `isolate` 时，同一 WiFi 下的手机之间、手机到路由器都不通。

```sh
uci show wireless | grep -i isolate
# 把 <section> 换成上一条里 isolate='1' 所在的 section 名，例如 wireless.default_radio0
uci set wireless.<section>.isolate='0'
uci commit wireless
wifi reload
```

### ③ 插件报 Bun libc 不匹配

现象：插件启动报 `Error relocating` / `GLIBC_2.xx not found` / `bun: not found` / `Exec format error`。原因是设备是 musl，装的却是 glibc 版 Bun。

```sh
# 脚本不在包里，先传上去
scp scripts/get-bun-musl.sh root@192.168.1.1:/tmp/

# 路由器上跑（默认版本 1.4.2、默认目录 /mnt/magpie/bun）
ssh root@192.168.1.1
sh /tmp/get-bun-musl.sh 1.4.2 /mnt/magpie/bun

# 输出末尾会给你 uci 命令，照着执行：
uci set magpie.main.bun_path='/mnt/magpie/bun/magpie-bun'
uci commit magpie
/etc/init.d/magpie restart

# 自检
/mnt/magpie/bun/magpie-bun --version
```

脚本按 `uname -m` 选 `bun-linux-aarch64-musl` / `bun-linux-x64-musl-baseline`，直连 GitHub 失败会自动走 `gh-proxy.com`，再失败走 npmmirror。

### ④ 本体没下载

```sh
ls -l "$(uci get magpie.main.data_dir)/bin/magpie"
```

没有就下载：

```sh
magpie-fetch
```

`sha256` 对不上（上游刚发版、镜像还没同步）时：`magpie-fetch --latest` 重取，或 `magpie-fetch --rollback` 回上一份。DNS 不通先查 `nslookup usemagpie.ai`，https 报证书错就 `apk add ca-bundle`。

几个具体报错：

| 报错 | 处理 |
| --- | --- |
| `拿不到 sha256，拒绝安装` | 清单和 GitHub digest 都没取到；先 `magpie-fetch --dry-run` 看地址，确认要装的是这个源再 `--no-verify` |
| `没有 sha256sum / openssl，无法校验` | `apk add coreutils-sha256sum` |
| `下载的二进制在本机跑不起来` | 架构或 libc 不符，换对应架构的包后重试 |
| `写不进 /mnt/magpie/home/bin` | `data_dir` 指向的盘没挂上，先 `mount \| grep /mnt` |

### ⑤ 磁盘满（`data_dir` 指到 `/mnt`）

`df -h` 看 `/overlay` 是不是 100%。93MB 的二进制绝不能落 flash：

```sh
mkdir -p /mnt/magpie/home /mnt/magpie/bun
mount | grep /mnt                     # 必须是真的挂载点，否则写进 flash 一样满
uci set magpie.main.data_dir='/mnt/magpie/home'
uci set magpie.main.bun_path='/mnt/magpie/bun/magpie-bun'
uci commit magpie
/etc/init.d/magpie restart
magpie-fetch
```

`/tmp` 是 RAM，`cache_dir` 放 `/tmp/magpie/cache` 是刻意的，重启清空、不占 flash。

### ⑥ apk 报 uninstallable（架构不符）

```sh
apk --print-arch
cat /etc/openwrt_release
```

包是按 `aarch64_cortex-a53` 出的。设备是 `aarch64_generic`、`x86_64` 或 `mipsel` 时拿到的包名对不上，`apk add` 就会报 `no such package` / `is not installable` / arch 冲突。装对应架构的包；`x86_64` 用 x86_64 那份，`mips` 系没有包（见「已知限制」）。

---

## 已知限制

- **未签名**：包没有签名，只能本地 `apk add --allow-untrusted --force-non-repository`，不能加进 `apk` 源用 `apk update && apk add magpie` 装。
- **二进制 93MB，必须外置存储**：128MB flash 的 TR3000 v1 只能把 `data_dir` 指到 U 盘 / extroot。`/mnt` 没挂上时 magpie 起不来，`magpie-fetch` 也会因为空间不足失败。
- **升级要 200MB 空闲**：新版 93MB + 回滚备份 93MB。空间不足时 `magpie-fetch` 会明确拒绝（不再悄悄丢掉回滚点）。
- **改 `data_dir` 等于换 `HOME`**：provider、密钥、用量都在 `$data_dir/.config/magpie/`。换目录前先搬：`cp -a 旧/.config/magpie 新/.config/`，否则页面会显示空配置。
- **无 GUI**：只有网页控制台和 LuCI 面板，没有桌面端、托盘、手机 App；所有操作走 uci + 网页。
- **mips 不支持**：上游用 `modernc.org/sqlite`，没有 mips 移植，mips 上二进制根本编不出来，因此不提供 mips / mipsel 包。aarch64 与 x86_64 是唯二目标。

---

## 仓库结构

```
VERSION                             上游版本（CI 自动写）
Makefile                            本地一键出包
etc/config/magpie                   UCI 模板（conffile）
etc/init.d/magpie                   procd 服务
usr/bin/magpie                      wrapper → $data_dir/bin/magpie
usr/sbin/magpie-fetch               下载/校验/原子替换/回滚
usr/sbin/magpie-doctor              自检（八项，同 scripts/doctor.sh）
usr/share/magpie/VERSION            打包时写入的版本
usr/lib/lua/luci/controller/magpie.lua
usr/lib/lua/luci/view/magpie/overview.htm
usr/share/rpcd/acl.d/luci-app-magpie.json
scripts/build-apk.sh                打两个 apk（magpie / luci-app-magpie）
scripts/fetch-upstream.sh           查询上游最新版本与 sha256
scripts/get-bun-musl.sh             取 musl 版 Bun
scripts/doctor.sh                   自检脚本（POSIX sh，busybox ash 可跑）
.github/workflows/build.yml         CI：追版本 → 出包 → 发 Release
docs/INSTALL.md, docs/DESIGN.md
```

自己出包：`make`（内部调 `scripts/build-apk.sh`），需要 Alpine 的 `apk.static`（apk-tools 3.0.x）。

详细安装、升级、卸载与迁移步骤见 [docs/INSTALL.md](docs/INSTALL.md)。
