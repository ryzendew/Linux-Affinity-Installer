//! Tests split out from src/manager/prefsseed.zig.

const std = @import("std");
const testing = std.testing;
const mod = @import("prefsseed.zig");

const ctx_mod = @import("ctx.zig");
const maintenance = @import("maintenance.zig");
const FILL = mod.FILL;
const REPLACE = mod.REPLACE;
const Mode = mod.Mode;
const APPDATA_TAIL = mod.APPDATA_TAIL;
const CONFIG = mod.CONFIG;
const VOLATILE = mod.VOLATILE;
const UNKNOWN = mod.UNKNOWN;
const CONFIG_NAMES = mod.CONFIG_NAMES;
const VOLATILE_NAMES = mod.VOLATILE_NAMES;
const VOLATILE_SUFFIXES = mod.VOLATILE_SUFFIXES;
const COMMON_CONFIG_NAMES = mod.COMMON_CONFIG_NAMES;
const COMMON_VOLATILE_NAMES = mod.COMMON_VOLATILE_NAMES;
const PROFILE_CONFIG_NAMES = mod.PROFILE_CONFIG_NAMES;
const NOT_A_PERSON = mod.NOT_A_PERSON;
const kindOfCommon = mod.kindOfCommon;
const kindOf = mod.kindOf;
const kind_of = mod.kind_of;
const kind_of_common = mod.kind_of_common;
const Measure = mod.Measure;
const measure = mod.measure;
const _measure = mod._measure;
const LeftBehind = mod.LeftBehind;
const DriveCount = mod.DriveCount;
const Settings = mod.Settings;
const settingsIn = mod.settingsIn;
const settings_in = mod.settings_in;
const sources = mod.sources;
const resolveSource = mod.resolveSource;
const resolve_source = mod.resolve_source;
const loginUser = mod.loginUser;
const destinationFor = mod.destinationFor;
const destination_for = mod.destination_for;
const getAffinityV3UserDataDir = mod.getAffinityV3UserDataDir;
const get_affinity_v3_user_data_dir = mod.get_affinity_v3_user_data_dir;
const SeedResult = mod.SeedResult;
const plan = mod.plan;
const asideOf = mod.asideOf;
const aside_of = mod.aside_of;
const seed = mod.seed;
const PrefixNotReady = mod.PrefixNotReady;
const DriveLetter = mod.DriveLetter;
const driveLetters = mod.driveLetters;
const drive_letters = mod.drive_letters;
const prefixOf = mod.prefixOf;
const prefix_of = mod.prefix_of;
const isInitialised = mod.isInitialised;
const is_initialised = mod.is_initialised;
const importDriveLetters = mod.importDriveLetters;
const import_drive_letters = mod.import_drive_letters;
const Ctx = ctx_mod.Ctx;

const TestEnv = struct {
    ctx: Ctx,
    root: []const u8,
};

fn makeTestEnv(arena: *std.heap.ArenaAllocator, env_override: []const [*:0]const u8) !TestEnv {
    const alloc = arena.allocator();
    const io = std.testing.io;
    const stamp = std.Io.Timestamp.now(io, .awake);
    const token: i64 = @intCast(@mod(stamp.nanoseconds, 1_000_000_000_000));
    const root = try std.fmt.allocPrint(alloc, "/tmp/aol-prefsseed-test-{d}-{d}", .{ std.os.linux.getpid(), token });
    const ctx = Ctx{ .alloc = alloc, .io = io, .home = root, .environ = env_override };
    try ctx.makeDir(root);
    return .{ .ctx = ctx, .root = root };
}

fn makePrefix(ctx: *const Ctx, root: []const u8, name: []const u8) ![]const u8 {
    const p = try std.fs.path.join(ctx.alloc, &.{ root, name });
    try ctx.makeDir(try std.fs.path.join(ctx.alloc, &.{ p, "drive_c", "windows" }));
    try ctx.makeDir(try std.fs.path.join(ctx.alloc, &.{ p, "dosdevices" }));
    try std.Io.Dir.cwd().symLink(ctx.io, "../drive_c", try std.fs.path.join(ctx.alloc, &.{ p, "dosdevices", "c:" }), .{ .is_directory = true });
    try ctx.writeFile(try std.fs.path.join(ctx.alloc, &.{ p, "system.reg" }), "WINE REGISTRY\n", null);
    return p;
}

