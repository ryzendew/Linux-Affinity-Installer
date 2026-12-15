//! What is actually in a prefix, read from the filesystem.
//!
//! Port of `AffinityManager/affinity_manager/probe.py`. None of this is stored
//! in the registry: the registry records only what cannot be discovered.

const std = @import("std");
const ctx_mod = @import("ctx.zig");
const liveness = @import("liveness.zig");
const Ctx = ctx_mod.Ctx;

pub const AFFINITY_SUBDIR = "drive_c/Program Files/Affinity/Affinity";

/// Where Affinity's executable sits, relative to the prefix root.
pub fn affinityDir(ctx: *const Ctx, prefix: []const u8) ![]const u8 {
    const p = try ctx.expandHome(prefix);
    return ctx.join(&.{ p, AFFINITY_SUBDIR });
}

/// A Wine prefix, whether or not Affinity is in it yet.
pub fn isPrefix(ctx: *const Ctx, prefix: []const u8) bool {
    const p = ctx.expandHome(prefix) catch return false;
    const drive_c = ctx.join(&.{ p, "drive_c" }) catch return false;
    const dosdevices = ctx.join(&.{ p, "dosdevices" }) catch return false;
    return ctx.dirExists(drive_c) and ctx.dirExists(dosdevices);
}

pub fn hasAffinity(ctx: *const Ctx, prefix: []const u8) bool {
    const dir = affinityDir(ctx, prefix) catch return false;
    const exe = ctx.join(&.{ dir, "Affinity.exe" }) catch return false;
    return ctx.fileExists(exe);
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn extractVersion(alloc: std.mem.Allocator, text: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < text.len) {
        if (!isDigit(text[i])) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < text.len and isDigit(text[j])) j += 1;
        var k = j;
        if (k >= text.len or text[k] != '.') {
            i = j;
            continue;
        }
        k += 1;
        const d2_start = k;
        while (k < text.len and isDigit(text[k])) k += 1;
        if (k == d2_start or k >= text.len or text[k] != '.') {
            i = j;
            continue;
        }
        k += 1;
        const d3_start = k;
        while (k < text.len and isDigit(text[k])) k += 1;
        if (k == d3_start) {
            i = j;
            continue;
        }
        if (k < text.len and text[k] == '.') {
            var m = k + 1;
            while (m < text.len and isDigit(text[m])) m += 1;
            if (m > k + 1) k = m;
        }
        return alloc.dupe(u8, text[i..k]) catch null;
    }
    return null;
}

/// Read the version out of a PE's VS_VERSIONINFO by scanning for the UTF-16
/// `ProductVersion` key and taking the first `x.y.z[.w]` after it. Crude, but
/// these are Serif's own binaries and the key is present exactly once.
pub fn peProductVersion(ctx: *const Ctx, exe_path: []const u8) ?[]const u8 {
    var file = std.Io.Dir.cwd().openFile(ctx.io, exe_path, .{}) catch return null;
    defer file.close(ctx.io);
    const key_name = "ProductVersion";
    var key: [key_name.len * 2]u8 = undefined;
    for (key_name, 0..) |ch, i| {
        key[i * 2] = ch;
        key[i * 2 + 1] = 0;
    }
    // Stream the binary rather than loading a multi-hundred-MB exe into the
    // arena: carry the last key.len-1 bytes across chunk boundaries so a key
    // split across two reads is still found.
    var buf: [64 * 1024]u8 = undefined;
    var carry: [key.len]u8 = undefined;
    var carry_len: usize = 0;
    while (true) {
        const n = file.readStreaming(ctx.io, &.{&buf}) catch return null;
        if (n == 0) return null;
        var window: [key.len + 64 * 1024]u8 = undefined;
        const wlen = carry_len + n;
        if (wlen > window.len) return null;
        @memcpy(window[0..carry_len], carry[0..carry_len]);
        @memcpy(window[carry_len..][0..n], buf[0..n]);
        if (std.mem.indexOf(u8, window[0..wlen], &key)) |at| {
            const after_key = at + key.len;
            var tail_buf: [160]u8 = undefined;
            var tlen: usize = 0;
            const avail = wlen - after_key;
            const take0 = @min(avail, tail_buf.len);
            @memcpy(tail_buf[0..take0], window[after_key..][0..take0]);
            tlen = take0;
            while (tlen < tail_buf.len) {
                const m = file.readStreaming(ctx.io, &.{&buf}) catch 0;
                if (m == 0) break;
                const take = @min(m, tail_buf.len - tlen);
                @memcpy(tail_buf[tlen..][0..take], buf[0..take]);
                tlen += take;
            }
            const tail = tail_buf[0..tlen];
            const count = tail.len / 2;
            const text = ctx.alloc.alloc(u8, count) catch return null;
            for (0..count) |i| {
                const cu: u16 = @as(u16, tail[i * 2]) | (@as(u16, tail[i * 2 + 1]) << 8);
                text[i] = if (cu < 128) @intCast(cu) else '?';
            }
            return extractVersion(ctx.alloc, text);
        }
        const keep = @min(key.len - 1, wlen);
        @memcpy(carry[0..keep], window[wlen - keep ..][0..keep]);
        carry_len = keep;
    }
}

