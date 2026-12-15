//! Installer launch, setup-window watching, activity polling, MSI fallback.

const std = @import("std");
const Clock = std.Io.Clock;
const Io = std.Io;
const task_mod = @import("../../core/task.zig");
const provision = @import("../../wine/provision.zig");
const winetricks = @import("../../wine/winetricks.zig");
const reg = @import("../../wine/reg.zig");
const applog = @import("../../core/applog.zig");
const proc_mod = @import("../../platform/proc.zig");
const affinity = @import("../affinity.zig");
const paths = @import("../../platform/paths.zig");
const paths_mod = @import("paths.zig");
const staging = @import("staging.zig");
const RunCtx = provision.RunCtx;

const installerPath = paths_mod.installerPath;
const appExePath = paths_mod.appExePath;
const v3ExePath = paths_mod.v3ExePath;
const appLayoutFor = paths_mod.appLayoutFor;
const displayLogName = paths_mod.displayLogName;
const updaterMarkerPath = paths_mod.updaterMarkerPath;
const keepInstaller = paths_mod.keepInstaller;
const readStagedInstaller = staging.readStagedInstaller;

pub fn appInstalled(t: *task_mod.Task, rc: *const RunCtx) bool {
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = appExePath(rc, &pbuf);
    Io.Dir.cwd().access(t.io, exe, .{}) catch return false;
    return true;
}


pub fn v3Installed(t: *task_mod.Task, rc: *const RunCtx) bool {
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = v3ExePath(rc, &pbuf);
    Io.Dir.cwd().access(t.io, exe, .{}) catch return false;
    return true;
}


pub fn rcOf(t: *task_mod.Task) *const RunCtx {
    return @ptrCast(@alignCast(t.run_ctx.?));
}


pub fn firstVersionLine(alloc: std.mem.Allocator, out: []u8) !?[]const u8 {
    const trimmed = std.mem.trim(u8, out, " \r\n\t");
    if (trimmed.len == 0) return null;
    const nl = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
    return try alloc.dupe(u8, trimmed[0..nl]);
}


pub fn systemWineMatchesPrefix(t: *task_mod.Task, rc: *const RunCtx) !bool {
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const own = winetricks.prefixWinePath(rc, &wbuf) orelse return true;
    Io.Dir.cwd().access(t.io, own, .{}) catch return true; // no prefix Wine: system is all there is

    var env = try provision.baseEnv(t.alloc, rc);
    defer env.deinit();

    const sys_out = t.captureCommand(&.{ "wine", "--version" }, .{ .raw = .fromSeconds(30), .clock = .awake }, null) catch return false;
    defer t.alloc.free(sys_out);
    const own_out = t.captureCommand(&.{ own, "--version" }, .{ .raw = .fromSeconds(30), .clock = .awake }, &env) catch return false;
    defer t.alloc.free(own_out);

    const sys_v = (try firstVersionLine(t.alloc, sys_out)) orelse return false;
    defer t.alloc.free(sys_v);
    const own_v = (try firstVersionLine(t.alloc, own_out)) orelse return false;
    defer t.alloc.free(own_v);
    return std.mem.eql(u8, sys_v, own_v);
}


/// Python `_has_installer_activity` text heuristic (split out for tests):
/// the full ps table is searched — truncating it to 8 KiB missed the Wine
/// processes on a busy desktop, so a running setup looked dead and the launch
/// loop started a second Affinity installer.
pub fn psTextHasInstallerActivity(text_lower: []const u8, installer_name_lower: []const u8) bool {
    if (std.mem.indexOf(u8, text_lower, "wine") == null) return false;
    const patterns = [_][]const u8{ installer_name_lower, "setup", "msiexec", "install", ".msi", ".exe" };
    for (patterns) |p| {
        if (p.len > 0 and std.mem.indexOf(u8, text_lower, p) != null) return true;
    }
    return false;
}

pub fn installerActivity(t: *task_mod.Task, installer_name: []const u8) bool {
    const out = t.captureCommand(&.{ "ps", "-eo", "pid,command" }, .{ .raw = .fromSeconds(20), .clock = .awake }, null) catch return false;
    defer t.alloc.free(out);
    // Lower-case the WHOLE output. `ps -eo pid,command` on a normal desktop is
    // tens of KiB; the old 8 KiB cap cut off the processes it was looking for.
    const text = lowerText(t.alloc, out);
    if (text.len == 0) return false;
    var name_buf: [256]u8 = undefined;
    const lname = if (installer_name.len <= name_buf.len)
        std.ascii.lowerString(name_buf[0..installer_name.len], installer_name)
    else
        installer_name;
    return psTextHasInstallerActivity(text, lname);
}


