//! Backups: a frozen copy of a whole prefix, and of the desktop files around it.
//!
//! Port of `AffinityManager/affinity_manager/backups.py`.
//!
//!     <location>/<prefix-slug>-<YYYYmmdd-HHMMSS>[-<label>]/
//!         .affinity-manager-backup   marker, written first
//!         prefix/                    the prefix, copied exactly
//!         host/                      the desktop files, at their paths under $HOME
//!         backup.json                the manifest, written last
//!
//! The directory is built under a `.partial` name and renamed at the end, so an
//! interrupted backup can never be mistaken for one that finished.

const std = @import("std");
const ctx_mod = @import("ctx.zig");
const desktopentry = @import("desktopentry.zig");
const hoststate = @import("hoststate.zig");
const liveness = @import("liveness.zig");
const maintenance = @import("maintenance.zig");
const probe = @import("probe.zig");
const registry = @import("registry.zig");
const settings = @import("settings.zig");
const commands = @import("commands.zig");
const Ctx = ctx_mod.Ctx;

const loc_mod = @import("backups/location.zig");
const mime_mod = @import("backups/mimeapps.zig");

pub const SETTING_DEFAULT_LOCATION = loc_mod.SETTING_DEFAULT_LOCATION;
pub const SETTING_RECENT_LOCATIONS = loc_mod.SETTING_RECENT_LOCATIONS;
pub const RECENT_KEEP = loc_mod.RECENT_KEEP;
pub const ActivityFn = loc_mod.ActivityFn;
pub const FsTypeFn = loc_mod.FsTypeFn;
pub const DiskFn = loc_mod.DiskFn;
pub const RefreshFn = loc_mod.RefreshFn;
pub const stampNow = loc_mod.stampNow;
pub const activity = loc_mod.activity;
pub const requireQuiet = loc_mod.requireQuiet;
pub const require_quiet = loc_mod.require_quiet;
pub const _require_quiet = loc_mod._require_quiet;
pub const physicalDiskForDevice = loc_mod.physicalDiskForDevice;
pub const physicalDisk = loc_mod.physicalDisk;
pub const physical_disk = loc_mod.physical_disk;
pub const filesystemTypeFromMounts = loc_mod.filesystemTypeFromMounts;
pub const filesystemType = loc_mod.filesystemType;
pub const filesystem_type = loc_mod.filesystem_type;
pub const Location = loc_mod.Location;
pub const describeLocation = loc_mod.describeLocation;
pub const describe_location = loc_mod.describe_location;
pub const defaultLocation = loc_mod.defaultLocation;
pub const default_location = loc_mod.default_location;
pub const setDefaultLocation = loc_mod.setDefaultLocation;
pub const set_default_location = loc_mod.set_default_location;
pub const recentLocations = loc_mod.recentLocations;
pub const recent_locations = loc_mod.recent_locations;
pub const rememberLocation = loc_mod.rememberLocation;
pub const _remember_location = loc_mod._remember_location;
pub const candidateLocations = loc_mod.candidateLocations;
pub const candidate_locations = loc_mod.candidate_locations;
pub const Pattern = loc_mod.Pattern;
pub const ProgressFn = maintenance.ProgressFn;
const humanU64 = loc_mod.humanU64;
const homeDir = loc_mod.homeDir;
const underHome = loc_mod.underHome;
const relativeToHome = loc_mod.relativeToHome;
const fileGlobs = loc_mod.fileGlobs;
const globMatch = loc_mod.globMatch;
const globFiles = loc_mod.globFiles;
const launcherFiles = loc_mod.launcherFiles;

pub const MimeEntry = mime_mod.MimeEntry;
pub const MimeSection = mime_mod.MimeSection;
pub const MimeApps = mime_mod.MimeApps;
pub const MimeappsFile = mime_mod.MimeappsFile;
pub const Mimeapps = mime_mod.Mimeapps;
pub const readMimeapps = mime_mod.readMimeapps;
pub const _read_mimeapps = mime_mod._read_mimeapps;
pub const writeMimeapps = mime_mod.writeMimeapps;
pub const _write_mimeapps = mime_mod._write_mimeapps;
const mimeAppsEql = mime_mod.mimeAppsEql;


pub const VERSION = @import("../version.zig").string;
pub const MANIFEST = "backup.json";
pub const MARKER = ".affinity-manager-backup";
pub const PARTIAL = ".partial";
pub const FORMAT = 1;
pub const STAMP = "%Y%m%d-%H%M%S";


pub const BackupError = error{BackupError};
pub const NotABackup = error{NotABackup};
pub const InUse = error{InUse};



// ── the backup itself ────────────────────────────────────────────────────────

pub const HostFile = struct {
    path: []const u8,
    kind: []const u8 = "file",
};

pub const Backup = struct {
    path: []const u8,
    prefix_name: []const u8 = "unknown",
    prefix_path: []const u8 = "",
    label: []const u8 = "",
    taken: []const u8 = "",
    files: usize = 0,
    bytes: u64 = 0,
    host_files: []HostFile = &.{},
    mimeapps: Mimeapps = .{},
    machine: []const u8 = "",
    status: []const u8 = "ok",
    notes: [][]const u8 = &.{},

    pub fn name(self: *const Backup) []const u8 {
        return std.fs.path.basename(self.path);
    }

    pub fn when(self: *const Backup, alloc: std.mem.Allocator) ![]const u8 {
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
        if (self.taken.len > 0) return alloc.dupe(u8, self.taken);
        return alloc.dupe(u8, "?");
    }

    pub fn location(self: *const Backup) []const u8 {
        return std.fs.path.dirname(self.path) orelse self.path;
    }

    pub fn str(self: *const Backup, alloc: std.mem.Allocator) ![]const u8 {
        const w = try self.when(alloc);
        if (self.label.len > 0) {
            return std.fmt.allocPrint(alloc, "{s}, {s} ({s})", .{ self.prefix_name, w, self.label });
        }
        return std.fmt.allocPrint(alloc, "{s}, {s}", .{ self.prefix_name, w });
    }

    pub fn toString(self: *const Backup, alloc: std.mem.Allocator) ![]const u8 {
        return self.str(alloc);
    }
};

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

