//! Installing Affinity itself (§2.10 `run_installation` / `_run_installer_and_capture`),
//! and the update flow (§2.10 `run_update` — re-run the installer over an
//! existing install, preserving the user's settings).
//!
//! The launch flow, in the Python's order: quiet the prefix, set Windows 11
//! with the prefix's own winecfg, pick the Wine that owns the prefix (system
//! Wine when it matches, the prefix's own otherwise — a mismatched build gets
//! "version mismatch" and the installer silently does nothing), then run the
//! setup and wait for it to exit, and finally `wineserver -w` so the prefix
//! is quiet before the post-install steps.
//!
//! The setup window itself is the user's part: the step raises the task's
//! waiting flag so the front end says so, exactly like the Python's
//! "the setup window opens next and waits for you" message.

const std = @import("std");
const Clock = std.Io.Clock;
const Io = std.Io;
const task_mod = @import("../core/task.zig");
const provision = @import("../wine/provision.zig");
const winetricks = @import("../wine/winetricks.zig");
const reg = @import("../wine/reg.zig");
const applog = @import("../core/applog.zig");
const paths = @import("../platform/paths.zig");
const proc_mod = @import("../platform/proc.zig");
const affinity = @import("affinity.zig");
const fetch = @import("../net/fetch.zig");
const desktop_mod = @import("desktop.zig");
const winmeta_mod = @import("winmeta.zig");
const patcher_mod = @import("patcher.zig");
const render_mod = @import("render.zig");
const pluginloader_mod = @import("pluginloader.zig");
const testing = std.testing;

pub const RunCtx = provision.RunCtx;
const paths_mod = @import("install/paths.zig");
const staging = @import("install/staging.zig");
const launch = @import("install/launch.zig");
const updaterMarkerPath = paths_mod.updaterMarkerPath;
const appLayoutFor = paths_mod.appLayoutFor;
const displayLogName = paths_mod.displayLogName;
const StagedInstaller = staging.StagedInstaller;
const stageInstaller = staging.stageInstaller;
const writeStagedInstaller = staging.writeStagedInstaller;
const readStagedInstaller = staging.readStagedInstaller;
const appInstalled = launch.appInstalled;
const v3Installed = launch.v3Installed;
const rcOf = launch.rcOf;
const firstVersionLine = launch.firstVersionLine;
const systemWineMatchesPrefix = launch.systemWineMatchesPrefix;
const installerActivity = launch.installerActivity;
const pollInstallerActivity = launch.pollInstallerActivity;
const findSetupWindow = launch.findSetupWindow;
const processInPrefix = launch.processInPrefix;
const executableOnPath = launch.executableOnPath;
const bringSetupWindowForward = launch.bringSetupWindowForward;
const runSetupWindow = launch.runSetupWindow;
const runInstallerAndWait = launch.runInstallerAndWait;
const finishLayout = launch.finishLayout;
const toWindowsPath = launch.toWindowsPath;
const zMap = launch.zMap;
const has7z = launch.has7z;
const installFromMsi = launch.installFromMsi;
pub const installer_dir_name = paths_mod.installer_dir_name;
pub const installerPath = paths_mod.installerPath;
pub const v3ExePath = paths_mod.v3ExePath;
pub const appExePath = paths_mod.appExePath;
pub const sanitizeFilename = paths_mod.sanitizeFilename;
pub const wineInstallerEntryNames = paths_mod.wineInstallerEntryNames;
pub const detectAppNameFromFilename = paths_mod.detectAppNameFromFilename;

/// Where kept installers live (§2.10): `.AffinityLinux/Installer/`.

/// The v3 (Unified) executable's path in the prefix.
/// The installed exe for the run's app — for "Add" the Unified one (§2.10's
/// affinity_v3_exe_path), for the v2 apps their per-app exe.
/// `verify_required_wine_runtimes`: no .NET 4.8 → abort before launching.
fn checkRuntimesGate(t: *task_mod.Task, rc: *const RunCtx) !void {
    if (winetricks.hasDotnet48(t.alloc, rc, t.io)) {
        t.logLine("   .NET Framework 4.8 is installed");
        return;
    }
    t.logLine("   .NET Framework 4.8 is not installed in the Wine prefix.");
    t.logLine("   Affinity's SetupUI.exe crashes without it.");
    t.logLine("   Run 'Set Up Wine' or 'Install Components' first — aborting before launching the installer.");
    return error.Failed;
}

