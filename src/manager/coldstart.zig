//! What the manager should offer the first time it is opened (port of
//! coldstart.py): MANAGED (registry has entries), ADOPTABLE (an unmanaged
//! Affinity install exists), or FRESH (nothing yet). The decision lives here
//! rather than in the dialog because it is the part worth testing.

const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;
const discover = @import("discover.zig");
const maintenance = @import("maintenance.zig");
const probe = @import("probe.zig");
const registry = @import("registry.zig");
const settings = @import("settings.zig");

pub const MANAGED = "managed";
pub const ADOPTABLE = "adoptable";
pub const FRESH = "fresh";
pub const FIRST_RUN_DONE = "first_run_done";

pub const Situation = struct {
    state: []const u8,
    installs: []discover.Installation = &.{},
    base: []const u8 = "",
    base_configured: bool = false,

    pub fn asksAnything(self: *const Situation) bool {
        return !std.mem.eql(u8, self.state, MANAGED);
    }
};

/// Decide which of the three this is. The search only happens when the list
/// is empty and the offer was never made before.
pub fn look(ctx: *const Ctx, reg_in: ?*registry.Registry, search: bool) !Situation {
    var owned: registry.Registry = undefined;
    var have_owned = false;
    const reg: *registry.Registry = if (reg_in) |r| r else blk: {
        owned = try registry.Registry.init(ctx, null);
        have_owned = true;
        break :blk &owned;
    };
    defer if (have_owned) owned.deinit();

    const base = try registry.baseDir(ctx);
    const configured = registry.baseDirIsConfigured(ctx);
    if (reg.entries.items.len > 0) return .{ .state = MANAGED, .base = base, .base_configured = configured };
    if (settings.getBool(ctx, FIRST_RUN_DONE) orelse false) {
        return .{ .state = MANAGED, .base = base, .base_configured = configured };
    }
    const found = if (search) try discover.findInstallations(ctx, &.{}) else &[_]discover.Installation{};
    var adoptable: std.ArrayList(discover.Installation) = .empty;
    for (found) |i| {
        if (i.managed_as != null) continue;
        if (!i.has_affinity) continue;
        try adoptable.append(ctx.alloc, i);
    }
    if (adoptable.items.len > 0) {
        return .{ .state = ADOPTABLE, .installs = adoptable.items, .base = base, .base_configured = configured };
    }
    return .{ .state = FRESH, .installs = &.{}, .base = base, .base_configured = configured };
}

/// Fast startup probe: only the install locations named outright
/// (`~/.AffinityLinux` and the saved `install_location`) — never a walk of
/// the whole home directory, /mnt and /opt. Full discovery stays behind the
/// explicit Find Installs action.
pub fn lookQuick(ctx: *const Ctx, reg_in: ?*registry.Registry) !Situation {
    var owned: registry.Registry = undefined;
    var have_owned = false;
    const reg: *registry.Registry = if (reg_in) |r| r else blk: {
        owned = try registry.Registry.init(ctx, null);
        have_owned = true;
        break :blk &owned;
    };
    defer if (have_owned) owned.deinit();

    const base = try registry.baseDir(ctx);
    const configured = registry.baseDirIsConfigured(ctx);
    if (reg.entries.items.len > 0) return .{ .state = MANAGED, .base = base, .base_configured = configured };
    if (settings.getBool(ctx, FIRST_RUN_DONE) orelse false) {
        return .{ .state = MANAGED, .base = base, .base_configured = configured };
    }
    const found = try discover.findInstallationsWith(ctx, .{
        .roots = &.{},
        .extra_roots = &.{},
    });
    var adoptable: std.ArrayList(discover.Installation) = .empty;
    for (found) |i| {
        if (i.managed_as != null) continue;
        if (!i.has_affinity) continue;
        try adoptable.append(ctx.alloc, i);
    }
    if (adoptable.items.len > 0) {
        return .{ .state = ADOPTABLE, .installs = adoptable.items, .base = base, .base_configured = configured };
    }
    return .{ .state = FRESH, .installs = &.{}, .base = base, .base_configured = configured };
}

pub fn explainInPlace(ctx: *const Ctx, install_path: []const u8) ![][]const u8 {
    const path = try ctx.expandHome(install_path);
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.append(ctx.alloc, try std.fmt.allocPrint(ctx.alloc, "{s} stays exactly where it is.", .{path}));
    try lines.append(ctx.alloc, "Nothing inside it is read, written or moved.");
    try lines.append(ctx.alloc, "The manager records its location, so it appears in the list and can be launched, cloned, cleaned and backed up from here.");
    try lines.append(ctx.alloc, "Every launcher and menu entry you already have keeps working, because nothing they name has changed.");
    return lines.items;
}

/// Record that the first-run offer has been made, whatever came of it.
pub fn markAsked(ctx: *const Ctx) void {
    settings.setBool(ctx, FIRST_RUN_DONE, true) catch {};
}

fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.NotAPrefix => "it does not look like a Wine prefix",
        error.DestinationInUse => "the destination already exists",
        error.NotEnoughSpace => "there is not enough free space",
        error.Busy => "the prefix is running",
        else => @errorName(err),
    };
}

pub fn explainMove(ctx: *const Ctx, install_path: []const u8, name: []const u8, base_opt: ?[]const u8, size_opt: ?u64) ![][]const u8 {
    const src = try ctx.expandHome(install_path);
    const base = if (base_opt) |b| try ctx.expandHome(b) else try registry.baseDir(ctx);
    const dest = try std.fmt.allocPrint(ctx.alloc, "{s}/{s}", .{ base, try registry.dirName(ctx.alloc, name) });
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.append(ctx.alloc, try std.fmt.allocPrint(ctx.alloc, "{s} is moved to {s}.", .{ src, dest }));
    const plan = maintenance.planRelocate(ctx, src, dest, size_opt) catch |err| {
        try lines.append(ctx.alloc, try std.fmt.allocPrint(ctx.alloc, "This cannot be done right now: {s}", .{reason(err)}));
        return lines.items;
    };
    if (plan.same_filesystem) {
        try lines.append(ctx.alloc, "Both paths are on the same filesystem, so this is a rename: instant, and nothing is copied.");
    } else {
        const human = try probe.humanSize(ctx.alloc, @intCast(plan.size));
        try lines.append(ctx.alloc, try std.fmt.allocPrint(ctx.alloc, "They are on different filesystems, so about {s} has to be copied. The original is left in place afterwards; removing it is a separate decision.", .{human}));
    }
    if (plan.launchers.len > 0) {
        var names: std.ArrayList(u8) = .empty;
        for (plan.launchers, 0..) |l, i| {
            if (i > 0) try names.appendSlice(ctx.alloc, ", ");
            try names.appendSlice(ctx.alloc, std.fs.path.basename(l));
        }
        try lines.append(ctx.alloc, try std.fmt.allocPrint(ctx.alloc, "These name the old path and would be updated, with a copy of each kept beside it: {s}.", .{names.items}));
    } else {
        try lines.append(ctx.alloc, "No launcher or desktop entry names the old path, so there is nothing to update. If you start it some other way, that will need changing by hand.");
    }
    return lines.items;
}

pub fn adoptInPlace(ctx: *const Ctx, reg: *registry.Registry, install_path: []const u8, name: []const u8) !*registry.Entry {
    _ = ctx;
    return reg.add(name, install_path, .{});
}

pub const Adoption = struct { entry: *registry.Entry, notes: [][]const u8 };

pub fn adoptByMoving(ctx: *const Ctx, reg: *registry.Registry, install_path: []const u8, name: []const u8, base_opt: ?[]const u8, remove_source: bool) !Adoption {
    const src = try ctx.expandHome(install_path);
    const base = if (base_opt) |b| try ctx.expandHome(b) else try registry.baseDir(ctx);
    const dest = try std.fmt.allocPrint(ctx.alloc, "{s}/{s}", .{ base, try registry.dirName(ctx.alloc, name) });
    const plan = try maintenance.planRelocate(ctx, src, dest, null);
    var notes: std.ArrayList([]const u8) = .empty;
    const moved = try maintenance.relocate(ctx, plan, .{ .remove_source = remove_source });
    try notes.appendSlice(ctx.alloc, moved);
    const repointed = try maintenance.repointLaunchers(ctx, src, dest, null, false);
    try notes.appendSlice(ctx.alloc, repointed);
    // Registry entry comes last: one pointing at a move that did not happen
    // is worse than no entry at all.
    const entry = try reg.add(name, dest, .{});
    return .{ .entry = entry, .notes = notes.items };
}

// ------------------------------------------------------------- tests -----

const testing = std.testing;

fn makePrefix(ctx: *const Ctx, path: []const u8, affinity: bool) !void {
    try ctx.makeDir(try std.fmt.allocPrint(ctx.alloc, "{s}/drive_c/windows", .{path}));
    try ctx.makeDir(try std.fmt.allocPrint(ctx.alloc, "{s}/dosdevices", .{path}));
    try ctx.writeFile(try std.fmt.allocPrint(ctx.alloc, "{s}/system.reg", .{path}), "WINE REGISTRY\n", null);
    if (affinity) {
        const app = try std.fmt.allocPrint(ctx.alloc, "{s}/drive_c/Program Files/Affinity/Affinity", .{path});
        try ctx.makeDir(app);
        try ctx.writeFile(try std.fmt.allocPrint(ctx.alloc, "{s}/Affinity.exe", .{app}), "MZX", null);
    }
}

