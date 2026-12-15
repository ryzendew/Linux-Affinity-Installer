//! One operation at a time, across every prefix (port of oplock.py).
//!
//! In-memory lock guarded by a spinlock (Zig 0.18 has no std.Thread.Mutex;
//! the lock is held for nanoseconds and the contention case is worker
//! threads claiming once). A lock file would be a second source of truth;
//! the registry row written before an operation starts is what survives a
//! crash. Operations can carry an optional liveness oracle (`alive`) so the
//! watchdog sweep releases a claim whose worker thread demonstrably stopped.

const std = @import("std");

pub const Error = error{InUse};

pub const AliveFn = *const fn (ctx: ?*anyopaque) bool;
pub const NowFn = *const fn (ctx: ?*anyopaque) f64;

fn defaultNow(_: ?*anyopaque) f64 {
    var ts: std.posix.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) == 0) {
        return @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) / 1e9;
    }
    return 0;
}

pub const Operation = struct {
    prefix: []const u8,
    label: []const u8,
    source: []const u8 = "manager",
    started: f64,
    alive: ?AliveFn = null,
    alive_ctx: ?*anyopaque = null,
    clock: Clock = .{},

    pub const Clock = struct { fn_ctx: ?*anyopaque = null, fn_ptr: NowFn = &defaultNow };

    pub fn seconds(self: *const Operation) i64 {
        return @intFromFloat(self.clock.fn_ptr(self.clock.fn_ctx) - self.started);
    }

    /// Only ever true when something vouched for it; no oracle = presumed
    /// running for as long as it is held.
    pub fn finished(self: *const Operation) bool {
        const f = self.alive orelse return false;
        return !f(self.alive_ctx);
    }

    pub fn elapsed(self: *const Operation, alloc: std.mem.Allocator) ![]const u8 {
        const s = self.seconds();
        if (s < 60) return std.fmt.allocPrint(alloc, "{d}s", .{s});
        return std.fmt.allocPrint(alloc, "{d}m {d:0>2}s", .{ @divTrunc(s, 60), @mod(s, 60) });
    }

    pub fn describe(self: *const Operation, alloc: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(alloc, "{s} on {s} ({s})", .{ self.label, self.prefix, try self.elapsed(alloc) });
    }
};

pub const OperationLock = struct {
    held: ?Operation = null,
    spin: std.atomic.Value(bool) = .init(false),
    now_ctx: ?*anyopaque = null,
    now_fn: NowFn = &defaultNow,

    pub const LONG_SECONDS: i64 = 20 * 60;
    pub const SWEEP_GRACE: i64 = 5;

    fn lock(self: *OperationLock) void {
        while (self.spin.swap(true, .acquire)) std.atomic.spinLoopHint();
    }
    fn unlock(self: *OperationLock) void {
        self.spin.store(false, .release);
    }
    fn now(self: *OperationLock) f64 {
        return self.now_fn(self.now_ctx);
    }

    pub fn setClock(self: *OperationLock, ctx: ?*anyopaque, f: NowFn) void {
        self.lock();
        defer self.unlock();
        self.now_ctx = ctx;
        self.now_fn = f;
    }

    pub fn current(self: *OperationLock) ?Operation {
        self.lock();
        defer self.unlock();
        return self.held;
    }

    /// Take the lock, or error.InUse (inspect `current()` for what holds it).
    /// Re-claiming for the same prefix is still a refusal.
    pub fn claim(self: *OperationLock, prefix: []const u8, label: []const u8, source: []const u8, alive: ?AliveFn, alive_ctx: ?*anyopaque) Error!Operation {
        self.lock();
        defer self.unlock();
        if (self.held != null) return error.InUse;
        self.held = .{
            .prefix = prefix,
            .label = label,
            .source = source,
            .started = self.now(),
            .alive = alive,
            .alive_ctx = alive_ctx,
            .clock = .{ .fn_ctx = self.now_ctx, .fn_ptr = self.now_fn },
        };
        return self.held.?;
    }

    /// The reentrant door: same prefix keeps the claim and is relabelled;
    /// another prefix is refused.
    pub fn hold(self: *OperationLock, prefix: []const u8, label: []const u8, source: []const u8, alive: ?AliveFn, alive_ctx: ?*anyopaque) Error!Operation {
        self.lock();
        if (self.held) |*cur| {
            if (std.mem.eql(u8, cur.prefix, prefix)) {
                cur.label = label;
                if (alive != null) {
                    cur.alive = alive;
                    cur.alive_ctx = alive_ctx;
                }
                const out = cur.*;
                self.unlock();
                return out;
            }
            self.unlock();
            return error.InUse;
        }
        self.unlock();
        return self.claim(prefix, label, source, alive, alive_ctx);
    }

    pub fn release(self: *OperationLock, prefix: ?[]const u8) ?Operation {
        self.lock();
        defer self.unlock();
        const cur = self.held orelse return null;
        if (prefix) |p| {
            if (!std.mem.eql(u8, p, cur.prefix)) return null;
        }
        self.held = null;
        return cur;
    }

    pub fn sweep(self: *OperationLock) ?Operation {
        self.lock();
        defer self.unlock();
        const cur = self.held orelse return null;
        if (cur.seconds() < SWEEP_GRACE) return null;
        if (!cur.finished()) return null;
        self.held = null;
        return cur;
    }

    pub fn cautionFor(self: *OperationLock, alloc: std.mem.Allocator, prefix: []const u8) !?[]const u8 {
        const cur = self.current() orelse return null;
        if (std.mem.eql(u8, cur.prefix, prefix)) return null;
        var tail: []const u8 = "Only one prefix can be worked on at a time, so actions here are unavailable until it finishes.";
        if (cur.seconds() >= LONG_SECONDS) {
            tail = "Only one prefix can be worked on at a time, so actions here are unavailable until it finishes. If you are certain it has stopped, release it from the prefix list.";
        }
        const el = try cur.elapsed(alloc);
        defer alloc.free(el);
        const out = try std.fmt.allocPrint(alloc, "{s} is running on {s} ({s}). {s}", .{
            cur.label, cur.prefix, el, tail,
        });
        return out;
    }

    pub fn statusFor(self: *OperationLock, alloc: std.mem.Allocator, prefix: []const u8) !?[]const u8 {
        const cur = self.current() orelse return null;
        if (!std.mem.eql(u8, cur.prefix, prefix)) return null;
        const el = try cur.elapsed(alloc);
        defer alloc.free(el);
        const out = try std.fmt.allocPrint(alloc, "{s} ({s})", .{ cur.label, el });
        return out;
    }
};

