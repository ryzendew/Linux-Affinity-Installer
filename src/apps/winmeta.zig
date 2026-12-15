//! WinMetadata + the .NET WinRT facades (§2.9) — what Affinity's Canva
//! sign-in callback and command-line document opening JIT against.
//!
//! Ports of the Python's `setup_winmetadata` / `_download_and_extract_winmetadata`
//! / `clear_shadowing_winmds` / `wine_resolves_winrt_namespaces` /
//! `canva_sign_in_wine_support` / `install_windowsruntime_facades`
//! (AffinityLinuxInstaller.py).

const std = @import("std");
const Io = std.Io;
const task_mod = @import("../core/task.zig");
const provision = @import("../wine/provision.zig");
const pins = @import("../platform/pins.zig");
const fetch = @import("../net/fetch.zig");
const winetricks = @import("../wine/winetricks.zig");
const regMod = @import("../wine/reg.zig");
const proc_mod = @import("../platform/proc.zig");
const log = @import("../core/applog.zig");
const Clock = std.Io.Clock;

const RunCtx = provision.RunCtx;

fn rcOf(t: *task_mod.Task) *const RunCtx {
    return @ptrCast(@alignCast(t.run_ctx.?));
}

// ------------------------------------------------------- WinMetadata ----

const winmetadata_url = "https://github.com/ryzendew/AffinityOnLinux/releases/download/10.4-Wine-Affinity/WinMetadata.tar.xz";

fn system32Path(rc: *const RunCtx, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}/drive_c/windows/system32", .{rc.prefix_path}) catch "";
}

/// True when the prefix has WinMetadata (.winmd files) in system32. Wine
/// creates the directory lowercase; previously the Python checked
/// "WinMetadata" only and never matched on a case-sensitive filesystem.
pub fn winmetadataInstalled(alloc: std.mem.Allocator, io: Io, rc: *const RunCtx) bool {
    var sbuf: [std.fs.max_path_bytes]u8 = undefined;
    const system32 = system32Path(rc, &sbuf);
    if (system32.len == 0) return false;
    for ([_][]const u8{ "winmetadata", "WinMetadata" }) |dirname| {
        var dbuf: [std.fs.max_path_bytes]u8 = undefined;
        const dir = std.fmt.bufPrint(&dbuf, "{s}/{s}", .{ system32, dirname }) catch continue;
        if (dirHasWinmd(alloc, io, dir)) return true;
    }
    return false;
}

fn dirHasWinmd(alloc: std.mem.Allocator, io: Io, dir_path: []const u8) bool {
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".winmd")) return true;
    }
    _ = alloc;
    return false;
}

/// True when this Wine build implements RoResolveNamespace instead of
/// stubbing it. Detected rather than kept as a version list: the
/// implementation resolves against the WinMetadata directory by name, so
/// the string is present in wintypes.dll only when it is (spelled
/// "WinMetadata" by the Affinity patch set, "WinMetaData" upstream 11.19+).
pub fn wineResolvesWinrtNamespaces(alloc: std.mem.Allocator, io: Io, rc: *const RunCtx) bool {
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse return false;
    // <prefix>/ElementalWarriorWine/bin/wine → <prefix>/ElementalWarriorWine/lib/wine/...
    const root = std.fs.path.dirname(std.fs.path.dirname(wine_bin) orelse return false) orelse return false;
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wintypes = std.fmt.bufPrint(&pbuf, "{s}/lib/wine/x86_64-windows/wintypes.dll", .{root}) catch return false;
    const data = Io.Dir.cwd().readFileAlloc(io, wintypes, alloc, .limited(64 * 1024 * 1024)) catch return false;
    defer alloc.free(data);
    for ([_][]const u8{ "WinMetadata", "WinMetaData" }) |name| {
        var utf16: [24]u16 = undefined;
        const n = std.unicode.utf8ToUtf16Le(&utf16, name) catch continue;
        const bytes = std.mem.sliceAsBytes(utf16[0..n]);
        if (std.mem.indexOf(u8, data, bytes) != null) return true;
    }
    return false;
}

/// `clear_shadowing_winmds`: move Wine's per-namespace winmd files out of
/// the way. They shadow the combined Windows.winmd rather than supplement
/// it: RoResolveNamespace walks a namespace up and returns the FIRST file
/// that exists, so with windows.storage.winmd present it never reaches
/// Windows.winmd — a prefix with both behaves like one with none.
///
/// Moved aside rather than deleted (they are Wine's), into `.wine-shadowed`.
/// Returns how many were moved. THIS HAS TO RUN AFTER anything that boots
/// the prefix: wineboot copies the ten files straight back from wine.inf.
pub fn clearShadowingWinmds(t: *task_mod.Task, rc: *const RunCtx) usize {
    const io = t.io;
    var sbuf: [std.fs.max_path_bytes]u8 = undefined;
    const system32 = system32Path(rc, &sbuf);
    if (system32.len == 0) return 0;
    var dbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dest_dir = std.fmt.bufPrint(&dbuf, "{s}/WinMetadata", .{system32}) catch return 0;
    var dir = Io.Dir.cwd().openDir(io, dest_dir, .{ .iterate = true }) catch return 0;
    defer dir.close(io);

    const has_combined = blk: {
        var abuf: [std.fs.max_path_bytes]u8 = undefined;
        const combined = std.fmt.bufPrint(&abuf, "{s}/Windows.winmd", .{dest_dir}) catch break :blk false;
        Io.Dir.cwd().access(io, combined, .{}) catch break :blk false;
        break :blk true;
    };

    var shadowed: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".winmd")) continue;
        if (std.mem.eql(u8, entry.name, "Windows.winmd")) continue;
        shadowed.append(t.alloc, t.alloc.dupe(u8, entry.name) catch continue) catch {};
    }
    if (shadowed.items.len == 0) {
        shadowed.deinit(t.alloc);
        return 0;
    }
    if (!has_combined) {
        // Nothing to shadow. Removing them here would leave the prefix with
        // no WinRT metadata at all, which is worse than the wrong metadata.
        t.logLine("   Per-namespace winmd files are present but Windows.winmd is not; leaving them alone");
        log.warn("prefix {s}: per-namespace winmds without Windows.winmd — left alone", .{rc.prefix_path});
        for (shadowed.items) |s| t.alloc.free(s);
        shadowed.deinit(t.alloc);
        return 0;
    }
    var abuf2: [std.fs.max_path_bytes]u8 = undefined;
    const aside_path = std.fmt.bufPrint(&abuf2, "{s}/.wine-shadowed", .{dest_dir}) catch return 0;
    Io.Dir.cwd().createDirPath(io, aside_path) catch {};
    var moved: usize = 0;
    for (shadowed.items) |name| {
        var fbuf: [std.fs.max_path_bytes]u8 = undefined;
        var tbuf: [std.fs.max_path_bytes]u8 = undefined;
        const from = std.fmt.bufPrint(&fbuf, "{s}/{s}", .{ dest_dir, name }) catch continue;
        const to = std.fmt.bufPrint(&tbuf, "{s}/{s}", .{ aside_path, name }) catch continue;
        Io.Dir.cwd().rename(from, Io.Dir.cwd(), to, io) catch continue;
        moved += 1;
        t.alloc.free(name);
    }
    shadowed.deinit(t.alloc);
    if (moved > 0) {
        t.logLineFmt("   Moved {d} shadowing .winmd files aside", .{moved});
        log.info("prefix {s}: moved {d} shadowing winmds aside", .{ rc.prefix_path, moved });
    }
    return moved;
}

/// `setup_winmetadata` / `_download_and_extract_winmetadata`: quiet the
/// prefix, remove the existing WinMetadata folder, download the tarball and
/// extract it into system32. The extract lands WinMetadata/ (the bundle's
/// own directory) inside system32.
fn installWinMetadataStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const io = t.io;

    // quiet the prefix; the metadata is read by Wine at startup
    {
        var env = try provision.baseEnv(t.alloc, rc);
        defer env.deinit();
        const argv = [_][]const u8{ "wineserver", "-k" };
        t.runBestEffort(&argv, .{ .raw = .fromSeconds(30), .clock = .awake }, &env);
    }

    var sbuf: [std.fs.max_path_bytes]u8 = undefined;
    const system32 = system32Path(rc, &sbuf);
    if (system32.len == 0) return error.Failed;
    try Io.Dir.cwd().createDirPath(io, system32);

    var dbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dest_dir = std.fmt.bufPrint(&dbuf, "{s}/WinMetadata", .{system32}) catch return error.NameTooLong;
    if (Io.Dir.cwd().access(io, dest_dir, .{})) |_| {
        Io.Dir.cwd().deleteTree(io, dest_dir) catch {};
        t.logLine("   Removed existing WinMetadata folder");
    } else |_| {}

    // the tarball is small; temp dir inside the prefix like the Python's
    var tmpbuf: [std.fs.max_path_bytes]u8 = undefined;
    const temp_dir = std.fmt.bufPrint(&tmpbuf, "{s}/.temp_winmetadata", .{rc.prefix_path}) catch return error.NameTooLong;
    Io.Dir.cwd().deleteTree(io, temp_dir) catch {};
    try Io.Dir.cwd().createDirPath(io, temp_dir);
    defer Io.Dir.cwd().deleteTree(io, temp_dir) catch {};

    var fbuf: [std.fs.max_path_bytes]u8 = undefined;
    const tar_path = std.fmt.bufPrint(&fbuf, "{s}/WinMetadata.tar.xz", .{temp_dir}) catch return error.NameTooLong;
    t.logLine("   Downloading WinMetadata…");
    try fetch.download(t.alloc, io, winmetadata_url, tar_path, &t.cancel_flag, .{
        .ctx = @ptrCast(t),
        .onBytes = &taskProgress,
    });

    t.logLine("   Extracting WinMetadata…");
    const argv = [_][]const u8{ "tar", "-xJf", tar_path, "-C", system32 };
    try t.runCommandEnv(&argv, .{ .raw = .fromSeconds(300), .clock = .awake }, null, null);

    if (!winmetadataInstalled(t.alloc, io, rc)) {
        t.logLine("   WinMetadata extraction failed - folder not found");
        log.err("prefix {s}: WinMetadata extraction produced no .winmd files", .{rc.prefix_path});
        return error.Failed;
    }
    // the shadowing files: extract just re-created them (wineboot would too)
    _ = clearShadowingWinmds(t, rc);
    t.logLine("   WinMetadata installed to system32");
}

