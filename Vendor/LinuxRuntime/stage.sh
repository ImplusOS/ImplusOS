#!/usr/bin/env bash
set -euo pipefail
: "${CACHE_DIR:?}" "${WORK_DIR:?}" "${LOCKFILE:?}" "${CLOSURE:?}" "${LICENSE_DIR:?}" "${STAGE_DIR:?}"

log(){ printf '[stage] %s\n' "$*" >&2; }
die(){ printf '[stage] ERROR: %s\n' "$*" >&2; exit 1; }

[ -r "$LOCKFILE" ] || die "no lockfile (run 'make resolve')"
[ -r "$CLOSURE" ]  || die "no closure.txt (run 'make resolve')"

EX="$WORK_DIR/stage-extract"; rm -rf "$EX"; mkdir -p "$EX"
mkdir -p "$STAGE_DIR/lib64" "$STAGE_DIR/usr/lib/x86_64-linux-gnu" \
         "$STAGE_DIR/usr/lib/locale" "$LICENSE_DIR"

while IFS=$'\t' read -r pkg ver url sha; do
	case "$pkg" in ''|\#*) continue ;; esac
	deb="$CACHE_DIR/${url##*/}"
	[ -s "$deb" ] || die "missing .deb for $pkg (run 'make fetch')"
	d="$EX/$pkg"; mkdir -p "$d"
	( cd "$d" && ar x "$deb" && \
	  { tar --zstd -xf data.tar.zst 2>/dev/null || tar -xf data.tar.xz 2>/dev/null || \
	    tar -xf data.tar.gz 2>/dev/null || die "cannot extract data.tar for $pkg"; } )
	cp_src="$(find "$d/usr/share/doc" -maxdepth 2 -name copyright 2>/dev/null | head -n1 || true)"
	[ -n "$cp_src" ] && cp -f "$cp_src" "$LICENSE_DIR/${pkg}.copyright" || log "no copyright in $pkg"
done < "$LOCKFILE"

dash="$EX/dash/usr/bin/dash"
[ -f "$dash" ] || die "dash binary missing from extracted dash package"
dash_type="$(readelf -h "$dash" | awk '/Type:/{print $2}')"
[ "$dash_type" = DYN ] || die "dash must be a PIE (ET_DYN) executable"
mkdir -p "$STAGE_DIR/usr/bin"
install -m 0755 "$dash" "$STAGE_DIR/usr/bin/dash"

find_real(){
	local want="$1" f
	while IFS= read -r f; do
		if [ -L "$f" ]; then
			local t; t="$(readlink -f "$f" 2>/dev/null || true)"
			[ -n "$t" ] && [ -e "$t" ] && { printf '%s' "$t"; return 0; }
		elif [ -f "$f" ]; then
			printf '%s' "$f"; return 0
		fi
	done < <(find "$EX" -name "$want" 2>/dev/null)
	return 1
}

placed=0 missing=0
while IFS=$'\t' read -r soname pkg sp; do
	case "$soname" in ''|\#*) continue ;; esac
	real="$(find_real "$soname" || true)"
	if [ -z "$real" ]; then
		log "NOT FOUND in extracted debs: $soname (pkg $pkg)"
		missing=$((missing+1)); continue
	fi
	dst="$STAGE_DIR$sp"
	mkdir -p "$(dirname "$dst")"
	install -m 0755 "$real" "$dst"
	placed=$((placed+1))
	realsoname="$(readelf -d "$real" 2>/dev/null | awk -F'[][]' '/\(SONAME\)/{print $2}')"
	if [ -n "$realsoname" ] && [ "$realsoname" != "$soname" ]; then
		alt="$(dirname "$dst")/$realsoname"
		[ -e "$alt" ] || install -m 0755 "$real" "$alt"
	fi
done < "$CLOSURE"

if [ ! -e "$STAGE_DIR/lib64/ld-linux-x86-64.so.2" ]; then
	real="$(find_real ld-linux-x86-64.so.2 || true)"
	[ -n "$real" ] && install -m 0755 "$real" "$STAGE_DIR/lib64/ld-linux-x86-64.so.2" \
	              || log "ld-linux-x86-64.so.2 not found (libc6 deb missing?)"
fi

DLOPEN_SONAMES="libsoftokn3.so libfreeblpriv3.so libfreebl3.so libnssckbi.so libxkbcommon-x11.so.0 libnotify.so.4"
for soname in $DLOPEN_SONAMES; do
	real="$(find_real "$soname" || true)"
	if [ -z "$real" ]; then
		log "NOT FOUND in extracted debs: $soname (dlopen)"
		missing=$((missing+1)); continue
	fi
	install -m 0755 "$real" "$STAGE_DIR/usr/lib/x86_64-linux-gnu/$soname"
	placed=$((placed+1))
done

log "placed=$placed missing=$missing"
[ -e "$STAGE_DIR/lib64/ld-linux-x86-64.so.2" ] || { log "FATAL: no dynamic linker staged"; missing=$((missing+1)); }
[ "$missing" -eq 0 ] || die "$missing soname(s) could not be staged"
log "stage complete: $STAGE_DIR"
