//! Maintenance module tests (moved out of maintenance.zig).

const std = @import("std");
const testing = std.testing;
const ctx_mod = @import("ctx.zig");
const probe = @import("probe.zig");
const liveness = @import("liveness.zig");
const maintenance = @import("maintenance.zig");
const Ctx = ctx_mod.Ctx;

const ProgressFn = maintenance.ProgressFn;
const CopyOptions = maintenance.CopyOptions;
const CleanOptions = maintenance.CleanOptions;
const CloneOptions = maintenance.CloneOptions;
const RelocateOptions = maintenance.RelocateOptions;
const LAUNCHER_DIRS = maintenance.LAUNCHER_DIRS;
const LAUNCHER_MAX_BYTES = maintenance.LAUNCHER_MAX_BYTES;
const openDirMaybe = maintenance.openDirMaybe;
const listDirSorted = maintenance.listDirSorted;
const joinPath = maintenance.joinPath;
const dirHasEntries = maintenance.dirHasEntries;
const resolvePath = maintenance.resolvePath;
const copyEntryRaw = maintenance.copyEntryRaw;
const copyEntry = maintenance.copyEntry;
const copyTree = maintenance.copyTree;
const LauncherRefused = maintenance.LauncherRefused;
const RunningPidsFn = maintenance.RunningPidsFn;
const requireIdle = maintenance.requireIdle;
const _require_idle = maintenance._require_idle;
const isInside = maintenance.isInside;
const _is_inside = maintenance._is_inside;
const du = maintenance.du;
const _du = maintenance._du;
const freeSpace = maintenance.freeSpace;
const Device = maintenance.Device;
const deviceOf = maintenance.deviceOf;
const Item = maintenance.Item;
const Plan = maintenance.Plan;
const referencePositions = maintenance.referencePositions;
const namesPath = maintenance.namesPath;
const buildsNamedByLaunchers = maintenance.buildsNamedByLaunchers;
const builds_named_by_launchers = maintenance.builds_named_by_launchers;
const launchersNaming = maintenance.launchersNaming;
const launchers_naming = maintenance.launchers_naming;
const protectedBuilds = maintenance.protectedBuilds;
const protected_builds = maintenance.protected_builds;
const cleanable = maintenance.cleanable;
const CleanResult = maintenance.CleanResult;
const clean = maintenance.clean;
const planClone = maintenance.planClone;
const plan_clone = maintenance.plan_clone;
const BuildInfo = maintenance.BuildInfo;
const describeBuilds = maintenance.describeBuilds;
const describe_builds = maintenance.describe_builds;
const clone = maintenance.clone;
const BuildRank = maintenance.BuildRank;
const buildRankLess = maintenance.buildRankLess;
const buildRank = maintenance.buildRank;
const _build_rank_less = maintenance._build_rank_less;
const copy_tree = maintenance.copy_tree;
const build_rank = maintenance.build_rank;
const fix_wine_symlink = maintenance.fix_wine_symlink;
const repoint_symlinks = maintenance.repoint_symlinks;
const _device_of_nearest_existing = maintenance._device_of_nearest_existing;
const fixWineSymlink = maintenance.fixWineSymlink;
const repointSymlinks = maintenance.repointSymlinks;
const RelocatePlan = maintenance.RelocatePlan;
const planRelocate = maintenance.planRelocate;
const plan_relocate = maintenance.plan_relocate;
const relocate = maintenance.relocate;
const repointLaunchers = maintenance.repointLaunchers;
const repoint_launchers = maintenance.repoint_launchers;
const unusedBackup = maintenance.unusedBackup;
const _unused_backup = maintenance._unused_backup;


fn repeatByte(alloc: std.mem.Allocator, ch: u8, n: usize) ![]const u8 {
    const buf = try alloc.alloc(u8, n);
    @memset(buf, ch);
    return buf;
}

const TestEnv = struct {
    ctx: Ctx,
    root: []const u8,
};

