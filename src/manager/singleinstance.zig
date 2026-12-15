//! One manager at a time, and know what else is already running.
//!
//! Port of `AffinityManager/affinity_manager/singleinstance.py`. The lock is a
//! small JSON file (`<manager_dir>/manager.lock`) holding pid, version and
//! start time; stale locks are taken over, and a standalone installer running
//! outside the manager is reported as a warning naming its prefix.

const std = @import("std");
const ctx_mod = @import("ctx.zig");
const registry = @import("registry.zig");
const Ctx = ctx_mod.Ctx;

pub const REFUSE = "refuse";
pub const WARN = "warn";
pub const CLEAR = "clear";

pub const INSTALLER_SCRIPT = "AffinityLinuxInstaller.py";

pub const Conflict = struct {
    action: []const u8, // REFUSE | WARN | CLEAR
    kind: []const u8, // manager | installer | none
    pid: ?i32 = null,
    version: ?[]const u8 = null,
    detail: []const u8,

    pub fn mayStart(self: *const Conflict) bool {
        return !std.mem.eql(u8, self.action, REFUSE);
    }

    // Python-parity alias.
    pub fn may_start(self: *const Conflict) bool {
        return self.mayStart();
    }
};

pub const Lock = struct {
    pid: i32,
    version: ?[]const u8 = null,
    started: ?[]const u8 = null,
};

pub const InstallerProcess = struct {
    pid: i32,
    prefix: ?[]const u8 = null,
};

pub const CheckOptions = struct {
    proc_root: []const u8 = "/proc",
    exclude_pid: ?i32 = null,
};

fn ownPid() i32 {
    return @intCast(std.os.linux.getpid());
}

/// `Path.home() / ...`-style manager metadata path.
pub fn lockPath(ctx: *const Ctx) ![]const u8 {
    const dir = try registry.managerDir(ctx);
    return ctx.join(&.{ dir, "manager.lock" });
}

/// Is this pid a live process? PermissionDenied still means alive -- it is
/// someone else's process, just not ours to signal.
pub fn alive(pid: i32) bool {
    if (pid <= 0) return false;
    const sig0: std.posix.SIG = @fromBackingInt(@intCast(0));
    std.posix.kill(@intCast(pid), sig0) catch |err| switch (err) {
        error.ProcessNotFound => return false,
        error.PermissionDenied => return true,
        else => return true,
    };
    return true;
}

fn readProcFile(ctx: *const Ctx, path: []const u8, max: usize) ?[]const u8 {
    return ctx.readFileOrNull(path, max);
}

/// `/proc/<pid>/cmdline` with NUL separators replaced by spaces.
pub fn cmdlineAt(ctx: *const Ctx, pid: i32, proc_root: []const u8) []const u8 {
    const path = ctx.path("{s}/{d}/cmdline", .{ proc_root, pid }) catch return "";
    const raw = readProcFile(ctx, path, 4 * 1024 * 1024) orelse return "";
    var out: std.ArrayList(u8) = .empty;
    out.ensureTotalCapacity(ctx.alloc, raw.len) catch return "";
    for (raw) |c| out.appendAssumeCapacity(if (c == 0) ' ' else c);
    return out.items;
}

pub fn cmdline(ctx: *const Ctx, pid: i32) []const u8 {
    return cmdlineAt(ctx, pid, "/proc");
}

/// AFFINITY_INSTALL_DIR out of a process's own environment.
pub fn prefixOfAt(ctx: *const Ctx, pid: i32, proc_root: []const u8) ?[]const u8 {
    const path = ctx.path("{s}/{d}/environ", .{ proc_root, pid }) catch return null;
    const raw = readProcFile(ctx, path, 16 * 1024 * 1024) orelse return null;
    const prefix = "AFFINITY_INSTALL_DIR=";
    var it = std.mem.splitScalar(u8, raw, 0);
    while (it.next()) |entry| {
        if (std.mem.startsWith(u8, entry, prefix)) {
            return ctx.alloc.dupe(u8, entry[prefix.len..]) catch null;
        }
    }
    return null;
}

