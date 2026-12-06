# 设计记录（为什么是现在这样）

## 1. 包内不放二进制

`magpie-cli-linux-arm64` 单文件 93MB（v0.1.5856）。Cudy TR3000 v1 是 128MB flash，
squashfs 之外留给 overlay 的通常只有几十 MB，`apk add` 一个 93MB 的文件会当场写满，
后果是升级失败、配置写不进去、甚至起不来。

所以：

- `magpie` 包只有 ~7KB（脚本 + 配置 + VERSION）；
- 真二进制由 `magpie-fetch` 下到 `$data_dir/bin/magpie`（默认 `/mnt/magpie/home`，U 盘 / extroot）；
- `/usr/bin/magpie` 是 wrapper，`exec` 到真二进制，并把 `HOME` / `XDG_CACHE_HOME` 设成和
  service 一致——这样命令行看到的 provider、密钥、用量与服务是同一份。

代价是首次要联网下载 90MB；换来的是 flash 不被吃掉、可以随时 `--rollback`。

## 2. 网关默认对局域网开放，但远端必须密钥

`MAGPIE_ADDR` 默认 `0.0.0.0:3425`。magpie 自己的语义是：监听地址不是回环时，
**远端调用方必须出示启用的网关密钥**（`gateway.remoteKeyed()`），本机回环仍可用任意 token。
所以"开放"不等于"裸奔中转"。

`listen_lan=0` 时两个端口都回落 `127.0.0.1`。

> 参照项目（BadCodeZ）用 `magpie web --lan`，但 `--lan` 只改页面地址，不改 `settings.LAN`，
> 网关仍留在回环——README 却写"支持局域网共享"。本项目显式设 `MAGPIE_ADDR`，避免这个坑。

## 3. 默认 `mode=serve`

- `serve --web=…`：网关 + 页面，不起 agent 扫描、会话索引，内存最省；路由器上合适。
- `web --addr … --gateway`：app 的网页版并裁剪成网关模式（隐藏 Agents/会话/资源库），
  界面更干净，但跑的是 app 后端。

两者页面与 provider 管理能力一样，差别只在后端开销与是否显示那几个空页面。默认 `serve`，
需要更干净的界面就 `uci set magpie.main.mode=web`。

## 4. 版本双轨

- 包版本 = 上游版本（`VERSION`，CI 每天比对上游自动跟进）。
- `magpie-fetch` 默认装 `/usr/share/magpie/VERSION` 记的那个版本 → 可复现；
  `--latest` 主动追新；`--rollback` 退回 `magpie.prev`。
- 上游自己发布 arm64 成品，不需要我们编译；32 位架构（armv7/386）才需要打
  `ru.Maxrss`、`Ctim` 两个 int32 补丁，本项目不覆盖这些架构。

## 5. 校验

- 主源：`https://usemagpie.ai/api/latest`（version + size + sha256，与 magpie 自己的更新器同源）。
- 装非最新版本时：GitHub release asset 的 `digest`（`sha256:…`），按 `name` 定位资产块后取，
  不会串到相邻资产。
- 两者都拿不到 → 拒绝安装（`--no-verify` 才放行）。下载后校验 size + sha256，
  再跑一次 `--version` 自检，跑不起来就不覆盖现有可用文件。

实测：`--version 0.1.5254` 解析出的 sha256 `925c79b8…` 与另一个项目硬编码在脚本里的值完全一致，
说明解析路径正确。

## 6. musl 与 Bun

OpenWrt 是 musl，而 magpie 的 musl 判定只认 Alpine 的 `/lib/libc.musl-aarch64.so.1`，
在 OpenWrt 上返回 false，于是去下 glibc 版 Bun，插件启动报
`the build doesn't match this system's C library`。

`get-bun-musl.sh` 单独下 `bun-linux-aarch64-musl.zip`，落成 `magpie-bun`，
service 检测到可执行就注入 `MAGPIE_BUN`。不装插件可以跳过。

## 7. CA 证书

OpenWrt 的 `ca-bundle` 提供 `/etc/ssl/certs/ca-certificates.crt`，正是 Go 的默认路径，
所以不需要像 Android 那样合并系统证书；但包必须 `Depends: ca-bundle`，否则精简镜像上
所有 HTTPS 供应商请求都会 `x509: certificate signed by unknown authority`。

## 8. 密钥

首次启动生成 32 位并 `uci commit` 写回，重启后链接不变。分发包里 `web_key` 必须为空，
`build-apk.sh` 与 `check-install.sh` 都做了强制校验。

## 9. CI

每天 UTC 03:17 比对上游；有新版本就出 3 个架构的包（aarch64_cortex-a53 /
aarch64_generic / x86_64）、发 Release（tag `v<ver>-r0`）、把 VERSION 与 CHANGELOG 写回 main。
包很小，构建 1 分钟内完成；不需要 Go 工具链，也不需要 qemu。
