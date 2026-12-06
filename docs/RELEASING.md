# RELEASING — 发版流程

这个仓库不发源码包，发的是 **6 个 apk**：`magpie` 与 `luci-app-magpie` 各三份，
分别对应 `aarch64_cortex-a53`、`aarch64_generic`、`x86_64`。
包内**不含** magpie 二进制（93MB 的 Go 程序放不进 TR3000 v1 的 128MB flash），
设备上由 `magpie-fetch` 下载到 `$data_dir/bin/magpie`。

```
上游 yetone/magpie release
        │  scripts/fetch-upstream.sh --json
        ▼
  job resolve ── 版本没变且非 force ──▶ 后面全跳过（绿）
        │ 版本变了 / force / 推了 tag
        ▼
  job build   matrix: aarch64_cortex-a53 | aarch64_generic | x86_64
        │  scripts/build-apk.sh → dist/*.apk → artifact apk-<arch>
        ▼
  job release 下载 3 组 artifact → 6 个 apk + SHA256SUMS → Release v<ver>-r0
        ▼
  job bump    VERSION + CHANGELOG.md 顶部 → github-actions[bot] 提交 main
```

---

## 1. 版本从哪来

| 位置 | 含义 |
| --- | --- |
| 上游 `yetone/magpie` release | 真正的源头，资产 `magpie-cli-linux-arm64` |
| `https://usemagpie.ai/api/latest` | 清单：`version` + 每个资产的 `sha256` / `size` / `url`（与 magpie 自己的更新器同源） |
| `scripts/fetch-upstream.sh --json` | CI 读清单的唯一入口，打印 `{"version":"x.y.z","asset":"…","sha256":"…","size":N,"url":"…"}` |
| `VERSION`（仓库根） | **包版本的唯一真源**，CI 自动写；包版本 = `VERSION` + `-r0` |
| `usr/share/magpie/VERSION` | 打包时由 `build-apk.sh` 写入，`magpie-fetch` 用它决定默认装哪个版本（可复现） |

规则：

- 包版本 `<ver>-r0`，`<ver>` 是上游版本号（形如 `0.1.5856`）。`-r0` 是打包修订号，
  只改打包脚本时升 `-r1`、`-r2`，不动上游版本。
- Release tag 固定 `v<ver>-r0`，与包版本一字不差。
- 清单里的 `sha256` 只对**清单当前版本**成立。目标版本比清单旧（手动指定版本）时，
  CI 改从 GitHub release 的 asset `digest` 取 sha256；都取不到就在 notes 里写「未知」，
  但 `magpie-fetch` 在设备上仍会自己校验，不会静默装坏包。

## 2. CI 怎么触发

| 触发 | 条件 | 行为 |
| --- | --- | --- |
| `schedule` | 每天 `17 3 * * *`（UTC 03:17） | 取清单最新版本；与 `VERSION` 相同则 build/release/bump 全跳过 |
| `workflow_dispatch` | 手动，可填 `version` / `force` | `version` 覆盖目标版本；`force=true` 版本没变也重出包并覆盖 Release |
| `push tag v*` | 推 `v0.1.5856-r0` 这样的 tag | 按 tag 里的版本出包，`changed` 恒为 true（不看 `VERSION`） |

另外 `check.yml` 在 `pull_request`、`push`（`main` 与 `v*` tag）、`workflow_dispatch` 上跑，
做 `sh -n` / `luac5.1 -p` / `json.tool` / 出包 + 空 rootfs 安装四件事。它不发布任何东西。

并发控制：两个 workflow 都用 `concurrency`。`build.yml` 用固定组 `build-release` 且
`cancel-in-progress: false`——定时、手动、tag 三条路径全部排队串行，不会两次运行同时抢着
发同一个 Release、抢着写 `main`。`check.yml` 按 ref 分组且 `cancel-in-progress: true`，
同一分支连推几次只跑最后一次。

权限：`build.yml` 全局 `permissions: contents: write`（发 Release + 推 `main` 都要），
`check.yml` 只要 `contents: read`。

## 3. 手动发版怎么做

### 3.1 等自动追（最常用）

什么都不用做。每天 UTC 03:17 跑一次；上游发版后最迟一天出包。
想立刻跑：**Actions → build → Run workflow**，`version` 留空、`force` 不勾。

### 3.2 指定版本

**Run workflow**，`version` 填 `0.1.5856`。CI 会：

