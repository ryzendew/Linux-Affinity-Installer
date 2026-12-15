//! What is actually running in a prefix -- and what is only left behind.
//!
//! Port of `AffinityManager/affinity_manager/liveness.py`. Every process whose
//! own `WINEPREFIX` is a prefix is grouped:
//!
//!   AFFINITY   Affinity.exe -- and an AffinityHook.exe young enough to be in
//!              the middle of starting it (HOOK_GRACE_SECONDS).
//!   HOOK       an older AffinityHook.exe stranded by a session that is over.
//!   SERVICE    Wine's own background programs.
//!   OTHER      any other Windows program.
//!   SERVER     wineserver.
//!
//! Only the first group means Affinity is running. Read from /proc and nothing
//! else, so it is cheap enough to ask every second.

const std = @import("std");
const ctx_mod = @import("ctx.zig");
const Ctx = ctx_mod.Ctx;

pub const AFFINITY: []const u8 = "affinity";
pub const HOOK: []const u8 = "hook";
pub const SERVICE: []const u8 = "service";
pub const OTHER: []const u8 = "other";
pub const SERVER: []const u8 = "server";

pub const RUNNING: []const u8 = "running";
pub const LEFTOVERS: []const u8 = "leftovers";
pub const QUIET: []const u8 = "quiet";

/// How long a launcher may stand alone before it counts as left behind. A cold
/// start of Affinity 3 takes up to a minute before Affinity.exe exists.
pub const HOOK_GRACE_SECONDS: f64 = 120.0;

/// /proc/<pid>/comm is cut at 15 characters, so these are as comm spells them.
const service_names = std.StaticStringMap(void).initComptime(.{
    .{ "services.exe", {} },
    .{ "explorer.exe", {} },
    .{ "svchost.exe", {} },
    .{ "plugplay.exe", {} },
    .{ "rpcss.exe", {} },
    .{ "winedevice.exe", {} },
    .{ "conhost.exe", {} },
    .{ "crashpad_handle", {} },
    .{ "start.exe", {} },
    .{ "winemenubuilder", {} },
    .{ "wineboot.exe", {} },
    .{ "tabtip.exe", {} },
    .{ "rundll32.exe", {} },
});

/// The friendly names the UI shows for truncated comm values.
pub fn friendlyName(comm: []const u8) []const u8 {
    if (std.mem.eql(u8, comm, "crashpad_handle")) return "crashpad_handler";
    if (std.mem.eql(u8, comm, "AffinityHook.ex")) return "AffinityHook.exe";
    if (std.mem.eql(u8, comm, "winemenubuilder")) return "winemenubuilder.exe";
    return comm;
}

pub const Proc = struct {
    pid: i32,
    comm: []const u8,
    started: f64, // epoch seconds
    group: []const u8,

    pub fn name(self: *const Proc) []const u8 {
        return friendlyName(self.comm);
    }

    /// Seconds since the process started, never negative.
    pub fn age(self: *const Proc, now_secs: f64) f64 {
        return @max(0.0, now_secs - self.started);
    }

    /// `YYYY-MM-DD HH:MM` (UTC, matching the rest of this Zig port).
    pub fn when(self: *const Proc, alloc: std.mem.Allocator) ![]const u8 {
        return formatWhen(alloc, self.started);
    }
};

/// Format an epoch-seconds timestamp as `YYYY-MM-DD HH:MM` (UTC).
pub fn formatWhen(alloc: std.mem.Allocator, epoch_secs: f64) ![]const u8 {
    const secs_i: i64 = if (std.math.isFinite(epoch_secs))
        @intFromFloat(@floor(epoch_secs))
    else
        0;
    const secs: u64 = if (secs_i < 0) 0 else @intCast(secs_i);
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(alloc, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
    });
}