const testing = std.testing;
const TestClock = struct {
    var t: f64 = 1000;
    fn now(_: ?*anyopaque) f64 {
        return t;
    }
};

test "oplock claim/refuse/release and reentrant hold" {
    TestClock.t = 1000;
    var lock = OperationLock{};
    lock.setClock(null, &TestClock.now);
    const op = try lock.claim("3.3 Test", "Install Affinity", "manager", null, null);
    try testing.expectEqualStrings("3.3 Test", op.prefix);
    try testing.expectError(error.InUse, lock.claim("Working", "Clean", "manager", null, null));
    try testing.expectError(error.InUse, lock.claim("3.3 Test", "Clone", "manager", null, null));
    try testing.expect(lock.release("Other") == null);
    try testing.expect(lock.current() != null);
    const rel = lock.release(null).?;
    try testing.expectEqualStrings("Install Affinity", rel.label);
    try testing.expect(lock.current() == null);
    try testing.expect(lock.release(null) == null);

    _ = try lock.hold("P", "One-Click", "setup", null, null);
    const again = try lock.hold("P", "Setup Wine", "setup", null, null);
    try testing.expectEqualStrings("Setup Wine", again.label);
    try testing.expectError(error.InUse, lock.hold("Other", "Clean", "setup", null, null));
    const el = try again.elapsed(testing.allocator);
    defer testing.allocator.free(el);
    try testing.expectEqualStrings("0s", el);
}

const Alive = struct {
    var yes: bool = true;
    fn check(_: ?*anyopaque) bool {
        return yes;
    }
};

test "oplock sweep honours grace and oracle" {
    TestClock.t = 1000;
    var lock = OperationLock{};
    lock.setClock(null, &TestClock.now);
    Alive.yes = true;
    _ = try lock.claim("P", "Install", "manager", &Alive.check, null);
    TestClock.t += 3600;
    try testing.expect(lock.sweep() == null);
    Alive.yes = false;
    try testing.expect(lock.sweep() != null);
    try testing.expect(lock.current() == null);

    TestClock.t = 5000;
    Alive.yes = false;
    _ = try lock.claim("P", "Install", "manager", &Alive.check, null);
    try testing.expect(lock.sweep() == null); // grace not up
    TestClock.t += 4;
    try testing.expect(lock.sweep() == null);
    TestClock.t += 2;
    try testing.expect(lock.sweep() != null);
}

test "oplock caution and status" {
    TestClock.t = 1000;
    var lock = OperationLock{};
    lock.setClock(null, &TestClock.now);
    try testing.expect(try lock.cautionFor(testing.allocator, "W") == null);
    _ = try lock.claim("3.3 Test", "Install Affinity", "manager", null, null);
    try testing.expect(try lock.cautionFor(testing.allocator, "3.3 Test") == null);
    const c = (try lock.cautionFor(testing.allocator, "Working")).?;
    defer testing.allocator.free(c);
    try testing.expect(std.mem.indexOf(u8, c, "3.3 Test") != null);
    try testing.expect(std.mem.indexOf(u8, c, "unavailable") != null);
    try testing.expect(std.mem.indexOf(u8, c, "release it") == null);
    TestClock.t += OperationLock.LONG_SECONDS;
    const c2 = (try lock.cautionFor(testing.allocator, "Working")).?;
    defer testing.allocator.free(c2);
    try testing.expect(std.mem.indexOf(u8, c2, "release it") != null);
    const s = (try lock.statusFor(testing.allocator, "3.3 Test")).?;
    defer testing.allocator.free(s);
    try testing.expect(std.mem.startsWith(u8, s, "Install Affinity"));
    try testing.expect(try lock.statusFor(testing.allocator, "Other") == null);
}
