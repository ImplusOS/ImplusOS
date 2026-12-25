#!/usr/bin/env bash
set -euo pipefail
: "${WORK_DIR:?}" "${STAGE_DIR:?}"

log(){ printf '[wine] %s\n' "$*" >&2; }
die(){ printf '[wine] ERROR: %s\n' "$*" >&2; exit 1; }

EX="$WORK_DIR/stage-extract"
W="$WORK_DIR/wine"
UNION="$W/union"
rm -rf "$W"
mkdir -p "$UNION"

for pkg in wine wine64 wine64-preloader libwine fonts-wine fonts-liberation; do
	[ -d "$EX/$pkg" ] || die "$pkg is not staged; add it to packages.seed.txt and rerun 'make -C Vendor/LinuxRuntime resolve fetch'"
	cp -a "$EX/$pkg/." "$UNION/"
done

real_file(){
	local f="$1" target
	if [ -L "$f" ]; then
		target="$(readlink "$f")"
		if [[ "$target" == /* ]]; then
			readlink -f "$UNION$target"
		else
			readlink -f "$f"
		fi
	else
		readlink -f "$f"
	fi
}

copy_one(){
	local f="$1" rel real
	rel="${f#"$UNION"/}"
	real="$(real_file "$f" 2>/dev/null || true)"
	[ -n "$real" ] && [ -f "$real" ] || die "cannot resolve Wine runtime file $rel"
	mkdir -p "$STAGE_DIR/$(dirname "$rel")"
	install -m 0755 "$real" "$STAGE_DIR/$rel"
}

copy_tree(){
	local rel="$1" root="$UNION/$1" f
	[ -d "$root" ] || return 0
	while IFS= read -r -d '' f; do
		copy_one "$f"
	done < <(find "$root" \( -type f -o -type l \) -print0)
}

copy_tree usr/lib/wine
copy_tree usr/lib/x86_64-linux-gnu/wine
copy_tree usr/share/wine
copy_tree usr/share/fonts/truetype/wine

if [ -d "$UNION/usr/bin" ]; then
	while IFS= read -r -d '' f; do
		copy_one "$f"
	done < <(find "$UNION/usr/bin" -maxdepth 1 \( -type f -o -type l \) \
		\( -name 'wine*' -o -name 'regedit*' -o -name 'regsvr32*' \
		-o -name 'msiexec*' \) -print0)
fi

for tool in wine wineboot winecfg wineconsole winedbg winefile winepath \
		wineserver regedit regsvr32 msiexec; do
	stable="$STAGE_DIR/usr/bin/${tool}-stable"
	[ -f "$stable" ] || continue
	ln -sf "${tool}-stable" "$STAGE_DIR/usr/bin/$tool"
done

rm -f "$STAGE_DIR/usr/lib/wine/wine64-preloader" \
      "$STAGE_DIR/usr/lib/wine/wine64-preloader.static" \
      "$STAGE_DIR/usr/lib/x86_64-linux-gnu/wine/wine64-preloader"

ZLIB_DLL="$EX/libz-mingw-w64/usr/x86_64-w64-mingw32/lib/zlib1.dll"
[ -f "$ZLIB_DLL" ] || die "libz-mingw-w64 is not staged (user32.dll needs zlib1.dll); add it to packages.seed.txt and rerun 'make -C Vendor/LinuxRuntime resolve fetch'"
ZLIB_OUT="$STAGE_DIR/usr/lib/x86_64-linux-gnu/wine/x86_64-windows/zlib1.dll"
lfanew=$(od -An -t u4 -j 60 -N 4 "$ZLIB_DLL" | tr -d ' ')
[ "$lfanew" -ge 96 ] || die "zlib1.dll: PE header at $lfanew leaves no DOS stub to sign"
install -m 0644 "$ZLIB_DLL" "$ZLIB_OUT"
printf 'Wine builtin DLL\0' | dd of="$ZLIB_OUT" bs=1 seek=64 conv=notrunc status=none

install -m 0644 "$UNION"/usr/share/fonts/truetype/liberation/Liberation*.ttf \
	"$STAGE_DIR/usr/share/wine/fonts/"
WINE_INF="$STAGE_DIR/usr/share/wine/wine.inf"
[ "$(grep -c '^\[Fonts\]$' "$WINE_INF")" -eq 1 ] || die "wine.inf has no single [Fonts] section"
awk '
	function map(to, names,   n, i, a) {
		n = split(names, a, ",")
		for (i = 1; i <= n; i++)
			printf "HKCU,Software\\Wine\\Fonts\\Replacements,\"%s\",2,\"%s\"\n", a[i], to
	}
	{ print }
	$0 == "[Fonts]" {
		map("Liberation Sans", "Arial,Helvetica,Microsoft Sans Serif,Segoe UI,Calibri")
		map("Liberation Serif", "Times New Roman,Cambria")
		map("Liberation Mono", "Courier New,Consolas")
		map("DejaVu Sans", "Verdana")
		map("DejaVu Serif", "Georgia")
		map("Noto Sans CJK JP", "MS UI Gothic,MS PGothic,Meiryo,Meiryo UI,Yu Gothic,Yu Gothic UI")
		map("Noto Sans Mono CJK JP", "MS Gothic")
		map("Noto Serif CJK JP", "MS Mincho,MS PMincho,Yu Mincho")
	}
' "$WINE_INF" > "$W/wine.inf"
install -m 0644 "$W/wine.inf" "$WINE_INF"

if [ -n "${WINE32_LOCK:-}" ] && [ -r "$WINE32_LOCK" ]; then
	W32="$W/i386"
	mkdir -p "$W32"
	while IFS=$'\t' read -r pkg ver url sha; do
		case "$pkg" in ''|\#*) continue ;; esac
		deb="$CACHE_DIR/${url##*/}"
		[ -s "$deb" ] || die "missing $deb for $pkg (make -C Vendor/LinuxRuntime winedata fetches it)"
		( cd "$W32" && ar x "$deb" && { tar -xf data.tar.xz 2>/dev/null || tar --zstd -xf data.tar.zst; } ) ||
			die "cannot extract $deb"
	done < "$WINE32_LOCK"
	SRC32="$W32/usr/lib/i386-linux-gnu/wine/i386-windows"
	[ -f "$SRC32/ntdll.dll" ] || die "the i386 package has no i386-windows/ntdll.dll"
	DST32="$STAGE_DIR/usr/lib/x86_64-linux-gnu/wine/i386-windows"
	rm -rf "$DST32"
	mkdir -p "$DST32"
	cp -R "$SRC32/." "$DST32/"
	ZLIB32="$EX/libz-mingw-w64/usr/i686-w64-mingw32/lib/zlib1.dll"
	[ -f "$ZLIB32" ] || die "libz-mingw-w64 has no i686 zlib1.dll"
	lfanew=$(od -An -t u4 -j 60 -N 4 "$ZLIB32" | tr -d ' ')
	[ "$lfanew" -ge 96 ] || die "i686 zlib1.dll: PE header at $lfanew leaves no DOS stub to sign"
	install -m 0644 "$ZLIB32" "$DST32/zlib1.dll"
	printf 'Wine builtin DLL\0' | dd of="$DST32/zlib1.dll" bs=1 seek=64 conv=notrunc status=none
	log "staged $(ls "$DST32" | wc -l | tr -d ' ') i386 PE modules (WoW64) under $DST32"
else
	log "no WINE32_LOCK: 32-bit Windows programs (WoW64) will not run"
fi

log "staged x86_64 Wine runtime under $STAGE_DIR"
