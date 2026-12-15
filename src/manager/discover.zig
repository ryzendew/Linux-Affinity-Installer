//! Finding Affinity installations that already exist on this machine.
//!
//! Port of `AffinityManager/affinity_manager/discover.py`. AffinityOnLinux
//! leaves no inventory -- it installs into ~/.AffinityLinux or into one
//! remembered custom path -- so the manager searches the handful of places
//! installations actually live, shallowly, and reports every Wine prefix it
//! sees (including already-managed and empty ones).

const std = @import("std");
const ctx_mod = @import("ctx.zig");
const probe = @import("probe.zig");
const registry = @import("registry.zig");
const Ctx = ctx_mod.Ctx;

pub const MAX_DEPTH = 3;

const SKIP_NAMES = [_][]const u8{ ".git", ".cache", "node_modules" };

fn isSkippedName(name: []const u8) bool {
    for (SKIP_NAMES) |s| {
        if (std.mem.eql(u8, name, s)) return true;
    }
    return false;
}

/// Directories worth looking in, most likely first.
pub fn searchRoots(ctx: *const Ctx) ![][]const u8 {
    const alloc = ctx.alloc;
    var roots: std.ArrayList([]const u8) = .empty;
    try roots.append(alloc, try alloc.dupe(u8, ctx.home));

    try maybeAppendDir(ctx, &roots, "/mnt");
    if (ctx.getenv("USER")) |user| {
        if (user.len > 0) {
            const media = try ctx.path("/media/{s}", .{user});
            try maybeAppendDir(ctx, &roots, media);
            const run_media = try ctx.path("/run/media/{s}", .{user});
            try maybeAppendDir(ctx, &roots, run_media);
        }
    }
    const games = try ctx.join(&.{ ctx.home, "Games" });
    try maybeAppendDir(ctx, &roots, games);
    try maybeAppendDir(ctx, &roots, "/opt");
    return roots.toOwnedSlice(alloc);
}

fn maybeAppendDir(ctx: *const Ctx, list: *std.ArrayList([]const u8), p: []const u8) !void {
    if (ctx.dirExists(p)) try list.append(ctx.alloc, p);
}

/// Installs that a config file names outright, so no searching is needed.
pub fn rememberedPaths(ctx: *const Ctx) ![][]const u8 {
    const alloc = ctx.alloc;
    var found: std.ArrayList([]const u8) = .empty;
    try found.append(alloc, try ctx.join(&.{ ctx.home, ".AffinityLinux" }));

    const cfg = try ctx.join(&.{ ctx.home, ".config", "AffinityOnLinux", "install_location" });
    if (ctx.readFileOrNull(cfg, 64 * 1024)) |raw| {
        const saved = std.mem.trim(u8, raw, " \t\r\n\x0b\x0c");
        if (saved.len > 0) {
            try found.append(alloc, try ctx.expandHome(saved));
        }
    }
    return found.toOwnedSlice(alloc);
}

fn openDirMaybe(ctx: *const Ctx, path: []const u8) ?std.Io.Dir {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.openDirAbsolute(ctx.io, path, .{ .iterate = true }) catch null;
    }
    return std.Io.Dir.cwd().openDir(ctx.io, path, .{ .iterate = true }) catch null;
}

fn canonicalKey(ctx: *const Ctx, p: []const u8) ![]const u8 {
    const expanded = try ctx.expandHome(p);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.Io.Dir.cwd().realPathFile(ctx.io, expanded, &buf)) |n| {
        return ctx.alloc.dupe(u8, buf[0..n]);
    } else |_| {}
    if (std.fs.path.isAbsolute(expanded)) {
        return std.fs.path.resolve(ctx.alloc, &.{expanded});
    }
    const cwd = std.process.currentPathAlloc(ctx.io, ctx.alloc) catch {
        return std.fs.path.resolve(ctx.alloc, &.{expanded});
    };
    return std.fs.path.resolve(ctx.alloc, &.{ cwd, expanded });
}

fn scan(
    ctx: *const Ctx,
    root: []const u8,
    depth: i32,
    seen: *std.StringHashMap(void),
    out: *std.ArrayList([]const u8),
) !void {
    if (depth < 0) return;
    const dir_opt = openDirMaybe(ctx, root) orelse return;
    var dir = dir_opt;
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        const child = try ctx.join(&.{ root, entry.name });
        // Directory entries only; symlinks to directories are skipped too.
        const st = std.Io.Dir.cwd().statFile(ctx.io, child, .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .directory) continue;

        const key = canonicalKey(ctx, child) catch continue;
        if (seen.contains(key)) continue;
        try seen.put(key, {});

        // Every Wine prefix, not only ones with Affinity in them: an
        // interrupted install looks exactly like an empty prefix, and it is
        // the case most worth surfacing. No point descending into a prefix.
        if (probe.isPrefix(ctx, child)) {
            try out.append(ctx.alloc, child);
            continue;
        }
        if (isSkippedName(entry.name)) continue;
        try scan(ctx, child, depth - 1, seen, out);
    }
}