fn checkRuntimes(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    try checkRuntimesGate(t, rcOf(t));
}

/// Resolve a user-supplied path (trim whitespace, expand leading `~`) and
/// require it to name an existing file, like Python's `override_installer_file`
/// `.strip()` + `expanduser()` + `is_file()`. Null when missing so a stale
/// override degrades into the normal download/dialog path.
fn resolveUserFile(t: *task_mod.Task, rc: *const RunCtx, raw: []const u8) ?[]const u8 {
    const home = if (rc.home.len > 0) rc.home else (paths.envValue(t.alloc, rc.environ_entries, "HOME") orelse "");
    const path = paths.expandUserPath(t.alloc, raw, home) orelse return null;
    const st = Io.Dir.cwd().statFile(t.io, path, .{}) catch return null;
    if (st.kind != .file) return null;
    return path;
}

fn overrideUserFile(t: *task_mod.Task, rc: *const RunCtx) ?[]const u8 {
    const raw = paths.envValue(t.alloc, rc.environ_entries, "AFFINITY_INSTALLER_FILE") orelse return null;
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return null;
    if (resolveUserFile(t, rc, raw)) |p| return p;
    t.logLineFmt("   AFFINITY_INSTALLER_FILE does not exist: {s} — ignoring it", .{std.mem.trim(u8, raw, " \t\r\n")});
    return null;
}

/// Kept installer first (`.AffinityLinux/Installer/`), else download into it.
fn ensureInstaller(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dest = installerPath(rc, &pbuf);
    if (dest.len == 0) return error.NameTooLong;
    // AFFINITY_INSTALLER_FILE (the manager/CLI pin) wins over the dialog and
    // downloading, like Python's override_installer_file(). A stale value
    // degrades to the normal path rather than aborting the install.
    var chosen: []const u8 = rc.dialog_file;
    if (overrideUserFile(t, rc)) |path| {
        chosen = path;
        t.logLineFmt("   using the pinned installer: {s}", .{path});
    }
    // A file chosen in the install dialog wins over downloading.
    if (chosen.len > 0) {
        _ = Io.Dir.cwd().statFile(t.io, chosen, .{}) catch {
            t.logLineFmt("   the chosen installer file does not exist: {s}", .{chosen});
            return error.FileNotFound;
        };
        if (!std.mem.eql(u8, chosen, dest)) {
            const dir = std.fs.path.dirname(dest) orelse return error.NameTooLong;
            Io.Dir.cwd().createDirPath(t.io, dir) catch {};
            Io.Dir.copyFileAbsolute(chosen, dest, t.io, .{}) catch |err| {
                t.logLineFmt("   could not use {s}: {s}", .{ chosen, @errorName(err) });
                return err;
            };
        }
        t.logLineFmt("   using the chosen installer file: {s}", .{chosen});
        return;
    }
    if (Io.Dir.cwd().access(t.io, dest, .{})) |_| {
        t.logLineFmt("   using the kept installer: {s}", .{dest});
        return;
    } else |_| {}

    const dir = std.fs.path.dirname(dest) orelse return error.NameTooLong;
    Io.Dir.cwd().createDirPath(t.io, dir) catch |err| {
        t.logLineFmt("   could not create {s}: {s}", .{ dir, @errorName(err) });
        return error.Failed;
    };
    t.logLineFmt("   {s} ← {s}", .{ affinity.installer_name, affinity.installer_url });
    var watch = fetch.MilestoneWatch{ .t = t };
    try fetch.download(t.alloc, t.io, affinity.installer_url, dest, &t.cancel_flag, .{
        .ctx = &watch,
        .onBytes = &fetch.MilestoneWatch.onBytes,
    });
    t.logLineFmt("   installer kept at {s}", .{dest});
}

// ------------------------------------------------------------ update flow -

// The update is the installer run over an existing install, then the
// runtime layers the update disturbed reinstated around it — the user's
// settings are never touched (the settings seed only adds missing files).
// Port of §2.10 `run_update` + `update_application`.

// -------------------------------------------------- custom .exe installs --

