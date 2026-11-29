# Vendor/LinuxRuntime/Makefile
#
# 外来 Linux バイナリ用ランタイム（glibc 動的リンカ + 依存 .so 閉包 + locale）の
# 取得・ステージ。設計は ../../Docs/Others/TODO_glibc_Port.md。
#
# 第三者バイナリは無改変。ロジックは *.sh に置き、この Makefile は薄く保つ。
# トップ Makefile からは `linux_runtime_stage` 経由で -C 委譲されるだけ。

REPO_ROOT := $(abspath ../..)
SELF_DIR  := $(abspath .)

# 閉包解決の起点にする外来 Linux バイナリ群（空白区切り）。
#   - chrome   : Chromium 外来 ABI 検証（TODO_Chromium_LinuxABI.md）
#   - linuxxdoom: Userland/Application/Doom（libGL/libGLEW/libopenal/libfluidsynth を追加で要求）
#   - firefox  : Userland/Application/FireFox。エントリを firefox /
#                firefox-bin の 2 本だけにするのは足りない（それらの
#                DT_NEEDED は libc 系だけ）: 本体の依存は同梱 .so 側に出る。
#                libmozsandbox.so が要る librt.so.1 は、起点が chrome と
#                doom だけだった頃は閉包に一度も出ず、画像に載らず
#                "XPCOMGlueLoad error ... librt.so.1: cannot open shared
#                object file" で Firefox が起動しなかった。同梱の .so 全体を
#                起点として並べて、その DT_NEEDED から辿れるようにする。
CHROME_BIN   ?= $(REPO_ROOT)/Userland/Application/Chromium/Resource/chrome
DOOM_BIN     ?= $(REPO_ROOT)/Userland/Application/Doom/Resource/linuxxdoom-x86_64
FIREFOX_BIN  ?= $(REPO_ROOT)/Userland/Application/FireFox/Resource/firefox
FIREFOX_LIBS := $(shell find $(REPO_ROOT)/Userland/Application/FireFox/Resource \
                     \( -name '*.so' -o -name '*.so.*' \) 2>/dev/null)
FOREIGN_BINS ?= $(CHROME_BIN) $(DOOM_BIN) $(FIREFOX_BIN) $(FIREFOX_LIBS)

# Debian アーカイブのスナップショット（再現性のため日付固定）。
# resolve 実行時に packages.lock の先頭へ実際に使った値が書き込まれる。
DEBIAN_SUITE    ?= trixie
DEBIAN_SNAPSHOT ?= 20250901T000000Z

CACHE_DIR := $(SELF_DIR)/cache
WORK_DIR  := $(SELF_DIR)/.work
LICENSE_DIR := $(SELF_DIR)/LICENSES

LOCKFILE  := $(SELF_DIR)/packages.lock
WINE32_LOCK := $(SELF_DIR)/packages.wine32.lock
CERTS_LOCK  := $(SELF_DIR)/packages.certs.lock
CLOSURE   := $(SELF_DIR)/closure.txt
SEED      := $(SELF_DIR)/packages.seed.txt

# ステージ先（イメージビルドが渡す）。既定は自ツリー内の確認用。
STAGE_DIR ?= $(REPO_ROOT)/Build/x86_64/LinuxRuntime/stage

.PHONY: all resolve fetch stage gtkdata xorgdata fastfetchdata xtermdata x11data alsadata desktopdata winedata certdata locale verify clean help

help:
	@echo "targets: resolve | fetch | stage STAGE_DIR=<d> | gtkdata STAGE_DIR=<d> | xorgdata STAGE_DIR=<d> | fastfetchdata STAGE_DIR=<d> | xtermdata STAGE_DIR=<d> | x11data STAGE_DIR=<d> | alsadata STAGE_DIR=<d> | desktopdata STAGE_DIR=<d> | winedata STAGE_DIR=<d> | locale STAGE_DIR=<d> | verify | clean"
	@echo "vars:    DEBIAN_SUITE=$(DEBIAN_SUITE) DEBIAN_SNAPSHOT=$(DEBIAN_SNAPSHOT)"
	@echo "         FOREIGN_BINS=$(FOREIGN_BINS)"

# stage を既定にはしない（フェッチが要るため）。トップからは stage を明示的に呼ぶ。
all: help

# 閉包を再解決して packages.lock / closure.txt を更新（開発時のみ・ネットワーク必須）
resolve:
	FOREIGN_BINS='$(FOREIGN_BINS)' \
	DEBIAN_SUITE='$(DEBIAN_SUITE)' DEBIAN_SNAPSHOT='$(DEBIAN_SNAPSHOT)' \
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' \
	LOCKFILE='$(LOCKFILE)' CLOSURE='$(CLOSURE)' SEED='$(SEED)' \
	./resolve.sh

