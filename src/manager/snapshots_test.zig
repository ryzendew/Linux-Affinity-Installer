//! Tests split out from src/manager/snapshots.zig.

const std = @import("std");
const testing = std.testing;
const mod = @import("snapshots.zig");

const ctx_mod = @import("ctx.zig");
const maintenance = @import("maintenance.zig");
const prefsseed = @import("prefsseed.zig");
const registry = @import("registry.zig");
const MANIFEST = mod.MANIFEST;
const STAMP = mod.STAMP;
const STAGING_SUFFIXES = mod.STAGING_SUFFIXES;
const Snapshot = mod.Snapshot;
const snapshotsDir = mod.snapshotsDir;
const snapshots_dir = mod.snapshots_dir;
const dirFor = mod.dirFor;
const dir_for = mod.dir_for;
const _source = mod._source;
const _siblings = mod._siblings;
const _stamp = mod._stamp;
const source = mod.source;
const siblings = mod.siblings;
const stamp = mod.stamp;
const safeLabel = mod.safeLabel;
const _safe_label = mod._safe_label;
const take = mod.take;
const readManifest = mod.readManifest;
const read_manifest = mod.read_manifest;
const listing = mod.listing;
const RestorePlan = mod.RestorePlan;
const planRestore = mod.planRestore;
const plan_restore = mod.plan_restore;
const RestoreOptions = mod.RestoreOptions;
const restore = mod.restore;
const remove = mod.remove;
const Ctx = ctx_mod.Ctx;

const TestEnv = struct {
    ctx: Ctx,
    root: []const u8,
};

fn makeTestEnv(arena: *std.heap.ArenaAllocator) !TestEnv {
    const alloc = arena.allocator();
    const io = std.testing.io;
    const stamp_now = std.Io.Timestamp.now(io, .awake);
    const token: i64 = @intCast(@mod(stamp_now.nanoseconds, 1_000_000_000_000));
    const root = try std.fmt.allocPrint(alloc, "/tmp/aol-snapshots-test-{d}-{d}", .{ std.os.linux.getpid(), token });
    const meta = try std.fs.path.join(alloc, &.{ root, "meta" });
    const env_var = try std.fmt.allocPrintSentinel(alloc, "AFFINITY_MANAGER_HOME={s}", .{meta}, 0);
    const env = try alloc.alloc([*:0]const u8, 1);
    env[0] = env_var.ptr;
    const ctx = Ctx{ .alloc = alloc, .io = io, .home = root, .environ = env };
    try ctx.makeDir(meta);
    return .{ .ctx = ctx, .root = root };
}

fn makePrefix(ctx: *const Ctx, root: []const u8, name: []const u8) ![]const u8 {
    const p = try std.fs.path.join(ctx.alloc, &.{ root, name });
    try ctx.makeDir(try std.fs.path.join(ctx.alloc, &.{ p, "drive_c", "windows" }));
    try ctx.makeDir(try std.fs.path.join(ctx.alloc, &.{ p, "dosdevices" }));
    try ctx.writeFile(try std.fs.path.join(ctx.alloc, &.{ p, "system.reg" }), "WINE REGISTRY\n", null);
    return p;
}

fn makeSettings(ctx: *const Ctx, prefix: []const u8, user: []const u8, version: []const u8) ![]const u8 {
    const s = try std.fs.path.join(ctx.alloc, &.{ prefix, "drive_c", "users", user, "AppData", "Roaming", "Affinity", "Affinity", version, "Settings" });
    try ctx.makeDir(s);
    try ctx.writeFile(try std.fs.path.join(ctx.alloc, &.{ s, "preferences.dat" }), "mine", null);
    try ctx.writeFile(try std.fs.path.join(ctx.alloc, &.{ s, "RecentFiles.xml" }), "<recent>a year of work</recent>", null);
    const version_dir = std.fs.path.dirname(s).?;
    try ctx.writeFile(try std.fs.path.join(ctx.alloc, &.{ version_dir, "sess.db" }), "session", null);
    try ctx.writeFile(try std.fs.path.join(ctx.alloc, &.{ version_dir, "loose.dat" }), "beside Settings", null);
    return s;
}

