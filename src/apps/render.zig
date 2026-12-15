//! GPU rendering machinery — vkd3d-proton (D3D12) vs DXVK:
//! `setup_vkd3d` / `install_d3d12_dlls` / `install_dxvk_dlls` /
//! `setup_d3d12_overrides` / `setup_dxvk_overrides` / `remove_dxvk_overrides`
//! / `remove_d3d12_overrides` / `switch_to_vkd3d` / `switch_to_dxvk` /
//! `_user_reg_override` / `sync_vkd3d_runtime_into_app_dir`
//! (AffinityLinuxInstaller.py).
//!
//! vkd3d-proton is the default: Affinity's Direct3D 12 path on the host
//! Vulkan driver. DXVK is the AMD alternative (and an NVIDIA user's informed
//! choice from the GPU dialog — stored in `.dxvk_vkd3d_preference`).
//! The tarball is pinned (pins.vkd3d_proton_3_1): the Python used to take
//! the newest GitHub release and new installs got untested builds on day
//! one; the port installs the pinned release or refuses.
//!
//! Wine reg queries that only check a value are answered from user.reg
//! itself (`reg.listValues`) — the way `_user_reg_override` reads the file
//! instead of starting Wine for every check. Only as fresh as Wine's last
//! save: a missing value means "set it", never "it is unset".
//!
//! Desktop-entry updates on the switches are Phase 4 (the desktop-entry
//! module does not exist yet); the switches here log that part as skipped.

const std = @import("std");
const task_mod = @import("../core/task.zig");
const provision = @import("../wine/provision.zig");
const winetricks = @import("../wine/winetricks.zig");
const reg = @import("../wine/reg.zig");
const fetch = @import("../net/fetch.zig");
const pins = @import("../platform/pins.zig");
const gpucfg = @import("gpucfg.zig");
const fonts = @import("fonts.zig");
const log = @import("../core/applog.zig");
const desktop_mod = @import("desktop.zig");
const distro_mod = @import("../platform/distro.zig");

const RunCtx = provision.RunCtx;
const Task = task_mod.Task;
const Io = std.Io;

// ------------------------------------------------------- pinned asset ----

pub const vkd3d_version = "3.1";
pub const vkd3d_url = "https://github.com/HansKristian-Work/vkd3d-proton/releases/download/v" ++
    vkd3d_version ++ "/vkd3d-proton-" ++ vkd3d_version ++ ".tar.zst";
pub const vkd3d_file_name = "vkd3d-proton-" ++ vkd3d_version ++ ".tar.zst";

pub const d3d12_dlls = [_][]const u8{ "d3d12.dll", "d3d12core.dll" };
pub const dxvk_reg_dlls = [_][]const u8{ "d3d8", "d3d9", "d3d10", "d3d10_1", "d3d10core", "d3d11", "dxgi" };
pub const dxvk_system_dlls = [_][]const u8{ "d3d8.dll", "d3d9.dll", "d3d10core.dll", "d3d11.dll", "dxgi.dll" };

/// App directory names under drive_c/Program Files/Affinity.
const app_dirs = [_][]const u8{ "Photo 2", "Designer 2", "Publisher 2", "Affinity" };

pub fn rcOf(t: *Task) *const RunCtx {
    return @ptrCast(@alignCast(t.run_ctx.?));
}

// ---------------------------------------------------- small checking bits -

/// `has_nvidia_gpu`: an NVIDIA line among lspci's graphics entries.
pub fn hasNvidiaGpu(t: *Task) bool {
    const out = t.captureCommand(&.{ "lspci" }, .{ .raw = .fromSeconds(10), .clock = .awake }, null) catch return false;
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        var lower_buf: [256]u8 = undefined;
        if (line.len == 0 or line.len > lower_buf.len) continue;
        const lower = lower_buf[0..line.len];
        @memcpy(lower, line[0..line.len]);
        for (lower) |*c| c.* = std.ascii.toLower(c.*);
        const is_gpu = std.mem.indexOf(u8, lower, "vga") != null or
            std.mem.indexOf(u8, lower, "3d controller") != null or
            std.mem.indexOf(u8, lower, "display controller") != null or
            std.mem.indexOf(u8, lower, "graphics") != null;
        if (is_gpu and std.mem.indexOf(u8, lower, "nvidia") != null) return true;
    }
    return false;
}

/// `{prefix}/dxvk/.vkd3d_version` — the installed vkd3d-proton marker.
/// The slice is allocated on `t.alloc`.
pub fn installedVkd3dVersion(t: *Task, rc: *const RunCtx) ?[]const u8 {
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "{s}/dxvk/.vkd3d_version", .{rc.prefix_path}) catch return null;
    const text = std.Io.Dir.cwd().readFileAlloc(t.io, path, t.alloc, .limited(64)) catch return null;
    const trimmed = std.mem.trim(u8, text, " \r\n\t");
    if (trimmed.len == 0) return null;
    return t.alloc.dupe(u8, trimmed) catch null;
}

fn writeVersionFile(t: *Task, rc: *const RunCtx, version: []const u8) void {
    var dbuf: [std.fs.max_path_bytes]u8 = undefined;
    const cache_dir_path = std.fmt.bufPrint(&dbuf, "{s}/dxvk", .{rc.prefix_path}) catch return;
    Io.Dir.cwd().createDirPath(t.io, cache_dir_path) catch {};
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "{s}/.vkd3d_version", .{cache_dir_path}) catch return;
    const f = Io.Dir.cwd().createFile(t.io, path, .{ .truncate = true }) catch return;
    defer f.close(t.io);
    var wbuf: [128]u8 = undefined;
    var w = f.writer(t.io, &wbuf);
    w.interface.writeAll(version) catch {};
    w.interface.flush() catch {};
}