fn makeSettings(ctx: *const Ctx, prefix: []const u8, user: []const u8, version: []const u8, recents: bool) ![]const u8 {
    const s = try std.fs.path.join(ctx.alloc, &.{ prefix, "drive_c", "users", user, "AppData", "Roaming", "Affinity", "Affinity", version, "Settings" });
    try ctx.makeDir(s);
    try ctx.writeFile(try std.fs.path.join(ctx.alloc, &.{ s, "preferences.dat" }), "mine", null);
    try ctx.makeDir(try std.fs.path.join(ctx.alloc, &.{ s, "shortcuts" }));
    try ctx.writeFile(try std.fs.path.join(ctx.alloc, &.{ s, "shortcuts", "keys.xml" }), "<keys/>", null);
    if (recents) try ctx.writeFile(try std.fs.path.join(ctx.alloc, &.{ s, "RecentFiles.xml" }), "<recent>the year of work</recent>", null);
    return s;
}

test "prefsseed: kindOf classifies config, volatile and unknown" {
    try std.testing.expectEqualStrings(CONFIG, kindOf("Workspaces"));
    try std.testing.expectEqualStrings(CONFIG, kindOf("mcp.json"));
    try std.testing.expectEqualStrings(CONFIG, kindOf("preferences.dat"));
    try std.testing.expectEqualStrings(VOLATILE, kindOf("autosave"));
    try std.testing.expectEqualStrings(VOLATILE, kindOf("EBWebView"));
    try std.testing.expectEqualStrings(VOLATILE, kindOf("Log.txt"));
    try std.testing.expectEqualStrings(VOLATILE, kindOf("cs.log"));
    try std.testing.expectEqualStrings(VOLATILE, kindOf("temp-critical"));
    try std.testing.expectEqualStrings(UNKNOWN, kindOf("sess.db"));
    try std.testing.expectEqualStrings(UNKNOWN, kindOf("lessons.json"));
    try std.testing.expectEqualStrings(CONFIG, kindOfCommon("modelcache"));
    try std.testing.expectEqualStrings(VOLATILE, kindOfCommon("sp.db"));
    try std.testing.expectEqualStrings(VOLATILE, kindOfCommon("cs.json"));
    try std.testing.expectEqualStrings(UNKNOWN, kindOfCommon("other"));
}

test "prefsseed: settings_in finds a version folder whatever the user is called" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena, &.{});
    defer _ = env.ctx.removeTree(env.root);
    const prefix = try makePrefix(&env.ctx, env.root, "Old");
    _ = try makeSettings(&env.ctx, prefix, "someone-else", "3.0", true);

    const found = try settingsIn(&env.ctx, prefix);
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("3.0", found[0].version);
    try std.testing.expectEqual(@as(usize, 3), found[0].files);
    try std.testing.expect(found[0].hasRecents(&env.ctx));

    // resolveSource accepts prefix, version dir, or Settings itself
    const settings_path = found[0].path;
    try std.testing.expectEqualStrings(settings_path, (try resolveSource(&env.ctx, prefix)).?.path);
    try std.testing.expectEqualStrings(settings_path, (try resolveSource(&env.ctx, std.fs.path.dirname(settings_path).?)).?.path);
    try std.testing.expectEqualStrings(settings_path, (try resolveSource(&env.ctx, settings_path)).?.path);

    // sources excludes the destination prefix
    const other = try makePrefix(&env.ctx, env.root, "New");
    _ = try makeSettings(&env.ctx, other, "joshua", "3.0", false);
    const offered = try sources(&env.ctx, &.{ prefix, other }, other);
    try std.testing.expectEqual(@as(usize, 1), offered.len);
    try std.testing.expectEqualStrings(prefix, offered[0].prefix);
    const empty = try std.fs.path.join(a, &.{ env.root, "empty" });
    try env.ctx.makeDir(empty);
    try std.testing.expect((try resolveSource(&env.ctx, empty)) == null);
}