pub const Measure = struct { files: usize = 0, bytes: u64 = 0 };

fn measureWalk(ctx: *const Ctx, dir_path: []const u8, m: *Measure) void {
    const dir_opt = maintenance.openDirMaybe(ctx, dir_path) orelse return;
    var dir = dir_opt;
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        const child = ctx.join(&.{ dir_path, entry.name }) catch continue;
        const st = std.Io.Dir.cwd().statFile(ctx.io, child, .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .directory) {
            measureWalk(ctx, child, m);
        } else {
            m.files += 1;
            m.bytes += st.size;
        }
    }
}

/// Files and bytes, counting symlinks as themselves -- never followed.
pub fn measure(ctx: *const Ctx, root: []const u8) Measure {
    var m = Measure{};
    measureWalk(ctx, root, &m);
    return m;
}

pub fn _measure(ctx: *const Ctx, root: []const u8) Measure {
    return measure(ctx, root);
}

pub const BackupPlan = struct {
    prefix_name: []const u8,
    source: []const u8,
    dest: []const u8,
    size: u64,
    location: Location,
    include_host: bool,
    label: []const u8,
    stamp: []const u8,

    pub fn partial(self: *const BackupPlan, alloc: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ self.dest, PARTIAL });
    }
};

pub const PlanOptions = struct {
    label: []const u8 = "",
    include_host: bool = true,
    size: ?u64 = null,
};

pub fn planBackup(
    ctx: *const Ctx,
    prefix_name: []const u8,
    prefix_path: []const u8,
    location: []const u8,
    opts: PlanOptions,
) !BackupPlan {
    const alloc = ctx.alloc;
    const src = try ctx.expandHome(prefix_path);
    if (!probe.isPrefix(ctx, src)) return error.NotABackup;
    const loc_path = try ctx.expandHome(location);
    const resolved_loc = maintenance.resolvePath(ctx, loc_path) catch null;
    const resolved_src = maintenance.resolvePath(ctx, src) catch null;
    if (resolved_loc != null and resolved_src != null and maintenance.isInside(resolved_loc.?, resolved_src.?)) {
        return error.BackupError;
    }
    const size = opts.size orelse maintenance.du(ctx, src);
    const loc = try describeLocation(ctx, loc_path, src, "");
    if (!loc.survivesReboot()) return error.BackupError;
    if (!loc.holdsPrefix()) return error.BackupError;
    if (!loc.writable) return error.BackupError;
    if (size > 0 and @as(f64, @floatFromInt(loc.free)) < @as(f64, @floatFromInt(size)) * 1.05) {
        return error.NotEnoughSpace;
    }
    const safe = try safeLabel(alloc, opts.label);
    const stamp = try stampNow(ctx);
    const slug = try registry.dirName(alloc, prefix_name);
    const name = if (safe.len > 0)
        try std.fmt.allocPrint(alloc, "{s}-{s}-{s}", .{ slug, stamp, safe })
    else
        try std.fmt.allocPrint(alloc, "{s}-{s}", .{ slug, stamp });
    const dest = try ctx.join(&.{ loc_path, name });
    const partial_path = try std.fmt.allocPrint(alloc, "{s}{s}", .{ dest, PARTIAL });
    if (ctx.exists(dest) or ctx.exists(partial_path)) return error.BackupError;
    return .{
        .prefix_name = try alloc.dupe(u8, prefix_name),
        .source = src,
        .dest = dest,
        .size = size,
        .location = loc,
        .include_host = opts.include_host,
        .label = safe,
        .stamp = stamp,
    };
}

pub fn plan_backup(ctx: *const Ctx, prefix_name: []const u8, prefix_path: []const u8, location: []const u8, opts: PlanOptions) !BackupPlan {
    return planBackup(ctx, prefix_name, prefix_path, location, opts);
}

pub const HostCapture = struct {
    files: []HostFile = &.{},
    mimeapps: Mimeapps = .{},
};

fn copyHomeFile(ctx: *const Ctx, f: []const u8, into: []const u8) !void {
    const rel = relativeToHome(ctx, f) orelse return;
    const target = try ctx.join(&.{ into, rel });
    if (std.fs.path.dirname(target)) |d| try ctx.makeDir(d);
    try maintenance.copyEntry(ctx, f, target);
}

pub fn _copy_home_file(ctx: *const Ctx, f: []const u8, into: []const u8) !void {
    return copyHomeFile(ctx, f, into);
}