pub fn pollInstallerActivity(t: *task_mod.Task, installer_name: []const u8) bool {
    var i: u32 = 0;
    while (i < 30) : (i += 1) {
        if (t.cancel_flag.load(.acquire)) return false;
        if (installerActivity(t, installer_name)) return true;
        Clock.Duration.sleep(.{ .raw = .fromMilliseconds(100), .clock = .awake }, t.io) catch return false;
    }
    return false;
}


pub fn findSetupWindow(t: *task_mod.Task, rc: *const RunCtx) ?[]const u8 {
    const out = t.captureCommand(&.{ "xdotool", "search", "--name", "^Affinity$" }, .{ .raw = .fromSeconds(10), .clock = .awake }, null) catch return null;
    defer t.alloc.free(out);
    var it = std.mem.tokenizeAny(u8, out, " \r\n\t");
    while (it.next()) |win| {
        var abuf: [64]u8 = undefined;
        const argv = [_][]const u8{ "xdotool", "getwindowpid", win };
        const pout = t.captureCommand(&argv, .{ .raw = .fromSeconds(10), .clock = .awake }, null) catch continue;
        defer t.alloc.free(pout);
        const pid_text = std.mem.trim(u8, pout, " \r\n\t");
        const pid = std.fmt.parseInt(i32, pid_text, 10) catch continue;
        if (!processInPrefix(t, rc, pid, &abuf)) continue;
        return t.alloc.dupe(u8, win) catch null;
    }
    return null;
}


pub fn processInPrefix(t: *task_mod.Task, rc: *const RunCtx, pid: i32, buf: []u8) bool {
    const path = std.fmt.bufPrint(buf, "/proc/{d}/environ", .{pid}) catch return false;
    // /proc files stat as zero-length — read by streaming loop
    var file = Io.Dir.cwd().openFile(t.io, path, .{}) catch return false;
    defer file.close(t.io);
    var list: std.ArrayList(u8) = .empty;
    var rbuf: [4096]u8 = undefined;
    const slices = [_][]u8{&rbuf};
    while (list.items.len < 65536) {
        const n = file.readStreaming(t.io, &slices) catch break;
        if (n == 0) break;
        list.appendSlice(t.alloc, rbuf[0..n]) catch break;
    }
    defer list.deinit(t.alloc);
    var wanted_buf: [std.fs.max_path_bytes]u8 = undefined;
    const wanted = std.fmt.bufPrint(&wanted_buf, "WINEPREFIX={s}", .{rc.prefix_path}) catch return false;
    var env_it = std.mem.splitScalar(u8, list.items, 0);
    while (env_it.next()) |v| {
        const a = std.mem.trimEnd(u8, v, "/");
        const b = std.mem.trimEnd(u8, wanted, "/");
        if (std.mem.eql(u8, a, b)) return true;
    }
    return false;
}


pub fn executableOnPath(t: *task_mod.Task, name: []const u8) bool {
    const rc = rcOf(t);
    var path_val: ?[]const u8 = null;
    for (rc.environ_entries) |entry| {
        const s = std.mem.span(entry);
        if (std.mem.startsWith(u8, s, "PATH=")) {
            path_val = s[5..];
            break;
        }
    }
    const path_dirs = path_val orelse "/usr/local/bin:/usr/bin:/bin";
    var it = std.mem.splitScalar(u8, path_dirs, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch continue;
        const st = Io.Dir.cwd().statFile(t.io, p, .{}) catch continue;
        if (st.kind == .file and (st.permissions.toMode() & 0o111) != 0) return true;
    }
    return false;
}


pub fn markSetupWaiting(t: *task_mod.Task) void {
    t.setWaiting(true);
    t.logLine("   Waiting for you: click Install in Affinity's setup window (it may open behind this one)");
}