fn wineLibDir(rc: *const RunCtx, buf: []u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/ElementalWarriorWine/lib/wine/vkd3d-proton/x86_64-windows", .{rc.prefix_path}) catch null;
}

fn bothD3d12Present(t: *Task, dir: []const u8) bool {
    for (d3d12_dlls) |dll| {
        const p = std.fmt.allocPrint(t.alloc, "{s}/{s}", .{ dir, dll }) catch return false;
        defer t.alloc.free(p);
        _ = Io.Dir.cwd().statFile(t.io, p, .{}) catch return false;
    }
    return true;
}

// ------------------------------------------------- registry overrides ----

/// The DllOverrides value for `dll` from user.reg, or null. Wine writes
/// entries as `"*d3d12"` or plain `"d3d12"`; both match.
pub fn userRegOverride(t: *Task, rc: *const RunCtx, dll: []const u8) ?[]const u8 {
    var values: std.ArrayList(reg.RegEntry) = .empty;
    reg.listValues(t.alloc, t.io, rc.prefix_path, "HKCU", "Software\\Wine\\DllOverrides", &values) catch return null;
    defer values.deinit(t.alloc);
    for (values.items) |e| {
        if (std.mem.eql(u8, e.name, dll) or (e.name.len == dll.len + 1 and e.name[0] == '*' and std.mem.eql(u8, e.name[1..], dll))) {
            // leaked into t.alloc — the caller does not free
            return e.data;
        }
    }
    return null;
}

fn overridesAlreadySet(t: *Task, rc: *const RunCtx, names: []const []const u8, want: []const u8) bool {
    for (names) |n| {
        const v = userRegOverride(t, rc, n) orelse return false;
        if (!std.mem.eql(u8, v, want)) return false;
    }
    return true;
}

/// One regedit run applying `name="native,builtin"` overrides. The d3d12
/// form is the Python's "Windows Registry Editor Version 5.00" UTF-16 file;
/// the DXVK one is the plain REGEDIT4 text file — regedit accepts both.
fn applyOverrides(t: *Task, rc: *const RunCtx, names: []const []const u8, reg_name: []const u8, utf16: bool) !void {
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse return error.Failed;
    var env = try winetricks.buildEnvMap(t.alloc, rc, wine_bin);
    defer env.deinit();
    winetricks.stopPrefixWine(t, &env);

    const alloc = t.alloc;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    const eol = if (utf16) "\r\n" else "\n";
    if (utf16) {
        try text.appendSlice(alloc, "Windows Registry Editor Version 5.00\r\n\r\n");
    } else {
        try text.appendSlice(alloc, "REGEDIT4\n");
    }
    try text.appendSlice(alloc, "[HKEY_CURRENT_USER\\Software\\Wine\\DllOverrides]");
    try text.appendSlice(alloc, eol);
    for (names) |n| {
        try text.appendSlice(alloc, try std.fmt.allocPrint(alloc, "\"{s}\"=\"native,builtin\"", .{n}));
        try text.appendSlice(alloc, eol);
    }

    // under drive_c so the Windows path passed to regedit is short and stable
    var fbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&fbuf, "{s}/drive_c/windows/temp/{s}.reg", .{ rc.prefix_path, reg_name }) catch return error.NameTooLong;

    if (utf16) {
        try fonts.writeUtf16RegPatch(alloc, t.io, path, text.items);
    } else {
        const f = try Io.Dir.cwd().createFile(t.io, path, .{ .truncate = true });
        defer f.close(t.io);
        var wbuf2: [256]u8 = undefined;
        var w = f.writer(t.io, &wbuf2);
        try w.interface.writeAll(text.items);
        try w.interface.flush();
    }
    defer Io.Dir.cwd().deleteFile(t.io, path) catch {};

    var win_path_buf: [256]u8 = undefined;
    const win_path = std.fmt.bufPrint(&win_path_buf, "C:\\windows\\temp\\{s}.reg", .{reg_name}) catch return error.NameTooLong;
    const argv = [_][]const u8{ wine_bin, "regedit", "/S", win_path };
    t.runCommandEnv(&argv, .{ .raw = .fromSeconds(120), .clock = .awake }, &env, null) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   regedit failed for the {s} overrides: {s}", .{ reg_name, @errorName(err) });
        return error.Failed;
    };
    for (names) |n| t.logLineFmt("   DLL override set: {s}=native,builtin", .{n});
}

/// `remove_dxvk_overrides` / `remove_d3d12_overrides`: wine reg delete for
/// each override name; not-found is fine.
fn deleteOverrides(t: *Task, rc: *const RunCtx, names: []const []const u8) void {
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse return;
    var env = winetricks.buildEnvMap(t.alloc, rc, wine_bin) catch return;
    defer env.deinit();
    winetricks.stopPrefixWine(t, &env);

    var removed: usize = 0;
    for (names) |n| {
        var kbuf: [256]u8 = undefined;
        const key = std.fmt.bufPrint(&kbuf, "HKCU\\Software\\Wine\\DllOverrides", .{}) catch continue;
        const argv = [_][]const u8{ wine_bin, "reg", "delete", key, "/v", n, "/f" };
        if (t.captureCommand(&argv, .{ .raw = .fromSeconds(60), .clock = .awake }, &env)) |_| {
            removed += 1;
        } else |_| {}
    }
    if (removed > 0) {
        t.logLineFmt("   removed {d} DLL override(s)", .{removed});
    } else {
        t.logLine("   no DLL overrides to remove");
    }
}

// --------------------------------------------------- vkd3d-proton core ---

