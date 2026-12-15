//! Tests split out from src/manager/registry.zig.

const std = @import("std");
const testing = std.testing;
const mod = @import("registry.zig");

const ctx_mod = @import("ctx.zig");
const probe = @import("probe.zig");
const prefixstate = @import("prefixstate.zig");
const SCHEMA_VERSION = mod.SCHEMA_VERSION;
const ENV_BASE_DIR = mod.ENV_BASE_DIR;
const MANAGER_SUBDIR = mod.MANAGER_SUBDIR;
const configPath = mod.configPath;
const baseDir = mod.baseDir;
const baseDirIsConfigured = mod.baseDirIsConfigured;
const setBaseDir = mod.setBaseDir;
const managerDir = mod.managerDir;
const registryPath = mod.registryPath;
const validateName = mod.validateName;
const dirName = mod.dirName;
const slug = mod.slug;
const pathFor = mod.pathFor;
const Entry = mod.Entry;
const AddOptions = mod.AddOptions;
const Registry = mod.Registry;
const asidePath = mod.asidePath;
const renameAside = mod.renameAside;
const CollisionInfo = mod.CollisionInfo;
const describeCollision = mod.describeCollision;
const isProtected = mod.isProtected;
const config_path = mod.config_path;
const base_dir = mod.base_dir;
const base_dir_is_configured = mod.base_dir_is_configured;
const set_base_dir = mod.set_base_dir;
const manager_dir = mod.manager_dir;
const registry_path = mod.registry_path;
const validate_name = mod.validate_name;
const dir_name = mod.dir_name;
const path_for = mod.path_for;
const aside_path = mod.aside_path;
const rename_aside = mod.rename_aside;
const describe_collision = mod.describe_collision;
const is_protected = mod.is_protected;
const Ctx = ctx_mod.Ctx;

const TestEnv = struct {
    ctx: Ctx,
    root: []const u8,
};

fn makeTestEnv(arena: *std.heap.ArenaAllocator) !TestEnv {
    const alloc = arena.allocator();
    const io = std.testing.io;
    const stamp = std.Io.Timestamp.now(io, .awake);
    const token: i64 = @intCast(@mod(stamp.nanoseconds, 1_000_000_000_000));
    const root = try std.fmt.allocPrint(alloc, "/tmp/aol-manager-test-{d}-{d}", .{ std.os.linux.getpid(), token });
    const env_var = try std.fmt.allocPrintSentinel(alloc, "AFFINITY_MANAGER_HOME={s}", .{root}, 0);
    const env = try alloc.alloc([*:0]const u8, 1);
    env[0] = env_var.ptr;
    const ctx = Ctx{ .alloc = alloc, .io = io, .home = "/nonexistent-home", .environ = env };
    try ctx.makeDir(root);
    return .{ .ctx = ctx, .root = root };
}

test "registry: base dir follows the environment and config file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    try std.testing.expectEqualStrings(env.root, try baseDir(&env.ctx));
    try std.testing.expect(baseDirIsConfigured(&env.ctx));

    // No env override: defaults to ~/.AffinityLinuxManager until configured.
    const home = try std.fs.path.join(a, &.{ env.root, "home" });
    const plain = Ctx{ .alloc = a, .io = std.testing.io, .home = home, .environ = &.{} };
    try std.testing.expect(!baseDirIsConfigured(&plain));
    const default_base = try std.fs.path.join(a, &.{ home, ".AffinityLinuxManager" });
    try std.testing.expectEqualStrings(default_base, try baseDir(&plain));
    const cfg = try configPath(&plain);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ home, ".config", "AffinityLinuxManager", "base_dir" }), cfg);

    const chosen = try std.fs.path.join(a, &.{ env.root, "chosen" });
    const resolved = try setBaseDir(&plain, chosen);
    try std.testing.expectEqualStrings(chosen, resolved);
    try std.testing.expect(baseDirIsConfigured(&plain));
    try std.testing.expectEqualStrings(chosen, try baseDir(&plain));
    const saved = try plain.readFile(cfg, 4096);
    try std.testing.expectEqualStrings(chosen, std.mem.trim(u8, saved, " \t\r\n"));
}

