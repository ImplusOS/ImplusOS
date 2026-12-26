#!/usr/bin/env bash
set -euo pipefail
: "${CACHE_DIR:?}" "${WORK_DIR:?}" "${STAGE_DIR:?}" "${LOCALE_LOCK:?}" "${LOCKFILE:?}"

log(){ echo "[locale] $*" >&2; }
die(){ echo "[locale] ERROR: $*" >&2; exit 1; }

IFS=$'\t' read -r pkg ver url sha < <(grep -v '^#' "$LOCALE_LOCK")
libc="$(awk -F'\t' '$1=="libc6"{print $2}' "$LOCKFILE")"
[ "$ver" = "$libc" ] || die "$pkg is $ver but libc6 is $libc; update $LOCALE_LOCK"

W="$WORK_DIR/locale"; rm -rf "$W"; mkdir -p "$W"
( cd "$W" && ar x "$CACHE_DIR/${url##*/}" && { tar -xf data.tar.xz 2>/dev/null || tar --zstd -xf data.tar.zst; } ) ||
	die "cannot extract ${url##*/}"
[ -f "$W/usr/lib/locale/C.utf8/LC_CTYPE" ] || die "no C.utf8 locale in $pkg"
mkdir -p "$STAGE_DIR/usr/lib/locale"
rm -rf "$STAGE_DIR/usr/lib/locale/C.utf8"
cp -R "$W/usr/lib/locale/C.utf8" "$STAGE_DIR/usr/lib/locale/C.utf8"
log "staged the C.UTF-8 locale from $pkg $ver"