test "prefsseed: seed FILL only adds missing files and keeps existing content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena, &.{});
    defer _ = env.ctx.removeTree(env.root);
    const old = try makePrefix(&env.ctx, env.root, "Old");
    const new = try makePrefix(&env.ctx, env.root, "New");
    const old_s = try makeSettings(&env.ctx, old, "joshua", "3.0", true);
    const new_s = try makeSettings(&env.ctx, new, "joshua", "3.0", true);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ new_s, "preferences.dat" }), "theirs", null);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ new_s, "RecentFiles.xml" }), "<recent>their own</recent>", null);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ old_s, "extra.dat" }), "only in the source", null);

    const source = (try settingsIn(&env.ctx, old))[0];
    const new_found = try settingsIn(&env.ctx, new);
    try std.testing.expectEqual(@as(usize, 1), new_found.len);
    const theirs = new_found[0];
    const result = try seed(&env.ctx, source, theirs.path, FILL);
    try std.testing.expectEqualStrings("theirs", try env.ctx.readFile(try std.fs.path.join(a, &.{ new_s, "preferences.dat" }), 1024));
    try std.testing.expectEqualStrings("<recent>their own</recent>", try env.ctx.readFile(try std.fs.path.join(a, &.{ new_s, "RecentFiles.xml" }), 1024));
    try std.testing.expectEqualStrings("only in the source", try env.ctx.readFile(try std.fs.path.join(a, &.{ new_s, "extra.dat" }), 1024));
    try std.testing.expect(result.saved_aside == null);
    var kept_prefs = false;
    for (result.kept) |k| {
        if (std.mem.eql(u8, k, "preferences.dat")) kept_prefs = true;
    }
    try std.testing.expect(kept_prefs);
}