fn resetHooks() void {
    mod.stamp_override = null;
    maintenance.running_pids_fn = null;
}

test "snapshots: take carries Settings, sess.db, loose.dat, dirs; excludes volatile" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer resetHooks();

    const prefix = try makePrefix(&env.ctx, env.root, "Working");
    try std.testing.expectError(error.NoSettings, take(&env.ctx, "Working", prefix, "none", null));

    const settings = try makeSettings(&env.ctx, prefix, "joshua", "3.0");
    const version = std.fs.path.dirname(settings).?;
    try env.ctx.makeDir(try std.fs.path.join(a, &.{ version, "Workspaces" }));
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ version, "Workspaces", "mine.xml" }), "<workspace/>", null);
    try env.ctx.makeDir(try std.fs.path.join(a, &.{ version, "autosave" }));
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ version, "autosave", "big" }), "x", null);
    try env.ctx.makeDir(try std.fs.path.join(a, &.{ version, "EBWebView" }));
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ version, "pid" }), "123", null);

    const snap = try take(&env.ctx, "Working", prefix, "before 3.3", null);
    try std.testing.expectEqualStrings("before-3.3", snap.label);
    try std.testing.expectEqualStrings("Working", snap.prefix);
    try std.testing.expectEqualStrings("3.0", snap.version);
    try std.testing.expect(env.ctx.fileExists(try std.fs.path.join(a, &.{ snap.path, "Settings", "RecentFiles.xml" })));
    try std.testing.expect(env.ctx.fileExists(try std.fs.path.join(a, &.{ snap.path, "sess.db" })));
    try std.testing.expect(env.ctx.fileExists(try std.fs.path.join(a, &.{ snap.path, "loose.dat" })));
    try std.testing.expect(env.ctx.fileExists(try std.fs.path.join(a, &.{ snap.path, "Workspaces", "mine.xml" })));
    try std.testing.expect(!env.ctx.exists(try std.fs.path.join(a, &.{ snap.path, "autosave" })));
    try std.testing.expect(!env.ctx.exists(try std.fs.path.join(a, &.{ snap.path, "EBWebView" })));
    try std.testing.expect(!env.ctx.exists(try std.fs.path.join(a, &.{ snap.path, "pid" })));
    try std.testing.expect(snap.files > 0 and snap.bytes > 0);
    const when = try snap.when(a);
    try std.testing.expect(std.mem.indexOfScalar(u8, when, ':') != null);
    const text = try snap.str(a);
    try std.testing.expect(std.mem.indexOf(u8, text, "before-3.3") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "from Working") != null);
}

test "snapshots: labels cannot escape the snapshots directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer resetHooks();
    const prefix = try makePrefix(&env.ctx, env.root, "Working");
    _ = try makeSettings(&env.ctx, prefix, "joshua", "3.0");
    const root = try maintenance.resolvePath(&env.ctx, try dirFor(&env.ctx, "Working"));
    const labels = [_][]const u8{ "../../etc/passwd", "..", "../sibling", "/absolute", "a/b", ".hidden" };
    for (labels) |label| {
        const snap = try take(&env.ctx, "Working", prefix, label, null);
        const parent = try maintenance.resolvePath(&env.ctx, std.fs.path.dirname(snap.path).?);
        try std.testing.expectEqualStrings(root, parent);
        const name = std.fs.path.basename(snap.path);
        try std.testing.expect(std.mem.indexOfScalar(u8, name, '/') == null);
        try std.testing.expect(name.len >= 15);
    }
}