fn taskProgress(opaque_ctx: ?*anyopaque, done: u64, total: ?u64) void {
    const t: *task_mod.Task = @ptrCast(@alignCast(opaque_ctx.?));
    if (total) |tot| {
        if (tot > 0) t.stepProgress(@as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(tot)));
    }
}

// ------------------------------------------------- WinRT facades --------

/// The .NET Framework WinRT facades that `winetricks dotnet48` leaves out.
/// The CLR cannot JIT Affinity's affinity:// callback handler without
/// System.Runtime.WindowsRuntime; the .NET 4.8 offline installer only
/// carries them inside its Windows 8+ servicing packages, which are not
/// installed under Wine — so they are extracted and copied into the GAC.
pub const winrt_facades = [_]struct { name: []const u8, sha256: []const u8 }{
    .{ .name = "System.Runtime.WindowsRuntime", .sha256 = pins.winrt_windowsruntime.sha256[0..] },
    .{ .name = "System.Runtime.WindowsRuntime.UI.Xaml", .sha256 = pins.winrt_xaml.sha256[0..] },
};

const dotnet48_installer_name = pins.dotnet48_installer.name;
const dotnet48_installer_url = "https://download.visualstudio.microsoft.com/download/pr/" ++
    "7afca223-55d2-470a-8edc-6a1739ae3252/abd170b4b0ec15ad0222a809b761a036/" ++ dotnet48_installer_name;
const dotnet48_installer_sha256 = pins.dotnet48_installer.sha256[0..];
const cab_name = "x64-Windows10.0-KB4486153-x64.cab";

fn gacPath(rc: *const RunCtx, buf: []u8, name: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/drive_c/windows/Microsoft.NET/assembly/GAC_MSIL/" ++
        "{s}/v4.0_4.0.0.0__b77a5c561934e089/{s}.dll", .{ rc.prefix_path, name, name }) catch null;
}

pub fn facadesInstalled(alloc: std.mem.Allocator, io: Io, rc: *const RunCtx) bool {
    for (&winrt_facades) |f| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const p = gacPath(rc, &buf, f.name) orelse return false;
        Io.Dir.cwd().access(io, p, .{}) catch return false;
        _ = alloc;
    }
    return true;
}

/// WinMetadata files the Canva sign-in callback needs on Wine 11+.
const canva_winmd = [_][]const u8{
    "windows.applicationmodel.datatransfer.winmd",
    "windows.foundation.winmd",
    "windows.storage.streams.winmd",
};

fn canvaWinmetadataInstalled(alloc: std.mem.Allocator, io: Io, rc: *const RunCtx) bool {
    var sbuf: [std.fs.max_path_bytes]u8 = undefined;
    const system32 = system32Path(rc, &sbuf);
    if (system32.len == 0) return false;
    for (&canva_winmd) |name| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "{s}/winmetadata/{s}", .{ system32, name }) catch return false;
        Io.Dir.cwd().access(io, p, .{}) catch return false;
        _ = alloc;
    }
    return true;
}

/// `canva_sign_in_wine_support`: "supported", "unsupported" or "unknown".
/// The fix supports Wine 11.18+ builds that carry the login metadata (the
/// datatransfer/foundation/storage.streams WinMetadata plus the
/// SharedStorageAccessManager activation); the stock Wine 11 line does not.
pub const WineSupport = enum { supported, unsupported, unknown };

pub fn canvaSignInWineSupport(t: *task_mod.Task, rc: *const RunCtx) WineSupport {
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse return .unknown;
    Io.Dir.cwd().access(t.io, wine_bin, .{}) catch return .unknown;
    // A build that resolves WinRT namespaces itself has what the stock line
    // lacks: with the WinMetadata and the facades installed, the callback
    // method compiles.
    if (wineResolvesWinrtNamespaces(t.alloc, t.io, rc)) return .supported;
    var env = provision.baseEnv(t.alloc, rc) catch return .unknown;
    defer env.deinit();
    const out = t.captureCommand(&.{ wine_bin, "--version" }, .{ .raw = .fromSeconds(30), .clock = .awake }, &env) catch return .unknown;
    defer t.alloc.free(out);
    const major = wineMajor(out) orelse return .unknown;
    if (major == 9 or major == 10) return .supported;
    if (major == 11 and canvaWinmetadataInstalled(t.alloc, t.io, rc)) return .supported;
    return .unsupported;
}

fn wineMajor(out: []const u8) ?u32 {
    const marker = std.mem.indexOf(u8, out, "wine-") orelse return null;
    var digits_end = marker + 5;
    while (digits_end < out.len and out[digits_end] >= '0' and out[digits_end] <= '9') digits_end += 1;
    if (digits_end == marker + 5) return null;
    return std.fmt.parseInt(u32, out[marker + 5 .. digits_end], 10) catch null;
}

