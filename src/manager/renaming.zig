//! Renaming a managed prefix, and moving its folder to match (port of
//! renaming.py). Renaming never moves the folder: everything keyed by the
//! name follows it (log, snapshots, menu entries, Default entries). Moving
//! only within one filesystem (rename(2)), only while nothing runs, and
//! followed by repointing launchers/entries and the registry row.

const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;
const registry = @import("registry.zig");
const desktopentry = @import("desktopentry.zig");
const defaultentry = @import("defaultentry.zig");
const maintenance = @import("maintenance.zig");
const prefixlog = @import("prefixlog.zig");
const snapshots = @import("snapshots.zig");

pub const Error = error{ CannotMove, NotFound, InvalidName, DuplicateName, PathInUse };
pub var last_reason: []const u8 = "";

fn appendRefreshError(ctx: *const Ctx, notes: *std.ArrayList([]const u8), err: anyerror) void {
    if (std.fmt.allocPrint(ctx.alloc, "The Default's menu entry could not be rewritten ({s}); use Make Default on it again.", .{@errorName(err)})) |msg| {
        notes.append(ctx.alloc, msg) catch {};
    } else |_| {}
}

fn refreshDefault(ctx: *const Ctx, name: []const u8, path: []const u8, notes: *std.ArrayList([]const u8)) bool {
    const p = defaultentry.plan(ctx, name, path) catch |err| {
        appendRefreshError(ctx, notes, err);
        return false;
    };
    const applied = defaultentry.apply(ctx, &p) catch |err| {
        appendRefreshError(ctx, notes, err);
        return false;
    };
    notes.appendSlice(ctx.alloc, applied) catch {};
    return true;
}

fn renameEntry(ctx: *const Ctx, path: []const u8, old: []const u8, new: []const u8) ![][]const u8 {
    const alloc = ctx.alloc;
    var notes: std.ArrayList([]const u8) = .empty;
    const text = ctx.readFileOrNull(path, 256 * 1024) orelse {
        try notes.append(alloc, try std.fmt.allocPrint(alloc, "Could not read {s}", .{std.fs.path.basename(path)}));
        return notes.items;
    };
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        const eq = std.mem.indexOfScalar(u8, line, '=');
        if (eq) |at| {
            const key = std.mem.trim(u8, line[0..at], " \t");
            const value = std.mem.trim(u8, line[at + 1 ..], " \t");
            if ((std.mem.eql(u8, key, desktopentry.MARKER) or std.mem.eql(u8, key, defaultentry.DEFAULT_MARKER)) and std.mem.eql(u8, value, old)) {
                try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s}={s}", .{ key, new }));
            } else if (std.mem.eql(u8, key, "Name")) {
                const old_menu = try defaultentry.menuName(alloc, old);
                if (std.mem.eql(u8, value, old_menu)) {
                    try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "Name={s}", .{try defaultentry.menuName(alloc, new)}));
                } else if (std.mem.endsWith(u8, value, old) and value.len >= old.len + 3 and std.mem.eql(u8, value[value.len - old.len - 3 .. value.len - old.len], " (")) {
                    // "<label> (<old>)" → "<label> (<new>)"
                    const prefix_part = value[0 .. value.len - old.len - 3];
                    try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "Name={s} ({s})", .{ prefix_part, new }));
                } else {
                    try out.appendSlice(alloc, line);
                }
            } else if (std.mem.eql(u8, key, "Comment") and std.mem.eql(u8, value, try std.fmt.allocPrint(alloc, "Affinity in the {s} prefix", .{old}))) {
                try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "Comment=Affinity in the {s} prefix", .{new}));
            } else {
                try out.appendSlice(alloc, line);
            }
        } else {
            try out.appendSlice(alloc, line);
        }
        try out.append(alloc, '\n');
    }
    var target = path;
    const old_prefix = try std.fmt.allocPrint(alloc, "affinity-manager-{s}-", .{try desktopentry.slug(alloc, old)});
    const base = std.fs.path.basename(path);
    if (std.mem.startsWith(u8, base, old_prefix)) {
        const new_base = try std.fmt.allocPrint(alloc, "affinity-manager-{s}-{s}", .{ try desktopentry.slug(alloc, new), base[old_prefix.len..] });
        const dir = std.fs.path.dirname(path) orelse ".";
        const new_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, new_base });
        if (!std.mem.eql(u8, new_path, path) and ctx.exists(new_path)) {
            try ctx.writeFile(path, out.items, null);
            try notes.append(alloc, try std.fmt.allocPrint(alloc, "{s} already exists, so {s} keeps its file name.", .{ new_base, base }));
            return notes.items;
        }
        target = new_path;
    }
    try ctx.writeFile(target, out.items, null);
    if (!std.mem.eql(u8, target, path)) _ = ctx.removeFile(path);
    return notes.items;
}

