REPO_ROOT := $(abspath ../..)
SELF_DIR  := $(abspath .)

CHROME_BIN   ?= $(REPO_ROOT)/Userland/Application/Chromium/Resource/chrome
DOOM_BIN     ?= $(REPO_ROOT)/Userland/Application/Doom/Resource/linuxxdoom-x86_64
FIREFOX_BIN  ?= $(REPO_ROOT)/Userland/Application/FireFox/Resource/firefox
FIREFOX_LIBS := $(shell find "$(REPO_ROOT)/Userland/Application/FireFox/Resource" \
                     -type f \( -name '*.so' -o -name '*.so.*' \) 2>/dev/null)
FOREIGN_BINS ?= $(CHROME_BIN) $(DOOM_BIN) $(FIREFOX_BIN) $(FIREFOX_LIBS)

DEBIAN_SUITE    ?= trixie
DEBIAN_SNAPSHOT ?= 20250901T000000Z

CACHE_DIR := $(SELF_DIR)/cache
WORK_DIR  := $(SELF_DIR)/.work
LICENSE_DIR := $(SELF_DIR)/LICENSES

LOCKFILE  := $(SELF_DIR)/packages.lock
WINE32_LOCK := $(SELF_DIR)/packages.wine32.lock
CERTS_LOCK  := $(SELF_DIR)/packages.certs.lock
LOCALE_LOCK := $(SELF_DIR)/packages.locale.lock
MOZC_LOCK   := $(SELF_DIR)/packages.mozc.lock
STORAGE_LOCK := $(SELF_DIR)/packages.storage.lock
CLOSURE   := $(SELF_DIR)/closure.txt
SEED      := $(SELF_DIR)/packages.seed.txt

STAGE_DIR ?= $(REPO_ROOT)/Build/x86_64/LinuxRuntime/stage

STAGE_STEPS := stage gtkdata xorgdata fastfetchdata xtermdata x11data alsadata \
	desktopdata winedata certdata mozcdata storagedata locale
STAGE_KEY := CACHE_DIR='$(CACHE_DIR)' STAGE_DIR='$(STAGE_DIR)' ./stage-key.sh

.PHONY: all resolve fetch runtime stage gtkdata xorgdata fastfetchdata xtermdata x11data alsadata desktopdata winedata certdata mozcdata storagedata locale verify clean help

help:
	@echo "targets: resolve | fetch | runtime STAGE_DIR=<d> (all steps below, if needed) | stage STAGE_DIR=<d> | gtkdata STAGE_DIR=<d> | xorgdata STAGE_DIR=<d> | fastfetchdata STAGE_DIR=<d> | xtermdata STAGE_DIR=<d> | x11data STAGE_DIR=<d> | alsadata STAGE_DIR=<d> | desktopdata STAGE_DIR=<d> | winedata STAGE_DIR=<d> | mozcdata STAGE_DIR=<d> | storagedata STAGE_DIR=<d> | locale STAGE_DIR=<d> | verify | clean"
	@echo "vars:    DEBIAN_SUITE=$(DEBIAN_SUITE) DEBIAN_SNAPSHOT=$(DEBIAN_SNAPSHOT)"
	@echo "         FOREIGN_BINS=$(FOREIGN_BINS)"

all: help

resolve:
	FOREIGN_BINS='$(FOREIGN_BINS)' \
	DEBIAN_SUITE='$(DEBIAN_SUITE)' DEBIAN_SNAPSHOT='$(DEBIAN_SNAPSHOT)' \
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' \
	LOCKFILE='$(LOCKFILE)' CLOSURE='$(CLOSURE)' SEED='$(SEED)' \
	./resolve.sh

fetch: $(LOCKFILE)
	CACHE_DIR='$(CACHE_DIR)' LOCKFILE='$(LOCKFILE)' ./fetch.sh

ifneq ($(filter runtime,$(MAKECMDGOALS)),)
STAGE_CURRENT := $(shell [ "$$(cat '$(STAGE_DIR)/.stage-key' 2>/dev/null)" = "$$($(STAGE_KEY))" ] && echo yes)
endif

runtime: $(if $(STAGE_CURRENT),,$(STAGE_STEPS))
ifeq ($(STAGE_CURRENT),yes)
	@echo "[stage] up to date: $(STAGE_DIR)"