1. 校验格式（必须 `x.y.z`）；
2. 用 GitHub release 元数据补 sha256；
3. 按这个版本出包、发 `v0.1.5856-r0`；
4. 把 `VERSION` 写成 `0.1.5856`（等于降级也是允许的，`bump` 只比对内容，不判方向）。

### 3.3 重发同版本（构建坏了 / 产物被删了）

**Run workflow**，`version` 填 `0.1.5856`，勾 `force`。已有 Release 会被
`gh release upload --clobber` 覆盖资产、`gh release edit` 覆盖说明，tag 不动。

### 3.4 推 tag 发版

```sh
# 前提：VERSION 与 tag 一致，且 check.yml 在 main 上是绿的
git checkout main && git pull
git tag -a v0.1.5856-r0 -m "magpie 0.1.5856-r0"
git push origin v0.1.5856-r0
```

tag 里的版本优先于 `VERSION`。`bump` 之后会把 `VERSION` 对齐到 tag 里的版本。

### 3.5 完全手动（CI 挂了也要发）

```sh
# 1. 取 apk-tools 静态版
curl -fsSL -o /tmp/apk-tools-static.apk \
  https://dl-cdn.alpinelinux.org/alpine/edge/main/x86_64/apk-tools-static-3.0.11-r0.apk
mkdir -p /tmp/apts
tar xzf /tmp/apk-tools-static.apk -C /tmp/apts sbin/apk.static 2>/dev/null || true
chmod +x /tmp/apts/sbin/apk.static

# 2. 出三个架构
VER=$(head -1 VERSION | tr -d ' \r\n')
for arch in aarch64_cortex-a53 aarch64_generic x86_64; do
  APK_STATIC=/tmp/apts/sbin/apk.static \
    sh scripts/build-apk.sh --arch "$arch" --version "$VER" --out "dist/$arch"
done

# 3. 汇总校验和（按架构改名，否则三个架构同名会互相覆盖）
mkdir -p out
for arch in aarch64_cortex-a53 aarch64_generic x86_64; do
  for f in dist/"$arch"/*.apk; do
    cp "$f" "out/$(basename "$f" .apk).$arch.apk"
  done
done
(cd out && sha256sum ./*.apk | sed 's|  \./|  |' | sort -k2 > SHA256SUMS && sha256sum -c SHA256SUMS)

# 4. 发
gh release create "v$VER-r0" out/*.apk out/SHA256SUMS \
  --title "magpie $VER-r0" --notes-file notes.md --target main

# 5. 别忘了写回版本
printf '%s\n' "$VER" > VERSION
# CHANGELOG.md 顶部手动加一条，提交 main
```

## 4. 失败怎么排查

先看是哪个 job 红的，再看日志里最后 30 行。

