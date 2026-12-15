//! Desktop integration (§2.10/Phase 4): menu entries, the file-manager
//! handler, document types, and the affinity:// URL handler that completes
//! the Canva sign-in. Ports of `create_desktop_entry` /
//! `install_file_manager_handler` / `register_document_types` /
//! `create_affinity_url_handler` / `repair_affinity_url_protocol_command` /
//! `get_desktop_launch_env_parts` / `_set_default_url_handler` and friends
//! (AffinityLinuxInstaller.py). Uninstall's desktop teardown lives here too
//! when it comes (§4).
//!
//! The launch env on the Exec line is `env WINEPREFIX=<prefix>` plus the
//! GPU/backend vars — get_gpu_env_vars, the Vulkan runtime vars (DXVK_/
//! VKD3D_ constants, with the Wayland-only VKD3D bits), and
//! get_vulkan_device_select_env. `switcherooctl` wraps the whole line for a
//! selected NVIDIA GPU (`get_gpu_launch_prefix`).
//!
//! Assets are taken from the checkout when it sits beside the binary and
//! downloaded from the source branch otherwise, like the Python's
//! script_dir() fast path; the binary living in <root>/zig-out/bin makes
//! the checkout the two-levels-up directory.

const std = @import("std");
const task_mod = @import("../core/task.zig");
const provision = @import("../wine/provision.zig");
const winetricks = @import("../wine/winetricks.zig");
const paths = @import("../platform/paths.zig");
const fetch = @import("../net/fetch.zig");
const pins = @import("../platform/pins.zig");
const gpucfg = @import("gpucfg.zig");
const winmeta = @import("winmeta.zig");
const log = @import("../core/applog.zig");
const snapshot_mod = @import("snapshot.zig");

const RunCtx = provision.RunCtx;
const Task = task_mod.Task;
const Io = std.Io;

const assets = @import("desktop/assets.zig");
pub const lowerShort = assets.lowerShort;
pub const checkout_hint = assets.checkout_hint;
pub const app_icon_urls = assets.app_icon_urls;
pub const rcOf = assets.rcOf;
pub const homeDir = assets.homeDir;
pub const checkoutRoot = assets.checkoutRoot;
pub const fetchAsset = assets.fetchAsset;
pub const fetchProgress = assets.fetchProgress;
pub const installAppIcons = assets.installAppIcons;
pub const install_icons = assets.install_icons;
pub const vulkanRuntimeEnvVars = assets.vulkanRuntimeEnvVars;
pub const rendererSetting = assets.rendererSetting;
pub const desktopLaunchEnvParts = assets.desktopLaunchEnvParts;
pub const appendEnvAssignment = assets.appendEnvAssignment;
pub const appByShort = assets.appByShort;
const mime = @import("desktop/mime.zig");
pub const url_handler_file = mime.url_handler_file;
pub const registerDocumentTypes = mime.registerDocumentTypes;
pub const defaultUrlHandler = mime.defaultUrlHandler;
pub const mimeappsDefault = mime.mimeappsDefault;
pub const writeMimeappsDefault = mime.writeMimeappsDefault;
const entry = @import("desktop/entry.zig");
pub const apps = assets.apps;
pub const updateExistingDesktopEntries = entry.updateExistingDesktopEntries;
pub const AppInfo = entry.AppInfo;
pub const handlerUsable = entry.handlerUsable;
pub const createDesktopEntry = entry.createDesktopEntry;
pub const createAffinityUrlHandler = entry.createAffinityUrlHandler;
pub const urlHandlerExec = entry.urlHandlerExec;
pub const removeAffinityUrlHandler = entry.removeAffinityUrlHandler;
pub const entryServesThisPrefix = entry.entryServesThisPrefix;
pub const affinityExecLine = entry.affinityExecLine;
pub const patchAffinityDesktopForHook = entry.patchAffinityDesktopForHook;
pub const repairUrlProtocolCommand = entry.repairUrlProtocolCommand;
pub const installFileManagerHandler = entry.installFileManagerHandler;
pub const snapshotApplies = entry.snapshotApplies;
pub const desktopStepFn = entry.desktopStepFn;
pub const extractAffinityCallbackUrl = entry.extractAffinityCallbackUrl;
pub const percentDecode = entry.percentDecode;
pub const injectCallbackStep = entry.injectCallbackStep;
pub const canvaHandlerStepFn = entry.canvaHandlerStepFn;
pub const registerTypesStepFn = entry.registerTypesStepFn;


// --------------------------------------------------- apps and constants --




/// HOME out of the run context's environment block.
/// `<root>/zig-out/bin/aol` → the repository root. The binary is only "the
/// checkout" when that root has the asset directories this module pulls from.
/// Fetch a small text/binary asset: from the checkout when present, else the
/// pinned source branch. Writes to `dest` atomically (part file + rename).
// ------------------------------------------------------------ app icons --

/// The four application icons into ~/.local/share/icons (§ install flow).
/// Already-present icons are kept, like the Python's list loop.
// ------------------------------------------------------- launch env vars --


/// `get_vulkan_runtime_env_vars` — the DXVK_/VKD3D_ constants every launch
/// carries once the renderer setting is "vulkan", plus the Wayland extras
/// (XDG_SESSION_TYPE from the environment block, like the Python's os.environ).
/// The WASM of the renderer setting read from the reg files (`get_renderer_setting`).
/// `get_desktop_launch_env_parts` — everything after `env WINEPREFIX=…` on
/// an Exec line. Each value is either plain or, when it contains whitespace,
/// double-quoted (the Python quotes only the value — args are space-joined
/// where a quoted value survives; a whole arg with spaces needs the quotes).
// ----------------------------------------------------- desktop entries ---