pub fn affinityVersion(ctx: *const Ctx, prefix: []const u8) ?[]const u8 {
    const dir = affinityDir(ctx, prefix) catch return null;
    const exe = ctx.join(&.{ dir, "Affinity.exe" }) catch return null;
    if (!ctx.fileExists(exe)) return null;
    return peProductVersion(ctx, exe);
}

fn openDirMaybe(ctx: *const Ctx, path: []const u8) ?std.Io.Dir {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.openDirAbsolute(ctx.io, path, .{ .iterate = true }) catch null;
    }
    return std.Io.Dir.cwd().openDir(ctx.io, path, .{ .iterate = true }) catch null;
}

/// Wine builds installed inside the prefix, sorted (newest-looking last).
pub fn wineBuilds(ctx: *const Ctx, prefix: []const u8) ![][]const u8 {
    const alloc = ctx.alloc;
    const p = try ctx.expandHome(prefix);
    if (!ctx.dirExists(p)) return alloc.alloc([]const u8, 0);

    var names: std.ArrayList([]const u8) = .empty;
    const dir_opt = openDirMaybe(ctx, p) orelse return names.toOwnedSlice(alloc);
    var dir = dir_opt;
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        const child = try ctx.join(&.{ p, entry.name });
        if (!ctx.dirExists(child)) continue;
        const wine_bin = try ctx.join(&.{ child, "bin", "wine" });
        if (!ctx.fileExists(wine_bin)) continue;
        try names.append(alloc, try alloc.dupe(u8, entry.name));
    }
    const out = try names.toOwnedSlice(alloc);
    std.mem.sort([]const u8, out, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return out;
}

/// Read a (possibly /proc) file without trusting its stat size.
fn readProcFile(alloc: std.mem.Allocator, io: std.Io, path: []const u8, max: usize) ![]u8 {
    var f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    var buf: [32 * 1024]u8 = undefined;
    while (list.items.len < max) {
        const want = @min(buf.len, max - list.items.len);
        const slices = [_][]u8{buf[0..want]};
        const n = f.readStreaming(io, &slices) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        try list.appendSlice(alloc, buf[0..n]);
    }
    if (list.items.len == 0) {
        const stat = f.stat(io) catch return list.toOwnedSlice(alloc);
        if (stat.size > 0 and stat.size <= max) {
            try list.resize(alloc, @intCast(stat.size));
            const got = try f.readPositionalAll(io, list.items, 0);
            list.shrinkRetainingCapacity(got);
        }
    }
    return list.toOwnedSlice(alloc);
}

/// The Wine a running Affinity is actually mapped against, read from
/// /proc/<pid>/maps. The only answer that cannot be wrong.
pub fn wineOfRunning(ctx: *const Ctx, prefix: []const u8) ?[]const u8 {
    const p = ctx.expandHome(prefix) catch return null;
    const pids = runningPids(ctx, p) catch return null;
    const prefix_slash = std.fmt.allocPrint(ctx.alloc, "{s}/", .{p}) catch return null;
    for (pids) |pid| {
        const maps_path = std.fmt.allocPrint(ctx.alloc, "/proc/{d}/maps", .{pid}) catch continue;
        const maps = readProcFile(ctx.alloc, ctx.io, maps_path, 64 * 1024 * 1024) catch continue;
        var lines = std.mem.splitScalar(u8, maps, '\n');
        while (lines.next()) |line| {
            const at = std.mem.indexOf(u8, line, prefix_slash) orelse continue;
            if (std.mem.indexOf(u8, line, "/lib/wine/") == null) continue;
            const rest = line[at + prefix_slash.len ..];
            const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
            const build = rest[0..slash];
            if (build.len > 0) return ctx.alloc.dupe(u8, build) catch null;
        }
    }
    return null;
}

