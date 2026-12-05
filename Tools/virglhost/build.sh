#!/bin/sh
# Build the patched virglrenderer that macOS run_* targets put ahead of the
# Homebrew keg (see README.md next to this script).
#
#   Tools/virglhost/build.sh            # fetch (once) + build + install
#   VIRGL_SRC=/path/to/checkout Tools/virglhost/build.sh
#
# Everything land in Build/host/virglrenderer; the keg in /opt/homebrew keeps
# its own copy, so `brew upgrade virglrenderer` is safe and reverting is just
# deleting Build/host.
set -eu

TOOLS_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "$TOOLS_DIR/../.." && pwd)

# Upstream commit the patches in patches/ were generated against. Their
# context lines are vrend_renderer.c at this point, so a newer upstream needs
# the patches rebased -- keep them applying with `git am -3` rather than
# silently building something else.
VIRGL_COMMIT=${VIRGL_COMMIT:-782126cab8f8e5ba972cbe1ee882bafa0e8cee50}
VIRGL_URL=${VIRGL_URL:-https://gitlab.freedesktop.org/virgl/virglrenderer.git}
VIRGL_SRC=${VIRGL_SRC:-$REPO_ROOT/Build/host/virglrenderer-src}
PREFIX=${PREFIX:-$REPO_ROOT/Build/host/virglrenderer}

# libepoxy comes from Homebrew's angle keg: it is the only build on this host
# that dispatches to ANGLE's EGL, which is what `-display cocoa,gl=es` and
# virtio-gpu-gl actually use. Its EGL/GLES headers come from the angle keg.
EPOXY_PREFIX=${EPOXY_PREFIX:-/opt/homebrew/opt/libepoxy-angle}
ANGLE_PREFIX=${ANGLE_PREFIX:-/opt/homebrew/opt/angle}
PKG_CONFIG_PATH="$EPOXY_PREFIX/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
export PKG_CONFIG_PATH
CFLAGS="-I$ANGLE_PREFIX/include -I$EPOXY_PREFIX/include ${CFLAGS:-}"
LDFLAGS="-L$ANGLE_PREFIX/lib ${LDFLAGS:-}"
export CFLAGS LDFLAGS

# ---------------------------------------------------------------- source tree
if [ ! -d "$VIRGL_SRC/.git" ]; then
    echo "==> cloning virglrenderer into $VIRGL_SRC"
    mkdir -p "$(dirname "$VIRGL_SRC")"
    git clone "$VIRGL_URL" "$VIRGL_SRC"
fi

cd "$VIRGL_SRC"
if [ -n "$(git status --porcelain)" ]; then
    echo "error: $VIRGL_SRC has local changes; clean it first" >&2
    exit 1
fi
git fetch --quiet origin || echo "warning: git fetch failed; building from the local checkout"
git checkout --quiet "$VIRGL_COMMIT"
rm -rf build

# The patches are applied to the checkout, not committed, so the next run
# starts from a clean tree again.
for p in "$TOOLS_DIR"/patches/*.patch; do
    echo "==> applying $(basename "$p")"
    git am -3 --quiet "$p"
done

# ------------------------------------------------------------------------ build
# src/gallium/auxiliary/u_format_table.py needs PyYAML; Homebrew's python3 is
# externally managed, so build with a throwaway virtualenv instead of pip
# installing into it.
VENV=${VENV:-$REPO_ROOT/Build/host/virglrenderer-py}
if [ ! -x "$VENV/bin/python3" ]; then
    echo "==> creating $VENV"
    python3 -m venv "$VENV"
fi
"$VENV/bin/pip" install --quiet --disable-pip-version-check pyyaml
PATH="$VENV/bin:$PATH"
export PATH

# venus = false keeps the venus-protocol python dependency (and the vulkan
# headers it needs) out of the build; platforms = egl is the only winsys a
# macOS QEMU uses.
meson setup build \
    --prefix="$PREFIX" \
    --buildtype=plain \
    -Dplatforms=egl \
    -Dvenus=false \
    -Dtests=false
meson compile -C build
meson install -C build

echo
echo "==> installed $PREFIX/lib/libvirglrenderer.1.dylib"
echo "    make run_uefi_cdrom ARCH=arm64 picks it up automatically;"
echo "    remove $PREFIX to fall back to the Homebrew keg."
