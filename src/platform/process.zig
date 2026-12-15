//! Process engine — spawn, stream, stall-detect, cancel.
//!
//! The Python installer/manager runs long subprocesses (apt, wine, winefix,
//! plugin loader). This module gives the Zig engine the same machinery:
//! spawn with a custom environment, stream stdout/stderr into a log buffer,
//! detect stalls (no output for N seconds → cancel), and kill on cancel.

const std = @import("std");
const process = std.process;
const Io = std.Io;
const Clock = std.Io.Clock;
const File = std.Io.File;
const Reader = std.Io.Reader;
const Child = process.Child;
const Term = Child.Term;
const SpawnOptions = process.SpawnOptions;
const RunOptions = process.RunOptions;
const RunResult = process.RunResult;
const Cwd = Child.Cwd;
const StdIo = SpawnOptions.StdIo;
const Environ = process.Environ;
const Allocator = std.mem.Allocator;

/// Stall timeout: default 1800s (30 min). If the child produces no output
/// for this long, the task is stalled → cancelled. Sudo tasks use 3600s.
pub const stall_default: Clock.Duration = .{ .raw = .fromSeconds(1800), .clock = .awake };
pub const stall_sudo: Clock.Duration = .{ .raw = .fromSeconds(3600), .clock = .awake };

/// Spawn a child with custom environ + pipe stdout/stderr.
/// Returns a `Child` whose stdout/stderr are pipe files.
pub fn spawnProcess(
    io: Io,
    argv: []const []const u8,
    environ_map: ?*const Environ.Map,
    cwd: ?[]const u8,
) !Child {
    const opts: SpawnOptions = .{
        .argv = argv,
        .environ_map = environ_map,
        .stdout = .pipe,
        .stderr = .pipe,
        .stdin = .ignore,
        .cwd = if (cwd) |c| Child.Cwd{ .path = c } else .inherit,
        // Own process group, matching Python's preexec_fn=os.setsid. It keeps
        // terminal signals away from the child AND lets proc.prefixPids see
        // the Wine processes we spawn ourselves (it deliberately skips our
        // own process group). Without this the WebView2 watcher never saw
        // Edge Update (or the setup) and waited out the stall timeout.
        .pgid = 0,
    };
    return try process.spawn(io, opts);
}

/// Spawn a child with an optional stdin payload (e.g. the sudo password on
/// `sudo -S`). The pipe is written and closed immediately, before any stdout/
/// stderr polling, exactly like the Python's `proc.stdin.write(...);
/// proc.stdin.close()` so Cancel stays responsive.
pub fn spawnProcessWithInput(
    io: Io,
    argv: []const []const u8,
    environ_map: ?*const Environ.Map,
    cwd: ?[]const u8,
    input: ?[]const u8,
) !Child {
    const opts: SpawnOptions = .{
        .argv = argv,
        .environ_map = environ_map,
        .stdout = .pipe,
        .stderr = .pipe,
        .stdin = if (input != null) .pipe else .ignore,
        .cwd = if (cwd) |c| Child.Cwd{ .path = c } else .inherit,
        .pgid = 0,
    };
    var child = try process.spawn(io, opts);
    if (input) |bytes| {
        if (child.stdin) |f| {
            f.writeStreamingAll(io, bytes) catch {};
            f.close(io);
            child.stdin = null;
        }
    }
    return child;
}

/// Kill the child and its process group (our spawn helpers make every child
/// a process-group leader via pgid=0, like Python's start_new_session).
fn killChildTree(child: *Child, io: Io) void {
    if (child.id) |id| {
        const pid: std.posix.pid_t = @intCast(id);
        if (pid > 0) std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
    }
    child.kill(io);
}

/// True when a child pid has exited (zombie or gone). Used to stop reading a
/// pipe inherited by a background Wine service after the main process ended,
/// matching the Python streaming loop's 5-second post-exit break.
fn childHasExited(io: Io, pid: i32) bool {
    var pbuf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/proc/{d}/stat", .{pid}) catch return false;
    var f = Io.Dir.cwd().openFile(io, path, .{}) catch return true;
    defer f.close(io);
    var buf: [512]u8 = undefined;
    const slices = [_][]u8{&buf};
    const n = f.readStreaming(io, &slices) catch return false;
    if (n == 0) return false;
    const stat = buf[0..n];
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return false;
    const rest = std.mem.trimStart(u8, stat[close + 1 ..], " \t");
    if (rest.len == 0) return false;
    return rest[0] == 'Z' or rest[0] == 'X';
}