// `install_from_file` / `run_custom_installation` (§2.10): any Windows
// installer run in the prefix, with the Affinity app detected from the
// filename getting the full post-install treatment (per-app desktop entry,
// OpenCL sync, the loader for the Unified app). The file-manager handler
// drops installer paths here; the CLI answer is the same engine text prompt
// the update flow uses.

// -------------------------------------------------- custom .exe installs --

test "staged installer record round-trips" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try task_mod.Task.init(arena.allocator(), testing.io, "stage", &.{});
    defer arena.allocator().destroy(t);
    const rc = RunCtx{ .prefix_path = "/tmp/aol-stage-test", .home = "/home" };
    defer std.Io.Dir.cwd().deleteTree(testing.io, rc.prefix_path) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, rc.prefix_path);
    try writeStagedInstaller(t, &rc, .{ .copy = "/tmp/x/Affinity-x64.exe", .app_code = "Affinity", .display_name = "Affinity (Unified)" });
    const s = readStagedInstaller(t, &rc).?;
    try testing.expectEqualStrings("/tmp/x/Affinity-x64.exe", s.copy);
    try testing.expectEqualStrings("Affinity", s.app_code);
    try testing.expectEqualStrings("Affinity (Unified)", s.display_name);
    // the updater format (path only, from before the record) still reads
    {
        var mbuf: [std.fs.max_path_bytes]u8 = undefined;
        const marker = updaterMarkerPath(&rc, &mbuf).?;
        const f = try Io.Dir.cwd().createFile(testing.io, marker, .{ .truncate = true });
        defer f.close(testing.io);
        var wbuf: [64]u8 = undefined;
        var w = f.writer(testing.io, &wbuf);
        try w.interface.writeAll("/only/a/path.exe\n");
        try w.interface.flush();
    }
    const legacy = readStagedInstaller(t, &rc).?;
    try testing.expectEqualStrings("/only/a/path.exe", legacy.copy);
    try testing.expectEqualStrings("-", legacy.app_code);
    try testing.expectEqualStrings("Application", legacy.display_name);
    try testing.expect(readStagedInstaller(t, &RunCtx{ .prefix_path = "/tmp/aol-none" }) == null);
}

/// Step 1 of the update: where the new installer comes from — the manager's
/// AFFINITY_INSTALLER_FILE override, the kept copy the install cached, or
/// the user (an engine text prompt, like the Python's file chooser). The
/// runtime gate runs first: .NET 4.8 or nothing happens. The copy into the
/// prefix root and the marker file hand the resolved path to step 2.
fn fetchUpdaterStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const io = t.io;
    try checkRuntimesGate(t, rc);

    var src: ?[]const u8 = null;
    if (overrideUserFile(t, rc)) |v| {
        src = v;
        t.logLineFmt("   using the installer override: {s}", .{v});
    }
    if (src == null) {
        // The kept cache only holds the Unified v3 installer; using it for a
        // per-app update would run the wrong installer over Photo/Designer/
        // Publisher, so those apps always ask for their own installer.
        if (std.mem.eql(u8, rc.app_code, "Add")) {
            if (paths_mod.newestKeptInstaller(t.alloc, io, rc)) |kept| {
                t.logLineFmt("   using the kept installer: {s}", .{kept});
                src = kept;
            }
        }
    }
    if (src == null) {
        var tbuf: [64]u8 = undefined;
        const a = t.askPrompt(
            .text,
            std.fmt.bufPrint(&tbuf, "Update {s}", .{displayLogName(rc.app_code)}) catch "Update Affinity",
            "Enter the path of the Affinity installer (.exe) to update with.",
            &.{},
            0,
        );
        if (a.kind == .cancelled or a.text.len == 0) {
            t.logLine("   no installer given — update cancelled");
            // the user declined without the cancel token: end the task as a
            // recorded refusal, not a silent success
            t.setFailFmt("update cancelled: no installer given", .{});
            return error.Cancelled;
        }
        src = resolveUserFile(t, rc, a.text) orelse {
            t.logLineFmt("   the installer file is not there: {s}", .{std.mem.trim(u8, a.text, " \t\r\n")});
            return error.Failed;
        };
    }
    const source = src.?;
    _ = Io.Dir.cwd().statFile(io, source, .{}) catch {
        t.logLineFmt("   the installer file is not there: {s}", .{source});
        return error.Failed;
    };
    t.logLineFmt("   selected installer: {s}", .{source});
    _ = try stageInstaller(t, rc, source, rc.app_code, displayLogName(rc.app_code));
}