pub fn bringSetupWindowForward(t: *task_mod.Task, rc: *const RunCtx, stop: *const std.atomic.Value(bool)) void {
    if (!executableOnPath(t, "xdotool")) {
        if (!stop.load(.acquire) and !t.cancel_flag.load(.acquire)) markSetupWaiting(t);
        applog.info("setup window watcher skipped: xdotool not found (Wayland driver or not installed)", .{});
        return;
    }
    var window: ?[]const u8 = null;
    var waited: u32 = 0;
    while (waited < 60) : (waited += 1) {
        if (t.cancel_flag.load(.acquire) or stop.load(.acquire)) return;
        // the flag flips as soon as the window exists, not only after the minute
        if (findSetupWindow(t, rc)) |w| {
            window = w;
            break;
        }
        Clock.Duration.sleep(.{ .raw = .fromSeconds(1), .clock = .awake }, t.io) catch return;
    }
    if (stop.load(.acquire) or t.cancel_flag.load(.acquire)) return;
    // Python _bring_setup_window_forward: mark the step waiting whether or
    // not xdotool found the window.
    markSetupWaiting(t);
    if (window) |w| {
        defer t.alloc.free(w);
        const argv = [_][]const u8{ "xdotool", "windowactivate", w };
        t.runBestEffort(&argv, .{ .raw = .fromSeconds(10), .clock = .awake }, null);
        t.logLine("   brought Affinity's setup window to the front");
        applog.info("setup window '{s}' raised", .{w});
    } else {
        applog.info("setup window not found in 60s — waiting flag set", .{});
    }
}


pub fn runSetupWindow(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const installer = installerPath(rc, &pbuf);
    Io.Dir.cwd().access(t.io, installer, .{}) catch {
        t.logLine("   no installer to run — download it first");
        return error.Failed;
    };
    try runInstallerAndWait(t, rc, installer);
}


