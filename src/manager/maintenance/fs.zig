//! Low-level filesystem primitives: path scanning, size/space queries, and
//! tree copying with symlink/mode/time preservation.

const std = @import("std");
const ctx_mod = @import("../ctx.zig");
const probe = @import("../probe.zig");
const Ctx = ctx_mod.Ctx;

pub const CopyOptions = struct {
    progress: ?ProgressFn = null,
    progress_ctx: ?*anyopaque = null,
    exclude_top: []const []const u8 = &.{},
    delete: bool = false,
    hard_links: bool = false,
};

const LinkKey = struct { inode: std.Io.File.INode, size: u64 };
const CopyState = struct {
    ctx: *const Ctx,
    opts: CopyOptions,
    total: u64 = 0,
    copied: u64 = 0,
    last_pct: i64 = -1,
    links: std.AutoHashMap(LinkKey, []const u8),
};

fn callProgress(state: *CopyState, pct: u8) void {
    if (state.opts.progress) |f| f(state.opts.progress_ctx, pct);
}



pub const ProgressFn = *const fn (context: ?*anyopaque, percent: u8) void;

pub fn openDirMaybe(ctx: *const Ctx, path: []const u8) ?std.Io.Dir {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.openDirAbsolute(ctx.io, path, .{ .iterate = true }) catch null;
    }
    return std.Io.Dir.cwd().openDir(ctx.io, path, .{ .iterate = true }) catch null;
}

pub fn listDirSorted(ctx: *const Ctx, path: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const dir_opt = openDirMaybe(ctx, path) orelse return out.toOwnedSlice(ctx.alloc);
    var dir = dir_opt;
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        try out.append(ctx.alloc, try ctx.alloc.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return out.toOwnedSlice(ctx.alloc);
}

pub fn joinPath(ctx: *const Ctx, a: []const u8, b: []const u8) ![]const u8 {
    return std.fs.path.join(ctx.alloc, &.{ a, b });
}

pub fn dirHasEntries(ctx: *const Ctx, path: []const u8) bool {
    const dir_opt = openDirMaybe(ctx, path) orelse return false;
    var dir = dir_opt;
    defer dir.close(ctx.io);
    var it = dir.iterate();
    return (it.next(ctx.io) catch null) != null;
}

fn asAbsolute(ctx: *const Ctx, p: []const u8) ![]const u8 {
    const expanded = try ctx.expandHome(p);
    if (std.fs.path.isAbsolute(expanded)) return std.fs.path.resolve(ctx.alloc, &.{expanded});
    const cwd = try std.process.currentPathAlloc(ctx.io, ctx.alloc);
    return std.fs.path.resolve(ctx.alloc, &.{ cwd, expanded });
}

/// Resolve symlinks in the existing ancestors of a path, like Python's
/// `Path.resolve()` (which works even when the leaf does not exist yet).
pub fn resolvePath(ctx: *const Ctx, p: []const u8) ![]const u8 {
    const abs = try asAbsolute(ctx, p);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.Io.Dir.cwd().realPathFile(ctx.io, abs, &buf)) |n| {
        return ctx.alloc.dupe(u8, buf[0..n]);
    } else |_| {}
    const parent = std.fs.path.dirname(abs) orelse return ctx.alloc.dupe(u8, abs);
    if (std.mem.eql(u8, parent, abs)) return ctx.alloc.dupe(u8, abs);
    const base = std.fs.path.basename(abs);
    if (base.len == 0) return ctx.alloc.dupe(u8, abs);
    const resolved_parent = resolvePath(ctx, parent) catch return ctx.alloc.dupe(u8, abs);
    return std.fs.path.resolve(ctx.alloc, &.{ resolved_parent, base });
}


fn setTimes(ctx: *const Ctx, dst: []const u8, st: std.Io.File.Stat) void {
    std.Io.Dir.cwd().setTimestamps(ctx.io, dst, .{
        .access_timestamp = .init(st.atime),
        .modify_timestamp = .init(st.mtime),
    }) catch {};
}

fn copyFileRaw(ctx: *const Ctx, src: []const u8, dst: []const u8) !void {
    if (std.fs.path.dirname(dst)) |d| try ctx.makeDir(d);
    const st = try std.Io.Dir.cwd().statFile(ctx.io, src, .{ .follow_symlinks = false });
    if (!std.mem.eql(u8, src, dst)) {
        // Replace an existing leaf so symlinks/files never block the copy.
        if (ctx.isSymlink(dst)) _ = ctx.removeFile(dst);
    }
    try std.Io.Dir.cwd().copyFile(src, std.Io.Dir.cwd(), dst, ctx.io, .{
        .permissions = st.permissions,
        .replace = true,
    });
    setTimes(ctx, dst, st);
}

