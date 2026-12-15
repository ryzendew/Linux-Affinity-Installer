//! Pure installer paths, app-name detection, and layout mapping.

const std = @import("std");
const Io = std.Io;
const affinity = @import("../affinity.zig");
const RunCtx = @import("../../wine/provision.zig").RunCtx;
const platform_paths = @import("../../platform/paths.zig");
const task_mod = @import("../../core/task.zig");
const release = @import("../../manager/release.zig");

pub const installer_dir_name = "Installer";

pub fn installerPath(rc: *const RunCtx, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}/" ++ installer_dir_name ++ "/{s}", .{ rc.prefix_path, affinity.installer_name }) catch "";
}


pub fn v3ExePath(rc: *const RunCtx, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}/drive_c/Program Files/Affinity/Affinity/Affinity.exe", .{rc.prefix_path}) catch "";
}


pub fn appExePath(rc: *const RunCtx, buf: []u8) []const u8 {
    const layout = appLayoutFor(rc.app_code) orelse return v3ExePath(rc, buf);
    return std.fmt.bufPrint(buf, "{s}/drive_c/Program Files/Affinity/{s}/{s}", .{ rc.prefix_path, layout.dir_name, layout.exe }) catch "";
}


pub fn sanitizeFilename(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    const buf = try alloc.dupe(u8, name);
    for (buf) |*c| {
        switch (c.*) {
            ' ', '(', ')', '[', ']' => c.* = '-',
            else => {},
        }
    }
    // fold doubled dashes
    var r: usize = 0;
    var w: usize = 0;
    while (r < buf.len) {
        if (buf[r] == '-' and w > 0 and buf[w - 1] == '-') {
            r += 1;
            continue;
        }
        buf[w] = buf[r];
        w += 1;
        r += 1;
    }
    return buf[0..w];
}


pub fn wineInstallerEntryNames(display_name: []const u8) []const []const u8 {
    if (std.mem.indexOf(u8, display_name, "Suite") != null or std.mem.eql(u8, display_name, "Affinity Suite")) {
        return &.{"Affinity.desktop"};
    }
    if (std.mem.indexOf(u8, display_name, "Photo") != null) {
        return &.{ "Affinity Photo 2.desktop", "Affinity Photo.desktop" };
    }
    if (std.mem.indexOf(u8, display_name, "Designer") != null) {
        return &.{ "Affinity Designer 2.desktop", "Affinity Designer.desktop" };
    }
    if (std.mem.indexOf(u8, display_name, "Publisher") != null) {
        return &.{ "Affinity Publisher 2.desktop", "Affinity Publisher.desktop" };
    }
    return &.{};
}


pub fn updaterMarkerPath(rc: *const RunCtx, buf: []u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/.updater-installer", .{rc.prefix_path}) catch null;
}


pub fn detectAppNameFromFilename(alloc: std.mem.Allocator, name: []const u8) ?[]const u8 {
    _ = alloc; // detection returns the app code, not the filename
    var lbuf: [256]u8 = undefined;
    var nbuf: [256]u8 = undefined;
    if (name.len > lbuf.len) return null;
    const lower = std.ascii.lowerString(lbuf[0..name.len], name);
    var n: usize = 0;
    for (lower) |c| {
        if (c == ' ' or c == '-' or c == '_') continue;
        nbuf[n] = c;
        n += 1;
    }
    const no_spaces = nbuf[0..n];
    const has = struct {
        fn in(haystacks: [2][]const u8, needle: []const u8) bool {
            for (haystacks) |h| {
                if (std.mem.indexOf(u8, h, needle) != null) return true;
            }
            return false;
        }
    };
    const both = [2][]const u8{ lower, no_spaces };
    if (has.in(both, "photo")) return "Photo";
    if (has.in(both, "designer")) return "Designer";
    if (has.in(both, "publisher")) return "Publisher";
    if (has.in(both, "affinity") and has.in(both, "x64")) return "Add";
    return null;
}


