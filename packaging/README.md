# Packaging the native app

The rewrite produces one binary, `zig-out/bin/aol`. The release version is
`src/version.zig` (`0.1.0-beta`; the first line is read by packaging and CI).

- `zig build -Drelease=true` — the release binary (Zig 0.18's
  `standardOptimizeOption` preferred mode). Use `-Dcpu=x86_64_v2` for the
  portable Linux x86-64 baseline used by CI.
- `packaging/build-release.sh` — builds, strips, copies the runtime assets
  (fonts, MIME XMLs, icons, the pinned file-manager handler) beside the
  binary and packs `zig-out/release/aol-<version>-<arch>.tar.gz`. If
  `appimagetool` is installed it also writes
  `AffinityOnLinux-<version>-<arch>.AppImage`. Set `AOL_CPU=x86_64_v2` to
  target older x86-64 CPUs; `VERSION=...` overrides `src/version.zig`.
- `packaging/bootstrap.sh` — the curl-pipe bootstrap: fetches the release
  tarball into `~/.local/share/AffinityOnLinux/aol/<arch>`, links
  `~/.local/bin/aol` and runs it. Release tag/version defaults to the latest
  GitHub release; `AOL_VERSION=0.1.0-beta` selects a specific tag.
- `packaging/PKGBUILD` — starter Arch package recipe.
- `.github/workflows/ci.yml` — automatic build+test on pushes/PRs (Ubuntu
  24.04, pinned Zig 0.18 dev toolchain).
- `.github/workflows/release.yml` — manual-only GitHub Actions workflow
  modelled on Event-Horizon-cafe: Actions → Linux release → Run workflow.
  With `release=false` it builds, tests and uploads the tarball + AppImage as
  workflow artifacts; with `release=true` it also creates/reuses the
  `0.1.0-beta` tag and publishes the GitHub Release with
  `aol-0.1.0-beta-x86_64.tar.gz`, the stable `aol-x86_64.tar.gz` bootstrap
  alias and `AffinityOnLinux-0.1.0-beta-x86_64.AppImage`.

Runtime requirements when built from source: the system libraries
`build.zig` links (cairo, pango, pangocairo, gobject, librsvg, fontconfig,
X11, wayland-client, xkbcommon) plus the external tools the engine
orchestrates (`tar`, `curl`, `jq`, `zstd` or `unzstd`, `7z` or `unzip`,
`gpg`/`apt` only on the distro package-manager path). The prefixed Wine build
and the pinned Windows asset downloads are fetched by the app itself.

The legacy Python applications (`AffinityScripts/AffinityLinuxInstaller.py`,
`AffinityManager/`) remain in the tree for reference/deprecation-window
compatibility; the native binary does not import or launch them.

## Cut-over notes (native is authoritative)

- `zig-out/bin/aol` (and the release tarball produced by
  `packaging/build-release.sh`) is the product binary: the native installer,
  manager engine, GUI, CLI and automatic logging (`aol.log`, `wine.log`,
  `winetricks.log` next to the binary).
- The legacy Python applications remain in-tree only for reference and the
  transition window: nothing in the native binary imports, launches or
  depends on them. They can be removed once downstream packaging and the
  release bootstrap have shipped the native tarball for one release cycle.
- The file-manager handler stays the pinned C# `AffinityHandler` executable
  for now (SHA-256 in `src/platform/pins.zig`, fetched from the checkout or
  the release asset); a native rewrite would need the same URL/MIME
  handling contract and is not required for the native cut-over.
- `packaging/build-release.sh` builds the release binary, packs the runtime
  assets and tarball, and builds an AppImage when `appimagetool` is on PATH.
  `packaging/bootstrap.sh` installs and links the tarball; it was verified
  against the local release tarball (`AOL_RELEASE_URL=file://…`).
