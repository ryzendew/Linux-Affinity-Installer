//! Tests split out from src/manager/liveness.zig.

const std = @import("std");
const testing = std.testing;
const mod = @import("liveness.zig");

const ctx_mod = @import("ctx.zig");
const AFFINITY = mod.AFFINITY;
const HOOK = mod.HOOK;
const SERVICE = mod.SERVICE;
const OTHER = mod.OTHER;
const SERVER = mod.SERVER;
const RUNNING = mod.RUNNING;
const LEFTOVERS = mod.LEFTOVERS;
const QUIET = mod.QUIET;
const HOOK_GRACE_SECONDS = mod.HOOK_GRACE_SECONDS;
const friendlyName = mod.friendlyName;
const Proc = mod.Proc;
const formatWhen = mod.formatWhen;
const Activity = mod.Activity;
const groupOf = mod.groupOf;
const group_of = mod.group_of;
const scan = mod.scan;
const StillRunning = mod.StillRunning;
const KillFn = mod.KillFn;
const SleepFn = mod.SleepFn;
const EndOptions = mod.EndOptions;
const endLeftovers = mod.endLeftovers;
const end_leftovers = mod.end_leftovers;
const Ctx = ctx_mod.Ctx;

const TICKS: f64 = 100.0;
const BOOT: i64 = 1_700_000_000;

const Fixture = struct {
    ctx: Ctx,
    root: []const u8,
    proc_root: []const u8,
    prefix: []const u8,
    other: []const u8,
    next_pid: i32 = 1000,

    fn spawn(self: *Fixture, comm: []const u8, started: f64, where: ?[]const u8) !i32 {
        const pid = self.next_pid;
        self.next_pid += 1;
        const alloc = self.ctx.alloc;
        const d = try std.fmt.allocPrint(alloc, "{s}/{d}", .{ self.proc_root, pid });
        try self.ctx.makeDir(d);
        const target = where orelse self.prefix;
        const environ = try std.fmt.allocPrint(alloc, "HOME=/home/x\x00WINEPREFIX={s}\x00", .{target});
        try self.ctx.writeFile(try std.fs.path.join(alloc, &.{ d, "environ" }), environ, null);
        try self.ctx.writeFile(try std.fs.path.join(alloc, &.{ d, "comm" }), try std.fmt.allocPrint(alloc, "{s}\n", .{comm}), null);
        const ticks_i: i64 = @intFromFloat(@floor((started - @as(f64, @floatFromInt(BOOT))) * TICKS));
        const stat = try std.fmt.allocPrint(alloc, "{d} ({s}) S 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 {d} 0 0\n", .{ pid, comm, ticks_i });
        try self.ctx.writeFile(try std.fs.path.join(alloc, &.{ d, "stat" }), stat, null);
        return pid;
    }

    fn scanSelf(self: *Fixture, prefix: ?[]const u8) !Activity {
        return scan(&self.ctx, prefix orelse self.prefix, self.proc_root);
    }
};

fn makeFixture(arena: *std.heap.ArenaAllocator) !Fixture {
    const alloc = arena.allocator();
    const io = std.testing.io;
    const stamp = std.Io.Timestamp.now(io, .awake);
    const token: i64 = @intCast(@mod(stamp.nanoseconds, 1_000_000_000_000));
    const root = try std.fmt.allocPrint(alloc, "/tmp/aol-liveness-test-{d}-{d}", .{ std.os.linux.getpid(), token });
    const ctx = Ctx{ .alloc = alloc, .io = io, .home = "/nonexistent-home", .environ = &.{} };
    try ctx.makeDir(root);
    const proc_root = try std.fs.path.join(alloc, &.{ root, "proc" });
    try ctx.makeDir(proc_root);
    const prefix = try std.fs.path.join(alloc, &.{ root, ".AffinityLinux" });
    try ctx.makeDir(prefix);
    const other = try std.fs.path.join(alloc, &.{ root, ".AffinityLinux-winetest" });
    try ctx.makeDir(other);
    try ctx.writeFile(try std.fs.path.join(alloc, &.{ proc_root, "stat" }), try std.fmt.allocPrint(alloc, "cpu 1 2 3\nbtime {d}\n", .{BOOT}), null);
    return .{
        .ctx = ctx,
        .root = root,
        .proc_root = proc_root,
        .prefix = prefix,
        .other = other,
    };
}

fn nowFloat() f64 {
    const ts = std.Io.Timestamp.now(std.testing.io, .real);
    return @as(f64, @floatFromInt(ts.toMicroseconds())) / 1_000_000.0;
}

