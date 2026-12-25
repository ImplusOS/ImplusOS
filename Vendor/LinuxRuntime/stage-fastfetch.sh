#!/usr/bin/env bash
set -euo pipefail
: "${CACHE_DIR:?}" "${WORK_DIR:?}" "${STAGE_DIR:?}"

log(){ printf '[fastfetch] %s\n' "$*" >&2; }
die(){ printf '[fastfetch] ERROR: %s\n' "$*" >&2; exit 1; }

W="$WORK_DIR/fastfetch"; rm -rf "$W"; mkdir -p "$W"

deb_of(){ ls "$CACHE_DIR"/"$1"_*.deb 2>/dev/null | head -n1; }

extract(){
	local d="$W/$1"
	mkdir -p "$d"
	( cd "$d" && ar x "$2" && \
	  { tar --zstd -xf data.tar.zst 2>/dev/null || tar -xf data.tar.xz 2>/dev/null || \
	    tar -xf data.tar.gz 2>/dev/null || die "cannot extract $2"; } )
	printf '%s' "$d"
}

FFDEB="$(deb_of fastfetch)"; [ -n "$FFDEB" ] || die "fastfetch deb not in cache (run 'make fetch')"
ffdir="$(extract fastfetch "$FFDEB")"

[ -f "$ffdir/usr/bin/fastfetch" ] || die "usr/bin/fastfetch not in deb"
mkdir -p "$STAGE_DIR/usr/bin"
install -m 0755 "$ffdir/usr/bin/fastfetch" "$STAGE_DIR/usr/bin/fastfetch"
log "staged /usr/bin/fastfetch ($(wc -c < "$STAGE_DIR/usr/bin/fastfetch" | tr -d ' ') bytes, unmodified)"

if [ -d "$ffdir/usr/share/fastfetch" ]; then
	mkdir -p "$STAGE_DIR/usr/share/fastfetch"
	cp -a "$ffdir/usr/share/fastfetch/." "$STAGE_DIR/usr/share/fastfetch/"
	log "staged $(find "$STAGE_DIR/usr/share/fastfetch" -name '*.jsonc' | wc -l) preset(s)"
fi

log "done: $STAGE_DIR"
