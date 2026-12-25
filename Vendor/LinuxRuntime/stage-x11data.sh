#!/usr/bin/env bash
set -euo pipefail
: "${CACHE_DIR:?}" "${WORK_DIR:?}" "${STAGE_DIR:?}"

log(){ printf '[x11data] %s\n' "$*" >&2; }
die(){ printf '[x11data] ERROR: %s\n' "$*" >&2; exit 1; }

W="$WORK_DIR/x11data"; rm -rf "$W"; mkdir -p "$W"

deb_of(){ ls "$CACHE_DIR"/"$1"_*.deb 2>/dev/null | head -n1; }

LDEB="$(deb_of libx11-data)"
[ -n "$LDEB" ] || die "libx11-data .deb not in cache (run 'make fetch')"
L="$W/libx11-data"; mkdir -p "$L"
( cd "$L" && ar x "$LDEB" && \
  { tar --zstd -xf data.tar.zst 2>/dev/null || tar -xf data.tar.xz 2>/dev/null || \
    tar -xf data.tar.gz 2>/dev/null || die "cannot extract $LDEB"; } )
[ -d "$L/usr/share/X11/locale" ] || die "usr/share/X11/locale missing in $LDEB"
mkdir -p "$STAGE_DIR/usr/share/X11"
rm -rf "$STAGE_DIR/usr/share/X11/locale"
cp -RL "$L/usr/share/X11/locale" "$STAGE_DIR/usr/share/X11/locale"
[ -f "$L/usr/share/X11/XErrorDB" ] && install -m 0644 "$L/usr/share/X11/XErrorDB" "$STAGE_DIR/usr/share/X11/XErrorDB"
log "staged Xlib locale data ($(find "$STAGE_DIR/usr/share/X11/locale" -type f | wc -l) files)"

MISC="$STAGE_DIR/usr/share/fonts/X11/misc"
if [ -d "$MISC" ]; then
	if command -v mkfontdir >/dev/null 2>&1; then
		mkfontdir "$MISC"
		log "generated misc/fonts.dir ($(head -n1 "$MISC/fonts.dir") fonts)"
	else
		log "WARN: mkfontdir not on host; only the built-in 'fixed' font resolves"
	fi
fi

log "done: $STAGE_DIR"