pub fn prefixOf(ctx: *const Ctx, pid: i32) ?[]const u8 {
    return prefixOfAt(ctx, pid, "/proc");
}

fn parsePidValue(v: std.json.Value) ?i32 {
    const min_i32: f64 = @floatFromInt(std.math.minInt(i32));
    const max_i32: f64 = @floatFromInt(std.math.maxInt(i32));
    const i: i64 = switch (v) {
        .integer => |n| n,
        .float => |f| blk: {
            if (!std.math.isFinite(f) or @floor(f) != f or f < min_i32 or f > max_i32) return null;
            break :blk @intFromFloat(f);
        },
        .number_string, .string => |s| std.fmt.parseInt(i64, s, 10) catch return null,
        else => return null,
    };
    if (i == 0 or i < std.math.minInt(i32) or i > std.math.maxInt(i32)) return null;
    return @intCast(i);
}

fn optJsonString(alloc: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| alloc.dupe(u8, s) catch null,
        else => null,
    };
}

/// Read the lock file; missing/corrupt/non-object/no-pid files yield null.
pub fn readLock(ctx: *const Ctx) ?Lock {
    const path = lockPath(ctx) catch return null;
    const text = ctx.readFileOrNull(path, 64 * 1024) orelse return null;
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.alloc, text, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;
    const pid_v = obj.get("pid") orelse return null;
    const pid = parsePidValue(pid_v) orelse return null;
    return .{
        .pid = pid,
        .version = optJsonString(ctx.alloc, obj, "version"),
        .started = optJsonString(ctx.alloc, obj, "started"),
    };
}

fn isDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

/// Any AffinityLinuxInstaller.py running as its own process. Matched on the
/// command line, which a hosted installer (no process of its own) cannot hit.
pub fn findStandaloneInstallerIn(ctx: *const Ctx, exclude_pid: ?i32, proc_root: []const u8) ![]InstallerProcess {
    const alloc = ctx.alloc;
    var found: std.ArrayList(InstallerProcess) = .empty;
    const dir_opt: ?std.Io.Dir = if (std.fs.path.isAbsolute(proc_root))
        std.Io.Dir.openDirAbsolute(ctx.io, proc_root, .{ .iterate = true }) catch return found.toOwnedSlice(alloc)
    else
        std.Io.Dir.cwd().openDir(ctx.io, proc_root, .{ .iterate = true }) catch return found.toOwnedSlice(alloc);
    var dir = dir_opt.?;
    defer dir.close(ctx.io);

    const self_pid = ownPid();
    var it = dir.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        if (!isDigits(entry.name)) continue;
        const pid = std.fmt.parseInt(i32, entry.name, 10) catch continue;
        if (pid == self_pid) continue;
        if (exclude_pid) |ex| if (pid == ex) continue;
        const line = cmdlineAt(ctx, pid, proc_root);
        if (std.mem.indexOf(u8, line, INSTALLER_SCRIPT) != null and std.mem.indexOf(u8, line, "python") != null) {
            try found.append(alloc, .{ .pid = pid, .prefix = prefixOfAt(ctx, pid, proc_root) });
        }
    }
    return found.toOwnedSlice(alloc);
}