/// Which Wine this prefix is using: running process first, then the
/// ElementalWarriorWine symlink (marked " (link)"), then the newest build.
pub fn activeWine(ctx: *const Ctx, prefix: []const u8) ?[]const u8 {
    const p = ctx.expandHome(prefix) catch return null;
    if (wineOfRunning(ctx, p)) |running| return running;

    const link = ctx.join(&.{ p, "ElementalWarriorWine" }) catch return null;
    const link_stat = std.Io.Dir.cwd().statFile(ctx.io, link, .{ .follow_symlinks = false }) catch null;
    if (link_stat) |st| {
        if (st.kind == .sym_link) {
            if (ctx.readLink(link)) |target| {
                const trimmed = std.mem.trimEnd(u8, target, "/");
                const base = std.fs.path.basename(if (trimmed.len > 0) trimmed else target);
                return std.fmt.allocPrint(ctx.alloc, "{s} (link)", .{base}) catch null;
            } else |_| {}
        }
    }

    const builds = wineBuilds(ctx, p) catch return null;
    var last: ?[]const u8 = null;
    for (builds) |b| {
        if (!std.mem.eql(u8, b, "ElementalWarriorWine")) last = b;
    }
    return last;
}

/// PIDs of the Affinity processes really running in this prefix.
pub fn runningPids(ctx: *const Ctx, prefix: []const u8) ![]i32 {
    const act = try liveness.scan(ctx, prefix, "/proc");
    return act.runningPids(ctx.alloc);
}

fn walkSize(ctx: *const Ctx, dir_path: []const u8) u64 {
    var total: u64 = 0;
    const dir_opt = openDirMaybe(ctx, dir_path) orelse return 0;
    var dir = dir_opt;
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        const child = ctx.join(&.{ dir_path, entry.name }) catch continue;
        const st = std.Io.Dir.cwd().statFile(ctx.io, child, .{ .follow_symlinks = false }) catch continue;
        switch (st.kind) {
            .directory => total += walkSize(ctx, child),
            .sym_link => {
                // Do not follow symlinks: a link to a directory is skipped,
                // a link to a file contributes its own (link) size.
                const target = std.Io.Dir.cwd().statFile(ctx.io, child, .{}) catch {
                    total += st.size;
                    continue;
                };
                if (target.kind == .directory) continue;
                total += st.size;
            },
            else => total += st.size,
        }
    }
    return total;
}

/// Bytes on disk. Walked rather than shelled out to du; doesn't follow links.
pub fn diskUsage(ctx: *const Ctx, prefix: []const u8) u64 {
    const p = ctx.expandHome(prefix) catch return 0;
    if (!ctx.dirExists(p)) return 0;
    return walkSize(ctx, p);
}

/// Python `human_size`: "512B", "1.0K", "1.5G".
pub fn humanSize(alloc: std.mem.Allocator, num: i64) ![]const u8 {
    const units = [_][]const u8{ "B", "K", "M", "G", "T" };
    var value: f64 = @floatFromInt(num);
    for (units, 0..) |unit, idx| {
        if (@abs(value) < 1024.0 or idx == units.len - 1) {
            if (idx == 0) {
                return std.fmt.allocPrint(alloc, "{d:.0}{s}", .{ value, unit });
            }
            return std.fmt.allocPrint(alloc, "{d:.1}{s}", .{ value, unit });
        }
        value /= 1024.0;
    }
    unreachable;
}

/// Everything the list view shows about one prefix, in one pass.
pub const Facts = struct {
    path: []const u8 = "",
    exists: bool = false,
    is_prefix: bool = false,
    has_affinity: bool = false,
    affinity_version: ?[]const u8 = null,
    wine: ?[]const u8 = null,
    wine_builds: []const []const u8 = &.{},
    running: bool = false,
    pids: []const i32 = &.{},
};

pub fn describe(ctx: *const Ctx, prefix: []const u8) !Facts {
    const path = try ctx.expandHome(prefix);
    const exists = ctx.dirExists(path);
    if (!exists) {
        return .{ .path = path, .exists = false };
    }
    const pids = try runningPids(ctx, path);
    return .{
        .path = path,
        .exists = true,
        .is_prefix = isPrefix(ctx, path),
        .has_affinity = hasAffinity(ctx, path),
        .affinity_version = affinityVersion(ctx, path),
        .wine = activeWine(ctx, path),
        .wine_builds = try wineBuilds(ctx, path),
        .running = pids.len > 0,
        .pids = pids,
    };
}