/// The shared guts of `setup_vkd3d` and `install_d3d12_dlls`: the pinned
/// tarball (cached under `dxvk/`), extract, DLLs into the Wine lib dir and
/// the `vkd3d_dlls` staging dir, the version marker, then the overrides.
/// The Python kept a cache-less and a cache-aware path apart; the cache is
/// a strict improvement (resume across runs) so both routes use it.
fn installVkd3d(t: *Task, rc: *const RunCtx) !void {
    const alloc = t.alloc;
    const io = t.io;

    // the Wine lib dir already carrying both DLLs means everything is done
    // but the overrides
    var lbuf: [std.fs.max_path_bytes]u8 = undefined;
    const lib_dir = wineLibDir(rc, &lbuf) orelse return error.NameTooLong;
    if (bothD3d12Present(t, lib_dir)) {
        t.logLine("   d3d12 DLLs already installed");
        return applyD3d12Overrides(t, rc);
    }

    const cache_dir_path = try std.fmt.allocPrint(alloc, "{s}/dxvk", .{rc.prefix_path});
    Io.Dir.cwd().createDirPath(io, cache_dir_path) catch {};
    const cached_file = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ cache_dir_path, vkd3d_file_name });
    const staging = try std.fmt.allocPrint(alloc, "{s}/vkd3d_dlls", .{rc.prefix_path});

    const have_cached_dir = blk: {
        // any <prefix>/dxvk/vkd3d-proton-* directory counts
        var d = Io.Dir.openDirAbsolute(io, cache_dir_path, .{ .iterate = true }) catch break :blk false;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind == .directory and std.mem.startsWith(u8, e.name, "vkd3d-proton-")) break :blk true;
        }
        break :blk false;
    };

    var extract_dir: ?[]const u8 = null;
    if (have_cached_dir) {
        t.logLine("   using the cached vkd3d-proton");
        extract_dir = cache_dir_path;
    } else {
        // download → cache → verify → extract
        if (Io.Dir.cwd().statFile(io, cached_file, .{})) |_| {} else |_| {
            t.logLineFmt("   downloading vkd3d-proton {s}…", .{vkd3d_version});
            const tmp = try std.fmt.allocPrint(alloc, "{s}/{s}.part", .{ cache_dir_path, vkd3d_file_name });
            defer Io.Dir.cwd().deleteFile(io, tmp) catch {};
            try fetch.download(alloc, io, vkd3d_url, tmp, &t.cancel_flag, .{
                .ctx = @ptrCast(t),
                .onBytes = &fetchProgress,
            });
            Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), cached_file, io) catch return error.Failed;
        }
        const pin = pins.byName("vkd3d-proton-3.1") orelse return error.MissingPin;
        fetch.verifyAgainstPin(t, pin, cached_file) catch {
            // a tarball that is not the pinned one is refused, not installed
            Io.Dir.cwd().deleteFile(io, cached_file) catch {};
            return error.Failed;
        };

        t.logLine("   extracting vkd3d-proton…");
        const tar_path = try std.fmt.allocPrint(alloc, "{s}/vkd3d-proton.tar", .{cache_dir_path});
        defer Io.Dir.cwd().deleteFile(io, tar_path) catch {};
        // unzstd or zstd -d; zstd is in the package set, unzstd ships with it
        const zargv = [_][]const u8{ "unzstd", "-f", cached_file, "-o", tar_path };
        t.runCommand(&zargv, .{ .raw = .fromSeconds(120), .clock = .awake }) catch
            t.runCommand(&[_][]const u8{ "zstd", "-d", "-f", cached_file, "-o", tar_path }, .{ .raw = .fromSeconds(120), .clock = .awake }) catch return error.Failed;
        const targv = [_][]const u8{ "tar", "-xf", tar_path, "-C", cache_dir_path };
        try t.runCommand(&targv, .{ .raw = .fromSeconds(180), .clock = .awake });
        extract_dir = cache_dir_path;
    }

    // find the extracted vkd3d-proton-<ver> directory
    var found: ?[]const u8 = null;
    {
        var d = try Io.Dir.openDirAbsolute(io, extract_dir.?, .{ .iterate = true });
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind == .directory and std.mem.startsWith(u8, e.name, "vkd3d-proton-")) {
                found = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ extract_dir.?, e.name });
                break;
            }
        }
    }
    const src_dir = found orelse {
        t.logLine("   vkd3d-proton did not extract where expected");
        return error.Failed;
    };

    Io.Dir.cwd().createDirPath(io, staging) catch {};
    Io.Dir.cwd().createDirPath(io, lib_dir) catch {};
    var copied: usize = 0;
    for (d3d12_dlls) |dll| {
        // prefer the x64 subdirectory, then the archive root
        var copied_this = false;
        for ([_][]const u8{ "x64", "" }) |sub| {
            const src = try std.fmt.allocPrint(alloc, "{s}/{s}/{s}", .{ src_dir, sub, dll });
            defer alloc.free(src);
            _ = Io.Dir.cwd().statFile(io, src, .{}) catch continue;
            const dst_stage = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ staging, dll });
            const dst_lib = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ lib_dir, dll });
            Io.Dir.copyFileAbsolute(src, dst_stage, io, .{}) catch {};
            Io.Dir.copyFileAbsolute(src, dst_lib, io, .{}) catch {};
            t.logLineFmt("   installed {s}", .{dll});
            copied += 1;
            copied_this = true;
            break;
        }
        if (!copied_this) t.logLineFmt("   warning: {s} not found in the vkd3d-proton archive", .{dll});
    }
    if (copied == 0) return error.Failed;

    writeVersionFile(t, rc, vkd3d_version);
    t.logLineFmt("   vkd3d-proton setup completed (version {s})", .{vkd3d_version});

    try applyD3d12Overrides(t, rc);
}

fn fetchProgress(opaque_ctx: ?*anyopaque, done: u64, total_opt: ?u64) void {
    const t: *Task = @ptrCast(@alignCast(opaque_ctx.?));
    if (total_opt) |total| {
        if (total > 0) t.stepProgress(@as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(total)));
    }
}