fn makeTestEnv(arena: *std.heap.ArenaAllocator) !TestEnv {
    const alloc = arena.allocator();
    const io = std.testing.io;
    const stamp = std.Io.Timestamp.now(io, .awake);
    const token: i64 = @intCast(@mod(stamp.nanoseconds, 1_000_000_000_000));
    const root = try std.fmt.allocPrint(alloc, "/tmp/aol-maintenance-test-{d}-{d}", .{ std.os.linux.getpid(), token });
    const ctx = Ctx{ .alloc = alloc, .io = io, .home = root, .environ = &.{} };
    try ctx.makeDir(root);
    return .{ .ctx = ctx, .root = root };
}

fn makePrefix(ctx: *const Ctx, root: []const u8, name: []const u8, builds: []const []const u8, link_to: ?[]const u8) ![]const u8 {
    const p = try std.fs.path.join(ctx.alloc, &.{ root, name });
    try ctx.makeDir(try std.fs.path.join(ctx.alloc, &.{ p, "drive_c", "windows" }));
    try ctx.makeDir(try std.fs.path.join(ctx.alloc, &.{ p, "dosdevices" }));
    try ctx.writeFile(try std.fs.path.join(ctx.alloc, &.{ p, "system.reg" }), "WINE REGISTRY Version 2\n", null);
    try ctx.writeFile(try std.fs.path.join(ctx.alloc, &.{ p, "user.reg" }), "WINE REGISTRY Version 2\n", null);
    try std.Io.Dir.cwd().symLink(ctx.io, "../drive_c", try std.fs.path.join(ctx.alloc, &.{ p, "dosdevices", "c:" }), .{ .is_directory = true });
    try std.Io.Dir.cwd().symLink(ctx.io, "/", try std.fs.path.join(ctx.alloc, &.{ p, "dosdevices", "z:" }), .{ .is_directory = true });
    for (builds) |b| {
        const bin = try std.fs.path.join(ctx.alloc, &.{ p, b, "bin" });
        try ctx.makeDir(bin);
        try ctx.writeFile(try std.fs.path.join(ctx.alloc, &.{ bin, "wine" }), "#!/bin/sh\n", 0o755);
        const payload = try ctx.alloc.alloc(u8, 4096);
        @memset(payload, 'x');
        try ctx.writeFile(try std.fs.path.join(ctx.alloc, &.{ p, b, "payload" }), payload, null);
    }
    if (link_to) |target| {
        try std.Io.Dir.cwd().symLink(ctx.io, target, try std.fs.path.join(ctx.alloc, &.{ p, "ElementalWarriorWine" }), .{ .is_directory = true });
    }
    return p;
}

fn clearHooks() void {
    maintenance.running_pids_fn = null;
    maintenance.launcher_dirs = &LAUNCHER_DIRS;
}

test "maintenance: cleanable protects active, symlinked and launcher-named builds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer clearHooks();

    const p = try makePrefix(&env.ctx, env.root, "prefix", &.{ "wine-a", "wine-b", "wine-c", "wine-d" }, "wine-a");
    const apps = try std.fs.path.join(a, &.{ env.root, "apps" });
    try env.ctx.makeDir(apps);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ apps, "a.desktop" }), try std.fmt.allocPrint(a, "Exec={s}/wine-c/bin/wine\n", .{p}), null);
    const dirs = [_][]const u8{apps};
    maintenance.launcher_dirs = &dirs;

    const offered = try cleanable(&env.ctx, p);
    var has_b = false;
    var has_d = false;
    for (offered) |it| {
        const nm = std.fs.path.basename(it.path);
        try std.testing.expect(!std.mem.eql(u8, nm, "wine-a"));
        try std.testing.expect(!std.mem.eql(u8, nm, "wine-c"));
        try std.testing.expect(!std.mem.eql(u8, nm, "ElementalWarriorWine"));
        if (std.mem.eql(u8, nm, "wine-b")) has_b = true;
        if (std.mem.eql(u8, nm, "wine-d")) has_d = true;
    }
    try std.testing.expect(has_b and has_d);
}