pub fn findStandaloneInstaller(ctx: *const Ctx, exclude_pid: ?i32) ![]InstallerProcess {
    return findStandaloneInstallerIn(ctx, exclude_pid, "/proc");
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (hay.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// The Python manager is python; the native port is its own binary. A lock
/// pid belongs to a manager when its cmdline still looks like either.
fn isManagerCmdline(ctx: *const Ctx, line: []const u8) bool {
    if (containsIgnoreCase(line, "python")) return true;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = @import("../platform/paths.zig").executablePath(ctx.io, &buf) catch return false;
    const base = std.fs.path.basename(buf[0..exe]);
    return base.len > 0 and std.mem.indexOf(u8, line, base) != null;
}

/// What, if anything, is already running. Nothing is written.
pub fn checkWith(ctx: *const Ctx, version: []const u8, opts: CheckOptions) !Conflict {
    const alloc = ctx.alloc;
    if (readLock(ctx)) |existing| {
        const pid = existing.pid;
        if (alive(pid) and isManagerCmdline(ctx, cmdlineAt(ctx, pid, opts.proc_root))) {
            const other = existing.version;
            if (other != null and std.mem.eql(u8, other.?, version)) {
                return .{
                    .action = REFUSE,
                    .kind = "manager",
                    .pid = pid,
                    .version = other,
                    .detail = try std.fmt.allocPrint(alloc, "Affinity Linux Manager is already running (pid {d}). Two copies would both write the prefix list and both drive the same package manager.", .{pid}),
                };
            }
            return .{
                .action = WARN,
                .kind = "manager",
                .pid = pid,
                .version = other,
                .detail = try std.fmt.allocPrint(alloc, "A different version of the manager is running (pid {d}, version {s}; this is {s}). Starting a second one risks two writers to the prefix list.", .{
                    pid,
                    other orelse "unknown",
                    version,
                }),
            };
        }
    }

    const standalone = try findStandaloneInstallerIn(ctx, opts.exclude_pid, opts.proc_root);
    if (standalone.len > 0) {
        const first = standalone[0];
        const where = if (first.prefix) |p| if (p.len > 0)
            try std.fmt.allocPrint(alloc, " on {s}", .{p})
        else
            "" else "";
        return .{
            .action = WARN,
            .kind = "installer",
            .pid = first.pid,
            .version = null,
            .detail = try std.fmt.allocPrint(alloc, "The standalone installer is running (pid {d}){s}. It works outside the manager, so operations started here could collide with it -- both use the system package manager.", .{ first.pid, where }),
        };
    }

    return .{
        .action = CLEAR,
        .kind = "none",
        .pid = null,
        .version = null,
        .detail = "Nothing else is running.",
    };
}

pub fn check(ctx: *const Ctx, version: []const u8) !Conflict {
    return checkWith(ctx, version, .{});
}

pub fn checkIn(ctx: *const Ctx, version: []const u8, proc_root: []const u8) !Conflict {
    return checkWith(ctx, version, .{ .proc_root = proc_root });
}

/// Record that we are running. Call only after check() allowed it.
pub fn acquire(ctx: *const Ctx, version: []const u8) ![]const u8 {
    const alloc = ctx.alloc;
    const path = try lockPath(ctx);
    const started = try ctx_mod.isoNow(alloc, ctx.nowSecs());
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "{\n  \"pid\": ");
    try out.print(alloc, "{d}", .{ownPid()});
    try out.appendSlice(alloc, ",\n  \"version\": ");
    try ctx_mod.jsonQuote(&out, alloc, version);
    try out.appendSlice(alloc, ",\n  \"started\": ");
    try ctx_mod.jsonQuote(&out, alloc, started);
    try out.appendSlice(alloc, "\n}\n");
    try ctx.writeFileAtomic(path, out.items, null);
    return path;
}

/// Give up the lock, but only if it is still ours.
pub fn release(ctx: *const Ctx) void {
    const existing = readLock(ctx) orelse return;
    if (existing.pid == ownPid()) {
        const path = lockPath(ctx) catch return;
        _ = ctx.removeFile(path);
    }
}

// Python-parity aliases.
pub fn lock_path(ctx: *const Ctx) ![]const u8 {
    return lockPath(ctx);
}
pub fn read_lock(ctx: *const Ctx) ?Lock {
    return readLock(ctx);
}
pub fn _alive(pid: i32) bool {
    return alive(pid);
}
pub fn _cmdline(ctx: *const Ctx, pid: i32) []const u8 {
    return cmdline(ctx, pid);
}
pub fn _prefix_of(ctx: *const Ctx, pid: i32) ?[]const u8 {
    return prefixOf(ctx, pid);
}
pub fn find_standalone_installer(ctx: *const Ctx, exclude_pid: ?i32) ![]InstallerProcess {
    return findStandaloneInstaller(ctx, exclude_pid);
}

// ------------------------------------------------------------------- tests --

const TestEnv = struct {
    ctx: Ctx,
    root: []const u8,
    proc_root: []const u8,
};

fn makeTestEnv(arena: *std.heap.ArenaAllocator) !TestEnv {
    const alloc = arena.allocator();
    const io = std.testing.io;
    const stamp = std.Io.Timestamp.now(io, .awake);
    const token: i64 = @intCast(@mod(stamp.nanoseconds, 1_000_000_000_000));
    const root = try std.fmt.allocPrint(alloc, "/tmp/aol-single-test-{d}-{d}", .{ std.os.linux.getpid(), token });
    const env_var = try std.fmt.allocPrintSentinel(alloc, "AFFINITY_MANAGER_HOME={s}", .{root}, 0);
    const env = try alloc.alloc([*:0]const u8, 1);
    env[0] = env_var.ptr;
    const ctx = Ctx{ .alloc = alloc, .io = io, .home = root, .environ = env };
    try ctx.makeDir(root);
    const proc_root = try std.fs.path.join(alloc, &.{ root, "proc" });
    try ctx.makeDir(proc_root);
    return .{ .ctx = ctx, .root = root, .proc_root = proc_root };
}

fn writeProc(ctx: *const Ctx, proc_root: []const u8, pid: i32, cmdline_bytes: []const u8, environ_bytes: ?[]const u8) !void {
    const dir = try ctx.path("{s}/{d}", .{ proc_root, pid });
    try ctx.makeDir(dir);
    try ctx.writeFile(try ctx.path("{s}/{d}/cmdline", .{ proc_root, pid }), cmdline_bytes, null);
    if (environ_bytes) |e| {
        try ctx.writeFile(try ctx.path("{s}/{d}/environ", .{ proc_root, pid }), e, null);
    }
}

fn writeLock(ctx: *const Ctx, pid: i32, version: []const u8) !void {
    const path = try lockPath(ctx);
    const text = try std.fmt.allocPrint(ctx.alloc, "{{\"pid\": {d}, \"version\": \"{s}\", \"started\": \"now\"}}", .{ pid, version });
    try ctx.writeFile(path, text, null);
}

test "singleinstance: nothing running is clear" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    const c = try checkIn(&env.ctx, "1.0", env.proc_root);
    try std.testing.expectEqualStrings(CLEAR, c.action);
    try std.testing.expectEqualStrings("none", c.kind);
    try std.testing.expect(c.mayStart());
    try std.testing.expect(c.may_start());
}

