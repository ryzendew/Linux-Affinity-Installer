//! Named, dated copies of a prefix's configuration.
//!
//! Port of `AffinityManager/affinity_manager/snapshots.py`. A snapshot is the
//! prefix's settings -- the Settings directory, the non-volatile siblings
//! beside it (loose `.dat` files, workspaces, shortcuts, sess.db) -- stored as
//! a directory copy with a `snapshot.json` manifest.
//!
//!     <base>/Manager/snapshots/<slug>/<stamp>[-<label>]/

const std = @import("std");
const ctx_mod = @import("ctx.zig");
const maintenance = @import("maintenance.zig");
const prefsseed = @import("prefsseed.zig");
const registry = @import("registry.zig");
const Ctx = ctx_mod.Ctx;

pub const MANIFEST = "snapshot.json";
pub const STAMP = "%Y%m%d-%H%M%S";
pub const STAGING_SUFFIXES = [_][]const u8{ ".taking", ".restoring" };

/// Test seam for deterministic stamps.
pub var stamp_override: ?[]const u8 = null;

pub const Snapshot = struct {
    path: []const u8,
    prefix: []const u8,
    label: []const u8,
    taken: []const u8,
    version: []const u8,
    files: usize = 0,
    bytes: u64 = 0,
    notes: [][]const u8 = &.{},

    pub fn name(self: *const Snapshot) []const u8 {
        return std.fs.path.basename(self.path);
    }

    /// The stamp as a date a person can read; falls back to the raw stamp.
    pub fn when(self: *const Snapshot, alloc: std.mem.Allocator) ![]const u8 {
        if (self.taken.len == 15 and self.taken[8] == '-') {
            var ok = true;
            for (self.taken, 0..) |c, i| {
                if (i == 8) continue;
                if (c < '0' or c > '9') {
                    ok = false;
                    break;
                }
            }
            if (ok) {
                return std.fmt.allocPrint(alloc, "{s}-{s}-{s} {s}:{s}", .{
                    self.taken[0..4],
                    self.taken[4..6],
                    self.taken[6..8],
                    self.taken[9..11],
                    self.taken[11..13],
                });
            }
        }
        return alloc.dupe(u8, self.taken);
    }

    pub fn str(self: *const Snapshot, alloc: std.mem.Allocator) ![]const u8 {
        const w = try self.when(alloc);
        if (self.label.len > 0) {
            return std.fmt.allocPrint(alloc, "{s} {s} — from {s}", .{ w, self.label, self.prefix });
        }
        return std.fmt.allocPrint(alloc, "{s} — from {s}", .{ w, self.prefix });
    }

    pub fn toString(self: *const Snapshot, alloc: std.mem.Allocator) ![]const u8 {
        return self.str(alloc);
    }
};

pub fn snapshotsDir(ctx: *const Ctx) ![]const u8 {
    const md = try registry.managerDir(ctx);
    return ctx.join(&.{ md, "snapshots" });
}

pub fn snapshots_dir(ctx: *const Ctx) ![]const u8 {
    return snapshotsDir(ctx);
}

pub fn dirFor(ctx: *const Ctx, prefix_name: []const u8) ![]const u8 {
    const root = try snapshotsDir(ctx);
    const slug = try registry.dirName(ctx.alloc, prefix_name);
    return ctx.join(&.{ root, slug });
}

pub fn dir_for(ctx: *const Ctx, prefix_name: []const u8) ![]const u8 {
    return dirFor(ctx, prefix_name);
}

pub fn _source(ctx: *const Ctx, prefix: []const u8) !prefsseed.Settings {
    return source(ctx, prefix);
}

pub fn _siblings(ctx: *const Ctx, version_dir: []const u8) ![][]const u8 {
    return siblings(ctx, version_dir);
}

pub fn _stamp(ctx: *const Ctx) ![]const u8 {
    return stamp(ctx);
}

pub fn source(ctx: *const Ctx, prefix: []const u8) !prefsseed.Settings {
    const found = try prefsseed.settingsIn(ctx, prefix);
    if (found.len == 0) return error.NoSettings;
    return found[0];
}