/// One discovered prefix, described for the Find dialog.
pub const Installation = struct {
    path: []const u8,
    managed_as: ?[]const u8 = null,
    has_affinity: bool = false,
    affinity_version: ?[]const u8 = null,
    wine: ?[]const u8 = null,
    running: bool = false,
    /// Directory mtime in epoch seconds (0 when stat failed).
    mtime: f64 = 0.0,
    suggested_name: []const u8 = "",
};

pub const FindOptions = struct {
    /// Override searchRoots(); null uses the machine's real roots.
    roots: ?[]const []const u8 = null,
    /// Override rememberedPaths(); null uses ~/.AffinityLinux and AOL config.
    remembered: ?[]const []const u8 = null,
    extra_roots: []const []const u8 = &.{},
};

fn mtimeOf(ctx: *const Ctx, path: []const u8) f64 {
    const st = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch return 0.0;
    return @as(f64, @floatFromInt(st.mtime.nanoseconds)) / 1e9;
}

fn sortNewestFirst(items: []Installation) void {
    // Stable insertion sort: equal mtimes keep discovery order (remembered
    // first, then roots, matching Python's stable sort).
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const cur = items[i];
        var j = i;
        while (j > 0 and items[j - 1].mtime < cur.mtime) : (j -= 1) {
            items[j] = items[j - 1];
        }
        items[j] = cur;
    }
}

/// Every Wine prefix found, described, newest-modified first.
pub fn findInstallationsWith(ctx: *const Ctx, opts: FindOptions) ![]Installation {
    const alloc = ctx.alloc;
    var seen = std.StringHashMap(void).init(alloc);
    var found: std.ArrayList([]const u8) = .empty;

    const remembered = if (opts.remembered) |r| r else try rememberedPaths(ctx);
    for (remembered) |path| {
        const key = canonicalKey(ctx, path) catch continue;
        if (!seen.contains(key) and probe.isPrefix(ctx, path)) {
            try seen.put(key, {});
            try found.append(alloc, path);
        }
    }

    const roots = if (opts.roots) |r| r else try searchRoots(ctx);
    for (roots) |root| {
        try scan(ctx, root, MAX_DEPTH, &seen, &found);
    }
    for (opts.extra_roots) |root| {
        try scan(ctx, root, MAX_DEPTH, &seen, &found);
    }

    var reg = try registry.Registry.init(ctx, null);
    defer reg.deinit();

    var results: std.ArrayList(Installation) = .empty;
    for (found.items) |path| {
        const entry = try reg.byPath(path);
        const info = try probe.describe(ctx, path);
        try results.append(alloc, .{
            .path = path,
            .managed_as = if (entry) |e| e.name else null,
            .has_affinity = info.has_affinity,
            .affinity_version = info.affinity_version,
            .wine = info.wine,
            .running = info.running,
            .mtime = mtimeOf(ctx, path),
            .suggested_name = try suggestNameFor(alloc, path),
        });
    }
    const out = try results.toOwnedSlice(alloc);
    sortNewestFirst(out);
    return out;
}

/// Every Wine prefix found using the machine's real search roots plus
/// `extra_roots`, described, newest-modified first.
pub fn findInstallations(ctx: *const Ctx, extra_roots: []const []const u8) ![]Installation {
    return findInstallationsWith(ctx, .{ .extra_roots = extra_roots });
}

/// Convenience wrapper for the no-extra-roots case.
pub fn find(ctx: *const Ctx) ![]Installation {
    return findInstallations(ctx, &.{});
}

/// A name derived from where it was found, rather than a dated default --
/// 'AffinityLinux' from ~/.AffinityLinux says more than 'AffinityLinux
/// 2026-09-15 03'.
pub fn suggestNameFor(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    const base = if (trimmed.len == 0) "" else std.fs.path.basename(trimmed);
    var start: usize = 0;
    while (start < base.len and base[start] == '.') start += 1;

    var out: std.ArrayList(u8) = .empty;
    for (base[start..]) |c| {
        try out.append(alloc, if (c == '_') ' ' else c);
    }
    const cleaned = std.mem.trim(u8, out.items, " \t\r\n\x0b\x0c");
    if (cleaned.len == 0) return alloc.dupe(u8, "Affinity");
    return alloc.dupe(u8, cleaned);
}