else
	@key="$$($(STAGE_KEY))" && echo "$$key" > '$(STAGE_DIR)/.stage-key'
endif

stage: fetch
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' \
	LOCKFILE='$(LOCKFILE)' CLOSURE='$(CLOSURE)' \
	LICENSE_DIR='$(LICENSE_DIR)' STAGE_DIR='$(STAGE_DIR)' ./stage.sh

gtkdata: stage
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' STAGE_DIR='$(STAGE_DIR)' \
	  ./stage-gtkdata.sh

xorgdata: stage
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' STAGE_DIR='$(STAGE_DIR)' \
	  ./stage-xorg.sh

fastfetchdata: stage
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' STAGE_DIR='$(STAGE_DIR)' \
	  ./stage-fastfetch.sh

xtermdata: stage
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' STAGE_DIR='$(STAGE_DIR)' \
	  ./stage-xterm.sh

x11data: stage xorgdata
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' STAGE_DIR='$(STAGE_DIR)' \
	  ./stage-x11data.sh

desktopdata: stage
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' STAGE_DIR='$(STAGE_DIR)' \
	  ./stage-desktop.sh

winedata: stage
	CACHE_DIR='$(CACHE_DIR)' LOCKFILE='$(WINE32_LOCK)' ./fetch.sh
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' STAGE_DIR='$(STAGE_DIR)' \
	  WINE32_LOCK='$(WINE32_LOCK)' ./stage-wine.sh

certdata: stage
	CACHE_DIR='$(CACHE_DIR)' LOCKFILE='$(CERTS_LOCK)' ./fetch.sh
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' STAGE_DIR='$(STAGE_DIR)' \
	  CERTS_LOCK='$(CERTS_LOCK)' LICENSE_DIR='$(LICENSE_DIR)' ./stage-certs.sh

mozcdata: stage
	CACHE_DIR='$(CACHE_DIR)' LOCKFILE='$(MOZC_LOCK)' ./fetch.sh
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' STAGE_DIR='$(STAGE_DIR)' \
	  MOZC_LOCK='$(MOZC_LOCK)' LICENSE_DIR='$(LICENSE_DIR)' ./stage-mozc.sh

storagedata: stage
	CACHE_DIR='$(CACHE_DIR)' LOCKFILE='$(STORAGE_LOCK)' ./fetch.sh
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' STAGE_DIR='$(STAGE_DIR)' \
	  STORAGE_LOCK='$(STORAGE_LOCK)' LICENSE_DIR='$(LICENSE_DIR)' ./stage-storage.sh

alsadata: stage
	STAGE_DIR='$(STAGE_DIR)' ./stage-alsa.sh

GLIBC_LOCALEDEF := $(shell localedef --help 2>&1 | grep -q -- '--prefix' && echo yes)

locale:
ifneq ($(GLIBC_LOCALEDEF),yes)
	CACHE_DIR='$(CACHE_DIR)' LOCKFILE='$(LOCALE_LOCK)' ./fetch.sh
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' STAGE_DIR='$(STAGE_DIR)' \
	  LOCALE_LOCK='$(LOCALE_LOCK)' LOCKFILE='$(LOCKFILE)' ./stage-locale.sh
else
	@mkdir -p '$(STAGE_DIR)/usr/lib/locale'
	localedef -i C -f UTF-8 --no-archive '$(STAGE_DIR)/usr/lib/locale/C.UTF-8' || true
	I18NPATH=/usr/share/i18n localedef -i C -f UTF-8 \
	  --prefix='$(STAGE_DIR)' C.UTF-8
	@echo "locale-archive: $$(ls -l '$(STAGE_DIR)/usr/lib/locale/locale-archive' 2>/dev/null || echo MISSING)"
endif

verify:
	CACHE_DIR='$(CACHE_DIR)' LOCKFILE='$(LOCKFILE)' CLOSURE='$(CLOSURE)' \
	STAGE_DIR='$(STAGE_DIR)' ./fetch.sh --verify-only

clean:
	rm -rf $(CACHE_DIR) $(WORK_DIR) $(STAGE_DIR)

$(LOCKFILE):
	@echo "packages.lock がありません。先に 'make -C Vendor/LinuxRuntime resolve' を実行してください。" >&2
	@exit 1
