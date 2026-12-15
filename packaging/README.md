# Packaging the native app

The rewrite produces one binary, `zig-out/bin/aol`. The release version is
`src/version.zig` (`0.1.0-beta`; the first line is read by packaging and CI).

- `zig build -Drelease=true` — the release binary (Zig 0.18's
  `standardOptimizeOption` preferred mode). Use `-Dcpu=x86_64_v2` for the
  portable Linux x86-64 baseline used by CI.
- `packaging/build-release.sh` — builds the single-file AppImage
  `zig-out/release/AffinityOnLinux-<version>-<arch>.AppImage`. It stages the
  binary, runtime assets (fonts, MIME XMLs, icons, pinned file-manager handler,
  patch sources, launcher script) and **bundles every non-core shared library**
  (cairo, pango, rsvg, glib, fontconfig, X11, Wayland, xkbcommon and their
  transitive deps) into `usr/lib`; glibc, the loader and GL/Vulkan drivers stay
  on the host. Requires `appimagetool` on PATH. Set `AOL_CPU=x86_64_v2` to
  target older x86-64 CPUs; `VERSION=...` overrides `src/version.zig`.
- `packaging/bootstrap.sh` — the curl-pipe bootstrap: downloads the release
  AppImage into `~/.local/share/AffinityOnLinux/aol/aol.AppImage`, links
  `~/.local/bin/aol` and runs it. Release tag/version defaults to the latest
  GitHub release; `AOL_VERSION=0.1.0-beta` selects a specific tag.
- `packaging/PKGBUILD` — starter Arch package recipe.
- `.github/workflows/ci.yml` — automatic build+test on pushes/PRs (Ubuntu
  24.04, pinned Zig 0.18 dev toolchain).
- `.github/workflows/release.yml` — manual-only GitHub Actions workflow
  modelled on Event-Horizon-cafe: Actions → Linux release → Run workflow.
  With `release=false` it builds, tests and uploads the AppImage as a workflow
  artifact; with `release=true` it also creates/reuses the `0.1.0-beta` tag
  and publishes the GitHub Release with
  `AffinityOnLinux-0.1.0-beta-x86_64.AppImage` and the stable
  `AffinityOnLinux-x86_64.AppImage` bootstrap alias. The AppImage build job
  uses Ubuntu 24.04 (the minimum supported distribution) and targets
  x86-64-v2.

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

- `zig-out/bin/aol` (and the single-file AppImage produced by
  `packaging/build-release.sh`) is the product binary: the native installer,
  manager engine, GUI, CLI and automatic logging (`aol.log`, `wine.log`,
  `winetricks.log` next to the binary / AppImage mount).
- The legacy Python applications remain in-tree only for reference and the
  transition window: nothing in the native binary imports, launches or
  depends on them. They can be removed once downstream packaging and the
  release bootstrap have shipped the native AppImage for one release cycle.
- The file-manager handler stays the pinned C# `AffinityHandler` executable
  for now (SHA-256 in `src/platform/pins.zig`, fetched from the checkout or
  the release asset); a native rewrite would need the same URL/MIME
  handling contract and is not required for the native cut-over.
- `packaging/build-release.sh` builds the release binary, stages the runtime
  assets and bundled libraries, and writes the single-file AppImage
  (`AffinityOnLinux-<version>-<arch>.AppImage`) — requires `appimagetool` on
  PATH. `packaging/bootstrap.sh` downloads and installs that AppImage; it was
  verified against the local AppImage (`AOL_RELEASE_URL=file://…`).