/// `setup_d3d12_overrides`: d3d12 + d3d12core native,builtin unless both are
/// already set in user.reg.
pub fn applyD3d12Overrides(t: *Task, rc: *const RunCtx) !void {
    const val = "native,builtin";
    const names = [_][]const u8{ "d3d12", "d3d12core" };
    if (overridesAlreadySet(t, rc, &names, val)) {
        t.logLine("   DLL overrides for d3d12 already set");
        return;
    }
    try applyOverrides(t, rc, &names, "d3d12-overrides", true);
}

// ---------------------------------------------------------- DXVK side ----

/// `remove_dxvk_dlls_from_system32`.
fn removeDxvkFromSystem32(t: *Task, rc: *const RunCtx) void {
    var sbuf: [std.fs.max_path_bytes]u8 = undefined;
    const system32 = std.fmt.bufPrint(&sbuf, "{s}/drive_c/windows/system32", .{rc.prefix_path}) catch return;
    var removed: usize = 0;
    for (dxvk_system_dlls) |dll| {
        const p = std.fmt.allocPrint(t.alloc, "{s}/{s}", .{ system32, dll }) catch continue;
        defer t.alloc.free(p);
        if (Io.Dir.cwd().deleteFile(t.io, p)) {
            t.logLineFmt("   removed {s} from system32", .{dll});
            removed += 1;
        } else |_| {}
    }
    if (removed > 0) {
        t.logLineFmt("   removed {d} DXVK DLL(s) from system32", .{removed});
    } else {
        t.logLine("   no DXVK DLLs in system32 to remove");
    }
}

/// `remove_dxvk_overrides`: registry overrides + system32 DLLs + the cache.
pub fn removeDxvkAll(t: *Task, rc: *const RunCtx) void {
    deleteOverrides(t, rc, &dxvk_reg_dlls);
    removeDxvkFromSystem32(t, rc);
    var cbuf: [std.fs.max_path_bytes]u8 = undefined;
    const cache = std.fmt.bufPrint(&cbuf, "{s}/dxvk", .{rc.prefix_path}) catch return;
    if (Io.Dir.cwd().deleteTree(t.io, cache)) {
        t.logLine("   removed the DXVK cache directory");
    } else |_| {}
}

/// `remove_d3d12_overrides`.
fn removeD3d12OverridesNow(t: *Task, rc: *const RunCtx) void {
    deleteOverrides(t, rc, &.{ "d3d12", "d3d12core" });
}

/// `install_dxvk_dlls`: winetricks first, then verify the 64-bit DLLs in
/// system32 (downloading the release when winetricks fell short), then make
/// sure every override is set.
pub fn installDxvkDlls(t: *Task, rc: *const RunCtx) !void {
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse return error.Failed;
    var env = try winetricks.buildEnvMap(t.alloc, rc, wine_bin);
    defer env.deinit();
    winetricks.stopPrefixWine(t, &env);

    t.logLine("   winetricks dxvk");
    const argv = try winetricks.buildCommandEx(t.alloc, "dxvk", false, &.{});
    defer t.alloc.free(argv);
    t.runCommandEnv(argv, .{ .raw = .fromSeconds(900), .clock = .awake }, &env, null) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLine("   winetricks dxvk failed — trying the manual setup");
    };

    const alloc = t.alloc;
    const io = t.io;
    var sbuf: [std.fs.max_path_bytes]u8 = undefined;
    const system32 = std.fmt.bufPrint(&sbuf, "{s}/drive_c/windows/system32", .{rc.prefix_path}) catch return error.NameTooLong;

    // which 64-bit DLLs are missing
    var missing: std.ArrayList([]const u8) = .empty;
    for (dxvk_system_dlls) |dll| {
        const p = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ system32, dll });
        defer alloc.free(p);
        _ = Io.Dir.cwd().statFile(io, p, .{}) catch {
            try missing.append(alloc, try alloc.dupe(u8, dll));
        };
    }
    if (missing.items.len == 0) {
        t.logLine("   64-bit DXVK DLLs verified in system32");
    } else {
        t.logLine("   64-bit DXVK DLLs missing in system32, downloading the DXVK release…");
        // latest tag from the GitHub API (jq + curl are in the package set)
        const jout = t.captureCommand(&.{ "bash", "-c", "curl -s https://api.github.com/repos/doitsujin/dxvk/releases/latest | jq -r .tag_name" }, .{ .raw = .fromSeconds(30), .clock = .awake }, null) catch null;
        var ver: []const u8 = "2.3";
        if (jout) |j| {
            const tag = std.mem.trim(u8, j, " \r\n\t\"v");
            if (tag.len > 0 and tag.len < 16) ver = alloc.dupe(u8, tag) catch "2.3";
        } else {
            t.logLine("   could not check the latest DXVK version — using 2.3");
        }
        const url = try std.fmt.allocPrint(alloc, "https://github.com/doitsujin/dxvk/releases/download/v{s}/dxvk-{s}.tar.gz", .{ ver, ver });
        const archive = try std.fmt.allocPrint(alloc, "{s}/dxvk-{s}.tar.gz", .{ rc.prefix_path, ver });
        defer Io.Dir.cwd().deleteFile(io, archive) catch {};
        try fetch.download(alloc, io, url, archive, &t.cancel_flag, .{
            .ctx = @ptrCast(t),
            .onBytes = &fetchProgress,
        });
        // extract straight into a staging dir, then pick the x64 DLLs
        const stage = try std.fmt.allocPrint(alloc, "{s}/dxvk-stage", .{rc.prefix_path});
        Io.Dir.cwd().deleteTree(io, stage) catch {};
        Io.Dir.cwd().createDirPath(io, stage) catch {};
        defer Io.Dir.cwd().deleteTree(io, stage) catch {};
        const xargv = [_][]const u8{ "tar", "-xzf", archive, "-C", stage };
        try t.runCommand(&xargv, .{ .raw = .fromSeconds(180), .clock = .awake });

        var extract_root: ?[]const u8 = null;
        {
            var d = try Io.Dir.openDirAbsolute(io, stage, .{ .iterate = true });
            defer d.close(io);
            var it = d.iterate();
            while (it.next(io) catch null) |e| {
                if (e.kind == .directory and std.mem.startsWith(u8, e.name, "dxvk-")) {
                    extract_root = try std.fmt.allocPrint(alloc, "{s}/{s}/x64", .{ stage, e.name });
                    break;
                }
            }
        }
        var got: usize = 0;
        if (extract_root) |xr| {
            for (missing.items) |dll| {
                const src = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ xr, dll });
                defer alloc.free(src);
                const dst = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ system32, dll });
                defer alloc.free(dst);
                if (Io.Dir.copyFileAbsolute(src, dst, io, .{})) {
                    t.logLineFmt("   placed 64-bit {s} in system32", .{dll});
                    got += 1;
                } else |_| {}
            }
        }
        if (got == 0) t.logLine("   warning: no 64-bit DLLs from the DXVK archive — DXVK may not work");
    }

    // overrides: verified one by one, set when any is missing
    var have: usize = 0;
    for (dxvk_reg_dlls) |dll| {
        const v = userRegOverride(t, rc, dll) orelse continue;
        if (std.mem.indexOf(u8, v, "native") != null) have += 1;
    }
    if (have == dxvk_reg_dlls.len) {
        t.logLineFmt("   DXVK DLL overrides verified ({d} DLLs)", .{have});
        return;
    }
    // winetricks should have set them; fix what it missed
    if (have > 0) {
        t.logLineFmt("   DXVK DLL overrides partially present ({d}/{d})", .{ have, dxvk_reg_dlls.len });
    }
    // overwrite all of them in one regedit — cheap and reconciles everything
    try applyOverrides(t, rc, &dxvk_reg_dlls, "dxvk-overrides", false);
}