fn captureHost(ctx: *const Ctx, prefix: []const u8, into: []const u8) !HostCapture {
    const alloc = ctx.alloc;
    var captured: std.ArrayList(HostFile) = .empty;
    var seen = std.StringHashMap(void).init(alloc);

    for (try fileGlobs(ctx)) |pat| {
        for (try globFiles(ctx, pat.dir, pat.name)) |f| {
            if (seen.contains(f) or !underHome(ctx, f)) continue;
            try seen.put(f, {});
            try copyHomeFile(ctx, f, into);
            const rel = relativeToHome(ctx, f) orelse continue;
            try captured.append(alloc, .{ .path = try alloc.dupe(u8, rel), .kind = "file" });
        }
    }
    for (try launcherFiles(ctx, prefix)) |f| {
        if (seen.contains(f)) continue;
        try seen.put(f, {});
        try copyHomeFile(ctx, f, into);
        const rel = relativeToHome(ctx, f) orelse continue;
        try captured.append(alloc, .{ .path = try alloc.dupe(u8, rel), .kind = "launcher" });
    }

    var mime_files: std.ArrayList(MimeappsFile) = .empty;
    for (try hoststate.mimeappsFiles(ctx, alloc)) |f| {
        const rel = relativeToHome(ctx, f) orelse continue;
        if (ctx.exists(f)) {
            try mime_files.append(alloc, .{
                .path = try alloc.dupe(u8, rel),
                .present = true,
                .apps = readMimeapps(ctx, f),
            });
        } else {
            try mime_files.append(alloc, .{
                .path = try alloc.dupe(u8, rel),
                .present = false,
                .apps = .{},
            });
        }
    }
    return .{
        .files = try captured.toOwnedSlice(alloc),
        .mimeapps = .{ .files = try mime_files.toOwnedSlice(alloc) },
    };
}

pub fn _capture_host(ctx: *const Ctx, prefix: []const u8, into: []const u8) !HostCapture {
    return captureHost(ctx, prefix, into);
}

fn appendMimeappsJson(out: *std.ArrayList(u8), alloc: std.mem.Allocator, mimeapps: *const Mimeapps) !void {
    try out.append(alloc, '{');
    for (mimeapps.files, 0..) |f, fi| {
        if (fi > 0) try out.append(alloc, ',');
        try out.appendSlice(alloc, "\n      ");
        try ctx_mod.jsonQuote(out, alloc, f.path);
        try out.appendSlice(alloc, ": ");
        if (!f.present) {
            try out.appendSlice(alloc, "null");
            continue;
        }
        try out.append(alloc, '{');
        for (f.apps.sections, 0..) |sec, si| {
            if (si > 0) try out.append(alloc, ',');
            try out.appendSlice(alloc, "\n        ");
            try ctx_mod.jsonQuote(out, alloc, sec.name);
            try out.appendSlice(alloc, ": {");
            for (sec.entries, 0..) |e, ei| {
                if (ei > 0) try out.append(alloc, ',');
                try out.appendSlice(alloc, "\n          ");
                try ctx_mod.jsonQuote(out, alloc, e.key);
                try out.appendSlice(alloc, ": ");
                try ctx_mod.jsonQuote(out, alloc, e.value);
            }
            if (sec.entries.len > 0) try out.appendSlice(alloc, "\n        ");
            try out.append(alloc, '}');
        }
        if (f.apps.sections.len > 0) try out.appendSlice(alloc, "\n      ");
        try out.append(alloc, '}');
    }
    if (mimeapps.files.len > 0) try out.appendSlice(alloc, "\n    ");
    try out.append(alloc, '}');
}

fn hostName(ctx: *const Ctx) []const u8 {
    const raw = ctx.readFileOrNull("/proc/sys/kernel/hostname", 4096) orelse return "unknown";
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return if (trimmed.len > 0) trimmed else "unknown";
}

fn writeBackupManifest(
    ctx: *const Ctx,
    path: []const u8,
    plan: *const BackupPlan,
    files: usize,
    bytes: u64,
    host: HostCapture,
) !void {
    const alloc = ctx.alloc;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "{\n  \"format\": ");
    try out.print(alloc, "{d}", .{FORMAT});
    try out.appendSlice(alloc, ",\n  \"prefix_name\": ");
    try ctx_mod.jsonQuote(&out, alloc, plan.prefix_name);
    try out.appendSlice(alloc, ",\n  \"prefix_path\": ");
    try ctx_mod.jsonQuote(&out, alloc, plan.source);
    try out.appendSlice(alloc, ",\n  \"label\": ");
    try ctx_mod.jsonQuote(&out, alloc, plan.label);
    try out.appendSlice(alloc, ",\n  \"taken\": ");
    try ctx_mod.jsonQuote(&out, alloc, plan.stamp);
    try out.print(alloc, ",\n  \"files\": {d},\n  \"bytes\": {d},\n  \"host_files\": [", .{ files, bytes });
    for (host.files, 0..) |hf, i| {
        if (i > 0) try out.append(alloc, ',');
        try out.appendSlice(alloc, "\n    {\"path\": ");
        try ctx_mod.jsonQuote(&out, alloc, hf.path);
        try out.appendSlice(alloc, ", \"kind\": ");
        try ctx_mod.jsonQuote(&out, alloc, hf.kind);
        try out.append(alloc, '}');
    }
    if (host.files.len > 0) try out.appendSlice(alloc, "\n  ");
    try out.appendSlice(alloc, "],\n  \"mimeapps\": ");
    try appendMimeappsJson(&out, alloc, &host.mimeapps);
    try out.appendSlice(alloc, ",\n  \"machine\": ");
    try ctx_mod.jsonQuote(&out, alloc, hostName(ctx));
    try out.appendSlice(alloc, ",\n  \"manager_version\": ");
    try ctx_mod.jsonQuote(&out, alloc, VERSION);
    try out.appendSlice(alloc, "\n}\n");
    try ctx.writeFile(path, out.items, null);
}

pub const CreateOptions = struct {
    progress: ?ProgressFn = null,
    progress_ctx: ?*anyopaque = null,
};