/// `install_windowsruntime_facades`: download the .NET 4.8 offline
/// installer (pinned), pull the servicing cab out of it with 7z, extract
/// the two facade dlls, verify their checksums and copy them into the
/// prefix GAC. Skips honestly (warning, not failure) when the prefix's
/// Wine cannot run the fix or .NET 4.8 is missing.
fn installFacadesStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const io = t.io;
    if (facadesInstalled(t.alloc, io, rc)) {
        t.logLine("   WinRT facades are already in the prefix GAC");
        return;
    }

    switch (canvaSignInWineSupport(t, rc)) {
        .unknown => {
            t.logLine("   Could not run the prefix's Wine, skipping the WinRT facades");
            log.warn("prefix {s}: wine not runnable — skipping WinRT facades", .{rc.prefix_path});
            return; // warning, not a failed run
        },
        .unsupported => {
            t.logLine("   Skipping the WinRT facades: the Canva sign-in fix supports Wine 11.18 and later with login metadata");
            log.warn("prefix {s}: wine unsupported for WinRT facades", .{rc.prefix_path});
            return;
        },
        .supported => {},
    }
    if (!winetricks.hasDotnet48(t.alloc, rc, io)) {
        t.logLine("   .NET Framework 4.8 is not installed in the prefix, skipping the WinRT facades");
        log.warn("prefix {s}: no .NET 4.8 — skipping WinRT facades", .{rc.prefix_path});
        return;
    }
    if (!has7z(t)) {
        t.logLine("   7z not found, skipping the WinRT facades needed for Canva sign-in");
        log.warn("prefix {s}: no 7z — skipping WinRT facades", .{rc.prefix_path});
        return;
    }

    t.logLine("   Installing WinRT facades for .NET 4.8 (Canva sign-in)…");

    // the winetricks download cache, resolved the same way winetricks does
    var cbuf: [std.fs.max_path_bytes]u8 = undefined;
    const cache_dir = winetricksCacheDir(rc, &cbuf) orelse return error.Failed;
    var ibuf: [std.fs.max_path_bytes]u8 = undefined;
    const installer = std.fmt.bufPrint(&ibuf, "{s}/dotnet48/{s}", .{ cache_dir, dotnet48_installer_name }) catch return error.NameTooLong;
    try downloadDotnet48Installer(t, installer);

    // the prefix is on disk; /tmp may be RAM-backed and the cab is ~350 MB
    var tbuf: [std.fs.max_path_bytes]u8 = undefined;
    const temp_dir = std.fmt.bufPrint(&tbuf, "{s}/.winrt-facades", .{rc.prefix_path}) catch return error.NameTooLong;
    Io.Dir.cwd().deleteTree(io, temp_dir) catch {};
    try Io.Dir.cwd().createDirPath(io, temp_dir);
    defer Io.Dir.cwd().deleteTree(io, temp_dir) catch {};

    // 7z exits with 1 on warnings, so the extracted files decide success
    var cbuf2: [std.fs.max_path_bytes]u8 = undefined;
    const cab_path = std.fmt.bufPrint(&cbuf2, "{s}/{s}", .{ temp_dir, cab_name }) catch return error.NameTooLong;
    {
        var obuf: [std.fs.max_path_bytes]u8 = undefined;
        const out_opt = std.fmt.bufPrint(&obuf, "-o{s}", .{temp_dir}) catch return error.NameTooLong;
        const argv = [_][]const u8{ "7z", "e", "-y", out_opt, installer, cab_name };
        // 7z exits 1 on warnings; the extracted file check decides success
        t.runBestEffort(&argv, .{ .raw = .fromSeconds(600), .clock = .awake }, null);
    }
    Io.Dir.cwd().access(io, cab_path, .{}) catch {
        t.logLineFmt("   Could not extract {s}", .{cab_name});
        log.err("prefix {s}: 7z did not produce {s}", .{ rc.prefix_path, cab_name });
        return error.Failed;
    };

    var dllbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dll_dir = std.fmt.bufPrint(&dllbuf, "{s}/dll", .{temp_dir}) catch return error.NameTooLong;
    try Io.Dir.cwd().createDirPath(io, dll_dir);
    var odbuf: [std.fs.max_path_bytes]u8 = undefined;
    var p1: [160]u8 = undefined;
    var p2: [160]u8 = undefined;
    const out_arg = std.fmt.bufPrint(&odbuf, "-o{s}", .{dll_dir}) catch return error.NameTooLong;
    const pat1 = std.fmt.bufPrint(&p1, "msil_{s}_b77a5c561934e089_*/*", .{lower(p1[64..], winrt_facades[0].name) catch return error.NameTooLong}) catch return error.NameTooLong;
    const pat2 = std.fmt.bufPrint(&p2, "msil_{s}_b77a5c561934e089_*/*", .{lower(p2[64..], winrt_facades[1].name) catch return error.NameTooLong}) catch return error.NameTooLong;
    {
        const argv = [_][]const u8{ "7z", "e", "-y", out_arg, cab_path, pat1, pat2 };
        t.runBestEffort(&argv, .{ .raw = .fromSeconds(600), .clock = .awake }, null);
    }

    for (&winrt_facades) |f| {
        var sbuf: [std.fs.max_path_bytes]u8 = undefined;
        var lname_buf: [128]u8 = undefined;
        const lname = lower(&lname_buf, f.name) catch return error.NameTooLong;
        const source = std.fmt.bufPrint(&sbuf, "{s}/{s}.dll", .{ dll_dir, lname }) catch return error.NameTooLong;
        Io.Dir.cwd().access(io, source, .{}) catch {
            t.logLineFmt("   {s}.dll not found in {s}", .{ lname, cab_name });
            log.err("prefix {s}: {s}.dll missing from {s}", .{ rc.prefix_path, lname, cab_name });
            return error.Failed;
        };
        const digest = pins.sha256File(source, t.alloc, io) catch return error.Failed;
        var hex: [64]u8 = undefined;
        _ = std.fmt.bufPrint(&hex, "{x}", .{&digest}) catch unreachable;
        if (!std.ascii.eqlIgnoreCase(&hex, f.sha256)) {
            t.logLineFmt("   Unexpected checksum for {s}.dll, skipping the WinRT facades", .{lname});
            log.err("prefix {s}: checksum mismatch for {s}.dll — skipping facades", .{ rc.prefix_path, lname });
            return error.Failed;
        }
        var gbuf: [std.fs.max_path_bytes]u8 = undefined;
        const target = gacPath(rc, &gbuf, f.name) orelse return error.Failed;
        const parent = std.fs.path.dirname(target) orelse return error.Failed;
        try Io.Dir.cwd().createDirPath(io, parent);
        var stbuf: [std.fs.max_path_bytes]u8 = undefined;
        const staged = std.fmt.bufPrint(&stbuf, "{s}.tmp", .{target}) catch return error.NameTooLong;
        try Io.Dir.cwd().copyFile(source, Io.Dir.cwd(), staged, io, .{});
        try Io.Dir.cwd().rename(staged, Io.Dir.cwd(), target, io);
    }
    t.logLine("   WinRT facades for .NET 4.8 installed");
    log.info("prefix {s}: WinRT facades installed", .{rc.prefix_path});
}

fn lower(buf: []u8, s: []const u8) ![]const u8 {
    if (s.len > buf.len) return error.NameTooLong;
    return std.ascii.lowerString(buf[0..s.len], s);
}

fn has7z(t: *task_mod.Task) bool {
    const argv = [_][]const u8{ "7z", "i" };
    const out = t.captureCommand(&argv, .{ .raw = .fromSeconds(20), .clock = .awake }, null) catch return false;
    t.alloc.free(out);
    return true;
}

/// winetricks' download cache: W_CACHE, WINETRICKS_DIR/cache, else
/// $XDG_CACHE_HOME or ~/.cache + /winetricks. Read from the run's
/// environment block (0.18 has no ambient getenv).
fn winetricksCacheDir(rc: *const RunCtx, buf: []u8) ?[]const u8 {
    const trim = struct {
        fn f(s: []const u8) []const u8 {
            return std.mem.trim(u8, s, " \t\r\n");
        }
    }.f;
    var w_cache: ?[]const u8 = null;
    var wt_dir: ?[]const u8 = null;
    var xdg: ?[]const u8 = null;
    var home: ?[]const u8 = null;
    for (rc.environ_entries) |entry| {
        const s = std.mem.span(entry);
        if (std.mem.startsWith(u8, s, "W_CACHE=")) w_cache = trim(s[8..]);
        if (std.mem.startsWith(u8, s, "WINETRICKS_DIR=")) wt_dir = trim(s[15..]);
        if (std.mem.startsWith(u8, s, "XDG_CACHE_HOME=")) xdg = trim(s[15..]);
        if (std.mem.startsWith(u8, s, "HOME=")) home = trim(s[5..]);
    }
    if (w_cache) |w| if (w.len > 0) return w;
    if (wt_dir) |d| if (d.len > 0) return std.fmt.bufPrint(buf, "{s}/cache", .{std.mem.trimEnd(u8, d, "/")}) catch null;
    if (xdg) |x| if (x.len > 0) return std.fmt.bufPrint(buf, "{s}/winetricks", .{std.mem.trimEnd(u8, x, "/")}) catch null;
    const h = home orelse return null;
    if (h.len == 0) return null;
    return std.fmt.bufPrint(buf, "{s}/.cache/winetricks", .{h}) catch null;
}

/// `_download_dotnet48_installer`: into the winetricks cache, verified.
/// Same recovery as winetricks: a bad file is kept aside as `.bak` and
/// downloaded again. Downloads to `.part`, verifies, then renames.
fn downloadDotnet48Installer(t: *task_mod.Task, installer: []const u8) !void {
    const io = t.io;
    if (Io.Dir.cwd().access(io, installer, .{})) |_| {
        const digest = pins.sha256File(installer, t.alloc, io) catch return error.Failed;
        var hex: [64]u8 = undefined;
        _ = std.fmt.bufPrint(&hex, "{x}", .{&digest}) catch unreachable;
        if (std.ascii.eqlIgnoreCase(&hex, dotnet48_installer_sha256)) return;
        // keep the bad file aside and download again
        var bbuf: [std.fs.max_path_bytes]u8 = undefined;
        const bak = std.fmt.bufPrint(&bbuf, "{s}.bak", .{installer}) catch return error.NameTooLong;
        try Io.Dir.cwd().rename(installer, Io.Dir.cwd(), bak, io);
        t.logLineFmt("   Checksum mismatch for {s}, downloading it again", .{std.fs.path.basename(installer)});
        log.warn("dotnet48 installer at {s} failed its checksum — redownloading", .{installer});
    } else |_| {}

    if (std.fs.path.dirname(installer)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const partial = std.fmt.bufPrint(&pbuf, "{s}.part", .{installer}) catch return error.NameTooLong;
    defer Io.Dir.cwd().deleteFile(io, partial) catch {};
    t.logLine("   Downloading the .NET Framework 4.8 offline installer…");
    try fetch.download(t.alloc, io, dotnet48_installer_url, partial, &t.cancel_flag, .{
        .ctx = @ptrCast(t),
        .onBytes = &taskProgress,
    });
    const digest = pins.sha256File(partial, t.alloc, io) catch return error.Failed;
    var hex: [64]u8 = undefined;
    _ = std.fmt.bufPrint(&hex, "{x}", .{&digest}) catch unreachable;
    if (!std.ascii.eqlIgnoreCase(&hex, dotnet48_installer_sha256)) {
        t.logLine("   Checksum mismatch for the downloaded installer");
        log.err("dotnet48 offline installer failed its pin after download", .{});
        return error.Failed;
    }
    try Io.Dir.cwd().rename(partial, Io.Dir.cwd(), installer, io);
}

// ----------------------------------------------------- plan steps -------


// ------------------------------------------- combined metadata + WinTypes

const wintypes_url = "https://github.com/ElementalWarrior/wine-wintypes.dll-for-affinity/raw/refs/heads/master/wintypes_shim.dll.so";

fn countWinmd(alloc_ignored: std.mem.Allocator, io: Io, dir_path: []const u8) usize {
    _ = alloc_ignored;
    var d = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return 0;
    defer d.close(io);
    var n: usize = 0;
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind == .file and std.mem.endsWith(u8, e.name, ".winmd")) n += 1;
    }
    return n;
}

