//! Backup locations: disk/filesystem probing, settings keys, and host-file globs.

const std = @import("std");
const ctx_mod = @import("../ctx.zig");
const desktopentry = @import("../desktopentry.zig");
const hoststate = @import("../hoststate.zig");
const liveness = @import("../liveness.zig");
const maintenance = @import("../maintenance.zig");
const probe = @import("../probe.zig");
const registry = @import("../registry.zig");
const settings = @import("../settings.zig");
const commands = @import("../commands.zig");
const Ctx = ctx_mod.Ctx;

pub const SETTING_DEFAULT_LOCATION = "backup_location";
pub const SETTING_RECENT_LOCATIONS = "backup_recent_locations";
pub const RECENT_KEEP = 5;

pub var stamp_override: ?[]const u8 = null;
pub var mounts_path: []const u8 = "/proc/self/mounts";
pub var sys_dev_block_root: []const u8 = "/sys/dev/block";

pub const ActivityFn = *const fn (*const Ctx, []const u8) anyerror!liveness.Activity;
pub var activity_fn: ?ActivityFn = null;

pub const FsTypeFn = *const fn (*const Ctx, []const u8) ?[]const u8;
pub var filesystem_type_fn: ?FsTypeFn = null;

pub const DiskFn = *const fn (*const Ctx, []const u8) ?[]const u8;
pub var physical_disk_fn: ?DiskFn = null;

pub const RefreshFn = *const fn (*const Ctx) void;
pub var refresh_databases_fn: ?RefreshFn = null;

pub const ProgressFn = maintenance.ProgressFn;

pub fn stampNow(ctx: *const Ctx) ![]const u8 {
    if (stamp_override) |s| return ctx.alloc.dupe(u8, s);
    return ctx_mod.compactStamp(ctx.alloc, ctx.nowSecs());
}

pub fn humanU64(alloc: std.mem.Allocator, value: u64) ![]const u8 {
    const clamped: i64 = @intCast(@min(value, @as(u64, std.math.maxInt(i64))));
    return probe.humanSize(alloc, clamped);
}

// ── which processes are using a prefix ───────────────────────────────────────

pub fn activity(ctx: *const Ctx, prefix: []const u8) !liveness.Activity {
    if (activity_fn) |f| return f(ctx, prefix);
    return liveness.scan(ctx, prefix, "/proc");
}

pub fn requireQuiet(ctx: *const Ctx, prefix: []const u8, replacing: bool) !void {
    const now = try activity(ctx, prefix);
    const st = now.state();
    if (std.mem.eql(u8, st, liveness.RUNNING)) return error.InUse;
    if (replacing and std.mem.eql(u8, st, liveness.LEFTOVERS)) return error.InUse;
}

pub fn require_quiet(ctx: *const Ctx, prefix: []const u8, replacing: bool) !void {
    return requireQuiet(ctx, prefix, replacing);
}

pub fn _require_quiet(ctx: *const Ctx, prefix: []const u8, replacing: bool) !void {
    return requireQuiet(ctx, prefix, replacing);
}

// ── locations ────────────────────────────────────────────────────────────────

/// Resolve a /sys/dev/block/<major>:<minor> node to its disk name. Split out
/// so tests can point `sys_dev_block_root` at a fake tree.
pub fn physicalDiskForDevice(ctx: *const Ctx, major: u32, minor: u32, sys_root: []const u8) ?[]const u8 {
    const node = std.fmt.allocPrint(ctx.alloc, "{s}/{d}:{d}", .{ sys_root, major, minor }) catch return null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.cwd().realPathFile(ctx.io, node, &buf) catch return null;
    const real = ctx.alloc.dupe(u8, buf[0..n]) catch return null;
    const partition = ctx.join(&.{ real, "partition" }) catch return null;
    if (ctx.exists(partition)) {
        const parent = std.fs.path.dirname(real) orelse return null;
        return ctx.alloc.dupe(u8, std.fs.path.basename(parent)) catch null;
    }
    return ctx.alloc.dupe(u8, std.fs.path.basename(real)) catch null;
}

