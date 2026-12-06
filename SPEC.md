# SPEC — openwrt-magpie

把 [yetone/magpie](https://github.com/yetone/magpie) 打成 ImmortalWrt / OpenWrt **25.12+（apk-tools 3）** 的系统包，
面向 **Cudy TR3000 v1 (ubootmod) / mediatek-filogic / aarch64_cortex-a53**，同时兼容其它 aarch64 与 x86_64。

## 设计目标（合并两个已有项目的优点）

| 来源 | 吸收的点 |
| --- | --- |
| BadCodeZ/openwrt-magpie | apk 打包；musl Bun；LuCI 控制台（状态/内存/密钥管理/启停）；首次启动生成并写回 web_key；`--gateway` 网关模式 |
| 本项目旧版（opkg 时代） | `Depends: ca-bundle`；`MAGPIE_ADDR` 显式声明（网关默认局域网可达）；allow_ips / trust_proxy / drain / TLS 旋钮；conffiles 语义；rpcd ACL；多架构构建；诚实文档 |
| 两者都没有 | **二进制不落 flash**（TR3000 v1 只有 128MB flash，93MB 的 magpie 装不进 overlay）；CI 自动追上游版本；sha256 双源校验；`magpie-fetch` 可回滚 |

## 关键决策

1. **包内不含二进制。** apk 只有几十 KB 的脚本与配置；真正的 `magpie` 二进制由 `magpie-fetch`
   下载到 `$data_dir/bin/magpie`（默认在 `/mnt/magpie/home`，即 U 盘/extroot）。
   `/usr/bin/magpie` 是一个转发到真实二进制的 wrapper。理由：TR3000 v1 flash 128MB，
   93MB 的 Go 二进制写进 overlay 会直接写满，升级/重启都可能失败。
2. **默认网关对局域网开放**（`MAGPIE_ADDR=0.0.0.0:3425`）。远端调用方仍必须出示网关密钥
   （magpie 的 `remoteKeyed()` 语义），不会变成裸奔中转。`listen_lan=0` 时全部回落环。
3. **默认 `mode=serve`**（`magpie serve --web=…`，纯网关 + 页面，内存占用最低）。
   `mode=web` 换成 `magpie web --addr … --gateway`，得到裁剪过的网关模式界面。
4. **版本双轨**：包版本 = 上游版本（`VERSION` 文件，CI 自动跟进）；`magpie-fetch` 默认装
   包记录的那个版本（可复现），`--latest` 主动追新，`--rollback` 回退上一份。
5. **校验**：`usemagpie.ai/api/latest` 给出的 `sha256` 与 `size` 是主校验源；
   安装非最新版本时自动改用 GitHub release asset 的 `digest`（`sha256:…`）。
   两者都拿不到就拒绝安装（`--no-verify` 才放行）。

## 仓库结构

```
VERSION                             上游版本（CI 自动写）
Makefile                            本地一键出包
etc/config/magpie                   UCI 模板（conffile）
etc/init.d/magpie                   procd 服务
usr/bin/magpie                      wrapper → $data_dir/bin/magpie
usr/sbin/magpie-fetch               下载/校验/原子替换/回滚
usr/sbin/magpie-doctor              自检（八项）
usr/share/magpie/VERSION            打包时写入的版本
usr/lib/lua/luci/controller/magpie.lua
usr/lib/lua/luci/view/magpie/overview.htm
usr/share/rpcd/acl.d/luci-app-magpie.json
scripts/build-apk.sh                打两个 apk（magpie / luci-app-magpie）
scripts/fetch-upstream.sh           查询上游最新版本与 sha256
scripts/get-bun-musl.sh             取 musl 版 Bun
.github/workflows/build.yml         CI：追版本 → 出包 → 发 Release
docs/INSTALL.md, docs/DESIGN.md
```

## UCI 契约（`/etc/config/magpie`，section `main`）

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
| `trust_proxy` | 空 | 反代代签头（`MAGPIE_TRUST_PROXY`） |
| `drain` | 空 | SIGTERM 排空时长（`MAGPIE_DRAIN`） |
| `tls_cert` / `tls_key` | 空 | 都填则两个端口走 https |
| `extra_args` | 空 | 追加参数 |

## 进程环境契约

```
HOME=$data_dir
XDG_CACHE_HOME=$cache_dir
TMPDIR=/tmp
MAGPIE_ADDR=<gw_addr>            # 0.0.0.0:$gateway_port 或 127.0.0.1:$gateway_port
MAGPIE_WEB_KEY=$web_key
MAGPIE_MIRRORS=on                # mirrors=1
MAGPIE_NO_ACCOUNTS=1             # no_accounts=1
MAGPIE_BUN=$bun_path             # 文件可执行时
MAGPIE_ALLOW_IPS / MAGPIE_TRUST_PROXY / MAGPIE_DRAIN   # 非空时
SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt       # 文件存在时（ca-bundle）
```

## 服务命令

- `mode=serve`：`magpie serve --web=<web_addr> [--tls-cert … --tls-key …]`
- `mode=web`：`magpie web --addr <web_addr> --no-open [--lan] [--gateway] [--tls-…]`

procd：`respawn 3600 5 5`、`term_timeout 15`（配合 magpie 的 SIGTERM 排空）、`limits nofile=8192 8192`、
`file /etc/config/magpie`、stdout/stderr 重定向。

## 打包规则

- 两个包都按目标架构出（luci 也按架构，避免 arch 不匹配装不上）：`arch = aarch64_cortex-a53` 等。
- `magpie` 依赖：`ca-bundle`。`luci-app-magpie` 依赖：`magpie luci-compat luci-lua-runtime`。
- 用 Alpine 的 `apk.static`（apk-tools 3.0.x）的 `mkpkg` 打包，签名留空 → 安装需 `--allow-untrusted`。
- 版本号：`<上游版本>-r0`。
- 打包前必须清洗：不得包含 `web_key`、本机路径。

## 验证要求（CI 与本地都必须过）

1. `sh -n` 全部 shell 脚本；`luac -p` 全部 lua。
2. `apk.static --root <tmp> --initdb --arch <arch> --allow-untrusted add <两个 apk>` 必须成功。
3. 安装后 `magpie-fetch --dry-run` 能解析出版本与 sha256。
4. 服务脚本在 `sh -n` 之外，用桩（stub `config_get`/`procd_*`）跑一遍 `start_service`，命令与 env 与本文契约一致。
