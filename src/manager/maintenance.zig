//! Copying/moving a prefix, cleaning out Wine builds, and rewriting launchers.
//!
//! Port of `AffinityManager/affinity_manager/maintenance.py`. Everything here
//! reports before it acts: `cleanable()` and `planClone()`/`planRelocate()`
//! return what would happen; nothing is removed or written until `clean()`,
//! `clone()` or `relocate()` is called with that plan.
//!
//! The filesystem work is native (std.Io.Dir) rather than rsync: symlinks are
//! preserved as symlinks and every failure of a copy is reported as
//! `error.CloneFailed` so a half-finished prefix can never be announced as a
//! clone.

const std = @import("std");
const ctx_mod = @import("ctx.zig");
const probe = @import("probe.zig");
const liveness = @import("liveness.zig");
const Ctx = ctx_mod.Ctx;

const fs_mod = @import("maintenance/fs.zig");
const deviceOfNearestExisting = fs_mod.deviceOfNearestExisting;
pub const CopyOptions = fs_mod.CopyOptions;
pub const isInside = fs_mod.isInside;
pub const _is_inside = fs_mod._is_inside;
pub const du = fs_mod.du;
pub const _du = fs_mod._du;
pub const freeSpace = fs_mod.freeSpace;
pub const Device = fs_mod.Device;
pub const deviceOf = fs_mod.deviceOf;
pub const ProgressFn = fs_mod.ProgressFn;
pub const openDirMaybe = fs_mod.openDirMaybe;
pub const listDirSorted = fs_mod.listDirSorted;
pub const joinPath = fs_mod.joinPath;
pub const dirHasEntries = fs_mod.dirHasEntries;
pub const resolvePath = fs_mod.resolvePath;
pub const copyEntryRaw = fs_mod.copyEntryRaw;
pub const copyEntry = fs_mod.copyEntry;
pub const copyTree = fs_mod.copyTree;


pub const LauncherRefused = error{LauncherRefused};

/// A launcher is a script or a desktop entry, never a megabyte.
pub const LAUNCHER_MAX_BYTES: usize = 256 * 1024;

pub const LAUNCHER_DIRS = [_][]const u8{
    "~/.local/share/applications",
    "~/.local/bin",
    "~/bin",
    "~/.local/share/applications/../applications",
};

/// Tests override this the way the Python suite monkeypatches LAUNCHER_DIRS.
pub var launcher_dirs: []const []const u8 = &LAUNCHER_DIRS;

pub const RunningPidsFn = *const fn (*const Ctx, []const u8) anyerror![]i32;
/// Test seam for probe.running_pids (the Python tests monkeypatch it too).
pub var running_pids_fn: ?RunningPidsFn = null;


fn runningPids(ctx: *const Ctx, prefix: []const u8) ![]i32 {
    if (running_pids_fn) |f| return f(ctx, prefix);
    return probe.runningPids(ctx, prefix);
}

pub fn requireIdle(ctx: *const Ctx, prefix: []const u8) !void {
    const pids = try runningPids(ctx, prefix);
    if (pids.len > 0) return error.Busy;
}

pub fn _require_idle(ctx: *const Ctx, prefix: []const u8) !void {
    return requireIdle(ctx, prefix);
}

// ── low-level path / size helpers ────────────────────────────────────────────

// ── cleanable builds / items ────────────────────────────────────────────────

pub const Item = struct {
    path: []const u8,
    kind: []const u8, // wine-build | archive | backup | temp | crashdump
    size: u64,
    reason: []const u8,
    is_symlink: bool = false,

    pub fn label(self: *const Item, alloc: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(alloc, "{s} ({s})", .{
            std.fs.path.basename(self.path),
            try probe.humanSize(alloc, @intCast(self.size)),
        });
    }
};

pub const Plan = struct {
    source: []const u8,
    dest: []const u8,
    keep_builds: [][]const u8 = &.{},
    drop_builds: [][]const u8 = &.{},
    est_size: u64 = 0,
};

fn addUnique(list: *std.ArrayList([]const u8), alloc: std.mem.Allocator, value: []const u8) !void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, value)) return;
    }
    try list.append(alloc, try alloc.dupe(u8, value));
}

fn containsStr(list: []const []const u8, value: []const u8) bool {
    for (list) |s| if (std.mem.eql(u8, s, value)) return true;
    return false;
}

const DELIMITERS = " \t\n\r\x0c\x0b\"';:=,|&<>()";

fn tokenAt(text: []const u8, at: usize) []const u8 {
    const quote: u8 = if (at > 0) text[at - 1] else 0;
    if (quote == '\'' or quote == '"') {
        const end = std.mem.indexOfScalarPos(u8, text, at, quote) orelse text.len;
        return text[at..end];
    }
    var end = at;
    while (end < text.len and std.mem.indexOfScalar(u8, DELIMITERS, text[end]) == null) end += 1;
    return text[at..end];
}

/// Every position where `text` really names `path` or something inside it.
pub fn referencePositions(alloc: std.mem.Allocator, text: []const u8, path: []const u8) ![]usize {
    var out: std.ArrayList(usize) = .empty;
    if (path.len == 0) return out.toOwnedSlice(alloc);
    var at: usize = 0;
    while (at + path.len <= text.len) {
        const idx = std.mem.indexOfPos(u8, text, at, path) orelse break;
        const token = tokenAt(text, idx);
        if (std.mem.eql(u8, token, path) or
            (token.len > path.len and std.mem.startsWith(u8, token, path) and token[path.len] == '/'))
        {
            try out.append(alloc, idx);
        }
        at = idx + 1;
    }
    return out.toOwnedSlice(alloc);
}