fn realStamp(t: *task_mod.Task, buf: []u8) []const u8 {
    const ts = std.Io.Timestamp.now(t.io, .real);
    const secs: u64 = @intCast(@max(0, @divTrunc(ts.nanoseconds, std.time.ns_per_s)));
    return std.fmt.bufPrint(buf, "{d:0>10}", .{secs}) catch "0";
}

fn downloadWinMetadataArchive(t: *task_mod.Task, temp_dir: []const u8) ![]const u8 {
    const io = t.io;
    Io.Dir.cwd().deleteTree(io, temp_dir) catch {};
    try Io.Dir.cwd().createDirPath(io, temp_dir);
    var fbuf: [std.fs.max_path_bytes]u8 = undefined;
    const tar_path = std.fmt.bufPrint(&fbuf, "{s}/WinMetadata.tar.xz", .{temp_dir}) catch return error.NameTooLong;
    t.logLine("   Downloading WinMetadata…");
    try fetch.download(t.alloc, io, winmetadata_url, tar_path, &t.cancel_flag, .{
        .ctx = @ptrCast(t),
        .onBytes = &taskProgress,
    });
    const argv = [_][]const u8{ "tar", "-xJf", tar_path, "-C", temp_dir };
    try t.runCommandEnv(&argv, .{ .raw = .fromSeconds(300), .clock = .awake }, null, null);
    return t.alloc.dupe(u8, tar_path) catch error.OutOfMemory;
}

/// `install_combined_winmetadata`: install ONLY the combined Windows.winmd
/// into the prefix (the per-namespace winmds shadow it and break handing a
/// document to Affinity). Reuses the same archive as setup_winmetadata.
pub fn installCombinedWinMetadata(t: *task_mod.Task, rc: *const RunCtx) !void {
    const io = t.io;
    _ = clearShadowingWinmds(t, rc);
    var sbuf: [std.fs.max_path_bytes]u8 = undefined;
    const system32 = system32Path(rc, &sbuf);
    if (system32.len == 0) return error.Failed;
    var dbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dest_dir = std.fmt.bufPrint(&dbuf, "{s}/WinMetadata", .{system32}) catch return error.NameTooLong;
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dest = std.fmt.bufPrint(&wbuf, "{s}/Windows.winmd", .{dest_dir}) catch return error.NameTooLong;
    if (Io.Dir.cwd().access(io, dest, .{})) |_| {
        t.logLine("   Windows.winmd already installed");
        _ = clearShadowingWinmds(t, rc);
        return;
    } else |_| {}
    var tbuf: [std.fs.max_path_bytes]u8 = undefined;
    const temp = std.fmt.bufPrint(&tbuf, "{s}/.temp_winmetadata", .{rc.prefix_path}) catch return error.NameTooLong;
    defer Io.Dir.cwd().deleteTree(io, temp) catch {};
    _ = try downloadWinMetadataArchive(t, temp);
    var srcc_buf: [std.fs.max_path_bytes]u8 = undefined;
    const src = std.fmt.bufPrint(&srcc_buf, "{s}/WinMetadata/Windows.winmd", .{temp}) catch return error.NameTooLong;
    Io.Dir.cwd().access(io, src, .{}) catch {
        t.logLine("   Windows.winmd missing from the archive");
        return error.Failed;
    };
    try Io.Dir.cwd().createDirPath(io, dest_dir);
    try Io.Dir.cwd().copyFile(src, Io.Dir.cwd(), dest, io, .{});
    t.logLine("   Windows.winmd installed");
    _ = clearShadowingWinmds(t, rc);
}

/// `setup_wintypes_dll_override`: force the WinTypes shim (`wintypes=native`).
pub fn setupWintypesDllOverride(t: *task_mod.Task, rc: *const RunCtx) void {
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse {
        t.logLine("   warning: the prefix's Wine was not found — wintypes override left as it is");
        return;
    };
    var env = provision.baseEnv(t.alloc, rc) catch return;
    defer env.deinit();
    const argv = [_][]const u8{
        wine_bin, "reg", "add", "HKCU\\Software\\Wine\\DllOverrides",
        "/v", "wintypes", "/t", "REG_SZ", "/d", "native", "/f",
    };
    t.runCommandEnv(&argv, .{ .raw = .fromSeconds(120), .clock = .awake }, &env, null) catch |err| {
        if (err == error.Cancelled) return;
        t.logLineFmt("   warning: could not configure the wintypes.dll override ({s})", .{@errorName(err)});
        return;
    };
    t.logLine("   wintypes.dll override configured as Native (Windows)");
}

fn downloadWintypesDll(t: *task_mod.Task, dest: []const u8) !void {
    try fetch.download(t.alloc, t.io, wintypes_url, dest, &t.cancel_flag, .{
        .ctx = @ptrCast(t),
        .onBytes = &taskProgress,
    });
}

/// `copy_wintypes_dll_for_all_apps`: download the pinned-source WinTypes
/// shim and place wintypes.dll beside every installed Affinity exe.
pub fn copyWintypesDllForAllApps(t: *task_mod.Task, rc: *const RunCtx) void {
    const io = t.io;
    var tbuf: [std.fs.max_path_bytes]u8 = undefined;
    const temp_dir = std.fmt.bufPrint(&tbuf, "{s}/.temp_wintypes", .{rc.prefix_path}) catch return;
    Io.Dir.cwd().createDirPath(io, temp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, temp_dir) catch {};
    var fbuf: [std.fs.max_path_bytes]u8 = undefined;
    const temp = std.fmt.bufPrint(&fbuf, "{s}/wintypes.dll", .{temp_dir}) catch return;
    t.logLine("   Downloading wintypes.dll…");
    downloadWintypesDll(t, temp) catch |err| {
        if (err == error.Cancelled) return;
        t.logLineFmt("   warning: failed to download wintypes.dll ({s})", .{@errorName(err)});
        return;
    };
    const apps = [_]struct { dir: []const u8, exe: []const u8 }{
        .{ .dir = "Photo 2", .exe = "Photo.exe" },
        .{ .dir = "Designer 2", .exe = "Designer.exe" },
        .{ .dir = "Publisher 2", .exe = "Publisher.exe" },
        .{ .dir = "Affinity", .exe = "Affinity.exe" },
    };
    var copied: usize = 0;
    for (apps) |a| {
        var abuf: [std.fs.max_path_bytes]u8 = undefined;
        const dir = std.fmt.bufPrint(&abuf, "{s}/drive_c/Program Files/Affinity/{s}", .{ rc.prefix_path, a.dir }) catch continue;
        var ebuf: [std.fs.max_path_bytes]u8 = undefined;
        const exe = std.fmt.bufPrint(&ebuf, "{s}/{s}", .{ dir, a.exe }) catch continue;
        Io.Dir.cwd().access(io, exe, .{}) catch continue;
        var dbuf: [std.fs.max_path_bytes]u8 = undefined;
        const dest = std.fmt.bufPrint(&dbuf, "{s}/wintypes.dll", .{dir}) catch continue;
        Io.Dir.cwd().copyFile(temp, Io.Dir.cwd(), dest, io, .{}) catch continue;
        t.logLineFmt("   copied wintypes.dll to {s}", .{a.dir});
        copied += 1;
    }
    if (copied > 0) {
        t.logLineFmt("   Copied wintypes.dll for {d} app(s)", .{copied});
    } else {
        t.logLine("   No Affinity apps found to copy wintypes.dll");
    }
}