test "snapshots: listing is newest first, skips staging, tolerates bad manifests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer resetHooks();
    const prefix = try makePrefix(&env.ctx, env.root, "Working");
    _ = try makeSettings(&env.ctx, prefix, "joshua", "3.0");

    const stamps = [_][]const u8{ "20260101-000000", "20260202-000000", "20260303-000000" };
    const labels = [_][]const u8{ "first", "second", "third" };
    for (stamps, labels) |s, label| {
        mod.stamp_override = s;
        _ = try take(&env.ctx, "Working", prefix, label, null);
    }
    mod.stamp_override = null;
    const listed = try listing(&env.ctx, "Working");
    try std.testing.expectEqual(@as(usize, 3), listed.len);
    try std.testing.expectEqualStrings("third", listed[0].label);
    try std.testing.expectEqualStrings("second", listed[1].label);
    try std.testing.expectEqualStrings("first", listed[2].label);

    // staging directories are never listed
    const orphan = try std.fs.path.join(a, &.{ try dirFor(&env.ctx, "Working"), "20260101-000000-doomed.taking" });
    try env.ctx.makeDir(try std.fs.path.join(a, &.{ orphan, "Settings" }));
    const listed2 = try listing(&env.ctx, "Working");
    try std.testing.expectEqual(@as(usize, 3), listed2.len);

    // manifest missing -> unknown prefix + note, still listed
    const snap = listed[0];
    _ = env.ctx.removeFile(try std.fs.path.join(a, &.{ snap.path, MANIFEST }));
    const again = try readManifest(&env.ctx, snap.path);
    try std.testing.expectEqualStrings("unknown", again.prefix);
    try std.testing.expect(again.notes.len > 0);
    try std.testing.expect((try listing(&env.ctx, "Working")).len == 3);

    // non-object manifest and wrong types do not crash
    const snap2 = listed[1];
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ snap2.path, MANIFEST }), "[1, 2, 3]", null);
    try std.testing.expectEqualStrings("unknown", (try readManifest(&env.ctx, snap2.path)).prefix);
    const snap3 = listed[2];
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ snap3.path, MANIFEST }),
        "{\"prefix\": 7, \"label\": null, \"taken\": [], \"version\": {}}", null);
    const bad = try readManifest(&env.ctx, snap3.path);
    try std.testing.expectEqualStrings("unknown", bad.version);
    const bad_when = try bad.when(a);
    try std.testing.expect(bad_when.len > 0);

    // unparseable stamp falls back to itself
    var handmade = snap;
    handmade.taken = "handmade";
    try std.testing.expectEqualStrings("handmade", try handmade.when(a));
}