test "registry: layout lives in the Manager subdir and slugs keep names distinct" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    try std.testing.expectEqualStrings(try std.fs.path.join(arena.allocator(), &.{ env.root, "Manager" }), try managerDir(&env.ctx));
    try std.testing.expectEqualStrings(try std.fs.path.join(arena.allocator(), &.{ env.root, "Manager", "prefixes.json" }), try registryPath(&env.ctx));
    try std.testing.expectEqualStrings(try std.fs.path.join(arena.allocator(), &.{ env.root, "Affinity_3.3" }), try pathFor(&env.ctx, "Affinity 3.3", null));
    try std.testing.expectEqualStrings("My_Test_Build", try dirName(arena.allocator(), "My Test  Build"));
    try std.testing.expect(!std.mem.eql(u8, try dirName(arena.allocator(), "Affinity 33"), try dirName(arena.allocator(), "Affinity33")));
    try std.testing.expectEqualStrings("prefix", try dirName(arena.allocator(), "   "));
}

test "registry: add and reload" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    const a = arena.allocator();
    var reg = try Registry.init(&env.ctx, null);
    defer reg.deinit();
    const p33 = try std.fs.path.join(a, &.{ env.root, "p33" });
    const e = try reg.add("Affinity 3.3", p33, .{});
    try std.testing.expectEqualStrings("new", e.state.?);
    try std.testing.expect(e.installer_file == null);

    var again = try Registry.init(&env.ctx, null);
    defer again.deinit();
    try std.testing.expect(again.byName("affinity 3.3") != null);
    try std.testing.expect(again.byName("Affinity 3.3").?.created.len > 0);
}

test "registry: duplicate names, slugs and shared paths are refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    const a = arena.allocator();
    var reg = try Registry.init(&env.ctx, null);
    defer reg.deinit();
    _ = try reg.add("live", try std.fs.path.join(a, &.{ env.root, "a" }), .{});
    try std.testing.expectError(error.DuplicateName, reg.add("LIVE", try std.fs.path.join(a, &.{ env.root, "b" }), .{}));

    _ = try reg.add("one", try std.fs.path.join(a, &.{ env.root, "shared" }), .{});
    try std.testing.expectError(error.PathInUse, reg.add("two", try std.fs.path.join(a, &.{ env.root, "shared" }), .{}));

    _ = try reg.add("Affinity 33", try std.fs.path.join(a, &.{ env.root, "p33" }), .{});
    try std.testing.expectError(error.DuplicateName, reg.add("Affinity_33", try std.fs.path.join(a, &.{ env.root, "p33b" }), .{}));

    try std.testing.expectError(error.NotFound, reg.setProtected("nope", true));
    try std.testing.expectError(error.NotFound, reg.repoint("nope", "/tmp/x"));
    try std.testing.expectError(error.NotFound, reg.rename("nope", "new"));
    try std.testing.expectError(error.NotFound, reg.forget("nope"));
}

test "registry: bad names are refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    var reg = try Registry.init(&env.ctx, null);
    defer reg.deinit();
    const bad_names = [_][]const u8{ "", "  ", "../escape", "has/slash", "-leading" };
    for (bad_names) |bad| {
        try std.testing.expectError(error.InvalidName, reg.add(bad, "/tmp/x", .{}));
    }
    var long_name: [65]u8 = undefined;
    @memset(&long_name, 'x');
    try std.testing.expectError(error.InvalidName, reg.add(&long_name, "/tmp/x", .{}));
}

test "registry: forget leaves the directory alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ env.root, "keepme" });
    try env.ctx.makeDir(path);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ path, "marker" }), "still here", null);
    var reg = try Registry.init(&env.ctx, null);
    defer reg.deinit();
    _ = try reg.add("gone", path, .{});
    const removed = try reg.forget("gone");
    try std.testing.expectEqualStrings("gone", removed.name);
    var again = try Registry.init(&env.ctx, null);
    defer again.deinit();
    try std.testing.expectEqual(@as(usize, 0), again.entries.items.len);
    try std.testing.expect(env.ctx.fileExists(try std.fs.path.join(a, &.{ path, "marker" })));
}

test "registry: corrupt registry falls back to backup; with no backup it starts empty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ env.root, "prefixes.json" });

    var r = try Registry.init(&env.ctx, path);
    defer r.deinit();
    _ = try r.add("Working", "/home/x/.AffinityLinux", .{});
    _ = try r.add("Test", "/home/x/.Test", .{});
    try env.ctx.writeFile(path, "{ this is not json", null);
    var again = try Registry.init(&env.ctx, path);
    defer again.deinit();
    try std.testing.expect(again.recovered_from_backup);
    try std.testing.expectEqual(@as(usize, 1), again.entries.items.len);
    try std.testing.expectEqualStrings("Working", again.entries.items[0].name);

    const path2 = try std.fs.path.join(a, &.{ env.root, "prefixes2.json" });
    try env.ctx.writeFile(path2, "{ nope", null);
    var empty = try Registry.init(&env.ctx, path2);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.entries.items.len);
    try std.testing.expect(!empty.recovered_from_backup);
}