fn copySymlinkRaw(ctx: *const Ctx, src: []const u8, dst: []const u8) !void {
    const target = try ctx.readLink(src);
    if (std.fs.path.dirname(dst)) |d| try ctx.makeDir(d);
    if (ctx.isSymlink(dst) or ctx.exists(dst)) {
        if (ctx.dirExists(dst) and !ctx.isSymlink(dst)) {
            _ = ctx.removeTree(dst);
        } else {
            _ = ctx.removeFile(dst);
        }
    }
    const target_kind = std.Io.Dir.cwd().statFile(ctx.io, src, .{}) catch null;
    const is_dir = if (target_kind) |st| st.kind == .directory else false;
    try std.Io.Dir.cwd().symLink(ctx.io, target, dst, .{ .is_directory = is_dir });
}

/// Copy one entry preserving symlinks as symlinks (shutil.copy2 /
/// copytree(symlinks=True) semantics), without wrapping errors.
pub fn copyEntryRaw(ctx: *const Ctx, src: []const u8, dst: []const u8) !void {
    const st = try std.Io.Dir.cwd().statFile(ctx.io, src, .{ .follow_symlinks = false });
    switch (st.kind) {
        .sym_link => try copySymlinkRaw(ctx, src, dst),
        .directory => try copyTree(ctx, src, dst, .{}),
        .file => try copyFileRaw(ctx, src, dst),
        else => {},
    }
}

/// Public no-follow copy of one file/symlink/directory (used by snapshots,
/// prefsseed extras and backups host capture).
pub fn copyEntry(ctx: *const Ctx, src: []const u8, dst: []const u8) !void {
    return copyEntryRaw(ctx, src, dst);
}

fn isExcluded(name: []const u8, excludes: []const []const u8) bool {
    for (excludes) |e| {
        if (std.mem.eql(u8, e, name)) return true;
    }
    return false;
}

fn copyFileOrHardLink(state: *CopyState, src: []const u8, dst: []const u8, st: std.Io.File.Stat) !void {
    const ctx = state.ctx;
    if (!state.opts.hard_links or st.nlink <= 1) return copyFileRaw(ctx, src, dst);
    const key = LinkKey{ .inode = st.inode, .size = st.size };
    if (state.links.get(key)) |first_dst| {
        if (std.fs.path.dirname(dst)) |d| try ctx.makeDir(d);
        if (ctx.isSymlink(dst) or ctx.exists(dst)) _ = ctx.removeFile(dst);
        std.Io.Dir.cwd().hardLink(first_dst, std.Io.Dir.cwd(), dst, ctx.io, .{}) catch {
            return copyFileRaw(ctx, src, dst);
        };
        return;
    }
    try copyFileRaw(ctx, src, dst);
    state.links.put(key, dst) catch {};
}

fn setDirMeta(ctx: *const Ctx, dst: []const u8, st: std.Io.File.Stat) void {
    setTimes(ctx, dst, st);
    std.Io.Dir.cwd().setFilePermissions(ctx.io, dst, st.permissions, .{ .follow_symlinks = false }) catch {};
}

fn copyTreeImpl(state: *CopyState, src: []const u8, dst: []const u8, is_top: bool) !void {
    const ctx = state.ctx;
    try ctx.makeDir(dst);
    const dir_st = std.Io.Dir.cwd().statFile(ctx.io, src, .{ .follow_symlinks = false }) catch null;
    var dir = openDirMaybe(ctx, src) orelse return error.FileNotFound;
    defer dir.close(ctx.io);

    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        if (is_top and isExcluded(entry.name, state.opts.exclude_top)) continue;
        try names.append(ctx.alloc, try ctx.alloc.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);

    for (names.items) |name| {
        const src_child = try ctx.join(&.{ src, name });
        const dst_child = try ctx.join(&.{ dst, name });
        const st = try std.Io.Dir.cwd().statFile(ctx.io, src_child, .{ .follow_symlinks = false });
        switch (st.kind) {
            .sym_link => try copySymlinkRaw(ctx, src_child, dst_child),
            .directory => try copyTreeImpl(state, src_child, dst_child, false),
            .file => {
                try copyFileOrHardLink(state, src_child, dst_child, st);
                state.copied += st.size;
                if (state.total > 0) {
                    const pct_u: u64 = @min(@as(u64, 99), (state.copied * 100) / state.total);
                    const pct: i64 = @intCast(pct_u);
                    if (pct > state.last_pct) {
                        state.last_pct = pct;
                        callProgress(state, @intCast(pct_u));
                    }
                }
            },
            else => {},
        }
    }

    if (dir_st) |dst_st| setDirMeta(ctx, dst, dst_st);

    if (state.opts.delete) {
        // rsync --delete: remove destination entries absent from the source.
        var dst_dir = openDirMaybe(ctx, dst) orelse return;
        defer dst_dir.close(ctx.io);
        var dit = dst_dir.iterate();
        while (dit.next(ctx.io) catch null) |entry| {
            if (is_top and isExcluded(entry.name, state.opts.exclude_top)) continue;
            if (isExcluded(entry.name, names.items)) continue;
            const extra = try ctx.join(&.{ dst, entry.name });
            if (ctx.isSymlink(extra) or ctx.fileExists(extra)) {
                _ = ctx.removeFile(extra);
            } else {
                _ = ctx.removeTree(extra);
            }
        }
    }
}

