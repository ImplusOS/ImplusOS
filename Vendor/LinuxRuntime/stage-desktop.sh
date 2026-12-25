#!/usr/bin/env bash
set -euo pipefail
: "${CACHE_DIR:?}" "${WORK_DIR:?}" "${STAGE_DIR:?}"

log(){ printf '[desktopdata] %s\n' "$*" >&2; }

W="$WORK_DIR/desktopdata"; rm -rf "$W"; mkdir -p "$W"

deb_listing(){
	if command -v dpkg-deb >/dev/null 2>&1; then dpkg-deb -c "$1"; return; fi
	local m
	m="$(ar t "$1" | grep '^data\.tar' | head -n1)"
	[ -n "$m" ] || return 1
	( cd "$W" && rm -f "$m" && ar x "$1" "$m" && tar -tf "$m"; rc=$?; rm -f "$m"; exit $rc )
}

entries=0
icons=0

for deb in "$CACHE_DIR"/*.deb; do
	[ -e "$deb" ] || continue
	deb_listing "$deb" > "$W/listing.txt" 2>/dev/null || continue
	if ! grep -qE \
		'(usr/share/applications/.*\.desktop|usr/share/pixmaps/.*\.png|usr/share/icons/hicolor/[^/]+/apps/.*\.png)$' \
		"$W/listing.txt"; then
		continue
	fi

	d="$W/$(basename "$deb" .deb)"
	mkdir -p "$d"
	( cd "$d" && ar x "$deb" && \
	  { tar --zstd -xf data.tar.zst 2>/dev/null || tar -xf data.tar.xz 2>/dev/null || \
	    tar -xf data.tar.gz 2>/dev/null; } ) || { log "WARN: cannot extract $deb"; continue; }

	if [ -d "$d/usr/share/applications" ]; then
		mkdir -p "$STAGE_DIR/usr/share/applications"
		while IFS= read -r f; do
			install -m 0644 "$f" "$STAGE_DIR/usr/share/applications/"
			entries=$((entries+1))
		done < <(find "$d/usr/share/applications" -maxdepth 1 -type f -name '*.desktop')
	fi

	while IFS= read -r f; do
		rel="${f#"$d"/}"
		mkdir -p "$STAGE_DIR/$(dirname "$rel")"
		install -m 0644 "$f" "$STAGE_DIR/$rel"
		icons=$((icons+1))
	done < <(find "$d/usr/share/pixmaps" "$d/usr/share/icons/hicolor" \
		-type f -name '*.png' 2>/dev/null | grep -E '/pixmaps/|/apps/' || true)
done

log "staged $entries desktop entr(y|ies), $icons application icon(s)"