test "maintenance: clean removes offered items, empties temp, refuses outside and protected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer clearHooks();

    const p = try makePrefix(&env.ctx, env.root, "prefix", &.{ "wine-a", "wine-b" }, "wine-a");
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ p, "wine.tar.xz" }), try repeatByte(a, 'y', 2048), null);
    const temp = try std.fs.path.join(a, &.{ p, "drive_c", "windows", "temp" });
    try env.ctx.makeDir(temp);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ temp, "junk.dat" }), try repeatByte(a, 'x', 1024), null);
    try env.ctx.makeDir(try std.fs.path.join(a, &.{ temp, "sub" }));
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ temp, "sub", "more.dat" }), try repeatByte(a, 'x', 512), null);

    // outside target refused
    const outsider = try std.fs.path.join(a, &.{ env.root, "not-mine" });
    try env.ctx.makeDir(outsider);
    var res = try clean(&env.ctx, p, &.{.{
        .path = outsider,
        .kind = "wine-build",
        .size = 0,
        .reason = "planted",
    }}, .{});
    try std.testing.expect(env.ctx.dirExists(outsider));
    try std.testing.expect(res.problems.len == 1 and std.mem.indexOf(u8, res.problems[0], "outside the prefix") != null);

    // inside protected build refused
    const inside_path = try std.fs.path.join(a, &.{ p, "wine-a", "lib", "d2d1.dll.bak" });
    try env.ctx.makeDir(std.fs.path.dirname(inside_path).?);
    try env.ctx.writeFile(inside_path, try repeatByte(a, 'x', 2048), null);
    res = try clean(&env.ctx, p, &.{.{
        .path = inside_path,
        .kind = "backup",
        .size = 2048,
        .reason = "saved aside",
    }}, .{});
    try std.testing.expect(env.ctx.fileExists(inside_path));
    try std.testing.expect(res.freed == 0);
    try std.testing.expect(std.mem.indexOf(u8, res.problems[0], "in use") != null);

    // offered items removed
    const items = try cleanable(&env.ctx, p);
    var archive_item: ?Item = null;
    var temp_item: ?Item = null;
    for (items) |it| {
        if (std.mem.eql(u8, it.kind, "archive")) archive_item = it;
        if (std.mem.eql(u8, it.kind, "temp") and std.mem.eql(u8, it.path, temp)) temp_item = it;
    }
    try std.testing.expect(archive_item != null and temp_item != null);
    res = try clean(&env.ctx, p, &.{ archive_item.?, temp_item.? }, .{});
    try std.testing.expectEqual(@as(usize, 0), res.problems.len);
    try std.testing.expect(!env.ctx.exists(try std.fs.path.join(a, &.{ p, "wine.tar.xz" })));
    try std.testing.expect(env.ctx.dirExists(temp)); // temp dir survives, emptied
    try std.testing.expect(!dirHasEntries(&env.ctx, temp));
    try std.testing.expect(res.freed >= 1024 + 512 + 2048);

    // dry run on running prefix is allowed; removal is refused
    maintenance.running_pids_fn = struct {
        fn f(ctx: *const Ctx, _: []const u8) anyerror![]i32 {
            const arr = try ctx.alloc.alloc(i32, 1);
            arr[0] = 4242;
            return arr;
        }
    }.f;
    const items2 = try cleanable(&env.ctx, p);
    res = try clean(&env.ctx, p, items2, .{ .dry_run = true });
    try std.testing.expect(res.freed > 0);
    try std.testing.expectError(error.Busy, clean(&env.ctx, p, items2, .{}));
    try std.testing.expect(env.ctx.dirExists(try std.fs.path.join(a, &.{ p, "wine-b" })));
}