/// Everything beside Settings that belongs in a snapshot: all non-volatile
/// siblings.
pub fn siblings(ctx: *const Ctx, version_dir: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (!ctx.dirExists(version_dir)) return out.toOwnedSlice(ctx.alloc);
    for (try maintenance.listDirSorted(ctx, version_dir)) |name| {
        if (std.mem.eql(u8, name, "Settings")) continue;
        if (std.mem.eql(u8, prefsseed.kindOf(name), prefsseed.VOLATILE)) continue;
        try out.append(ctx.alloc, try ctx.join(&.{ version_dir, name }));
    }
    return out.toOwnedSlice(ctx.alloc);
}

pub fn stamp(ctx: *const Ctx) ![]const u8 {
    if (stamp_override) |s| return ctx.alloc.dupe(u8, s);
    return ctx_mod.compactStamp(ctx.alloc, ctx.nowSecs());
}

pub fn safeLabel(alloc: std.mem.Allocator, label: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, label, " \t\r\n\x0c\x0b");
    var mapped: std.ArrayList(u8) = .empty;
    for (trimmed) |c| {
        if (std.ascii.isAlphanumeric(c) or c == ' ' or c == '.' or c == '_' or c == '-') {
            try mapped.append(alloc, c);
        } else {
            try mapped.append(alloc, '-');
        }
    }
    // Collapse whitespace runs into single hyphens.
    var joined: std.ArrayList(u8) = .empty;
    var in_space = false;
    for (mapped.items) |c| {
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '\x0c' or c == '\x0b') {
            if (!in_space) {
                try joined.append(alloc, '-');
                in_space = true;
            }
        } else {
            try joined.append(alloc, c);
            in_space = false;
        }
    }
    const stripped = std.mem.trim(u8, joined.items, "-.");
    return alloc.dupe(u8, stripped[0..@min(stripped.len, 60)]);
}

pub fn _safe_label(alloc: std.mem.Allocator, label: []const u8) ![]const u8 {
    return safeLabel(alloc, label);
}

fn appendStr(out: *std.ArrayList(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    try ctx_mod.jsonQuote(out, alloc, s);
}

fn writeManifest(
    ctx: *const Ctx,
    path: []const u8,
    prefix: []const u8,
    source_path: []const u8,
    version: []const u8,
    label: []const u8,
    taken: []const u8,
    sibs: []const []const u8,
) !void {
    const alloc = ctx.alloc;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "{\n  \"prefix\": ");
    try appendStr(&out, alloc, prefix);
    try out.appendSlice(alloc, ",\n  \"source\": ");
    try appendStr(&out, alloc, source_path);
    try out.appendSlice(alloc, ",\n  \"version\": ");
    try appendStr(&out, alloc, version);
    try out.appendSlice(alloc, ",\n  \"label\": ");
    try appendStr(&out, alloc, label);
    try out.appendSlice(alloc, ",\n  \"taken\": ");
    try appendStr(&out, alloc, taken);
    try out.appendSlice(alloc, ",\n  \"siblings\": [");
    for (sibs, 0..) |s, i| {
        if (i > 0) try out.appendSlice(alloc, ", ");
        try appendStr(&out, alloc, std.fs.path.basename(s));
    }
    try out.appendSlice(alloc, "]\n}\n");
    try ctx.writeFile(path, out.items, null);
}