/// Rename `old` to `new` everywhere it is a key. Returns notes on anything
/// left as it was. Raises validate/taken errors before touching anything.
pub fn rename(ctx: *const Ctx, reg: *registry.Registry, old: []const u8, new: []const u8) ![][]const u8 {
    const alloc = ctx.alloc;
    const entry = reg.byName(old) orelse return error.NotFound;
    const menu_files = try desktopentry.entriesFor(ctx, alloc, old);
    const was_default = if (defaultentry.current(ctx)) |cur| std.mem.eql(u8, cur, old) else false;
    const old_log = try prefixlog.pathFor(ctx, old);
    const old_snaps = try snapshots.dirFor(ctx, old);

    _ = try reg.rename(old, new); // validates; nothing changed if this raises
    var notes: std.ArrayList([]const u8) = .empty;

    const new_log = try prefixlog.pathFor(ctx, new);
    if (reg.byName(new)) |renamed_entry| {
        if (renamed_entry.log) |logged| {
            if (std.mem.eql(u8, logged, old_log)) {
                renamed_entry.log = new_log;
                reg.save() catch {};
            }
        }
    }
    if (!std.mem.eql(u8, old_log, new_log)) {
        for ([_][]const u8{ "", ".1" }) |suffix| {
            const src = try std.fmt.allocPrint(alloc, "{s}{s}", .{ old_log, suffix });
            const dst = try std.fmt.allocPrint(alloc, "{s}{s}", .{ new_log, suffix });
            if (!ctx.exists(src)) continue;
            if (ctx.exists(dst)) {
                try notes.append(alloc, try std.fmt.allocPrint(alloc, "{s} already exists, so the old log stays as {s}.", .{ std.fs.path.basename(dst), std.fs.path.basename(src) }));
                continue;
            }
            if (std.fs.path.dirname(dst)) |dir| try ctx.makeDir(dir);
            ctx.rename(src, dst) catch {};
        }
    }

    const new_snaps = try snapshots.dirFor(ctx, new);
    if (!std.mem.eql(u8, old_snaps, new_snaps) and ctx.dirExists(old_snaps)) {
        if (ctx.exists(new_snaps)) {
            try notes.append(alloc, try std.fmt.allocPrint(alloc, "Snapshots for '{s}' already exist, so the old ones stay in {s}.", .{ new, old_snaps }));
        } else {
            ctx.rename(old_snaps, new_snaps) catch {};
        }
    }

    var filtered_menu: std.ArrayList([]const u8) = .empty;
    for (menu_files) |m| try filtered_menu.append(alloc, m);
    if (was_default) {
        const main_path = try defaultentry.mainEntry(ctx);
        const url_path = try defaultentry.urlHandler(ctx);
        const refreshed = refreshDefault(ctx, new, entry.path, &notes);
        if (refreshed) {
            var keep: std.ArrayList([]const u8) = .empty;
            for (filtered_menu.items) |f| {
                if (std.mem.eql(u8, f, main_path) or std.mem.eql(u8, f, url_path)) continue;
                try keep.append(alloc, f);
            }
            filtered_menu = keep;
        }
    }
    for (filtered_menu.items) |path| {
        const n = try renameEntry(ctx, path, old, new);
        try notes.appendSlice(alloc, n);
    }
    if (filtered_menu.items.len > 0) desktopentry.refreshMenu(ctx);
    return notes.items;
}