/// `run_update`'s launch: the shared installer machinery over the copied
/// installer, then the copy deleted and the Wine menu entries the updater
/// created removed (they would double up ours).
fn runUpdaterStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const io = t.io;
    const staged = readStagedInstaller(t, rc) orelse {
        t.logLine("   no installer was staged — run the first update step again");
        return error.Failed;
    };
    Io.Dir.cwd().access(io, staged.copy, .{}) catch {
        t.logLineFmt("   the staged installer is gone: {s}", .{staged.copy});
        return error.Failed;
    };

    // the staged copy and marker are spent either way — Python's run_update
    // unlinks the installer after the updater exits, success or not
    defer {
        Io.Dir.cwd().deleteFile(io, staged.copy) catch {};
        var mbuf: [std.fs.max_path_bytes]u8 = undefined;
        if (updaterMarkerPath(rc, &mbuf)) |marker| Io.Dir.cwd().deleteFile(io, marker) catch {};
    }
    try runInstallerAndWait(t, rc, staged.copy);
    t.logLine("   installer copy removed");

    // the updater writes its own menu items; ours were made earlier and the
    // two would double up (§ run_update's wine-entry cleanup)
    removeWineInstallerEntries(t, rc, staged.display_name);
}

/// Remove the Wine-created menu entries for this display name (plus the
/// generic Affinity.desktop when the name is not the Unified app).
pub fn removeWineInstallerEntries(t: *task_mod.Task, rc: *const RunCtx, display_name: []const u8) void {
    const alloc = t.alloc;
    const io = t.io;
    const home = rc.home;
    if (home.len == 0) return;
    const wine_progs_dir = std.fmt.allocPrint(alloc, "{s}/.local/share/applications/wine/Programs", .{home}) catch return;
    var removed: usize = 0;
    for (wineInstallerEntryNames(display_name)) |name| {
        const entry = std.fmt.allocPrint(alloc, "{s}/{s}", .{ wine_progs_dir, name }) catch continue;
        defer alloc.free(entry);
        if (Io.Dir.cwd().deleteFile(io, entry)) {
            t.logLineFmt("   removed Wine desktop entry: {s}", .{name});
            removed += 1;
        } else |_| {}
    }
    if (std.mem.indexOf(u8, display_name, "Unified") == null) {
        const generic = std.fmt.allocPrint(alloc, "{s}/Affinity.desktop", .{wine_progs_dir}) catch return;
        if (Io.Dir.cwd().deleteFile(io, generic)) {
            t.logLine("   removed Wine desktop entry: Affinity.desktop");
            removed += 1;
        } else |_| {}
    }
    if (removed > 0) {
        t.logLineFmt("   cleaned up {d} Wine desktop entr{s}", .{ removed, if (removed == 1) "y" else "ies" });
    }
}

/// Step 3, `run_update`'s tail: the settings seed, the settings-DLL patch,
/// and — for the Unified app with Affinity.exe present — the facades, the
/// affinity:// handler and a fresh ngen (the update replaced the assemblies
/// the old native images were made from).
fn reintegrateStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);

    // the settings seed and the DLL patch are the Unified app's update tail
    // (§ run_update: only when "Unified" is in the display name)
    if (!std.mem.eql(u8, rc.app_code, "Add")) {
        t.logLineFmt("   {s} has no settings seed or DLL patch — only the Unified app does", .{displayLogName(rc.app_code)});
        return;
    }
    // the settings seed only adds missing files, so the user's preferences
    // come out of the update intact
    patcher_mod.installAffinitySettings(t, rc) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: the settings seed was skipped ({s})", .{@errorName(err)});
    };
    t.logLine("   patching the settings-saving DLL…");
    patcher_mod.patchAffinityDll(t, rc) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   settings fix patch was skipped or failed ({s}) — settings may save to a .bak file", .{@errorName(err)});
    };

    if (!v3Installed(t, rc)) {
        t.logLine("   Affinity.exe is not in the prefix — skipping the facades, handler and recompile");
        return;
    }
    winmeta_mod.steps.winrt_facades.run.?(t, null) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: WinRT facades reinstall skipped ({s})", .{@errorName(err)});
    };
    desktop_mod.createAffinityUrlHandler(t, rc) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: affinity:// handler not re-registered ({s})", .{@errorName(err)});
    };
    t.logLine("   recompiling the app to native code (the update replaced its assemblies)…");
    winmeta_mod.steps.ngen.run.?(t, null) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: ngen skipped ({s}) — first start may be slower", .{@errorName(err)});
    };
}