pub fn take(
    ctx: *const Ctx,
    prefix_name: []const u8,
    prefix_path: []const u8,
    label: []const u8,
    settings_opt: ?prefsseed.Settings,
) !Snapshot {
    const alloc = ctx.alloc;
    const src = if (settings_opt) |s| s else try source(ctx, prefix_path);
    const st = try stamp(ctx);
    const safe = try safeLabel(alloc, label);
    const base_dir = try dirFor(ctx, prefix_name);
    const dest = if (safe.len > 0)
        try std.fmt.allocPrint(alloc, "{s}/{s}-{s}", .{ base_dir, st, safe })
    else
        try std.fmt.allocPrint(alloc, "{s}/{s}", .{ base_dir, st });
    if (ctx.exists(dest)) return error.NotASnapshot;

    const staging = try std.fmt.allocPrint(alloc, "{s}.taking", .{dest});
    if (ctx.exists(staging)) _ = ctx.removeTree(staging);
    try ctx.makeDir(staging);
    var committed = false;
    errdefer if (!committed) {
        _ = ctx.removeTree(staging);
    };

    const stg_settings = try ctx.join(&.{ staging, "Settings" });
    try maintenance.copyTree(ctx, src.path, stg_settings, .{});

    const version_dir = std.fs.path.dirname(src.path) orelse src.path;
    const sibs = try siblings(ctx, version_dir);
    for (sibs) |entry| {
        const target = try ctx.join(&.{ staging, std.fs.path.basename(entry) });
        try maintenance.copyEntry(ctx, entry, target);
    }

    const manifest_path = try ctx.join(&.{ staging, MANIFEST });
    try writeManifest(ctx, manifest_path, prefix_name, src.path, src.version, safe, st, sibs);

    try ctx.rename(staging, dest);
    committed = true;

    const m = try prefsseed.measure(ctx, dest);
    return .{
        .path = dest,
        .prefix = try alloc.dupe(u8, prefix_name),
        .label = safe,
        .taken = st,
        .version = src.version,
        .files = m.files,
        .bytes = m.bytes,
        .notes = &.{},
    };
}

pub fn readManifest(ctx: *const Ctx, path: []const u8) !Snapshot {
    const alloc = ctx.alloc;
    const p = try ctx.expandHome(path);
    const settings_dir = try ctx.join(&.{ p, "Settings" });
    if (!ctx.dirExists(settings_dir)) return error.NotASnapshot;

    var data: ?std.json.ObjectMap = null;
    const manifest_path = try ctx.join(&.{ p, MANIFEST });
    if (ctx.readFileOrNull(manifest_path, 4 * 1024 * 1024)) |text| {
        if (std.json.parseFromSliceLeaky(std.json.Value, alloc, text, .{})) |val| {
            if (val == .object) data = val.object;
        } else |_| {}
    }
    const empty = data == null or data.?.count() == 0;
    const notes: [][]const u8 = if (empty)
        try alloc.dupe([]const u8, &.{"no usable manifest; which prefix this came from is unknown"})
    else
        &.{};

    const textField = struct {
        fn get(obj: ?std.json.ObjectMap, key: []const u8, fallback: []const u8) []const u8 {
            if (obj) |o| {
                if (o.get(key)) |v| {
                    if (v == .string and v.string.len > 0) return v.string;
                }
            }
            return fallback;
        }
    };
    const base = std.fs.path.basename(p);
    const taken_fallback = if (std.mem.indexOfScalar(u8, base, '-')) |idx| base[0..idx] else base;
    const m = try prefsseed.measure(ctx, p);
    return .{
        .path = p,
        .prefix = try alloc.dupe(u8, textField.get(data, "prefix", "unknown")),
        .label = try alloc.dupe(u8, textField.get(data, "label", "")),
        .taken = try alloc.dupe(u8, textField.get(data, "taken", taken_fallback)),
        .version = try alloc.dupe(u8, textField.get(data, "version", "unknown")),
        .files = m.files,
        .bytes = m.bytes,
        .notes = notes,
    };
}

pub fn read_manifest(ctx: *const Ctx, path: []const u8) !Snapshot {
    return readManifest(ctx, path);
}

fn isStagingName(name: []const u8) bool {
    for (STAGING_SUFFIXES) |suffix| {
        if (std.mem.endsWith(u8, name, suffix)) return true;
    }
    return false;
}

fn listEntries(ctx: *const Ctx, path: []const u8) ![][]const u8 {
    return maintenance.listDirSorted(ctx, path) catch &[_][]const u8{};
}