/// The block device a path's filesystem lives on, as a disk ("nvme0n1",
/// "sda") rather than a partition. Null when it cannot be told.
pub fn physicalDisk(ctx: *const Ctx, path: []const u8) ?[]const u8 {
    if (physical_disk_fn) |f| return f(ctx, path);
    var p = ctx.expandHome(path) catch return null;
    while (!ctx.exists(p)) {
        const parent = std.fs.path.dirname(p) orelse break;
        if (std.mem.eql(u8, parent, p)) break;
        p = parent;
    }
    const dev = maintenance.deviceOf(ctx, p) orelse return null;
    return physicalDiskForDevice(ctx, dev.major, dev.minor, sys_dev_block_root);
}

pub fn physical_disk(ctx: *const Ctx, path: []const u8) ?[]const u8 {
    return physicalDisk(ctx, path);
}

pub const NO_SYMLINKS = [_][]const u8{ "vfat", "msdos", "exfat", "fat", "umsdos" };
pub const SHAKY = [_][]const u8{ "ntfs", "ntfs3", "fuseblk" };
pub const IN_MEMORY = [_][]const u8{ "tmpfs", "ramfs" };

fn inList(list: []const []const u8, value: []const u8) bool {
    for (list) |v| if (std.mem.eql(u8, v, value)) return true;
    return false;
}