test "singleinstance: same version running is refused; different version warns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    const mine = std.os.linux.getpid();
    const me: i32 = @intCast(mine);
    try writeProc(&env.ctx, env.proc_root, me, "python3\x00manager.py\x00", null);

    try writeLock(&env.ctx, me, "1.0");
    const refused = try checkIn(&env.ctx, "1.0", env.proc_root);
    try std.testing.expectEqualStrings(REFUSE, refused.action);
    try std.testing.expectEqualStrings("manager", refused.kind);
    try std.testing.expect(!refused.mayStart());
    try std.testing.expect(std.mem.indexOf(u8, refused.detail, try std.fmt.allocPrint(arena.allocator(), "{d}", .{me})) != null);

    try writeLock(&env.ctx, me, "0.9");
    const warn = try checkIn(&env.ctx, "1.0", env.proc_root);
    try std.testing.expectEqualStrings(WARN, warn.action);
    try std.testing.expect(warn.mayStart());
    try std.testing.expect(std.mem.indexOf(u8, warn.detail, "0.9") != null);
    try std.testing.expect(std.mem.indexOf(u8, warn.detail, "1.0") != null);
}

test "singleinstance: stale lock is taken over; recycled pid is not us" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);

    var dead: i32 = 999999;
    while (alive(dead)) dead -= 1;
    try writeLock(&env.ctx, dead, "1.0");
    const c = try checkIn(&env.ctx, "1.0", env.proc_root);
    try std.testing.expectEqualStrings(CLEAR, c.action);

    const me: i32 = @intCast(std.os.linux.getpid());
    try writeLock(&env.ctx, me, "1.0");
    try writeProc(&env.ctx, env.proc_root, me, "/usr/bin/some-other-thing\x00", null);
    const c2 = try checkIn(&env.ctx, "1.0", env.proc_root);
    try std.testing.expectEqualStrings(CLEAR, c2.action);
}