// ---------------------------------------------------- custom install steps -

/// Step 1 of a custom install (`install_from_file`): pick the installer —
/// the manager's AFFINITY_INSTALLER_FILE override or the engine text prompt
/// (the Python opens a file chooser) — detect the Affinity app from the
/// filename, stage the sanitized copy and the record for the next steps.
fn fetchCustomStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    try checkRuntimesGate(t, rc);

    var source: ?[]const u8 = null;
    if (overrideUserFile(t, rc)) |v| {
        source = v;
        t.logLineFmt("   using the installer override: {s}", .{v});
    }
    if (source == null and rc.dialog_file.len > 0) {
        const chosen = std.mem.trim(u8, rc.dialog_file, " \t\r\n");
        if (chosen.len > 0) {
            source = resolveUserFile(t, rc, chosen);
            if (source) |p| {
                t.logLineFmt("   using the chosen installer file: {s}", .{p});
            } else {
                t.logLineFmt("   the chosen installer file does not exist: {s}", .{chosen});
                return error.FileNotFound;
            }
        }
    }
    if (source == null) {
        const a = t.askPrompt(
            .text,
            "Install an Application",
            "Enter the path of the installer (.exe) to run in the prefix.",
            &.{},
            0,
        );
        if (a.kind == .cancelled or a.text.len == 0) {
            t.logLine("   installation cancelled");
            t.setFailFmt("installation cancelled: no installer given", .{});
            return error.Cancelled;
        }
        source = resolveUserFile(t, rc, a.text) orelse {
            t.logLineFmt("   the installer file is not there: {s}", .{std.mem.trim(u8, a.text, " \t\r\n")});
            return error.Failed;
        };
    }
    const path = source.?;
    _ = Io.Dir.cwd().statFile(t.io, path, .{}) catch {
        t.logLineFmt("   the installer file is not there: {s}", .{path});
        return error.Failed;
    };
    t.logLineFmt("   selected installer: {s}", .{path});

    const base = std.fs.path.basename(path);
    const app_code = detectAppNameFromFilename(t.alloc, base);
    if (app_code) |code| {
        t.logLineFmt("   detected: {s} (from filename: {s})", .{ displayLogName(code), base });
        t.logLineFmt("   will automatically create the desktop entry for {s}", .{displayLogName(code)});
    } else {
        t.logLineFmt("   warning: could not detect an Affinity app from filename: {s}", .{base});
        t.logLine("   a desktop entry will not be created automatically for non-Affinity apps");
    }
    _ = try stageInstaller(t, rc, path, app_code orelse "-", displayLogName(app_code orelse ""));
}

/// Step 2: the same launch machinery over the staged installer. For the
/// Unified app whose setup did not produce Affinity.exe, the MSI package
/// inside the setup file installs it directly (no question here — the
/// custom flow decided by filename that this is the app being installed).
fn runCustomStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const staged = readStagedInstaller(t, rc) orelse {
        t.logLine("   no installer was staged — run the first step again");
        return error.Failed;
    };
    Io.Dir.cwd().access(t.io, staged.copy, .{}) catch {
        t.logLineFmt("   the staged installer is gone: {s}", .{staged.copy});
        return error.Failed;
    };

    t.logLine("   launching the installer with the prefix's Wine…");
    t.logLine("   follow the installation wizard in the window that opens");
    try runInstallerAndWait(t, rc, staged.copy);

    // the staged copy stays (the Python's cleanup is commented out there too —
    // the MSI fallback below may still need it)
    if (std.mem.eql(u8, staged.app_code, "Add") and !v3Installed(t, rc)) {
        t.logLine("   the Affinity setup finished without installing Affinity");
        // Python install_affinity_v3_from_msi always asks before extracting
        // and installing the embedded MSI, including in the custom-install flow.
        const ans = t.askPrompt(
            .question,
            "Install Affinity from its MSI package?",
            "The Affinity setup finished, but Affinity.exe is not in C:\\Program Files\\Affinity\\Affinity. The setup window crashes on some Wine builds, such as the Wine 10.0 in Ubuntu 26.04.\n\nThe setup file contains the MSI package that the setup window installs. This installer can install it into the default folder. It needs about 700 MB of temporary space in the prefix.\n\nInstall Affinity this way? If you closed the setup yourself or chose another folder, choose No.",
            &.{ "Yes", "No" },
            1,
        );
        if (ans.kind == .cancelled) return error.Cancelled;
        if (!ans.eqlStr("Yes")) {
            t.logLine("   MSI installation declined");
            t.logLine("   Affinity was not installed. If the setup window crashed, run the installation again and choose Yes.");
            return error.Failed;
        }
        try installFromMsi(t, rc, staged.copy);
        if (!v3Installed(t, rc)) {
            t.logLine("   msiexec did not install Affinity — see affinity-msi.log in the prefix");
            return error.Failed;
        }
        t.logLine("   Affinity installed from its MSI package");
    }
}