fn unescapeMount(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 3 < s.len and
            s[i + 1] >= '0' and s[i + 1] <= '7' and
            s[i + 2] >= '0' and s[i + 2] <= '7' and
            s[i + 3] >= '0' and s[i + 3] <= '7')
        {
            const val: u8 = ((s[i + 1] - '0') << 6) | ((s[i + 2] - '0') << 3) | (s[i + 3] - '0');
            try out.append(alloc, val);
            i += 4;
        } else {
            try out.append(alloc, s[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

pub fn filesystemTypeFromMounts(ctx: *const Ctx, real: []const u8, text: []const u8) !?[]const u8 {
    var best: []const u8 = "";
    var kind: ?[]const u8 = null;
    var line_it = std.mem.splitScalar(u8, text, '\n');
    while (line_it.next()) |line| {
        var toks = std.mem.tokenizeAny(u8, line, " \t\r");
        _ = toks.next() orelse continue;
        const point_raw = toks.next() orelse continue;
        const fstype = toks.next() orelse continue;
        const point = try unescapeMount(ctx.alloc, point_raw);
        var matches = std.mem.eql(u8, real, point);
        if (!matches) {
            var trimmed = point;
            while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') trimmed = trimmed[0 .. trimmed.len - 1];
            if (trimmed.len == 0) {
                matches = real.len > 0 and real[0] == '/';
            } else if (real.len > trimmed.len and std.mem.startsWith(u8, real, trimmed) and real[trimmed.len] == '/') {
                matches = true;
            }
        }
        if (matches and point.len > best.len) {
            best = point;
            kind = try ctx.alloc.dupe(u8, fstype);
        }
    }
    return kind;
}

/// The type of the filesystem a path is on, from /proc/self/mounts.
pub fn filesystemType(ctx: *const Ctx, path: []const u8) ?[]const u8 {
    if (filesystem_type_fn) |f| return f(ctx, path);
    var p = ctx.expandHome(path) catch return null;
    while (!ctx.exists(p)) {
        const parent = std.fs.path.dirname(p) orelse break;
        if (std.mem.eql(u8, parent, p)) break;
        p = parent;
    }
    const real = maintenance.resolvePath(ctx, p) catch return null;
    const text = ctx.readFileOrNull(mounts_path, 8 * 1024 * 1024) orelse return null;
    return filesystemTypeFromMounts(ctx, real, text) catch null;
}

pub fn filesystem_type(ctx: *const Ctx, path: []const u8) ?[]const u8 {
    return filesystemType(ctx, path);
}

fn isWritablePath(ctx: *const Ctx, path: []const u8) bool {
    const z = ctx.alloc.dupeSentinel(u8, path, 0) catch return false;
    var st: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(std.posix.AT.FDCWD, z.ptr, 0, .BASIC_STATS, &st);
    if (std.os.linux.errno(rc) != .SUCCESS) return false;
    const euid = std.os.linux.geteuid();
    if (euid == 0) return true;
    if (st.uid == euid) return (st.mode & 0o200) != 0;
    if (st.gid == std.os.linux.getegid()) return (st.mode & 0o020) != 0;
    return (st.mode & 0o002) != 0;
}

fn pathUid(ctx: *const Ctx, path: []const u8) ?u32 {
    const z = ctx.alloc.dupeSentinel(u8, path, 0) catch return null;
    var st: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(std.posix.AT.FDCWD, z.ptr, 0, .BASIC_STATS, &st);
    if (std.os.linux.errno(rc) != .SUCCESS) return null;
    return st.uid;
}

fn ownerName(ctx: *const Ctx, path: []const u8) []const u8 {
    const uid = pathUid(ctx, path) orelse return "another user";
    const raw = ctx.readFileOrNull("/etc/passwd", 1024 * 1024) orelse return "another user";
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ':');
        const name = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const uid_s = fields.next() orelse continue;
        const parsed = std.fmt.parseInt(u32, uid_s, 10) catch continue;
        if (parsed == uid) return name;
    }
    return "another user";
}

pub const Location = struct {
    path: []const u8,
    free: u64,
    exists: bool,
    writable: bool,
    same_disk: ?bool,
    disk: ?[]const u8,
    why: []const u8 = "",
    fstype: ?[]const u8 = null,
    blocker: ?[]const u8 = null,

    pub fn holdsPrefix(self: *const Location) bool {
        if (self.fstype) |ft| return !inList(&NO_SYMLINKS, ft);
        return true;
    }

    pub fn survivesReboot(self: *const Location) bool {
        if (self.fstype) |ft| return !inList(&IN_MEMORY, ft);
        return true;
    }

    pub fn usable(self: *const Location) bool {
        return self.writable and self.holdsPrefix() and self.survivesReboot();
    }

    pub fn describe(self: *const Location, ctx: *const Ctx, alloc: std.mem.Allocator, needed: u64) ![]const u8 {
        var bits: std.ArrayList([]const u8) = .empty;
        if (!self.exists) try bits.append(alloc, "will be created");
        try bits.append(alloc, try std.fmt.allocPrint(alloc, "{s} free", .{try humanU64(alloc, self.free)}));
        if (@as(f64, @floatFromInt(self.free)) < @as(f64, @floatFromInt(needed)) * 1.05) {
            try bits.append(alloc, try std.fmt.allocPrint(alloc, "NOT ENOUGH -- needs {s}", .{try humanU64(alloc, needed)}));
        }
        if (self.same_disk) |same| {
            if (same) {
                try bits.append(alloc, "same physical disk as the prefix: protects against mistakes, not against the disk failing");
            } else {
                try bits.append(alloc, try std.fmt.allocPrint(alloc, "a different disk ({s})", .{self.disk orelse "unknown"}));
            }
        }
        if (!self.survivesReboot()) {
            try bits.append(alloc, try std.fmt.allocPrint(alloc, "IN MEMORY ({s}) -- gone at the next reboot", .{self.fstype orelse "unknown"}));
        }
        if (!self.holdsPrefix()) {
            try bits.append(alloc, try std.fmt.allocPrint(alloc, "CANNOT HOLD A PREFIX -- {s} stores no symlinks, and every drive letter in a prefix is one", .{self.fstype orelse "unknown"}));
        } else if (self.fstype) |ft| {
            if (inList(&SHAKY, ft)) {
                try bits.append(alloc, try std.fmt.allocPrint(alloc, "{s}: symlinks and permissions may not survive the round trip", .{ft}));
            }
        }
        if (!self.writable) {
            const blocker = self.blocker orelse self.path;
            try bits.append(alloc, try std.fmt.allocPrint(alloc, "not writable: {s} belongs to {s} -- choose a folder of yours inside it", .{
                blocker, ownerName(ctx, blocker),
            }));
        }
        return std.mem.join(alloc, "; ", bits.items);
    }
};

pub fn describeLocation(ctx: *const Ctx, path: []const u8, prefix: []const u8, why: []const u8) !Location {
    const p = try ctx.expandHome(path);
    var probe_at = p;
    while (!ctx.exists(probe_at)) {
        const parent = std.fs.path.dirname(probe_at) orelse break;
        if (std.mem.eql(u8, parent, probe_at)) break;
        probe_at = parent;
    }
    const free = maintenance.freeSpace(ctx, probe_at) orelse 0;
    const mine = physicalDisk(ctx, prefix);
    const theirs = physicalDisk(ctx, p);
    const same: ?bool = if (mine == null or theirs == null) null else std.mem.eql(u8, mine.?, theirs.?);
    return .{
        .path = p,
        .free = free,
        .exists = ctx.dirExists(p),
        .writable = isWritablePath(ctx, probe_at),
        .same_disk = same,
        .disk = theirs,
        .why = why,
        .fstype = filesystemType(ctx, p),
        .blocker = probe_at,
    };
}

pub fn describe_location(ctx: *const Ctx, path: []const u8, prefix: []const u8, why: []const u8) !Location {
    return describeLocation(ctx, path, prefix, why);
}

// Raw settings access: settings.zig's Value cannot represent the recent
// locations array, so these two keys are read/written as JSON directly while
// preserving every other setting.
fn readSettingsRoot(ctx: *const Ctx) ?std.json.Value {
    const p = settings.path(ctx) catch return null;
    const text = ctx.readFileOrNull(p, 16 * 1024 * 1024) orelse return null;
    const val = std.json.parseFromSliceLeaky(std.json.Value, ctx.alloc, text, .{}) catch return null;
    if (val != .object) return null;
    return val;
}

fn writeSettingsRoot(ctx: *const Ctx, root: std.json.Value) !void {
    const p = try settings.path(ctx);
    const text = try std.fmt.allocPrint(ctx.alloc, "{f}\n", .{std.json.fmt(root, .{ .whitespace = .indent_2 })});
    try ctx.writeFileAtomic(p, text, null);
}

fn settingsRootObject(ctx: *const Ctx) !std.json.Value {
    if (readSettingsRoot(ctx)) |root| return root;
    return .{ .object = std.json.ObjectMap.empty };
}

pub fn defaultLocation(ctx: *const Ctx) ![]const u8 {
    if (readSettingsRoot(ctx)) |root| {
        if (root.object.get(SETTING_DEFAULT_LOCATION)) |v| {
            if (v == .string and v.string.len > 0) return ctx.expandHome(v.string);
        }
    }
    const base = try registry.baseDir(ctx);
    return ctx.join(&.{ base, "Backups" });
}

pub fn default_location(ctx: *const Ctx) ![]const u8 {
    return defaultLocation(ctx);
}

pub fn setDefaultLocation(ctx: *const Ctx, path: []const u8) !void {
    var root = try settingsRootObject(ctx);
    const expanded = try ctx.expandHome(path);
    try root.object.put(ctx.alloc, SETTING_DEFAULT_LOCATION, .{ .string = try ctx.alloc.dupe(u8, expanded) });
    try writeSettingsRoot(ctx, root);
}

pub fn set_default_location(ctx: *const Ctx, path: []const u8) !void {
    return setDefaultLocation(ctx, path);
}

pub fn recentLocations(ctx: *const Ctx) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const root = readSettingsRoot(ctx) orelse return out.toOwnedSlice(ctx.alloc);
    const val = root.object.get(SETTING_RECENT_LOCATIONS) orelse return out.toOwnedSlice(ctx.alloc);
    if (val != .array) return out.toOwnedSlice(ctx.alloc);
    for (val.array.items) |item| {
        if (item == .string) try out.append(ctx.alloc, try ctx.alloc.dupe(u8, item.string));
    }
    return out.toOwnedSlice(ctx.alloc);
}

