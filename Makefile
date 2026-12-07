# openwrt-magpie —— 本地一键出包
#
#   make              出 aarch64_cortex-a53 的包（TR3000 v1 / filogic）
#   make ARCH=x86_64
#   make check        语法 + 出包 + apk 装进临时 root 验证
#   make upstream     看上游最新版本
#
# apk.static 来源见 scripts/build-apk.sh 头部；或 APK_STATIC=... make

VERSION ?= $(shell head -1 VERSION | tr -d ' \r\n')
ARCH ?= aarch64_cortex-a53
OUT ?= dist

export APK_STATIC

.PHONY: all apk upstream check clean

all: apk

apk:
	./scripts/build-apk.sh --arch "$(ARCH)" --version "$(VERSION)" --out "$(OUT)"

upstream:
	./scripts/fetch-upstream.sh

check:
	@echo "== shell 语法"
	@for f in etc/init.d/magpie usr/bin/magpie usr/sbin/* scripts/*.sh; do \
		[ -f "$$f" ] || continue; sh -n "$$f" || exit 1; echo "  ok $$f"; \
	done
	@echo "== lua 语法"
	@for f in $$(find usr/lib/lua -name '*.lua' 2>/dev/null); do \
		luac5.1 -p "$$f" 2>/dev/null || luac -p "$$f" || exit 1; echo "  ok $$f"; \
	done
	@echo "== rpcd ACL JSON"
	@n=0; for f in usr/share/rpcd/acl.d/*.json; do \
		[ -e "$$f" ] || continue; \
		python3 -m json.tool "$$f" >/dev/null || exit 1; \
		n=$$((n+1)); echo "  ok $$f"; \
	done; [ $$n -gt 0 ] || { echo "  !! usr/share/rpcd/acl.d 下没有 json" >&2; exit 1; }
	@echo "== start_service 契约"
	@sh scripts/stub-start.sh >/dev/null && echo "  ok"
	@echo "== 出包"
	@$(MAKE) --no-print-directory apk
	@echo "== 装进临时 root"
	@./scripts/check-install.sh "$(ARCH)" "$(VERSION)" "$(OUT)"

clean:
	rm -rf dist .checkroot