fn spawnLeftoversLike(fx: *Fixture) !void {
    const two_weeks_ago = nowFloat() - 14.0 * 86400.0;
    const comms = [_][]const u8{
        "services.exe", "explorer.exe", "svchost.exe", "plugplay.exe",
        "rpcss.exe",    "AffinityHook.ex", "conhost.exe", "crashpad_handle",
    };
    for (comms) |comm| _ = try fx.spawn(comm, two_weeks_ago, null);
    _ = try fx.spawn("keyspy.exe", two_weeks_ago + 1000.0, null);
}

test "liveness: leftovers are not running" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx = try makeFixture(&arena);
    defer _ = fx.ctx.removeTree(fx.root);
    try spawnLeftoversLike(&fx);

    const act = try fx.scanSelf(null);
    try std.testing.expectEqualStrings(LEFTOVERS, act.state());
    try std.testing.expectEqual(@as(usize, 0), (try act.runningPids(a)).len);
    const hooks = try act.of(HOOK, a);
    try std.testing.expectEqual(@as(usize, 1), hooks.len);
    try std.testing.expectEqualStrings("AffinityHook.exe", hooks[0].name());
    const others = try act.of(OTHER, a);
    try std.testing.expectEqual(@as(usize, 1), others.len);
    try std.testing.expectEqualStrings("keyspy.exe", others[0].name());
}

test "liveness: Affinity.exe is running" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx = try makeFixture(&arena);
    defer _ = fx.ctx.removeTree(fx.root);
    const pid = try fx.spawn("Affinity.exe", nowFloat() - 600.0, null);
    const act = try fx.scanSelf(null);
    try std.testing.expectEqualStrings(RUNNING, act.state());
    const pids = try act.runningPids(a);
    try std.testing.expectEqual(@as(usize, 1), pids.len);
    try std.testing.expectEqual(pid, pids[0]);
}

test "liveness: a launcher that has just started counts as running" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx = try makeFixture(&arena);
    defer _ = fx.ctx.removeTree(fx.root);
    const pid = try fx.spawn("AffinityHook.ex", nowFloat() - 10.0, null);
    const pids = try (try fx.scanSelf(null)).runningPids(a);
    try std.testing.expectEqual(@as(usize, 1), pids.len);
    try std.testing.expectEqual(pid, pids[0]);
}

test "liveness: a launcher long left alone is a leftover" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fx = try makeFixture(&arena);
    defer _ = fx.ctx.removeTree(fx.root);
    _ = try fx.spawn("AffinityHook.ex", nowFloat() - HOOK_GRACE_SECONDS - 60.0, null);
    try std.testing.expectEqualStrings(LEFTOVERS, (try fx.scanSelf(null)).state());
}

test "liveness: nothing at all is quiet" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fx = try makeFixture(&arena);
    defer _ = fx.ctx.removeTree(fx.root);
    try std.testing.expectEqualStrings(QUIET, (try fx.scanSelf(null)).state());
}

test "liveness: without a wineserver they are orphaned" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fx = try makeFixture(&arena);
    defer _ = fx.ctx.removeTree(fx.root);
    try spawnLeftoversLike(&fx);
    try std.testing.expect((try fx.scanSelf(null)).orphaned());
    _ = try fx.spawn("wineserver", nowFloat(), null);
    try std.testing.expect(!(try fx.scanSelf(null)).orphaned());
}

test "liveness: another prefix whose name starts the same is not counted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fx = try makeFixture(&arena);
    defer _ = fx.ctx.removeTree(fx.root);
    _ = try fx.spawn("Affinity.exe", nowFloat(), fx.other);
    try std.testing.expectEqualStrings(QUIET, (try fx.scanSelf(null)).state());
}

test "liveness: a prefix reached through a symlink is the same prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fx = try makeFixture(&arena);
    defer _ = fx.ctx.removeTree(fx.root);
    const link = try std.fs.path.join(alloc, &.{ fx.root, "work-link" });
    try std.Io.Dir.cwd().symLink(std.testing.io, fx.prefix, link, .{ .is_directory = true });
    _ = try fx.spawn("Affinity.exe", nowFloat(), link);
    try std.testing.expectEqualStrings(RUNNING, (try fx.scanSelf(null)).state());
}

test "liveness: summary says what is there and since when" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx = try makeFixture(&arena);
    defer _ = fx.ctx.removeTree(fx.root);
    try spawnLeftoversLike(&fx);
    const act = try fx.scanSelf(null);
    const text = try act.summary(a);
    try std.testing.expect(std.mem.indexOf(u8, text, "Affinity is not running") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "1 Affinity launcher;") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "keyspy.exe") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "will not exit by themselves") != null);
    const oldest = (try act.leftovers(a))[0];
    const when = try oldest.when(a);
    try std.testing.expect(std.mem.indexOf(u8, text, when[0..10]) != null);
}