/// Step 3: the per-app integration (`run_custom_installation`'s tail: the
/// Wine-10-era restores are skipped on 11.18+, OpenCL sync when enabled,
/// the desktop entry, and for the Unified app the facades, handler, ngen,
/// the plugin loader and the shadowing-winmd check).
/// `end_install_session`: stop the Wine processes an install leaves running
/// in the prefix, unless Affinity (or its hook) is running there.
fn endInstallSession(t: *task_mod.Task, rc: *const RunCtx) void {
    const pids = proc_mod.prefixPids(t.alloc, t.io, rc.prefix_path) catch return;
    defer if (pids.len > 0) t.alloc.free(pids);
    for (pids) |pid| {
        const comm = proc_mod.processComm(t.alloc, t.io, pid) orelse continue;
        defer t.alloc.free(comm);
        if (std.mem.eql(u8, comm, "Affinity.exe") or std.mem.eql(u8, comm, "AffinityHook.ex") or
            std.mem.eql(u8, comm, "AffinityHook.exe") or std.mem.startsWith(u8, comm, "AffinityHook"))
        {
            t.logLine("   Affinity is running in the prefix: its Wine session is left as it is");
            return;
        }
    }
    var env = provision.baseEnv(t.alloc, rc) catch return;
    defer env.deinit();
    t.logLine("   ending the install's Wine session (Affinity starts its own on launch)");
    _ = proc_mod.stopPrefixWineProcesses(t, &env, 8);
}