fn lowerText(alloc: std.mem.Allocator, text: []const u8) []const u8 {
    const out = alloc.alloc(u8, text.len) catch return "";
    for (text, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

pub fn runInstallerAndWait(t: *task_mod.Task, rc: *const RunCtx, installer: []const u8) !void {
    var env = try provision.baseEnv(t.alloc, rc);
    defer env.deinit();
    // The installer writes the host's fixed-name entries; keep Wine's menu
    // builder from adding its own while it runs.
    {
        const existing = env.get("WINEDLLOVERRIDES") orelse "";
        const merged = try std.fmt.allocPrint(t.alloc, "{s};winemenubuilder.exe=d", .{if (existing.len > 0) existing else ""});
        defer t.alloc.free(merged);
        try env.put("WINEDLLOVERRIDES", merged);
    }
    try env.put("WINEDEBUG", "-all");

    // quiet the prefix first: a wedged process would make winecfg queue
    // (Python stop_prefix_wine_processes before launching an installer)
    _ = proc_mod.stopPrefixWineProcesses(t, &env, 20);
    {
        const argv = [_][]const u8{ "wineserver", "-k" };
        t.runBestEffort(&argv, .{ .raw = .fromSeconds(30), .clock = .awake }, &env);
    }

    // renderer before the Windows version (Python _finish_wine_configuration order)
    try winetricks.ensureVulkanRenderer(t, rc);

    // Windows 11 before installing, with the prefix's own winecfg
    {
        var wbuf: [std.fs.max_path_bytes]u8 = undefined;
        const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse "winecfg";
        const cfg = std.fs.path.dirname(wine_bin).?;
        var cbuf: [std.fs.max_path_bytes]u8 = undefined;
        const winecfg = std.fmt.bufPrint(&cbuf, "{s}/winecfg", .{cfg}) catch "winecfg";
        const use: []const u8 = if (Io.Dir.cwd().access(t.io, winecfg, .{})) |_| winecfg else |_| "winecfg";
        const argv = [_][]const u8{ use, "-v", "win11" };
        t.runBestEffort(&argv, .{ .raw = .fromSeconds(120), .clock = .awake }, &env);
        t.logLine("   Windows version set to 11");
    }

    // which Wine drives the install
    const matches = try systemWineMatchesPrefix(t, rc);
    var wbuf2: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin: []const u8 = if (matches) blk: {
        t.logLine("   using system Wine for the installation");
        break :blk "wine";
    } else blk: {
        const own = winetricks.prefixWinePath(rc, &wbuf2) orelse "wine";
        t.logLine("   system Wine does not match this prefix — using the prefix's own Wine");
        break :blk own;
    };

    // the window watcher runs alongside (window raising needs xdotool on
    // X11/XWayland; on Wine's Wayland driver it returns immediately). The
    // defer guarantees it is stopped and joined on EVERY exit path — an
    // unjoined watcher used the freed Task/arena after a failed install and
    // crashed with SIGSEGV.
    var watcher_stop = std.atomic.Value(bool).init(false);
    var watcher = std.Io.async(t.io, bringSetupWindowForward, .{ t, rc, &watcher_stop });
    var watcher_joined = false;
    defer if (!watcher_joined) {
        watcher_stop.store(true, .release);
        _ = watcher.cancel(t.io);
        watcher.await(t.io);
    };

    // Affinity installers print nothing while they work (WINEDEBUG silenced):
    // a very long leash. A quick-exit (the Python's "returned unrealistically
    // fast") is polled for activity before it counts as success — the
    // version-mismatch refusal exits in under two seconds looking successful.
    const stall: std.Io.Clock.Duration = .{ .raw = .fromSeconds(3600), .clock = .awake };
    const installer_name = std.fs.path.basename(installer);
    const name_lower = lowerText(t.alloc, installer_name);
    const is_affinity = std.mem.indexOf(u8, name_lower, "affinity") != null;
    const launch_direct = [_][]const []const u8{
        &.{ wine_bin, installer },
        &.{ wine_bin, "start", "/wait", "/unix", installer },
    };
    const launch_start = [_][]const []const u8{
        &.{ wine_bin, "start", "/wait", "/unix", installer },
        &.{ wine_bin, installer },
    };
    const attempts: []const []const []const u8 = if (is_affinity) &launch_direct else &launch_start;
    var launched = false;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.alloc);
    for (attempts, 1..) |argv, idx| {
        out.clearRetainingCapacity();
        t.logLineFmt("   running the installer (attempt {d})", .{idx});
        const t0 = std.Io.Timestamp.now(t.io, .awake);
        var attempt_err: ?anyerror = null;
        t.runCommandEnvCapture(argv, stall, &env, null, &out) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            attempt_err = err;
        };
        const dt_s = @as(f64, @floatFromInt(t0.durationTo(std.Io.Timestamp.now(t.io, .awake)).nanoseconds)) / std.time.ns_per_s;
        const txt = lowerText(t.alloc, out.items);
        if (std.mem.indexOf(u8, txt, "version mismatch") != null) {
            t.logLine("   Wine client/server version mismatch — the installer could not attach to this prefix and did not run");
            applog.err("installer '{s}': Wine version mismatch — refusing to continue", .{installer_name});
            return error.Failed;
        }
        if (attempt_err) |err| {
            if (err == error.Stalled) {
                t.logLine("   the installer stopped responding and was stopped — not starting another copy");
                applog.err("installer '{s}' stalled after {d:.1}s", .{ installer_name, dt_s });
                return error.Failed;
            }
            // The attempt itself failed: is the installer running anyway?
            Clock.Duration.sleep(.{ .raw = .fromSeconds(2), .clock = .awake }, t.io) catch {};
            if (pollInstallerActivity(t, installer_name)) {
                t.logLine("   installer is running despite the error, continuing…");
                launched = true;
                break;
            }
            // Only a quick failure is a sign the launch mode did not work. A
            // run that lasted real seconds already opened the installer's
            // window; launching the fallback then puts a SECOND installer up
            // (maintenance "Repair / Uninstall") while the first is still on
            // screen. Let finishLayout inspect/fail instead.
            if (dt_s >= 5.0) {
                t.logLineFmt("   the installer ran for {d:.1}s and exited with an error — not starting another copy", .{dt_s});
                applog.warn("installer '{s}' ran {d:.1}s then {s}; not retrying the other launch mode", .{ installer_name, dt_s, @errorName(err) });
                launched = true;
                break;
            }
            t.logLine("   that attempt did not run — trying the fallback");
            continue;
        }
        if (std.mem.indexOf(u8, txt, "unhandled exception") != null or std.mem.indexOf(u8, txt, "winedbg") != null) {
            t.logLine("   Wine debugger exception detected, checking if the installer is running...");
            Clock.Duration.sleep(.{ .raw = .fromSeconds(3), .clock = .awake }, t.io) catch {};
            if (pollInstallerActivity(t, installer_name)) {
                t.logLine("   installer is running despite the exception message, continuing...");
                launched = true;
                break;
            }
            if (dt_s >= 5.0) {
                t.logLineFmt("   the installer ran for {d:.1}s and hit a Wine debugger exception — not starting another copy", .{dt_s});
                launched = true;
                break;
            }
        }
        if (dt_s < 5.0) {
            t.logLineFmt("   the installer exited quickly ({d:.1}s). Polling for activity…", .{dt_s});
            applog.warn("installer '{s}' exited after {d:.1}s — quick-exit poll", .{ installer_name, dt_s });
            if (pollInstallerActivity(t, installer_name)) {
                launched = true;
                break;
            }
            t.logLine("   no installer activity — trying the fallback");
            continue;
        }
        // The process ran for real (exit 0, many seconds). Do NOT launch it
        // a second time just because it has already exited or because Wine
        // printed a benign driver warning ("failed to create dri2 screen"):
        // the setup window's launcher can exit while its UI process is still
        // running, and re-running the installer starts a second copy (seen as
        // the maintenance "Repair / Uninstall" dialog). `wineserver -w` below
        // waits for the real setup process; finishLayout checks whether the
        // app actually landed (and offers the MSI fallback).
        if (installerActivity(t, installer_name)) {
            t.logLine("   the installer launcher exited; its Wine process is still running — waiting for it");
        } else {
            t.logLine("   the installer exited; checking the result in the prefix");
        }
        applog.info("installer '{s}' finished after {d:.1}s; not retrying the other launch mode", .{ installer_name, dt_s });
        launched = true;
        break;
    }
    if (!launched) {
        t.logLine("   the installer could not be started under either launch mode");
        applog.err("installer '{s}' failed both launch modes (mismatch or bad exe)", .{installer_name});
        return error.Failed;
    }

    // The installer process has ended; stop/join the window watcher now.
    watcher_stop.store(true, .release);
    _ = watcher.cancel(t.io);
    watcher.await(t.io);
    watcher_joined = true;

    // let every child process finish before the post-install steps
    t.logLine("   waiting for Wine processes to finish (wineserver -w)…");
    const argv_w = [_][]const u8{ "wineserver", "-w" };
    t.runBestEffort(&argv_w, stall, &env);
}
pub fn finishLayout(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    // the Unified app: its setup can crash without installing anything, so
    // the MSI package inside the setup file is the fallback (with its
    // question dialog as an engine prompt). The v2 apps (Photo/Designer/
    // Publisher) are their own installers — no embedded MSI to fall back
    // on, so a missing exe here is an honest failure.
    if (!std.mem.eql(u8, rc.app_code, "Add")) {
        if (appInstalled(t, rc)) {
            t.logLineFmt("   {s} is installed in the prefix", .{displayLogName(rc.app_code)});
            t.logLine("   You can now launch it from your application menu.");
            return;
        }
        var ebuf: [std.fs.max_path_bytes]u8 = undefined;
        t.logLineFmt("   the installer did not put {s} in the prefix (looked for {s})", .{ displayLogName(rc.app_code), appExePath(rc, &ebuf) });
        return error.Failed;
    }
    if (v3Installed(t, rc)) {
        keepInstaller(t, rc);
        t.logLine("   You can now launch it from your application menu.");
        return;
    }

    const a = t.askPrompt(
        .question,
        "Install Affinity from its MSI package?",
        "The Affinity setup finished, but Affinity.exe is not in C:\\Program Files\\Affinity\\Affinity. The setup window crashes on some Wine builds, such as the Wine 10.0 in Ubuntu 26.04.\n\nThe setup file contains the MSI package that the setup window installs. This installer can install it into the default folder. It needs about 700 MB of temporary space in the prefix.\n\nInstall Affinity this way? If you closed the setup yourself or chose another folder, choose No.",
        &.{ "Yes", "No" },
        1,
    );
    if (a.kind == .cancelled) return error.Cancelled;
    if (!a.eqlStr("Yes")) {
        t.logLine("   MSI installation declined");
        t.logLine("   Affinity was not installed. If the setup window crashed, run the installation again and choose Yes.");
        return error.Failed;
    }
    try installFromMsi(t, rc, null);
    if (v3Installed(t, rc)) {
        t.logLine("   Affinity installed from its MSI package");
        keepInstaller(t, rc);
        return;
    }
    t.logLine("   msiexec did not install Affinity — see affinity-msi.log in the prefix");
    return error.Failed;
}