pub const Activity = struct {
    prefix: []const u8,
    procs: []Proc = &.{},

    /// Processes in one group (allocated slice copy, ordered by start time).
    pub fn of(self: *const Activity, group: []const u8, alloc: std.mem.Allocator) ![]Proc {
        var list: std.ArrayList(Proc) = .empty;
        for (self.procs) |p| {
            if (std.mem.eql(u8, p.group, group)) try list.append(alloc, p);
        }
        return list.toOwnedSlice(alloc);
    }

    pub fn state(self: *const Activity) []const u8 {
        for (self.procs) |p| {
            if (std.mem.eql(u8, p.group, AFFINITY)) return RUNNING;
        }
        return if (self.procs.len > 0) LEFTOVERS else QUIET;
    }

    /// Everything that is not a live Affinity process.
    pub fn leftovers(self: *const Activity, alloc: std.mem.Allocator) ![]Proc {
        var list: std.ArrayList(Proc) = .empty;
        for (self.procs) |p| {
            if (!std.mem.eql(u8, p.group, AFFINITY)) try list.append(alloc, p);
        }
        return list.toOwnedSlice(alloc);
    }

    /// Wine programs with no wineserver: stuck, and never exiting alone.
    pub fn orphaned(self: *const Activity) bool {
        if (self.procs.len == 0) return false;
        for (self.procs) |p| {
            if (std.mem.eql(u8, p.group, SERVER)) return false;
        }
        return true;
    }

    pub fn runningPids(self: *const Activity, alloc: std.mem.Allocator) ![]i32 {
        var list: std.ArrayList(i32) = .empty;
        for (self.procs) |p| {
            if (std.mem.eql(u8, p.group, AFFINITY)) try list.append(alloc, p.pid);
        }
        const out = try list.toOwnedSlice(alloc);
        std.mem.sort(i32, out, {}, struct {
            fn lt(_: void, a: i32, b: i32) bool {
                return a < b;
            }
        }.lt);
        return out;
    }

    pub fn running_pids(self: *const Activity, alloc: std.mem.Allocator) ![]i32 {
        return self.runningPids(alloc);
    }

    /// One sentence for a banner: what is there, and since when.
    pub fn summary(self: *const Activity, alloc: std.mem.Allocator) ![]const u8 {
        const st = self.state();
        if (std.mem.eql(u8, st, QUIET)) return alloc.dupe(u8, "Nothing is running in this prefix.");
        if (std.mem.eql(u8, st, RUNNING)) {
            var first: ?*const Proc = null;
            for (self.procs) |*p| {
                if (!std.mem.eql(u8, p.group, AFFINITY)) continue;
                if (first == null or p.started < first.?.started) first = p;
            }
            const f = first.?;
            return std.fmt.allocPrint(alloc, "Affinity is running (pid {d}, started {s}).", .{
                f.pid,
                try f.when(alloc),
            });
        }

        var hook_count: usize = 0;
        var service_count: usize = 0;
        var other_names: std.ArrayList([]const u8) = .empty;
        var oldest: ?*const Proc = null;
        for (self.procs) |*p| {
            if (std.mem.eql(u8, p.group, AFFINITY)) continue;
            if (oldest == null or p.started < oldest.?.started) oldest = p;
            if (std.mem.eql(u8, p.group, HOOK)) {
                hook_count += 1;
            } else if (std.mem.eql(u8, p.group, SERVICE)) {
                service_count += 1;
            } else if (std.mem.eql(u8, p.group, OTHER)) {
                const nm = p.name();
                var seen = false;
                for (other_names.items) |existing| {
                    if (std.mem.eql(u8, existing, nm)) {
                        seen = true;
                        break;
                    }
                }
                if (!seen) try other_names.append(alloc, nm);
            }
        }
        std.mem.sort([]const u8, other_names.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);

        var parts: std.ArrayList([]const u8) = .empty;
        if (hook_count > 0) {
            try parts.append(alloc, try std.fmt.allocPrint(alloc, "{d} {s}", .{
                hook_count,
                if (hook_count == 1) "Affinity launcher" else "Affinity launchers",
            }));
        }
        if (service_count > 0) {
            try parts.append(alloc, try std.fmt.allocPrint(alloc, "{d} {s}", .{
                service_count,
                if (service_count == 1) "Wine background process" else "Wine background processes",
            }));
        }
        if (other_names.items.len > 0) {
            try parts.append(alloc, try std.mem.join(alloc, ", ", other_names.items));
        }
        const joined = try std.mem.join(alloc, "; ", parts.items);
        const old = oldest.?;
        var text = try std.fmt.allocPrint(alloc, "Affinity is not running, but processes from earlier sessions are still here: {s}. The oldest has been there since {s}.", .{
            joined,
            try old.when(alloc),
        });
        if (self.orphaned()) {
            text = try std.fmt.allocPrint(alloc, "{s} Their wineserver has gone, so they are stuck and will not exit by themselves.", .{text});
        }
        return text;
    }
};