/// Stream stdout+stderr incrementally into a log buffer.
///
/// Both pipes are polled together, so a chatty stderr cannot fill its pipe
/// while we block on stdout (the Python engine used a reader thread for the
/// same reason). Tracks elapsed time; if the gap exceeds `stall` → kill
/// (stalled). `cancel` is the task-model cancel token: set → kill and return.
pub const StreamSink = struct {
    ctx: ?*anyopaque = null,
    onBytes: ?*const fn (ctx: ?*anyopaque, bytes: []const u8) void = null,
};

/// Extended streaming monitor, porting Python `run_command_streaming`'s
/// activity probe and hard-limit backstop (used by winetricks verbs):
/// - `activity_probe` returns a comparable snapshot of prefix work; a change
///   counts as activity and resets the silence timer.
/// - `hard_limit` stops a process that keeps busy without ever finishing.
/// - `log_line` receives the Python-identical warning/error notices.
/// - `snapshot` is invoked on a stop (prefix processes / thread waits).
pub const StreamMonitor = struct {
    activity_probe: ?*const fn (ctx: ?*anyopaque) u64 = null,
    activity_ctx: ?*anyopaque = null,
    probe_interval: Clock.Duration = .{ .raw = .fromSeconds(60), .clock = .awake },
    /// While a command is quiet, emit a status line this often so the log
    /// shows whether Wine is still making progress or waiting on something.
    heartbeat_interval: ?Clock.Duration = null,
    hard_limit: ?Clock.Duration = null,
    display_cmd: []const u8 = "",
    log_ctx: ?*anyopaque = null,
    log_line: ?*const fn (ctx: ?*anyopaque, line: []const u8) void = null,
    snapshot_ctx: ?*anyopaque = null,
    snapshot: ?*const fn (ctx: ?*anyopaque) void = null,
};

fn monitorLog(mon: *const StreamMonitor, comptime fmt: []const u8, args: anytype) void {
    const cb = mon.log_line orelse return;
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch return;
    cb(mon.log_ctx, msg);
}

pub fn streamOutput(
    child: *Child,
    log: *std.ArrayList(u8),
    alloc: Allocator,
    io: Io,
    stall: Clock.Duration,
    cancel: ?*const std.atomic.Value(bool),
) !Term {
    return streamOutputMonitored(child, log, alloc, io, stall, cancel, null, null);
}

pub fn streamOutputSink(
    child: *Child,
    log: *std.ArrayList(u8),
    alloc: Allocator,
    io: Io,
    stall: Clock.Duration,
    cancel: ?*const std.atomic.Value(bool),
    sink: ?StreamSink,
) !Term {
    return streamOutputMonitored(child, log, alloc, io, stall, cancel, sink, null);
}