pub fn recent_locations(ctx: *const Ctx) ![][]const u8 {
    return recentLocations(ctx);
}

pub fn rememberLocation(ctx: *const Ctx, path: []const u8) !void {
    const path_s = try ctx.expandHome(path);
    var paths: std.ArrayList([]const u8) = .empty;
    try paths.append(ctx.alloc, path_s);
    for (try recentLocations(ctx)) |old| {
        if (std.mem.eql(u8, old, path_s)) continue;
        if (paths.items.len >= RECENT_KEEP) break;
        try paths.append(ctx.alloc, old);
    }
    var arr: std.ArrayList(std.json.Value) = .empty;
    for (paths.items) |p| try arr.append(ctx.alloc, .{ .string = p });
    var root = try settingsRootObject(ctx);
    try root.object.put(ctx.alloc, SETTING_RECENT_LOCATIONS, .{ .array = arr });
    try writeSettingsRoot(ctx, root);
}

pub fn _remember_location(ctx: *const Ctx, path: []const u8) !void {
    return rememberLocation(ctx, path);
}

pub fn candidateLocations(ctx: *const Ctx, prefix: []const u8) ![]Location {
    const alloc = ctx.alloc;
    var out: std.ArrayList(Location) = .empty;
    var seen = std.StringHashMap(void).init(alloc);
    const def = try defaultLocation(ctx);
    try out.append(alloc, try describeLocation(ctx, def, prefix, "default"));
    try seen.put(def, {});
    for (try recentLocations(ctx)) |p| {
        if (seen.contains(p)) continue;
        try seen.put(p, {});
        try out.append(alloc, try describeLocation(ctx, p, prefix, "used before"));
    }
    return out.toOwnedSlice(alloc);
}