pub fn appLayoutFor(app_code: []const u8) ?struct { dir_name: []const u8, exe: []const u8 } {
    const map = [_]struct { code: []const u8, dir_name: []const u8, exe: []const u8 }{
        .{ .code = "Add", .dir_name = "Affinity", .exe = "Affinity.exe" },
        .{ .code = "Photo", .dir_name = "Photo 2", .exe = "Photo.exe" },
        .{ .code = "Designer", .dir_name = "Designer 2", .exe = "Designer.exe" },
        .{ .code = "Publisher", .dir_name = "Publisher 2", .exe = "Publisher.exe" },
    };
    for (map) |m| {
        if (std.mem.eql(u8, m.code, app_code)) return .{ .dir_name = m.dir_name, .exe = m.exe };
    }
    return null;
}

pub fn displayLogName(app_code: []const u8) []const u8 {
    const map = [_]struct { code: []const u8, name: []const u8 }{
        .{ .code = "Add", .name = "Affinity (Unified)" },
        .{ .code = "Photo", .name = "Affinity Photo" },
        .{ .code = "Designer", .name = "Affinity Designer" },
        .{ .code = "Publisher", .name = "Affinity Publisher" },
    };
    for (map) |m| {
        if (std.mem.eql(u8, m.code, app_code)) return m.name;
    }
    return "Application";
}




/// `kept_installers_dir`: shared cache of versioned installers.
pub fn keptInstallersDir(alloc: std.mem.Allocator, home: []const u8, env_entries: []const [*:0]const u8) ?[]const u8 {
    const xdg = platform_paths.envValue(alloc, env_entries, "XDG_CACHE_HOME") orelse "";
    const base = if (xdg.len > 0) xdg else std.fmt.allocPrint(alloc, "{s}/.cache", .{home}) catch return null;
    return std.fmt.allocPrint(alloc, "{s}/AffinityOnLinux/installers", .{base}) catch null;
}

fn validKeptVersion(v: []const u8) bool {
    if (v.len == 0) return false;
    var parts: usize = 0;
    var it = std.mem.splitScalar(u8, v, '.');
    while (it.next()) |part| {
        if (part.len == 0) return false;
        for (part) |c| if (c < '0' or c > '9') return false;
        parts += 1;
        if (parts > 4) return false;
    }
    return parts >= 2;
}

fn versionGreater(a: []const u8, b: []const u8) bool {
    var ia = std.mem.splitScalar(u8, a, '.');
    var ib = std.mem.splitScalar(u8, b, '.');
    while (true) {
        const pa = ia.next();
        const pb = ib.next();
        if (pa == null and pb == null) return false;
        if (pa == null) return false;
        if (pb == null) return true;
        const va = std.fmt.parseInt(u64, pa.?, 10) catch 0;
        const vb = std.fmt.parseInt(u64, pb.?, 10) catch 0;
        if (va != vb) return va > vb;
    }
}

pub const KeptInstaller = struct {
    version: []const u8,
    path: []const u8,
    modified_ns: i128,
};

/// Keep installers in the shared cache, newest version first, with their
/// download dates (Python `kept_installers`: [(version, path, mtime)]).
pub fn scanKeptInstallersDetailed(alloc: std.mem.Allocator, io: std.Io, home: []const u8, env_entries: []const [*:0]const u8) ![]KeptInstaller {
    const dir_path = keptInstallersDir(alloc, home, env_entries) orelse return &.{};
    var out: std.ArrayList(KeptInstaller) = .empty;
    var d = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return &.{};
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .file and e.kind != .sym_link) continue;
        if (!std.mem.startsWith(u8, e.name, "Affinity-x64-") or !std.mem.endsWith(u8, e.name, ".exe")) continue;
        const ver = e.name["Affinity-x64-".len .. e.name.len - ".exe".len];
        if (!validKeptVersion(ver)) continue;
        const full = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir_path, e.name });
        const st = std.Io.Dir.cwd().statFile(io, full, .{}) catch null;
        const item = KeptInstaller{
            .version = try alloc.dupe(u8, ver),
            .path = full,
            .modified_ns = if (st) |stat| stat.mtime.nanoseconds else 0,
        };
        // insertion sort: newest version first
        var pos: usize = 0;
        while (pos < out.items.len and versionGreater(out.items[pos].version, item.version)) : (pos += 1) {}
        try out.insert(alloc, pos, item);
    }
    return out.toOwnedSlice(alloc);
}

