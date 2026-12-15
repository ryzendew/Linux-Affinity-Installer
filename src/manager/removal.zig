//! Removing a prefix: everything it put on the host, itemised
//! (port of removal.py). Same shape as maintenance.Plan: computed, shown,
//! and only then executed. Every row says what it is, where it is, how big
//! it is, and why it is proposed. Two deliberate defaults:
//!   - settings-backup is unticked (losing backups with the thing is wrong);
//!   - foreign artifacts are reported as left alone, never deleted.

const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;
const registry = @import("registry.zig");
const probe = @import("probe.zig");
const liveness = @import("liveness.zig");
const hoststate = @import("hoststate.zig");
const desktopentry = @import("desktopentry.zig");
const prefixlog = @import("prefixlog.zig");
const snapshots = @import("snapshots.zig");

const Registry = registry.Registry;

pub const KINDS = [_][]const u8{ "prefix", "menu", "mime", "icon", "default-handler", "registry", "log", "settings-backup" };
pub const UNTICKED = [_][]const u8{"settings-backup"};

pub const Item = struct {
    kind: []const u8,
    label: []const u8,
    detail: []const u8,
    path: ?[]const u8,
    size: u64 = 0,
    default: bool = true,
    artifact: ?hoststate.Artifact = null,
    value: []const u8 = "",
};

pub const Plan = struct {
    name: []const u8,
    path: []const u8,
    items: []Item = &.{},
    left_alone: []hoststate.Artifact = &.{},
    running: []i32 = &.{},

    pub fn size(self: *const Plan) u64 {
        var total: u64 = 0;
        for (self.items) |i| {
            if (i.default) total += i.size;
        }
        return total;
    }

    pub fn chosen(self: *const Plan, alloc: std.mem.Allocator, kinds: ?[]const []const u8) ![]Item {
        var out: std.ArrayList(Item) = .empty;
        for (self.items) |i| {
            if (kinds) |ks| {
                var found = false;
                for (ks) |k| if (std.mem.eql(u8, k, i.kind)) {
                    found = true;
                    break;
                };
                if (!found) continue;
            } else if (!i.default) continue;
            try out.append(alloc, i);
        }
        return out.items;
    }
};