pub fn streamOutputMonitored(
    child: *Child,
    log: *std.ArrayList(u8),
    alloc: Allocator,
    io: Io,
    stall: Clock.Duration,
    cancel: ?*const std.atomic.Value(bool),
    sink: ?StreamSink,
    monitor: ?StreamMonitor,
) !Term {
    const started: Clock.Timestamp = Clock.Timestamp.now(io, .awake);
    var last: Clock.Timestamp = started;
    var buf: [4096]u8 = undefined;

    var fds: [2]std.posix.pollfd = undefined;
    var nfds: usize = 0;
    if (child.stdout) |f| {
        fds[nfds] = .{ .fd = f.handle, .events = std.posix.POLL.IN, .revents = 0 };
        nfds += 1;
    }
    if (child.stderr) |f| {
        fds[nfds] = .{ .fd = f.handle, .events = std.posix.POLL.IN, .revents = 0 };
        nfds += 1;
    }

    // poll in short slices so cancel/stall/monitor are noticed within ~200 ms
    const slice_ns: i96 = 200 * std.time.ns_per_ms;
    const stall_ns: i96 = stall.raw.nanoseconds;
    var exited_since: ?Clock.Timestamp = null;

    const has_mon = monitor != null;
    var mon: StreamMonitor = monitor orelse .{};
    var warned_stall = false;
    var quiet_noted = false;
    var next_probe_ns: i96 = 0;
    var last_activity: u64 = 0;
    var probe_interval_ns: i96 = mon.probe_interval.raw.nanoseconds;
    if (probe_interval_ns <= 0) probe_interval_ns = 60 * std.time.ns_per_s;
    const heartbeat_ns: i96 = if (mon.heartbeat_interval) |hb| hb.raw.nanoseconds else 0;
    var next_heartbeat_ns: i96 = if (has_mon and heartbeat_ns > 0) heartbeat_ns else 0;
    var activity_since_heartbeat = false;
    if (has_mon) {
        if (mon.activity_probe) |probe| {
            last_activity = probe(mon.activity_ctx);
            next_probe_ns = probe_interval_ns;
        }
    }

    while (nfds > 0) {
        const now = Clock.Timestamp.now(io, .awake);
        if (cancel) |c| {
            if (c.load(.acquire)) {
                killChildTree(child, io);
                return error.Cancelled;
            }
        }
        const elapsed_ns = started.durationTo(now).raw.nanoseconds;
        if (has_mon) {
            if (mon.hard_limit) |hl| {
                if (elapsed_ns >= hl.raw.nanoseconds) {
                    monitorLog(&mon, "  ✗ '{s}' has run for {d}s, past the {d}s limit — stopping it.", .{
                        mon.display_cmd,
                        @divTrunc(elapsed_ns, std.time.ns_per_s),
                        @divTrunc(hl.raw.nanoseconds, std.time.ns_per_s),
                    });
                    if (mon.snapshot) |snap| snap(mon.snapshot_ctx);
                    killChildTree(child, io);
                    return error.Stalled;
                }
            }
            if (mon.activity_probe) |probe| {
                if (elapsed_ns >= next_probe_ns) {
                    next_probe_ns = elapsed_ns + probe_interval_ns;
                    const snap = probe(mon.activity_ctx);
                    if (snap != last_activity) {
                        last_activity = snap;
                        last = now;
                        warned_stall = false;
                        activity_since_heartbeat = true;
                        if (heartbeat_ns == 0 and !quiet_noted and elapsed_ns >= 2 * probe_interval_ns) {
                            quiet_noted = true;
                            monitorLog(&mon, "  '{s}' is quiet but still working (using CPU or writing files)...", .{mon.display_cmd});
                        }
                    }
                }
            }
        }
        const idle_ns = last.durationTo(now).raw.nanoseconds;
        if (has_mon and heartbeat_ns > 0 and elapsed_ns >= next_heartbeat_ns) {
            next_heartbeat_ns = elapsed_ns + heartbeat_ns;
            if (activity_since_heartbeat) {
                monitorLog(&mon, "  {s} still running ({d}s elapsed — CPU/file activity seen).", .{
                    mon.display_cmd,
                    @divTrunc(elapsed_ns, std.time.ns_per_s),
                });
                activity_since_heartbeat = false;
            } else if (idle_ns >= probe_interval_ns) {
                monitorLog(&mon, "  {s} still quiet ({d}s without output or prefix activity; stall restart at {d}s).", .{
                    mon.display_cmd,
                    @divTrunc(idle_ns, std.time.ns_per_s),
                    @divTrunc(stall_ns, std.time.ns_per_s),
                });
            }
        }
        if (idle_ns >= stall_ns) {
            if (has_mon) {
                monitorLog(&mon, "  ✗ No output from '{s}' for {d}s — assuming it is stuck and stopping it.", .{
                    mon.display_cmd,
                    @divTrunc(idle_ns, std.time.ns_per_s),
                });
                monitorLog(&mon, "  (Set AFFINITY_STALL_TIMEOUT to raise the limit, or check the last log lines above for the step it died on.)", .{});
                if (mon.activity_probe != null) {
                    if (mon.snapshot) |snap| snap(mon.snapshot_ctx);
                }
            }
            killChildTree(child, io);
            return error.Stalled;
        }
        if (has_mon and !warned_stall and idle_ns >= @divTrunc(stall_ns, 2)) {
            warned_stall = true;
            monitorLog(&mon, "  Waiting on '{s}' — no output for {d}s (stall limit {d}s)...", .{
                mon.display_cmd,
                @divTrunc(idle_ns, std.time.ns_per_s),
                @divTrunc(stall_ns, std.time.ns_per_s),
            });
        }
        // The child can exit while a service it started (Wine services,
        // Edge Update, wineserver's clients) still holds the stdout/stderr
        // pipe open. Stop reading 5 s after the main process exited, like the
        // Python's queue.Empty branch, then reap it and close the pipes.
        if (child.id) |cid| {
            if (childHasExited(io, @intCast(cid))) {
                if (exited_since == null) exited_since = now;
                const dt = exited_since.?.durationTo(now);
                if (dt.raw.nanoseconds >= 5 * std.time.ns_per_s) break;
            } else {
                exited_since = null;
            }
        }
        const n = std.posix.poll(fds[0..nfds], @intCast(@divTrunc(slice_ns, std.time.ns_per_ms))) catch 0;
        if (n == 0) continue;
        var i: usize = 0;
        while (i < nfds) {
            const revents = fds[i].revents;
            if (revents & (std.posix.POLL.IN | std.posix.POLL.HUP) != 0) {
                const got = std.posix.read(fds[i].fd, &buf) catch 0;
                if (got == 0) {
                    // this pipe is closed for good — stop watching it
                    nfds -= 1;
                    if (i < nfds) {
                        fds[i] = fds[nfds];
                        continue; // re-examine the swapped-in fd
                    }
                    break;
                }
                log.appendSlice(alloc, buf[0..got]) catch return error.OutOfMemory;
                if (sink) |sk| if (sk.onBytes) |cb| cb(sk.ctx, buf[0..got]);
                last = Clock.Timestamp.now(io, .awake);
                activity_since_heartbeat = true;
            }
            i += 1;
        }
    }

    // Wait for child, but never forever: if it closed its output and stays
    // alive, cancel or a 60 s timeout kills its process group (Python waits
    // 60 s then terminates). Poll /proc so cancel stays responsive.
    if (child.id == null) return try child.wait(io);
    const pid: i32 = @intCast(child.id.?);
    const start = Clock.Timestamp.now(io, .awake);
    while (true) {
        if (cancel) |c| {
            if (c.load(.acquire)) {
                killChildTree(child, io);
                return try child.wait(io);
            }
        }
        if (childHasExited(io, pid)) return try child.wait(io);
        const now = Clock.Timestamp.now(io, .awake);
        if (start.durationTo(now).raw.nanoseconds >= 60 * std.time.ns_per_s) {
            killChildTree(child, io);
            return try child.wait(io);
        }
        Clock.Duration.sleep(.{ .raw = .fromMilliseconds(100), .clock = .awake }, io) catch {};
    }
}