// ----------------------------------------------------------- switches ----

/// `sync_vkd3d_runtime_into_app_dir` for one installed app: the DLL pair
/// into its app directory (Wine lib first, then the staging dir). A copy
/// whose size already matches the source is kept — the Python's
/// `needs_copy`. Returns the number of DLLs copied.
pub fn syncIntoAppDir(t: *Task, rc: *const RunCtx, dir_name: []const u8, label: []const u8) usize {
    const alloc = t.alloc;
    const io = t.io;
    var lbuf: [std.fs.max_path_bytes]u8 = undefined;
    const lib_dir = wineLibDir(rc, &lbuf) orelse return 0;
    var sbuf: [std.fs.max_path_bytes]u8 = undefined;
    const staging = std.fmt.bufPrint(&sbuf, "{s}/vkd3d_dlls", .{rc.prefix_path}) catch return 0;

    var copied: usize = 0;
    const dir = std.fmt.allocPrint(alloc, "{s}/drive_c/Program Files/Affinity/{s}", .{ rc.prefix_path, dir_name }) catch return 0;
    defer alloc.free(dir);
    _ = Io.Dir.cwd().statFile(io, dir, .{}) catch return 0;
    for (d3d12_dlls) |dll| {
        const dst = std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, dll }) catch continue;
        defer alloc.free(dst);
        // the chosen source path lives in a stack buffer in this scope: an
        // allocPrint + `defer alloc.free(src)` inside the search loop freed
        // the path on `break`, leaving `src` dangling (SIGABRT/UB in the
        // GPU-runtime sync step)
        var src_buf: [std.fs.max_path_bytes]u8 = undefined;
        var source: ?[]const u8 = null;
        for ([_][]const u8{ lib_dir, staging }) |base| {
            const candidate = std.fmt.bufPrint(&src_buf, "{s}/{s}", .{ base, dll }) catch continue;
            _ = Io.Dir.cwd().statFile(io, candidate, .{}) catch continue;
            source = candidate;
            break;
        }
        if (source == null) {
            t.logLineFmt("   warning: could not find a vkd3d-proton copy of {s} for {s}", .{ dll, label });
            continue;
        }
        const src = source.?;
        var needs_copy = true;
        if (Io.Dir.cwd().statFile(io, dst, .{})) |dst_st| {
            if (Io.Dir.cwd().statFile(io, src, .{})) |src_st| {
                needs_copy = dst_st.size != src_st.size;
            } else |_| {}
        } else |_| {}
        if (needs_copy) {
            if (Io.Dir.copyFileAbsolute(src, dst, io, .{})) {
                t.logLineFmt("   copied {s} to {s}", .{ dll, label });
                copied += 1;
            } else |_| {}
        }
    }
    return copied;
}

/// `sync_vkd3d_runtime_into_app_dir` for every installed app: the DLL pair
/// into each app directory (Wine lib first, then the staging dir).
fn syncIntoAppDirs(t: *Task, rc: *const RunCtx) void {
    for (app_dirs) |ad| {
        _ = syncIntoAppDir(t, rc, ad, ad);
    }
}