test "singleinstance: standalone installer warns and names its prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    try writeProc(
        &env.ctx,
        env.proc_root,
        4242,
        "python3\x00/home/x/AffinityLinuxInstaller.py\x00",
        "HOME=/home/x\x00AFFINITY_INSTALL_DIR=/home/x/.AffinityLinux\x00",
    );
    const c = try checkIn(&env.ctx, "1.0", env.proc_root);
    try std.testing.expectEqualStrings(WARN, c.action);
    try std.testing.expectEqualStrings("installer", c.kind);
    try std.testing.expect(c.mayStart());
    try std.testing.expect(std.mem.indexOf(u8, c.detail, "4242") != null);
    try std.testing.expect(std.mem.indexOf(u8, c.detail, "/home/x/.AffinityLinux") != null);
}

test "singleinstance: acquire then release leaves nothing behind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);

    const path = try acquire(&env.ctx, "1.0");
    try std.testing.expectEqualStrings(try lockPath(&env.ctx), path);
    const lock = readLock(&env.ctx).?;
    try std.testing.expectEqual(@as(i32, @intCast(std.os.linux.getpid())), lock.pid);
    try std.testing.expectEqualStrings("1.0", lock.version.?);
    try std.testing.expect(lock.started != null and lock.started.?.len > 0);
    release(&env.ctx);
    try std.testing.expect(readLock(&env.ctx) == null);
}

test "singleinstance: release does not delete somebody else's lock" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);

    const other: i32 = @intCast(std.os.linux.getpid() + 1);
    try writeLock(&env.ctx, other, "1.0");
    release(&env.ctx);
    try std.testing.expect(readLock(&env.ctx) != null);
}

test "singleinstance: corrupt lock does not stop startup; scan excludes self" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    try env.ctx.writeFile(try lockPath(&env.ctx), "{not json", null);
    const c = try checkIn(&env.ctx, "1.0", env.proc_root);
    try std.testing.expectEqualStrings(CLEAR, c.action);

    const me: i32 = @intCast(std.os.linux.getpid());
    try writeProc(&env.ctx, env.proc_root, me, "python3\x00AffinityLinuxInstaller.py\x00", null);
    const none = try findStandaloneInstallerIn(&env.ctx, null, env.proc_root);
    try std.testing.expectEqual(@as(usize, 0), none.len);

    try writeProc(
        &env.ctx,
        env.proc_root,
        31337,
        "python3\x00/path/AffinityLinuxInstaller.py\x00",
        "AFFINITY_INSTALL_DIR=/p\x00",
    );
    const some = try findStandaloneInstallerIn(&env.ctx, null, env.proc_root);
    try std.testing.expectEqual(@as(usize, 1), some.len);
    try std.testing.expectEqual(@as(i32, 31337), some[0].pid);
    try std.testing.expectEqualStrings("/p", some[0].prefix.?);

    // explicit exclude hides the installer too
    const excluded = try findStandaloneInstallerIn(&env.ctx, 31337, env.proc_root);
    try std.testing.expectEqual(@as(usize, 0), excluded.len);
}

test "singleinstance: cmdline and environ helpers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    try writeProc(&env.ctx, env.proc_root, 77, "python3\x00script.py\x00", "A=1\x00AFFINITY_INSTALL_DIR=/tmp/p\x00B=2\x00");
    try std.testing.expectEqualStrings("python3 script.py ", cmdlineAt(&env.ctx, 77, env.proc_root));
    try std.testing.expectEqualStrings("/tmp/p", prefixOfAt(&env.ctx, 77, env.proc_root).?);
    try std.testing.expect(cmdlineAt(&env.ctx, 999, env.proc_root).len == 0);
    try std.testing.expect(prefixOfAt(&env.ctx, 999, env.proc_root) == null);
}