test "maintenance: clean rechecks protection after the plan was built" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer clearHooks();

    const p = try makePrefix(&env.ctx, env.root, "prefix", &.{ "wine-a", "wine-b" }, "wine-a");
    const items = try cleanable(&env.ctx, p);
    var plan_item: ?Item = null;
    for (items) |it| {
        if (std.mem.eql(u8, std.fs.path.basename(it.path), "wine-b")) plan_item = it;
    }
    const link = try std.fs.path.join(a, &.{ p, "ElementalWarriorWine" });
    _ = env.ctx.removeFile(link);
    try std.Io.Dir.cwd().symLink(env.ctx.io, "wine-b", link, .{ .is_directory = true });
    const res = try clean(&env.ctx, p, &.{plan_item.?}, .{});
    try std.testing.expect(env.ctx.dirExists(try std.fs.path.join(a, &.{ p, "wine-b" })));
    try std.testing.expect(std.mem.indexOf(u8, res.problems[0], "in use") != null);
}

test "maintenance: clone copies symlinks and repoints links into the source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer clearHooks();

    const p = try makePrefix(&env.ctx, env.root, "prefix", &.{ "wine-a", "wine-b" }, null);
    const link = try std.fs.path.join(a, &.{ p, "ElementalWarriorWine" });
    try std.Io.Dir.cwd().symLink(env.ctx.io, try std.fs.path.join(a, &.{ p, "wine-a" }), link, .{ .is_directory = true });
    const elsewhere = try std.fs.path.join(a, &.{ env.root, "elsewhere" });
    try env.ctx.makeDir(elsewhere);
    try std.Io.Dir.cwd().symLink(env.ctx.io, elsewhere, try std.fs.path.join(a, &.{ p, "external" }), .{ .is_directory = true });

    const dest = try std.fs.path.join(a, &.{ env.root, "copy" });
    const plan = try planClone(&env.ctx, p, dest, null);
    try std.testing.expectEqual(@as(usize, 0), plan.drop_builds.len);
    var pct: u8 = 0;
    const S = struct {
        fn cb(context: ?*anyopaque, p_: u8) void {
            const out: *u8 = @ptrCast(@alignCast(context.?));
            out.* = p_;
        }
    };
    _ = try clone(&env.ctx, plan, .{ .progress = S.cb, .progress_ctx = &pct });
    try std.testing.expectEqual(@as(u8, 100), pct);

    try std.testing.expect(env.ctx.isSymlink(try std.fs.path.join(a, &.{ dest, "dosdevices", "c:" })));
    try std.testing.expectEqualStrings("../drive_c", try env.ctx.readLink(try std.fs.path.join(a, &.{ dest, "dosdevices", "c:" })));
    try std.testing.expectEqualStrings("/", try env.ctx.readLink(try std.fs.path.join(a, &.{ dest, "dosdevices", "z:" })));
    try std.testing.expectEqualStrings(elsewhere, try env.ctx.readLink(try std.fs.path.join(a, &.{ dest, "external" })));
    const new_link = try env.ctx.readLink(try std.fs.path.join(a, &.{ dest, "ElementalWarriorWine" }));
    try std.testing.expect(std.mem.indexOf(u8, new_link, dest) != null);
    try std.testing.expect(std.mem.indexOf(u8, new_link, p) == null or std.mem.startsWith(u8, new_link, dest));

    // keep exactly one build, and the dangling symlink follows it
    const dest2 = try std.fs.path.join(a, &.{ env.root, "copy2" });
    const keep = [_][]const u8{"wine-b"};
    const plan2 = try planClone(&env.ctx, p, dest2, &keep);
    try std.testing.expectEqual(@as(usize, 1), plan2.drop_builds.len);
    _ = try clone(&env.ctx, plan2, .{});
    try std.testing.expect(env.ctx.dirExists(try std.fs.path.join(a, &.{ dest2, "wine-b" })));
    try std.testing.expect(!env.ctx.exists(try std.fs.path.join(a, &.{ dest2, "wine-a" })));
    const link2 = try std.fs.path.join(a, &.{ dest2, "ElementalWarriorWine" });
    try std.testing.expect(env.ctx.isSymlink(link2));
    try std.testing.expect(env.ctx.exists(link2));
    try std.testing.expectEqualStrings("wine-b", try env.ctx.readLink(link2));
}

