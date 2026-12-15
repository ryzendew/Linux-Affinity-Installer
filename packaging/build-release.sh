#!/bin/sh
# Build the single-file AppImage release of the native aol installer/manager.
# Run from the repository root:
#   packaging/build-release.sh
#
# Environment:
#   VERSION=...       override src/version.zig (default: read src/version.zig)
#   ARCH=...          override uname -m
#   AOL_CPU=x86_64_v2 target older x86-64 CPUs (CI sets this for portability)
#   ZIG=...           Zig executable (default: local cache then PATH)
#
# Requires appimagetool on PATH. CI installs it from the AppImage continuous
# release; locally the AppImage can be run with --appimage-extract or mounted.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

ZIG="${ZIG:-$HOME/.cache/event-horizon/zig-0.18.0/zig}"
if [ ! -x "$ZIG" ]; then
    ZIG="$(command -v zig || true)"
fi
if [ -z "${ZIG:-}" ] || [ ! -x "$ZIG" ]; then
    echo "zig not found; set ZIG=/path/to/zig" >&2
    exit 1
fi

if [ -z "${VERSION:-}" ]; then
    VERSION="$(sed -n 's/^[[:space:]]*pub const string = "\\([^"]*\\)";/\\1/p' src/version.zig | head -n 1)"
fi
VERSION="${VERSION:-0.1.0-beta}"
ARCH="${ARCH:-$(uname -m)}"

if ! command -v appimagetool >/dev/null 2>&1; then
    echo "appimagetool not found — install it to build the release AppImage:" >&2
    echo "  https://github.com/AppImage/appimagetool/releases/download/continuous/appimagetool-x86_64.AppImage" >&2
    exit 1
fi

echo "==> building aol $VERSION (ReleaseFast${AOL_CPU:+, cpu $AOL_CPU})"
# CI sets AOL_CPU=x86_64_v2 so downloaded binaries run on older x86-64 CPUs;
# a local build without it targets the current machine.
if [ -n "${AOL_CPU:-}" ]; then
    "$ZIG" build -Drelease=true -Dcpu="$AOL_CPU"
else
    "$ZIG" build -Drelease=true
fi

echo "==> staging AppDir"
rm -rf zig-out/release
APPDIR="zig-out/release/AppDir"
mkdir -p "$APPDIR/usr/bin" "$APPDIR/usr/lib" \
         "$APPDIR/usr/share/applications" \
         "$APPDIR/usr/share/icons/hicolor/scalable/apps" \
         "$APPDIR/usr/share/aol/assets/fonts" \
         "$APPDIR/usr/share/aol/mime" \
         "$APPDIR/usr/share/aol/icons" \
         "$APPDIR/usr/share/aol/AffinityHandler" \
         "$APPDIR/usr/share/aol/AffinityScripts" \
         "$APPDIR/usr/share/aol/Patch"

cp zig-out/bin/aol "$APPDIR/usr/bin/aol"
strip "$APPDIR/usr/bin/aol" 2>/dev/null || true
cp packaging/AppRun "$APPDIR/AppRun"
chmod +x "$APPDIR/AppRun"
cp packaging/aol.desktop "$APPDIR/aol.desktop"
cp packaging/aol.desktop "$APPDIR/usr/share/applications/aol.desktop"
[ -f icons/Affinity.svg ] && cp icons/Affinity.svg "$APPDIR/usr/share/icons/hicolor/scalable/apps/affinity-on-linux.svg"
if [ -f icons/Affinity.png ]; then
    cp icons/Affinity.png "$APPDIR/affinity-on-linux.png"
    mkdir -p "$APPDIR/usr/share/icons/hicolor/512x512/apps"
    cp icons/Affinity.png "$APPDIR/usr/share/icons/hicolor/512x512/apps/affinity-on-linux.png"
fi

# Runtime assets the installer reads from the checkout (fonts, mime, icons,
# handler, patch sources, launcher script) so a fresh machine has no git tree.
cp -a assets/fonts/. "$APPDIR/usr/share/aol/assets/fonts/" 2>/dev/null || true
cp -a mime/. "$APPDIR/usr/share/aol/mime/" 2>/dev/null || true
cp -a icons/. "$APPDIR/usr/share/aol/icons/" 2>/dev/null || true
cp -a AffinityHandler/. "$APPDIR/usr/share/aol/AffinityHandler/" 2>/dev/null || true
cp -a AffinityScripts/AffinityUbuntuLauncher.sh "$APPDIR/usr/share/aol/AffinityScripts/" 2>/dev/null || true
cp -a Patch/. "$APPDIR/usr/share/aol/Patch/" 2>/dev/null || true
[ -f mscms_shim.c ] && cp mscms_shim.c "$APPDIR/usr/share/aol/"
cp -a wine-dark-theme.reg "$APPDIR/usr/share/aol/" 2>/dev/null || true
cp README.md "$APPDIR/usr/share/aol/README.md" 2>/dev/null || true

# Asset lookup walks up from usr/bin/aol and checks <dir>/share/aol or the
# markers below; keep the same layout as the old release tarball.
ln -sfn share/aol/mime "$APPDIR/usr/mime"
ln -sfn share/aol/icons "$APPDIR/usr/icons"
ln -sfn share/aol/AffinityHandler "$APPDIR/usr/AffinityHandler"
ln -sfn share/aol/AffinityScripts "$APPDIR/usr/AffinityScripts"
ln -sfn share/aol/Patch "$APPDIR/usr/Patch"
ln -sfn share/aol/assets "$APPDIR/usr/assets"
[ -f mscms_shim.c ] && ln -sfn share/aol/mscms_shim.c "$APPDIR/usr/mscms_shim.c"

# Bundle every non-core shared library the binary links (recursively via ldd)
# so the AppImage does not depend on a distro's cairo/pango/rsvg/glib/xkbcommon
# versions. glibc itself, the loader, and graphics drivers must stay from the
# host: bundling them breaks GL/Mesa/Vulkan drivers and the dynamic loader.
echo "==> bundling runtime libraries"
LC_ALL=C ldd "$APPDIR/usr/bin/aol" | awk '{ for (i = 1; i <= NF; i++) if (substr($i, 1, 1) == "/") print $i }' | sort -u | while IFS= read -r lib; do
    [ -f "$lib" ] || continue
    base="$(basename "$lib")"
    case "$base" in
        libc.so.*|ld-linux*|libm.so.*|libdl.so.*|libpthread.so.*|librt.so.*|libresolv.so.*|libutil.so.*|libnsl.so.*|libanl.so.*|libmvec.so.*|libGL.so.*|libEGL.so.*|libGLX.so.*|libGLdispatch.so.*|libOpenGL.so.*|libdrm.so.*|libgbm.so.*|libvulkan.so.*|libnvidia*|libcuda*|libdefault.so*) continue ;;
    esac
    if [ ! -e "$APPDIR/usr/lib/$base" ]; then
        cp -L "$lib" "$APPDIR/usr/lib/$base"
        chmod 0644 "$APPDIR/usr/lib/$base"
    fi
done

echo "==> packaging AppImage"
APPIMAGE_OUT="zig-out/release/AffinityOnLinux-${VERSION}-${ARCH}.AppImage"
ARCH="$ARCH" appimagetool "$APPDIR" "$APPIMAGE_OUT"
chmod +x "$APPIMAGE_OUT"
echo "wrote $APPIMAGE_OUT"
