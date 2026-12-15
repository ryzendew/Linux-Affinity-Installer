//! Task plans — what each UI action actually does, as an ordered list of
//! steps with expected durations (the installer's expected-duration table
//! and pipeline order, §2.7/§2.10). Both `aol task <name>` (CLI) and the
//! GUI consume these.
//!
//! Steps marked `.real` do real work today; `.planned` steps stand in for
//! engine phases still being ported (they creep, log, and cancel exactly
//! like real ones, and say so in the log). Porting a phase = replacing its
//! planned step with a real one — the task model does not change.

const std = @import("std");
const task_mod = @import("task.zig");
const provision = @import("../wine/provision.zig");
const winetricks = @import("../wine/winetricks.zig");
const affinity = @import("../apps/affinity.zig");
const install_app_mod = @import("../apps/install.zig");
const winmeta_mod = @import("../apps/winmeta.zig");
const gpucfg_mod = @import("../apps/gpucfg.zig");
const fonts_mod = @import("../apps/fonts.zig");
const render_mod = @import("../apps/render.zig");
const desktop_mod = @import("../apps/desktop.zig");
const snapshot_mod = @import("../apps/snapshot.zig");
const launch_mod = @import("../apps/launch.zig");
const deps_mod = @import("deps.zig");
const display_mod = @import("../apps/display.zig");
const uninstall_mod = @import("../apps/uninstall.zig");
const wineswitch_mod = @import("../apps/wineswitch.zig");
const manager_ops_mod = @import("../apps/manager_ops.zig");
const patcher_mod = @import("../apps/patcher.zig");
const pluginloader_mod = @import("../apps/pluginloader.zig");
const gpu_mod = @import("../platform/gpu.zig");

pub const Step = task_mod.Step;

/// Real dependency check (runs now): probes each command the installer
/// checks for (§2.6 check_dependencies) through the process engine.
pub const Step_check_deps = Step{
    .name = "Check what is installed",
    .kind = .real,
    .expected_s = 10,
    .run = &runCheckDeps,
};

fn runCheckDeps(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const script =
        "for d in wine winetricks wget curl tar jq; do " ++
        "command -v \"$d\" >/dev/null 2>&1 && echo \"$d: installed\" || echo \"$d: MISSING\"; done; " ++
        "command -v 7z >/dev/null 2>&1 && echo \"7z: installed\" || " ++
        "{ command -v unzip >/dev/null 2>&1 && echo \"unzip: installed (used instead of 7z)\" || echo \"7z or unzip: MISSING\"; }; " ++
        "command -v unzstd >/dev/null 2>&1 || command -v zstd >/dev/null 2>&1 || echo \"zstd: MISSING\"; " ++
        "if command -v dotnet >/dev/null 2>&1; then " ++
        "v=$(dotnet --list-sdks 2>/dev/null | head -1); " ++
        "if [ -n \"$v\" ]; then echo \".NET SDK: installed ($v)\"; " ++
        "else echo \".NET SDK: not installed (optional)\"; fi; " ++
        "else echo \".NET SDK: not installed (optional)\"; fi";
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    try t.runCommand(&argv, .{ .raw = .fromSeconds(60), .clock = .awake });
}

/// Auto-detect the graphics card(s) and the OpenCL state — the same data
/// the Python logs before choosing vkd3d/DXVK, and what the AMD OpenCL
/// dependency install keys off.
fn runGpuDetect(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const gpus = gpu_mod.scan(t.alloc, t.io) catch {
        t.logLine("   could not read /sys/class/drm");
        return;
    };
    defer t.alloc.free(gpus);
    if (gpus.len == 0) {
        t.logLine("   no graphics card detected — Affinity will fall back to software rendering");
        return;
    }
    for (gpus) |g| {
        t.logLineFmt("   {s}: {s} (driver {s})", .{ g.drm_node, gpu_mod.vendorName(g.vendor), g.driver });
    }
    const icds = gpu_mod.openclVendors(t.alloc, t.io) catch &.{};
    if (icds.len > 0) {
        t.logLine("   OpenCL drivers found:");
        for (icds) |o| t.logLineFmt("     {s}", .{o});
    } else {
        t.logLine("   OpenCL: no drivers found (Affinity runs without OpenCL)");
        const d = @import("../platform/distro.zig").detect(t.alloc, t.io) catch @import("../platform/distro.zig").Distro{};
        if (gpu_mod.openclAdvice(t.alloc, t.io, &d) catch null) |advice| {
            t.logLineFmt("   {s}", .{advice});
        } else {
            t.logLine("   No OpenCL driver is installed, so Affinity will run without OpenCL (slower filters and effects). Install your distribution's OpenCL driver for the GPU above, then `clinfo -l` should list it.");
        }
    }
}