fn snapshotStats(ctx: *const Ctx, prefix_name: []const u8) struct { count: usize, bytes: u64, root: []const u8 } {
    const root = snapshots.dirFor(ctx, prefix_name) catch return .{ .count = 0, .bytes = 0, .root = "" };
    const kept = snapshots.listing(ctx, prefix_name) catch return .{ .count = 0, .bytes = 0, .root = root };
    var bytes: u64 = 0;
    for (kept) |snap| bytes += snap.bytes;
    return .{ .count = kept.len, .bytes = bytes, .root = root };
}
/// What removing this prefix would take with it. Touches nothing.
pub fn plan(ctx: *const Ctx, reg: *Registry, name: []const u8) !Plan {
    const alloc = ctx.alloc;
    const entry = reg.byName(name) orelse return error.NotFound;
    const path = try ctx.expandHome(entry.path);
    var items: std.ArrayList(Item) = .empty;
    var left: std.ArrayList(hoststate.Artifact) = .empty;
    const running = if (ctx.dirExists(path)) try probe.runningPids(ctx, path) else try alloc.alloc(i32, 0);

    if (ctx.dirExists(path)) {
        try items.append(alloc, .{
            .kind = "prefix",
            .label = path,
            .detail = "The prefix directory itself, and everything installed in it",
            .path = path,
            .size = probe.diskUsage(ctx, path),
        });
    } else {
        try items.append(alloc, .{
            .kind = "prefix",
            .label = path,
            .detail = "Not there any more; nothing to remove",
            .path = null,
            .size = 0,
            .default = false,
        });
    }

    const hosted = try hoststate.artifactsFor(ctx, alloc, name);
    for (hosted) |art| {
        if (art.owner != hoststate.OURS) {
            try left.append(alloc, art);
            continue;
        }
        try items.append(alloc, .{
            .kind = art.kind,
            .label = art.path orelse "",
            .detail = art.detail,
            .path = art.path,
            .size = art.size,
            .artifact = art,
        });
    }

    const ours_entries = try desktopentry.entriesFor(ctx, alloc, name);
    var ours_names: std.ArrayList([]const u8) = .empty;
    for (ours_entries) |p| try ours_names.append(alloc, std.fs.path.basename(p));
    const handlers = try hoststate.defaultHandlers(ctx, alloc);
    for (handlers) |h| {
        const v = h.value orelse continue;
        var is_ours = false;
        for (ours_names.items) |n| if (std.mem.eql(u8, n, v)) {
            is_ours = true;
            break;
        };
        if (!is_ours) continue;
        try items.append(alloc, .{
            .kind = "default-handler",
            .label = h.detail,
            .detail = "Removes the association from mimeapps.list. After this, nothing opens that type until you set a handler",
            .path = null,
            .size = 0,
            .artifact = h,
            .value = v,
        });
    }

    try items.append(alloc, .{
        .kind = "registry",
        .label = "The row in prefixes.json",
        .detail = "Removes it from the list. On its own this leaves the directory alone",
        .path = null,
    });

    const log_path = try prefixlog.pathFor(ctx, name);
    const log_st = std.Io.Dir.cwd().statFile(ctx.io, log_path, .{}) catch null;
    if (log_st) |st| {
        try items.append(alloc, .{
            .kind = "log",
            .label = log_path,
            .detail = "This prefix's operation log",
            .path = log_path,
            .size = st.size,
        });
    }

    const snaps = snapshotStats(ctx, name);
    if (snaps.count > 0) {
        try items.append(alloc, .{
            .kind = "settings-backup",
            .label = try std.fmt.allocPrint(alloc, "{d} settings snapshot(s) in {s}", .{ snaps.count, snaps.root }),
            .detail = "Unticked on purpose: losing the backups with the thing they back up is the wrong default, and they are kilobytes",
            .path = snaps.root,
            .size = snaps.bytes,
            .default = false,
        });
    }

    const foreign = try hoststate.foreignArtifacts(ctx, alloc);
    try left.appendSlice(alloc, foreign);
    return .{
        .name = name,
        .path = path,
        .items = items.items,
        .left_alone = left.items,
        .running = running,
    };
}

fn hasKind(chosen: []const Item, kind: []const u8) bool {
    for (chosen) |i| if (std.mem.eql(u8, i.kind, kind)) return true;
    return false;
}