/// `refresh_winmetadata`: keep the existing WinMetadata directory aside
/// (never delete it), install the combined metadata, the WinTypes shim and
/// override, and clear the shadowing per-namespace files last.
pub fn refreshWinMetadata(t: *task_mod.Task, rc: *const RunCtx) !void {
    const io = t.io;
    {
        var env = try provision.baseEnv(t.alloc, rc);
        defer env.deinit();
        const argv = [_][]const u8{ "wineserver", "-k" };
        t.runBestEffort(&argv, .{ .raw = .fromSeconds(30), .clock = .awake }, &env);
    }
    // Python sleeps 2 s after wineserver -k so registry files settle before
    // the WinMetadata folder is renamed/replaced.
    Clock.Duration.sleep(.{ .raw = .fromSeconds(2), .clock = .awake }, io) catch {};
    var sbuf: [std.fs.max_path_bytes]u8 = undefined;
    const system32 = system32Path(rc, &sbuf);
    if (system32.len == 0) return error.Failed;
    var dbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dest_dir = std.fmt.bufPrint(&dbuf, "{s}/WinMetadata", .{system32}) catch return error.NameTooLong;
    var before: usize = countWinmd(t.alloc, io, dest_dir);
    if (before == 0) {
        var lbuf: [std.fs.max_path_bytes]u8 = undefined;
        const lower_dir = std.fmt.bufPrint(&lbuf, "{s}/winmetadata", .{system32}) catch "";
        if (lower_dir.len > 0) before = countWinmd(t.alloc, io, lower_dir);
    }
    if (Io.Dir.cwd().statFile(io, dest_dir, .{})) |_| {
        var stamp_buf: [32]u8 = undefined;
        const stamp = realStamp(t, &stamp_buf);
        var kept_buf: [std.fs.max_path_bytes]u8 = undefined;
        var n: usize = 1;
        var kept = std.fmt.bufPrint(&kept_buf, "{s}/WinMetadata.replaced-{s}", .{ system32, stamp }) catch return error.NameTooLong;
        while (Io.Dir.cwd().statFile(io, kept, .{})) |_| {
            n += 1;
            kept = std.fmt.bufPrint(&kept_buf, "{s}/WinMetadata.replaced-{s}.{d}", .{ system32, stamp, n }) catch return error.NameTooLong;
        } else |_| {}
        Io.Dir.cwd().rename(dest_dir, Io.Dir.cwd(), kept, io) catch |err| {
            t.logLineFmt("   Could not move the existing WinMetadata aside: {s}. Stopping rather than risking the copy that is there.", .{@errorName(err)});
            return error.Failed;
        };
        t.logLineFmt("   Existing WinMetadata ({d} files) kept at {s}", .{ before, std.fs.path.basename(kept) });
        // Prune old backups, keeping the newest 3.
        if (Io.Dir.openDirAbsolute(io, system32, .{ .iterate = true })) |d_const| {
            var d = d_const;
            defer d.close(io);
            var names: std.ArrayList([]const u8) = .empty;
            var it = d.iterate();
            while (it.next(io) catch null) |e| {
                if (e.kind != .directory) continue;
                if (!std.mem.startsWith(u8, e.name, "WinMetadata.replaced-")) continue;
                names.append(t.alloc, t.alloc.dupe(u8, e.name) catch continue) catch {};
            }
            std.mem.sort([]const u8, names.items, {}, struct {
                fn lt(_: void, a: []const u8, b: []const u8) bool { return std.mem.lessThan(u8, a, b); }
            }.lt);
            if (names.items.len > 3) {
                const drop = names.items.len - 3;
                for (names.items[0..drop]) |name| {
                    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
                    const path = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ system32, name }) catch continue;
                    Io.Dir.cwd().deleteTree(io, path) catch {};
                }
            }
        } else |_| {}
    } else |_| {}

    Io.Dir.cwd().createDirPath(io, system32) catch {};
    const ver = if (@import("gpucfg.zig").currentWineVersion(t, rc)) |v| t.alloc.dupe(u8, v) catch "" else "";
    if (std.mem.eql(u8, ver, "9.14") or std.mem.eql(u8, ver, "10.10")) {
        t.logLine("   Installing fresh WinMetadata…");
        installWinMetadataStep(t, null) catch |err| {
            t.logLineFmt("   warning: legacy WinMetadata setup failed ({s})", .{@errorName(err)});
        };
    } else if (wineResolvesWinrtNamespaces(t.alloc, io, rc)) {
        t.logLine("   Installing fresh Windows.winmd…");
        try installCombinedWinMetadata(t, rc);
        t.logLine("   Setting up wintypes.dll override…");
        setupWintypesDllOverride(t, rc);
        t.logLine("   Copying wintypes.dll for installed Affinity apps…");
        copyWintypesDllForAllApps(t, rc);
        _ = clearShadowingWinmds(t, rc);
    } else {
        t.logLine("   Skipping WinMetadata and wintypes.dll setup for this Wine (not needed)");
    }
    const after: usize = countWinmd(t.alloc, io, dest_dir);
    if (before > after and after > 0) {
        t.logLineFmt("   Note: this prefix had {d} metadata files and now has {d}; the previous set was kept aside.", .{ before, after });
    }
}

fn refreshWinMetadataStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    refreshWinMetadata(t, rcOf(t)) catch |err| {
        if (err == error.Cancelled) return err;
        t.logLineFmt("   warning: WinMetadata refresh did not complete ({s})", .{@errorName(err)});
        log.warn("prefix {s}: WinMetadata refresh failed ({s})", .{ rcOf(t).prefix_path, @errorName(err) });
        return;
    };
}

fn combinedMetadataStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    if (wineResolvesWinrtNamespaces(t.alloc, t.io, rc)) {
        t.logLine("   Setting up Windows Metadata…");
        // Python install_combined_winmetadata logs a warning and returns False;
        // metadata is a post-install extra, not an install failure.
        installCombinedWinMetadata(t, rc) catch |err| {
            if (err == error.Cancelled) return err;
            t.logLineFmt("   warning: could not install Windows.winmd ({s})", .{@errorName(err)});
            log.warn("prefix {s}: combined WinMetadata failed ({s})", .{ rc.prefix_path, @errorName(err) });
            return;
        };
    } else {
        t.logLine("   Skipping WinMetadata setup: this Wine stubs RoResolveNamespace, so the metadata would never be read");
    }
}

fn winrtFacadesStepSafe(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    installFacadesStep(t, ctx) catch |err| {
        if (err == error.Cancelled) return err;
        t.logLineFmt("   warning: WinRT facades were not installed ({s})", .{@errorName(err)});
        log.warn("prefix {s}: WinRT facades skipped ({s})", .{ rcOf(t).prefix_path, @errorName(err) });
        return;
    };
}

fn webview2StepSafe(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    webview2Step(t, ctx) catch |err| {
        if (err == error.Cancelled) return err;
        // Python ensure_webview2_runtime: failure is a warning; Help stays
        // blank until the user reruns Install WebView2.
        t.logLineFmt("   warning: WebView2 Runtime was not installed ({s})", .{@errorName(err)});
        t.logLine("   Affinity's Help needs the WebView2 Runtime; add it later with 'Install WebView2'.");
        log.warn("prefix {s}: WebView2 install failed ({s})", .{ rcOf(t).prefix_path, @errorName(err) });
        return;
    };
}

fn webview2ConfigureStepSafe(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    webview2ConfigureStep(t, ctx) catch |err| {
        if (err == error.Cancelled) return err;
        t.logLineFmt("   warning: WebView2 configuration failed ({s})", .{@errorName(err)});
        return;
    };
}

fn finaliseMetadataStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    _ = clearShadowingWinmds(t, rc);
}

pub const steps = struct {
    pub const install_winmetadata = task_mod.Step{
        .name = "Download and extract the WinMetadata bundle",
        .kind = .real,
        .expected_s = 60,
        .run = &refreshWinMetadataStep,
    };
    pub const combined_metadata = task_mod.Step{
        .name = "Prepare Windows metadata",
        .kind = .real,
        .expected_s = 30,
        .run = &combinedMetadataStep,
    };
    pub const finalise = task_mod.Step{
        .name = "Finalise WinRT metadata",
        .kind = .real,
        .expected_s = 10,
        .run = &finaliseMetadataStep,
    };
    pub const clear_shadowing = task_mod.Step{
        .name = "Clear shadowing .winmd files",
        .kind = .real,
        .expected_s = 10,
        .run = &shadowClearStep,
    };
    pub const check_winmd = task_mod.Step{
        .name = "Check the combined metadata",
        .kind = .real,
        .expected_s = 5,
        .run = &winmdCheckStep,
    };
    pub const ngen = task_mod.Step{
        .name = "Compile the app to native code",
        .kind = .real,
        .expected_s = 120,
        .run = &ngenStep,
    };
    pub const webview2 = task_mod.Step{
        .name = "Download the WebView2 runtime",
        .kind = .real,
        .expected_s = 120,
        .run = &webview2StepSafe,
    };
    pub const webview2_configure = task_mod.Step{
        .name = "Install into the prefix",
        .kind = .real,
        .expected_s = 120,
        .run = &webview2ConfigureStepSafe,
    };
    pub const winrt_facades = task_mod.Step{
        .name = "Install WinRT interop facades",
        .kind = .real,
        .expected_s = 30,
        .run = &winrtFacadesStepSafe,
    };
};

fn shadowClearStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const moved = clearShadowingWinmds(t, rcOf(t));
    if (moved == 0) t.logLine("   No shadowing .winmd files found");
}

fn webview2ConfigureStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    var env = try webview2Env(t, rc);
    defer env.deinit();
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse "wine";
    try configureWebview2(t, rc, &env, wine_bin);
    t.logLine("   WebView2 Runtime configuration verified");
}

fn winmdCheckStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    var sbuf: [std.fs.max_path_bytes]u8 = undefined;
    const system32 = system32Path(rc, &sbuf);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const combined = std.fmt.bufPrint(&buf, "{s}/WinMetadata/Windows.winmd", .{system32}) catch return error.NameTooLong;
    Io.Dir.cwd().access(t.io, combined, .{}) catch {
        t.logLine("   Windows.winmd missing from the installed metadata");
        log.err("prefix {s}: Windows.winmd missing after install", .{rc.prefix_path});
        return error.Failed;
    };
    t.logLine("   Windows.winmd is in place");
}