pub const one_click = [_]Step{
    .{ .name = "Check what is installed", .kind = .real, .expected_s = 10, .run = &runCheckDeps },
    .{ .name = "Detect your graphics card", .kind = .real, .expected_s = 5, .run = &runGpuDetect },
    .{ .name = "Set up WineHQ repository", .expected_s = 60 },
    .{ .name = "Install system packages", .expected_s = 300 },
    .{ .name = "Stop running Wine processes", .expected_s = 10 },
    .{ .name = "Back up an incomplete prefix", .expected_s = 10 },
    .{ .name = "Create the install folder", .expected_s = 5 },
    .{ .name = "Download Wine 12.0", .expected_s = 300 },
    .{ .name = "Verify and extract Wine", .expected_s = 60 },
    .{ .name = "Download application icons", .expected_s = 30 },
    .{ .name = "Create the prefix", .expected_s = 60 },
    .{ .name = "Prepare Windows metadata", .expected_s = 30 },
    .{ .name = "OpenCL deadlock guard", .expected_s = 30 },
    .{ .name = "GPU rendering (vkd3d-proton)", .expected_s = 60 },
    .{ .name = ".NET 4.8 runtime", .expected_s = 360 },
    .{ .name = "Core fonts", .expected_s = 60 },
    .{ .name = "VC++ 2022 runtime", .expected_s = 120 },
    .{ .name = "MSXML 3 and 6", .expected_s = 60 },
    .{ .name = "Tahoma font", .expected_s = 10 },
    .{ .name = "Vulkan renderer setting", .expected_s = 5 },
    .{ .name = "Finish Wine configuration", .expected_s = 30 },
    .{ .name = "Ensure builtin crypt32", .expected_s = 10 },
    .{ .name = "Auto-configure DPI scaling", .expected_s = 10 },
    .{ .name = "Download Affinity", .expected_s = 400 },
    .{ .name = "Affinity setup window", .kind = .waiting, .expected_s = 900 },
    .{ .name = "Finish the app layout (MSI)", .expected_s = 120 },
    .{ .name = "Sync the GPU runtime into the app folder", .expected_s = 10 },
    .{ .name = "Install WinRT interop facades", .expected_s = 30 },
    .{ .name = "Download the WebView2 runtime", .expected_s = 120 },
    .{ .name = "Install into the prefix", .expected_s = 120 },
    .{ .name = "Install Affinity settings", .expected_s = 30 },
    .{ .name = "Patch the app binary", .expected_s = 60 },
    .{ .name = "Compile the app to native code", .expected_s = 120 },
    .{ .name = "Desktop entry and file types", .expected_s = 30 },
    // the unified install runs the plugin loader automatically, then makes
    // sure the menu entry starts through AffinityHook.exe (§2.11)
    .{ .name = "Install AffinityPluginLoader and WineFix", .expected_s = 30 },
    .{ .name = "Rewrite the desktop entry through the hook", .expected_s = 5 },
    // last, after everything that can boot the prefix
    .{ .name = "Finalise WinRT metadata", .expected_s = 10 },
    // Python's finalisation re-applies the OpenCL deadlock guard after the
    // last Wine boot too (the prefix's Wine can change during the install).
    .{ .name = "OpenCL deadlock guard", .expected_s = 30 },
    // last of everything that can boot the prefix: a later Wine startup can
    // drop the fonts winetricks registered (§2.13 repair_fonts)
    .{ .name = "Font registrations", .expected_s = 20 },
};

pub const install_packages = [_]Step{
    Step_check_deps,
    // Python's Ubuntu-family flow installs WineHQ staging first, then the
    // remaining tools (so winetricks does not pull distro Wine as a dep).
    .{ .name = "Set up WineHQ repository", .expected_s = 120 },
    .{ .name = "Install system packages", .expected_s = 300 },
};

pub const set_up_wine = [_]Step{
    .{ .name = "Check system Wine", .expected_s = 5 },
    .{ .name = "Stop running Wine processes", .expected_s = 10 },
    .{ .name = "Back up an incomplete prefix", .expected_s = 10 },
    .{ .name = "Create the install folder", .expected_s = 5 },
    .{ .name = "Download Wine 12.0", .expected_s = 300 },
    .{ .name = "Verify against the pinned SHA-256", .expected_s = 10 },
    .{ .name = "Extract into the prefix", .expected_s = 60 },
    .{ .name = "Check the Wine binary", .expected_s = 10 },
    .{ .name = "Download application icons", .expected_s = 30 },
    .{ .name = "Create the prefix", .expected_s = 60 },
    .{ .name = "Prepare Windows metadata", .expected_s = 30 },
    .{ .name = "OpenCL deadlock guard", .expected_s = 30 },
    .{ .name = "GPU rendering (vkd3d-proton)", .expected_s = 60 },
    .{ .name = ".NET 4.8 runtime", .expected_s = 360 },
    .{ .name = "Core fonts", .expected_s = 60 },
    .{ .name = "VC++ 2022 runtime", .expected_s = 120 },
    .{ .name = "MSXML 3 and 6", .expected_s = 60 },
    .{ .name = "Tahoma font", .expected_s = 10 },
    .{ .name = "Vulkan renderer setting", .expected_s = 5 },
    .{ .name = "Finish Wine configuration", .expected_s = 30 },
    .{ .name = "Ensure builtin crypt32", .expected_s = 10 },
    .{ .name = "Finalise WinRT metadata", .expected_s = 10 },
};

pub const install_components = [_]Step{
    .{ .name = ".NET 4.8 runtime", .expected_s = 360 },
    .{ .name = "Core fonts", .expected_s = 60 },
    .{ .name = "VC++ 2022 runtime", .expected_s = 120 },
    .{ .name = "MSXML 3 and 6", .expected_s = 60 },
    .{ .name = "Tahoma font", .expected_s = 10 },
    .{ .name = "Vulkan renderer setting", .expected_s = 5 },
    // Windows 11, dark theme and the .NET 4.8 runtime check (configure_wine
    // finish), plus the crypt32 migration.
    .{ .name = "Ensure builtin crypt32", .expected_s = 10 },
    .{ .name = "Finish Wine configuration", .expected_s = 30 },
};