fn nowSeconds(io: std.Io) f64 {
    const ts = std.Io.Timestamp.now(io, .real);
    return @as(f64, @floatFromInt(ts.toMicroseconds())) / 1_000_000.0;
}

/// Read a (possibly /proc) file without trusting its stat size.
fn readFileBytes(alloc: std.mem.Allocator, io: std.Io, path: []const u8, max: usize) ![]u8 {
    var f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    var buf: [32 * 1024]u8 = undefined;
    while (list.items.len < max) {
        const want = @min(buf.len, max - list.items.len);
        const slices = [_][]u8{buf[0..want]};
        const n = f.readStreaming(io, &slices) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        try list.appendSlice(alloc, buf[0..n]);
    }
    if (list.items.len == 0) {
        const stat = f.stat(io) catch return list.toOwnedSlice(alloc);
        if (stat.size > 0 and stat.size <= max) {
            try list.resize(alloc, @intCast(stat.size));
            const got = try f.readPositionalAll(io, list.items, 0);
            list.shrinkRetainingCapacity(got);
        }
    }
    return list.toOwnedSlice(alloc);
}

fn realPath(ctx: *const Ctx, p: []const u8) ?[]const u8 {
    const expanded = ctx.expandHome(p) catch return null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.Io.Dir.cwd().realPathFile(ctx.io, expanded, &buf)) |n| {
        return ctx.alloc.dupe(u8, buf[0..n]) catch null;
    } else |_| {}
    // Lexical fallback for paths that do not exist (realpath(3) fails ENOENT).
    if (std.fs.path.isAbsolute(expanded)) {
        return std.fs.path.resolve(ctx.alloc, &.{expanded}) catch null;
    }
    const cwd = std.process.currentPathAlloc(ctx.io, ctx.alloc) catch {
        return std.fs.path.resolve(ctx.alloc, &.{expanded}) catch null;
    };
    return std.fs.path.resolve(ctx.alloc, &.{ cwd, expanded }) catch null;
}

fn bootTime(alloc: std.mem.Allocator, io: std.Io, proc_root: []const u8) f64 {
    const path = std.fs.path.join(alloc, &.{ proc_root, "stat" }) catch return 0.0;
    const text = readFileBytes(alloc, io, path, 1024 * 1024) catch return 0.0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "btime ")) continue;
        var tok = std.mem.tokenizeAny(u8, line, " \t\r");
        _ = tok.next();
        const val = tok.next() orelse continue;
        return std.fmt.parseFloat(f64, val) catch continue;
    }
    return 0.0;
}

/// Epoch seconds a process started, from field 22 of /proc/<pid>/stat.
fn startTime(alloc: std.mem.Allocator, io: std.Io, entry_path: []const u8, boot: f64, fallback_now: f64) f64 {
    const path = std.fs.path.join(alloc, &.{ entry_path, "stat" }) catch return fallback_now;
    const raw = readFileBytes(alloc, io, path, 64 * 1024) catch return fallback_now;
    // comm is in parentheses and may contain spaces; fields follow the last ")".
    const close = std.mem.lastIndexOfScalar(u8, raw, ')') orelse return fallback_now;
    if (close + 2 > raw.len) return fallback_now;
    var toks = std.mem.tokenizeAny(u8, raw[close + 2 ..], " \t\r\n");
    var idx: usize = 0;
    while (toks.next()) |tok| : (idx += 1) {
        if (idx != 19) continue;
        const ticks_val = std.fmt.parseInt(i64, tok, 10) catch return fallback_now;
        const ticks: f64 = 100.0; // Linux USER_HZ (SC_CLK_TCK); assumed 100
        return boot + @as(f64, @floatFromInt(ticks_val)) / ticks;
    }
    return fallback_now;
}