pub fn create(ctx: *const Ctx, plan: BackupPlan, opts: CreateOptions) !Backup {
    try requireQuiet(ctx, plan.source, false);
    const partial = try plan.partial(ctx.alloc);
    if (ctx.exists(partial)) return error.BackupError;
    try ctx.makeDir(partial);
    try ctx.writeFile(try ctx.join(&.{ partial, MARKER }), try std.fmt.allocPrint(ctx.alloc, "affinity-manager {s}\n", .{VERSION}), null);
    try indexAdd(ctx, partial);
    if (std.fs.path.dirname(plan.dest)) |parent| try rememberLocation(ctx, parent);

    const prefix_copy = try ctx.join(&.{ partial, "prefix" });
    try maintenance.copyTree(ctx, plan.source, prefix_copy, .{
        .progress = opts.progress,
        .progress_ctx = opts.progress_ctx,
        .hard_links = true,
    });

    var host = HostCapture{};
    if (plan.include_host) {
        host = try captureHost(ctx, plan.source, try ctx.join(&.{ partial, "host" }));
    }

    const m = measure(ctx, prefix_copy);
    try writeBackupManifest(ctx, try ctx.join(&.{ partial, MANIFEST }), &plan, m.files, m.bytes, host);
    try ctx.rename(partial, plan.dest);
    try indexDrop(ctx, partial);
    try indexAdd(ctx, plan.dest);
    return read(ctx, plan.dest);
}

// ── reading and listing ──────────────────────────────────────────────────────

fn objGetString(obj: std.json.ObjectMap, key: []const u8, fallback: []const u8) []const u8 {
    if (obj.get(key)) |v| {
        if (v == .string) return v.string;
    }
    return fallback;
}

fn objGetNumber(obj: std.json.ObjectMap, key: []const u8) u64 {
    if (obj.get(key)) |v| {
        if (v == .integer and v.integer >= 0) return @intCast(v.integer);
    }
    return 0;
}

fn parseHostFiles(ctx: *const Ctx, obj: std.json.ObjectMap) ![]HostFile {
    const alloc = ctx.alloc;
    var out: std.ArrayList(HostFile) = .empty;
    const val = obj.get("host_files") orelse return out.toOwnedSlice(alloc);
    if (val != .array) return out.toOwnedSlice(alloc);
    for (val.array.items) |item| {
        if (item != .object) continue;
        const path_val = item.object.get("path") orelse continue;
        if (path_val != .string) continue;
        const kind = if (item.object.get("kind")) |k| if (k == .string) k.string else "file" else "file";
        try out.append(alloc, .{
            .path = try alloc.dupe(u8, path_val.string),
            .kind = try alloc.dupe(u8, kind),
        });
    }
    return out.toOwnedSlice(alloc);
}

fn parseMimeapps(ctx: *const Ctx, obj: std.json.ObjectMap) !Mimeapps {
    const alloc = ctx.alloc;
    var files: std.ArrayList(MimeappsFile) = .empty;
    const val = obj.get("mimeapps") orelse return .{};
    if (val != .object) return .{};
    var it = val.object.iterator();
    while (it.next()) |entry| {
        const rel = try alloc.dupe(u8, entry.key_ptr.*);
        const v = entry.value_ptr.*;
        if (v == .null) {
            try files.append(alloc, .{ .path = rel, .present = false, .apps = .{} });
            continue;
        }
        if (v != .object) continue;
        var sections: std.ArrayList(MimeSection) = .empty;
        var sit = v.object.iterator();
        while (sit.next()) |se| {
            if (se.value_ptr.* != .object) continue;
            var entries: std.ArrayList(MimeEntry) = .empty;
            var eit = se.value_ptr.object.iterator();
            while (eit.next()) |ee| {
                if (ee.value_ptr.* != .string) continue;
                try entries.append(alloc, .{
                    .key = try alloc.dupe(u8, ee.key_ptr.*),
                    .value = try alloc.dupe(u8, ee.value_ptr.string),
                });
            }
            try sections.append(alloc, .{
                .name = try alloc.dupe(u8, se.key_ptr.*),
                .entries = try entries.toOwnedSlice(alloc),
            });
        }
        try files.append(alloc, .{
            .path = rel,
            .present = true,
            .apps = .{ .sections = try sections.toOwnedSlice(alloc) },
        });
    }
    return .{ .files = try files.toOwnedSlice(alloc) };
}

fn guessName(ctx: *const Ctx, p: []const u8) []const u8 {
    const original = std.fs.path.basename(p);
    var base = original;
    if (std.mem.endsWith(u8, base, PARTIAL)) base = base[0 .. base.len - PARTIAL.len];
    var i: usize = 0;
    while (i + 16 <= base.len) : (i += 1) {
        if (base[i] != '-') continue;
        var ok = true;
        for (base[i + 1 .. i + 9]) |c| if (c < '0' or c > '9') {
            ok = false;
            break;
        };
        if (!ok or base[i + 9] != '-') continue;
        for (base[i + 10 .. i + 16]) |c| if (c < '0' or c > '9') {
            ok = false;
            break;
        };
        if (!ok) continue;
        const prefix = base[0..i];
        if (prefix.len == 0) return ctx.alloc.dupe(u8, original) catch original;
        return ctx.alloc.dupe(u8, prefix) catch original;
    }
    return ctx.alloc.dupe(u8, base) catch base;
}