pub const install_app = [_]Step{
    .{ .name = "Check the prefix is ready", .expected_s = 5 },
    .{ .name = "Prepare Windows metadata", .expected_s = 30 },
    .{ .name = "Download Affinity", .expected_s = 400 },
    .{ .name = "Affinity setup window", .expected_s = 900 },
    .{ .name = "Finish the app layout (MSI)", .expected_s = 120 },
    .{ .name = "Sync the GPU runtime into the app folder", .expected_s = 10 },
    .{ .name = "Install WinRT interop facades", .expected_s = 30 },
    .{ .name = "Download the WebView2 runtime", .expected_s = 120 },
    .{ .name = "Install into the prefix", .expected_s = 120 },
    .{ .name = "Install Affinity settings", .expected_s = 30 },
    .{ .name = "Patch the app binary", .expected_s = 60 },
    .{ .name = "Compile the app to native code", .expected_s = 120 },
    .{ .name = "Desktop entry and file types", .expected_s = 30 },
    .{ .name = "Install AffinityPluginLoader and WineFix", .expected_s = 30 },
    .{ .name = "Rewrite the desktop entry through the hook", .expected_s = 5 },
    .{ .name = "Finalise WinRT metadata", .expected_s = 10 },
    .{ .name = "OpenCL deadlock guard", .expected_s = 30 },
    // last of everything that can boot the prefix: a later Wine startup can
    // drop the fonts winetricks registered (§2.13 repair_fonts)
    .{ .name = "Font registrations", .expected_s = 20 },
};

// `run_update`: the installer goes again over the existing install
// (override → kept copy → the user), the settings survive untouched, and
// the runtime layers the update disturbed come back after it — WinMetadata
// first (the updater overwrites the .winmd files the bundle fixed), then
// the settings seed, the DLL patch, the facades, the handler, a fresh ngen.
pub const install_custom = [_]Step{
    .{ .name = "Pick the custom installer", .expected_s = 60 },
    .{ .name = "Install from the file", .kind = .waiting, .expected_s = 900 },
    .{ .name = "Integrate the installed app", .expected_s = 120 },
};

pub const update_app = [_]Step{
    .{ .name = "Fetch the new installer", .expected_s = 60 },
    .{ .name = "Run the updater", .kind = .waiting, .expected_s = 600 },
    // Reinstall WinMetadata to avoid corruption
    .{ .name = "Download the WinMetadata bundle", .expected_s = 60 },
    .{ .name = "Clear shadowing .winmd files", .expected_s = 10 },
    .{ .name = "Install the good metadata", .expected_s = 30 },
    .{ .name = "Re-patch and re-integrate", .expected_s = 120 },
};

pub const download_installer = [_]Step{
    // one row: the Affinity installer is a rolling URL with no SHA pin, so
    // there is nothing to verify against (unlike the Wine tarballs)
    .{ .name = "Download from Affinity Studio", .expected_s = 400 },
};

pub const webview2 = [_]Step{
    .{ .name = "Download the WebView2 runtime", .expected_s = 120 },
    .{ .name = "Install into the prefix", .expected_s = 120 },
};

pub const winmetadata = [_]Step{
    .{ .name = "Download the WinMetadata bundle", .expected_s = 60 },
    .{ .name = "Clear shadowing .winmd files", .expected_s = 10 },
    .{ .name = "Install the good metadata", .expected_s = 30 },
    .{ .name = "Install WinRT interop facades", .expected_s = 30 },
    .{ .name = "Repair the affinity:// handler", .expected_s = 10 },
};

pub const return_colors = [_]Step{
    .{ .name = "Fetch the Return Colors sources", .expected_s = 30 },
    .{ .name = "Build with the .NET SDK", .expected_s = 60 },
    .{ .name = "Apply colored icons", .expected_s = 30 },
};

pub const plugin_loader = [_]Step{
    .{ .name = "Download the pinned release", .expected_s = 30 },
    .{ .name = "Install AffinityPluginLoader and WineFix", .expected_s = 30 },
    .{ .name = "Rewrite the desktop entry through the hook", .expected_s = 5 },
};

// The Python's manager repair does the diff, removals and additions in one
// pass (`repair_fonts`: plan, one .reg patch, one regedit run) — a separate
// row per half would just run the same pass three times.
pub const fonts = [_]Step{
    .{ .name = "Font registrations", .expected_s = 20 },
};

pub const uninstall = [_]Step{
    .{ .name = "List everything this install put on the host", .expected_s = 10 },
    .{ .name = "Remove menu entries, MIME types, icons", .expected_s = 20 },
    .{ .name = "Remove the affinity:// handler", .expected_s = 5 },
    .{ .name = "Remove the prefix", .expected_s = 30 },
};

pub const clean = [_]Step{
    .{ .name = "Size up cached Wine builds, archives, kept installers", .expected_s = 20 },
    .{ .name = "Delete the selected items", .expected_s = 30 },
};

pub const backup = [_]Step{
    .{ .name = "Back up the prefix and desktop files", .expected_s = 600 },
};

pub const manage_backups = [_]Step{
    .{ .name = "Restore, verify or manage a backup", .expected_s = 300 },
};

pub const snapshots = [_]Step{
    .{ .name = "Take, restore, delete or list snapshots", .expected_s = 60 },
};

pub const copy_settings = [_]Step{
    .{ .name = "Copy settings between installs", .expected_s = 60 },
};

pub const rename_move = [_]Step{
    .{ .name = "Rename or move the install", .expected_s = 60 },
};

pub const commands = [_]Step{
    .{ .name = "List commands for this prefix", .expected_s = 5 },
};

pub const fetch_branch = [_]Step{
    .{ .name = "Clone or update the installer branch", .expected_s = 60 },
};

pub const open_winecfg = [_]Step{
    .{ .name = "Open Wine configuration", .expected_s = 5 },
};

pub const open_winetricks = [_]Step{
    .{ .name = "Open Winetricks", .expected_s = 5 },
};

pub const end_leftovers = [_]Step{
    .{ .name = "End leftover processes", .expected_s = 15 },
};

pub const release_lock = [_]Step{
    .{ .name = "Release the stale manager lock", .expected_s = 5 },
};

pub const clone = [_]Step{
    .{ .name = "Copy the prefix and its Wine builds", .expected_s = 900 },
    .{ .name = "Retag the copy's desktop files", .expected_s = 30 },
};