test "coldstart: managed / fresh / adoptable on first run" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const base = "/tmp/aol-coldstart-test";
    const ctx0 = Ctx{ .alloc = a, .io = io, .home = base, .environ = &.{} };
    _ = ctx0.removeTree(base);
    try ctx0.makeDir(base);
    defer _ = ctx0.removeTree(base);
    try ctx0.makeDir(base ++ "/meta");
    const env = [_][*:0]const u8{"AFFINITY_MANAGER_HOME=/tmp/aol-coldstart-test/meta"};
    const ctx = Ctx{ .alloc = a, .io = io, .home = base, .environ = &env };

    // empty registry, no search → fresh
    var reg = try registry.Registry.init(&ctx, null);
    defer reg.deinit();
    var sit = try look(&ctx, &reg, false);
    try testing.expectEqualStrings(FRESH, sit.state);
    try testing.expect(sit.asksAnything());

    // add an entry → managed
    _ = try reg.add("Working", base ++ "/Working", .{});
    sit = try look(&ctx, &reg, false);
    try testing.expectEqualStrings(MANAGED, sit.state);
    try testing.expect(!sit.asksAnything());
    _ = try reg.forget("Working");

    // first_run_done keeps it managed even when empty
    markAsked(&ctx);
    sit = try look(&ctx, &reg, false);
    try testing.expectEqualStrings(MANAGED, sit.state);
    try testing.expect(!sit.asksAnything());
}

test "coldstart: explain in place and move + adopt" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const base = "/tmp/aol-coldstart-test2";
    const ctx0 = Ctx{ .alloc = a, .io = io, .home = base, .environ = &.{} };
    _ = ctx0.removeTree(base);
    try ctx0.makeDir(base);
    defer _ = ctx0.removeTree(base);
    try ctx0.makeDir(base ++ "/meta");
    const env = [_][*:0]const u8{"AFFINITY_MANAGER_HOME=/tmp/aol-coldstart-test2/meta"};
    const ctx = Ctx{ .alloc = a, .io = io, .home = base, .environ = &env };
    const prefix = base ++ "/.AffinityLinux";
    try makePrefix(&ctx, prefix, true);

    const lines = try explainInPlace(&ctx, prefix);
    var joined: std.ArrayList(u8) = .empty;
    for (lines) |l| try joined.appendSlice(a, l);
    try testing.expect(std.mem.indexOf(u8, joined.items, "stays exactly where it is") != null);
    try testing.expect(std.mem.indexOf(u8, joined.items, "keeps working") != null);

    const move_lines = try explainMove(&ctx, prefix, "Working", base ++ "/base", 8 * 1024 * 1024 * 1024);
    var joined2: std.ArrayList(u8) = .empty;
    for (move_lines) |l| try joined2.appendSlice(a, l);
    try testing.expect(std.mem.indexOf(u8, joined2.items, "same filesystem") != null or std.mem.indexOf(u8, joined2.items, "different filesystems") != null);

    // impossible move explains itself
    const plain = base ++ "/Documents";
    try ctx.makeDir(plain);
    const bad = try explainMove(&ctx, plain, "Working", base ++ "/base", null);
    var joined3: std.ArrayList(u8) = .empty;
    for (bad) |l| try joined3.appendSlice(a, l);
    try testing.expect(std.mem.indexOf(u8, joined3.items, "cannot be done") != null);

    // adopt in place leaves the directory alone
    var reg = try registry.Registry.init(&ctx, null);
    defer reg.deinit();
    const entry = try adoptInPlace(&ctx, &reg, prefix, "Working");
    try testing.expectEqualStrings(prefix, entry.path);
    try testing.expect(ctx.dirExists(prefix));

    // moving records the new path and repoints a launcher
    const prefix2 = base ++ "/.Old";
    try makePrefix(&ctx, prefix2, true);
    const launch_dir = base ++ "/bin";
    try ctx.makeDir(launch_dir);
    const launcher = base ++ "/bin/affinity-gpu";
    try ctx.writeFile(launcher, try std.fmt.allocPrint(a, "PFX=\"{s}\"\nexec \"$PFX/bin/wine\"\n", .{prefix2}), 0o755);
    const old_dirs = maintenance.launcher_dirs;
    const test_dirs = [_][]const u8{launch_dir};
    maintenance.launcher_dirs = &test_dirs;
    defer maintenance.launcher_dirs = old_dirs;

    var reg2 = try registry.Registry.init(&ctx, null);
    defer reg2.deinit();
    const adopted = try adoptByMoving(&ctx, &reg2, prefix2, "Moved", base ++ "/base", false);
    try testing.expect(std.mem.endsWith(u8, adopted.entry.path, "/base/Moved"));
    try testing.expect(ctx.dirExists(adopted.entry.path));
    const text = try ctx.readFile(launcher, 4096);
    try testing.expect(std.mem.indexOf(u8, text, adopted.entry.path) != null);
    try testing.expect(adopted.notes.len > 0);

    // failed move writes nothing to the registry
    const plain2 = base ++ "/Plain";
    try ctx.makeDir(plain2);
    try testing.expectError(error.NotAPrefix, adoptByMoving(&ctx, &reg2, plain2, "Plain", base ++ "/base", false));
    try testing.expect(reg2.byName("Plain") == null);
}