/// `wine_resolves_winrt_namespaces` + handler presence — the conditions for
/// %F and the document associations on an entry.
/// `create_desktop_entry` for one app.
/// `x-wine-extension` MIME definitions + associations
/// (`register_document_types`). The checkout's `mime/` xml files first,
/// the source branch when piped.
// ------------------------------------------------- affinity:// handler ---

/// `get_default_url_handler("affinity")` — xdg-mime first, mimeapps.list fallback.
/// The [Default Applications] entry for x-scheme-handler/affinity.
/// `_write_mimeapps_default` — put `desktop_name` first in the
/// x-scheme-handler/affinity entry (or drop `remove` from it), keeping the
/// rest of the file, atomically.
/// `create_affinity_url_handler`: the desktop handler the browser hands the
/// Canva sign-in callback to. Registered only on a supported Wine build with
/// WinMetadata and the WinRT facades in place — on anything less a running
/// Affinity would crash when the URL arrives.
/// `_affinity_url_handler_exec`: Affinity.desktop's Exec= when it ends in an
/// Affinity/AffinityHook .exe argument, else a built equivalent.
/// `remove_affinity_url_handler` — only one that serves this prefix.
/// `_entry_serves_this_prefix`: does the .desktop file's Exec= launch this
/// prefix? False when unreadable.
/// `_build_affinity_exec_line`: a correct, fully-qualified Exec= line for the
/// Affinity (Unified) app, built from known-good paths rather than parsed out
/// of whatever text happens to be in the file. Using AffinityHook.exe (when
/// present and prefer_hook) instead of Affinity.exe is what makes
/// AffinityPluginLoader actually load; affinity-on-linux.exe wins over both
/// when it is installed — a cold start still goes through AffinityHook.exe,
/// and a document handed over by the file manager is Wine-resolvable.
/// Returns the line without "Exec="; only the handler form ends in %F (every
/// selected document goes to one invocation, not one process per file).
/// `_patch_affinity_desktop_for_hook`: rewrite the fixed-name
/// Affinity.desktop's Exec= so it launches AffinityHook.exe (via
/// `affinityExecLine`). Creates the entry when it does not exist yet, since
/// the loader install can run before any entry has been created. The
/// fixed-name entry may launch another prefix; rewriting its Exec= would
/// move the menu entry and document double-click to this one, so that one
/// is left alone.
/// `repair_affinity_url_protocol_command`: point HKCR\affinity at the real
/// v3 exe — the fallback handoff path when no desktop handler catches the
/// URL (the v3 exe lives one level deeper than what the installer registers).
/// `install_file_manager_handler`: affinity-on-linux.exe beside Affinity.exe,
/// pinned by content, from the checkout or the source branch. Without it a
/// document a file manager hands over is a Unix path Wine cannot resolve.
// ------------------------------------------------------------- steps -----

/// The plan step after the app layout: entry for this run's app (the
/// unified app, or whichever v2 app the run names), the file-manager
/// handler only beside the Unified exe, document types.
/// `snapshot_launcher_applies` with the host facts read live: the default
/// install prefix, an NVIDIA driver, and an Ubuntu-family os-release.
/// The "Fix" plan's handler step (§ canva_fix): the protocol key fix, then
/// the desktop handler the browser hands the sign-in callback to.
/// `_extract_affinity_callback_url`: the affinity:// URL from a pasted
/// browser address or link, else null. Accepts the raw affinity:// link or
/// the full page address carrying it in the url= parameter (query only,
/// percent-decoded, '+' as space like urllib's parse_qs). The value is a
/// short-lived credential: callers must never log it, only its length.
/// urllib.parse unquote_plus: %XX with '+' meaning space. Unrecognised
/// escapes pass through literally, like the Python's lenient decoder.
/// The `Paste Link` step (§ inject_canva_sign_in_callback): the browser
/// handoff failed, so the user pastes the callback URL and the engine hands
/// it to the running Affinity with the prefix's own Wine. The URL never
/// reaches a log — only its length does.
fn fileManagerStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    entry.installFileManagerHandler(t, rcOf(t)) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: file-manager handler skipped ({s})", .{@errorName(err)});
    };
}

pub const steps = struct {

    pub const file_manager = task_mod.Step{
        .name = "Install the file-manager handler",
        .kind = .real,
        .expected_s = 20,
        .run = &fileManagerStep,
    };
    pub const desktop_entry = task_mod.Step{
        .name = "Desktop entry and file types",
        .kind = .real,
        .expected_s = 30,
        .run = &desktopStepFn,
    };
    pub const register_types = task_mod.Step{
        .name = "Register document types",
        .kind = .real,
        .expected_s = 20,
        .run = &registerTypesStepFn,
    };
    pub const canva_handler = task_mod.Step{
        .name = "Repair the affinity:// handler",
        .kind = .real,
        .expected_s = 10,
        .run = &canvaHandlerStepFn,
    };
    pub const canva_callback = task_mod.Step{
        .name = "Paste the sign-in callback URL",
        .kind = .real,
        .expected_s = 60,
        .run = &injectCallbackStep,
    };
};