pub const switch_wine = [_]Step{
    .{ .name = "Ensure the chosen build is cached", .expected_s = 300 },
    .{ .name = "Stop the prefix's Wine processes", .expected_s = 15 },
    .{ .name = "Point the prefix at the new build", .expected_s = 30 },
    .{ .name = "Apply per-version fixes", .expected_s = 60 },
};

pub const canva_fix = [_]Step{
    .{ .name = "Install WinRT interop facades", .expected_s = 30 },
    .{ .name = "Repair the affinity:// handler", .expected_s = 10 },
};

// One step: the URL is a short-lived credential — it lives in the memory of
// the single step that asks for it and is never written anywhere.
pub const canva_paste = [_]Step{
    .{ .name = "Paste the sign-in callback URL", .expected_s = 60 },
};

// § launch_affinity_v3_ubuntu_snapshot: the Ubuntu-family+NVIDIA+default-
// prefix workaround, launched through the bundled snapshot script.
pub const snapshot_launch = [_]Step{
    .{ .name = "Launch Affinity v3 via the Ubuntu Snapshot launcher", .expected_s = 5 },
};

pub const launch_app = [_]Step{
    .{ .name = "Launch Affinity", .expected_s = 5 },
};

pub const adjust_display = [_]Step{
    .{ .name = "Set DPI scaling", .expected_s = 5 },
};

pub const manager_delete = [_]Step{
    .{ .name = "Build the removal plan", .expected_s = 15 },
    .{ .name = "Remove the selected items", .expected_s = 30 },
};

pub const make_default = [_]Step{
    .{ .name = "Make this install the Default", .expected_s = 10 },
};

pub const add_menu_entry = [_]Step{
    .{ .name = "Add a menu entry", .expected_s = 5 },
};

pub const remove_menu_entry = [_]Step{
    .{ .name = "Remove the menu entry", .expected_s = 5 },
};

pub const forget_install = [_]Step{
    .{ .name = "Forget this install", .expected_s = 5 },
};

pub const find_installs = [_]Step{
    .{ .name = "Find installs", .expected_s = 20 },
};

pub const repair_file_types = [_]Step{
    .{ .name = "Install WinRT interop facades", .expected_s = 30 },
    .{ .name = "Prepare Windows metadata", .expected_s = 30 },
    .{ .name = "Install the file-manager handler", .expected_s = 20 },
    .{ .name = "Desktop entry and file types", .expected_s = 30 },
};

pub const settings_fix = [_]Step{
    .{ .name = "Patch the settings-saving DLL", .expected_s = 30 },
};

pub const switch_vkd3d = [_]Step{
    .{ .name = "Switch to VKD3D", .expected_s = 90 },
};

pub const switch_dxvk = [_]Step{
    .{ .name = "Switch to DXVK", .expected_s = 120 },
};

pub const gpu_rendering = [_]Step{
    .{ .name = "GPU rendering (vkd3d-proton)", .expected_s = 60 },
    .{ .name = "Sync the GPU runtime into installed apps", .expected_s = 20 },
};

pub const windows11_renderer = [_]Step{
    .{ .name = "Set Windows 11 and renderer", .expected_s = 30 },
};

/// Action name → plan. Names match the UI's action labels (and dialog
/// Continue titles) so `aol task "<name>"` runs the same thing the button
/// runs.
pub const ActionMapEntry = struct { a: []const u8, plan: []const Step };
pub const action_map = [_]ActionMapEntry{
    .{ .a = "One-Click Install", .plan = &one_click },
    .{ .a = "New Install", .plan = &one_click },
    .{ .a = "Install Packages", .plan = &install_packages },
    .{ .a = "Set Up Wine", .plan = &set_up_wine },
    .{ .a = "Install Components", .plan = &install_components },
    .{ .a = "Install", .plan = &install_app },
    .{ .a = "Update", .plan = &update_app },
    .{ .a = "Custom Install", .plan = &install_custom },
    .{ .a = "Download", .plan = &download_installer },
    .{ .a = "Install WebView2", .plan = &webview2 },
    .{ .a = "Reinstall", .plan = &winmetadata },
    .{ .a = "Apply", .plan = &return_colors },
    .{ .a = "Install Loader", .plan = &plugin_loader },
    .{ .a = "Check Fonts", .plan = &fonts },
    .{ .a = "Uninstall", .plan = &uninstall },
    .{ .a = "Delete", .plan = &manager_delete },
    .{ .a = "Manager Delete", .plan = &manager_delete },
    .{ .a = "Clean", .plan = &clean },
    .{ .a = "Back Up", .plan = &backup },
    .{ .a = "Manage Backups", .plan = &manage_backups },
    .{ .a = "Snapshots", .plan = &snapshots },
    .{ .a = "Copy Settings", .plan = &copy_settings },
    .{ .a = "Rename / Move", .plan = &rename_move },
    .{ .a = "Commands", .plan = &commands },
    .{ .a = "Fetch Branch", .plan = &fetch_branch },
    .{ .a = "Open", .plan = &open_winecfg },
    .{ .a = "Open Winetricks", .plan = &open_winetricks },
    .{ .a = "End Them", .plan = &end_leftovers },
    .{ .a = "Release Lock", .plan = &release_lock },
    .{ .a = "Clone", .plan = &clone },
    .{ .a = "Switch", .plan = &switch_wine },
    .{ .a = "Fix", .plan = &canva_fix },
    .{ .a = "Paste Sign-in URL", .plan = &canva_paste },
    .{ .a = "Paste Link", .plan = &canva_paste },
    .{ .a = "Launch Affinity v3 (Ubuntu Snapshot)", .plan = &snapshot_launch },
    .{ .a = "Snapshot Launch", .plan = &snapshot_launch },
    .{ .a = "Launch Affinity v3", .plan = &launch_app },
    .{ .a = "Launch", .plan = &launch_app },
    .{ .a = "Open Affinity", .plan = &launch_app },
    .{ .a = "Adjust", .plan = &adjust_display },
    .{ .a = "Make Default", .plan = &make_default },
    .{ .a = "Add to Menu", .plan = &add_menu_entry },
    .{ .a = "Remove from Menu", .plan = &remove_menu_entry },
    .{ .a = "Forget", .plan = &forget_install },
    .{ .a = "Find Installs", .plan = &find_installs },
    .{ .a = "Repair", .plan = &repair_file_types },
    .{ .a = "Fix Settings", .plan = &settings_fix },
    .{ .a = "Switch to VKD3D", .plan = &switch_vkd3d },
    .{ .a = "Switch to DXVK", .plan = &switch_dxvk },
    .{ .a = "Set Up", .plan = &gpu_rendering },
    .{ .a = "GPU rendering", .plan = &gpu_rendering },
    .{ .a = "Set Windows 11 + Renderer", .plan = &windows11_renderer },
};