| job | 症状 | 原因 / 处理 |
| --- | --- | --- |
| `resolve` | `取上游清单失败` + `curl: (6/7/28)` | 清单站不可达或超时。用 `MAGPIE_MANIFEST_URL` 指自建镜像（见第 6 节）；或直接 dispatch 并填 `version`，CI 会跳过清单改走 GitHub API |
| `resolve` | `版本号不合法` | `workflow_dispatch` 的 `version` 写成了 `v0.1.5856` 或 `0.1.5856-r0`。只填 `0.1.5856` |
| `resolve` | `警告：没拿到上游 sha256` | 清单版本与目标版本不一致且 GitHub API 也没给 digest。包照发，notes 里 sha256 写「未知」；设备端 `magpie-fetch` 仍会校验，不影响装机 |
| `build` | `curl: (22)` / `tar: … not found in archive` | apk-tools 的 URL 变了。改 `.github/workflows/build.yml` 顶部的 `APK_TOOLS_URL`（去 <https://dl-cdn.alpinelinux.org/alpine/edge/main/x86_64/> 找当前 `apk-tools-static-3.x.y-rN.apk`）。`tar` 对 apk 尾部签名段报 `trailing garbage` 是正常的，已被忽略 |
| `build` | `mkpkg: … invalid …` | `build-apk.sh` 的 `-I` 字段或 `--arch` 与 apk-tools 版本不兼容。本地用同版本 `apk.static` 复现最快 |
| `build` | `install: cannot stat '…/overview.htm'` | LuCI 的 lua/htm 文件没提交。`build-apk.sh` 对 `magpie.lua`、`overview.htm` 是硬依赖，ACL json 是可选的 |
| `build` | `缺 apk.static` | workflow 里 `APK_STATIC` 没传或路径不对；本地跑就是没装 apk-tools |
| `release` | `期望 6 个 apk … 实际 N 个` | 某个 matrix 腿的 artifact 没上传。看那条腿的 build 日志；`if-no-files-found: error` 会先炸 |
| `release` | `gh: To use GitHub CLI in a GitHub Actions workflow, set the GH_TOKEN` | `secrets.GITHUB_TOKEN` 没注入，或 job 少了 `permissions: contents: write` |
| `release` | `HTTP 403: Resource not accessible by integration` | 仓库 Settings → Actions → General → Workflow permissions 需要 `Read and write permissions`；fork 的 PR 上 `GITHUB_TOKEN` 天然只读，发版只在主仓跑 |
| `release` | `release not found` 但明明有 | tag 名拼错（要 `v<ver>-r0`）。`gh release list` 对一下 |
| `bump` | `failed to push some refs` | `main` 被别的提交推前了。job 里已经 `git pull --rebase --autostash` 重试 3 次；还失败就手动把 `VERSION`/`CHANGELOG.md` 提交上去 |
| `bump` | `protected branch` | `main` 开了分支保护且不允许 bot 直推。要么给 `github-actions[bot]` 开白名单，要么改成走 PR |
| `check` | `FAIL <file>` + `sh: syntax error` | 本地 `sh -n <file>` 复现。注意 shebang 是 `#!/bin/sh /etc/rc.common` 的 init 脚本也要能被 `sh -n` 解析 |
| `check` | `luac5.1: … unexpected symbol` | `apt-get install lua5.1` 失败时会退到系统 `luac`（版本可能不同）。本地装 `lua5.1` 后用 `luac5.1 -p` 复现 |
| `check` | `apk … unable to select packages` | 依赖桩没装（`ca-bundle` / `luci-compat` / `luci-lua-runtime`），或包的 `depends` 写错。看 `apk add` 报的 `required by` |
| `check` | `装完缺 <path>` / `配置模板里带了 web_key` | 打包清单漏文件，或配置模板没清空密钥——后者绝不能发 |

本地复现 check：

```sh
# shell / lua / json
sh -n etc/init.d/magpie
for f in usr/bin/magpie usr/sbin/* scripts/*.sh; do sh -n "$f"; done
find . -name '*.lua' -exec luac5.1 -p {} \;
for f in usr/share/rpcd/acl.d/*.json; do python3 -m json.tool "$f" >/dev/null; done

# 出包 + 装
APK_STATIC=/tmp/apts/sbin/apk.static sh scripts/build-apk.sh \
  --arch aarch64_cortex-a53 --version "$(cat VERSION)" --out /tmp/dist
rm -rf /tmp/root && mkdir -p /tmp/root
/tmp/apts/sbin/apk.static --root /tmp/root --initdb --arch aarch64_cortex-a53 \
  --allow-untrusted --force-non-repository add /tmp/dist/*.apk
find /tmp/root -name 'magpie*'
```

## 5. 为什么装包要 `--allow-untrusted`

apk-tools 3（OpenWrt / ImmortalWrt 25.12+）默认只接受**用本机 `/etc/apk/keys/` 里公钥验证过**的包。
我们用 `apk.static mkpkg` 打包，签名段是空的：

- 签名需要一个长期私钥（`abuild` 的 RSA 私钥 + 对应 `.rsa.pub`），私钥进了 CI secrets 就等于
  进了公共仓库的信任链，轮换、泄露、审计都是麻烦；
- 这个包的受众是自己刷机的路由器，不是官方仓库，装的时候本来就手动敲命令；
- 完整性另有保障：Release 里带 `SHA256SUMS`，先校验再装：
  ```sh
  sha256sum -c SHA256SUMS
  apk add --allow-untrusted --force-non-repository magpie-0.1.5856-r0.apk luci-app-magpie-0.1.5856-r0.apk
  ```

`--force-non-repository` 是因为文件不在任何已配置的仓库里，apk 默认会拒。

以后要真签名（比如上自建仓库）：生成密钥对 → 公钥放到设备 `/etc/apk/keys/<name>.rsa.pub` →
`build-apk.sh` 里给 `mkpkg` 加 `--sign-key`/`--sign-keys-dir`，然后装包就不用 `--allow-untrusted` 了。

