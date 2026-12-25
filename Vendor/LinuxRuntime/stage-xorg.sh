#!/usr/bin/env bash
set -euo pipefail
: "${CACHE_DIR:?}" "${WORK_DIR:?}" "${STAGE_DIR:?}"

log(){ printf '[xorg] %s\n' "$*" >&2; }
die(){ printf '[xorg] ERROR: %s\n' "$*" >&2; exit 1; }

W="$WORK_DIR/xorg"; rm -rf "$W"; mkdir -p "$W"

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
		if [ -L "$f" ]; then
			t="$(readlink -f "$f" 2>/dev/null || true)"
			[ -n "$t" ] && [ -f "$t" ] || continue
			mkdir -p "$dst/$(dirname "$rel")"
			install -m 0644 "$t" "$dst/$rel"
		elif [ -f "$f" ]; then
			mkdir -p "$dst/$(dirname "$rel")"
			install -m 0644 "$f" "$dst/$rel"
		fi
	done < <(find "$src" -type f -o -type l)
}

CORE="$(deb_of xserver-xorg-core)"; [ -n "$CORE" ] || die "xserver-xorg-core deb not in cache"
coredir="$(extract xserver-xorg-core "$CORE")"

mkdir -p "$STAGE_DIR/usr/bin" "$STAGE_DIR/usr/lib/xorg"
xorg_elf=""
for cand in "$coredir/usr/lib/xorg/Xorg" "$coredir/usr/bin/Xorg"; do
	[ -f "$cand" ] || continue
	if [ "$(head -c4 "$cand" | od -An -tx1 | tr -d ' \n')" = "7f454c46" ]; then
		xorg_elf="$cand"; break
	fi
done
[ -n "$xorg_elf" ] || die "no ELF Xorg found in xserver-xorg-core (only wrapper script?)"
install -m 0755 "$xorg_elf" "$STAGE_DIR/usr/bin/Xorg"
install -m 0755 "$xorg_elf" "$STAGE_DIR/usr/lib/xorg/Xorg"
install -m 0755 "$xorg_elf" "$STAGE_DIR/usr/bin/X"

copy_tree_real "$coredir/usr/lib/xorg/modules" "$STAGE_DIR/usr/lib/xorg/modules"
[ -f "$STAGE_DIR/usr/lib/xorg/modules/drivers/modesetting_drv.so" ] \
	|| die "modesetting_drv.so missing (xserver-xorg-core layout changed?)"

EVDEV="$(deb_of xserver-xorg-input-evdev)"
if [ -n "$EVDEV" ]; then
	evdir="$(extract xserver-xorg-input-evdev "$EVDEV")"
	copy_tree_real "$evdir/usr/lib/xorg/modules/input" "$STAGE_DIR/usr/lib/xorg/modules/input"
fi
[ -f "$STAGE_DIR/usr/lib/xorg/modules/input/evdev_drv.so" ] \
	|| log "WARN: evdev_drv.so missing; keyboard/mouse in X will be unavailable"
[ -f "$STAGE_DIR/usr/lib/xorg/modules/extensions/libglx.so" ] \
	|| log "WARN: libglx.so not found; GLX (Doom needs it) will be unavailable"
log "staged Xorg + $(find "$STAGE_DIR/usr/lib/xorg/modules" -name '*.so' | wc -l) modules"

for extra in usr/share/X11/XErrorDB usr/lib/xorg/protocol.txt; do
	[ -f "$coredir/$extra" ] && { mkdir -p "$STAGE_DIR/$(dirname "$extra")"; \
		install -m 0644 "$coredir/$extra" "$STAGE_DIR/$extra"; }
done

DRIDEB="$(deb_of libgl1-mesa-dri)"; [ -n "$DRIDEB" ] || die "libgl1-mesa-dri deb not in cache"
dridir="$(extract libgl1-mesa-dri "$DRIDEB")"
copy_tree_real "$dridir/usr/lib/x86_64-linux-gnu/dri" "$STAGE_DIR/usr/lib/x86_64-linux-gnu/dri"
copy_tree_real "$dridir/usr/lib/x86_64-linux-gnu/gbm" "$STAGE_DIR/usr/lib/x86_64-linux-gnu/gbm"
for want in swrast_dri.so kms_swrast_dri.so; do
	[ -f "$STAGE_DIR/usr/lib/x86_64-linux-gnu/dri/$want" ] \
		|| log "WARN: dri/$want missing; software GL path may not load"