fn collectRepointDirs(ctx: *const Ctx, apps: []const u8) ![][]const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    for (maintenance.launcher_dirs) |d| try dirs.append(ctx.alloc, try ctx.expandHome(d));
    try dirs.append(ctx.alloc, apps);
    for ([_][]const u8{ apps, try std.fmt.allocPrint(ctx.alloc, "{s}/.local/share/applications/wine", .{ctx.home}) }) |base| {
        if (!ctx.dirExists(base)) continue;
        var dir = std.Io.Dir.cwd().openDir(ctx.io, base, .{ .iterate = true }) catch continue;
        defer dir.close(ctx.io);
        var it = dir.iterate();
        while (it.next(ctx.io) catch null) |e| {
            if (e.kind != .directory) continue;
            const p = try std.fmt.allocPrint(ctx.alloc, "{s}/{s}", .{ base, e.name });
            try dirs.append(ctx.alloc, p);
            // one more level: wine/Programs/<Vendor>
            var sub = std.Io.Dir.cwd().openDir(ctx.io, p, .{ .iterate = true }) catch continue;
            defer sub.close(ctx.io);
            var sit = sub.iterate();
            while (sit.next(ctx.io) catch null) |se| {
                if (se.kind != .directory) continue;
                try dirs.append(ctx.alloc, try std.fmt.allocPrint(ctx.alloc, "{s}/{s}", .{ p, se.name }));
            }
        }
    }
    return dirs.items;
}

fn mapMoveError(err: anyerror) Error {
    return switch (err) {
        error.NotAPrefix, error.DestinationInUse, error.NotEnoughSpace, error.Busy, error.CloneFailed => error.CannotMove,
        error.InvalidName => error.InvalidName,
        error.DuplicateName => error.DuplicateName,
        error.PathInUse => error.PathInUse,
        else => error.CannotMove,
    };
}

/// Move a managed prefix's folder to `dest` and make everything follow.
/// Ordered so a failure leaves the truth on disk: folder, launchers, then
/// the registry row.
pub fn move(ctx: *const Ctx, reg: *registry.Registry, name: []const u8, dest_in: []const u8) ![][]const u8 {
    const alloc = ctx.alloc;
    const entry = reg.byName(name) orelse return error.NotFound;
    const src = try ctx.expandHome(entry.path);
    const dst = try ctx.expandHome(dest_in);
    if (std.mem.eql(u8, src, dst)) return try alloc.alloc([]const u8, 0);

    const plan = maintenance.planRelocate(ctx, src, dst, null) catch |err| {
        last_reason = switch (err) {
            error.NotAPrefix => "it does not look like a Wine prefix",
            error.DestinationInUse => "the destination already exists",
            error.NotEnoughSpace => "there is not enough free space",
            else => @errorName(err),
        };
        return error.CannotMove;
    };
    if (!plan.same_filesystem) {
        last_reason = "the destination is on a different filesystem, so this would be a copy of several gigabytes, not a rename. Use Clone for that.";
        return error.CannotMove;
    }
    const was_default = if (defaultentry.current(ctx)) |cur| std.mem.eql(u8, cur, name) else false;
    var notes: std.ArrayList([]const u8) = .empty;
    const moved = maintenance.relocate(ctx, plan, .{}) catch |err| {
        last_reason = @errorName(mapMoveError(err));
        return mapMoveError(err);
    };
    try notes.appendSlice(alloc, moved);

    const apps = try desktopentry.applicationsDir(ctx);
    const dirs = try collectRepointDirs(ctx, apps);
    const repointed = try maintenance.repointLaunchers(ctx, src, dst, dirs, false);
    try notes.appendSlice(alloc, repointed);
    _ = try reg.repoint(name, dst);
    if (was_default) _ = refreshDefault(ctx, name, dst, &notes);
    return notes.items;
}

// ------------------------------------------------------------- tests -----

const testing = std.testing;