// Python-parity aliases.
pub fn search_roots(ctx: *const Ctx) ![][]const u8 {
    return searchRoots(ctx);
}
pub fn remembered_paths(ctx: *const Ctx) ![][]const u8 {
    return rememberedPaths(ctx);
}
pub fn find_installations(ctx: *const Ctx, extra_roots: []const []const u8) ![]Installation {
    return findInstallations(ctx, extra_roots);
}
pub fn suggest_name_for(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    return suggestNameFor(alloc, path);
}

// ------------------------------------------------------------------- tests --

const TestEnv = struct {
    ctx: Ctx,
    root: []const u8,
    home: []const u8,
};

fn makeTestEnv(arena: *std.heap.ArenaAllocator) !TestEnv {
    const alloc = arena.allocator();
    const io = std.testing.io;
    const stamp = std.Io.Timestamp.now(io, .awake);
    const token: i64 = @intCast(@mod(stamp.nanoseconds, 1_000_000_000_000));
    const root = try std.fmt.allocPrint(alloc, "/tmp/aol-discover-test-{d}-{d}", .{ std.os.linux.getpid(), token });
    const home = try std.fs.path.join(alloc, &.{ root, "home" });
    const env_var = try std.fmt.allocPrintSentinel(alloc, "USER=aol-discover-{d}", .{std.os.linux.getpid()}, 0);
    const env = try alloc.alloc([*:0]const u8, 1);
    env[0] = env_var.ptr;
    const ctx = Ctx{ .alloc = alloc, .io = io, .home = home, .environ = env };
    try ctx.makeDir(home);
    return .{ .ctx = ctx, .root = root, .home = home };
}

fn makePrefix(ctx: *const Ctx, path: []const u8, with_affinity: bool) !void {
    try ctx.makeDir(try ctx.join(&.{ path, "drive_c" }));
    try ctx.makeDir(try ctx.join(&.{ path, "dosdevices" }));
    if (with_affinity) {
        const app = try ctx.join(&.{ path, probe.AFFINITY_SUBDIR });
        try ctx.makeDir(app);
        try ctx.writeFile(try ctx.join(&.{ app, "Affinity.exe" }), "MZ", null);
    }
}

fn pathByName(results: []const Installation, name: []const u8) ?*const Installation {
    for (results) |*r| {
        if (std.mem.eql(u8, std.fs.path.basename(std.mem.trimEnd(u8, r.path, "/")), name)) return r;
    }
    return null;
}

test "discover: search roots and remembered config path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);

    const roots = try searchRoots(&env.ctx);
    try std.testing.expect(roots.len >= 1);
    try std.testing.expectEqualStrings(env.home, roots[0]);

    const remembered = try rememberedPaths(&env.ctx);
    try std.testing.expectEqualStrings(try env.ctx.join(&.{ env.home, ".AffinityLinux" }), remembered[0]);

    const custom = try std.fs.path.join(arena.allocator(), &.{ env.root, "custom install" });
    try makePrefix(&env.ctx, custom, true);
    const cfg = try env.ctx.join(&.{ env.home, ".config", "AffinityOnLinux", "install_location" });
    try env.ctx.writeFile(cfg, try std.fmt.allocPrint(arena.allocator(), "  {s}\n", .{custom}), null);
    const remembered2 = try rememberedPaths(&env.ctx);
    try std.testing.expectEqual(@as(usize, 2), remembered2.len);
    try std.testing.expectEqualStrings(custom, remembered2[1]);

    // Remembered paths are found even when no search root contains them.
    const found = try findInstallationsWith(&env.ctx, .{ .roots = &.{env.home}, .extra_roots = &.{} });
    try std.testing.expect(pathByName(found, "custom install") != null);
}