/// Keep installers in the shared cache, newest version first. Returns full
/// paths (version is recoverable from the file name).
pub fn scanKeptInstallers(alloc: std.mem.Allocator, io: std.Io, home: []const u8, env_entries: []const [*:0]const u8) ![][]const u8 {
    const detailed = try scanKeptInstallersDetailed(alloc, io, home, env_entries);
    const out = try alloc.alloc([]const u8, detailed.len);
    for (detailed, 0..) |k, i| out[i] = k.path;
    return out;
}

pub fn newestKeptInstaller(alloc: std.mem.Allocator, io: std.Io, rc: *const RunCtx) ?[]const u8 {
    const list = scanKeptInstallers(alloc, io, rc.home, rc.environ_entries) catch return null;
    if (list.len > 0) return list[0];
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const fallback = installerPath(rc, &pbuf);
    if (fallback.len > 0) {
        if (std.Io.Dir.cwd().access(io, fallback, .{})) |_| return alloc.dupe(u8, fallback) catch null else |_| {}
    }
    return null;
}

/// `_keep_installer`: name the installer by the version the installed
/// Affinity.exe reports, copy it into the shared cache and rename the
/// prefix's own copy likewise.
pub fn keepInstaller(t: *task_mod.Task, rc: *const RunCtx) void {
    const io = t.io;
    const alloc = t.alloc;
    var ebuf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = v3ExePath(rc, &ebuf);
    if (exe.len == 0) return;
    const rel = release.ofFile(alloc, io, exe) catch return;
    if (rel.version.len == 0) return;
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const installer = installerPath(rc, &pbuf);
    if (installer.len == 0) return;
    Io.Dir.cwd().access(io, installer, .{}) catch return;
    const dir_path = keptInstallersDir(alloc, rc.home, rc.environ_entries) orelse return;
    Io.Dir.cwd().createDirPath(io, dir_path) catch {};
    const name = std.fmt.allocPrint(alloc, "Affinity-x64-{s}.exe", .{rel.version}) catch return;
    const kept = std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir_path, name }) catch return;
    if (Io.Dir.cwd().access(io, kept, .{})) |_| {} else |_| {
        const part = std.fmt.allocPrint(alloc, "{s}.part", .{kept}) catch return;
        Io.Dir.copyFileAbsolute(installer, part, io, .{}) catch return;
        Io.Dir.cwd().rename(part, Io.Dir.cwd(), kept, io) catch {};
        t.logLineFmt("   Installer kept for later installs: {s}", .{kept});
    }
    const prefix_dir = std.fmt.allocPrint(alloc, "{s}/{s}", .{ rc.prefix_path, installer_dir_name }) catch return;
    const old_full = std.fmt.allocPrint(alloc, "{s}/{s}", .{ prefix_dir, std.fs.path.basename(installer) }) catch return;
    const new_full = std.fmt.allocPrint(alloc, "{s}/{s}", .{ prefix_dir, name }) catch return;
    if (!std.mem.eql(u8, old_full, new_full)) {
        if (Io.Dir.cwd().access(io, old_full, .{})) |_| {
            Io.Dir.cwd().rename(old_full, Io.Dir.cwd(), new_full, io) catch {};
        } else |_| {}
    }
}