fn makePrefix(ctx: *const Ctx, root: []const u8, name: []const u8) ![]const u8 {
    const p = try std.fmt.allocPrint(ctx.alloc, "{s}/{s}", .{ root, name });
    try ctx.makeDir(try std.fmt.allocPrint(ctx.alloc, "{s}/drive_c/windows", .{p}));
    try ctx.makeDir(try std.fmt.allocPrint(ctx.alloc, "{s}/dosdevices", .{p}));
    try std.Io.Dir.cwd().symLink(ctx.io, "../drive_c", try std.fmt.allocPrint(ctx.alloc, "{s}/dosdevices/c:", .{p}), .{ .is_directory = true });
    const wine = try std.fmt.allocPrint(ctx.alloc, "{s}/ElementalWarrior-wine-11.19/bin/wine", .{p});
    try ctx.writeFile(wine, "", 0o755);
    try std.Io.Dir.cwd().symLink(ctx.io, "ElementalWarrior-wine-11.19", try std.fmt.allocPrint(ctx.alloc, "{s}/ElementalWarriorWine", .{p}), .{ .is_directory = true });
    const app = try std.fmt.allocPrint(ctx.alloc, "{s}/drive_c/Program Files/Affinity/Affinity", .{p});
    try ctx.makeDir(app);
    try ctx.writeFile(try std.fmt.allocPrint(ctx.alloc, "{s}/AffinityHook.exe", .{app}), "", null);
    try ctx.writeFile(try std.fmt.allocPrint(ctx.alloc, "{s}/affinity-on-linux.exe", .{app}), "", null);
    return p;
}

test "renaming: log, snapshots, menu entries and Default follow the new name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const base = "/tmp/aol-renaming-test";
    const ctx0 = Ctx{ .alloc = a, .io = io, .home = base, .environ = &.{} };
    _ = ctx0.removeTree(base);
    try ctx0.makeDir(base);
    defer _ = ctx0.removeTree(base);
    const env = [_][*:0]const u8{
        "XDG_DATA_HOME=/tmp/aol-renaming-test/data",
        "AFFINITY_MANAGER_HOME=/tmp/aol-renaming-test/meta",
    };
    const ctx = Ctx{ .alloc = a, .io = io, .home = base, .environ = &env };
    defaultentry.xdg_stub = &struct {
        fn f(_: []const u8, _: []const u8) ?[]const u8 {
            return null;
        }
    }.f;
    defer defaultentry.xdg_stub = null;

    const prefix = try makePrefix(&ctx, base, "Work_Prefix");
    var reg = try registry.Registry.init(&ctx, null);
    defer reg.deinit();
    _ = try reg.add("Work Prefix", prefix, .{});
    prefixlog.write(&ctx, "Work Prefix", "before the rename", true);
    const snaps = try snapshots.dirFor(&ctx, "Work Prefix");
    try ctx.makeDir(try std.fmt.allocPrint(a, "{s}/2026-10-14", .{snaps}));
    const snap_child = try std.fmt.allocPrint(a, "{s}/2026-10-14", .{snaps});
    _ = try defaultentry.addMenuEntry(&ctx, "Work Prefix", prefix);
    var p = try defaultentry.plan(&ctx, "Work Prefix", prefix);
    _ = try defaultentry.apply(&ctx, &p);

    const notes = try rename(&ctx, &reg, "Work Prefix", "Client Work");
    try testing.expect(notes.len == 0);
    try testing.expect(reg.byName("Client Work") != null);
    try testing.expect(reg.byName("Work Prefix") == null);
    const work_log = try prefixlog.pathFor(&ctx, "Client Work");
    try testing.expect(std.mem.indexOf(u8, try ctx.readFile(work_log, 4096), "before the rename") != null);
    try testing.expect(!ctx.exists(try prefixlog.pathFor(&ctx, "Work Prefix")));
    const new_snaps = try snapshots.dirFor(&ctx, "Client Work");
    try testing.expect(ctx.dirExists(try std.fmt.allocPrint(a, "{s}/2026-10-14", .{new_snaps})));
    _ = snap_child;
    try testing.expect(!ctx.exists(snaps));
    try testing.expect(defaultentry.hasMenuEntry(&ctx, "Client Work"));
    try testing.expect(!defaultentry.hasMenuEntry(&ctx, "Work Prefix"));
    const named_path = try desktopentry.entryPath(&ctx, "Client Work", defaultentry.MENU_LABEL);
    const named_text = try ctx.readFile(named_path, 64 * 1024);
    try testing.expect(std.mem.indexOf(u8, named_text, "Name=Affinity — Client Work") != null);
    try testing.expect(std.mem.indexOf(u8, named_text, desktopentry.MARKER ++ "=Client Work") != null);
    try testing.expectEqualStrings("Client Work", defaultentry.current(&ctx).?);
    const old_entries = try desktopentry.entriesFor(&ctx, a, "Work Prefix");
    try testing.expectEqual(@as(usize, 0), old_entries.len);

    // taken/invalid name changes nothing
    const other = try makePrefix(&ctx, base, "Other");
    _ = try reg.add("Other", other, .{});
    try testing.expectError(error.DuplicateName, rename(&ctx, &reg, "Client Work", "Other"));
    try testing.expectError(error.InvalidName, rename(&ctx, &reg, "Client Work", "../escape"));
    try testing.expect(reg.byName("Client Work") != null);
    try testing.expect(ctx.exists(try prefixlog.pathFor(&ctx, "Client Work")));
}

