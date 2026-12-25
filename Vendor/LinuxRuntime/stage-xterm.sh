#!/usr/bin/env bash
set -euo pipefail
: "${CACHE_DIR:?}" "${WORK_DIR:?}" "${STAGE_DIR:?}"

log(){ printf '[xterm] %s\n' "$*" >&2; }
die(){ printf '[xterm] ERROR: %s\n' "$*" >&2; exit 1; }

W="$WORK_DIR/xterm"; rm -rf "$W"; mkdir -p "$W"

deb_of(){ ls "$CACHE_DIR"/"$1"_*.deb 2>/dev/null | head -n1; }

extract(){
	local d="$W/$1"
	mkdir -p "$d"
	( cd "$d" && ar x "$2" && \
	  { tar --zstd -xf data.tar.zst 2>/dev/null || tar -xf data.tar.xz 2>/dev/null || \
	    tar -xf data.tar.gz 2>/dev/null || die "cannot extract $2"; } )
	printf '%s' "$d"
}

copy_tree_real(){
	local src="$1" dst="$2" f rel t
	[ -d "$src" ] || return 0
	while IFS= read -r f; do
		rel="${f#"$src"/}"
		mkdir -p "$dst/$(dirname "$rel")"
		if [ -L "$f" ]; then
			t="$(readlink -f "$f" 2>/dev/null || true)"
			[ -n "$t" ] && [ -f "$t" ] && install -m 0644 "$t" "$dst/$rel"
		elif [ -f "$f" ]; then
			install -m 0644 "$f" "$dst/$rel"
		fi
	done < <(find "$src" -mindepth 1 \( -type f -o -type l \))
}

XDEB="$(deb_of xterm)"
[ -n "$XDEB" ] || die "xterm .deb not in cache (run 'make fetch')"
xdir="$(extract xterm "$XDEB")"
[ -f "$xdir/usr/bin/xterm" ] || die "usr/bin/xterm missing in the .deb"
mkdir -p "$STAGE_DIR/usr/bin"
install -m 0755 "$xdir/usr/bin/xterm" "$STAGE_DIR/usr/bin/xterm"
log "staged /usr/bin/xterm ($(wc -c < "$STAGE_DIR/usr/bin/xterm" | tr -d ' ') bytes)"

mkdir -p "$STAGE_DIR/etc/X11/app-defaults" "$STAGE_DIR/usr/share/X11/app-defaults"
for res in XTerm XTerm-color; do
	if [ -f "$xdir/etc/X11/app-defaults/$res" ]; then
		install -m 0644 "$xdir/etc/X11/app-defaults/$res" \
			"$STAGE_DIR/etc/X11/app-defaults/$res"
		install -m 0644 "$xdir/etc/X11/app-defaults/$res" \
			"$STAGE_DIR/usr/share/X11/app-defaults/$res"
	fi
done
log "staged app-defaults: $(ls "$STAGE_DIR/etc/X11/app-defaults" | tr '\n' ' ')"

NDEB="$(deb_of ncurses-base)"
if [ -n "$NDEB" ]; then
	ndir="$(extract ncurses-base "$NDEB")"
	src="$ndir/usr/share/terminfo"
	dst="$STAGE_DIR/usr/share/terminfo"
	n=0
	for entry in x/xterm x/xterm-color x/xterm-256color x/xterm-debian \
	             l/linux v/vt100 v/vt102 v/vt220 d/dumb a/ansi; do
		if [ -f "$src/$entry" ]; then
			mkdir -p "$dst/$(dirname "$entry")"
			install -m 0644 "$src/$entry" "$dst/$entry"
			n=$((n+1))
		fi
	done
	log "staged $n terminfo entries"
else
	log "WARN: ncurses-base not in cache; curses apps inside xterm will fail"
fi

log "done: $STAGE_DIR"