pub fn read(ctx: *const Ctx, path: []const u8) !Backup {
    const alloc = ctx.alloc;
    const p = try ctx.expandHome(path);
    if (!ctx.dirExists(p)) {
        return .{
            .path = p,
            .status = "unreachable",
            .notes = try alloc.dupe([]const u8, &.{"not reachable -- is the disk it is on mounted?"}),
        };
    }
    const marker = try ctx.join(&.{ p, MARKER });
    const manifest = try ctx.join(&.{ p, MANIFEST });
    if (!ctx.exists(marker) and !ctx.exists(manifest)) return error.NotABackup;
    if (std.mem.endsWith(u8, std.fs.path.basename(p), PARTIAL) or !ctx.exists(manifest)) {
        return .{
            .path = p,
            .prefix_name = guessName(ctx, p),
            .status = "partial",
            .notes = try alloc.dupe([]const u8, &.{"did not finish -- safe to delete"}),
        };
    }

    const text = ctx.readFileOrNull(manifest, 16 * 1024 * 1024);
    var data: ?std.json.Value = null;
    if (text) |t| {
        if (std.json.parseFromSliceLeaky(std.json.Value, alloc, t, .{})) |val| {
            if (val == .object) data = val;
        } else |_| {}
    }
    if (data == null) {
        return .{
            .path = p,
            .prefix_name = guessName(ctx, p),
            .status = "damaged",
            .notes = try alloc.dupe([]const u8, &.{"the manifest cannot be read"}),
        };
    }
    const obj = data.?.object;
    return .{
        .path = p,
        .prefix_name = try alloc.dupe(u8, objGetString(obj, "prefix_name", guessName(ctx, p))),
        .prefix_path = try alloc.dupe(u8, objGetString(obj, "prefix_path", "")),
        .label = try alloc.dupe(u8, objGetString(obj, "label", "")),
        .taken = try alloc.dupe(u8, objGetString(obj, "taken", "")),
        .files = @intCast(objGetNumber(obj, "files")),
        .bytes = objGetNumber(obj, "bytes"),
        .host_files = try parseHostFiles(ctx, obj),
        .mimeapps = try parseMimeapps(ctx, obj),
        .machine = try alloc.dupe(u8, objGetString(obj, "machine", "")),
        .status = "ok",
        .notes = &.{},
    };
}

// ── index in the manager directory ───────────────────────────────────────────

pub fn indexPath(ctx: *const Ctx) ![]const u8 {
    const md = try registry.managerDir(ctx);
    return ctx.join(&.{ md, "backups.json" });
}

pub fn _index_path(ctx: *const Ctx) ![]const u8 {
    return indexPath(ctx);
}

pub fn _index(ctx: *const Ctx) ![][]const u8 {
    return indexList(ctx);
}

pub fn _guess_name(ctx: *const Ctx, p: []const u8) []const u8 {
    return guessName(ctx, p);
}

pub fn indexList(ctx: *const Ctx) ![][]const u8 {
    const alloc = ctx.alloc;
    var out: std.ArrayList([]const u8) = .empty;
    const p = try indexPath(ctx);
    const text = ctx.readFileOrNull(p, 16 * 1024 * 1024) orelse return out.toOwnedSlice(alloc);
    const val = std.json.parseFromSliceLeaky(std.json.Value, alloc, text, .{}) catch return out.toOwnedSlice(alloc);
    if (val != .object) return out.toOwnedSlice(alloc);
    const backups = val.object.get("backups") orelse return out.toOwnedSlice(alloc);
    if (backups != .array) return out.toOwnedSlice(alloc);
    for (backups.array.items) |item| {
        if (item == .string) try out.append(alloc, try alloc.dupe(u8, item.string));
    }
    return out.toOwnedSlice(alloc);
}

fn writeIndex(ctx: *const Ctx, paths: []const []const u8) !void {
    const alloc = ctx.alloc;
    var unique: std.ArrayList([]const u8) = .empty;
    for (paths) |p| {
        var seen = false;
        for (unique.items) |u| {
            if (std.mem.eql(u8, u, p)) {
                seen = true;
                break;
            }
        }
        if (!seen) try unique.append(alloc, p);
    }
    std.mem.sort([]const u8, unique.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "{\n  \"version\": 1,\n  \"backups\": [");
    for (unique.items, 0..) |p, i| {
        if (i > 0) try out.append(alloc, ',');
        try out.appendSlice(alloc, "\n    ");
        try ctx_mod.jsonQuote(&out, alloc, p);
    }
    if (unique.items.len > 0) try out.appendSlice(alloc, "\n  ");
    try out.appendSlice(alloc, "]\n}\n");
    try ctx.writeFileAtomic(try indexPath(ctx), out.items, null);
}

pub fn _index_write(ctx: *const Ctx, paths: []const []const u8) !void {
    return writeIndex(ctx, paths);
}

pub fn indexAdd(ctx: *const Ctx, path: []const u8) !void {
    var paths: std.ArrayList([]const u8) = .empty;
    for (try indexList(ctx)) |p| try paths.append(ctx.alloc, p);
    try paths.append(ctx.alloc, path);
    try writeIndex(ctx, paths.items);
}

pub fn indexDrop(ctx: *const Ctx, path: []const u8) !void {
    var paths: std.ArrayList([]const u8) = .empty;
    for (try indexList(ctx)) |p| {
        if (!std.mem.eql(u8, p, path)) try paths.append(ctx.alloc, p);
    }
    try writeIndex(ctx, paths.items);
}

pub fn _index_add(ctx: *const Ctx, path: []const u8) !void {
    return indexAdd(ctx, path);
}

pub fn _index_drop(ctx: *const Ctx, path: []const u8) !void {
    return indexDrop(ctx, path);
}

pub fn listing(ctx: *const Ctx, prefix_name: ?[]const u8) ![]Backup {
    const alloc = ctx.alloc;
    var paths: std.ArrayList([]const u8) = .empty;
    var seen = std.StringHashMap(void).init(alloc);
    for (try indexList(ctx)) |p| {
        if (!seen.contains(p)) {
            try seen.put(p, {});
            try paths.append(alloc, p);
        }
    }
    var locs: std.ArrayList([]const u8) = .empty;
    try locs.append(alloc, try defaultLocation(ctx));
    for (try recentLocations(ctx)) |p| try locs.append(alloc, p);
    for (locs.items) |loc| {
        for (maintenance.listDirSorted(ctx, loc) catch continue) |name| {
            const child = try ctx.join(&.{ loc, name });
            if (!ctx.dirExists(child)) continue;
            const marker = try ctx.join(&.{ child, MARKER });
            const manifest = try ctx.join(&.{ child, MANIFEST });
            if (!ctx.exists(marker) and !ctx.exists(manifest)) continue;
            if (seen.contains(child)) continue;
            try seen.put(child, {});
            try paths.append(alloc, child);
        }
    }

    var out: std.ArrayList(Backup) = .empty;
    for (paths.items) |p| {
        const b = read(ctx, p) catch continue;
        if (prefix_name) |pn| {
            if (!std.mem.eql(u8, b.prefix_name, pn)) continue;
        }
        try out.append(alloc, b);
    }
    std.mem.sort(Backup, out.items, {}, struct {
        fn lt(_: void, a: Backup, b: Backup) bool {
            if (!std.mem.eql(u8, a.taken, b.taken)) return std.mem.lessThan(u8, b.taken, a.taken);
            return std.mem.lessThan(u8, b.name(), a.name());
        }
    }.lt);
    return out.toOwnedSlice(alloc);
}