test "liveness: groupOf classifies comm values" {
    try std.testing.expectEqualStrings(AFFINITY, groupOf("Affinity.exe"));
    try std.testing.expectEqualStrings(HOOK, groupOf("AffinityHook.ex"));
    try std.testing.expectEqualStrings(SERVER, groupOf("wineserver"));
    try std.testing.expectEqualStrings(SERVICE, groupOf("services.exe"));
    try std.testing.expectEqualStrings(OTHER, groupOf("keyspy.exe"));
}

const KillRecord = struct { pid: i32, sig: std.posix.SIG };
const KillState = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    proc_root: []const u8,
    sent: std.ArrayList(KillRecord) = .empty,
};

fn testKill(ctx: ?*anyopaque, pid: i32, sig: std.posix.SIG) anyerror!void {
    const st: *KillState = @ptrCast(@alignCast(ctx.?));
    try st.sent.append(st.alloc, .{ .pid = pid, .sig = sig });
    if (sig == std.posix.SIG.TERM and @mod(pid, 2) == 0) {
        const path = try std.fmt.allocPrint(st.alloc, "{s}/{d}", .{ st.proc_root, pid });
        std.Io.Dir.cwd().deleteTree(st.io, path) catch {};
    }
}

fn noSleep(_: ?*anyopaque, _: f64) void {}

test "liveness: ending leftovers terms then kills only this prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx = try makeFixture(&arena);
    defer _ = fx.ctx.removeTree(fx.root);
    try spawnLeftoversLike(&fx);
    const two_weeks_ago = nowFloat() - 14.0 * 86400.0;
    const elsewhere = try fx.spawn("services.exe", two_weeks_ago, fx.other);
    var ks = KillState{ .alloc = a, .io = fx.ctx.io, .proc_root = fx.proc_root };
    const notes = try endLeftovers(&fx.ctx, fx.prefix, .{
        .proc_root = fx.proc_root,
        .kill_fn = testKill,
        .kill_ctx = &ks,
        .sleep_fn = noSleep,
    });
    var termed: usize = 0;
    var killed_count: usize = 0;
    for (ks.sent.items) |rec| {
        try std.testing.expect(rec.pid != elsewhere);
        if (rec.sig == std.posix.SIG.TERM) termed += 1;
        if (rec.sig == std.posix.SIG.KILL) {
            killed_count += 1;
            try std.testing.expect(@mod(rec.pid, 2) == 1); // forced only what survived TERM
        }
    }
    try std.testing.expectEqual(@as(usize, 9), termed);
    try std.testing.expectEqual(@as(usize, 4), killed_count);
    var forced_note = false;
    for (notes) |n| {
        if (std.mem.indexOf(u8, n, "had to be forced") != null) forced_note = true;
    }
    try std.testing.expect(forced_note);
}

test "liveness: ending refuses if Affinity started meanwhile" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx = try makeFixture(&arena);
    defer _ = fx.ctx.removeTree(fx.root);
    try spawnLeftoversLike(&fx);
    _ = try fx.spawn("Affinity.exe", nowFloat(), null);
    var ks = KillState{ .alloc = a, .io = fx.ctx.io, .proc_root = fx.proc_root };
    try std.testing.expectError(error.StillRunning, endLeftovers(&fx.ctx, fx.prefix, .{
        .proc_root = fx.proc_root,
        .kill_fn = testKill,
        .kill_ctx = &ks,
        .sleep_fn = noSleep,
    }));
    try std.testing.expectEqual(@as(usize, 0), ks.sent.items.len);
}

test "liveness: a hung Affinity is ended only when asked explicitly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx = try makeFixture(&arena);
    defer _ = fx.ctx.removeTree(fx.root);
    const pid = try fx.spawn("Affinity.exe", nowFloat() - 300.0, null);
    var ks = KillState{ .alloc = a, .io = fx.ctx.io, .proc_root = fx.proc_root };
    _ = try endLeftovers(&fx.ctx, fx.prefix, .{
        .include_affinity = true,
        .proc_root = fx.proc_root,
        .kill_fn = testKill,
        .kill_ctx = &ks,
        .sleep_fn = noSleep,
    });
    var saw_term = false;
    for (ks.sent.items) |rec| {
        if (rec.pid == pid and rec.sig == std.posix.SIG.TERM) saw_term = true;
    }
    try std.testing.expect(saw_term);
}