// Python-parity aliases.
pub fn affinity_dir(ctx: *const Ctx, prefix: []const u8) ![]const u8 { return affinityDir(ctx, prefix); }
pub fn is_prefix(ctx: *const Ctx, prefix: []const u8) bool { return isPrefix(ctx, prefix); }
pub fn has_affinity(ctx: *const Ctx, prefix: []const u8) bool { return hasAffinity(ctx, prefix); }
pub fn pe_product_version(ctx: *const Ctx, exe_path: []const u8) ?[]const u8 { return peProductVersion(ctx, exe_path); }
pub fn affinity_version(ctx: *const Ctx, prefix: []const u8) ?[]const u8 { return affinityVersion(ctx, prefix); }
pub fn wine_builds(ctx: *const Ctx, prefix: []const u8) ![][]const u8 { return wineBuilds(ctx, prefix); }
pub fn wine_of_running(ctx: *const Ctx, prefix: []const u8) ?[]const u8 { return wineOfRunning(ctx, prefix); }
pub fn active_wine(ctx: *const Ctx, prefix: []const u8) ?[]const u8 { return activeWine(ctx, prefix); }
pub fn running_pids(ctx: *const Ctx, prefix: []const u8) ![]i32 { return runningPids(ctx, prefix); }
pub fn disk_usage(ctx: *const Ctx, prefix: []const u8) u64 { return diskUsage(ctx, prefix); }
pub fn human_size(alloc: std.mem.Allocator, num: i64) ![]const u8 { return humanSize(alloc, num); }

// ------------------------------------------------------------------- tests --

fn makeTestRoot(alloc: std.mem.Allocator, io: std.Io) ![]const u8 {
    const stamp = std.Io.Timestamp.now(io, .awake);
    const token: i64 = @intCast(@mod(stamp.nanoseconds, 1_000_000_000_000));
    const root = try std.fmt.allocPrint(alloc, "/tmp/aol-probe-test-{d}-{d}", .{ std.os.linux.getpid(), token });
    const ctx = Ctx{ .alloc = alloc, .io = io, .home = "/nonexistent-home", .environ = &.{} };
    try ctx.makeDir(root);
    return root;
}

test "probe: recognises a prefix and describes a missing directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const ctx = Ctx{ .alloc = a, .io = io, .home = "/nonexistent-home", .environ = &.{} };
    const root = try makeTestRoot(a, io);
    defer _ = ctx.removeTree(root);

    const prefix = try std.fs.path.join(a, &.{ root, "prefix" });
    try ctx.makeDir(try std.fs.path.join(a, &.{ prefix, "drive_c" }));
    try ctx.makeDir(try std.fs.path.join(a, &.{ prefix, "dosdevices" }));
    try std.testing.expect(isPrefix(&ctx, prefix));
    try std.testing.expect(!isPrefix(&ctx, root));
    try std.testing.expect(!hasAffinity(&ctx, prefix));

    const info = try describe(&ctx, try std.fs.path.join(a, &.{ root, "nope" }));
    try std.testing.expect(!info.exists);
    try std.testing.expect(!info.running);
}

test "probe: wine builds need a wine binary and activeWine prefers the symlink" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const ctx = Ctx{ .alloc = a, .io = io, .home = "/nonexistent-home", .environ = &.{} };
    const root = try makeTestRoot(a, io);
    defer _ = ctx.removeTree(root);

    const prefix = try std.fs.path.join(a, &.{ root, "prefix" });
    try ctx.makeDir(try std.fs.path.join(a, &.{ prefix, "drive_c" }));
    try ctx.makeDir(try std.fs.path.join(a, &.{ prefix, "dosdevices" }));
    try ctx.makeDir(try std.fs.path.join(a, &.{ prefix, "NotWine" }));
    try std.testing.expectEqual(@as(usize, 0), (try wineBuilds(&ctx, prefix)).len);

    const bin = try std.fs.path.join(a, &.{ prefix, "ElementalWarrior-wine-11.16", "bin" });
    try ctx.makeDir(bin);
    try ctx.writeFile(try std.fs.path.join(a, &.{ bin, "wine" }), "#!/bin/sh\n", null);
    const builds = try wineBuilds(&ctx, prefix);
    try std.testing.expectEqual(@as(usize, 1), builds.len);
    try std.testing.expectEqualStrings("ElementalWarrior-wine-11.16", builds[0]);
    try std.testing.expectEqualStrings("ElementalWarrior-wine-11.16", activeWine(&ctx, prefix).?);

    const bin2 = try std.fs.path.join(a, &.{ prefix, "ElementalWarrior-wine-11.20", "bin" });
    try ctx.makeDir(bin2);
    try ctx.writeFile(try std.fs.path.join(a, &.{ bin2, "wine" }), "#!/bin/sh\n", null);
    try std.testing.expectEqualStrings("ElementalWarrior-wine-11.20", activeWine(&ctx, prefix).?);

    const link = try std.fs.path.join(a, &.{ prefix, "ElementalWarriorWine" });
    try std.Io.Dir.symLinkAbsolute(io, "/opt/wine/ElementalWarrior-wine-11.16", link, .{ .is_directory = true });
    try std.testing.expectEqualStrings("ElementalWarrior-wine-11.16 (link)", activeWine(&ctx, prefix).?);
}

