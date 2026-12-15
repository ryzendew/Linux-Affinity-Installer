# Changes

This branch adds the native Zig installer/manager (`aol`) for the beta release. The Python apps are still in the tree, but the new app path is native Zig. It builds as one binary and keeps the existing installer behavior while replacing the Qt UI with the custom cairo/pango UI.

## Native app and UI

- Native Wayland backend (xdg-toplevel, rounded shell, client-side titlebar drag/resize) with X11 fallback.
- Custom vector UI drawn with cairo, pango and librsvg. No Qt or GTK.
- Pages for Setup, Apps, Installs, Troubleshooting, Activity, Specs, Log, Host and Settings.
- Dialogs for install, switch Wine, renderer selection, GPU picker, DPI scaling, clone, copy settings, backups, snapshots, cleanup, uninstall, Find Installs, Commands and Paste Link.
- One-Click Install wizard with one question per popup.
- Status and log footer with task progress, current step and cancel confirmation.
- Three themes, text size controls, vendored Inter font and Lucide icons.
- Clipboard paste in text fields for Wayland and X11: Ctrl+V, Shift+Insert and middle click.

## Installer engine

- Pinned Wine builds: Wine 12.0-rc1 default, 11.21 fallback, plus the 11.21-r6 and 11.20-r8 pin updates from main.
- Prefix provisioning, Wine download/sha256 verification, archive extraction and prefix setup.
- System dependency install per distro family, WineHQ staging setup on Ubuntu-family distros, and .NET 10 SDK checks.
- winetricks components: .NET 4.8, core fonts, VC++ 2022, MSXML 3/6, Tahoma and Vulkan renderer.
- WinMetadata setup, WinRT facades, ngen/precompile handling and the WebView2 runtime install/configure flow.
- vkd3d-proton 3.1 and DXVK setup, backend switching, OpenCL setup and the OpenCL deadlock guard for older Wine builds.
- Font installation and registry repair.
- Settings seeding and the settings-saving DLL patch.
- AffinityPluginLoader and WineFix install, desktop hook rewrite, and Return Colors patch.
- Desktop entries, MIME types, document associations, file-manager handler and the `affinity://` sign-in handler.
- Canva sign-in callback URL hand-off using the shared launch environment.
- Display scaling/DPI setup, uninstall and Wine version switching flows.
- Custom installers, kept installer discovery and app update flows.

## Manager

- Multi-prefix registry and prefix selection.
- Prefix discovery, cold-start adoption and naming.
- Default menu entry and default prefix handling.
- Process liveness detection and cleanup of leftover Wine processes.
- Full backups, restore points and snapshots.
- Clone, copy settings, rename/move, cleanup and forget.
- Host file/artifact tracking and ownership.
- Commands generation and copy/run/menu actions.
- Per-prefix logs, operation locks and single-instance handling.
- Renderer restore and registry/host state handling.

## Diagnostics and dependency checks

- Added `src/health.zig` with read-only checks for the current prefix:
  - WebView2 runtime
  - .NET 4.8
  - Core fonts and Tahoma
  - VC++ 2022, MSXML 3 and 6
  - WinMetadata and WinRT facades
  - vkd3d-proton and DXVK
  - Renderer setting and GPU backend preference
  - OpenCL setting
  - Plugin loader and WineFix
  - Desktop entry and `affinity://` handler
  - Required and optional host tools
- Setup, Troubleshooting and Specs show live statuses instead of static text and hardcoded `On` badges.
- `aol doctor` prints the same component and system dependency report.
- Checks are logged to `aol.log`.

## Bugs worth calling out

- Fixed sign-in link paste and raised text/prompt buffers from 240/512 bytes to 8192 so long callback URLs are not cut off.
- Fixed the WebView2 installer never finishing by adding the release watcher, bounded setup wait and Edge Update cleanup.
- Fixed duplicate installer windows by searching the full process list and not retrying a launch that already ran for 5 seconds.
- Fixed HTTP download timeouts/truncation by moving the timeout watchdog off the Zig async path.
- Fixed the clipped Troubleshooting rail label and overlapping card buttons by measuring controls and stacking rows when they do not fit.
- Fixed the Ubuntu 24.04 CI build by removing an unused `<GL/glx.h>` include.

## CLI, logging, packaging and CI

- CLI commands: `doctor`, `pins`, `plans`, `task`, `manager`, `verify-pin`, `crypt32`, `fetch` and `gui`.
- Automatic logs beside the binary: `aol.log`, `wine.log`, `winetricks.log`, including UI/task/subprocess/crash output.
- AppImage-only release build that bundles non-core shared libraries.
- `packaging/bootstrap.sh`, `packaging/AppRun`, desktop entry, PKGBUILD and release build script.
- GitHub CI on Ubuntu 24.04 using Zig `0.18.0-dev.1374+ee68fbe0c`.
- Manual release workflow publishing version `0.1.0-beta` with a versioned AppImage and a stable alias.

## Tests

- `zig build test` passes (194 tests).
- `zig build -Drelease=true` and `packaging/build-release.sh` pass, including the AppImage build.