pub fn verify(ctx: *const Ctx, backup: *const Backup) ![][]const u8 {
    const alloc = ctx.alloc;
    if (!std.mem.eql(u8, backup.status, "ok")) {
        if (backup.notes.len > 0) return alloc.dupe([]const u8, backup.notes);
        return alloc.dupe([]const u8, &.{try std.fmt.allocPrint(alloc, "backup is {s}", .{backup.status})});
    }
    var problems: std.ArrayList([]const u8) = .empty;
    const prefix = try ctx.join(&.{ backup.path, "prefix" });
    if (!probe.isPrefix(ctx, prefix)) {
        return alloc.dupe([]const u8, &.{"the copy of the prefix is missing or incomplete"});
    }
    const m = measure(ctx, prefix);
    if (m.files != backup.files) {
        try problems.append(alloc, try std.fmt.allocPrint(alloc, "{d} files, but {d} were backed up", .{ m.files, backup.files }));
    }
    if (m.bytes != backup.bytes) {
        try problems.append(alloc, try std.fmt.allocPrint(alloc, "{s}, but {s} were backed up", .{
            try humanU64(alloc, m.bytes), try humanU64(alloc, backup.bytes),
        }));
    }
    for (backup.host_files) |hf| {
        if (hf.path.len == 0) continue;
        const p = try ctx.join(&.{ backup.path, "host", hf.path });
        if (!ctx.exists(p) and !ctx.isSymlink(p)) {
            try problems.append(alloc, try std.fmt.allocPrint(alloc, "desktop file missing from the backup: {s}", .{hf.path}));
        }
    }
    return problems.toOwnedSlice(alloc);
}

pub fn remove(ctx: *const Ctx, backup: *const Backup) ![]const u8 {
    const p = backup.path;
    const marker = try ctx.join(&.{ p, MARKER });
    const manifest = try ctx.join(&.{ p, MANIFEST });
    if (!ctx.exists(marker) and !ctx.exists(manifest)) return error.NotABackup;
    try std.Io.Dir.cwd().deleteTree(ctx.io, p);
    try indexDrop(ctx, p);
    return p;
}

// ── restoring ────────────────────────────────────────────────────────────────

pub const RestorePlan = struct {
    backup: Backup,
    target: []const u8,
    restore_prefix: bool,
    restore_host: bool,
    size: u64,
    moved_aside_to: ?[]const u8,
    host_put_back: [][]const u8,
    host_moved_aside: [][]const u8,
    mimeapps_changes: [][]const u8,

    pub fn describe(self: *const RestorePlan, alloc: std.mem.Allocator) ![][]const u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        if (self.restore_prefix) {
            if (self.moved_aside_to) |moved| {
                try lines.append(alloc, try std.fmt.allocPrint(alloc,
                    "The prefix now at {s} is renamed to {s} -- not deleted -- and added to the list so you can launch it or remove it.",
                    .{ self.target, std.fs.path.basename(moved) }));
            }
            try lines.append(alloc, try std.fmt.allocPrint(alloc, "The backup ({s}) is copied to {s}.", .{
                try humanU64(alloc, self.size), self.target,
            }));
        }
        if (self.restore_host) {
            try lines.append(alloc, try std.fmt.allocPrint(alloc, "{d} desktop file(s) put back as they were.", .{self.host_put_back.len}));
            if (self.host_moved_aside.len > 0) {
                var names: std.ArrayList([]const u8) = .empty;
                const take_n = @min(self.host_moved_aside.len, 6);
                for (self.host_moved_aside[0..take_n]) |p| {
                    try names.append(alloc, std.fs.path.basename(p));
                }
                const joined = try std.mem.join(alloc, ", ", names.items);
                try lines.append(alloc, try std.fmt.allocPrint(alloc, "{d} file(s) that appeared since the backup are moved aside: {s}{s}", .{
                    self.host_moved_aside.len, joined, if (self.host_moved_aside.len > 6) "…" else "",
                }));
            }
            if (self.mimeapps_changes.len > 0) {
                const take_n = @min(self.mimeapps_changes.len, 6);
                const joined = try std.mem.join(alloc, "; ", self.mimeapps_changes[0..take_n]);
                try lines.append(alloc, try std.fmt.allocPrint(alloc, "Document associations: {s}", .{joined}));
            }
            try lines.append(alloc, "Anything replaced is kept in the manager's restores folder, so this can be undone the same way.");
        }
        return lines.toOwnedSlice(alloc);
    }
};

fn formatDateHourMin(alloc: std.mem.Allocator, secs: i64) ![]const u8 {
    if (secs < 0) return alloc.dupe(u8, "1970-01-01 0000");
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(secs) };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(alloc, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}{d:0>2}", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
    });
}

