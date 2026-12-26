#!/usr/bin/env bash
set -euo pipefail
: "${CACHE_DIR:?}" "${WORK_DIR:?}" "${STAGE_DIR:?}" "${MOZC_LOCK:?}"

log(){ echo "[mozc] $*" >&2; }
die(){ echo "[mozc] ERROR: $*" >&2; exit 1; }

W="$WORK_DIR/mozc"; rm -rf "$W"; mkdir -p "$W"
while IFS=$'\t' read -r pkg ver url sha; do
	case "$pkg" in ''|\#*) continue ;; esac
	deb="$CACHE_DIR/${url##*/}"
	[ -s "$deb" ] || die "missing $deb for $pkg (make -C Vendor/LinuxRuntime mozcdata fetches it)"
	( cd "$W" && ar x "$deb" && { tar -xf data.tar.xz 2>/dev/null || tar --zstd -xf data.tar.zst; } ) ||
		die "cannot extract $deb"
	if [ -n "${LICENSE_DIR:-}" ] && [ -f "$W/usr/share/doc/$pkg/copyright" ]; then
		mkdir -p "$LICENSE_DIR"
		cp -f "$W/usr/share/doc/$pkg/copyright" "$LICENSE_DIR/$pkg.copyright"
	fi
done < "$MOZC_LOCK"

LIBDIR="$STAGE_DIR/usr/lib/x86_64-linux-gnu"
mkdir -p "$STAGE_DIR/usr/bin" "$STAGE_DIR/usr/lib/mozc" "$LIBDIR"
install -m 0755 "$W/usr/bin/mozc_emacs_helper" "$STAGE_DIR/usr/bin/mozc_emacs_helper"
install -m 0755 "$W/usr/lib/mozc/mozc_server" "$STAGE_DIR/usr/lib/mozc/mozc_server"
missing=0
seen=" "
queue="$STAGE_DIR/usr/bin/mozc_emacs_helper $STAGE_DIR/usr/lib/mozc/mozc_server"
while [ -n "$queue" ]; do
	next=""
	for need in $(readelf -d $queue | awk -F'[][]' '/\(NEEDED\)/{print $2}' | sort -u); do
		case "$seen" in *" $need "*) continue ;; esac
		seen="$seen$need "
		[ -e "$STAGE_DIR/lib64/$need" ] && continue
		from="$W/usr/lib/x86_64-linux-gnu/$need"
		if [ ! -e "$LIBDIR/$need" ] && [ -e "$from" ]; then
			install -m 0755 "$(readlink -f "$from")" "$LIBDIR/$need"
		fi
		if [ -e "$LIBDIR/$need" ]; then
			next="$next $LIBDIR/$need"
		else
			log "$need is needed but is in no package"
			missing=$((missing+1))
		fi
	done
	queue="$next"
done
[ "$missing" -eq 0 ] || die "$missing libraries missing"
log "staged mozc_server and mozc_emacs_helper"