pub fn toWindowsPath(t: *task_mod.Task, rc: *const RunCtx, path: []const u8, buf: []u8) []const u8 {
    var env = provision.baseEnv(t.alloc, rc) catch return zMap(path, buf);
    defer env.deinit();
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse return zMap(path, buf);
    const wine_dir = std.fs.path.dirname(wine_bin) orelse return zMap(path, buf);
    var wpbuf: [std.fs.max_path_bytes]u8 = undefined;
    const winepath = std.fmt.bufPrint(&wpbuf, "{s}/winepath", .{wine_dir}) catch return zMap(path, buf);
    Io.Dir.cwd().access(t.io, winepath, .{}) catch return zMap(path, buf);
    const argv = [_][]const u8{ winepath, "-w", path };
    const out = t.captureCommand(&argv, .{ .raw = .fromSeconds(30), .clock = .awake }, &env) catch
        return zMap(path, buf);
    defer t.alloc.free(out);
    const trimmed = std.mem.trim(u8, out, " \r\n\t");
    if (trimmed.len == 0) return zMap(path, buf);
    const last = if (std.mem.lastIndexOfScalar(u8, trimmed, '\n')) |i| trimmed[i + 1 ..] else trimmed;
    const n = @min(last.len, buf.len - 1);
    @memcpy(buf[0..n], last[0..n]);
    return buf[0..n];
}