test "registry: save keeps one previous copy and leaves no tmp" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ env.root, "prefixes.json" });
    var r = try Registry.init(&env.ctx, path);
    defer r.deinit();
    const names = [_][]const u8{ "P0", "P1", "P2" };
    for (names, 0..) |nm, i| {
        r.entries.clearRetainingCapacity();
        try r.entries.append(a, .{
            .name = nm,
            .path = try std.fmt.allocPrint(a, "/p{d}", .{i}),
        });
        try r.save();
    }
    try std.testing.expect(!env.ctx.exists(try std.fs.path.join(a, &.{ env.root, "prefixes.json.tmp" })));
    const bak_path = try std.fs.path.join(a, &.{ env.root, "prefixes.json.bak" });
    var bak = try Registry.init(&env.ctx, bak_path);
    defer bak.deinit();
    try std.testing.expectEqual(@as(usize, 1), bak.entries.items.len);
    try std.testing.expectEqualStrings("P1", bak.entries.items[0].name);
    try std.testing.expectEqual(@as(usize, 1), r.entries.items.len);
    try std.testing.expectEqualStrings("P2", r.entries.items[0].name);
}

test "registry: protection round trips through disk" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    const a = arena.allocator();
    var reg = try Registry.init(&env.ctx, null);
    defer reg.deinit();
    _ = try reg.add("keepme", try std.fs.path.join(a, &.{ env.root, "keepme" }), .{});
    try std.testing.expect(!isProtected(reg.byName("keepme").?));
    _ = try reg.setProtected("keepme", true);
    var again = try Registry.init(&env.ctx, null);
    defer again.deinit();
    try std.testing.expect(isProtected(again.byName("keepme").?));
    _ = try again.setProtected("keepme", false);
    var third = try Registry.init(&env.ctx, null);
    defer third.deinit();
    try std.testing.expect(!isProtected(third.byName("keepme").?));
}

test "registry: names, paths, carry and repoint persist" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    const a = arena.allocator();
    var reg = try Registry.init(&env.ctx, null);
    defer reg.deinit();
    const p1 = try std.fs.path.join(a, &.{ env.root, "p1" });
    const p2 = try std.fs.path.join(a, &.{ env.root, "p2" });
    _ = try reg.add("Alpha", p1, .{ .notes = "note", .installer_file = "/tmp/setup.exe" });
    try std.testing.expect((try reg.byPath(p1)).? == reg.byName("alpha").?);

    _ = try reg.setCarry("Alpha", "/tmp/source-prefix");
    var reloaded = try Registry.init(&env.ctx, null);
    defer reloaded.deinit();
    try std.testing.expectEqualStrings("/tmp/source-prefix", reloaded.byName("Alpha").?.carry_from.?);
    try std.testing.expectEqualStrings("note", reloaded.byName("Alpha").?.notes);
    try std.testing.expectEqualStrings("/tmp/setup.exe", reloaded.byName("Alpha").?.installer_file.?);

    _ = try reloaded.setCarry("Alpha", null);
    _ = try reloaded.rename("Alpha", "Beta");
    const moved = try reloaded.repoint("Beta", p2);
    try std.testing.expectEqualStrings(p2, moved.path);
    try std.testing.expect(moved.moved != null);
    try std.testing.expect(reloaded.byName("Beta").?.carry_from == null);

    _ = try reloaded.add("Gamma", p1, .{});
    try std.testing.expectError(error.PathInUse, reloaded.repoint("Gamma", p2));
}

test "registry: operation state is written before work and cleared after" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ env.root, "prefixes.json" });
    var r = try Registry.init(&env.ctx, path);
    defer r.deinit();
    _ = try r.add("Working", try std.fs.path.join(a, &.{ env.root, "Working" }), .{});
    _ = try r.setWorking("Working", "Install Affinity", 4096);

    var again = try Registry.init(&env.ctx, path);
    defer again.deinit();
    const row = again.byName("Working").?;
    try std.testing.expectEqualStrings("working", row.state.?);
    try std.testing.expectEqualStrings("Install Affinity", row.operation.?);
    try std.testing.expectEqual(@as(?i64, 4096), row.log_offset);
    try std.testing.expect(row.operation_started != null);

    _ = try again.clearState("Working", false);
    var cleared = try Registry.init(&env.ctx, path);
    defer cleared.deinit();
    const crow = cleared.byName("Working").?;
    try std.testing.expect(crow.state == null);
    try std.testing.expect(crow.operation == null);
    try std.testing.expect(crow.operation_started == null);
    try std.testing.expect(crow.log_offset == null);
}