/// Copy a directory tree exactly: symlinks as symlinks, modes and times kept.
/// Raises error.CloneFailed on any failure (except out-of-memory).
pub fn copyTree(ctx: *const Ctx, src: []const u8, dst: []const u8, opts: CopyOptions) !void {
    if (std.fs.path.dirname(dst)) |d| try ctx.makeDir(d);
    try ctx.makeDir(dst);
    var state = CopyState{
        .ctx = ctx,
        .opts = opts,
        .total = if (opts.progress != null) du(ctx, src) else 0,
        .links = std.AutoHashMap(LinkKey, []const u8).init(ctx.alloc),
    };
    defer state.links.deinit();
    copyTreeImpl(&state, src, dst, true) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.CloneFailed,
    };
    if (opts.progress) |f| f(opts.progress_ctx, 100);
}



pub fn isInside(path: []const u8, parent: []const u8) bool {
    var par = parent;
    while (par.len > 1 and par[par.len - 1] == '/') par = par[0 .. par.len - 1];
    var pth = path;
    while (pth.len > 1 and pth[pth.len - 1] == '/') pth = pth[0 .. pth.len - 1];
    if (std.mem.eql(u8, pth, par)) return true;
    if (par.len == 0) return true;
    if (par[par.len - 1] == '/') {
        return std.mem.startsWith(u8, pth, par);
    }
    return pth.len > par.len and std.mem.startsWith(u8, pth, par) and pth[par.len] == '/';
}

pub fn _is_inside(path: []const u8, parent: []const u8) bool {
    return isInside(path, parent);
}

/// Size on disk, not following symlinks out of the prefix.
pub fn du(ctx: *const Ctx, path: []const u8) u64 {
    if (ctx.isSymlink(path)) return 0;
    const st = std.Io.Dir.cwd().statFile(ctx.io, path, .{ .follow_symlinks = false }) catch return 0;
    if (st.kind == .file) return st.size;
    if (st.kind != .directory) return 0;
    return duWalk(ctx, path);
}

fn duWalk(ctx: *const Ctx, dir_path: []const u8) u64 {
    var total: u64 = 0;
    const dir_opt = openDirMaybe(ctx, dir_path) orelse return 0;
    var dir = dir_opt;
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        const child = ctx.join(&.{ dir_path, entry.name }) catch continue;
        const st = std.Io.Dir.cwd().statFile(ctx.io, child, .{ .follow_symlinks = false }) catch continue;
        switch (st.kind) {
            .directory => total += duWalk(ctx, child),
            .file => total += st.size,
            else => {},
        }
    }
    return total;
}

pub fn _du(ctx: *const Ctx, path: []const u8) u64 {
    return du(ctx, path);
}

const LinuxStatfs = extern struct {
    f_type: i64,
    f_bsize: i64,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_namelen: i64,
    f_frsize: i64,
    f_flags: i64,
    f_spare: [4]i64,
};

/// Free bytes available at the filesystem of `path` (nearest existing parent
/// is used when the leaf does not exist yet). Null when statfs fails.
pub fn freeSpace(ctx: *const Ctx, path_in: []const u8) ?u64 {
    var p = ctx.expandHome(path_in) catch return null;
    while (!ctx.exists(p)) {
        const parent = std.fs.path.dirname(p) orelse break;
        if (std.mem.eql(u8, parent, p)) break;
        p = parent;
    }
    const z = ctx.alloc.dupeSentinel(u8, p, 0) catch return null;
    var st: LinuxStatfs = undefined;
    const rc = std.os.linux.syscall2(.statfs, @intFromPtr(z.ptr), @intFromPtr(&st));
    if (std.os.linux.errno(rc) != .SUCCESS) return null;
    const block_size: u64 = if (st.f_frsize > 0) @intCast(st.f_frsize) else if (st.f_bsize > 0) @intCast(st.f_bsize) else 4096;
    return st.f_bavail * block_size;
}

pub const Device = struct { major: u32, minor: u32 };

/// st_dev of a path, via statx. Null on failure.
pub fn deviceOf(ctx: *const Ctx, path: []const u8) ?Device {
    const z = ctx.alloc.dupeSentinel(u8, path, 0) catch return null;
    var st: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(std.posix.AT.FDCWD, z.ptr, 0, .BASIC_STATS, &st);
    if (std.os.linux.errno(rc) != .SUCCESS) return null;
    return .{ .major = st.dev_major, .minor = st.dev_minor };
}

fn deviceKey(ctx: *const Ctx, path: []const u8) ?u64 {
    const dev = deviceOf(ctx, path) orelse return null;
    return (@as(u64, dev.major) << 32) | dev.minor;
}

pub fn deviceOfNearestExisting(ctx: *const Ctx, path: []const u8) ?u64 {
    var p = ctx.expandHome(path) catch return null;
    while (true) {
        if (deviceKey(ctx, p)) |key| return key;
        const parent = std.fs.path.dirname(p) orelse return null;
        if (std.mem.eql(u8, parent, p)) return null;
        p = parent;
    }
}

// ── native copies ────────────────────────────────────────────────────────────


