#!/bin/sh
# Build a release tarball (and AppDir if appimagetool is available) for the
# single native aol binary. Run from the repository root:
#   packaging/build-release.sh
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
    VERSION="$(sed -n 's/^[[:space:]]*pub const string = "\([^"]*\)";/\1/p' src/version.zig | head -n 1)"
fi
VERSION="${VERSION:-0.1.0-beta}"
ARCH="${ARCH:-$(uname -m)}"
OUT="zig-out/release/aol-${VERSION}-${ARCH}"

echo "==> building aol (ReleaseFast${AOL_CPU:+, cpu $AOL_CPU})"
# CI sets AOL_CPU=x86_64_v2 so downloaded binaries run on older x86-64 CPUs;
# a local build without it targets the current machine.
if [ -n "${AOL_CPU:-}" ]; then
    "$ZIG" build -Drelease=true -Dcpu="$AOL_CPU"
else
    "$ZIG" build -Drelease=true
fi

rm -rf zig-out/release
mkdir -p "$OUT/bin" "$OUT/share/applications" "$OUT/share/aol"
cp zig-out/bin/aol "$OUT/bin/aol"
strip "$OUT/bin/aol" 2>/dev/null || true
cp packaging/aol.desktop "$OUT/share/applications/aol.desktop"
# Runtime assets the installer reads from the checkout (fonts, mime, icons,
# handler) so a fresh machine works without the git tree.
mkdir -p "$OUT/share/aol/assets/fonts" "$OUT/share/aol/mime" \
         "$OUT/share/aol/icons" "$OUT/share/aol/AffinityHandler"
cp -a assets/fonts/. "$OUT/share/aol/assets/fonts/" 2>/dev/null || true
cp -a mime/. "$OUT/share/aol/mime/" 2>/dev/null || true
cp -a icons/. "$OUT/share/aol/icons/" 2>/dev/null || true
cp -a AffinityHandler/. "$OUT/share/aol/AffinityHandler/" 2>/dev/null || true
mkdir -p "$OUT/share/aol/AffinityScripts" "$OUT/share/aol/Patch"
cp -a AffinityScripts/AffinityUbuntuLauncher.sh "$OUT/share/aol/AffinityScripts/" 2>/dev/null || true
cp -a Patch/. "$OUT/share/aol/Patch/" 2>/dev/null || true
[ -f mscms_shim.c ] && cp mscms_shim.c "$OUT/share/aol/"
[ -f wine-dark-theme.reg ] && cp wine-dark-theme.reg "$OUT/share/aol/"
cp README.md "$OUT/share/aol/README.md" 2>/dev/null || true

# A matching asset layout beside the binary makes the checkout fast path work
# for installed tarballs too.
ln -sfn ../share/aol/assets "$OUT/assets"
ln -sfn ../share/aol/mime "$OUT/mime"
ln -sfn ../share/aol/icons "$OUT/icons"
ln -sfn ../share/aol/AffinityHandler "$OUT/AffinityHandler"
ln -sfn ../share/aol/AffinityScripts "$OUT/AffinityScripts"
ln -sfn ../share/aol/Patch "$OUT/Patch"
[ -f mscms_shim.c ] && ln -sfn ../share/aol/mscms_shim.c "$OUT/mscms_shim.c"

echo "==> packing tarball"
tar -C zig-out/release -czf "zig-out/release/aol-${VERSION}-${ARCH}.tar.gz" "aol-${VERSION}-${ARCH}"
echo "wrote zig-out/release/aol-${VERSION}-${ARCH}.tar.gz"

if command -v appimagetool >/dev/null 2>&1; then
    echo "==> packaging AppImage"
    APPDIR="zig-out/release/AppDir"
    rm -rf "$APPDIR"
    mkdir -p "$APPDIR/usr/bin" "$APPDIR/usr/share/applications" "$APPDIR/usr/share/icons/hicolor/scalable/apps" "$APPDIR/usr/share/aol"
    cp "$OUT/bin/aol" "$APPDIR/usr/bin/aol"
    cp packaging/AppRun "$APPDIR/AppRun"
    chmod +x "$APPDIR/AppRun"
    cp packaging/aol.desktop "$APPDIR/aol.desktop"
    cp packaging/aol.desktop "$APPDIR/usr/share/applications/aol.desktop"
    [ -f icons/Affinity.svg ] && cp icons/Affinity.svg "$APPDIR/usr/share/icons/hicolor/scalable/apps/affinity-on-linux.svg"
    cp -a "$OUT/share/aol/." "$APPDIR/usr/share/aol/"
    ln -sfn share/aol/mime "$APPDIR/usr/mime"
    ln -sfn share/aol/icons "$APPDIR/usr/icons"
    ln -sfn share/aol/AffinityHandler "$APPDIR/usr/AffinityHandler"
    ln -sfn share/aol/AffinityScripts "$APPDIR/usr/AffinityScripts"
    ln -sfn share/aol/Patch "$APPDIR/usr/Patch"
    ln -sfn share/aol/assets "$APPDIR/usr/assets"
    ARCH="$ARCH" appimagetool "$APPDIR" "zig-out/release/AffinityOnLinux-${VERSION}-${ARCH}.AppImage"
    echo "wrote zig-out/release/AffinityOnLinux-${VERSION}-${ARCH}.AppImage"
else
    echo "appimagetool not found — skipping AppImage (install linuxdeploy/appimagetool to enable)"
fi