pub fn candidate_locations(ctx: *const Ctx, prefix: []const u8) ![]Location {
    return candidateLocations(ctx, prefix);
}

// ── the desktop files around a prefix ────────────────────────────────────────

pub fn homeDir(ctx: *const Ctx) []const u8 {
    var h = ctx.home;
    while (h.len > 1 and h[h.len - 1] == '/') h = h[0 .. h.len - 1];
    return h;
}

pub fn underHome(ctx: *const Ctx, path: []const u8) bool {
    return relativeToHome(ctx, path) != null;
}

pub fn relativeToHome(ctx: *const Ctx, path: []const u8) ?[]const u8 {
    const h = homeDir(ctx);
    if (std.mem.eql(u8, path, h)) return "";
    if (path.len > h.len and std.mem.startsWith(u8, path, h) and path[h.len] == '/') {
        return path[h.len + 1 ..];
    }
    return null;
}

pub const Pattern = struct { dir: []const u8, name: []const u8 };

pub fn fileGlobs(ctx: *const Ctx) ![]Pattern {
    const apps = try hoststate.applicationsDir(ctx);
    const mime = try hoststate.mimePackagesDir(ctx);
    _ = hoststate.iconsDir(ctx) catch {};
    var out: std.ArrayList(Pattern) = .empty;
    // Python _file_globs: only desktop entries and MIME XMLs — icons are not
    // part of a backup's host capture.
    try out.append(ctx.alloc, .{ .dir = apps, .name = "Affinity.desktop" });
    try out.append(ctx.alloc, .{ .dir = apps, .name = "wine-extension-*.desktop" });
    try out.append(ctx.alloc, .{ .dir = try ctx.join(&.{ apps, "wine", "Programs" }), .name = "Affinity.desktop" });
    try out.append(ctx.alloc, .{ .dir = mime, .name = "x-wine-extension-*.xml" });
    try out.append(ctx.alloc, .{ .dir = mime, .name = "affinity-*.xml" });
    return out.toOwnedSlice(ctx.alloc);
}

pub fn globMatch(pattern: []const u8, name: []const u8) bool {
    var pi: usize = 0;
    var ni: usize = 0;
    var star_pi: ?usize = null;
    var star_ni: usize = 0;
    while (ni < name.len) {
        if (pi < pattern.len and (pattern[pi] == '?' or pattern[pi] == name[ni])) {
            pi += 1;
            ni += 1;
        } else if (pi < pattern.len and pattern[pi] == '*') {
            star_pi = pi;
            pi += 1;
            star_ni = ni;
        } else if (star_pi) |sp| {
            pi = sp + 1;
            star_ni += 1;
            ni = star_ni;
        } else return false;
    }
    while (pi < pattern.len and pattern[pi] == '*') pi += 1;
    return pi == pattern.len;
}

pub fn globFiles(ctx: *const Ctx, dir_path: []const u8, pattern: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const wild = std.mem.indexOfAny(u8, pattern, "*?") != null;
    if (!wild) {
        const p = try ctx.join(&.{ dir_path, pattern });
        if (ctx.fileExists(p) or ctx.isSymlink(p)) try out.append(ctx.alloc, p);
        return out.toOwnedSlice(ctx.alloc);
    }
    const names = try maintenance.listDirSorted(ctx, dir_path);
    for (names) |name| {
        if (!globMatch(pattern, name)) continue;
        const p = try ctx.join(&.{ dir_path, name });
        if (ctx.fileExists(p) or ctx.isSymlink(p)) try out.append(ctx.alloc, p);
    }
    return out.toOwnedSlice(ctx.alloc);
}

pub fn launcherFiles(ctx: *const Ctx, prefix: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const files = try maintenance.launchersNaming(ctx, prefix, null);
    for (files) |f| {
        if (std.mem.eql(u8, std.fs.path.extension(f), ".desktop")) continue;
        if (!underHome(ctx, f)) continue;
        try out.append(ctx.alloc, f);
    }
    return out.toOwnedSlice(ctx.alloc);
}