test "maintenance: clone refuses busy, destination in use, non-prefix and not enough space" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer clearHooks();

    const p = try makePrefix(&env.ctx, env.root, "prefix", &.{ "wine-a" }, "wine-a");
    const dest = try std.fs.path.join(a, &.{ env.root, "copy" });
    const plan = try planClone(&env.ctx, p, dest, null);
    maintenance.running_pids_fn = struct {
        fn f(ctx: *const Ctx, _: []const u8) anyerror![]i32 {
            const arr = try ctx.alloc.alloc(i32, 1);
            arr[0] = 4242;
            return arr;
        }
    }.f;
    try std.testing.expectError(error.Busy, clone(&env.ctx, plan, .{}));
    try std.testing.expect(!env.ctx.exists(dest));
    maintenance.running_pids_fn = null;

    try std.testing.expectError(error.DestinationInUse, planClone(&env.ctx, p, try std.fs.path.join(a, &.{ p, "inner" }), null));
    const busy_dest = try std.fs.path.join(a, &.{ env.root, "busy" });
    try env.ctx.makeDir(busy_dest);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ busy_dest, "something" }), "occupied", null);
    try std.testing.expectError(error.DestinationInUse, planClone(&env.ctx, p, busy_dest, null));

    const plain = try std.fs.path.join(a, &.{ env.root, "plain" });
    try env.ctx.makeDir(plain);
    try std.testing.expectError(error.NotAPrefix, planClone(&env.ctx, plain, try std.fs.path.join(a, &.{ env.root, "copy-x" }), null));

    var huge_plan = plan;
    huge_plan.dest = try std.fs.path.join(a, &.{ env.root, "copy-huge" });
    huge_plan.est_size = std.math.maxInt(u64) / 4;
    try std.testing.expectError(error.NotEnoughSpace, clone(&env.ctx, huge_plan, .{}));
}

test "maintenance: fix_wine_symlink ranks by version and preserves real dirs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer clearHooks();

    const p = try makePrefix(&env.ctx, env.root, "prefix", &.{
        "ElementalWarrior-wine-11.12",
        "ElementalWarrior-wine-11.16",
        "ElementalWarrior-wine-11.16.stock-2026-09-08",
    }, null);
    const chosen = fixWineSymlink(&env.ctx, p, &.{});
    try std.testing.expectEqualStrings("ElementalWarrior-wine-11.16", chosen.?);
    try std.testing.expectEqualStrings("ElementalWarrior-wine-11.16", try env.ctx.readLink(try std.fs.path.join(a, &.{ p, "ElementalWarriorWine" })));

    // Working link stays.
    try std.testing.expectEqualStrings("ElementalWarrior-wine-11.16", fixWineSymlink(&env.ctx, p, &.{}).?);

    // Real directory is accepted, not unlinked.
    const p2 = try makePrefix(&env.ctx, env.root, "prefix2", &.{ "ElementalWarriorWine", "wine-11.16" }, null);
    try std.testing.expectEqualStrings("ElementalWarriorWine", fixWineSymlink(&env.ctx, p2, &.{}).?);
    try std.testing.expect(env.ctx.fileExists(try std.fs.path.join(a, &.{ p2, "ElementalWarriorWine", "bin", "wine" })));

    // No builds left: dangling link removed.
    const p3 = try makePrefix(&env.ctx, env.root, "prefix3", &.{ "wine-a" }, "wine-a");
    _ = env.ctx.removeTree(try std.fs.path.join(a, &.{ p3, "wine-a" }));
    try std.testing.expect(fixWineSymlink(&env.ctx, p3, &.{}) == null);
    try std.testing.expect(!env.ctx.isSymlink(try std.fs.path.join(a, &.{ p3, "ElementalWarriorWine" })));
}