// ------------------------------------------------------- WebView2 -------

const webview2_url = "https://github.com/ryzendew/AffinityOnLinux/releases/download/10.4-Wine-Affinity/MicrosoftEdgeWebView2RuntimeInstallerX64.exe";
const webview2_installer_name = "MicrosoftEdgeWebView2RuntimeInstallerX64.exe";
const edge_update_key = "SOFTWARE\\\\WOW6432Node\\\\Microsoft\\\\EdgeUpdate\\\\Clients\\\\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}";

/// Wine tools for WebView2, preferring the prefix's own build. The runtime
/// must be installed with the same Wine that runs the prefix — a
/// wineserver/runtime mismatch breaks it.
fn webview2Env(t: *task_mod.Task, rc: *const RunCtx) !std.process.Environ.Map {
    var env = try provision.baseEnv(t.alloc, rc);
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    if (winetricks.prefixWinePath(rc, &wbuf)) |wine_bin| {
        Io.Dir.cwd().access(t.io, wine_bin, .{}) catch return env;
        const dir = std.fs.path.dirname(wine_bin) orelse return env;
        try env.put("WINE", wine_bin);
        try env.put("WINELOADER", wine_bin);
        const old_path = env.get("PATH") orelse "";
        const merged = try std.fmt.allocPrint(t.alloc, "{s}:{s}", .{ dir, old_path });
        try env.put("PATH", merged);
        var sbuf: [std.fs.max_path_bytes]u8 = undefined;
        const ws = std.fmt.bufPrint(&sbuf, "{s}/wineserver", .{dir}) catch return env;
        Io.Dir.cwd().access(t.io, ws, .{}) catch {
            return env;
        };
        try env.put("WINESERVER", ws);
    }
    return env;
}

/// msedgewebview2.exe in place? It lives in a per-version folder under
/// EdgeWebView/Application. This is the Python `_webview2_runtime_present`
/// file-only check (used by the setup watcher, where the registry key can
/// exist before the files are fully written).
pub fn webview2RuntimeFilesPresent(alloc: std.mem.Allocator, io: Io, rc: *const RunCtx) bool {
    _ = alloc;
    for ([_][]const u8{ "Program Files (x86)", "Program Files" }) |pf| {
        var abuf: [std.fs.max_path_bytes]u8 = undefined;
        const app_dir = std.fmt.bufPrint(&abuf, "{s}/drive_c/{s}/Microsoft/EdgeWebView/Application", .{ rc.prefix_path, pf }) catch continue;
        var dir = Io.Dir.cwd().openDir(io, app_dir, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            var ebuf: [std.fs.max_path_bytes]u8 = undefined;
            const exe = std.fmt.bufPrint(&ebuf, "{s}/{s}/msedgewebview2.exe", .{ app_dir, entry.name }) catch continue;
            if (Io.Dir.cwd().access(io, exe, .{})) |_| {
                return true;
            } else |_| {}
        }
    }
    return false;
}

/// msedgewebview2.exe in place, or the EdgeUpdate client registry key.
/// The registry fallback reads system.reg directly instead of paying
/// wineserver startup for `wine reg query`.
pub fn webview2RuntimePresent(alloc: std.mem.Allocator, io: Io, rc: *const RunCtx) bool {
    if (webview2RuntimeFilesPresent(alloc, io, rc)) return true;
    return regMod.keyExists(alloc, io, rc.prefix_path, "HKLM", "SOFTWARE\\WOW6432Node\\Microsoft\\EdgeUpdate\\Clients\\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}");
}

// Wine's own background processes, which never count as WebView2 setup work
// (Python WINE_SERVICE_EXES): mscorsvw.exe is .NET's ngen service from the
// step just before WebView2.
const WINE_SERVICE_EXES = [_][]const u8{
    "services.exe", "winedevice.exe", "svchost.exe", "plugplay.exe", "rpcss.exe",
    "lsass.exe", "explorer.exe", "start.exe", "conhost.exe", "wineboot.exe", "mscorsvw.exe",
};
const WINE_LOADER_EXES = [_][]const u8{
    "wine", "wine64", "wineserver", "wine-preloader", "wine64-preloader",
};

fn inNameList(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

const Webview2Procs = struct {
    updaters: []i32 = &.{},
    others: []i32 = &.{},
};

fn freeWebview2Procs(alloc: std.mem.Allocator, procs: Webview2Procs) void {
    if (procs.updaters.len > 0) alloc.free(procs.updaters);
    if (procs.others.len > 0) alloc.free(procs.others);
}

/// `_webview2_setup_processes`: this prefix's Wine processes split into
/// Edge's updaters and the rest, excluding Wine services/loader processes.
fn webview2SetupProcesses(alloc: std.mem.Allocator, io: Io, rc: *const RunCtx) !Webview2Procs {
    const pids = proc_mod.prefixPids(alloc, io, rc.prefix_path) catch return .{};
    defer if (pids.len > 0) alloc.free(pids);
    var updaters: std.ArrayList(i32) = .empty;
    errdefer updaters.deinit(alloc);
    var others: std.ArrayList(i32) = .empty;
    errdefer others.deinit(alloc);
    for (pids) |pid| {
        const arg0 = proc_mod.processArg0(alloc, io, pid) orelse continue;
        defer alloc.free(arg0);
        // basename after either slash (Wine cmdline uses Windows backslashes)
        var base = arg0;
        if (std.mem.lastIndexOfAny(u8, arg0, "/\\")) |at| base = arg0[at + 1 ..];
        if (base.len == 0 or base.len > 255) continue;
        var lbuf: [256]u8 = undefined;
        const name = std.ascii.lowerString(lbuf[0..base.len], base);
        if (std.mem.startsWith(u8, name, "microsoftedgeupdate")) {
            try updaters.append(alloc, pid);
        } else if (!inNameList(&WINE_SERVICE_EXES, name) and !inNameList(&WINE_LOADER_EXES, name)) {
            try others.append(alloc, pid);
        }
    }
    return .{
        .updaters = try updaters.toOwnedSlice(alloc),
        .others = try others.toOwnedSlice(alloc),
    };
}

fn sleepCancelable(t: *task_mod.Task, ms: u64) bool {
    var left = ms;
    while (left > 0) {
        if (t.cancel_flag.load(.acquire)) return false;
        const chunk = @min(100, left);
        Clock.Duration.sleep(.{ .raw = .fromMilliseconds(@intCast(chunk)), .clock = .awake }, t.io) catch return false;
        left -= chunk;
    }
    return !t.cancel_flag.load(.acquire);
}

/// `_release_webview2_wait`: stop the wait once the runtime is installed and
/// only Edge's updater is left. The setup leaves MicrosoftEdgeUpdate.exe /c
/// behind and it never exits, so `wine start /wait` (or the inherited stdout
/// pipe) would otherwise wait out the whole hour-long stall timeout.
fn webview2ReleaseWait(t: *task_mod.Task, rc: *const RunCtx, stop: *const std.atomic.Value(bool)) void {
    const alloc = std.heap.smp_allocator;
    var quiet_since: ?Clock.Timestamp = null;
    while (!stop.load(.acquire) and !t.cancel_flag.load(.acquire)) {
        // interval = 2 s, in 100 ms slices so stop is immediate
        var slept: u64 = 0;
        while (slept < 2000) : (slept += 100) {
            if (stop.load(.acquire) or t.cancel_flag.load(.acquire)) return;
            Clock.Duration.sleep(.{ .raw = .fromMilliseconds(100), .clock = .awake }, t.io) catch return;
        }
        const installed = webview2RuntimeFilesPresent(alloc, t.io, rc);
        const procs = webview2SetupProcesses(alloc, t.io, rc) catch continue;
        defer freeWebview2Procs(alloc, procs);
        if (!(installed and procs.updaters.len > 0 and procs.others.len == 0)) {
            quiet_since = null;
            continue;
        }
        const now = Clock.Timestamp.now(t.io, .awake);
        if (quiet_since == null) quiet_since = now;
        const dt = quiet_since.?.durationTo(now);
        if (dt.raw.nanoseconds < 10 * std.time.ns_per_s) continue;
        t.logLine("   WebView2 Runtime installed; stopping Edge Update, which the setup leaves running");
        for (procs.updaters) |pid| _ = proc_mod.sendSigterm(pid);
        return;
    }
}

/// `_wait_for_webview2_setup`: after the installer command returns, wait
/// until the runtime is in place or only Wine's services/Edge updater remain
/// (max 600 s, settle 3 s, only this prefix's processes).
fn waitForWebview2Setup(t: *task_mod.Task, rc: *const RunCtx) bool {
    const alloc = std.heap.smp_allocator;
    var i: usize = 0;
    while (i < 300) : (i += 1) {
        if (t.cancel_flag.load(.acquire)) return false;
        const installed = webview2RuntimeFilesPresent(alloc, t.io, rc);
        const procs = webview2SetupProcesses(alloc, t.io, rc) catch Webview2Procs{};
        defer freeWebview2Procs(alloc, procs);
        if (installed or procs.others.len == 0) {
            if (!sleepCancelable(t, 3000)) return false;
            if (webview2RuntimeFilesPresent(alloc, t.io, rc)) {
                t.logLine("   WebView2 installer completed and files detected");
                return true;
            }
            const procs2 = webview2SetupProcesses(alloc, t.io, rc) catch Webview2Procs{};
            defer freeWebview2Procs(alloc, procs2);
            if (procs2.others.len == 0) {
                t.logLine("   WebView2 installer appears to have completed (files not yet detected)");
                return true;
            }
        }
        if (!sleepCancelable(t, 2000)) return false;
    }
    t.logLine("   WebView2 installer timeout reached - proceeding anyway");
    return true;
}

/// The WebView2 installer, kept after its first download for every later
/// prefix (it is the same ~180 MB file each time).
fn webview2CachePath(buf: []u8, rc: *const RunCtx) ?[]const u8 {
    var xdg: ?[]const u8 = null;
    var home: ?[]const u8 = null;
    for (rc.environ_entries) |entry| {
        const s = std.mem.span(entry);
        if (std.mem.startsWith(u8, s, "XDG_CACHE_HOME=")) xdg = std.mem.trim(u8, s[15..], " \t\r\n");
        if (std.mem.startsWith(u8, s, "HOME=")) home = std.mem.trim(u8, s[5..], " \t\r\n");
    }
    if (xdg) |x| if (x.len > 0) return std.fmt.bufPrint(buf, "{s}/AffinityOnLinux/webview2/{s}", .{ std.mem.trimEnd(u8, x, "/"), webview2_installer_name }) catch null;
    const h = home orelse return null;
    if (h.len == 0) return null;
    return std.fmt.bufPrint(buf, "{s}/.cache/AffinityOnLinux/webview2/{s}", .{ h, webview2_installer_name }) catch null;
}

/// `pe_file_version`: the FileVersion string in a PE's version resource, or
/// null. Validates a cached WebView2 installer before reusing it (a partial
/// or corrupt file must be downloaded again).
fn peFileVersion(alloc: std.mem.Allocator, io: Io, path: []const u8) ?[]const u8 {
    const data = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(400 * 1024 * 1024)) catch return null;
    const key = "F\x00i\x00l\x00e\x00V\x00e\x00r\x00s\x00i\x00o\x00n\x00\x00\x00";
    const at = std.mem.lastIndexOf(u8, data, key) orelse return null;
    var i = at + key.len;
    i += (4 - (i % 4)) % 4;
    if (i + 2 > data.len) return null;
    // decode UTF-16LE until the double NUL, collecting the leading version number
    var out: std.ArrayList(u8) = .empty;
    var j = i;
    while (j + 2 <= data.len) : (j += 2) {
        const cp = @as(u16, data[j]) | (@as(u16, data[j + 1]) << 8);
        if (cp == 0) break;
        if (cp < 128) out.append(alloc, @intCast(cp)) catch return null;
    }
    const text = std.mem.trim(u8, out.items, " \t\r\n");
    // re.match(r"\d+(?:\.\d+){1,3}", text)
    var end: usize = 0;
    var dots: usize = 0;
    while (end < text.len) {
        const c = text[end];
        if (c >= '0' and c <= '9') {
            end += 1;
        } else if (c == '.' and end > 0 and text[end - 1] >= '0' and text[end - 1] <= '9' and dots < 3) {
            dots += 1;
            end += 1;
        } else break;
    }
    if (dots == 0 or end == 0) return null;
    return alloc.dupe(u8, text[0..end]) catch null;
}

