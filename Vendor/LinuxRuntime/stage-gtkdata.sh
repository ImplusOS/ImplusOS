#!/usr/bin/env bash
set -euo pipefail
: "${CACHE_DIR:?}" "${WORK_DIR:?}" "${STAGE_DIR:?}"

log(){ echo "[gtkdata] $*" >&2; }
die(){ echo "[gtkdata] ERROR: $*" >&2; exit 1; }

W="$WORK_DIR/gtkdata"; rm -rf "$W"; mkdir -p "$W"

deb_of(){ ls "$CACHE_DIR"/"$1"_*.deb 2>/dev/null | head -n1; }

host_runs_linux_x86_64(){ [ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ]; }

extract(){
	local d="$W/$1"
	mkdir -p "$d"
	( cd "$d" && ar x "$2" && \
	  { tar --zstd -xf data.tar.zst 2>/dev/null || tar -xf data.tar.xz 2>/dev/null || \
	    tar -xf data.tar.gz 2>/dev/null || die "cannot extract $2"; } )
	echo -n "$d"
}

EXDEB="$(deb_of gtk-3-examples)"; [ -n "$EXDEB" ] || die "gtk-3-examples deb not in cache"
exdir="$(extract gtk-3-examples "$EXDEB")"
mkdir -p "$STAGE_DIR/usr/bin"
for b in gtk3-demo gtk3-widget-factory gtk3-demo-application gtk3-icon-browser; do
	[ -f "$exdir/usr/bin/$b" ] && install -m 0755 "$exdir/usr/bin/$b" "$STAGE_DIR/usr/bin/$b"
done
if [ -d "$exdir/usr/share" ]; then
	mkdir -p "$STAGE_DIR/usr/share"
	cp -a "$exdir/usr/share/." "$STAGE_DIR/usr/share/"
fi
log "staged $(ls "$STAGE_DIR/usr/bin" | tr '\n' ' ')"

command -v glib-compile-schemas >/dev/null || die "glib-compile-schemas missing on host"
schemas="$STAGE_DIR/usr/share/glib-2.0/schemas"
mkdir -p "$schemas"
for p in libgtk-3-common gsettings-desktop-schemas libglib2.0-0t64 libglib2.0-0; do
	deb="$(deb_of "$p")" || true
	[ -n "${deb:-}" ] || continue
	d="$(extract "$p" "$deb")"
	find "$d" -path '*/glib-2.0/schemas/*.gschema.xml' -exec cp -f {} "$schemas/" \; 2>/dev/null || true
	find "$d" -path '*/glib-2.0/schemas/*.enums.xml'   -exec cp -f {} "$schemas/" \; 2>/dev/null || true