# packages.lock の .deb を cache/ へ取得し sha256 照合
fetch: $(LOCKFILE)
	CACHE_DIR='$(CACHE_DIR)' LOCKFILE='$(LOCKFILE)' ./fetch.sh

# cache の .deb を STAGE_DIR へ展開（実体コピー・symlink 解決）
stage: fetch
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' \
	LOCKFILE='$(LOCKFILE)' CLOSURE='$(CLOSURE)' \
	LICENSE_DIR='$(LICENSE_DIR)' STAGE_DIR='$(STAGE_DIR)' ./stage.sh

# GTK3 外来バイナリ用の非 .so データ（gschemas.compiled / フォント / gtk3-demo 実行体）
# を STAGE_DIR へ配置。stage の後に走らせる（.so 閉包が先）。
gtkdata: stage
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' STAGE_DIR='$(STAGE_DIR)' \
	  ./stage-gtkdata.sh

# Doom(方法A) 用の非 .so データ（Xorg 実行体 / xorg モジュール / Mesa DRI /
# xkb / X コアフォント / xorg.conf）を STAGE_DIR へ配置。stage の後に走らせる。
xorgdata: stage
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' STAGE_DIR='$(STAGE_DIR)' \
	  ./stage-xorg.sh

# FastFetch 用の非 .so データ（/usr/bin/fastfetch 実行体 + presets）を
# STAGE_DIR へ配置。stage の後に走らせる（.so 閉包が先）。
fastfetchdata: stage
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' STAGE_DIR='$(STAGE_DIR)' \
	  ./stage-fastfetch.sh

# 端末エミュレータ用の非 .so データ（/usr/bin/xterm 実行体 + app-defaults +
# terminfo）を STAGE_DIR へ配置。stage の後に走らせる（.so 閉包が先）。
xtermdata: stage
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' STAGE_DIR='$(STAGE_DIR)' \
	  ./stage-xterm.sh

# Xlib ロケールデータと misc フォントの fonts.dir。xorgdata の後（misc
# フォントに fonts.dir を作るので）。
x11data: stage xorgdata
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' STAGE_DIR='$(STAGE_DIR)' \
	  ./stage-x11data.sh

# 閉包中の .deb が持つ .desktop とアプリアイコンを STAGE_DIR へ。これが
# 「デスクトップ環境のアプリ一覧」の供給源になる（stage-desktop.sh 冒頭）。
desktopdata: stage
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' STAGE_DIR='$(STAGE_DIR)' \
	  ./stage-desktop.sh

# Wine is not just one ELF: the loader and wineserver live in wine64, while
# the builtin PE DLLs and the Unix-side drivers live in libwine. Keep these
# files out of closure.txt (they are not ELF DT_NEEDED libraries) and stage
# them as a package-owned runtime tree instead.
# The 32-bit PE modules (WoW64) come from a package pinned apart, in
# packages.wine32.lock; fetched here, staged by stage-wine.sh.
winedata: stage
	CACHE_DIR='$(CACHE_DIR)' LOCKFILE='$(WINE32_LOCK)' ./fetch.sh
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' STAGE_DIR='$(STAGE_DIR)' \
	  WINE32_LOCK='$(WINE32_LOCK)' ./stage-wine.sh

# The system CA bundle, /etc/ssl/certs/ca-certificates.crt, from Debian's
# ca-certificates (pinned apart in packages.certs.lock: no ELF links it, so
# the closure never finds it). Wine's crypt32 builds the Windows Root store
# from it; see stage-certs.sh.
certdata: stage
	CACHE_DIR='$(CACHE_DIR)' LOCKFILE='$(CERTS_LOCK)' ./fetch.sh
	CACHE_DIR='$(CACHE_DIR)' WORK_DIR='$(WORK_DIR)' STAGE_DIR='$(STAGE_DIR)' \
	  CERTS_LOCK='$(CERTS_LOCK)' LICENSE_DIR='$(LICENSE_DIR)' ./stage-certs.sh

# alsa-lib の設定（/usr/share/alsa/alsa.conf）を STAGE_DIR へ書き出す。
# libasound.so.2 自体は閉包（stage）に含まれる。
alsadata: stage
	STAGE_DIR='$(STAGE_DIR)' ./stage-alsa.sh

# C.UTF-8 locale-archive を STAGE_DIR/usr/lib/locale に生成
#
# glibc の localedef が必要。macOS の /usr/bin/localedef は BSD 版で
# glibc 形式のアーカイブを書けない（--prefix も無い）ので、glibc 版が
# 無いホストでは警告して飛ばす。その場合ゲストの外来プログラムは C ロケールで動く。
GLIBC_LOCALEDEF := $(shell localedef --help 2>&1 | grep -q -- '--prefix' && echo yes)

locale:
ifneq ($(GLIBC_LOCALEDEF),yes)
	@echo "WARN: glibc localedef not found on host ($$(uname -s)); C.UTF-8 locale-archive NOT staged" >&2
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