fn removeVkd3dArtifacts(t: *Task, rc: *const RunCtx) void {
    const alloc = t.alloc;
    const io = t.io;
    // DLLs out of the Wine lib dir (d3d12 pair and a stray dxgi), tidy empties
    var lbuf: [std.fs.max_path_bytes]u8 = undefined;
    if (wineLibDir(rc, &lbuf)) |lib_dir| {
        for ([_][]const u8{ "d3d12.dll", "d3d12core.dll", "dxgi.dll" }) |dll| {
            const p = std.fmt.allocPrint(alloc, "{s}/{s}", .{ lib_dir, dll }) catch continue;
            defer alloc.free(p);
            if (Io.Dir.cwd().deleteFile(io, p)) {
                t.logLineFmt("   removed {s} from the Wine library", .{dll});
            } else |_| {}
        }
        // rmdir the now-empty dirs if we can
        Io.Dir.cwd().deleteDir(t.io, lib_dir) catch {};
        if (std.fs.path.dirname(lib_dir)) |parent| Io.Dir.cwd().deleteDir(t.io, parent) catch {};
    }
    // staging dir
    const staging = std.fmt.allocPrint(alloc, "{s}/vkd3d_dlls", .{rc.prefix_path}) catch return;
    if (Io.Dir.cwd().deleteTree(io, staging)) {
        t.logLine("   removed the vkd3d_dlls directory");
    } else |_| {}
    // app directories
    for (app_dirs) |ad| {
        const dir = std.fmt.allocPrint(alloc, "{s}/drive_c/Program Files/Affinity/{s}", .{ rc.prefix_path, ad }) catch continue;
        defer alloc.free(dir);
        for (d3d12_dlls) |dll| {
            const p = std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, dll }) catch continue;
            defer alloc.free(p);
            if (Io.Dir.cwd().deleteFile(io, p)) {
                t.logLineFmt("   removed {s} from {s}", .{ dll, ad });
            } else |_| {}
        }
    }
}

/// `switch_to_vkd3d` — everything but the user confirmation and the desktop
/// entries (Phase 4). 1. install, 2. preference file, 3. DXVK removal,
/// 4. d3d12 overrides, 5. sync into app dirs.
fn switchToVkd3d(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    t.logLine("   Switching to VKD3D…");
    try installVkd3d(t, rc);
    gpucfg.writePreferenceFile(t, rc, ".dxvk_vkd3d_preference", "vkd3d") catch {
        t.logLine("   warning: could not record the vkd3d preference");
    };
    t.logLine("   preference set to VKD3D");
    removeDxvkAll(t, rc);
    syncIntoAppDirs(t, rc);
    desktop_mod.updateExistingDesktopEntries(t, rc) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: could not update desktop entries ({s})", .{@errorName(err)});
    };
    t.logLine(" switched to VKD3D");
    log.info("prefix {s}: switched rendering backend to vkd3d", .{rc.prefix_path});
}

/// `switch_to_dxvk`. 1. quiet the prefix, 2. clear vkd3d artifacts,
/// 3. preference to dxvk, 4. drop the vkd3d overrides, 5. install DXVK,
/// 6. reinstall the d3d12 pair (needed even with DXVK), 7. sync app dirs.
fn switchToDxvk(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    t.logLine("   Switching to DXVK…");
    removeVkd3dArtifacts(t, rc);
    gpucfg.writePreferenceFile(t, rc, ".dxvk_vkd3d_preference", "dxvk") catch {
        t.logLine("   warning: could not record the dxvk preference");
    };
    t.logLine("   preference set to DXVK");
    removeD3d12OverridesNow(t, rc);
    try installDxvkDlls(t, rc);
    try installVkd3d(t, rc); // the d3d12 pair + overrides, not the backend
    syncIntoAppDirs(t, rc);
    desktop_mod.updateExistingDesktopEntries(t, rc) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: could not update desktop entries ({s})", .{@errorName(err)});
    };
    t.logLine(" switched to DXVK");
    log.info("prefix {s}: switched rendering backend to DXVK", .{rc.prefix_path});
}

/// The plan's GPU-rendering step (the Python block around 13220): only
/// when OpenCL is enabled; per GPU — an NVIDIA user chooses vkd3d or DXVK
/// (the dialog prompt; "Auto"-host GPUs included — the prompt still runs
/// when nothing has been picked yet, since the choice must be made once);
/// AMD goes DXVK + the d3d12 pair; anything else vkd3d. OpenCL disabled or
/// rendering skipped: just the d3d12 pair for compatibility.
/// `has_amd_gpu`: an AMD/ATI line among lspci's graphics entries.
pub fn hasAmdGpu(t: *Task) bool {
    const out = t.captureCommand(&.{ "lspci" }, .{ .raw = .fromSeconds(10), .clock = .awake }, null) catch return false;
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        var lower_buf: [256]u8 = undefined;
        if (line.len == 0 or line.len > lower_buf.len) continue;
        const lower = std.ascii.lowerString(lower_buf[0..line.len], line);
        const is_gpu = std.mem.indexOf(u8, lower, "vga") != null or
            std.mem.indexOf(u8, lower, "3d controller") != null or
            std.mem.indexOf(u8, lower, "display controller") != null or
            std.mem.indexOf(u8, lower, "graphics") != null;
        if (is_gpu and (std.mem.indexOf(u8, lower, "amd") != null or
            std.mem.indexOf(u8, lower, "radeon") != null or
            std.mem.indexOf(u8, lower, "ati") != null)) return true;
    }
    return false;
}

/// The AMD OpenCL dependency package sets from `enable_opencl_support` /
/// `one_click_setup` (Fedora 43 has its own set). Returns null when this
/// distro has no table entry.
fn amdOpenClPackages(alloc: std.mem.Allocator, d: *const distro_mod.Distro) !?[][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (std.mem.eql(u8, d.id, "fedora")) {
        if (std.mem.eql(u8, d.version_id, "43")) {
            try out.appendSlice(alloc, &.{ "mesa-opencl-icd", "ocl-icd", "rocm-opencl", "rocm-hip", "wine-opencl" });
        } else {
            try out.appendSlice(alloc, &.{ "rocm-opencl", "apr", "apr-util", "zlib", "libxcrypt-compat", "libcurl", "libcurl-devel", "mesa-libGLU" });
        }
        return try out.toOwnedSlice(alloc);
    }
    if (std.mem.eql(u8, d.id, "arch") or std.mem.eql(u8, d.id, "artix") or std.mem.eql(u8, d.id, "cachyos") or
        std.mem.eql(u8, d.id, "endeavouros") or std.mem.eql(u8, d.id, "xerolinux") or
        std.mem.eql(u8, d.id, "omarchy") or std.mem.eql(u8, d.id, "manjaro") or std.mem.eql(u8, d.id, "garuda"))
    {
        try out.appendSlice(alloc, &.{ "opencl-mesa", "ocl-icd", "rocm-opencl-runtime", "rocm-hip", "wine-opencl" });
        return try out.toOwnedSlice(alloc);
    }
    if (std.mem.eql(u8, d.id, "pikaos") or std.mem.eql(u8, d.id, "pika")) {
        try out.appendSlice(alloc, &.{ "mesa-opencl-icd", "ocl-icd-libopencl1", "rocm-opencl-runtime", "rocm-hip-runtime" });
        return try out.toOwnedSlice(alloc);
    }
    return null;
}