done

if [ -f "$STAGE_DIR/usr/lib/x86_64-linux-gnu/dri/virtio_gpu_dri.so" ]; then
	log "staged Mesa virgl DRI: virtio_gpu_dri.so"
else
	log "WARN: virtio_gpu_dri.so missing; hardware GL will fall back to swrast"
fi

if [ -f "$STAGE_DIR/usr/lib/x86_64-linux-gnu/libdrm.so.2" ]; then
	log "staged libdrm: libdrm.so.2"
else
	log "WARN: libdrm.so.2 missing; Mesa DRM device discovery will fail"
fi
log "staged DRI: $(ls "$STAGE_DIR/usr/lib/x86_64-linux-gnu/dri" 2>/dev/null | tr '\n' ' ')"

EGLDEB="$(deb_of libegl1)"
if [ -n "$EGLDEB" ]; then
	egldir="$(extract libegl1 "$EGLDEB")"
	copy_tree_real "$egldir/usr/lib/x86_64-linux-gnu" "$STAGE_DIR/usr/lib/x86_64-linux-gnu"
fi
EGLMESADEB="$(deb_of libegl-mesa0)"
if [ -n "$EGLMESADEB" ]; then
	eglmesadir="$(extract libegl-mesa0 "$EGLMESADEB")"
	copy_tree_real "$eglmesadir/usr/lib/x86_64-linux-gnu" "$STAGE_DIR/usr/lib/x86_64-linux-gnu"
	copy_tree_real "$eglmesadir/usr/share/glvnd"          "$STAGE_DIR/usr/share/glvnd"
fi
[ -f "$STAGE_DIR/usr/lib/x86_64-linux-gnu/libEGL.so.1" ] \
	|| log "WARN: libEGL.so.1 missing; GLX swrast provider (+iglx) will crash"
[ -f "$STAGE_DIR/usr/lib/x86_64-linux-gnu/libEGL_mesa.so.0" ] \
	|| log "WARN: libEGL_mesa.so.0 missing; glvnd EGL will find no vendor"
[ -f "$STAGE_DIR/usr/share/glvnd/egl_vendor.d/50_mesa.json" ] \
	|| log "WARN: egl_vendor.d/50_mesa.json missing; glvnd EGL vendor discovery fails"
log "staged EGL: $(ls "$STAGE_DIR"/usr/lib/x86_64-linux-gnu/libEGL* 2>/dev/null | xargs -n1 basename 2>/dev/null | tr '\n' ' ')"

GBMDEB="$(deb_of libgbm1)"
if [ -n "$GBMDEB" ]; then
	gbmdir="$(extract libgbm1 "$GBMDEB")"
	copy_tree_real "$gbmdir/usr/lib/x86_64-linux-gnu" "$STAGE_DIR/usr/lib/x86_64-linux-gnu"
	copy_tree_real "$gbmdir/usr/lib/x86_64-linux-gnu/gbm" "$STAGE_DIR/usr/lib/x86_64-linux-gnu/gbm"
fi
[ -f "$STAGE_DIR/usr/lib/x86_64-linux-gnu/libgbm.so.1" ] \
	|| log "WARN: libgbm.so.1 missing; glamor EGL display creation will fail"
[ -f "$STAGE_DIR/usr/lib/x86_64-linux-gnu/gbm/dri_gbm.so" ] \
	|| log "WARN: gbm/dri_gbm.so missing; gbm_create_device() will fail"
if [ -f "$STAGE_DIR/usr/lib/x86_64-linux-gnu/gbm/dri_gbm.so" ] \
   && [ ! -e "$STAGE_DIR/usr/lib/x86_64-linux-gnu/gbm/gbm_dri.so" ]; then
	ln -sf dri_gbm.so "$STAGE_DIR/usr/lib/x86_64-linux-gnu/gbm/gbm_dri.so"