/// Remove the chosen items, and say what happened to each. Nothing raises:
/// a removal that stops half way because one file was read-only is worse
/// than one that reports it.
pub fn apply(ctx: *const Ctx, reg: *Registry, plan_: *const Plan, chosen: []const Item) ![][]const u8 {
    const alloc = ctx.alloc;
    var done: std.ArrayList([]const u8) = .empty;

    // Asked again, now: the dialog may have sat open long enough for a
    // document double-click to start Affinity in this very prefix.
    if (ctx.dirExists(plan_.path)) {
        const now = liveness.scan(ctx, plan_.path, "/proc") catch null;
        if (now) |act| {
            if (!std.mem.eql(u8, act.state(), liveness.QUIET) and hasKind(chosen, "prefix")) {
                const sum = try act.summary(alloc);
                try done.append(alloc, try std.fmt.allocPrint(alloc, "{s} Nothing was removed.", .{sum}));
                return done.items;
            }
            const live = try act.runningPids(alloc);
            if (live.len > 0) {
                try done.append(alloc, try std.fmt.allocPrint(alloc, "Affinity is running in {s} (pid {d}). Nothing was removed.", .{ plan_.name, live[0] }));
                return done.items;
            }
        }
    }
    if (plan_.running.len > 0 and hasKind(chosen, "prefix")) {
        try done.append(alloc, try std.fmt.allocPrint(alloc, "Affinity is running in {s} (pid {d}). Nothing was removed.", .{ plan_.name, plan_.running[0] }));
        return done.items;
    }

    // 1. the directory goes first (slowest, worth knowing failed before the rest)
    for (chosen) |it| {
        if (!std.mem.eql(u8, it.kind, "prefix")) continue;
        const p = it.path orelse continue;
        if (ctx.removeTree(p)) {
            try done.append(alloc, try std.fmt.allocPrint(alloc, "Removed {s}", .{p}));
        } else {
            try done.append(alloc, try std.fmt.allocPrint(alloc, "Could not remove {s}", .{p}));
        }
    }

    // 2. document defaults (not files)
    for (chosen) |it| {
        if (!std.mem.eql(u8, it.kind, "default-handler")) continue;
        if (it.value.len > 0) {
            const notes = hoststate.clearHandlers(ctx, alloc, it.value, null) catch &[_][]const u8{};
            if (notes.len == 0) {
                try done.append(alloc, try std.fmt.allocPrint(alloc, "{s} was not recorded anywhere", .{it.label}));
            } else {
                try done.appendSlice(alloc, notes);
            }
        } else {
            try done.append(alloc, try std.fmt.allocPrint(alloc, "{s} was not recorded anywhere", .{it.label}));
        }
    }

    // 3. other artifacts/files (hoststate.delete keeps a copy aside)
    for (chosen) |it| {
        if (std.mem.eql(u8, it.kind, "prefix") or std.mem.eql(u8, it.kind, "registry") or
            std.mem.eql(u8, it.kind, "settings-backup") or std.mem.eql(u8, it.kind, "default-handler")) continue;
        if (it.artifact) |art| {
            const removed = hoststate.delete(ctx, &art, false) catch |err| {
                try done.append(alloc, try std.fmt.allocPrint(alloc, "Left {s}: {s}", .{ it.label, @errorName(err) }));
                continue;
            };
            if (removed != null) {
                try done.append(alloc, try std.fmt.allocPrint(alloc, "Kept a copy and removed {s}", .{it.label}));
            } else {
                try done.append(alloc, try std.fmt.allocPrint(alloc, "{s} was already gone", .{it.label}));
            }
            continue;
        }
        if (it.path) |p| {
            if (ctx.removeFile(p)) {
                try done.append(alloc, try std.fmt.allocPrint(alloc, "Removed {s}", .{p}));
            } else {
                try done.append(alloc, try std.fmt.allocPrint(alloc, "Could not remove {s}", .{p}));
            }
        }
    }

    // 4. settings backups
    for (chosen) |it| {
        if (!std.mem.eql(u8, it.kind, "settings-backup")) continue;
        const p = it.path orelse continue;
        if (ctx.removeTree(p)) {
            try done.append(alloc, try std.fmt.allocPrint(alloc, "Removed the snapshots in {s}", .{p}));
        } else {
            try done.append(alloc, try std.fmt.allocPrint(alloc, "Could not remove {s}", .{p}));
        }
    }

    // 5. refresh desktop/MIME databases
    if (hasKind(chosen, "menu") or hasKind(chosen, "mime") or hasKind(chosen, "default-handler")) {
        desktopentry.refreshMenu(ctx);
        try done.append(alloc, "Rebuilt the desktop and MIME databases");
    }

    // 6. registry row last
    if (hasKind(chosen, "registry")) {
        if (reg.forget(plan_.name)) |_| {
            try done.append(alloc, try std.fmt.allocPrint(alloc, "Removed {s} from the list", .{plan_.name}));
        } else |err| {
            if (err == error.NotFound) {
                try done.append(alloc, try std.fmt.allocPrint(alloc, "{s} was no longer in the list", .{plan_.name}));
            } else {
                try done.append(alloc, try std.fmt.allocPrint(alloc, "Could not update the list: {s}", .{@errorName(err)}));
            }
        }
    }

    for (plan_.left_alone) |art| {
        try done.append(alloc, try std.fmt.allocPrint(alloc, "Left alone, not ours: {s}", .{art.path orelse art.detail}));
    }
    return done.items;
}

// ------------------------------------------------------------- tests -----

const testing = std.testing;

fn testCtx(a: std.mem.Allocator, io: std.Io, base: []const u8) Ctx {
    return .{ .alloc = a, .io = io, .home = base, .environ = &.{} };
}

