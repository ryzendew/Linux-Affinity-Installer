#!/bin/sh
# Tiny curl-pipe bootstrap for the native Affinity on Linux AppImage.
#   curl -fsSL https://raw.githubusercontent.com/jfacemyer/Linux-Affinity-Manager/main/packaging/bootstrap.sh | sh
# Environment overrides:
#   AOL_VERSION=0.1.0-beta   release tag/version to fetch
#   AOL_TAG=<tag>            tag when it differs from AOL_VERSION
#   AOL_REPO=<owner>/<repo>  GitHub repository (default jfacemyer/Linux-Affinity-Manager)
#   AOL_RELEASE_URL=<url>    download this AppImage directly (testing/offline)
#   AOL_INSTALL_DIR=...      where to unpack the AppImage (default ~/.local/share/AffinityOnLinux/aol)
set -eu

VERSION="${AOL_VERSION:-latest}"
ARCH="${ARCH:-$(uname -m)}"
REPO="${AOL_REPO:-jfacemyer/Linux-Affinity-Manager}"
BASE="${AOL_INSTALL_DIR:-$HOME/.local/share/AffinityOnLinux/aol}"
BIN_DIR="$HOME/.local/bin"
if [ -z "${AOL_RELEASE_URL:-}" ]; then
    if [ "$VERSION" = "latest" ]; then
        # CI uploads a stable-named copy of the current AppImage alongside the
        # versioned asset so the default bootstrap always gets the latest.
        URL="https://github.com/${REPO}/releases/latest/download/AffinityOnLinux-${ARCH}.AppImage"
    else
        TAG="${AOL_TAG:-$VERSION}"
        URL="https://github.com/${REPO}/releases/download/${TAG}/AffinityOnLinux-${VERSION}-${ARCH}.AppImage"
    fi
else
    URL="$AOL_RELEASE_URL"
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT INT TERM

fetch() {
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL "$1" -o "$2"
    elif command -v wget >/dev/null 2>&1; then
        wget -q -O "$2" "$1"
    else
        echo "curl or wget is required" >&2
        exit 1
    fi
}

echo ">> downloading $URL"
fetch "$URL" "$TMP/aol.AppImage"
mkdir -p "$BASE" "$BIN_DIR"
cp "$TMP/aol.AppImage" "$BASE/aol.AppImage"
chmod +x "$BASE/aol.AppImage"
ln -sf "$BASE/aol.AppImage" "$BIN_DIR/aol"

echo ">> installed AppImage to $BASE/aol.AppImage (linked as $BIN_DIR/aol)"
echo ">> run 'aol' for the GUI, 'aol doctor' for a system scan, 'aol manager list' for prefixes"
if [ "${1:-}" != "" ]; then
    exec "$BIN_DIR/aol" "$@"
fi