pub fn namesPath(alloc: std.mem.Allocator, text: []const u8, path: []const u8) !bool {
    return (try referencePositions(alloc, text, path)).len > 0;
}

fn readLauncherText(ctx: *const Ctx, path: []const u8) ?[]const u8 {
    const st = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch return null;
    if (st.kind != .file) return null;
    if (st.size > LAUNCHER_MAX_BYTES) return null;
    const text = ctx.readFileOrNull(path, LAUNCHER_MAX_BYTES) orelse return null;
    if (!std.unicode.utf8ValidateSlice(text)) return null;
    return text;
}

pub fn buildsNamedByLaunchers(ctx: *const Ctx, prefix: []const u8, dirs_opt: ?[]const []const u8) ![][]const u8 {
    const alloc = ctx.alloc;
    const p = try ctx.expandHome(prefix);
    var found: std.ArrayList([]const u8) = .empty;
    var seen = std.StringHashMap(void).init(alloc);
    const dirs = dirs_opt orelse launcher_dirs;

    for (dirs) |d| {
        const base = try ctx.expandHome(d);
        if (!ctx.dirExists(base)) continue;
        const names = try listDirSorted(ctx, base);
        for (names) |name| {
            const f = try ctx.join(&.{ base, name });
            const real = resolvePath(ctx, f) catch continue;
            if (seen.contains(real)) continue;
            try seen.put(real, {});
            const text = readLauncherText(ctx, f) orelse continue;
            if (std.mem.indexOf(u8, text, p) == null) continue;
            const p_slash = try std.fmt.allocPrint(alloc, "{s}/", .{p});
            var line_it = std.mem.splitScalar(u8, text, '\n');
            while (line_it.next()) |line_raw| {
                const line = std.mem.trimEnd(u8, line_raw, "\r");
                var at: usize = 0;
                while (at + p_slash.len <= line.len) {
                    const idx = std.mem.indexOfPos(u8, line, at, p_slash) orelse break;
                    const rest = line[idx + p_slash.len ..];
                    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
                    const name_part = rest[0..slash];
                    if (name_part.len > 0) {
                        const wine = try ctx.join(&.{ p, name_part, "bin", "wine" });
                        if (ctx.fileExists(wine)) try addUnique(&found, alloc, name_part);
                    }
                    at = idx + 1;
                }
            }
        }
    }
    std.mem.sort([]const u8, found.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return found.toOwnedSlice(alloc);
}

pub fn builds_named_by_launchers(ctx: *const Ctx, prefix: []const u8, dirs_opt: ?[]const []const u8) ![][]const u8 {
    return buildsNamedByLaunchers(ctx, prefix, dirs_opt);
}

pub fn launchersNaming(ctx: *const Ctx, prefix: []const u8, dirs_opt: ?[]const []const u8) ![][]const u8 {
    const alloc = ctx.alloc;
    const p = try ctx.expandHome(prefix);
    var out: std.ArrayList([]const u8) = .empty;
    var seen = std.StringHashMap(void).init(alloc);
    const dirs = dirs_opt orelse launcher_dirs;
    for (dirs) |d| {
        const base = try ctx.expandHome(d);
        if (!ctx.dirExists(base)) continue;
        const names = try listDirSorted(ctx, base);
        for (names) |name| {
            const f = try ctx.join(&.{ base, name });
            const real = resolvePath(ctx, f) catch continue;
            if (seen.contains(real)) continue;
            try seen.put(real, {});
            const text = readLauncherText(ctx, f) orelse continue;
            if (try namesPath(alloc, text, p)) {
                try out.append(alloc, f);
            }
        }
    }
    return out.toOwnedSlice(alloc);
}

pub fn launchers_naming(ctx: *const Ctx, prefix: []const u8, dirs_opt: ?[]const []const u8) ![][]const u8 {
    return launchersNaming(ctx, prefix, dirs_opt);
}

pub fn protectedBuilds(ctx: *const Ctx, prefix: []const u8) ![][]const u8 {
    const alloc = ctx.alloc;
    const p = try ctx.expandHome(prefix);
    var keep: std.ArrayList([]const u8) = .empty;
    try addUnique(&keep, alloc, "ElementalWarriorWine");

    if (probe.activeWine(ctx, p)) |active| {
        const stripped = if (std.mem.endsWith(u8, active, " (link)"))
            active[0 .. active.len - " (link)".len]
        else
            active;
        try addUnique(&keep, alloc, stripped);
    }

    const link = try ctx.join(&.{ p, "ElementalWarriorWine" });
    if (ctx.isSymlink(link)) {
        if (ctx.readLink(link)) |target| {
            const trimmed = std.mem.trimEnd(u8, target, "/");
            const base = std.fs.path.basename(if (trimmed.len > 0) trimmed else target);
            if (base.len > 0) try addUnique(&keep, alloc, base);
        } else |_| {}
    }

    const named = try buildsNamedByLaunchers(ctx, p, null);
    for (named) |b| try addUnique(&keep, alloc, b);

    std.mem.sort([]const u8, keep.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return keep.toOwnedSlice(alloc);
}

pub fn protected_builds(ctx: *const Ctx, prefix: []const u8) ![][]const u8 {
    return protectedBuilds(ctx, prefix);
}

fn globMatch(pattern: []const u8, name: []const u8) bool {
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

fn hasArchiveSuffix(name: []const u8) bool {
    const suffixes = [_][]const u8{ ".tar.xz", ".tar.gz", ".tgz", ".zip" };
    for (suffixes) |s| if (std.mem.endsWith(u8, name, s)) return true;
    return false;
}

fn isBackupName(name: []const u8) bool {
    const patterns = [_][]const u8{ "*.bak-*", "*.pre-*", "*.pre*-20*", "*.aside-*", "*.orig-backup", "*.tmp" };
    for (patterns) |pat| if (globMatch(pat, name)) return true;
    return false;
}

fn collectBackupFiles(ctx: *const Ctx, dir_path: []const u8, out: *std.ArrayList(Item)) !void {
    const names = try listDirSorted(ctx, dir_path);
    for (names) |name| {
        const child = try ctx.join(&.{ dir_path, name });
        const st = std.Io.Dir.cwd().statFile(ctx.io, child, .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .directory) {
            try collectBackupFiles(ctx, child, out);
        } else if (st.kind == .file and isBackupName(name)) {
            try out.append(ctx.alloc, .{
                .path = child,
                .kind = "backup",
                .size = du(ctx, child),
                .reason = "A saved-aside copy",
            });
        }
    }
}

fn collectTempDirs(ctx: *const Ctx, dir_path: []const u8, out: *std.ArrayList(Item)) !void {
    const names = try listDirSorted(ctx, dir_path);
    for (names) |name| {
        const child = try ctx.join(&.{ dir_path, name });
        const st = std.Io.Dir.cwd().statFile(ctx.io, child, .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .directory) continue;
        if (std.mem.eql(u8, name, "Temp")) {
            const size = du(ctx, child);
            if (size > 0) try out.append(ctx.alloc, .{
                .path = child,
                .kind = "temp",
                .size = size,
                .reason = "Wine's temporary files",
            });
        }
        try collectTempDirs(ctx, child, out);
    }
}

pub fn cleanable(ctx: *const Ctx, prefix: []const u8) ![]Item {
    const alloc = ctx.alloc;
    const p = try ctx.expandHome(prefix);
    if (!probe.isPrefix(ctx, p)) return error.NotAPrefix;

    const keep = try protectedBuilds(ctx, p);
    var items: std.ArrayList(Item) = .empty;
    const top = try listDirSorted(ctx, p);

    for (top) |name| {
        const d = try joinPath(ctx, p, name);
        const st = std.Io.Dir.cwd().statFile(ctx.io, d, .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .directory) continue; // excludes symlinks to directories too
        const wine = try ctx.join(&.{ d, "bin", "wine" });
        if (!ctx.fileExists(wine)) continue;
        if (containsStr(keep, name)) continue;
        try items.append(alloc, .{
            .path = d,
            .kind = "wine-build",
            .size = du(ctx, d),
            .reason = "A Wine build this prefix is not using",
        });
    }

    for (top) |name| {
        const d = try joinPath(ctx, p, name);
        if (!ctx.isSymlink(d)) continue;
        if (containsStr(keep, name)) continue;
        if (ctx.exists(d)) continue;
        try items.append(alloc, .{
            .path = d,
            .kind = "wine-build",
            .size = 0,
            .reason = "A symlink to a Wine build that is gone",
            .is_symlink = true,
        });
    }

    for (top) |name| {
        const f = try joinPath(ctx, p, name);
        if (!hasArchiveSuffix(name)) continue;
        const st = std.Io.Dir.cwd().statFile(ctx.io, f, .{}) catch continue;
        if (st.kind != .file) continue;
        try items.append(alloc, .{
            .path = f,
            .kind = "archive",
            .size = du(ctx, f),
            .reason = "A downloaded archive, already unpacked beside it",
        });
    }

    try collectBackupFiles(ctx, p, &items);

    const temp_subs = [_][]const u8{ "drive_c/windows/temp", "drive_c/users" };
    for (temp_subs) |sub| {
        const base = try ctx.join(&.{ p, sub });
        if (!ctx.dirExists(base)) continue;
        try collectTempDirs(ctx, base, &items);
        if (std.mem.endsWith(u8, sub, "temp") and dirHasEntries(ctx, base)) {
            const size = du(ctx, base);
            if (size > 0) try items.append(alloc, .{
                .path = base,
                .kind = "temp",
                .size = size,
                .reason = "Wine's temporary files",
            });
        }
    }

    // Deduplicate (first wins), then largest first.
    var unique: std.ArrayList(Item) = .empty;
    for (items.items) |it| {
        var seen = false;
        for (unique.items) |u| {
            if (std.mem.eql(u8, u.path, it.path)) {
                seen = true;
                break;
            }
        }
        if (!seen) try unique.append(alloc, it);
    }
    std.mem.sort(Item, unique.items, {}, struct {
        fn lt(_: void, a: Item, b: Item) bool {
            return a.size > b.size;
        }
    }.lt);
    return unique.toOwnedSlice(alloc);
}

pub const CleanOptions = struct {
    dry_run: bool = false,
};

pub const CleanResult = struct {
    freed: u64 = 0,
    problems: [][]const u8 = &.{},
};

fn emptyDirChildren(ctx: *const Ctx, dir_path: []const u8) bool {
    const names = listDirSorted(ctx, dir_path) catch return false;
    for (names) |name| {
        const child = joinPath(ctx, dir_path, name) catch return false;
        if (ctx.isSymlink(child)) {
            _ = ctx.removeFile(child);
            continue;
        }
        const st = std.Io.Dir.cwd().statFile(ctx.io, child, .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .directory) {
            if (!ctx.removeTree(child)) return false;
        } else {
            if (!ctx.removeFile(child)) return false;
        }
    }
    return true;
}

pub fn clean(ctx: *const Ctx, prefix: []const u8, items: []const Item, opts: CleanOptions) !CleanResult {
    const alloc = ctx.alloc;
    const p = try ctx.expandHome(prefix);
    if (!opts.dry_run) try requireIdle(ctx, p);

    const keep = try protectedBuilds(ctx, p);
    var freed: u64 = 0;
    var problems: std.ArrayList([]const u8) = .empty;

    for (items) |item| {
        const target = item.path;
        if (!isInside(target, p)) {
            try problems.append(alloc, try std.fmt.allocPrint(alloc, "refused {s}: outside the prefix", .{target}));
            continue;
        }
        if (std.mem.eql(u8, target, p)) {
            try problems.append(alloc, "refused the prefix itself");
            continue;
        }
        var protected_name: ?[]const u8 = null;
        for (keep) |b| {
            const bp = try joinPath(ctx, p, b);
            if (std.mem.eql(u8, target, bp) or isInside(target, bp)) {
                protected_name = b;
                break;
            }
        }
        if (protected_name) |prot| {
            try problems.append(alloc, try std.fmt.allocPrint(alloc, "refused {s}: inside {s}, which is in use", .{
                std.fs.path.basename(target), prot,
            }));
            continue;
        }
        if (!ctx.exists(target) and !ctx.isSymlink(target)) continue;
        if (opts.dry_run) {
            freed += item.size;
            continue;
        }
        const is_link = ctx.isSymlink(target);
        const st_opt = std.Io.Dir.cwd().statFile(ctx.io, target, .{ .follow_symlinks = false }) catch null;
        if (is_link or (st_opt != null and st_opt.?.kind == .file)) {
            if (ctx.removeFile(target)) {
                freed += item.size;
            } else {
                try problems.append(alloc, try std.fmt.allocPrint(alloc, "{s}: could not remove", .{target}));
            }
        } else if (std.mem.eql(u8, item.kind, "temp")) {
            // Empty it, do not remove it: %TEMP% and C:\windows\temp are
            // expected to exist.
            if (emptyDirChildren(ctx, target)) {
                freed += item.size;
            } else {
                try problems.append(alloc, try std.fmt.allocPrint(alloc, "{s}: could not empty", .{target}));
            }
        } else {
            if (ctx.removeTree(target)) {
                freed += item.size;
            } else {
                try problems.append(alloc, try std.fmt.allocPrint(alloc, "{s}: could not remove", .{target}));
            }
        }
    }
    return .{ .freed = freed, .problems = try problems.toOwnedSlice(alloc) };
}

// ── clone planning / execution ──────────────────────────────────────────────

pub fn planClone(ctx: *const Ctx, source: []const u8, dest: []const u8, keep_builds_opt: ?[]const []const u8) !Plan {
    const alloc = ctx.alloc;
    const src = try ctx.expandHome(source);
    const dst = try ctx.expandHome(dest);
    if (!probe.isPrefix(ctx, src)) return error.NotAPrefix;
    if (ctx.exists(dst)) {
        if (!ctx.dirExists(dst)) return error.DestinationInUse;
        if (dirHasEntries(ctx, dst)) return error.DestinationInUse;
    }
    const resolved_dst = try resolvePath(ctx, dst);
    const resolved_src = try resolvePath(ctx, src);
    if (isInside(resolved_dst, resolved_src)) return error.DestinationInUse;

    var builds: std.ArrayList([]const u8) = .empty;
    for (try probe.wineBuilds(ctx, src)) |b| {
        if (!std.mem.eql(u8, b, "ElementalWarriorWine")) try builds.append(alloc, b);
    }

    var keep: std.ArrayList([]const u8) = .empty;
    var drop: std.ArrayList([]const u8) = .empty;
    if (keep_builds_opt) |wanted| {
        for (builds.items) |b| {
            if (containsStr(wanted, b)) {
                try keep.append(alloc, b);
            } else {
                try drop.append(alloc, b);
            }
        }
    } else {
        for (builds.items) |b| try keep.append(alloc, b);
    }

    var total = du(ctx, src);
    var dropped: u64 = 0;
    for (drop.items) |b| dropped += du(ctx, try joinPath(ctx, src, b));
    if (dropped > total) total = 0 else total -= dropped;

    return .{
        .source = src,
        .dest = dst,
        .keep_builds = try keep.toOwnedSlice(alloc),
        .drop_builds = try drop.toOwnedSlice(alloc),
        .est_size = total,
    };
}

pub fn plan_clone(ctx: *const Ctx, source: []const u8, dest: []const u8, keep_builds: ?[]const []const u8) !Plan {
    return planClone(ctx, source, dest, keep_builds);
}

pub const BuildInfo = struct {
    name: []const u8,
    size: u64,
    note: []const u8,
    suggested: bool,
};

pub fn describeBuilds(ctx: *const Ctx, prefix: []const u8) ![]BuildInfo {
    const alloc = ctx.alloc;
    const p = try ctx.expandHome(prefix);
    const running = probe.wineOfRunning(ctx, p);
    var linked: ?[]const u8 = null;
    const link = try joinPath(ctx, p, "ElementalWarriorWine");
    if (ctx.isSymlink(link)) {
        if (ctx.readLink(link)) |target| {
            const trimmed = std.mem.trimEnd(u8, target, "/");
            linked = std.fs.path.basename(if (trimmed.len > 0) trimmed else target);
        } else |_| {}
    }
    const launched = try buildsNamedByLaunchers(ctx, p, null);

    var out: std.ArrayList(BuildInfo) = .empty;
    for (try probe.wineBuilds(ctx, p)) |name| {
        if (std.mem.eql(u8, name, "ElementalWarriorWine")) continue;
        var note: []const u8 = "not referenced";
        var suggest = false;
        if (running != null and std.mem.eql(u8, name, running.?)) {
            note = "running now";
            suggest = true;
        } else if (containsStr(launched, name)) {
            note = "named by a launcher or desktop entry";
            suggest = true;
        } else if (linked != null and std.mem.eql(u8, name, linked.?)) {
            note = "named by the ElementalWarriorWine symlink (which can be stale)";
            suggest = true;
        }
        try out.append(alloc, .{
            .name = name,
            .size = du(ctx, try joinPath(ctx, p, name)),
            .note = note,
            .suggested = suggest,
        });
    }
    return out.toOwnedSlice(alloc);
}

pub fn describe_builds(ctx: *const Ctx, prefix: []const u8) ![]BuildInfo {
    return describeBuilds(ctx, prefix);
}

pub const CloneOptions = struct {
    progress: ?ProgressFn = null,
    progress_ctx: ?*anyopaque = null,
};

pub fn clone(ctx: *const Ctx, plan: Plan, opts: CloneOptions) ![][]const u8 {
    const alloc = ctx.alloc;
    const src = plan.source;
    const dst = plan.dest;
    try requireIdle(ctx, src);

    if (!probe.isPrefix(ctx, src)) return error.NotAPrefix;
    if (ctx.exists(dst) and !ctx.dirExists(dst)) return error.DestinationInUse;
    if (ctx.exists(dst) and dirHasEntries(ctx, dst)) return error.DestinationInUse;
    if (isInside(try resolvePath(ctx, dst), try resolvePath(ctx, src))) return error.DestinationInUse;

    try ctx.makeDir(dst);
    if (freeSpace(ctx, dst)) |free| {
        if (plan.est_size > 0) {
            const needed: f64 = @as(f64, @floatFromInt(plan.est_size)) * 1.05;
            if (@as(f64, @floatFromInt(free)) < needed) return error.NotEnoughSpace;
        }
    }

    var problems: std.ArrayList([]const u8) = .empty;
    try copyTree(ctx, src, dst, .{
        .progress = opts.progress,
        .progress_ctx = opts.progress_ctx,
        .exclude_top = plan.drop_builds,
        .delete = true,
    });

    const fixed = try repointSymlinks(ctx, src, dst);
    for (fixed) |note| try problems.append(alloc, note);

    const prefer = try buildsNamedByLaunchers(ctx, src, null);
    if (fixWineSymlink(ctx, dst, prefer)) |named| {
        try problems.append(alloc, try std.fmt.allocPrint(alloc, "ElementalWarriorWine -> {s}", .{named}));
    } else if (plan.keep_builds.len > 0) {
        try problems.append(alloc, "ElementalWarriorWine could not be pointed at a build");
    }
    return problems.toOwnedSlice(alloc);
}

pub const BuildRank = struct {
    segments: [16]u32 = @splat(0),
    len: usize = 0,
    plain: bool = false,
};

fn rankVersion(a: *const BuildRank, b: *const BuildRank) std.math.Order {
    const n = @min(a.len, b.len);
    for (0..n) |i| {
        if (a.segments[i] < b.segments[i]) return .lt;
        if (a.segments[i] > b.segments[i]) return .gt;
    }
    if (a.len < b.len) return .lt;
    if (a.len > b.len) return .gt;
    return .eq;
}

/// Python's `_build_rank` comparison. Returns true when `a` ranks below `b`
/// (so `b` should be chosen as the newer/preferred build).
pub fn buildRankLess(a_name: []const u8, b_name: []const u8) bool {
    const a = buildRank(a_name);
    const b = buildRank(b_name);
    switch (rankVersion(&a, &b)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    if (a.plain != b.plain) return !a.plain and b.plain;
    return std.mem.lessThan(u8, a_name, b_name);
}

pub fn buildRank(name: []const u8) BuildRank {
    var rank = BuildRank{};
    var i: usize = 0;
    var match_end: usize = 0;
    var matched = false;
    while (i < name.len) {
        if (name[i] < '0' or name[i] > '9') {
            i += 1;
            continue;
        }
        const start = i;
        var segs: [16]u32 = @splat(0);
        var count: usize = 0;
        var j = i;
        var have_dot = false;
        while (j < name.len) {
            if (name[j] < '0' or name[j] > '9') break;
            var val: u32 = 0;
            while (j < name.len and name[j] >= '0' and name[j] <= '9') : (j += 1) {
                val = val *% 10 +% (name[j] - '0');
            }
            if (count < segs.len) {
                segs[count] = val;
                count += 1;
            }
            if (j + 1 < name.len and name[j] == '.' and name[j + 1] >= '0' and name[j + 1] <= '9') {
                have_dot = true;
                j += 1;
            } else break;
        }
        if (have_dot and count >= 2) {
            rank.segments = segs;
            rank.len = count;
            match_end = j;
            matched = true;
            break;
        }
        i = start + 1;
    }
    const suffix = if (matched) name[match_end..] else name;
    const stripped = std.mem.trim(u8, suffix, "-. ");
    rank.plain = stripped.len == 0;
    return rank;
}

pub fn _build_rank_less(a: []const u8, b: []const u8) bool {
    return buildRankLess(a, b);
}

pub fn copy_tree(ctx: *const Ctx, src: []const u8, dst: []const u8, opts: CopyOptions) !void {
    return copyTree(ctx, src, dst, opts);
}

pub fn build_rank(name: []const u8) BuildRank {
    return buildRank(name);
}

pub fn fix_wine_symlink(ctx: *const Ctx, prefix: []const u8, prefer: []const []const u8) ?[]const u8 {
    return fixWineSymlink(ctx, prefix, prefer);
}

pub fn repoint_symlinks(ctx: *const Ctx, source: []const u8, dest: []const u8) ![][]const u8 {
    return repointSymlinks(ctx, source, dest);
}

pub fn _device_of_nearest_existing(ctx: *const Ctx, path: []const u8) ?u64 {
    return deviceOfNearestExisting(ctx, path);
}

pub fn fixWineSymlink(ctx: *const Ctx, prefix: []const u8, prefer: []const []const u8) ?[]const u8 {
    const alloc = ctx.alloc;
    const p = ctx.expandHome(prefix) catch return null;
    const link = joinPath(ctx, p, "ElementalWarriorWine") catch return null;

    if (ctx.isSymlink(link) and ctx.exists(link)) {
        const target = ctx.readLink(link) catch return null;
        const trimmed = std.mem.trimEnd(u8, target, "/");
        return alloc.dupe(u8, std.fs.path.basename(if (trimmed.len > 0) trimmed else target)) catch null;
    }

    if (ctx.exists(link) and !ctx.isSymlink(link)) {
        const bin = joinPath(ctx, link, "bin") catch return null;
        const wine = joinPath(ctx, bin, "wine") catch return null;
        if (ctx.fileExists(wine)) return alloc.dupe(u8, "ElementalWarriorWine") catch null;
        return null;
    }

    var builds: std.ArrayList([]const u8) = .empty;
    const all = probe.wineBuilds(ctx, p) catch return null;
    for (all) |b| {
        if (!std.mem.eql(u8, b, "ElementalWarriorWine")) builds.append(alloc, b) catch return null;
    }
    if (builds.items.len == 0) {
        if (ctx.isSymlink(link)) _ = ctx.removeFile(link);
        return null;
    }

    var choice: ?[]const u8 = null;
    for (prefer) |candidate| {
        if (containsStr(builds.items, candidate)) {
            choice = candidate;
            break;
        }
    }
    if (choice == null) {
        var best = builds.items[0];
        for (builds.items[1..]) |candidate| {
            if (buildRankLess(best, candidate)) best = candidate;
        }
        choice = best;
    }

    if (ctx.isSymlink(link) or ctx.exists(link)) {
        if (ctx.dirExists(link) and !ctx.isSymlink(link)) {
            // A real directory: never unlink it.
            return null;
        }
        _ = ctx.removeFile(link);
    }
    std.Io.Dir.cwd().symLink(ctx.io, choice.?, link, .{ .is_directory = true }) catch return null;
    return alloc.dupe(u8, choice.?) catch null;
}

pub fn repointSymlinks(ctx: *const Ctx, source: []const u8, dest: []const u8) ![][]const u8 {
    const alloc = ctx.alloc;
    const src = try resolvePath(ctx, source);
    const src_raw = try ctx.expandHome(source);
    const dst = try resolvePath(ctx, dest);
    var fixed: std.ArrayList([]const u8) = .empty;
    try repointSymlinksWalk(ctx, alloc, dst, src, src_raw, dst, &fixed);
    return fixed.toOwnedSlice(alloc);
}

fn repointSymlinksWalk(
    ctx: *const Ctx,
    alloc: std.mem.Allocator,
    root: []const u8,
    src: []const u8,
    src_raw: []const u8,
    dst: []const u8,
    fixed: *std.ArrayList([]const u8),
) !void {
    const names = try listDirSorted(ctx, root);
    for (names) |name| {
        const link = try joinPath(ctx, root, name);
        const st = std.Io.Dir.cwd().statFile(ctx.io, link, .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .directory) {
            try repointSymlinksWalk(ctx, alloc, link, src, src_raw, dst, fixed);
            continue;
        }
        if (st.kind != .sym_link) continue;
        const target = ctx.readLink(link) catch continue;
        const candidate = if (std.fs.path.isAbsolute(target)) target else try joinPath(ctx, root, target);
        const abstarget = resolvePath(ctx, candidate) catch null;
        var inside: []const u8 = "";
        var matched = false;
        if (abstarget) |at| {
            if (std.mem.eql(u8, at, src) or
                (at.len > src.len and std.mem.startsWith(u8, at, src) and at[src.len] == '/'))
            {
                inside = std.mem.trimStart(u8, at[src.len..], "/");
                matched = true;
            }
        }
        if (!matched) {
            if (std.mem.eql(u8, target, src_raw) or
                (target.len > src_raw.len and std.mem.startsWith(u8, target, src_raw) and target[src_raw.len] == '/'))
            {
                inside = std.mem.trimStart(u8, target[src_raw.len..], "/");
                matched = true;
            }
        }
        if (!matched) continue;
        const new_target = if (inside.len > 0) try ctx.join(&.{ dst, inside }) else dst;
        const old_follow = std.Io.Dir.cwd().statFile(ctx.io, link, .{}) catch null;
        const is_dir = if (old_follow) |fst| fst.kind == .directory else false;
        _ = ctx.removeFile(link);
        std.Io.Dir.cwd().symLink(ctx.io, new_target, link, .{ .is_directory = is_dir }) catch |err| {
            const rel = if (link.len > dst.len + 1) link[dst.len + 1 ..] else link;
            try fixed.append(alloc, try std.fmt.allocPrint(alloc, "could not repoint {s}: {s}", .{ rel, @errorName(err) }));
            continue;
        };
        const rel = if (link.len > dst.len + 1) link[dst.len + 1 ..] else link;
        try fixed.append(alloc, try std.fmt.allocPrint(alloc, "{s} -> {s}", .{ rel, new_target }));
    }
}

// ── relocate + launchers ────────────────────────────────────────────────────

pub const RelocatePlan = struct {
    source: []const u8,
    dest: []const u8,
    same_filesystem: bool,
    size: u64,
    launchers: [][]const u8,

    pub fn instant(self: *const RelocatePlan) bool {
        return self.same_filesystem;
    }
};

pub fn planRelocate(ctx: *const Ctx, source: []const u8, dest: []const u8, size_opt: ?u64) !RelocatePlan {
    const src = try ctx.expandHome(source);
    const dst = try ctx.expandHome(dest);
    if (!probe.isPrefix(ctx, src)) return error.NotAPrefix;
    if (ctx.isSymlink(src)) return error.NotAPrefix;
    if (ctx.isSymlink(dst)) return error.DestinationInUse;
    if (ctx.exists(dst) and !ctx.dirExists(dst)) return error.DestinationInUse;
    if (ctx.exists(dst) and dirHasEntries(ctx, dst)) return error.DestinationInUse;

    const resolved_dst = try resolvePath(ctx, dst);
    const resolved_src = try resolvePath(ctx, src);
    if (isInside(resolved_dst, resolved_src)) return error.DestinationInUse;

    const src_dev = deviceOfNearestExisting(ctx, src);
    const dst_dev = deviceOfNearestExisting(ctx, dst);
    const same = src_dev != null and dst_dev != null and src_dev.? == dst_dev.?;
    const size = size_opt orelse du(ctx, src);
    if (!same) {
        var where = dst;
        if (!ctx.exists(where)) {
            const parent = std.fs.path.dirname(dst) orelse dst;
            if (ctx.exists(parent)) where = parent else where = ctx.home;
        }
        const free = freeSpace(ctx, where) orelse 0;
        if (size > 0) {
            const needed: f64 = @as(f64, @floatFromInt(size)) * 1.05;
            if (@as(f64, @floatFromInt(free)) < needed) return error.NotEnoughSpace;
        }
    }
    const launchers = try launchersNaming(ctx, src, null);
    return .{
        .source = src,
        .dest = dst,
        .same_filesystem = same,
        .size = size,
        .launchers = launchers,
    };
}

pub fn plan_relocate(ctx: *const Ctx, source: []const u8, dest: []const u8, size_opt: ?u64) !RelocatePlan {
    return planRelocate(ctx, source, dest, size_opt);
}

pub const RelocateOptions = struct {
    progress: ?ProgressFn = null,
    progress_ctx: ?*anyopaque = null,
    remove_source: bool = false,
};

pub fn relocate(ctx: *const Ctx, plan: RelocatePlan, opts: RelocateOptions) ![][]const u8 {
    const alloc = ctx.alloc;
    const src = plan.source;
    const dst = plan.dest;
    try requireIdle(ctx, src);
    if (!probe.isPrefix(ctx, src)) return error.NotAPrefix;
    if (ctx.isSymlink(src)) return error.NotAPrefix;
    if (ctx.isSymlink(dst)) return error.DestinationInUse;
    if (ctx.exists(dst) and !ctx.dirExists(dst)) return error.DestinationInUse;
    if (ctx.exists(dst) and dirHasEntries(ctx, dst)) return error.DestinationInUse;

    var notes: std.ArrayList([]const u8) = .empty;
    if (plan.same_filesystem) {
        if (std.fs.path.dirname(dst)) |parent| try ctx.makeDir(parent);
        if (ctx.exists(dst)) {
            std.Io.Dir.cwd().deleteDir(ctx.io, dst) catch return error.CloneFailed;
        }
        ctx.rename(src, dst) catch return error.CloneFailed;
        if (opts.progress) |f| f(opts.progress_ctx, 100);
        try notes.append(alloc, try std.fmt.allocPrint(alloc, "Moved {s} to {s}", .{ src, dst }));
    } else {
        const copy = Plan{
            .source = src,
            .dest = dst,
            .keep_builds = &.{},
            .drop_builds = &.{},
            .est_size = plan.size,
        };
        const copied_notes = try clone(ctx, copy, .{ .progress = opts.progress, .progress_ctx = opts.progress_ctx });
        for (copied_notes) |n| try notes.append(alloc, n);
        try notes.append(alloc, try std.fmt.allocPrint(alloc, "Copied {s} to {s} (different filesystem)", .{ src, dst }));
        if (opts.remove_source) {
            std.Io.Dir.cwd().deleteTree(ctx.io, src) catch |err| {
                try notes.append(alloc, try std.fmt.allocPrint(alloc, "Copied, but could not remove {s}: {s}", .{ src, @errorName(err) }));
                try appendSymlinkNotes(ctx, alloc, src, dst, &notes);
                return notes.toOwnedSlice(alloc);
            };
            try notes.append(alloc, try std.fmt.allocPrint(alloc, "Removed {s}", .{src}));
        } else {
            const human = try probe.humanSize(alloc, @intCast(plan.size));
            try notes.append(alloc, try std.fmt.allocPrint(alloc, "{s} is still there, and still {s}", .{ src, human }));
        }
    }
    try appendSymlinkNotes(ctx, alloc, src, dst, &notes);
    return notes.toOwnedSlice(alloc);
}

fn appendSymlinkNotes(ctx: *const Ctx, alloc: std.mem.Allocator, src: []const u8, dst: []const u8, notes: *std.ArrayList([]const u8)) !void {
    const fixed = try repointSymlinks(ctx, src, dst);
    for (fixed) |n| try notes.append(alloc, n);
}

pub fn repointLaunchers(
    ctx: *const Ctx,
    old: []const u8,
    new: []const u8,
    dirs_opt: ?[]const []const u8,
    dry_run: bool,
) ![][]const u8 {
    const alloc = ctx.alloc;
    const old_s = try ctx.expandHome(old);
    const new_s = try ctx.expandHome(new);
    var changed: std.ArrayList([]const u8) = .empty;

    const files = try launchersNaming(ctx, old_s, dirs_opt);
    for (files) |f| {
        const st = std.Io.Dir.cwd().statFile(ctx.io, f, .{}) catch continue;
        const text = ctx.readFileOrNull(f, LAUNCHER_MAX_BYTES) orelse {
            try changed.append(alloc, try std.fmt.allocPrint(alloc, "could not read {s}", .{f}));
            continue;
        };
        const spots = try referencePositions(alloc, text, old_s);
        if (spots.len == 0) continue;

        var updated: std.ArrayList(u8) = .empty;
        var cursor: usize = 0;
        for (spots) |at| {
            try updated.appendSlice(alloc, text[cursor..at]);
            try updated.appendSlice(alloc, new_s);
            cursor = at + old_s.len;
        }
        try updated.appendSlice(alloc, text[cursor..]);
        const count = spots.len;

        if (dry_run) {
            try changed.append(alloc, try std.fmt.allocPrint(alloc, "{s}: {d} reference(s) would be updated", .{ f, count }));
            continue;
        }
        const backup = try unusedBackup(ctx, f);
        ctx.writeFile(backup, text, st.permissions.toMode()) catch |err| {
            try changed.append(alloc, try std.fmt.allocPrint(alloc, "could not rewrite {s}: {s}", .{ f, @errorName(err) }));
            continue;
        };
        ctx.writeFile(f, updated.items, st.permissions.toMode()) catch |err| {
            try changed.append(alloc, try std.fmt.allocPrint(alloc, "could not rewrite {s}: {s}", .{ f, @errorName(err) }));
            continue;
        };
        try changed.append(alloc, try std.fmt.allocPrint(alloc, "{s}: {d} reference(s) updated (kept {s})", .{
            f, count, std.fs.path.basename(backup),
        }));
    }
    return changed.toOwnedSlice(alloc);
}

pub fn repoint_launchers(ctx: *const Ctx, old: []const u8, new: []const u8, dirs_opt: ?[]const []const u8, dry_run: bool) ![][]const u8 {
    return repointLaunchers(ctx, old, new, dirs_opt, dry_run);
}

pub fn unusedBackup(ctx: *const Ctx, path: []const u8) ![]const u8 {
    const stamp = try ctx_mod.compactStamp(ctx.alloc, ctx.nowSecs());
    var candidate = try std.fmt.allocPrint(ctx.alloc, "{s}.before-move-{s}", .{ path, stamp });
    var n: usize = 2;
    while (ctx.exists(candidate)) : (n += 1) {
        candidate = try std.fmt.allocPrint(ctx.alloc, "{s}.before-move-{s}-{d}", .{ path, stamp, n });
    }
    return candidate;
}

pub fn _unused_backup(ctx: *const Ctx, path: []const u8) ![]const u8 {
    return unusedBackup(ctx, path);
}