/// Wait for child (blocking). Returns exit term.
pub fn wait(child: *Child, io: Io) !Term {
    return try child.wait(io);
}

/// Kill child (uncancelable, idempotent).
pub fn kill(child: *Child, io: Io) void {
    child.kill(io);
}

/// Run a child once, collecting stdout/stderr, with a timeout.
/// Uses std.process.run. Returns RunResult.
pub fn runOnce(
    gpa: Allocator,
    io: Io,
    argv: []const []const u8,
    environ_map: ?*const Environ.Map,
    timeout: Io.Timeout,
) !RunResult {
    const opts: RunOptions = .{
        .argv = argv,
        .environ_map = environ_map,
        .timeout = timeout,
    };
    return try process.run(gpa, io, opts);
}

test {
    _ = stall_default;
    _ = stall_sudo;
}

test "streamOutputSink stalls on silence and kills the child" {
    var child = try std.process.spawn(std.testing.io, .{
        .argv = &.{ "sleep", "10" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(std.testing.allocator);
    const res = streamOutput(&child, &log, std.testing.allocator, std.testing.io, .{ .raw = .fromMilliseconds(300), .clock = .awake }, null);
    try std.testing.expectError(error.Stalled, res);
}

test "streamOutputMonitored hard limit stops a chatty child" {
    var child = try std.process.spawn(std.testing.io, .{
        .argv = &.{ "sh", "-c", "while true; do echo tick; sleep 0.05; done" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(std.testing.allocator);
    const mon = StreamMonitor{
        .hard_limit = .{ .raw = .fromMilliseconds(500), .clock = .awake },
        .display_cmd = "chatty",
    };
    const res = streamOutputMonitored(&child, &log, std.testing.allocator, std.testing.io, .{ .raw = .fromSeconds(5), .clock = .awake }, null, null, mon);
    try std.testing.expectError(error.Stalled, res);
}