test "probe: affinity version from UTF-16 ProductVersion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const ctx = Ctx{ .alloc = a, .io = io, .home = "/nonexistent-home", .environ = &.{} };
    const root = try makeTestRoot(a, io);
    defer _ = ctx.removeTree(root);

    const prefix = try std.fs.path.join(a, &.{ root, "prefix" });
    try ctx.makeDir(try std.fs.path.join(a, &.{ prefix, "drive_c" }));
    try ctx.makeDir(try std.fs.path.join(a, &.{ prefix, "dosdevices" }));
    const app_dir = try affinityDir(&ctx, prefix);
    try ctx.makeDir(app_dir);
    const exe = try std.fs.path.join(a, &.{ app_dir, "Affinity.exe" });

    var blob: std.ArrayList(u8) = .empty;
    try blob.appendSlice(a, "MZ");
    const key = "ProductVersion";
    for (key) |ch| try blob.appendSlice(a, &.{ ch, 0 });
    try blob.appendSlice(a, &.{ 0, 0, 0, 0 });
    const ver = "3.3.0.4850";
    for (ver) |ch| {
        // The value string is UTF-16LE too; ASCII bytes after the first
        // character are enough for the regex scan, but keep it valid UTF-16.
        try blob.appendSlice(a, &.{ ch, 0 });
    }
    try blob.appendSlice(a, &.{ 0, 0 });
    try ctx.writeFile(exe, blob.items, null);

    try std.testing.expect(hasAffinity(&ctx, prefix));
    try std.testing.expectEqualStrings("3.3.0.4850", affinityVersion(&ctx, prefix).?);
    try std.testing.expectEqualStrings("3.3.0.4850", peProductVersion(&ctx, exe).?);
    try std.testing.expect(peProductVersion(&ctx, try std.fs.path.join(a, &.{ root, "missing.exe" })) == null);
}

test "probe: human size" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("512B", try humanSize(a, 512));
    try std.testing.expectEqualStrings("1.0K", try humanSize(a, 1024));
    try std.testing.expectEqualStrings("1.5G", try humanSize(a, @intFromFloat(1.5 * 1024.0 * 1024.0 * 1024.0)));
}

test "probe: disk usage walks without following symlinks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const ctx = Ctx{ .alloc = a, .io = io, .home = "/nonexistent-home", .environ = &.{} };
    const root = try makeTestRoot(a, io);
    defer _ = ctx.removeTree(root);

    const prefix = try std.fs.path.join(a, &.{ root, "prefix" });
    try ctx.makeDir(try std.fs.path.join(a, &.{ prefix, "drive_c" }));
    try ctx.makeDir(try std.fs.path.join(a, &.{ prefix, "dosdevices" }));
    const data100 = try a.alloc(u8, 100);
    @memset(data100, 0);
    try ctx.writeFile(try std.fs.path.join(a, &.{ prefix, "drive_c", "a.bin" }), data100, null);
    try ctx.makeDir(try std.fs.path.join(a, &.{ prefix, "drive_c", "sub" }));
    const data50 = try a.alloc(u8, 50);
    @memset(data50, 0);
    try ctx.writeFile(try std.fs.path.join(a, &.{ prefix, "drive_c", "sub", "b.bin" }), data50, null);

    const outside = try std.fs.path.join(a, &.{ root, "outside" });
    try ctx.makeDir(outside);
    const data10000 = try a.alloc(u8, 10000);
    @memset(data10000, 0);
    try ctx.writeFile(try std.fs.path.join(a, &.{ outside, "huge.bin" }), data10000, null);
    const link = try std.fs.path.join(a, &.{ prefix, "linkdir" });
    try std.Io.Dir.symLinkAbsolute(io, outside, link, .{ .is_directory = true });

    try std.testing.expectEqual(@as(u64, 150), diskUsage(&ctx, prefix));
    const info = try describe(&ctx, prefix);
    try std.testing.expect(info.exists and info.is_prefix);
    try std.testing.expect(!info.has_affinity and !info.running);
}