pub fn forAction(name: []const u8) ?[]const Step {
    for (&action_map) |m| {
        if (std.mem.eql(u8, m.a, name)) return m.plan;
    }
    return null;
}

/// Every named plan (for `aol plans`).
pub const plan_names = [_][]const u8{
    "One-Click Install", "New Install",          "Install Packages", "Set Up Wine",
    "Install Components", "Install",             "Update",           "Custom Install",
    "Download",           "Install WebView2",    "Reinstall",         "Apply",
    "Install Loader",     "Check Fonts",         "Uninstall",         "Delete",
    "Clean",              "Back Up",             "Clone",             "Switch",
    "Fix",                "Paste Sign-in URL",   "Paste Link",        "Snapshot Launch",
    "Fix Settings",       "Switch to VKD3D",     "Switch to DXVK",    "Launch Affinity v3",
    "Launch",             "Open Affinity",       "Adjust",            "Make Default",
    "Add to Menu",        "Remove from Menu",    "Forget",            "Find Installs",
    "Repair",             "Manager Delete",      "Manage Backups",    "Snapshots",
    "Copy Settings",      "Rename / Move",       "Commands",          "Open",
    "Open Winetricks",    "End Them",            "Release Lock",
    "Set Up",             "GPU rendering",       "Set Windows 11 + Renderer",
    "Fetch Branch",
};

// ------------------------------------------------- per-app action names ----

/// An action<Space>app label — "Install Photo", "Update Publisher" — selects
/// the app behind the plan, exactly the installer's app codes
/// (`update_application`'s app_names map). `App` is the row title on the
/// Apps page and a checkbox short name in the Update-apps dialog.
pub fn appCodeFromLabel(label: []const u8) ?[]const u8 {
    const map = [_]struct { label: []const u8, code: []const u8 }{
        .{ .label = "Affinity (Unified)", .code = "Add" },
        .{ .label = "Affinity", .code = "Add" },
        .{ .label = "Affinity v3", .code = "Add" },
        .{ .label = "Photo", .code = "Photo" },
        .{ .label = "Designer", .code = "Designer" },
        .{ .label = "Publisher", .code = "Publisher" },
        .{ .label = "Affinity Photo", .code = "Photo" },
        .{ .label = "Affinity Designer", .code = "Designer" },
        .{ .label = "Affinity Publisher", .code = "Publisher" },
    };
    for (map) |m| {
        if (std.mem.eql(u8, m.label, label)) return m.code;
    }
    return null;
}

/// Split a run name into the (known) action and the app it names. An exact
/// action name runs with the default app ("Add"); "<Action> <App>" runs the
/// same plan for that app. Everything else falls through unchanged and the
/// caller treats it as an unknown action.
pub fn splitActionApp(name: []const u8) struct { action: []const u8, app_code: []const u8 } {
    if (forAction(name) != null) return .{ .action = name, .app_code = "Add" };
    // longest known action that is a prefix of the name ("Install" before
    // nothing — the only ambiguity would be same-prefix actions)
    var best: ?[]const u8 = null;
    for (&action_map) |m| {
        if (name.len <= m.a.len) continue;
        if (!std.mem.startsWith(u8, name, m.a)) continue;
        if (name[m.a.len] != ' ') continue;
        if (best == null or m.a.len > best.?.len) best = m.a;
    }
    if (best) |a| {
        if (appCodeFromLabel(std.mem.trim(u8, name[a.len + 1 ..], " \t"))) |code| {
            return .{ .action = a, .app_code = code };
        }
    }
    return .{ .action = name, .app_code = "Add" };
}

/// The plan an action runs: the matching named plan, else a single step
/// named after the action (which logs what it will do when ported).
pub fn forActionOrDefault(name: []const u8) []const Step {
    if (forAction(name)) |p| return p;
    return &default_plan;
}

const default_plan = [_]Step{
    .{ .name = "Do the work", .expected_s = 30 },
};

// ---------------------------------------------------- real-step wiring -----