test "registry: recovery marks interrupted operations incomplete and keeps details" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ env.root, "prefixes.json" });
    var r = try Registry.init(&env.ctx, path);
    defer r.deinit();
    _ = try r.add("Working", try std.fs.path.join(a, &.{ env.root, "Working" }), .{});
    // quietly check recovery when nothing is interrupted
    const none = try r.recover();
    try std.testing.expectEqual(@as(usize, 0), none.len);
    _ = try r.setWorking("Working", "One-Click Full Setup", 8192);

    var restarted = try Registry.init(&env.ctx, path);
    defer restarted.deinit();
    const changed = try restarted.recover();
    try std.testing.expectEqual(@as(usize, 1), changed.len);
    try std.testing.expectEqualStrings("Working", changed[0].name);
    const row = restarted.byName("Working").?;
    try std.testing.expectEqualStrings("incomplete", row.state.?);
    try std.testing.expectEqualStrings("One-Click Full Setup", row.operation.?);
    try std.testing.expectEqual(@as(?i64, 8192), row.log_offset);

    var persisted = try Registry.init(&env.ctx, path);
    defer persisted.deinit();
    try std.testing.expectEqualStrings("incomplete", persisted.byName("Working").?.state.?);
}

test "registry: state survives a corrupt registry via the backup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ env.root, "prefixes.json" });
    var r = try Registry.init(&env.ctx, path);
    defer r.deinit();
    _ = try r.add("Working", try std.fs.path.join(a, &.{ env.root, "Working" }), .{});
    _ = try r.setWorking("Working", "Install Affinity", null); // writes; .bak holds the new row
    _ = try r.clearState("Working", false); // .bak now holds the working row
    try env.ctx.writeFile(path, "{ corrupt", null);
    var recovered = try Registry.init(&env.ctx, path);
    defer recovered.deinit();
    try std.testing.expect(recovered.recovered_from_backup);
    try std.testing.expectEqualStrings("working", recovered.byName("Working").?.state.?);
    const changed = try recovered.recover();
    try std.testing.expectEqual(@as(usize, 1), changed.len);
    try std.testing.expectEqualStrings("incomplete", changed[0].state.?);
}

test "registry: suggested names are dated, numbered and skip unregistered dirs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    const a = arena.allocator();
    const ctx_mod_local = ctx_mod;
    const day = ctx_mod_local.epochFromFields(2026, 9, 15, 0, 0, 0);
    var reg = try Registry.init(&env.ctx, null);
    defer reg.deinit();
    const first = try reg.suggestName(day, null);
    try std.testing.expectEqualStrings("AffinityLinux 2026-09-15 01", first);
    _ = try reg.add(first, try reg.suggestPath(first), .{});
    const second = try reg.suggestName(day, null);
    try std.testing.expectEqualStrings("AffinityLinux 2026-09-15 02", second);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ env.root, "Affinity_3.3" }), try reg.suggestPath("Affinity 3.3"));

    // A directory nobody registered still blocks the name.
    const env2 = try makeTestEnv(&arena);
    defer _ = env2.ctx.removeTree(env2.root);
    try env2.ctx.makeDir(try std.fs.path.join(a, &.{ env2.root, "AffinityLinux_2026-09-15_01" }));
    var reg2 = try Registry.init(&env2.ctx, null);
    defer reg2.deinit();
    try std.testing.expectEqualStrings("AffinityLinux 2026-09-15 02", try reg2.suggestName(day, null));
}

test "registry: aside path and rename aside never delete" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ env.root, "Busy" });
    try env.ctx.makeDir(path);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ path, "payload" }), "irreplaceable", null);
    const moved = try renameAside(&env.ctx, path);
    try std.testing.expect(!env.ctx.exists(path));
    try std.testing.expect(env.ctx.exists(moved));
    try std.testing.expectEqualStrings("irreplaceable", try env.ctx.readFile(try std.fs.path.join(a, &.{ moved, "payload" }), 1024));
    try std.testing.expect(std.mem.startsWith(u8, std.fs.path.basename(moved), "Busy.old-"));

    try env.ctx.makeDir(path);
    const second = try asidePath(&env.ctx, path);
    try std.testing.expect(!std.mem.eql(u8, moved, second));
}

test "registry: describe collision reports an empty directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ env.root, "Empty" });
    try env.ctx.makeDir(path);
    const info = try describeCollision(&env.ctx, path);
    try std.testing.expect(info.exists);
    try std.testing.expect(info.empty);
    try std.testing.expectEqual(@as(usize, 0), info.entry_count);
    const missing = try describeCollision(&env.ctx, try std.fs.path.join(a, &.{ env.root, "missing" }));
    try std.testing.expect(!missing.exists);
}