fn integrateCustomStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const staged = readStagedInstaller(t, rc) orelse {
        t.logLine("   nothing was staged — run the earlier steps first");
        return error.Failed;
    };
    defer {
        var mbuf: [std.fs.max_path_bytes]u8 = undefined;
        if (updaterMarkerPath(rc, &mbuf)) |marker| Io.Dir.cwd().deleteFile(t.io, marker) catch {};
    }

    // WinMetadata restore / wintypes.dll setup: only for Wine 9.14/10.10
    t.logLine("   WinMetadata restore and wintypes.dll setup are not needed on Wine 11.18 and later");

    if (std.mem.eql(u8, staged.app_code, "-")) {
        t.logLineFmt("   {s} installation completed — no Affinity app was detected, so there is no desktop entry step", .{staged.display_name});
        return;
    }

    const code = staged.app_code;
    t.logLineFmt("   detected Affinity app: {s} — configuring…", .{staged.display_name});

    const layout = appLayoutFor(code) orelse return error.Failed;
    // OpenCL sync for Affinity apps, when enabled (§ configure_opencl)
    render_mod.configureOpenclForApp(t, rc, layout.dir_name) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: GPU runtime sync skipped ({s})", .{@errorName(err)});
    };

    var abuf: [std.fs.max_path_bytes]u8 = undefined;
    const app_path = std.fmt.bufPrint(&abuf, "{s}/drive_c/Program Files/Affinity/{s}/{s}", .{ rc.prefix_path, layout.dir_name, layout.exe }) catch return error.NameTooLong;
    _ = Io.Dir.cwd().statFile(t.io, app_path, .{}) catch {
        t.logLineFmt("   warning: application not found at the expected path: {s}", .{app_path});
        t.logLine("   the desktop entry will not be created automatically");
        return;
    };
    t.logLineFmt("   found the application at: {s}", .{app_path});

    const app_dir = std.fs.path.dirname(app_path).?;
    if (std.mem.eql(u8, code, "Add")) {
        winmeta_mod.steps.winrt_facades.run.?(t, null) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: WinRT facades skipped ({s})", .{@errorName(err)});
        };
        desktop_mod.createAffinityUrlHandler(t, rc) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: affinity:// handler not registered ({s})", .{@errorName(err)});
        };
        winmeta_mod.steps.ngen.run.?(t, null) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: ngen skipped ({s})", .{@errorName(err)});
        };
        winmeta_mod.steps.webview2.run.?(t, null) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: the WebView2 runtime check failed ({s})", .{@errorName(err)});
        };
        // the document types are only claimed once the handler is in place
        desktop_mod.installFileManagerHandler(t, rc) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: file-manager handler skipped ({s})", .{@errorName(err)});
        };
    } else {
        // Python precompiles the v2 app's own exe (precompile_affinity(app_path))
        winmeta_mod.precompileAffinity(t, rc, code) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: ngen skipped ({s})", .{@errorName(err)});
        };
    }
    _ = app_dir;

    desktop_mod.createDesktopEntry(t, rc, if (std.mem.eql(u8, code, "Add")) "Affinity" else code) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   error creating the desktop entry: {s}", .{@errorName(err)});
    };

    if (std.mem.eql(u8, code, "Add")) {
        t.logLine("   running AffinityPluginLoader + WineFix install…");
        pluginloader_mod.steps.fetch_release.run.?(t, null) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: the plugin loader was skipped ({s})", .{@errorName(err)});
        };
        pluginloader_mod.steps.install_files.run.?(t, null) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: the plugin loader was skipped ({s})", .{@errorName(err)});
        };
        pluginloader_mod.steps.desktop_hook.run.?(t, null) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: the desktop entry could not be re-pointed at the hook ({s})", .{@errorName(err)});
        };
        // last, after everything that can boot the prefix (§2.9 winmd order)
        _ = winmeta_mod.clearShadowingWinmds(t, rc);
    }
    endInstallSession(t, rc);
    t.logLineFmt("   {s} installation completed", .{staged.display_name});
    t.logLine("   You can now launch it from your application menu.");
}

/// A UNIX path as Wine sees it: `winepath -w` when available, else the Z:
/// mapping (`_to_windows_path`).
/// `install_affinity_v3_from_msi`: extract the MSI from the setup file with
/// 7z, then install it with the prefix's own msiexec. `installer_override`
/// (the custom-install flow's staged copy) wins over the kept installer.
pub const steps = struct {
    pub const check_runtimes = task_mod.Step{
        .name = "Check the prefix is ready",
        .kind = .real,
        .expected_s = 5,
        .run = &checkRuntimes,
    };
    pub const ensure_installer = task_mod.Step{
        .name = "Download Affinity",
        .kind = .real,
        .expected_s = 400,
        .run = &ensureInstaller,
    };
    pub const setup_window = task_mod.Step{
        .name = "Affinity setup window",
        .kind = .real,
        .expected_s = 900,
        .run = &runSetupWindow,
    };
    pub const check_installed = task_mod.Step{
        .name = "Finish the app layout (MSI)",
        .kind = .real,
        .expected_s = 120,
        .run = &finishLayout,
    };
    pub const fetch_updater = task_mod.Step{
        .name = "Fetch the new installer",
        .kind = .real,
        .expected_s = 60,
        .run = &fetchUpdaterStep,
    };
    pub const run_updater = task_mod.Step{
        .name = "Run the updater",
        .kind = .real,
        .expected_s = 600,
        .run = &runUpdaterStep,
    };
    pub const reintegrate = task_mod.Step{
        .name = "Re-patch and re-integrate",
        .kind = .real,
        .expected_s = 120,
        .run = &reintegrateStep,
    };
    pub const fetch_custom = task_mod.Step{
        .name = "Pick the custom installer",
        .kind = .real,
        .expected_s = 60,
        .run = &fetchCustomStep,
    };
    pub const run_custom = task_mod.Step{
        .name = "Install from the file",
        .kind = .real,
        .expected_s = 900,
        .run = &runCustomStep,
    };
    pub const integrate_custom = task_mod.Step{
        .name = "Integrate the installed app",
        .kind = .real,
        .expected_s = 120,
        .run = &integrateCustomStep,
    };
};