test "discover: finds prefixes under home and extra roots, ignores .git" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);

    const home_prefix = try std.fs.path.join(a, &.{ env.home, ".AffinityLinux" });
    try makePrefix(&env.ctx, home_prefix, true);
    const extra = try std.fs.path.join(a, &.{ env.root, "extra" });
    const extra_prefix = try std.fs.path.join(a, &.{ extra, "Project_Prefix" });
    try makePrefix(&env.ctx, extra_prefix, true);
    const git_dir = try std.fs.path.join(a, &.{ env.home, "repo", ".git", "Inside" });
    try makePrefix(&env.ctx, git_dir, true);
    const cache_dir = try std.fs.path.join(a, &.{ env.home, ".cache", "Hidden" });
    try makePrefix(&env.ctx, cache_dir, true);

    const found = try findInstallationsWith(&env.ctx, .{
        .roots = &.{env.home},
        .remembered = &.{},
        .extra_roots = &.{extra},
    });
    try std.testing.expectEqual(@as(usize, 2), found.len);
    const home_found = pathByName(found, ".AffinityLinux").?;
    try std.testing.expect(home_found.has_affinity);
    try std.testing.expectEqualStrings("AffinityLinux", home_found.suggested_name);
    try std.testing.expect(home_found.managed_as == null);
    const extra_found = pathByName(found, "Project_Prefix").?;
    try std.testing.expect(extra_found.has_affinity);
    try std.testing.expectEqualStrings("Project Prefix", extra_found.suggested_name);
    try std.testing.expect(pathByName(found, "Inside") == null);
    try std.testing.expect(pathByName(found, "Hidden") == null);
}

test "discover: does not descend into a prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);

    const outer = try std.fs.path.join(a, &.{ env.home, "Outer" });
    try makePrefix(&env.ctx, outer, true);
    const nested = try std.fs.path.join(a, &.{ outer, "drive_c", "Nested" });
    try makePrefix(&env.ctx, nested, true);

    const found = try findInstallationsWith(&env.ctx, .{
        .roots = &.{env.home},
        .remembered = &.{},
    });
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings(outer, found[0].path);
}

test "discover: includes already-managed and empty prefixes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);

    const extra = try std.fs.path.join(a, &.{ env.root, "extra" });
    const half = try std.fs.path.join(a, &.{ extra, "Half" });
    const whole = try std.fs.path.join(a, &.{ extra, "Whole" });
    const managed = try std.fs.path.join(a, &.{ extra, "Managed" });
    try makePrefix(&env.ctx, half, false);
    try makePrefix(&env.ctx, whole, true);
    try makePrefix(&env.ctx, managed, true);

    var reg = try registry.Registry.init(&env.ctx, null);
    defer reg.deinit();
    _ = try reg.add("Managed", managed, .{});

    const found = try findInstallationsWith(&env.ctx, .{
        .roots = &.{env.home},
        .remembered = &.{},
        .extra_roots = &.{extra},
    });
    try std.testing.expectEqual(@as(usize, 3), found.len);
    try std.testing.expect(!pathByName(found, "Half").?.has_affinity);
    try std.testing.expect(pathByName(found, "Whole").?.has_affinity);
    try std.testing.expectEqualStrings("Managed", pathByName(found, "Managed").?.managed_as.?);
    try std.testing.expect(pathByName(found, "Half").?.managed_as == null);
}

test "discover: skips symlinked directories and sorts newest first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);

    const outside = try std.fs.path.join(a, &.{ env.root, "outside" });
    try makePrefix(&env.ctx, try std.fs.path.join(a, &.{ outside, "Linked" }), true);
    const link = try std.fs.path.join(a, &.{ env.home, "link" });
    try std.Io.Dir.symLinkAbsolute(std.testing.io, outside, link, .{ .is_directory = true });

    const older = try std.fs.path.join(a, &.{ env.home, "Older" });
    const newer = try std.fs.path.join(a, &.{ env.home, "Newer" });
    try makePrefix(&env.ctx, older, true);
    try makePrefix(&env.ctx, newer, true);
    try std.Io.Dir.cwd().setTimestamps(std.testing.io, older, .{
        .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000_000 } },
    });
    try std.Io.Dir.cwd().setTimestamps(std.testing.io, newer, .{
        .modify_timestamp = .{ .new = .{ .nanoseconds = 2_000_000_000_000 } },
    });

    const found = try findInstallationsWith(&env.ctx, .{
        .roots = &.{env.home},
        .remembered = &.{},
    });
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqualStrings(newer, found[0].path);
    try std.testing.expectEqualStrings(older, found[1].path);
    try std.testing.expect(pathByName(found, "Linked") == null);
}

test "discover: suggested names strip leading dots and turn underscores into spaces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("AffinityLinux", try suggestNameFor(a, "/home/u/.AffinityLinux"));
    try std.testing.expectEqualStrings("my new prefix", try suggestNameFor(a, "/tmp/my_new_prefix"));
    try std.testing.expectEqualStrings("Affinity", try suggestNameFor(a, "/tmp/___"));
    try std.testing.expectEqualStrings("Affinity", try suggestNameFor(a, "/tmp/..."));
    try std.testing.expectEqualStrings("Affinity", try suggestNameFor(a, "/"));
}