/// Classify a /proc/<pid>/comm value.
pub fn groupOf(comm: []const u8) []const u8 {
    if (std.mem.eql(u8, comm, "Affinity.exe")) return AFFINITY;
    if (std.mem.startsWith(u8, comm, "AffinityHook")) return HOOK;
    if (std.mem.eql(u8, comm, "wineserver")) return SERVER;
    if (service_names.has(comm)) return SERVICE;
    return OTHER;
}

pub fn group_of(comm: []const u8) []const u8 {
    return groupOf(comm);
}

fn allDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

fn openDirMaybe(ctx: *const Ctx, path: []const u8) ?std.Io.Dir {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.openDirAbsolute(ctx.io, path, .{ .iterate = true }) catch null;
    }
    return std.Io.Dir.cwd().openDir(ctx.io, path, .{ .iterate = true }) catch null;
}

fn winePrefixFromEnviron(environ: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, environ, 0);
    while (it.next()) |item| {
        if (std.mem.startsWith(u8, item, "WINEPREFIX=")) {
            return item["WINEPREFIX=".len..];
        }
    }
    return null;
}

/// Every process whose own WINEPREFIX is this prefix, grouped.
///
/// `proc_root` is "/proc" in production and a fake tree in tests.
pub fn scan(ctx: *const Ctx, prefix: []const u8, proc_root: []const u8) !Activity {
    const alloc = ctx.alloc;
    const io = ctx.io;
    const target = realPath(ctx, prefix);
    var activity = Activity{
        .prefix = try alloc.dupe(u8, prefix),
        .procs = &.{},
    };
    if (target == null or target.?.len == 0) return activity;

    const boot = bootTime(alloc, io, proc_root);
    const now = nowSeconds(io);
    var procs_list: std.ArrayList(Proc) = .empty;

    const root_dir_opt = openDirMaybe(ctx, proc_root);
    const root_dir = root_dir_opt orelse return activity;
    var dir = root_dir;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (!allDigits(entry.name)) continue;
        const entry_path = std.fs.path.join(alloc, &.{ proc_root, entry.name }) catch continue;
        const environ_path = std.fs.path.join(alloc, &.{ entry_path, "environ" }) catch continue;
        const environ = readFileBytes(alloc, io, environ_path, 1024 * 1024) catch continue;
        const value = winePrefixFromEnviron(environ) orelse continue;
        const resolved = realPath(ctx, value) orelse continue;
        if (!std.mem.eql(u8, resolved, target.?)) continue;

        const comm_path = std.fs.path.join(alloc, &.{ entry_path, "comm" }) catch continue;
        const comm_raw = readFileBytes(alloc, io, comm_path, 4096) catch continue;
        const comm = try alloc.dupe(u8, std.mem.trim(u8, comm_raw, " \t\r\n"));
        const pid = std.fmt.parseInt(i32, entry.name, 10) catch continue;
        const started = startTime(alloc, io, entry_path, boot, now);
        try procs_list.append(alloc, .{
            .pid = pid,
            .comm = comm,
            .started = started,
            .group = groupOf(comm),
        });
    }

    // A launcher is part of a live start for its first couple of minutes.
    const now_promote = nowSeconds(io);
    for (procs_list.items) |*p| {
        if (std.mem.eql(u8, p.group, HOOK)) {
            if (p.age(now_promote) < HOOK_GRACE_SECONDS) p.group = AFFINITY;
        }
    }
    std.mem.sort(Proc, procs_list.items, {}, struct {
        fn lt(_: void, a: Proc, b: Proc) bool {
            return a.started < b.started;
        }
    }.lt);
    activity.procs = try procs_list.toOwnedSlice(alloc);
    return activity;
}

pub const StillRunning = error{StillRunning};

pub const KillFn = *const fn (context: ?*anyopaque, pid: i32, sig: std.posix.SIG) anyerror!void;
pub const SleepFn = *const fn (context: ?*anyopaque, seconds: f64) void;