/// Steps that run real engine work today, by display name. `build` swaps
/// these into a copy of the static plan and hands each one the run context.
const real_by_name = [_]struct { n: []const u8, s: Step }{
    .{ .n = "Check what is installed", .s = Step_check_deps },
    .{ .n = "Check system Wine", .s = provision.steps.check_system_wine },
    .{ .n = "Stop running Wine processes", .s = provision.steps.stop_wine },
    .{ .n = "Back up an incomplete prefix", .s = provision.steps.backup_prefix },
    .{ .n = "Create the install folder", .s = provision.steps.create_install_dir },
    .{ .n = "Download application icons", .s = desktop_mod.install_icons },
    .{ .n = "Download Wine 12.0", .s = provision.steps.download_wine },
    .{ .n = "Verify against the pinned SHA-256", .s = provision.steps.verify_wine },
    .{ .n = "Extract into the prefix", .s = provision.steps.extract_wine },
    .{ .n = "Check the Wine binary", .s = provision.steps.verify_binary },
    .{ .n = "Verify and extract Wine", .s = provision.steps.verify_extract_wine },
    .{ .n = "Create the prefix", .s = winetricks.steps.bootstrap_prefix },
    .{ .n = "Download from Affinity Studio", .s = affinity.steps.download_installer },
    .{ .n = "Download Affinity", .s = install_app_mod.steps.ensure_installer },
    .{ .n = "Pick the custom installer", .s = install_app_mod.steps.fetch_custom },
    .{ .n = "Install from the file", .s = install_app_mod.steps.run_custom },
    .{ .n = "Integrate the installed app", .s = install_app_mod.steps.integrate_custom },
    .{ .n = "Fetch the new installer", .s = install_app_mod.steps.fetch_updater },
    .{ .n = "Run the updater", .s = install_app_mod.steps.run_updater },
    .{ .n = "Re-patch and re-integrate", .s = install_app_mod.steps.reintegrate },
    .{ .n = "Check the prefix is ready", .s = install_app_mod.steps.check_runtimes },
    .{ .n = "Affinity setup window", .s = install_app_mod.steps.setup_window },
    .{ .n = "Finish the app layout (MSI)", .s = install_app_mod.steps.check_installed },
    .{ .n = "Download Affinity", .s = affinity.steps.download_affinity },
    .{ .n = ".NET 4.8 runtime", .s = winetricks.steps.dotnet48_step },
    .{ .n = "Core fonts", .s = winetricks.steps.corefonts_step },
    .{ .n = "VC++ 2022 runtime", .s = winetricks.steps.vcrun2022_step },
    .{ .n = "MSXML 3 and 6", .s = winetricks.steps.msxml_step },
    .{ .n = "Tahoma font", .s = winetricks.steps.tahoma_step },
    .{ .n = "Vulkan renderer setting", .s = winetricks.steps.renderer_step },
    .{ .n = "Finish Wine configuration", .s = winetricks.steps.finish_config },
    .{ .n = "OpenCL deadlock guard", .s = gpucfg_mod.steps.opencl_guard },
    .{ .n = "GPU rendering (vkd3d-proton)", .s = render_mod.steps.gpu_rendering },
    .{ .n = "vkd3d-proton (D3D12)", .s = render_mod.steps.vkd3d_proton },
    .{ .n = "Switch to VKD3D", .s = render_mod.steps.switch_vkd3d },
    .{ .n = "Switch to DXVK", .s = render_mod.steps.switch_dxvk },
    .{ .n = "Font registrations", .s = fonts_mod.steps.repair },
    .{ .n = "Download the WinMetadata bundle", .s = winmeta_mod.steps.install_winmetadata },
    .{ .n = "Prepare Windows metadata", .s = winmeta_mod.steps.combined_metadata },
    .{ .n = "Finalise WinRT metadata", .s = winmeta_mod.steps.finalise },
    .{ .n = "Clear shadowing .winmd files", .s = winmeta_mod.steps.clear_shadowing },
    .{ .n = "Install the good metadata", .s = winmeta_mod.steps.check_winmd },
    .{ .n = "Install WinRT interop facades", .s = winmeta_mod.steps.winrt_facades },
    .{ .n = "Download the WebView2 runtime", .s = winmeta_mod.steps.webview2 },
    .{ .n = "Install into the prefix", .s = winmeta_mod.steps.webview2_configure },
    .{ .n = "Compile the app to native code", .s = winmeta_mod.steps.ngen },
    .{ .n = "Desktop entry and file types", .s = desktop_mod.steps.desktop_entry },
    .{ .n = "Register document types", .s = desktop_mod.steps.register_types },
    .{ .n = "Repair the affinity:// handler", .s = desktop_mod.steps.canva_handler },
    .{ .n = "Paste the sign-in callback URL", .s = desktop_mod.steps.canva_callback },
    .{ .n = "Launch Affinity v3 via the Ubuntu Snapshot launcher", .s = snapshot_mod.steps.snapshot_launch },
    .{ .n = "Launch Affinity", .s = launch_mod.steps.launch_app },
    .{ .n = "Install system packages", .s = deps_mod.steps.install_system_packages },
    .{ .n = "Set up WineHQ repository", .s = deps_mod.steps.setup_winehq },
    .{ .n = "Set DPI scaling", .s = display_mod.steps.set_dpi },
    .{ .n = "Auto-configure DPI scaling", .s = display_mod.steps.auto_dpi },
    .{ .n = "List everything this install put on the host", .s = uninstall_mod.steps.list_host },
    .{ .n = "Remove menu entries, MIME types, icons", .s = uninstall_mod.steps.remove_host },
    .{ .n = "Remove the affinity:// handler", .s = uninstall_mod.steps.remove_url },
    .{ .n = "Remove the prefix", .s = uninstall_mod.steps.remove_prefix },
    .{ .n = "Ensure the chosen build is cached", .s = wineswitch_mod.steps.ensure_cached },
    .{ .n = "Stop the prefix's Wine processes", .s = wineswitch_mod.steps.stop_processes },
    .{ .n = "Point the prefix at the new build", .s = wineswitch_mod.steps.point_prefix },
    .{ .n = "Apply per-version fixes", .s = wineswitch_mod.steps.apply_fixes },
    .{ .n = "Make this install the Default", .s = manager_ops_mod.steps.make_default },
    .{ .n = "Add a menu entry", .s = manager_ops_mod.steps.add_menu },
    .{ .n = "Remove the menu entry", .s = manager_ops_mod.steps.remove_menu },
    .{ .n = "Forget this install", .s = manager_ops_mod.steps.forget },
    .{ .n = "Build the removal plan", .s = manager_ops_mod.steps.build_removal },
    .{ .n = "Remove the selected items", .s = manager_ops_mod.steps.apply_removal },
    .{ .n = "Find installs", .s = manager_ops_mod.steps.find_installs },
    .{ .n = "Size up cached Wine builds, archives, kept installers", .s = manager_ops_mod.steps.clean_scan },
    .{ .n = "Delete the selected items", .s = manager_ops_mod.steps.clean_delete },
    .{ .n = "Copy the prefix and its Wine builds", .s = manager_ops_mod.steps.clone_copy },
    .{ .n = "Retag the copy's desktop files", .s = manager_ops_mod.steps.clone_retag },
    .{ .n = "Back up the prefix and desktop files", .s = manager_ops_mod.steps.backup },
    .{ .n = "Restore, verify or manage a backup", .s = manager_ops_mod.steps.manage_backups },
    .{ .n = "Take, restore, delete or list snapshots", .s = manager_ops_mod.steps.snapshots },
    .{ .n = "Copy settings between installs", .s = manager_ops_mod.steps.copy_settings },
    .{ .n = "Rename or move the install", .s = manager_ops_mod.steps.rename_move },
    .{ .n = "List commands for this prefix", .s = manager_ops_mod.steps.commands },
    .{ .n = "Clone or update the installer branch", .s = manager_ops_mod.steps.fetch_branch },
    .{ .n = "Open Wine configuration", .s = manager_ops_mod.steps.open_winecfg },
    .{ .n = "Open Winetricks", .s = manager_ops_mod.steps.open_winetricks },
    .{ .n = "End leftover processes", .s = manager_ops_mod.steps.end_leftovers },
    .{ .n = "Release the stale manager lock", .s = manager_ops_mod.steps.release_lock },
    .{ .n = "Install the file-manager handler", .s = desktop_mod.steps.file_manager },
    .{ .n = "Install AffinityPluginLoader and WineFix", .s = pluginloader_mod.steps.install_files },
    .{ .n = "Rewrite the desktop entry through the hook", .s = pluginloader_mod.steps.desktop_hook },
    .{ .n = "Download the pinned release", .s = pluginloader_mod.steps.fetch_release },
    .{ .n = "Ensure builtin crypt32", .s = winetricks.steps.crypt32_step },
    .{ .n = "Set Windows 11 and renderer", .s = winetricks.steps.windows11_renderer },
    .{ .n = "Sync the GPU runtime into the app folder", .s = render_mod.steps.install_time_sync },
    .{ .n = "Sync the GPU runtime into installed apps", .s = render_mod.steps.sync_all },
    .{ .n = "Patch the app binary", .s = patcher_mod.steps.patch_binary },
    .{ .n = "Install Affinity settings", .s = patcher_mod.steps.install_settings },
    .{ .n = "Patch the settings-saving DLL", .s = patcher_mod.steps.fix_settings },
    .{ .n = "Fetch the Return Colors sources", .s = patcher_mod.steps.fetch_return_colors },
    .{ .n = "Build with the .NET SDK", .s = patcher_mod.steps.build_return_colors },
    .{ .n = "Apply colored icons", .s = patcher_mod.steps.apply_return_colors },
};