## 6. 自建镜像

两个环境变量，CI 与设备端各管一段。

| 变量 | 作用域 | 作用 |
| --- | --- | --- |
| `MAGPIE_MANIFEST_URL` | `scripts/fetch-upstream.sh`（CI 的 `resolve`）与 `magpie-fetch`（设备） | 换清单地址。默认 `https://usemagpie.ai/api/latest` |
| `MAGPIE_DL_MIRROR` | `magpie-fetch`（设备） | 给 `https://github.com/...` 开头的下载地址加前缀，走自己的反代 |
| `MAGPIE_ASSET` | `magpie-fetch`（设备） | 换资产名（默认 `magpie-cli-linux-arm64`） |

清单要长这样（字段和官方一致，`fetch-upstream.sh` 只认 `version`、`<asset>` 下的 `sha256`/`size`/`url`）：

```json
{
  "version": "0.1.5856",
  "magpie-cli-linux-arm64": {
    "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
    "size": 93388962,
    "url": "https://mirror.example.com/magpie/v0.1.5856/magpie-cli-linux-arm64"
  }
}
```

CI 侧：仓库 **Settings → Secrets and variables → Actions → Variables** 新建
`MAGPIE_MANIFEST_URL=https://mirror.example.com/magpie/latest.json`。
`build.yml` 的 `resolve` job 用 `${{ vars.MAGPIE_MANIFEST_URL }}` 注入；留空就是官方清单。

设备侧（两种都行）：

```sh
# 一次性
MAGPIE_MANIFEST_URL=https://mirror.example.com/magpie/latest.json \
MAGPIE_DL_MIRROR=https://mirror.example.com/gh \
  magpie-fetch

# 持久化：写进 /etc/profile 或 init 脚本的 env
echo 'export MAGPIE_MANIFEST_URL=https://mirror.example.com/magpie/latest.json' >> /etc/profile
echo 'export MAGPIE_DL_MIRROR=https://mirror.example.com/gh' >> /etc/profile
```

`MAGPIE_DL_MIRROR` 只在地址以 `https://github.com/` 开头时加前缀（结果形如
`https://mirror.example.com/gh/https://github.com/yetone/magpie/releases/download/...`），
所以你的反代要按这个规则转发。清单里给了绝对 `url` 时优先用清单的地址。
直连失败时 `magpie-fetch` 会自动退到 `gh-proxy.com`，显式设了 `MAGPIE_DL_MIRROR` 就用你设的。

## 7. 发布产物

`build-apk.sh` 出的文件名不带架构（`magpie-0.1.5856-r0.apk`、`luci-app-magpie-0.1.5856-r0.apk`），
三个架构一模一样，`download-artifact --merge-multiple` 合并时会互相覆盖。所以 `build` job
在出包后立刻加架构后缀再上传：

```
magpie-0.1.5856-r0.aarch64_cortex-a53.apk
magpie-0.1.5856-r0.aarch64_generic.apk
magpie-0.1.5856-r0.x86_64.apk
luci-app-magpie-0.1.5856-r0.aarch64_cortex-a53.apk
luci-app-magpie-0.1.5856-r0.aarch64_generic.apk
luci-app-magpie-0.1.5856-r0.x86_64.apk
SHA256SUMS
```

apk 的包名（`name` 字段）与文件名无关，改文件名不影响安装。
本地手动出包（3.5 节）按架构分目录，不需要重命名。

校验与安装：

```sh
sha256sum -c SHA256SUMS
apk add --allow-untrusted --force-non-repository \
  magpie-0.1.5856-r0.aarch64_cortex-a53.apk \
  luci-app-magpie-0.1.5856-r0.aarch64_cortex-a53.apk
magpie-fetch --dry-run    # 确认版本与 sha256
magpie-fetch              # 真装
```

## 8. 一次发版的最小检查单

1. `check.yml` 在 `main` 上是绿的（语法、luac、json、apk 安装）。
2. `resolve` 日志里目标版本与上游一致，sha256 是 64 位十六进制。
3. `release` 日志里 `SHA256SUMS` 正好 6 行。
4. Release 页面 6 个 apk + `SHA256SUMS` 都在，notes 里上游说明没超过 2000 字（超了会截断并附链接）。
5. `bump` 之后 `main` 上 `VERSION` = 新版本，`CHANGELOG.md` 顶部有对应条目。