test "prefsseed: REPLACE saves aside, carries extras/common/profile and skips volatile" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena, &.{});
    defer _ = env.ctx.removeTree(env.root);
    const old = try makePrefix(&env.ctx, env.root, "Old");
    const new = try makePrefix(&env.ctx, env.root, "New");
    const old_s = try makeSettings(&env.ctx, old, "joshua", "3.0", true);
    const new_s = try makeSettings(&env.ctx, new, "joshua", "3.0", false);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ new_s, "preferences.dat" }), "stock", null);
    const version = std.fs.path.dirname(old_s).?;
    try env.ctx.makeDir(try std.fs.path.join(a, &.{ version, "Workspaces" }));
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ version, "Workspaces", "mine.xml" }), "my layout", null);
    try env.ctx.makeDir(try std.fs.path.join(a, &.{ version, "autosave" }));
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ version, "autosave", "big" }), "crash", null);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ version, "pid" }), "123", null);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ version, "cs.log" }), "log", null);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ version, "sess.db" }), "session", null);

    // Common/<version>
    const common = try std.fs.path.join(a, &.{ old, "drive_c", "users", "joshua", "AppData", "Roaming", "Affinity", "Common", "3.0" });
    try env.ctx.makeDir(try std.fs.path.join(a, &.{ common, "user" }));
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ common, "user", "fills.propcol" }), "theirs", null);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ common, "sp.db" }), "events", null);

    // Favorites symlink preserved
    const profile = try std.fs.path.join(a, &.{ old, "drive_c", "users", "joshua" });
    const client = try std.fs.path.join(a, &.{ env.root, "work", "Client A" });
    try env.ctx.makeDir(client);
    try env.ctx.makeDir(try std.fs.path.join(a, &.{ profile, "Favorites" }));
    try std.Io.Dir.cwd().symLink(env.ctx.io, client, try std.fs.path.join(a, &.{ profile, "Favorites", "Client A" }), .{ .is_directory = true });

    const source = (try settingsIn(&env.ctx, old))[0];
    // plan does not write and names added/replaced/extras
    const planned = try plan(&env.ctx, source, new_s);
    var saw_added = false;
    for (planned.added) |p| {
        if (std.mem.eql(u8, p, "RecentFiles.xml")) saw_added = true;
    }
    try std.testing.expect(saw_added);
    var saw_extra_ws = false;
    for (planned.extras) |e| {
        if (std.mem.eql(u8, e, "Workspaces")) saw_extra_ws = true;
    }
    try std.testing.expect(saw_extra_ws);
    const result = try seed(&env.ctx, source, new_s, REPLACE);
    try std.testing.expect(result.saved_aside != null);
    try std.testing.expect(env.ctx.dirExists(result.saved_aside.?));
    try std.testing.expectEqualStrings("mine", try env.ctx.readFile(try std.fs.path.join(a, &.{ new_s, "preferences.dat" }), 1024));
    try std.testing.expect(env.ctx.fileExists(try std.fs.path.join(a, &.{ new_s, "RecentFiles.xml" })));
    const new_version = std.fs.path.dirname(new_s).?;
    try std.testing.expectEqualStrings("my layout", try env.ctx.readFile(try std.fs.path.join(a, &.{ new_version, "Workspaces", "mine.xml" }), 1024));
    // volatile and unrecognised siblings are not carried
    try std.testing.expect(!env.ctx.exists(try std.fs.path.join(a, &.{ new_version, "autosave" })));
    try std.testing.expect(!env.ctx.exists(try std.fs.path.join(a, &.{ new_version, "pid" })));
    try std.testing.expect(!env.ctx.exists(try std.fs.path.join(a, &.{ new_version, "cs.log" })));
    try std.testing.expect(!env.ctx.exists(try std.fs.path.join(a, &.{ new_version, "sess.db" })));
    // common config carried, volatile not
    const new_common = try std.fs.path.join(a, &.{ new, "drive_c", "users", "joshua", "AppData", "Roaming", "Affinity", "Common", "3.0" });
    try std.testing.expectEqualStrings("theirs", try env.ctx.readFile(try std.fs.path.join(a, &.{ new_common, "user", "fills.propcol" }), 1024));
    try std.testing.expect(!env.ctx.exists(try std.fs.path.join(a, &.{ new_common, "sp.db" })));
    // profile Favorites symlink carried
    const new_profile = try std.fs.path.join(a, &.{ new, "drive_c", "users", "joshua" });
    const fav = try std.fs.path.join(a, &.{ new_profile, "Favorites", "Client A" });
    try std.testing.expect(env.ctx.isSymlink(fav));
    try std.testing.expectEqualStrings(client, try env.ctx.readLink(fav));
    // extras list labels
    var has_ws = false;
    var has_common = false;
    var has_fav = false;
    for (result.extras) |e| {
        if (std.mem.eql(u8, e, "Workspaces")) has_ws = true;
        if (std.mem.eql(u8, e, "Common/user")) has_common = true;
        if (std.mem.eql(u8, e, "Favorites")) has_fav = true;
    }
    try std.testing.expect(has_ws and has_common and has_fav);

    // FILL keeps destination workspaces/common
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ new_version, "Workspaces", "mine.xml" }), "mine", null);
    const filled = try seed(&env.ctx, source, new_s, FILL);
    try std.testing.expectEqualStrings("mine", try env.ctx.readFile(try std.fs.path.join(a, &.{ new_version, "Workspaces", "mine.xml" }), 1024));
    var has_kept_extras = false;
    for (filled.kept) |k| {
        if (std.mem.eql(u8, k, "../Workspaces")) has_kept_extras = true;
    }
    try std.testing.expect(has_kept_extras);
}