test "maintenance: repoint_symlinks resolves aliased source paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer clearHooks();

    const real = try std.fs.path.join(a, &.{ env.root, "real" });
    try env.ctx.makeDir(real);
    const alias = try std.fs.path.join(a, &.{ env.root, "link" });
    try std.Io.Dir.cwd().symLink(env.ctx.io, real, alias, .{ .is_directory = true });
    const p = try makePrefix(&env.ctx, real, "prefix", &.{ "wine-a" }, "wine-a");
    const aliased_src = try std.fs.path.join(a, &.{ alias, "prefix" });
    try std.Io.Dir.cwd().symLink(env.ctx.io, try std.fs.path.join(a, &.{ aliased_src, "wine-a" }), try std.fs.path.join(a, &.{ p, "aliased-link" }), .{ .is_directory = true });
    const dest = try std.fs.path.join(a, &.{ env.root, "copy" });
    const plan = try planClone(&env.ctx, aliased_src, dest, null);
    _ = try clone(&env.ctx, plan, .{});
    const target = try env.ctx.readLink(try std.fs.path.join(a, &.{ dest, "aliased-link" }));
    const resolved = try resolvePath(&env.ctx, target);
    const real_prefix = try resolvePath(&env.ctx, p);
    const resolved_dest = try resolvePath(&env.ctx, dest);
    try std.testing.expect(!std.mem.startsWith(u8, resolved, real_prefix));
    try std.testing.expect(std.mem.startsWith(u8, resolved, resolved_dest));
}

test "maintenance: launcher scan caps size, skips binary, rewrites with backups" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer clearHooks();

    const p = try makePrefix(&env.ctx, env.root, "prefix", &.{ "wine-a", "wine-b" }, "wine-a");
    const bin_dir = try std.fs.path.join(a, &.{ env.root, "bin" });
    try env.ctx.makeDir(bin_dir);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ bin_dir, "launcher" }), try std.fmt.allocPrint(a, "exec {s}/wine-b/bin/wine\n", .{p}), null);
    const big_text = try std.fmt.allocPrint(a, "{s}/wine-a/bin/wine\n", .{p});
    const big = try env.ctx.alloc.alloc(u8, big_text.len + LAUNCHER_MAX_BYTES + 1);
    @memset(big, '#');
    @memcpy(big[0..big_text.len], big_text);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ bin_dir, "hugebinary" }), big, null);
    const named = try buildsNamedByLaunchers(&env.ctx, p, &.{bin_dir});
    try std.testing.expectEqual(@as(usize, 1), named.len);
    try std.testing.expectEqualStrings("wine-b", named[0]);

    // rewrite + longer path untouched + backup
    const old = try std.fs.path.join(a, &.{ env.root, ".AffinityLinux" });
    const new = try std.fs.path.join(a, &.{ env.root, "Moved" });
    const script = try std.fs.path.join(a, &.{ bin_dir, "affinity.sh" });
    const original = try std.fmt.allocPrint(a, "#!/bin/sh\nPFX=\"{s}\"\nAPP=\"{s}/drive_c/Program Files\"\nALT=\"{s} 3.3\"\n", .{ old, old, old });
    try env.ctx.writeFile(script, original, 0o755);
    const changed = try repointLaunchers(&env.ctx, old, new, &.{bin_dir}, false);
    try std.testing.expectEqual(@as(usize, 1), changed.len);
    try std.testing.expect(std.mem.indexOf(u8, changed[0], "2 reference") != null);
    const text = try env.ctx.readFile(script, 1024 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, text, new) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, try std.fmt.allocPrint(a, "{s} 3.3", .{old})) != null);
    var backups: usize = 0;
    for (try listDirSorted(&env.ctx, bin_dir)) |nm| {
        if (std.mem.indexOf(u8, nm, ".before-move") != null) backups += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), backups);

    // dry run touches nothing
    const dry = try repointLaunchers(&env.ctx, new, try std.fs.path.join(a, &.{ env.root, "C" }), &.{bin_dir}, true);
    try std.testing.expect(dry.len == 1 and std.mem.indexOf(u8, dry[0], "would be updated") != null);
    try std.testing.expectEqualStrings(text, try env.ctx.readFile(script, 1024 * 1024));

    // binary skipped (fresh directory: no backup carrying the old path)
    const bin2 = try std.fs.path.join(a, &.{ env.root, "bin2" });
    try env.ctx.makeDir(bin2);
    const blob = try std.fs.path.join(a, &.{ bin2, "some-binary" });
    try env.ctx.writeFile(blob, try std.fmt.allocPrint(a, "\x00\x01\xff\xfe{s}\xc3\x28", .{old}), null);
    const found = try launchersNaming(&env.ctx, old, &.{bin2});
    try std.testing.expectEqual(@as(usize, 0), found.len);
}