/// The WebView2 install + configuration, as one engine step (the Python
/// action `Install WebView2 Runtime (v3)`). Skips cleanly when the runtime
/// is already there; failures warn and restore Windows 11 compatibility.
fn webview2Step(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const io = t.io;
    var env = try webview2Env(t, rc);
    defer env.deinit();

    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const prefix_wine: []const u8 = blk: {
        if (winetricks.prefixWinePath(rc, &wbuf)) |wb| {
            if (Io.Dir.cwd().access(io, wb, .{})) |_| break :blk wb else |_| {}
        }
        break :blk "wine";
    };
    const wine_bin = prefix_wine;
    var cfgbuf: [std.fs.max_path_bytes]u8 = undefined;
    var use_cfg: []const u8 = "winecfg";
    if (std.fs.path.dirname(wine_bin)) |wine_dir| {
        if (std.fmt.bufPrint(&cfgbuf, "{s}/winecfg", .{wine_dir})) |wc| {
            if (Io.Dir.cwd().access(io, wc, .{})) |_| use_cfg = wc else |_| {}
        } else |_| {}
    }

    if (webview2RuntimePresent(t.alloc, io, rc) or regMod.keyExists(t.alloc, io, rc.prefix_path, "HKLM", "SOFTWARE\\WOW6432Node\\Microsoft\\EdgeUpdate\\Clients\\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}")) {
        t.logLine("   WebView2 Runtime is already installed. Skipping installation.");
        try configureWebview2(t, rc, &env, wine_bin);
        t.logLine("   WebView2 Runtime is installed and configured correctly.");
        return;
    }

    // Windows 11 compatibility first (WebView2 requires Win10/11)
    {
        const argv_stop = [_][]const u8{ "wineserver", "-k" };
        t.runBestEffort(&argv_stop, .{ .raw = .fromSeconds(30), .clock = .awake }, &env);
        const argv_cfg = [_][]const u8{ use_cfg, "-v", "win11" };
        t.runBestEffort(&argv_cfg, .{ .raw = .fromSeconds(120), .clock = .awake }, &env);
        t.logLine("   Windows 11 compatibility mode set");
    }

    t.logLine("   Downloading Microsoft Edge WebView2 Runtime…");
    var fbuf: [std.fs.max_path_bytes]u8 = undefined;
    const webview2_file = std.fmt.bufPrint(&fbuf, "{s}/{s}", .{ rc.prefix_path, webview2_installer_name }) catch return error.NameTooLong;
    var kept = false;
    var kbuf: [std.fs.max_path_bytes]u8 = undefined;
    if (webview2CachePath(&kbuf, rc)) |cached| {
        if (Io.Dir.cwd().access(io, cached, .{})) |_| {
            if (peFileVersion(t.alloc, io, cached)) |ver| {
                try Io.Dir.cwd().copyFile(cached, Io.Dir.cwd(), webview2_file, io, .{});
                t.logLineFmt("   Using the kept WebView2 Runtime installer ({s})", .{ver});
                kept = true;
            } else {
                t.logLine("   kept WebView2 installer has no valid version resource — downloading it again");
            }
        } else |_| {}
    }
    if (!kept) {
        try fetch.download(t.alloc, io, webview2_url, webview2_file, &t.cancel_flag, .{
            .ctx = @ptrCast(t),
            .onBytes = &taskProgress,
        });
        // keep for later prefixes only a valid installer; a partial copy
        // never takes the name
        if (peFileVersion(t.alloc, io, webview2_file) != null) {
            if (webview2CachePath(&kbuf, rc)) |cached| {
                if (std.fs.path.dirname(cached)) |parent| Io.Dir.cwd().createDirPath(io, parent) catch {};
                var pbuf: [std.fs.max_path_bytes]u8 = undefined;
                const partial = std.fmt.bufPrint(&pbuf, "{s}.part", .{cached}) catch null;
                if (partial) |part| {
                    Io.Dir.cwd().copyFile(webview2_file, Io.Dir.cwd(), part, io, .{}) catch {};
                    Io.Dir.cwd().rename(part, Io.Dir.cwd(), cached, io) catch {};
                }
            }
        }
    }

    t.logLine("   Installing Microsoft Edge WebView2 Runtime… (this may take a few minutes)");
    try env.put("WINEDEBUG", "-all");
    // Release the wait when the runtime is installed and only Edge Update is
    // left (Python `_release_webview2_wait`); the updater never exits on its
    // own and otherwise holds the pipe / `wine start /wait` for the full stall
    // timeout.
    var watcher_stop = std.atomic.Value(bool).init(false);
    var watcher = std.Io.async(t.io, webview2ReleaseWait, .{ t, rc, &watcher_stop });
    var watcher_joined = false;
    defer if (!watcher_joined) {
        watcher_stop.store(true, .release);
        _ = watcher.cancel(t.io);
        watcher.await(t.io);
    };
    // the installer is run and waited on like the Affinity one; a non-zero
    // exit is a warning, not a failure — the runtime often lands anyway
    const argv_run = [_][]const u8{ wine_bin, webview2_file };
    var ran_ok = true;
    t.runCommandEnv(&argv_run, .{ .raw = .fromSeconds(3600), .clock = .awake }, &env, null) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        ran_ok = false;
        t.logLine("   WebView2 installer may have completed despite non-zero exit code");
        log.warn("prefix {s}: webview2 installer exited {s}", .{ rc.prefix_path, @errorName(err) });
    };
    watcher_stop.store(true, .release);
    _ = watcher.cancel(t.io);
    watcher.await(t.io);
    watcher_joined = true;
    if (ran_ok) t.logLine("   WebView2 Runtime installation completed");

    // post-install polling (bounded 600 s), then a short wineserver wait
    t.logLine("   Waiting for WebView2 installer to complete (polling with timeout)…");
    if (!waitForWebview2Setup(t, rc)) return error.Cancelled;
    {
        var ws_buf: [std.fs.max_path_bytes]u8 = undefined;
        const ws_bin: []const u8 = blk: {
            if (env.get("WINESERVER")) |v| break :blk v;
            if (std.fs.path.dirname(wine_bin)) |dir| {
                if (std.fmt.bufPrint(&ws_buf, "{s}/wineserver", .{dir})) |p| break :blk p else |_| {}
            }
            break :blk "wineserver";
        };
        const ws_argv = [_][]const u8{ ws_bin, "-w" };
        t.runCommandEnv(&ws_argv, .{ .raw = .fromSeconds(30), .clock = .awake }, &env, null) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLine("   Wineserver wait timed out - installer may have finished");
        };
    }

    try configureWebview2(t, rc, &env, wine_bin);
    t.logLine("   WebView2 Runtime configuration applied");
    Io.Dir.cwd().deleteFile(io, webview2_file) catch {};
    t.logLine("   Microsoft Edge WebView2 Runtime installation completed — Help > View Help should now work");
}