/// Build a run's step list. The static plan is copied and its real steps are
/// swapped in with the run context attached. Returns null when the plan has
/// no real steps at all — the static one is fine and the caller avoids an
/// allocation. The returned slice lives in `alloc` — an arena that outlives
/// the task run.
pub fn build(alloc: std.mem.Allocator, action: []const u8, rc: *const provision.RunCtx) !?[]Step {
    const static = forAction(action) orelse return null;
    const steps = try alloc.alloc(Step, static.len);
    errdefer alloc.free(steps);
    var any_real = false;
    var n: usize = 0;
    const unified = std.mem.eql(u8, rc.app_code, "Add");
    for (static) |s| {
        // Unified-only tail rows (§ run_installation: only app_name "Add"
        // runs the loader, WebView2, settings seed/patch, native-image compile
        // and DLL patch; the facades, desktop entry, finalisation and OpenCL
        // guard run for every app).
        if (!unified and (std.mem.eql(u8, s.name, "Install AffinityPluginLoader and WineFix") or
            std.mem.eql(u8, s.name, "Rewrite the desktop entry through the hook") or
            std.mem.eql(u8, s.name, "Download the WebView2 runtime") or
            std.mem.eql(u8, s.name, "Install into the prefix") or
            std.mem.eql(u8, s.name, "Install Affinity settings") or
            std.mem.eql(u8, s.name, "Patch the app binary") or
            std.mem.eql(u8, s.name, "Compile the app to native code")))
        {
            continue;
        }
        steps[n] = s;
        for (real_by_name) |r| {
            if (std.mem.eql(u8, s.name, r.n)) {
                steps[n] = r.s;
                // steps that carry their own context (a winetricks verb spec)
                // keep it and read the run context from `t.run_ctx`; the rest
                // get the run context directly.
                if (r.s.ctx == null) steps[n].ctx = rc;
                any_real = true;
                break;
            }
        }
        n += 1;
    }
    if (n == 0) {
        alloc.free(steps);
        return null;
    }
    if (!any_real) {
        alloc.free(steps);
        return null;
    }
    return steps[0..n];
}

// ------------------------------------------------------------- tests -----

const testing = std.testing;

test "every plan name resolves to a plan" {
    for (plan_names) |n| {
        try testing.expect(forAction(n) != null);
    }
}