test "prefsseed: destination_for prefers login user and skips placeholder accounts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env_vars = [_][*:0]const u8{"USER=joshua"};
    const env = try makeTestEnv(&arena, &env_vars);
    defer _ = env.ctx.removeTree(env.root);
    const new = try makePrefix(&env.ctx, env.root, "New");
    for ([_][]const u8{ "Default", "Public", "alice", "joshua" }) |name| {
        try env.ctx.makeDir(try std.fs.path.join(a, &.{ new, "drive_c", "users", name }));
    }
    const dest = try destinationFor(&env.ctx, new, null);
    try std.testing.expect(std.mem.indexOf(u8, dest, "/joshua/") != null);
    try std.testing.expectEqualStrings("3.0", std.fs.path.basename(std.fs.path.dirname(dest).?));
    try std.testing.expect(!env.ctx.exists(dest));

    const env2_vars = [_][*:0]const u8{"USER=nobody-here"};
    const env2 = try makeTestEnv(&arena, &env2_vars);
    defer _ = env2.ctx.removeTree(env2.root);
    const new2 = try makePrefix(&env2.ctx, env2.root, "New");
    for ([_][]const u8{ "Default", "Default User", "Public", "All Users", "zoe" }) |name| {
        try env2.ctx.makeDir(try std.fs.path.join(a, &.{ new2, "drive_c", "users", name }));
    }
    const dest2 = try destinationFor(&env2.ctx, new2, null);
    try std.testing.expect(std.mem.indexOf(u8, dest2, "/zoe/") != null);

    // existing settings and version preference
    const s = try makeSettings(&env2.ctx, new2, "zoe", "2.0", false);
    try std.testing.expectEqualStrings(s, try destinationFor(&env2.ctx, new2, null));
    try std.testing.expectEqualStrings(s, try destinationFor(&env2.ctx, new2, "2.0"));
}

