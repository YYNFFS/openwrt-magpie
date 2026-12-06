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
APK_STATIC ?=

export APK_STATIC

.PHONY: all apk upstream check clean

all: apk

apk:
	./scripts/build-apk.sh --arch $(ARCH) --version $(VERSION) --out $(OUT)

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
	@echo "== 出包"
	@$(MAKE) --no-print-directory apk
	@echo "== 装进临时 root"
	@rm -rf .checkroot && ./scripts/check-install.sh

clean:
	rm -rf dist .checkroot