fn defaultKill(_: ?*anyopaque, pid: i32, sig: std.posix.SIG) anyerror!void {
    try std.posix.kill(@intCast(pid), sig);
}

pub const EndOptions = struct {
    include_affinity: bool = false,
    grace: f64 = 3.0,
    proc_root: []const u8 = "/proc",
    kill_fn: ?KillFn = null,
    kill_ctx: ?*anyopaque = null,
    sleep_fn: ?SleepFn = null,
    sleep_ctx: ?*anyopaque = null,
};

/// End the Wine processes left behind in one prefix. Returns notes on what
/// happened. Scanned again at the moment of ending, so a fresh Affinity stops
/// everything unless `include_affinity` is given.
pub fn endLeftovers(ctx: *const Ctx, prefix: []const u8, opts: EndOptions) ![][]const u8 {
    const alloc = ctx.alloc;
    const activity = try scan(ctx, prefix, opts.proc_root);
    if (std.mem.eql(u8, activity.state(), RUNNING) and !opts.include_affinity) {
        return error.StillRunning;
    }

    var targets: std.ArrayList(Proc) = .empty;
    if (opts.include_affinity) {
        try targets.appendSlice(alloc, activity.procs);
    } else {
        for (activity.procs) |p| {
            if (!std.mem.eql(u8, p.group, AFFINITY)) try targets.append(alloc, p);
        }
    }

    const kill_fn = opts.kill_fn orelse defaultKill;
    var notes: std.ArrayList([]const u8) = .empty;
    for (targets.items) |p| {
        if (kill_fn(opts.kill_ctx, p.pid, std.posix.SIG.TERM)) |_| {} else |err| switch (err) {
            error.ProcessNotFound => continue,
            error.PermissionDenied => {
                try notes.append(alloc, try std.fmt.allocPrint(alloc, "could not end {s} (pid {d}): permission denied", .{ p.name(), p.pid }));
            },
            else => {
                try notes.append(alloc, try std.fmt.allocPrint(alloc, "could not end {s} (pid {d}): {s}", .{ p.name(), p.pid, @errorName(err) }));
            },
        }
    }

    if (targets.items.len > 0) {
        if (opts.sleep_fn) |sf| {
            sf(opts.sleep_ctx, opts.grace);
        } else if (opts.grace > 0.0) {
            const ns: i96 = @intFromFloat(opts.grace * @as(f64, @floatFromInt(std.time.ns_per_s)));
            std.Io.sleep(ctx.io, .{ .nanoseconds = ns }, .awake) catch {};
        }
    }

    const after = try scan(ctx, prefix, opts.proc_root);
    for (targets.items) |p| {
        var still_alive = false;
        for (after.procs) |q| {
            if (q.pid == p.pid) {
                still_alive = true;
                break;
            }
        }
        const when = try p.when(alloc);
        if (!still_alive) {
            try notes.append(alloc, try std.fmt.allocPrint(alloc, "ended {s} (pid {d}, from {s})", .{ p.name(), p.pid, when }));
            continue;
        }
        if (kill_fn(opts.kill_ctx, p.pid, std.posix.SIG.KILL)) |_| {
            try notes.append(alloc, try std.fmt.allocPrint(alloc, "ended {s} (pid {d}, from {s}) -- it had to be forced", .{ p.name(), p.pid, when }));
        } else |err| switch (err) {
            error.ProcessNotFound => {
                try notes.append(alloc, try std.fmt.allocPrint(alloc, "ended {s} (pid {d}, from {s})", .{ p.name(), p.pid, when }));
            },
            error.PermissionDenied => {
                try notes.append(alloc, try std.fmt.allocPrint(alloc, "could not end {s} (pid {d}): permission denied", .{ p.name(), p.pid }));
            },
            else => {
                try notes.append(alloc, try std.fmt.allocPrint(alloc, "could not end {s} (pid {d}): {s}", .{ p.name(), p.pid, @errorName(err) }));
            },
        }
    }
    return notes.toOwnedSlice(alloc);
}

pub fn end_leftovers(ctx: *const Ctx, prefix: []const u8, opts: EndOptions) ![][]const u8 {
    return endLeftovers(ctx, prefix, opts);
}