test "prefsseed: drive letters only include user designations and import never overwrites" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena, &.{});
    defer _ = env.ctx.removeTree(env.root);
    const old = try makePrefix(&env.ctx, env.root, "Old");
    const work = try std.fs.path.join(a, &.{ env.root, "work" });
    try env.ctx.makeDir(work);
    const dd = try std.fs.path.join(a, &.{ old, "dosdevices" });
    try std.Io.Dir.cwd().symLink(env.ctx.io, "/", try std.fs.path.join(a, &.{ dd, "z:" }), .{ .is_directory = true });
    try std.Io.Dir.cwd().symLink(env.ctx.io, "/dev/sda1", try std.fs.path.join(a, &.{ dd, "d::" }), .{ .is_directory = false });
    try std.Io.Dir.cwd().symLink(env.ctx.io, "/dev/ttyS0", try std.fs.path.join(a, &.{ dd, "com1" }), .{ .is_directory = false });
    try std.Io.Dir.cwd().symLink(env.ctx.io, work, try std.fs.path.join(a, &.{ dd, "w:" }), .{ .is_directory = true });
    try std.Io.Dir.cwd().symLink(env.ctx.io, "/run/media/nobody/NIKON", try std.fs.path.join(a, &.{ dd, "k:" }), .{ .is_directory = true });
    try std.Io.Dir.cwd().symLink(env.ctx.io, "../drive_c/stuff", try std.fs.path.join(a, &.{ dd, "e:" }), .{ .is_directory = true });

    const found = try driveLetters(&env.ctx, old);
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqualStrings("k", found[0].letter);
    try std.testing.expect(!found[0].available(&env.ctx));
    try std.testing.expectEqualStrings("w", found[1].letter);
    try std.testing.expectEqualStrings(work, found[1].target);
    try std.testing.expect(found[1].available(&env.ctx));
    try std.testing.expectEqualStrings("W:", try found[1].label(a));

    // fresh prefix without dosdevices/c: refuses and creates nothing
    const fresh = try std.fs.path.join(a, &.{ env.root, "Fresh" });
    try env.ctx.makeDir(try std.fs.path.join(a, &.{ fresh, "drive_c", "users", "joshua" }));
    try std.testing.expectError(error.PrefixNotReady, importDriveLetters(&env.ctx, fresh, &.{.{
        .letter = "w",
        .target = work,
    }}));
    try std.testing.expect(!env.ctx.exists(try std.fs.path.join(a, &.{ fresh, "dosdevices" })));

    // initialised destination gets W:, existing letters stay, repeat harmless
    const new = try makePrefix(&env.ctx, env.root, "New");
    const notes = try importDriveLetters(&env.ctx, new, &.{.{ .letter = "w", .target = work }});
    try std.testing.expect(std.mem.indexOf(u8, notes[0], "W: ->") != null);
    try std.testing.expectEqualStrings(work, try env.ctx.readLink(try std.fs.path.join(a, &.{ new, "dosdevices", "w:" })));
    const notes2 = try importDriveLetters(&env.ctx, new, &.{.{ .letter = "w", .target = work }});
    try std.testing.expect(std.mem.indexOf(u8, notes2[0], "already") != null);
    const notes3 = try importDriveLetters(&env.ctx, new, &.{.{ .letter = "c", .target = "/tmp" }, .{ .letter = "z", .target = "/tmp" }});
    try std.testing.expect(std.mem.indexOf(u8, notes3[0], "belongs to Wine") != null);
    try std.testing.expectEqualStrings("../drive_c", try env.ctx.readLink(try std.fs.path.join(a, &.{ new, "dosdevices", "c:" })));

    // existing letter mapped elsewhere left alone
    const other_target = try std.fs.path.join(a, &.{ env.root, "elsewhere" });
    try env.ctx.makeDir(other_target);
    const notes4 = try importDriveLetters(&env.ctx, new, &.{.{ .letter = "w", .target = other_target }});
    try std.testing.expect(std.mem.indexOf(u8, notes4[0], "left alone") != null);
    try std.testing.expectEqualStrings(work, try env.ctx.readLink(try std.fs.path.join(a, &.{ new, "dosdevices", "w:" })));

    // prefix_of walks up to the dosdevices holder; copied-out settings -> null
    const s = try makeSettings(&env.ctx, new, "joshua", "3.0", false);
    try std.testing.expectEqualStrings(try maintenance.resolvePath(&env.ctx, new), prefixOf(&env.ctx, s).?);
    const loose = try std.fs.path.join(a, &.{ env.root, "backup-disk", "Settings" });
    try env.ctx.makeDir(loose);
    try std.testing.expect(prefixOf(&env.ctx, loose) == null);

    // recents by drive
    const s2 = try makeSettings(&env.ctx, old, "joshua", "3.0", true);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ s2, "RecentFiles.xml" }),
        "<r><f path=\"W:\\Clients\\a.af\"/><f path=\"W:\\b.af\"/><f path=\"Z:\\home\\c.af\"/><f path=\"http://x.y/z\"/></r>", null);
    const counts = try (try settingsIn(&env.ctx, old))[0].recentsByDrive(&env.ctx);
    try std.testing.expectEqual(@as(usize, 2), counts.len);
    try std.testing.expectEqual(@as(u8, 'W'), counts[0].letter);
    try std.testing.expectEqual(@as(usize, 2), counts[0].count);
    try std.testing.expectEqual(@as(u8, 'Z'), counts[1].letter);
    try std.testing.expectEqual(@as(usize, 1), counts[1].count);
}

test "prefsseed: aside_of finds the most recent before-copy directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena, &.{});
    defer _ = env.ctx.removeTree(env.root);
    const new = try makePrefix(&env.ctx, env.root, "New");
    const dest = try makeSettings(&env.ctx, new, "joshua", "3.0", false);
    try env.ctx.makeDir(try std.fmt.allocPrint(a, "{s}.before-copy-20260101-000000", .{dest}));
    try env.ctx.makeDir(try std.fmt.allocPrint(a, "{s}.before-copy-20260202-000000", .{dest}));
    const found = asideOf(&env.ctx, dest).?;
    try std.testing.expect(std.mem.endsWith(u8, found, "20260202-000000"));
    const dest2 = try makeSettings(&env.ctx, new, "joshua", "3.3", false);
    try std.testing.expect(asideOf(&env.ctx, dest2) == null);
}