/// Install the AMD OpenCL packages for the detected distro; warnings only,
/// like the Python (OpenCL may still work without them).
fn installAmdOpenClDeps(t: *Task, rc: *const RunCtx) void {
    const d = distro_mod.detect(t.alloc, t.io) catch return;
    const pkgs = (amdOpenClPackages(t.alloc, &d) catch return) orelse return;
    if (pkgs.len == 0) return;
    var argv: std.ArrayList([]const u8) = .empty;
    if (std.mem.eql(u8, d.id, "fedora")) {
        argv.appendSlice(t.alloc, &.{ "sudo", "dnf", "install", "-y" }) catch return;
    } else if (std.mem.eql(u8, d.id, "pikaos") or std.mem.eql(u8, d.id, "pika")) {
        argv.appendSlice(t.alloc, &.{ "sudo", "apt", "install", "-y" }) catch return;
    } else {
        argv.appendSlice(t.alloc, &.{ "sudo", "pacman", "-S", "--needed", "--noconfirm" }) catch return;
    }
    argv.appendSlice(t.alloc, pkgs) catch return;
    t.logLineFmt("   installing AMD OpenCL dependencies: {s}", .{std.mem.join(t.alloc, ", ", pkgs) catch "packages"});
    var env = provision.baseEnv(t.alloc, rc) catch return;
    defer env.deinit();
    t.runCommandEnv(argv.items, .{ .raw = .fromSeconds(1800), .clock = .awake }, &env, null) catch |err| {
        if (err == error.Cancelled) return;
        t.logLineFmt("   warning: some AMD OpenCL dependencies could not be installed ({s})", .{@errorName(err)});
    };
}

/// Sync the vkd3d-proton pair into every installed Affinity app dir — the
/// `enable_opencl_support` tail (configure_opencl for each app present).
fn syncAllAppsStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    var any = false;
    for (app_dirs) |dir_name| {
        var dbuf: [std.fs.max_path_bytes]u8 = undefined;
        const dir = std.fmt.bufPrint(&dbuf, "{s}/drive_c/Program Files/Affinity/{s}", .{ rc.prefix_path, dir_name }) catch continue;
        _ = Io.Dir.cwd().statFile(t.io, dir, .{}) catch continue;
        any = true;
        _ = syncIntoAppDir(t, rc, dir_name, dir_name);
        try applyD3d12Overrides(t, rc);
    }
    if (!any) t.logLine("   no installed Affinity apps to configure");
}

fn gpuRenderingInner(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    if (!gpucfg.openclEnabled(t, rc)) {
        t.logLine("   GPU rendering was not chosen, but installing the d3d12 DLLs for compatibility");
        installVkd3d(t, rc) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: vkd3d-proton setup failed ({s}) — continuing", .{@errorName(err)});
        };
        return;
    }
    const gpu_id = gpucfg.selectedGpu(t, rc);
    // Python one-click installs the AMD OpenCL packages whenever an AMD GPU
    // is present and GPU rendering was chosen (even if another GPU is picked).
    if (hasAmdGpu(t) or std.mem.indexOf(u8, gpu_id, "amd") != null) installAmdOpenClDeps(t, rc);
    const saved = gpucfg.dxvkVkd3dPreference(t, rc);
    var choice: ?[]const u8 = if (saved) |s| (if (std.mem.eql(u8, s, "dxvk") or std.mem.eql(u8, s, "vkd3d")) s else null) else null;
    if (saved) |s| t.logLineFmt("   saved preference: {s}", .{s});

    const nvidia_selected = hasNvidiaGpu(t) and (std.mem.startsWith(u8, gpu_id, "nvidia_") or std.mem.eql(u8, gpu_id, "auto"));
    if (choice == null and nvidia_selected) {
        const answer = t.askPrompt(
            .question,
            "DXVK or VKD3D?",
            "NVIDIA GPU detected. VKD3D translates Direct3D 12 on the host Vulkan driver (default). DXVK translates D3D 8–11 — an older fallback some NVIDIA setups prefer.",
            &.{ "VKD3D (recommended)", "DXVK" },
            0,
        );
        choice = if (answer.eqlStr("DXVK")) "dxvk" else "vkd3d";
        gpucfg.writePreferenceFile(t, rc, ".dxvk_vkd3d_preference", choice.?) catch {};
    }
    // The backend chosen in One-Click / Set Up applies to every GPU family.
    if (choice) |c| {
        if (std.mem.eql(u8, c, "dxvk")) {
            t.logLine("   DXVK preference — setting up DXVK + the d3d12 DLLs");
            installDxvkDlls(t, rc) catch |err| {
                if (err == error.Cancelled) return error.Cancelled;
                t.logLineFmt("   warning: DXVK setup failed ({s}) — continuing", .{@errorName(err)});
            };
            installVkd3d(t, rc) catch |err| {
                if (err == error.Cancelled) return error.Cancelled;
                t.logLineFmt("   warning: vkd3d-proton setup failed ({s}) — continuing", .{@errorName(err)});
            };
            return;
        }
        t.logLine("   VKD3D preference — setting up vkd3d-proton (GPU rendering)…");
        installVkd3d(t, rc) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: vkd3d-proton setup failed ({s}) — continuing", .{@errorName(err)});
        };
        return;
    }
    if (hasAmdGpu(t) and (std.mem.startsWith(u8, gpu_id, "amd_") or std.mem.eql(u8, gpu_id, "auto"))) {
        t.logLine("   AMD GPU — setting up DXVK + the d3d12 DLLs for compatibility");
        installDxvkDlls(t, rc) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: DXVK setup failed ({s}) — continuing", .{@errorName(err)});
        };
        installVkd3d(t, rc) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: vkd3d-proton setup failed ({s}) — continuing", .{@errorName(err)});
        };
        return;
    }
    t.logLine("   setting up vkd3d-proton (GPU rendering)…");
    installVkd3d(t, rc) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: vkd3d-proton setup failed ({s}) — continuing", .{@errorName(err)});
    };
}
fn gpuRenderingStepFn(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    gpuRenderingInner(t, ctx) catch |err| {
        if (err == error.Cancelled) return err;
        t.logLineFmt("   warning: GPU rendering setup failed ({s}) — continuing", .{@errorName(err)});
        return;
    };
}
/// `setup_vkd3d` on its own, when a plan names it directly.
fn setupVkd3dStepFn(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    try installVkd3d(t, rcOf(t));
}