pub fn listing(ctx: *const Ctx, prefix_name: ?[]const u8) ![]Snapshot {
    const alloc = ctx.alloc;
    var roots: std.ArrayList([]const u8) = .empty;
    if (prefix_name) |pn| {
        try roots.append(alloc, try dirFor(ctx, pn));
    } else {
        const root = try snapshotsDir(ctx);
        for (try listEntries(ctx, root)) |name| {
            const child = try ctx.join(&.{ root, name });
            if (ctx.dirExists(child)) try roots.append(alloc, child);
        }
    }

    var out: std.ArrayList(Snapshot) = .empty;
    for (roots.items) |root| {
        const names = try listEntries(ctx, root);
        // sorted(..., reverse=True): newest names first
        var i: usize = names.len;
        while (i > 0) {
            i -= 1;
            const name = names[i];
            if (isStagingName(name)) continue;
            const path = try ctx.join(&.{ root, name });
            if (!ctx.dirExists(path)) continue;
            if (readManifest(ctx, path)) |snap| {
                try out.append(alloc, snap);
            } else |_| continue;
        }
    }
    std.mem.sort(Snapshot, out.items, {}, struct {
        fn lt(_: void, a: Snapshot, b: Snapshot) bool {
            if (!std.mem.eql(u8, a.taken, b.taken)) return std.mem.lessThan(u8, b.taken, a.taken);
            return std.mem.lessThan(u8, b.path, a.path);
        }
    }.lt);
    return out.toOwnedSlice(alloc);
}

pub const RestorePlan = struct {
    snapshot: Snapshot,
    into_prefix: []const u8,
    into_path: []const u8,
    destination: []const u8,
    crosses_prefixes: bool,
    will_replace: usize,
    will_add: usize,

    pub fn describe(self: *const RestorePlan, alloc: std.mem.Allocator) ![][]const u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "Restore {s} into {s}.", .{
            try self.snapshot.str(alloc),
            self.into_prefix,
        }));
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "{d} file(s) replaced, {d} added, in {s}.", .{
            self.will_replace, self.will_add, self.destination,
        }));
        if (self.crosses_prefixes) {
            try lines.append(alloc, try std.fmt.allocPrint(alloc,
                "This snapshot was taken from {s}, not from {s}. That is allowed and is how settings move between prefixes -- but check it is the one you meant.",
                .{ self.snapshot.prefix, self.into_prefix }));
        }
        if (!std.mem.eql(u8, self.snapshot.version, "unknown")) {
            try lines.append(alloc, try std.fmt.allocPrint(alloc, "Affinity version folder: {s}.", .{self.snapshot.version}));
        }
        for (self.snapshot.notes) |note| try lines.append(alloc, note);
        return lines.toOwnedSlice(alloc);
    }
};

pub fn planRestore(ctx: *const Ctx, snapshot: Snapshot, into_prefix: []const u8, into_path: []const u8) !RestorePlan {
    const into = try ctx.expandHome(into_path);
    const version_opt: ?[]const u8 = if (std.mem.eql(u8, snapshot.version, "unknown")) null else snapshot.version;
    const destination = try prefsseed.destinationFor(ctx, into, version_opt);
    const stand_in = prefsseed.Settings{
        .prefix = snapshot.path,
        .path = try ctx.join(&.{ snapshot.path, "Settings" }),
        .version = snapshot.version,
        .files = snapshot.files,
        .bytes = snapshot.bytes,
        .modified = 0,
    };
    const counts = try prefsseed.plan(ctx, stand_in, destination);
    return .{
        .snapshot = snapshot,
        .into_prefix = try ctx.alloc.dupe(u8, into_prefix),
        .into_path = into,
        .destination = destination,
        .crosses_prefixes = !std.mem.eql(u8, snapshot.prefix, into_prefix),
        .will_replace = counts.replaced.len,
        .will_add = counts.added.len,
    };
}

pub fn plan_restore(ctx: *const Ctx, snapshot: Snapshot, into_prefix: []const u8, into_path: []const u8) !RestorePlan {
    return planRestore(ctx, snapshot, into_prefix, into_path);
}

pub const RestoreOptions = struct {
    snapshot_first: bool = true,
};