fi
log "staged GBM: $(ls "$STAGE_DIR"/usr/lib/x86_64-linux-gnu/libgbm* 2>/dev/null | xargs -n1 basename 2>/dev/null | tr '\n' ' ') gbm_backend=$(ls "$STAGE_DIR"/usr/lib/x86_64-linux-gnu/gbm/ 2>/dev/null | tr '\n' ' ')"

GLXMESADEB="$(deb_of libglx-mesa0)"
if [ -n "$GLXMESADEB" ]; then
	glxmesadir="$(extract libglx-mesa0 "$GLXMESADEB")"
	copy_tree_real "$glxmesadir/usr/lib/x86_64-linux-gnu" "$STAGE_DIR/usr/lib/x86_64-linux-gnu"
fi
[ -f "$STAGE_DIR/usr/lib/x86_64-linux-gnu/libGLX_mesa.so.0" ] \
	|| log "WARN: libGLX_mesa.so.0 missing; glvnd will have no GLX vendor and glXCreateContext() returns NULL"
log "staged GLX vendor: $(ls "$STAGE_DIR"/usr/lib/x86_64-linux-gnu/libGLX_mesa* 2>/dev/null | xargs -n1 basename 2>/dev/null | tr '\n' ' ')"

XKB="$(deb_of xkb-data)"; [ -n "$XKB" ] || die "xkb-data deb not in cache"
xkbdir="$(extract xkb-data "$XKB")"
copy_tree_real "$xkbdir/usr/share/X11/xkb" "$STAGE_DIR/usr/share/X11/xkb"

XKBU="$(deb_of x11-xkb-utils)"
if [ -n "$XKBU" ]; then
	xkbudir="$(extract x11-xkb-utils "$XKBU")"
	for b in xkbcomp; do
		[ -f "$xkbudir/usr/bin/$b" ] && install -m 0755 "$xkbudir/usr/bin/$b" "$STAGE_DIR/usr/bin/$b"
	done
fi
[ -f "$STAGE_DIR/usr/bin/xkbcomp" ] || log "WARN: xkbcomp missing; Xorg will fail XKB compile"
log "staged xkb-data + xkbcomp"

for p in xfonts-base xfonts-encodings fonts-dejavu-core fonts-noto-cjk; do
	d="$(deb_of "$p")" || true
	[ -n "${d:-}" ] || { log "WARN: $p not in cache"; continue; }
	fdir="$(extract "$p" "$d")"
	copy_tree_real "$fdir/usr/share/fonts" "$STAGE_DIR/usr/share/fonts"
done
log "staged fonts: $(find "$STAGE_DIR/usr/share/fonts" -maxdepth 2 -type d 2>/dev/null | tr '\n' ' ')"

mkdir -p "$STAGE_DIR/etc/X11"
cat > "$STAGE_DIR/etc/X11/xorg.conf" <<'CONF'

Section "ServerFlags"
    Option "AutoAddDevices" "false"
    Option "AutoAddGPU"     "false"
    Option "DontVTSwitch"   "true"
    Option "DontZap"        "false"
EndSection

Section "Module"
    Load "glx"
EndSection


Section "Device"
    Identifier  "kms0"
    Driver      "modesetting"
    Option      "kmsdev"           "/dev/dri/card0"
    Option      "ShadowFB"         "false"
    Option      "Atomic"           "true"
    Option      "AccelMethod"      "glamor"
    Option      "PageFlip"         "true"
EndSection

Section "Device"
    Identifier  "kms1"
    Driver      "modesetting"
    Option      "kmsdev"           "/dev/dri/card9"
    Option      "ShadowFB"         "false"
    Option      "Atomic"           "true"
    Option      "AccelMethod"      "glamor"
    Option      "PageFlip"         "true"
EndSection

Section "Monitor"
    Identifier "mon0"
    Option     "DPMS" "false"
EndSection

Section "Screen"
    Identifier "scr0"
    Device     "kms0"
    GPUDevice  "kms1"
    Monitor    "mon0"
    DefaultDepth 24
    SubSection "Display"
        Depth   24
        Modes   "1024x768" "800x600" "640x480"
    EndSubSection
EndSection

Section "ServerLayout"
    Identifier "layout0"
    Screen     "scr0"
EndSection
CONF
log "wrote /etc/X11/xorg.conf (glamor + DRI3)"

log "done: $STAGE_DIR"