/// `configure_webview2_runtime`: disable the Edge update services and set
/// msedgewebview2.exe to Windows 7 compatibility. As Windows 11 the WebView2
/// GPU process fails at startup and the v3 Help window stays empty.
fn configureWebview2(t: *task_mod.Task, rc: *const RunCtx, env: *std.process.Environ.Map, wine_bin: []const u8) !void {
    const io = t.io;
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const regedit = blk: {
        if (std.fs.path.dirname(wine_bin)) |dir| {
            const p = std.fmt.bufPrint(&wbuf, "{s}/regedit", .{dir}) catch break :blk "regedit";
            if (Io.Dir.cwd().access(io, p, .{})) |_| break :blk p else |_| {}
        }
        break :blk "regedit";
    };

    t.logLine("   Ensuring Edge Update services are disabled…");
    var rbuf: [std.fs.max_path_bytes]u8 = undefined;
    const reg_file = std.fmt.bufPrint(&rbuf, "{s}/disable-edge-update.reg", .{rc.prefix_path}) catch return error.NameTooLong;
    {
        const content =
            "Windows Registry Editor Version 5.00\n\n" ++
            "[HKEY_LOCAL_MACHINE\\System\\CurrentControlSet\\Services\\edgeupdate]\n" ++
            "\"Start\"=dword:00000004\n\n" ++
            "[HKEY_LOCAL_MACHINE\\System\\CurrentControlSet\\Services\\edgeupdatem]\n" ++
            "\"Start\"=dword:00000004\n";
        const f = try Io.Dir.cwd().createFile(io, reg_file, .{ .truncate = true });
        defer f.close(io);
        var wbuf2: [256]u8 = undefined;
        var w = f.writer(io, &wbuf2);
        try w.interface.writeAll(content);
        try w.interface.flush();
    }
    {
        const argv = [_][]const u8{ regedit, reg_file };
        t.runBestEffort(&argv, .{ .raw = .fromSeconds(120), .clock = .awake }, env);
    }
    Io.Dir.cwd().deleteFile(io, reg_file) catch {};

    t.logLine("   Setting msedgewebview2.exe to Windows 7 compatibility…");
    const argv7 = [_][]const u8{
        wine_bin,          "reg", "add",
        "HKCU\\Software\\Wine\\AppDefaults\\msedgewebview2.exe",
        "/v",              "Version",
        "/d",              "win7",
        "/f",
    };
    t.runBestEffort(&argv7, .{ .raw = .fromSeconds(120), .clock = .awake }, env);
}

// ----------------------------------------------------- ngen (NGC) -------

/// `precompile_affinity`: compile Affinity's .NET assemblies to native
/// images with ngen, as Windows does in the background. Under Wine nothing
/// does, so Affinity JIT-compiles at every launch; native images cut the
/// first studio switch from ~1.3 s to ~0.9 s. Failing is not an error — the
/// 64-bit ngen.exe has hung under Wine 11's new WoW64, so it has a deadline
/// and Affinity runs the same without native images, only slower to warm up.
/// `precompile_affinity(exe_path)`: native-image compile the app matching
/// `app_code` ("Add"/"Photo"/"Designer"/"Publisher"). A missing app or .NET
/// 4.8 is a silent/warning skip; failure never fails the install step.
pub fn precompileAffinity(t: *task_mod.Task, rc: *const RunCtx, app_code: []const u8) !void {
    const io = t.io;
    var ebuf: [std.fs.max_path_bytes]u8 = undefined;
    const rel: []const u8 = if (std.mem.eql(u8, app_code, "Photo"))
        "Photo 2/Photo.exe"
    else if (std.mem.eql(u8, app_code, "Designer"))
        "Designer 2/Designer.exe"
    else if (std.mem.eql(u8, app_code, "Publisher"))
        "Publisher 2/Publisher.exe"
    else
        "Affinity/Affinity.exe";
    const exe = std.fmt.bufPrint(&ebuf, "{s}/drive_c/Program Files/Affinity/{s}", .{ rc.prefix_path, rel }) catch return error.NameTooLong;
    Io.Dir.cwd().access(io, exe, .{}) catch return; // app not installed
    if (!winetricks.hasDotnet48(t.alloc, rc, io)) {
        t.logLine("   .NET Framework 4.8 is not installed in the prefix, skipping native images");
        log.warn("prefix {s}: no .NET 4.8 — skipping ngen", .{rc.prefix_path});
        return;
    }
    var fbuf: [std.fs.max_path_bytes]u8 = undefined;
    const framework = std.fmt.bufPrint(&fbuf, "{s}/drive_c/windows/Microsoft.NET/Framework64/v4.0.30319", .{rc.prefix_path}) catch return error.NameTooLong;
    var nbuf: [std.fs.max_path_bytes]u8 = undefined;
    const ngen = std.fmt.bufPrint(&nbuf, "{s}/ngen.exe", .{framework}) catch return error.NameTooLong;
    Io.Dir.cwd().access(io, ngen, .{}) catch {
        t.logLine("   ngen.exe not found in the prefix, skipping native images");
        log.warn("prefix {s}: ngen.exe missing — skipping ngen", .{rc.prefix_path});
        return;
    };
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse return;

    var env = try provision.baseEnv(t.alloc, rc);
    defer env.deinit();
    try env.put("WINEDEBUG", "-all");

    t.logLine("   Compiling Affinity's .NET assemblies to native images (ngen), a minute or two…");
    // C:\ paths for both ngen and the app (Z: fallback when winepath fails)
    var nwin: [std.fs.max_path_bytes]u8 = undefined;
    var ewin: [std.fs.max_path_bytes]u8 = undefined;
    const ngen_win = winPath(t, rc, ngen, &nwin);
    const exe_win = winPath(t, rc, exe, &ewin);
    const argv = [_][]const u8{ wine_bin, ngen_win, "install", exe_win };
    t.runCommandEnv(&argv, .{ .raw = .fromSeconds(900), .clock = .awake }, &env, null) catch |err| {
        // failing is not an error: Affinity runs the same without native images.
        // On a timeout Python clears the prefix's stalled Wine processes.
        t.logLineFmt("   ngen did not finish ({s}); Affinity will run without native images", .{@errorName(err)});
        log.warn("prefix {s}: ngen failed ({s}) — continuing without native images", .{ rc.prefix_path, @errorName(err) });
        if (err == error.Stalled or err == error.Cancelled) {
            if (proc_mod.killStalledWineProcesses(t.alloc, io, rc.prefix_path)) |lines| {
                for (lines) |ln| t.logLineFmt("   {s}", .{ln});
            } else |_| {}
        }
        return;
    };
    t.logLine("   Affinity compiled to native images: it warms up faster");
}

fn ngenStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const code: []const u8 = if (rc.app_code.len == 0 or std.mem.eql(u8, rc.app_code, "-")) "Add" else rc.app_code;
    try precompileAffinity(t, rc, code);
}

/// C:\ path for a file under drive_c, Z:\ unix path otherwise.
fn winPath(t: *task_mod.Task, rc: *const RunCtx, path: []const u8, buf: []u8) []const u8 {
    const drive_c = std.fmt.bufPrint(buf, "{s}/drive_c/", .{rc.prefix_path}) catch return path;
    if (std.mem.startsWith(u8, path, drive_c)) {
        var wbuf: [std.fs.max_path_bytes]u8 = undefined;
        const rel = path[drive_c.len..];
        const win = std.fmt.bufPrint(&wbuf, "C:\\{s}", .{rel}) catch return path;
        // forward slashes → backslashes
        var out = buf;
        var n: usize = 0;
        for (win) |ch| {
            if (n >= out.len) break;
            out[n] = if (ch == '/') '\\' else ch;
            n += 1;
        }
        const dup = t.alloc.dupe(u8, out[0..n]) catch return path;
        return dup;
    }
    var zbuf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrint(&zbuf, "Z:{s}", .{path}) catch return path;
    return t.alloc.dupe(u8, z) catch path;
}