pub fn restore(ctx: *const Ctx, plan: RestorePlan, opts: RestoreOptions) ![][]const u8 {
    const alloc = ctx.alloc;
    try maintenance.requireIdle(ctx, plan.into_path);
    var notes: std.ArrayList([]const u8) = .empty;

    const destination = plan.destination;
    const version_dir = std.fs.path.dirname(destination) orelse destination;

    if (opts.snapshot_first) {
        var current: ?prefsseed.Settings = null;
        if (ctx.dirExists(destination)) {
            const m = try prefsseed.measure(ctx, destination);
            current = .{
                .prefix = plan.into_path,
                .path = destination,
                .version = try alloc.dupe(u8, std.fs.path.basename(version_dir)),
                .files = m.files,
                .bytes = m.bytes,
                .modified = m.modified,
            };
        }
        if (take(ctx, plan.into_prefix, plan.into_path, "before-restore", current)) |kept| {
            try notes.append(alloc, try std.fmt.allocPrint(alloc, "Current settings snapshotted as {s}", .{kept.name()}));
        } else |err| switch (err) {
            error.NoSettings => try notes.append(alloc, "Nothing was there to snapshot first"),
            else => return err,
        }
    }

    const staging = try std.fmt.allocPrint(alloc, "{s}.restoring", .{version_dir});
    if (ctx.exists(staging)) _ = ctx.removeTree(staging);
    errdefer _ = ctx.removeTree(staging);

    if (ctx.dirExists(version_dir)) {
        try maintenance.copyTree(ctx, version_dir, staging, .{});
    } else {
        try ctx.makeDir(staging);
    }
    const stg_settings = try ctx.join(&.{ staging, "Settings" });
    if (ctx.exists(stg_settings) or ctx.isSymlink(stg_settings)) {
        if (ctx.dirExists(stg_settings) and !ctx.isSymlink(stg_settings)) {
            _ = ctx.removeTree(stg_settings);
        } else {
            _ = ctx.removeFile(stg_settings);
        }
    }
    try maintenance.copyTree(ctx, try ctx.join(&.{ plan.snapshot.path, "Settings" }), stg_settings, .{});

    var restored: std.ArrayList([]const u8) = .empty;
    const snap_entries = try maintenance.listDirSorted(ctx, plan.snapshot.path);
    for (snap_entries) |entry_name| {
        if (std.mem.eql(u8, entry_name, MANIFEST) or std.mem.eql(u8, entry_name, "Settings")) continue;
        const entry = try ctx.join(&.{ plan.snapshot.path, entry_name });
        const target = try ctx.join(&.{ staging, entry_name });
        if (ctx.exists(target) or ctx.isSymlink(target)) {
            if (ctx.dirExists(target) and !ctx.isSymlink(target)) {
                _ = ctx.removeTree(target);
            } else {
                _ = ctx.removeFile(target);
            }
        }
        try maintenance.copyEntry(ctx, entry, target);
        try restored.append(alloc, try alloc.dupe(u8, entry_name));
    }

    const previous = try std.fmt.allocPrint(alloc, "{s}.replaced-{s}", .{ version_dir, try stamp(ctx) });
    if (std.fs.path.dirname(version_dir)) |parent| try ctx.makeDir(parent);
    if (ctx.exists(version_dir)) {
        try ctx.rename(version_dir, previous);
        try notes.append(alloc, try std.fmt.allocPrint(alloc, "Replaced settings kept at {s}", .{std.fs.path.basename(previous)}));
    }
    try ctx.rename(staging, version_dir);

    try notes.append(alloc, try std.fmt.allocPrint(alloc, "Restored into {s}", .{destination}));
    if (restored.items.len > 0) {
        try notes.append(alloc, try std.fmt.allocPrint(alloc, "Also restored: {s}", .{try std.mem.join(alloc, ", ", restored.items)}));
    }
    return notes.toOwnedSlice(alloc);
}

pub fn remove(ctx: *const Ctx, snapshot: Snapshot) ![]const u8 {
    const path = try maintenance.resolvePath(ctx, snapshot.path);
    const root = try maintenance.resolvePath(ctx, try snapshotsDir(ctx));
    if (!maintenance.isInside(path, root)) return error.NotASnapshot;
    try std.Io.Dir.cwd().deleteTree(ctx.io, path);
    return path;
}