test "snapshots: restore round trip, cross-prefix note, busy refusal, remove safety" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer resetHooks();

    const prefix = try makePrefix(&env.ctx, env.root, "Working");
    const settings = try makeSettings(&env.ctx, prefix, "joshua", "3.0");
    const version = std.fs.path.dirname(settings).?;
    try env.ctx.makeDir(try std.fs.path.join(a, &.{ version, "Workspaces" }));
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ version, "Workspaces", "mine.xml" }), "original", null);

    mod.stamp_override = "20260101-000000";
    const snap = try take(&env.ctx, "Working", prefix, "known-good", null);
    mod.stamp_override = null;

    // prefix moves on
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ settings, "RecentFiles.xml" }), "<recent>changed since</recent>", null);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ version, "sess.db" }), "later session", null);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ version, "Workspaces", "mine.xml" }), "edited", null);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ version, "Workspaces", "added-later.xml" }), "new", null);

    const plan = try planRestore(&env.ctx, snap, "Working", prefix);
    try std.testing.expect(!plan.crosses_prefixes);
    const notes = try restore(&env.ctx, plan, .{});
    try std.testing.expectEqualStrings("<recent>a year of work</recent>", try env.ctx.readFile(try std.fs.path.join(a, &.{ settings, "RecentFiles.xml" }), 1024));
    try std.testing.expectEqualStrings("session", try env.ctx.readFile(try std.fs.path.join(a, &.{ version, "sess.db" }), 1024));
    try std.testing.expectEqualStrings("original", try env.ctx.readFile(try std.fs.path.join(a, &.{ version, "Workspaces", "mine.xml" }), 1024));
    try std.testing.expect(!env.ctx.exists(try std.fs.path.join(a, &.{ version, "Workspaces", "added-later.xml" })));
    var replaced_note = false;
    var snap_note = false;
    for (notes) |n| {
        if (std.mem.indexOf(u8, n, "Replaced settings kept at") != null) replaced_note = true;
        if (std.mem.indexOf(u8, n, "snapshotted as") != null) snap_note = true;
    }
    try std.testing.expect(replaced_note and snap_note);

    // Cross-prefix restore is allowed and says so.
    const other = try makePrefix(&env.ctx, env.root, "Test33");
    try env.ctx.makeDir(try std.fs.path.join(a, &.{ other, "drive_c", "users", "joshua" }));
    const cross = try planRestore(&env.ctx, snap, "Test33", other);
    try std.testing.expect(cross.crosses_prefixes);
    const lines = try cross.describe(a);
    var found_note = false;
    for (lines) |line| {
        if (std.mem.indexOf(u8, line, "was taken from Working") != null) found_note = true;
    }
    try std.testing.expect(found_note);
    _ = try restore(&env.ctx, cross, .{ .snapshot_first = false });
    try std.testing.expect(env.ctx.fileExists(try std.fs.path.join(a, &.{ cross.destination, "RecentFiles.xml" })));

    // Running prefix is refused.
    maintenance.running_pids_fn = struct {
        fn f(ctx: *const Ctx, _: []const u8) anyerror![]i32 {
            const arr = try ctx.alloc.alloc(i32, 1);
            arr[0] = 999;
            return arr;
        }
    }.f;
    try std.testing.expectError(error.Busy, restore(&env.ctx, cross, .{ .snapshot_first = false }));
    maintenance.running_pids_fn = null;

    // remove refuses something outside snapshots dir.
    var edited = snap;
    edited.path = prefix;
    try std.testing.expectError(error.NotASnapshot, remove(&env.ctx, edited));
    try std.testing.expect(env.ctx.dirExists(prefix));

    // remove inside works.
    const removed_path = try remove(&env.ctx, snap);
    try std.testing.expect(!env.ctx.exists(removed_path));
}

test "snapshots: safety net snapshots the folder being overwritten" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer resetHooks();
    const prefix = try makePrefix(&env.ctx, env.root, "Working");
    const old_s = try makeSettings(&env.ctx, prefix, "joshua", "3.0");
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ old_s, "preferences.dat" }), "the 3.0 preferences", null);
    const new_s = try std.fs.path.join(a, &.{ prefix, "drive_c", "users", "joshua", "AppData", "Roaming", "Affinity", "Affinity", "3.3", "Settings" });
    try env.ctx.makeDir(new_s);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ new_s, "preferences.dat" }), "the 3.3 preferences", null);

    const source_settings = prefsseed.Settings{ .prefix = prefix, .path = new_s, .version = "3.3", .files = 1, .bytes = 1, .modified = 0 };
    mod.stamp_override = "20260202-000000";
    const snap = try take(&env.ctx, "Working", prefix, "from-33", source_settings);
    mod.stamp_override = null;

    var plan = try planRestore(&env.ctx, snap, "Working", prefix);
    // point the restore at the 3.0 folder
    plan.destination = old_s;
    _ = try restore(&env.ctx, plan, .{ .snapshot_first = true });
    const listed = try listing(&env.ctx, "Working");
    var before_count: usize = 0;
    var before_snap: ?Snapshot = null;
    for (listed) |s| {
        if (std.mem.eql(u8, s.label, "before-restore")) {
            before_count += 1;
            before_snap = s;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), before_count);
    try std.testing.expectEqualStrings("the 3.0 preferences", try env.ctx.readFile(try std.fs.path.join(a, &.{ before_snap.?.path, "Settings", "preferences.dat" }), 1024));
}