/// A list name for the prefix a restore replaced (valid under registry names).
pub fn asideName(ctx: *const Ctx, prefix_name: []const u8, when_secs: ?i64) ![]const u8 {
    const alloc = ctx.alloc;
    const secs = when_secs orelse ctx.nowSecs();
    const suffix = try std.fmt.allocPrint(alloc, " before restore {s}", .{try formatDateHourMin(alloc, secs)});
    var cleaned: std.ArrayList(u8) = .empty;
    for (prefix_name) |c| {
        if (std.ascii.isAlphanumeric(c) or c == ' ' or c == '.' or c == '_' or c == '-') {
            try cleaned.append(alloc, c);
        } else {
            try cleaned.append(alloc, '-');
        }
    }
    var base = std.mem.trim(u8, cleaned.items, " .-_");
    if (base.len == 0) base = "Prefix";
    const max_len: usize = if (suffix.len < 64) 64 - suffix.len else 0;
    const cut = base[0..@min(base.len, max_len)];
    const trimmed = std.mem.trimEnd(u8, cut, " .-_");
    return std.fmt.allocPrint(alloc, "{s}{s}", .{ trimmed, suffix });
}

pub fn aside_name(ctx: *const Ctx, prefix_name: []const u8, when_secs: ?i64) ![]const u8 {
    return asideName(ctx, prefix_name, when_secs);
}

fn currentHostFiles(ctx: *const Ctx) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (try fileGlobs(ctx)) |pat| {
        for (try globFiles(ctx, pat.dir, pat.name)) |f| {
            if (!underHome(ctx, f)) continue;
            const rel = relativeToHome(ctx, f) orelse continue;
            var seen = false;
            for (out.items) |existing| {
                if (std.mem.eql(u8, existing, rel)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) try out.append(ctx.alloc, rel);
        }
    }
    return out.toOwnedSlice(ctx.alloc);
}

pub fn _current_host_files(ctx: *const Ctx) ![][]const u8 {
    return currentHostFiles(ctx);
}

pub const PlanRestoreOptions = struct {
    restore_prefix: bool = true,
    restore_host: bool = true,
    target: ?[]const u8 = null,
};