test "renaming: move the folder and the Default entry follows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const base = "/tmp/aol-renaming-test2";
    const ctx0 = Ctx{ .alloc = a, .io = io, .home = base, .environ = &.{} };
    _ = ctx0.removeTree(base);
    try ctx0.makeDir(base);
    defer _ = ctx0.removeTree(base);
    const env = [_][*:0]const u8{
        "XDG_DATA_HOME=/tmp/aol-renaming-test2/data",
        "AFFINITY_MANAGER_HOME=/tmp/aol-renaming-test2/meta",
    };
    const ctx = Ctx{ .alloc = a, .io = io, .home = base, .environ = &env };
    defaultentry.xdg_stub = &struct {
        fn f(_: []const u8, _: []const u8) ?[]const u8 {
            return null;
        }
    }.f;
    defer defaultentry.xdg_stub = null;

    const prefix = try makePrefix(&ctx, base, "Work_Prefix");
    var reg = try registry.Registry.init(&ctx, null);
    defer reg.deinit();
    _ = try reg.add("Work Prefix", prefix, .{});
    _ = try defaultentry.addMenuEntry(&ctx, "Work Prefix", prefix);
    const p0 = try defaultentry.plan(&ctx, "Work Prefix", prefix);
    _ = try defaultentry.apply(&ctx, &p0);
    _ = try rename(&ctx, &reg, "Work Prefix", "Client Work");
    const dest = try std.fmt.allocPrint(a, "{s}/Client_Work", .{base});
    _ = try move(&ctx, &reg, "Client Work", dest);
    try testing.expect(ctx.dirExists(dest));
    try testing.expect(!ctx.exists(prefix));
    try testing.expectEqualStrings(dest, reg.byName("Client Work").?.path);
    const main_text = try ctx.readFile(try defaultentry.mainEntry(&ctx), 64 * 1024);
    try testing.expect(std.mem.indexOf(u8, main_text, dest) != null);
    try testing.expect(std.mem.indexOf(u8, main_text, "Comment=Default Affinity: Client Work") != null);
    const named_text = try ctx.readFile(try desktopentry.entryPath(&ctx, "Client Work", defaultentry.MENU_LABEL), 64 * 1024);
    try testing.expect(std.mem.indexOf(u8, named_text, dest) != null);
    // move onto an existing non-empty folder is refused and changes nothing
    const taken = base ++ "/Taken";
    try ctx.makeDir(taken ++ "/something");
    try testing.expectError(error.CannotMove, move(&ctx, &reg, "Client Work", taken));
    try testing.expect(ctx.dirExists(dest));
}
