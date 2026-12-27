#!/usr/bin/env bash
set -euo pipefail
: "${CACHE_DIR:?}" "${WORK_DIR:?}" "${STAGE_DIR:?}" "${CERTS_LOCK:?}"

log(){ echo "[certs] $*" >&2; }
die(){ echo "[certs] ERROR: $*" >&2; exit 1; }

W="$WORK_DIR/certs"; rm -rf "$W"; mkdir -p "$W"
while IFS=$'\t' read -r pkg ver url sha; do
	case "$pkg" in ''|\#*) continue ;; esac
	deb="$CACHE_DIR/${url##*/}"
	[ -s "$deb" ] || die "missing $deb for $pkg (make -C Vendor/LinuxRuntime certdata fetches it)"
	( cd "$W" && ar x "$deb" && { tar -xf data.tar.xz 2>/dev/null || tar --zstd -xf data.tar.zst; } ) ||
		die "cannot extract $deb"
	if [ -n "${LICENSE_DIR:-}" ] && [ -f "$W/usr/share/doc/$pkg/copyright" ]; then
		mkdir -p "$LICENSE_DIR"
		cp -f "$W/usr/share/doc/$pkg/copyright" "$LICENSE_DIR/$pkg.copyright"
	fi
done < "$CERTS_LOCK"

SRC="$W/usr/share/ca-certificates/mozilla"
[ -d "$SRC" ] || die "no usr/share/ca-certificates/mozilla in the package"
OUT="$STAGE_DIR/etc/ssl/certs/ca-certificates.crt"
mkdir -p "${OUT%/*}"
: > "$OUT.part"
n=0
for crt in $(cd "$SRC" && LC_ALL=C ls *.crt); do
	cat "$SRC/$crt" >> "$OUT.part"
	[ -n "$(tail -c1 "$SRC/$crt")" ] && echo >> "$OUT.part"
	n=$((n+1))
done
[ "$n" -gt 0 ] || die "no certificates"
mv "$OUT.part" "$OUT"
log "staged $n CA certificates as $OUT ($(wc -c < "$OUT" | tr -d ' ') bytes)"

for name in services protocols rpc ethertypes; do
	[ -s "$W/etc/$name" ] || die "no etc/$name in netbase"
	cp -f "$W/etc/$name" "$STAGE_DIR/etc/$name"
done
log "staged the names of network services and protocols"