done
n=$(ls "$schemas"/*.xml 2>/dev/null | wc -l)
[ "$n" -gt 0 ] || die "no gschema xml collected"
glib-compile-schemas "$schemas"
[ -f "$schemas/gschemas.compiled" ] || die "gschemas.compiled not produced"
log "compiled $n schema file(s) -> gschemas.compiled"

FDEB="$(deb_of fonts-dejavu-core)"
if [ -n "$FDEB" ]; then
	fdir="$(extract fonts-dejavu-core "$FDEB")"
	dst="$STAGE_DIR/usr/share/fonts/truetype/dejavu"
	mkdir -p "$dst"
	find "$fdir" -name '*.ttf' -exec install -m 0644 {} "$dst/" \;
	log "staged $(ls "$dst" | wc -l) DejaVu ttf"
else
	log "WARN: fonts-dejavu-core not in cache; Pango will have no font"
fi

LDEB="$(deb_of fonts-liberation)"
if [ -n "$LDEB" ]; then
	ldir="$(extract fonts-liberation "$LDEB")"
	dst="$STAGE_DIR/usr/share/fonts/truetype/liberation"
	mkdir -p "$dst"
	find "$ldir" -name 'LiberationMono-*.ttf' -exec install -m 0644 {} "$dst/" \;
	log "staged $(ls "$dst" | wc -l) Liberation Mono ttf"
else
	log "WARN: fonts-liberation not in cache; no fixed-width font"
fi

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
JPDIR="$STAGE_DIR/usr/share/fonts/truetype/notojp"
mkdir -p "$JPDIR"
for font in \
	"$REPO_ROOT/BootManager/Source/Resource/Fonts/NotoSansJP-Regular.ttf" \
	"$REPO_ROOT/Userland/Application/com.ImplusOS.windowmanager/Resource/Fonts/NotoSansJP-Variable.ttf"; do
	if [ -f "$font" ]; then
		install -m 0644 "$font" "$JPDIR/"
		log "staged $(basename "$font") -> usr/share/fonts/truetype/notojp"
	else
		log "WARN: $(basename "$font") not found in tree"
	fi
done
mkdir -p "$STAGE_DIR/etc/fonts"
cat > "$STAGE_DIR/etc/fonts/fonts.conf" <<'XML'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<fontconfig>
  <dir>/usr/share/fonts</dir>
  <cachedir>/tmp/fontconfig</cachedir>
  <match target="pattern"><test name="family"><string>sans-serif</string></test>
    <edit name="family" mode="prepend" binding="strong"><string>DejaVu Sans</string></edit></match>
  <match target="pattern"><test name="family"><string>monospace</string></test>
    <edit name="family" mode="prepend" binding="strong"><string>Liberation Mono</string></edit></match>
  <match target="pattern"><test name="family"><string>serif</string></test>
    <edit name="family" mode="prepend" binding="strong"><string>DejaVu Serif</string></edit></match>
  <match target="pattern"><edit name="family" mode="append" binding="weak"><string>DejaVu Sans</string></edit></match>
  <!-- 日本語テキスト: 最優先で Noto Sans JP を当てる（DejaVu に CJK 無し）。 -->
  <match target="pattern"><test name="lang" qual="any"><string>ja</string></test>
    <edit name="family" mode="prepend" binding="strong"><string>Noto Sans JP</string></edit></match>
  <alias><family>sans-serif</family><prefer><family>Noto Sans JP</family><family>DejaVu Sans</family></prefer></alias>
  <alias><family>serif</family><prefer><family>Noto Sans JP</family><family>DejaVu Serif</family></prefer></alias>
  <alias><family>monospace</family><prefer><family>Liberation Mono</family><family>Noto Sans JP</family></prefer></alias>
  <!-- lang を立てない呼び出しでもフォールバック列に日本語 TTF を並べる。 -->
  <match target="pattern"><edit name="family" mode="append" binding="weak"><string>Noto Sans JP</string></edit></match>
</fontconfig>
XML
log "wrote /etc/fonts/fonts.conf"

PBDEB="$(deb_of libgdk-pixbuf-2.0-0)"
if [ -n "$PBDEB" ]; then
	pbdir="$(extract libgdk-pixbuf-2.0-0 "$PBDEB")"
	pbrel="usr/lib/x86_64-linux-gnu/gdk-pixbuf-2.0"
	if [ -d "$pbdir/$pbrel/2.10.0/loaders" ]; then
		mkdir -p "$STAGE_DIR/$pbrel/2.10.0/loaders"
		cp -a "$pbdir/$pbrel/2.10.0/loaders/." \
		      "$STAGE_DIR/$pbrel/2.10.0/loaders/"
		q="$pbdir/$pbrel/gdk-pixbuf-query-loaders"
		ld="$STAGE_DIR/lib64/ld-linux-x86-64.so.2"
		cache="$STAGE_DIR/$pbrel/2.10.0/loaders.cache"
		if ! host_runs_linux_x86_64; then
			log "WARN: build host is not x86_64 Linux; cannot run gdk-pixbuf-query-loaders, no loaders.cache"
		elif [ -x "$q" ] && [ -x "$ld" ]; then
			GDK_PIXBUF_MODULEDIR="$STAGE_DIR/$pbrel/2.10.0/loaders" \
			"$ld" --library-path "$STAGE_DIR/usr/lib/x86_64-linux-gnu" \
			      "$q" > "$cache.tmp" 2>/dev/null || true
			sed "s|$STAGE_DIR||g" "$cache.tmp" > "$cache"
			rm -f "$cache.tmp"
			n=$(grep -c '^"/usr' "$cache" 2>/dev/null || echo 0)
			[ "$n" -gt 0 ] || die "loaders.cache has no loaders"
			log "gdk-pixbuf: $n loader(s) -> loaders.cache"
		else
			log "WARN: cannot run gdk-pixbuf-query-loaders; no loaders.cache"
		fi
	fi
else
	log "WARN: libgdk-pixbuf-2.0-0 not in cache; no image loaders"
fi

SMIDEB="$(deb_of shared-mime-info)"
if [ -n "$SMIDEB" ]; then
	smidir="$(extract shared-mime-info "$SMIDEB")"
	if [ -d "$smidir/usr/share/mime/packages" ]; then
		mkdir -p "$STAGE_DIR/usr/share/mime/packages"
		cp -a "$smidir/usr/share/mime/packages/." \
		      "$STAGE_DIR/usr/share/mime/packages/"
		umd="$smidir/usr/bin/update-mime-database"
		ld="$STAGE_DIR/lib64/ld-linux-x86-64.so.2"
		if ! host_runs_linux_x86_64; then
			if command -v update-mime-database >/dev/null 2>&1; then
				log "WARN: build host is not x86_64 Linux; mime.cache from the host's update-mime-database"
				update-mime-database "$STAGE_DIR/usr/share/mime" >/dev/null 2>&1 || true
			else
				log "WARN: build host is not x86_64 Linux and has no update-mime-database; no mime.cache"
			fi
		elif [ -x "$umd" ] && [ -x "$ld" ]; then
			"$ld" --library-path "$STAGE_DIR/usr/lib/x86_64-linux-gnu" \
			      "$umd" "$STAGE_DIR/usr/share/mime" >/dev/null 2>&1 || true
		fi
		if host_runs_linux_x86_64 || [ -e "$STAGE_DIR/usr/share/mime/mime.cache" ]; then
			[ -s "$STAGE_DIR/usr/share/mime/mime.cache" ] || \
				die "mime.cache not produced"
			log "mime.cache $(wc -c < "$STAGE_DIR/usr/share/mime/mime.cache" | tr -d ' ') bytes"
		fi
	fi
else
	log "WARN: shared-mime-info not in cache; gdk-pixbuf cannot sniff formats"
fi

ADWDEB="$(deb_of adwaita-icon-theme)"
if [ -n "$ADWDEB" ]; then
	adwdir="$(extract adwaita-icon-theme "$ADWDEB")"
	if [ -d "$adwdir/usr/share/icons" ]; then
		mkdir -p "$STAGE_DIR/usr/share/icons"
		cp -a "$adwdir/usr/share/icons/." "$STAGE_DIR/usr/share/icons/"
		c=$(ls "$STAGE_DIR/usr/share/icons/Adwaita/cursors" 2>/dev/null | wc -l)
		[ "$c" -gt 0 ] || die "no Adwaita cursors staged"
		log "Adwaita: $c cursor(s)"
	fi
else
	log "WARN: adwaita-icon-theme not in cache; GDK will abort on the cursor theme"
fi

log "done: $STAGE_DIR"