pub fn planRestore(ctx: *const Ctx, backup: Backup, opts: PlanRestoreOptions) !RestorePlan {
    const alloc = ctx.alloc;
    if (!std.mem.eql(u8, backup.status, "ok")) return error.NotABackup;
    const target_raw: []const u8 = if (opts.target) |t| (if (t.len > 0) t else backup.prefix_path) else backup.prefix_path;
    if (target_raw.len == 0 or std.mem.eql(u8, target_raw, ".")) return error.BackupError;
    const target = try ctx.expandHome(target_raw);

    var moved: ?[]const u8 = null;
    if (opts.restore_prefix and ctx.exists(target)) {
        moved = try std.fmt.allocPrint(alloc, "{s}.before-restore-{s}", .{ target, try stampNow(ctx) });
    }
    if (opts.restore_prefix) {
        var where = std.fs.path.dirname(target) orelse target;
        while (!ctx.exists(where)) {
            const parent = std.fs.path.dirname(where) orelse break;
            if (std.mem.eql(u8, parent, where)) break;
            where = parent;
        }
        const free = maintenance.freeSpace(ctx, where) orelse 0;
        if (backup.bytes > 0 and @as(f64, @floatFromInt(free)) < @as(f64, @floatFromInt(backup.bytes)) * 1.05) {
            return error.NotEnoughSpace;
        }
    }

    var put_back: std.ArrayList([]const u8) = .empty;
    if (opts.restore_host) {
        for (backup.host_files) |hf| {
            if (hf.path.len > 0) try put_back.append(alloc, hf.path);
        }
    }

    var captured_files = std.StringHashMap(void).init(alloc);
    for (backup.host_files) |hf| {
        if (std.mem.eql(u8, hf.kind, "file")) try captured_files.put(hf.path, {});
    }
    var moved_aside_list: std.ArrayList([]const u8) = .empty;
    if (opts.restore_host) {
        for (try currentHostFiles(ctx)) |rel| {
            if (!captured_files.contains(rel)) try moved_aside_list.append(alloc, rel);
        }
        std.mem.sort([]const u8, moved_aside_list.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
    }

    var changes: std.ArrayList([]const u8) = .empty;
    if (opts.restore_host) {
        for (backup.mimeapps.files) |mf| {
            const now_it = readMimeapps(ctx, try ctx.join(&.{ homeDir(ctx), mf.path }));
            const wanted: MimeApps = if (mf.present) mf.apps else .{};
            if (!mimeAppsEql(&wanted, &now_it)) {
                try changes.append(alloc, try std.fmt.allocPrint(alloc,
                    "the Affinity entries in {s} go back to how they were; every other association in it is left as you have it now",
                    .{std.fs.path.basename(mf.path)}));
            }
        }
    }

    return .{
        .backup = backup,
        .target = target,
        .restore_prefix = opts.restore_prefix,
        .restore_host = opts.restore_host,
        .size = backup.bytes,
        .moved_aside_to = moved,
        .host_put_back = try put_back.toOwnedSlice(alloc),
        .host_moved_aside = try moved_aside_list.toOwnedSlice(alloc),
        .mimeapps_changes = try changes.toOwnedSlice(alloc),
    };
}

pub fn plan_restore(ctx: *const Ctx, backup: Backup, opts: PlanRestoreOptions) !RestorePlan {
    return planRestore(ctx, backup, opts);
}

pub const RestoreOptions = struct {
    progress: ?ProgressFn = null,
    progress_ctx: ?*anyopaque = null,
};

pub fn restore(ctx: *const Ctx, plan: RestorePlan, opts: RestoreOptions) ![][]const u8 {
    const alloc = ctx.alloc;
    var notes: std.ArrayList([]const u8) = .empty;
    if (plan.restore_prefix) {
        try requireQuiet(ctx, plan.target, true);
        const staging = try std.fmt.allocPrint(alloc, "{s}.restoring", .{plan.target});
        if (ctx.exists(staging)) _ = ctx.removeTree(staging);
        maintenance.copyTree(ctx, try ctx.join(&.{ plan.backup.path, "prefix" }), staging, .{
            .progress = opts.progress,
            .progress_ctx = opts.progress_ctx,
            .hard_links = true,
        }) catch |err| {
            _ = ctx.removeTree(staging);
            return err;
        };
        if (ctx.exists(plan.target)) {
            const moved = plan.moved_aside_to orelse try std.fmt.allocPrint(alloc, "{s}.before-restore-{s}", .{ plan.target, try stampNow(ctx) });
            ctx.rename(plan.target, moved) catch |err| {
                _ = ctx.removeTree(staging);
                return err;
            };
            try notes.append(alloc, try std.fmt.allocPrint(alloc, "The prefix that was there is now {s}", .{moved}));
        }
        try ctx.rename(staging, plan.target);
        try notes.append(alloc, try std.fmt.allocPrint(alloc, "Restored {s} from {s}", .{
            plan.target, try plan.backup.str(alloc),
        }));
    }
    if (plan.restore_host) {
        const host_notes = try restoreHost(ctx, &plan);
        for (host_notes) |n| try notes.append(alloc, n);
    }
    return notes.toOwnedSlice(alloc);
}

fn moveEntry(ctx: *const Ctx, src: []const u8, dst: []const u8) !void {
    if (std.fs.path.dirname(dst)) |d| try ctx.makeDir(d);
    ctx.rename(src, dst) catch {
        try maintenance.copyEntry(ctx, src, dst);
        if (ctx.isSymlink(src) or ctx.fileExists(src)) {
            _ = ctx.removeFile(src);
        } else {
            _ = ctx.removeTree(src);
        }
    };
}

pub fn restoreHost(ctx: *const Ctx, plan: *const RestorePlan) ![][]const u8 {
    const alloc = ctx.alloc;
    const md = try registry.managerDir(ctx);
    const aside = try ctx.join(&.{ md, "restores", try stampNow(ctx) });
    var notes: std.ArrayList([]const u8) = .empty;
    const home = homeDir(ctx);

    const KeepCtx = struct {
        ctx: *const Ctx,
        aside: []const u8,
        home: []const u8,
        fn keep(self: @This(), rel: []const u8) !void {
            const current = try self.ctx.join(&.{ self.home, rel });
            if (!self.ctx.exists(current) and !self.ctx.isSymlink(current)) return;
            const target = try self.ctx.join(&.{ self.aside, rel });
            if (std.fs.path.dirname(target)) |d| try self.ctx.makeDir(d);
            try moveEntry(self.ctx, current, target);
        }
    };
    const keeper = KeepCtx{ .ctx = ctx, .aside = aside, .home = home };

    for (plan.host_moved_aside) |rel| {
        try keeper.keep(rel);
        try notes.append(alloc, try std.fmt.allocPrint(alloc, "moved aside: {s}", .{rel}));
    }
    for (plan.host_put_back) |rel| {
        const source = try ctx.join(&.{ plan.backup.path, "host", rel });
        if (!ctx.exists(source) and !ctx.isSymlink(source)) {
            try notes.append(alloc, try std.fmt.allocPrint(alloc, "missing from the backup, left as it is: {s}", .{rel}));
            continue;
        }
        try keeper.keep(rel);
        const target = try ctx.join(&.{ home, rel });
        if (std.fs.path.dirname(target)) |d| try ctx.makeDir(d);
        try maintenance.copyEntry(ctx, source, target);
        try notes.append(alloc, try std.fmt.allocPrint(alloc, "put back: {s}", .{rel}));
    }
    for (plan.backup.mimeapps.files) |mf| {
        const path = try ctx.join(&.{ home, mf.path });
        const wanted: MimeApps = if (mf.present) mf.apps else .{};
        const now_it = readMimeapps(ctx, path);
        if (mimeAppsEql(&wanted, &now_it)) continue;
        if (ctx.exists(path)) {
            const target = try ctx.join(&.{ aside, mf.path });
            if (std.fs.path.dirname(target)) |d| try ctx.makeDir(d);
            try maintenance.copyEntry(ctx, path, target);
        }
        const wnotes = try writeMimeapps(ctx, path, &wanted);
        for (wnotes) |n| try notes.append(alloc, n);
    }
    refreshDatabases(ctx);
    if (ctx.exists(aside)) {
        try notes.append(alloc, try std.fmt.allocPrint(alloc, "Everything replaced is kept in {s}", .{aside}));
    }
    return notes.toOwnedSlice(alloc);
}

pub fn _restore_host(ctx: *const Ctx, plan: *const RestorePlan) ![][]const u8 {
    return restoreHost(ctx, plan);
}

pub fn refreshDatabases(ctx: *const Ctx) void {
    if (loc_mod.refresh_databases_fn) |f| {
        f(ctx);
        return;
    }
    desktopentry.refreshMenu(ctx);
    const mime = hoststate.mimePackagesDir(ctx) catch return;
    const root_dir = std.fs.path.dirname(mime) orelse return;
    if (!ctx.dirExists(root_dir)) return;
    const exe = (commands.which(ctx, ctx.alloc, "update-mime-database") catch null) orelse return;
    const argv = [_][]const u8{ exe, root_dir };
    const spawn_opts: std.process.SpawnOptions = .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    };
    var child = std.process.spawn(ctx.io, spawn_opts) catch return;
    _ = child.wait(ctx.io) catch {};
}

pub fn _refresh_databases(ctx: *const Ctx) void {
    refreshDatabases(ctx);
}