test "removal: plan lists prefix/menu/defaults/registry/log/snapshots; foreign left alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const base = "/tmp/aol-removal-test";
    const ctx0 = testCtx(a, io, base);
    _ = ctx0.removeTree(base);
    try ctx0.makeDir(base ++ "/meta");
    try ctx0.makeDir(base ++ "/data/applications");
    try ctx0.makeDir(base ++ "/data/mime/packages");
    try ctx0.makeDir(base ++ "/data/icons");
    defer _ = ctx0.removeTree(base);
    const env = [_][*:0]const u8{
        "XDG_DATA_HOME=/tmp/aol-removal-test/data",
        "AFFINITY_MANAGER_HOME=/tmp/aol-removal-test/meta",
    };
    const ctx = Ctx{ .alloc = a, .io = io, .home = base, .environ = &env };
    const prefix = base ++ "/Working";
    try ctx.makeDir(prefix ++ "/drive_c/windows");
    try ctx.makeDir(prefix ++ "/dosdevices");
    try ctx.writeFile(prefix ++ "/system.reg", "WINE REGISTRY\n", null);
    var reg = try registry.Registry.init(&ctx, null);
    defer reg.deinit();
    _ = try reg.add("Working", prefix, .{});

    // a manager-wrote menu entry
    const cmd = commandsTestCommand(a, prefix);
    _ = try desktopentry.write(&ctx, "Working", &cmd, null, null, null);
    // a foreign desktop entry
    const foreign = try std.fmt.allocPrint(a, "{s}/data/applications/Affinity.desktop", .{base});
    try ctx.writeFile(foreign, "[Desktop Entry]\nName=Affinity\nExec=wine\n", null);
    // prefix log
    prefixlog.write(&ctx, "Working", "something happened", true);
    // snapshots dir
    try ctx.makeDir(base ++ "/meta/Manager/snapshots/Working/20260101-000000-before/Settings");
    try ctx.writeFile(base ++ "/meta/Manager/snapshots/Working/20260101-000000-before/snapshot.json", "{}", null);
    // an invalid directory without Settings must not be counted as a snapshot
    try ctx.makeDir(base ++ "/meta/Manager/snapshots/Working/junk-dir");

    const p = try plan(&ctx, &reg, "Working");
    for ([_][]const u8{ "prefix", "menu", "registry", "log", "settings-backup" }) |k| {
        var found = false;
        for (p.items) |it| {
            if (std.mem.eql(u8, it.kind, k)) found = true;
        }
        try testing.expect(found);
    }
    try testing.expect(p.size() > 0);
    // snapshots are listed but unticked
    var snap_default = true;
    for (p.items) |it| {
        if (std.mem.eql(u8, it.kind, "settings-backup")) snap_default = it.default;
    }
    try testing.expect(!snap_default);
    const chosen_default = try p.chosen(a, null);
    for (chosen_default) |it| try testing.expect(!std.mem.eql(u8, it.kind, "settings-backup"));
    // foreign asset reported, not offered
    var saw_foreign = false;
    for (p.left_alone) |fa| if (fa.path) |fp| if (std.mem.eql(u8, fp, foreign)) {
        saw_foreign = true;
    };
    try testing.expect(saw_foreign);
    for (p.items) |it| try testing.expect(it.path == null or !std.mem.eql(u8, it.path.?, foreign));

    // apply only registry row keeps prefix and log
    const only_reg = try p.chosen(a, &.{"registry"});
    const notes = try apply(&ctx, &reg, &p, only_reg);
    try testing.expect(reg.byName("Working") == null);
    try testing.expect(ctx.dirExists(prefix));
    try testing.expect(ctx.exists(try prefixlog.pathFor(&ctx, "Working")));
    try testing.expect(notes.len > 0);

    // unknown name -> NotFound
    try testing.expectError(error.NotFound, plan(&ctx, &reg, "Nonexistent"));
}

fn commandsTestCommand(a: std.mem.Allocator, prefix: []const u8) @import("commands.zig").Command {
    const argv = a.alloc([]const u8, 2) catch unreachable;
    argv[0] = "/usr/bin/true";
    argv[1] = prefix;
    return .{ .group = "Menu", .label = "Affinity", .detail = "test", .argv = argv, .env = a.alloc(@import("commands.zig").EnvVar, 0) catch unreachable };
}