pub fn zMap(path: []const u8, buf: []u8) []const u8 {
    const s = std.fmt.bufPrint(buf, "Z:{s}", .{path}) catch return path;
    for (s) |*c| if (c.* == '/') {
        c.* = '\\';
    };
    return s;
}


pub fn has7z(t: *task_mod.Task) bool {
    const argv = [_][]const u8{ "7z", "i" };
    const out = t.captureCommand(&argv, .{ .raw = .fromSeconds(20), .clock = .awake }, null) catch return false;
    t.alloc.free(out);
    return true;
}


pub fn installFromMsi(t: *task_mod.Task, rc: *const RunCtx, installer_override: ?[]const u8) !void {
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const installer = installer_override orelse installerPath(rc, &pbuf);
    var env = try provision.baseEnv(t.alloc, rc);
    defer env.deinit();

    // remove stale extraction dirs from earlier attempts
    {
        var prefix_dir = Io.Dir.cwd().openDir(t.io, rc.prefix_path, .{ .iterate = true }) catch null;
        if (prefix_dir) |*dir| {
            defer dir.close(t.io);
            var it = dir.iterate();
            while (it.next(t.io) catch null) |entry| {
                if (entry.kind != .directory) continue;
                if (!std.mem.startsWith(u8, entry.name, ".affinity-msi-")) continue;
                var p: [std.fs.max_path_bytes]u8 = undefined;
                const stale = std.fmt.bufPrint(&p, "{s}/{s}", .{ rc.prefix_path, entry.name }) catch continue;
                Io.Dir.cwd().deleteTree(t.io, stale) catch {};
            }
        }
    }
    if (!has7z(t)) {
        t.logLine("   7z not found — installing from the MSI package needs 7-Zip");
        return error.Failed;
    }

    // the prefix is on disk; /tmp may be RAM-backed and the MSI is ~640 MB
    var tbuf: [std.fs.max_path_bytes]u8 = undefined;
    const temp_dir = std.fmt.bufPrint(&tbuf, "{s}/.affinity-msi-{x}", .{ rc.prefix_path, @as(u64, @intCast(@divTrunc(task_mod.monoNs(), 1_000))) }) catch
        return error.NameTooLong;
    defer Io.Dir.cwd().deleteTree(t.io, temp_dir) catch {};
    Io.Dir.cwd().createDirPath(t.io, temp_dir) catch return error.Failed;

    t.logLine("   extracting the MSI package from the setup file (7z)…");
    var obuf: [std.fs.max_path_bytes]u8 = undefined;
    const oswitch = std.fmt.bufPrint(&obuf, "-o{s}", .{temp_dir}) catch return error.NameTooLong;
    const argv = [_][]const u8{ "7z", "x", "-t#", "-y", oswitch, installer };
    // 7z exits 1 on warnings — the extracted files decide success
    t.runBestEffort(&argv, .{ .raw = .fromSeconds(600), .clock = .awake }, null);

    // largest .msi in the extraction dir
    var msi_buf: [std.fs.max_path_bytes]u8 = undefined;
    var msi_len: usize = 0;
    var msi_size: u64 = 0;
    {
        var dir = Io.Dir.cwd().openDir(t.io, temp_dir, .{ .iterate = true }) catch {
            t.logLine("   the extraction directory could not be opened");
            return error.Failed;
        };
        defer dir.close(t.io);
        var it = dir.iterate();
        while (it.next(t.io) catch null) |entry| {
            if (entry.kind == .directory) continue;
            if (!std.mem.endsWith(u8, entry.name, ".msi")) continue;
            var fp: [std.fs.max_path_bytes]u8 = undefined;
            const full = std.fmt.bufPrint(&fp, "{s}/{s}", .{ temp_dir, entry.name }) catch continue;
            const st = Io.Dir.cwd().statFile(t.io, full, .{}) catch continue;
            t.logLineFmt("   found {s} ({d} MB)", .{ entry.name, st.size / (1024 * 1024) });
            if (st.size > msi_size) {
                msi_size = st.size;
                const n = @min(full.len, msi_buf.len);
                @memcpy(msi_buf[0..n], full[0..n]);
                msi_len = n;
            }
        }
    }
    if (msi_len == 0) {
        t.logLineFmt("   7z could not extract an MSI package from {s} — check free disk space", .{installer});
        return error.Failed;
    }
    const msi = msi_buf[0..msi_len];

    // the setup ran with the system Wine; let its wineserver exit before the
    // prefix's own Wine uses the same prefix (WINEPREFIX-aware, like Python)
    {
        const ws = [_][]const u8{ "wineserver", "-w" };
        t.runCommandEnv(&ws, .{ .raw = .fromSeconds(60), .clock = .awake }, &env, null) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            if (err == error.Stalled) {
                t.logLine("   the setup's wineserver is still running after 60 seconds — stop it and try again");
                return error.Failed;
            }
            // wineserver not found: Python logs a warning and continues
        };
    }

    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse {
        t.logLine("   the prefix's Wine was not found");
        return error.Failed;
    };

    var win_msi_buf: [std.fs.max_path_bytes]u8 = undefined;
    const win_msi = toWindowsPath(t, rc, msi, &win_msi_buf);
    var lbuf: [std.fs.max_path_bytes]u8 = undefined;
    const msi_log = std.fmt.bufPrint(&lbuf, "{s}/affinity-msi.log", .{rc.prefix_path}) catch return error.NameTooLong;
    var win_log_buf: [std.fs.max_path_bytes]u8 = undefined;
    const win_log = toWindowsPath(t, rc, msi_log, &win_log_buf);

    t.logLineFmt("   installing {s} with msiexec (log: {s})…", .{ std.fs.path.basename(msi), msi_log });
    // the setup window also passes REBOOT=ReallySuppress, and turns the MSI's
    // own desktop-shortcut checkbox off — this installer makes its own
    const msi_argv = [_][]const u8{
        wine_bin,                               "msiexec", "/i",
        win_msi,                                "REBOOT=ReallySuppress",
        "INSTALL_DESKTOP_SHORTCUT_PROPERTY=#0", "/l*v",
        win_log,
    };
    t.runCommandEnv(&msi_argv, .{ .raw = .fromSeconds(3600), .clock = .awake }, &env, null) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLine("   msiexec did not succeed — see the log in the prefix");
    };
    t.logLine("   waiting for Wine processes to finish…");
    // wineserver is a host binary next to wine, not a Wine program —
    // `wine wineserver` looks for wineserver.exe and fails
    const wine_dir = std.fs.path.dirname(wine_bin).?;
    var wsbuf: [std.fs.max_path_bytes]u8 = undefined;
    const ws_bin = std.fmt.bufPrint(&wsbuf, "{s}/wineserver", .{wine_dir}) catch "wineserver";
    const ws2 = [_][]const u8{ ws_bin, "-w" };
    t.runBestEffort(&ws2, .{ .raw = .fromSeconds(600), .clock = .awake }, &env);
}