test "maintenance: relocate rename and cross-filesystem copy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer clearHooks();

    // same-filesystem rename
    const p = try makePrefix(&env.ctx, env.root, "AffinityLinux", &.{ "wine-11.16" }, null);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ p, "drive_c", "windows", "notepad.exe" }), try repeatByte(a, 'x', 64), null);
    const link = try std.fs.path.join(a, &.{ p, "ElementalWarriorWine" });
    try std.Io.Dir.cwd().symLink(env.ctx.io, try std.fs.path.join(a, &.{ p, "wine-11.16" }), link, .{ .is_directory = true });
    const dest = try std.fs.path.join(a, &.{ env.root, "Managed", "Working" });
    const plan = try planRelocate(&env.ctx, p, dest, null);
    try std.testing.expect(plan.same_filesystem and plan.instant());
    try std.testing.expect(plan.size > 0);
    _ = try relocate(&env.ctx, plan, .{});
    try std.testing.expect(env.ctx.fileExists(try std.fs.path.join(a, &.{ dest, "drive_c", "windows", "notepad.exe" })));
    try std.testing.expect(!env.ctx.exists(p));
    try std.testing.expectEqualStrings("../drive_c", try env.ctx.readLink(try std.fs.path.join(a, &.{ dest, "dosdevices", "c:" })));
    const target = try env.ctx.readLink(try std.fs.path.join(a, &.{ dest, "ElementalWarriorWine" }));
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ dest, "wine-11.16" }), target);

    // cross-filesystem copy keeps original by default
    const p2 = try makePrefix(&env.ctx, env.root, "Work", &.{ "wine-a" }, "wine-a");
    const launchers = try launchersNaming(&env.ctx, p2, null);
    _ = launchers;
    const dest2 = try std.fs.path.join(a, &.{ env.root, "Other", "Work" });
    const cross = RelocatePlan{
        .source = p2,
        .dest = dest2,
        .same_filesystem = false,
        .size = du(&env.ctx, p2),
        .launchers = &.{},
    };
    const notes = try relocate(&env.ctx, cross, .{ .remove_source = false });
    try std.testing.expect(env.ctx.dirExists(p2));
    try std.testing.expect(env.ctx.dirExists(dest2));
    var saw_still = false;
    for (notes) |n| {
        if (std.mem.indexOf(u8, n, "is still there") != null) saw_still = true;
    }
    try std.testing.expect(saw_still);

    // remove_source true
    const dest3 = try std.fs.path.join(a, &.{ env.root, "Other", "Work3" });
    const cross3 = RelocatePlan{ .source = p2, .dest = dest3, .same_filesystem = false, .size = du(&env.ctx, p2), .launchers = &.{} };
    _ = try relocate(&env.ctx, cross3, .{ .remove_source = true });
    try std.testing.expect(!env.ctx.exists(p2));
    try std.testing.expect(env.ctx.dirExists(dest3));

    // symlinked source/destination refused
    const realp = try makePrefix(&env.ctx, env.root, "realp", &.{}, null);
    const symsrc = try std.fs.path.join(a, &.{ env.root, ".AffinityLinux" });
    try std.Io.Dir.cwd().symLink(env.ctx.io, realp, symsrc, .{ .is_directory = true });
    try std.testing.expectError(error.NotAPrefix, planRelocate(&env.ctx, symsrc, try std.fs.path.join(a, &.{ env.root, "MovedX" }), null));
    try std.testing.expectError(error.DestinationInUse, planRelocate(&env.ctx, realp, symsrc, null));
}