// -------------------------------------------------------------- steps ----

pub const steps = struct {
    pub const gpu_rendering = task_mod.Step{
        .name = "GPU rendering (vkd3d-proton)",
        .kind = .real,
        .expected_s = 60,
        .run = &gpuRenderingStepFn,
    };
    pub const vkd3d_proton = task_mod.Step{
        .name = "vkd3d-proton (D3D12)",
        .kind = .real,
        .expected_s = 60,
        .run = &setupVkd3dStepFn,
    };
    pub const dxvk_overrides = task_mod.Step{
        .name = "DXVK overrides",
        .kind = .real,
        .expected_s = 30,
        .run = &setupDxvkOverridesStepFn,
    };
    pub const switch_vkd3d = task_mod.Step{
        .name = "Switch to VKD3D",
        .kind = .real,
        .expected_s = 90,
        .run = &switchToVkd3d,
    };
    pub const switch_dxvk = task_mod.Step{
        .name = "Switch to DXVK",
        .kind = .real,
        .expected_s = 120,
        .run = &switchToDxvk,
    };
    pub const install_time_sync = task_mod.Step{
        .name = "Sync the GPU runtime into the app folder",
        .kind = .real,
        .expected_s = 10,
        .run = &installTimeSyncStep,
    };
    pub const sync_all = task_mod.Step{
        .name = "Sync the GPU runtime into installed apps",
        .kind = .real,
        .expected_s = 20,
        .run = &syncAllAppsStep,
    };
};

/// `configure_opencl` for one app directory: the d3d12 pair beside the exe,
/// which the vkd3d-proton install alone does not do. Needed even when DXVK
/// is the chosen backend. Only when OpenCL was enabled for this prefix.
/// Returns early (with an honest log) when it is not.
pub fn configureOpenclForApp(t: *Task, rc: *const RunCtx, dir_name: []const u8) !void {
    const alloc = t.alloc;
    const io = t.io;
    if (!gpucfg.openclEnabled(t, rc)) {
        t.logLineFmt("   GPU rendering was not chosen; vkd3d-proton not placed beside {s}", .{dir_name});
        return;
    }
    const app_dir = try std.fmt.allocPrint(alloc, "{s}/drive_c/Program Files/Affinity/{s}", .{ rc.prefix_path, dir_name });
    _ = Io.Dir.cwd().statFile(io, app_dir, .{}) catch {
        t.logLineFmt("   warning: application directory not found: {s}", .{app_dir});
        return; // the Python logs a warning and moves on
    };
    // Ensure the DLLs are installed in the Wine library first — the same
    // route `install_d3d12_dlls` took (cache-aware, pinned, idempotent).
    try installVkd3d(t, rc);
    const copied = syncIntoAppDir(t, rc, dir_name, dir_name);
    try applyD3d12Overrides(t, rc);
    if (copied > 0) t.logLineFmt("   d3d12 DLLs configured for {s}", .{dir_name});
}

/// The app directory name for an installer app code ("Add" → "Affinity").
pub fn appDirForCode(app_code: []const u8) []const u8 {
    const map = [_]struct { code: []const u8, dir: []const u8 }{
        .{ .code = "Add", .dir = "Affinity" },
        .{ .code = "Photo", .dir = "Photo 2" },
        .{ .code = "Designer", .dir = "Designer 2" },
        .{ .code = "Publisher", .dir = "Publisher 2" },
    };
    for (map) |m| {
        if (std.mem.eql(u8, m.code, app_code)) return m.dir;
    }
    return "Affinity";
}

fn installTimeSyncStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    configureOpenclForApp(t, rcOf(t), appDirForCode(rcOf(t).app_code)) catch |err| {
        if (err == error.Cancelled) return err;
        t.logLineFmt("   warning: GPU runtime sync skipped ({s})", .{@errorName(err)});
    };
}

/// `setup_dxvk_overrides` as a step: verify the winetricks DXVK install and
/// make sure the overrides are right.
fn setupDxvkOverridesStepFn(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    var have: usize = 0;
    for (dxvk_reg_dlls) |dll| {
        const v = userRegOverride(t, rc, dll) orelse continue;
        if (std.mem.indexOf(u8, v, "native") != null) have += 1;
    }
    if (have > 0) {
        t.logLineFmt("   DXVK DLL overrides verified ({d} DLLs)", .{have});
        if (have == dxvk_reg_dlls.len) return;
    } else {
        t.logLine("   DXVK DLL overrides not found — winetricks should have set them up");
        t.logLine("   installing DXVK to set up the overrides…");
    }
    try installDxvkDlls(t, rc);
}