test "one-click plan ends with the last font pass" {
    const p = forAction("One-Click Install").?;
    try testing.expect(p.len > 10);
    // everything that can boot the prefix runs first; the font repair is
    // last, because a later Wine startup can drop the registered fonts
    try testing.expectEqualStrings("Font registrations", p[p.len - 1].name);
    // the runtime order matches WINETRICKS_COMPONENTS (§2.7)
    const names = [_][]const u8{ ".NET 4.8 runtime", "Core fonts", "VC++ 2022 runtime", "MSXML 3 and 6", "Tahoma font", "Vulkan renderer setting" };
    var idx: usize = 0;
    for (p) |s| {
        if (idx < names.len and std.mem.eql(u8, s.name, names[idx])) idx += 1;
    }
    try testing.expectEqual(names.len, idx);
}

test "unknown action falls back to a single step" {
    const p = forActionOrDefault("Something else");
    try testing.expectEqual(@as(usize, 1), p.len);
}

test "build wires real wine steps into the run context" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rc = provision.RunCtx{ .prefix_path = "/tmp/x", .home = "/home" };

    // Set Up Wine: every step is real now (wine plumbing + winetricks verbs)
    const p = (try build(a, "Set Up Wine", &rc)).?;
    try testing.expectEqual(@as(usize, set_up_wine.len), p.len);
    try testing.expect(p[0].run != null); // check system wine
    try testing.expect(p[4].run != null); // download
    try testing.expect(p[5].run != null); // verify
    try testing.expect(p[6].run != null); // extract
    try testing.expect(p[13].run != null); // .NET 4.8 via winetricks
    try testing.expect(p[13].ctx != null); // carries its verb spec
    // provision steps get the run context as their ctx; winetricks steps
    // carry their verb spec and read the run context from t.run_ctx
    for (p) |s| {
        if (s.run != null) try testing.expect(s.ctx != null);
    }

    // one-click: download and verify-and-extract are real, the rest is not
    const oc = (try build(a, "One-Click Install", &rc)).?;
    var real_count: usize = 0;
    for (oc) |s| {
        if (s.run != null) real_count += 1;
    }
    try testing.expect(real_count >= 3); // dep check + download + verify-and-extract

    // Apply is real end to end now (Return Colors fetch/build/apply)
    const apply = (try build(a, "Apply", &rc)).?;
    try testing.expectEqual(@as(usize, return_colors.len), apply.len);
    for (apply) |s| try testing.expect(s.run != null);

    // an unknown action has no static plan to build
    try testing.expect((try build(a, "Something else", &rc)) == null);
}

test "per-app action names resolve plan and app code" {
    const split = splitActionApp("Install Affinity Photo");
    try testing.expectEqualStrings("Install", split.action);
    try testing.expectEqualStrings("Photo", split.app_code);
    const d = splitActionApp("Update Affinity Designer");
    try testing.expectEqualStrings("Update", d.action);
    try testing.expectEqualStrings("Designer", d.app_code);
    try testing.expectEqualStrings("Add", splitActionApp("Install").app_code);
    try testing.expectEqualStrings("Add", splitActionApp("Install Affinity").app_code);
    // the v3 label talks about the Unified app
    try testing.expectEqualStrings("Add", splitActionApp("Install Affinity (Unified)").app_code);
    // exact actions that merely start with another action stay whole
    try testing.expectEqualStrings("Install Packages", splitActionApp("Install Packages").action);
    try testing.expectEqualStrings("Install Loader", splitActionApp("Install Loader").action);
    // unknown suffix → falls through unchanged
    const x = splitActionApp("Launch something");
    try testing.expectEqualStrings("Launch something", x.action);
}

test "the per-app install plan drops the Unified-only loader rows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rc_add = provision.RunCtx{ .prefix_path = "/tmp/x", .home = "/home" };
    const p_add = (try build(a, "Install", &rc_add)).?;
    try testing.expectEqual(@as(usize, forAction("Install").?.len), p_add.len);

    const rc_photo = provision.RunCtx{ .prefix_path = "/tmp/x", .home = "/home", .app_code = "Photo" };
    const p_photo = (try build(a, "Install", &rc_photo)).?;
    // Unified-only rows (loader, hook, WebView2, settings seed/patch, native
    // images) are dropped for a per-app install; facades, finalisation and the
    // OpenCL guard stay, and the font pass stays last.
    try testing.expect(p_photo.len < forAction("Install").?.len);
    try testing.expectEqualStrings("Font registrations", p_photo[p_photo.len - 1].name);
    var has_facades = false;
    var has_finalise = false;
    for (p_photo) |s| {
        try testing.expect(!std.mem.eql(u8, s.name, "Install AffinityPluginLoader and WineFix"));
        try testing.expect(!std.mem.eql(u8, s.name, "Install Affinity settings"));
        try testing.expect(!std.mem.eql(u8, s.name, "Download the WebView2 runtime"));
        try testing.expect(!std.mem.eql(u8, s.name, "Compile the app to native code"));
        if (std.mem.eql(u8, s.name, "Install WinRT interop facades")) has_facades = true;
        if (std.mem.eql(u8, s.name, "Finalise WinRT metadata")) has_finalise = true;
    }
    try testing.expect(has_facades);
    try testing.expect(has_finalise);
}

test "the update flow wires real steps end to end" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rc = provision.RunCtx{ .prefix_path = "/tmp/x", .home = "/home" };
    const p = (try build(a, "Update", &rc)).?;
    // fetch → run → the three WinMetadata rows (shared with Reinstall) →
    // re-patch and re-integrate: six rows, all of them real
    try testing.expectEqual(@as(usize, 6), p.len);
    var real: usize = 0;
    for (p) |s| {
        if (s.run != null) real += 1;
    }
    try testing.expectEqual(@as(usize, 6), real);
    try testing.expectEqualStrings("Re-patch and re-integrate", p[p.len - 1].name);
}
