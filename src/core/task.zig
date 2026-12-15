//! Task model — the core abstraction every long operation runs through
//! (app.md §Phase 2). A task is an ordered list of steps; each step has an
//! expected duration that drives time-based "creep" when the step is silent
//! (port of `progress_span`, §2.3), a cancel token the runner polls, and a
//! JSON event stream both the CLI and the GUI consume, so the engine has
//! exactly one driver.
//!
//! A step is one of:
//!   .real     — does actual work now (run a command via the process engine,
//!               or any fn). Cancelled between poll points; silent steps
//!               creep toward 95% of their share by elapsed time.
//!   .planned  — stands in for an engine phase not ported yet: it creeps
//!               through its share over a short simulated time and logs
//!               what the real step will do, so the UX is honest about
//!               what ran and what did not.
//!   .waiting  — the step waits for the user in another program's window
//!               (the Affinity setup); no percentage is shown.
//!
//! Threading: the runner runs on a thread created through the io
//! implementation (`std.Io.async`), where every io call it makes is
//! properly registered. Everything the *polling* front-end touches —
//! state, progress, step name, log drain — is io-free: atomics, a raw
//! monotonic clock, and a tiny spinlock. The front end polls at frame
//! rate, so its reads must never block on io primitives (mutex futexes,
//! io clocks); keep poll-side helpers allocation-free and io-free.
//!
//! A `.real` step builds its argv inside its run function, on the runner
//! thread (see runCheckDeps in plans.zig). Passing a pointer to data
//! written on another thread is fine, but dereference carefully: `p.ptr`
//! on a pointer-to-slice auto-derefs in Zig and hands the step the wrong
//! address — pass the pointer itself as ctx.

const std = @import("std");
const log = @import("applog.zig");
const builtin = @import("builtin");
const posix = std.posix;
const process_mod = @import("../platform/process.zig");
const task_util = @import("task_util.zig");
const task_process = @import("task_process.zig");
const task_prompt = @import("task_prompt.zig");
const task_events = @import("task_events.zig");

pub const monoNs = task_util.monoNs;
pub const creep = task_util.creep;
pub const simulatedSeconds = task_util.simulatedSeconds;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Clock = std.Io.Clock;

pub const State = enum(u8) { idle, running, done, cancelled, failed };

pub const StepKind = enum { real, planned, waiting };

/// A prompt the engine raises mid-task (§ Task model: "interactive prompts
/// become engine requests"). Fixed buffers because the poll side reads it
/// without io; sizes bound the JSONL event too.
pub const PromptView = struct {
    pub const Kind = enum(u8) { question = 0, password = 1, text = 2 };
    kind: Kind,
    title: []const u8,
    message: []const u8,
    choices: []const [48]u8 = &.{},
    choice_lens: []const usize = &.{},
    default: u8 = 0,

    /// The choice texts, as slices.
    pub fn choiceTexts(p: *const PromptView) [4][]const u8 {
        var out: [4][]const u8 = undefined;
        for (0..p.choice_lens.len) |i| out[i] = p.choices[i][0..p.choice_lens[i]];
        return out;
    }
};

/// The runner's view of an answer. `text` points into the task's answer
/// buffer and is only valid until the next prompt.
pub const PromptAnswer = struct {
    pub const Kind = enum { answered, cancelled };
    kind: Kind,
    text: []const u8 = "",

    pub fn eqlStr(a: PromptAnswer, s: []const u8) bool {
        return a.kind == .answered and std.mem.eql(u8, a.text, s);
    }
};

/// Front-end scratch for `pendingPrompt` — poll-side copies land here.
pub const PromptScratch = struct {
    kind: PromptView.Kind = .question,
    title_buf: [120]u8 = undefined,
    title_len: usize = 0,
    msg_buf: [600]u8 = undefined,
    msg_len: usize = 0,
    choices: [4][48]u8 = undefined,
    choice_lens: [4]usize = .{ 0, 0, 0, 0 },
    n_choices: usize = 0,
    default: u8 = 0,

    pub fn title(s: *const PromptScratch) []const u8 {
        return s.title_buf[0..s.title_len];
    }
    pub fn message(s: *const PromptScratch) []const u8 {
        return s.msg_buf[0..s.msg_len];
    }
    pub fn choice(s: *const PromptScratch, i: usize) []const u8 {
        return s.choices[i][0..s.choice_lens[i]];
    }
};

/// A step's work: run with the task as context. Return any error to end
/// the task; `error.Cancelled` is expected on cancellation.
pub const RunFn = *const fn (t: *Task, ctx: ?*const anyopaque) anyerror!void;

pub const Step = struct {
    name: []const u8,
    /// How long this step usually takes (seconds). Drives creep for silent
    /// steps — the installer's expected-duration table (§2.7: dotnet48 ≈ 360 s).
    expected_s: f32 = 10,
    kind: StepKind = .planned,
    run: ?RunFn = null,
    ctx: ?*const anyopaque = null,
};

/// Raw monotonic nanoseconds. Poll-side safe: no io state involved.
/// creep(t, expected): about 63% at the expected time, slowing toward 95%,
/// exactly the Python installer's creep curve.
/// A planned step's simulated run time: long expected durations are
/// compressed so the UX stays responsive; the log still states the real
/// expected duration.
pub const Task = struct {
    alloc: Allocator,
    io: Io,
    name: []const u8,
    steps: []const Step,

    // ---- poll-side state: atomics only (see module doc) -----------------
    state_a: std.atomic.Value(u8) = .init(@intFromEnum(State.idle)),
    step_index_a: std.atomic.Value(usize) = .init(0),
    step_done_a: std.atomic.Value(bool) = .init(false),
    waiting_a: std.atomic.Value(bool) = .init(false),
    started_a: std.atomic.Value(i64) = .init(0),
    step_started_a: std.atomic.Value(i64) = .init(0),
    cancel_flag: std.atomic.Value(bool) = .init(false),
    /// Real-step byte/finite progress override, ×65535 fixed point; 0xFFFFFFFF
    /// means "no override — creep by elapsed time".
    frac_a: std.atomic.Value(u32) = .init(0xFFFFFFFF),

    // ---- log + events: one tiny spinlock, never an io primitive ---------
    log_spin: std.atomic.Value(bool) = .init(false),
    lines: std.ArrayList([]const u8) = .empty,
    events: std.ArrayList(u8) = .empty, // JSONL stream
    fail_msg_buf: [160]u8 = undefined,
    fail_len: usize = 0,

    // ---- prompts: questions and passwords as engine requests ------------
    // Same discipline as the log: data under a tiny spinlock, liveness as
    // atomics. The runner fills the prompt, raises `prompt_active`, and
    // spins until the front end answers (or cancel). A blocking front end
    // (the CLI) instead supplies `prompt_fn` and is called synchronously —
    // there is no second thread to answer.
    prompt_spin: std.atomic.Value(bool) = .init(false),
    prompt_active_a: std.atomic.Value(bool) = .init(false),
    prompt_answered_a: std.atomic.Value(bool) = .init(false),
    prompt_cancelled_a: std.atomic.Value(bool) = .init(false),
    prompt_kind_a: std.atomic.Value(u8) = .init(0), // 0 question, 1 password, 2 text
    prompt_default_a: std.atomic.Value(u8) = .init(0),
    prompt_title_buf: [120]u8 = undefined,
    prompt_title_len: usize = 0,
    prompt_msg_buf: [600]u8 = undefined,
    prompt_msg_len: usize = 0,
    prompt_choices: [4][48]u8 = undefined,
    prompt_choice_lens: [4]usize = .{ 0, 0, 0, 0 },
    prompt_n_choices: usize = 0,
    prompt_answer_buf: [8192]u8 = undefined,
    prompt_answer_len: usize = 0,
    /// Blocking-mode responder (CLI): called synchronously by `askPrompt`.
    prompt_fn: ?*const fn (ctx: ?*anyopaque, prompt: *const PromptView) ?[]const u8 = null,
    prompt_fn_ctx: ?*anyopaque = null,
    /// `AFFINITY_STALL_TIMEOUT` override in seconds, set by the task launchers.
    stall_override_secs: ?u32 = null,
    /// Whether the last streamed command stopped because of a stall / hard
    /// limit (Python `_last_command_stalled`; winetricks logs "stalled").
    last_command_stalled: bool = false,

    // ---- sudo credentials (runner-side only) ---------------------------
    // Kept per task, validated once with `sudo -S true`, then fed to every
    // sudo command's stdin. Never written to the log or events.
    sudo_password_buf: [200]u8 = undefined,
    sudo_password_len: usize = 0,
    sudo_validated: bool = false,

    future: std.Io.Future(void) = undefined,
    spawned: bool = false,
    emit_fn: ?*const fn (ctx: ?*anyopaque, event: []const u8) void = null,
    emit_ctx: ?*anyopaque = null,
    /// Per-run context shared by every real step (paths, env triple). Set by
    /// the front end after init; steps that need per-step data keep that in
    /// `Step.ctx` and read the run context here.
    run_ctx: ?*const anyopaque = null,

    pub fn init(alloc: Allocator, io: Io, name: []const u8, steps: []const Step) !*Task {
        const t = try alloc.create(Task);
        t.* = .{ .alloc = alloc, .io = io, .name = try alloc.dupe(u8, name), .steps = steps };
        return t;
    }

    pub fn deinit(t: *Task) void {
        t.logLock();
        for (t.lines.items) |l| t.alloc.free(l);
        t.lines.deinit(t.alloc);
        t.events.deinit(t.alloc);
        t.logUnlock();
        t.alloc.free(t.name);
        t.alloc.destroy(t);
    }

    pub fn logLock(t: *Task) void {
        while (t.log_spin.swap(true, .acquire)) std.atomic.spinLoopHint();
    }

    pub fn logUnlock(t: *Task) void {
        t.log_spin.store(false, .release);
    }

    // -------------------------------------------------------- runner ----

    /// Start running on a thread created through the io implementation, so
    /// every io call inside the runner is properly registered with it.
    pub fn spawn(t: *Task) !void {
        t.state_a.store(@intFromEnum(State.running), .release);
        t.started_a.store(@intCast(monoNs()), .release);
        t.future = std.Io.async(t.io, runTrampoline, .{t});
        t.spawned = true;
    }

    pub fn runTrampoline(t: *Task) void {
        t.runSteps();
    }

    /// Join the runner. Call only after `finished()` is true.
    pub fn join(t: *Task) void {
        if (t.spawned) {
            t.future.await(t.io);
            t.spawned = false;
        }
    }

    /// Run to completion on the calling thread (the CLI path; the GUI spawns
    /// instead). Events still stream via `emit_fn` as they happen.
    pub fn runBlocking(t: *Task) void {
        t.runSteps();
    }

    pub fn runSteps(t: *Task) void {
        t.state_a.store(@intFromEnum(State.running), .release);
        t.started_a.store(@intCast(monoNs()), .release);
        t.emitStart();
        log.info("task '{s}' started ({d} steps)", .{ t.name, t.steps.len });

        for (t.steps, 0..) |step, i| {
            if (t.cancel_flag.load(.acquire)) break;
            t.step_index_a.store(i, .release);
            t.step_started_a.store(@intCast(monoNs()), .release);
            t.step_done_a.store(false, .release);
            t.frac_a.store(0xFFFFFFFF, .release);
            t.waiting_a.store(step.kind == .waiting, .release);
            t.emitStep(i, step.name);
            t.logLineFmt("» {s}", .{step.name});
            log.info("step {d}/{d}: {s}", .{ i + 1, t.steps.len, step.name });

            var ok = true;
            switch (step.kind) {
                .real => {
                    if (step.run) |f| {
                        f(t, step.ctx) catch |err| {
                            ok = false;
                            if (err != error.Cancelled) {
                                t.setFailFmt("step failed: {s} ({s})", .{ step.name, @errorName(err) });
                            }
                        };
                    }
                },
                .planned, .waiting => {
                    // stand-in work: creep through the share, cancellable
                    log.warn("step '{s}' is not ported yet — simulated (~{d:.0} s)", .{ step.name, simulatedSeconds(step.expected_s) });
                    const sim_s = simulatedSeconds(step.expected_s);
                    const t0 = monoNs();
                    while (!t.cancel_flag.load(.acquire)) {
                        const el_s = @as(f64, @floatFromInt(monoNs() - t0)) / std.time.ns_per_s;
                        if (el_s >= sim_s) break;
                        // runner-side io sleep is fine (see module doc)
                        Clock.Duration.sleep(.{ .raw = .fromMilliseconds(50), .clock = .awake }, t.io) catch break;
                    }
                    if (t.cancel_flag.load(.acquire)) ok = false;
                    if (ok) {
                        if (step.kind == .waiting) {
                            t.logLine("   (simulated: the real step waits in the setup window)");
                        } else {
                            t.logLineFmt("   (simulated — engine step not ported yet; takes ~{d:.0} s for real)", .{step.expected_s});
                        }
                    }
                },
            }
            t.step_done_a.store(true, .release);
            const step_ms = @divTrunc(monoNs() - @as(u64, @intCast(t.step_started_a.load(.acquire))), std.time.ns_per_ms);
            if (!ok) {
                if (t.cancel_flag.load(.acquire)) {
                    log.warn("step '{s}' cancelled", .{step.name});
                } else {
                    log.err("step '{s}' failed ({d} ms)", .{ step.name, step_ms });
                }
                break;
            }
            log.info("step '{s}' done ({d} ms)", .{ step.name, step_ms });
            t.emitProgress(i, step.name);
        }

        const was_cancelled = t.cancel_flag.load(.acquire);
        const final: State = if (was_cancelled)
            .cancelled
        else if (t.fail_len > 0) .failed else .done;
        t.state_a.store(@intFromEnum(final), .release);
        const total_ms = @divTrunc(monoNs() - @as(u64, @intCast(t.started_a.load(.acquire))), std.time.ns_per_ms);
        switch (final) {
            .cancelled => {
                t.logLine("cancelled");
                log.warn("task '{s}' cancelled after {d} ms", .{ t.name, total_ms });
            },
            .failed => {
                t.logLine(t.failMsg());
                log.err("task '{s}' failed: {s} ({d} ms)", .{ t.name, t.failMsg(), total_ms });
            },
            .done => log.info("task '{s}' done ({d} ms)", .{ t.name, total_ms }),
            else => {},
        }
        t.emitDone(final);
    }

    // ------------------------------------------------------- control ----

    pub fn cancel(t: *Task) void {
        t.cancel_flag.store(true, .release);
    }

    pub fn cancelled(t: *Task) bool {
        return t.cancel_flag.load(.acquire);
    }

    pub fn finished(t: *Task) bool {
        return switch (t.state()) {
            .done, .cancelled, .failed => true,
            else => false,
        };
    }

    pub fn stateOf(t: *Task) State {
        return t.state();
    }

    pub fn state(t: *Task) State {
        return @enumFromInt(t.state_a.load(.acquire));
    }

    pub fn setFailFmt(t: *Task, comptime fmt: []const u8, args: anytype) void {
        t.logLock();
        defer t.logUnlock();
        const msg = std.fmt.bufPrint(&t.fail_msg_buf, fmt, args) catch "failed";
        t.fail_len = msg.len;
    }

    pub fn failMsg(t: *Task) []const u8 {
        return t.fail_msg_buf[0..t.fail_len];
    }

    // ----------------------------------------------------- progress -----

    /// Runner-side: override the step fraction with real progress (bytes
    /// downloaded, files extracted, …). Poll side sees it via `stepFrac`.
    pub fn stepProgress(t: *Task, frac: f64) void {
        const f = @min(1.0, @max(0.0, frac));
        t.frac_a.store(@intFromFloat(f * 65535.0), .release);
    }

    /// Fraction of the current step, 0..1. Real steps can push exact progress
    /// with `stepProgress`; otherwise silent steps creep by elapsed time (the
    /// Python curve); the runner marks the step complete with `step_done_a`,
    /// which wins over everything.
    pub fn stepFrac(t: *Task) f64 {
        if (t.step_done_a.load(.acquire)) return 1.0;
        const raw = t.frac_a.load(.acquire);
        if (raw != 0xFFFFFFFF) return @as(f64, @floatFromInt(raw)) / 65535.0;
        const idx = t.step_index_a.load(.acquire);
        if (idx >= t.steps.len) return 0;
        const el_s = @as(f64, @floatFromInt(monoNs() - t.step_started_a.load(.acquire))) / std.time.ns_per_s;
        const step = t.steps[idx];
        const expected = if (step.kind == .planned) simulatedSeconds(step.expected_s) else @as(f64, step.expected_s);
        return creep(el_s, expected);
    }

    /// Overall fraction, 0..1 (equal-weight steps).
    pub fn overall(t: *Task) f64 {
        const n: f64 = @floatFromInt(@max(1, t.steps.len));
        const idx = t.step_index_a.load(.acquire);
        const done: f64 = @floatFromInt(idx);
        const frac: f64 = if (t.step_done_a.load(.acquire)) 1.0 else blk: {
            const raw = t.frac_a.load(.acquire);
            if (raw != 0xFFFFFFFF) break :blk @as(f64, @floatFromInt(raw)) / 65535.0;
            if (idx >= t.steps.len) break :blk 0.0;
            const el_s = @as(f64, @floatFromInt(monoNs() - t.step_started_a.load(.acquire))) / std.time.ns_per_s;
            const step = t.steps[idx];
            const expected = if (step.kind == .planned) simulatedSeconds(step.expected_s) else @as(f64, step.expected_s);
            break :blk creep(el_s, expected);
        };
        return @min(1.0, (done + frac) / n);
    }

    /// Current step name (read-only data — safe without a lock).
    pub fn currentStepName(t: *Task, buf: []u8) []const u8 {
        const idx = t.step_index_a.load(.acquire);
        if (idx >= t.steps.len) return t.name;
        const n = @min(t.steps[idx].name.len, buf.len);
        @memcpy(buf[0..n], t.steps[idx].name[0..n]);
        return buf[0..n];
    }

    pub fn isWaiting(t: *Task) bool {
        return t.waiting_a.load(.acquire);
    }

    /// Runner-side: a real step that waits on the user (the Affinity setup
    /// window) can raise the waiting flag so the front end shows its
    /// waiting-state caption, same as a `.waiting` step would.
    pub fn setWaiting(t: *Task, waiting: bool) void {
        t.waiting_a.store(waiting, .release);
    }

    pub fn elapsedSeconds(t: *Task) f64 {
        const start = t.started_a.load(.acquire);
        if (start == 0) return 0;
        return @as(f64, @floatFromInt(monoNs() - start)) / std.time.ns_per_s;
    }

    // ---------------------------------------------------------- log -----

    /// Append one log line; also emits a `log` event and persists it to the
    /// automatic log file with the task name.
    pub fn logLine(t: *Task, msg: []const u8) void {
        log.taskLine(t.name, msg);
        t.logLock();
        const dup = t.alloc.dupe(u8, msg) catch {
            t.logUnlock();
            return;
        };
        t.lines.append(t.alloc, dup) catch t.alloc.free(dup);
        t.logUnlock();
        var scratch: [512]u8 = undefined;
        t.emitJson("{{\"event\":\"log\",\"line\":\"{s}\"}}", .{escape(msg, &scratch)});
    }

    pub fn logLineFmt(t: *Task, comptime fmt: []const u8, args: anytype) void {
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt, args) catch return;
        t.logLine(msg);
    }

    /// Copy up to `sizes.len` lines appended since `cursor` into `dst`,
    /// under the spinlock (so a concurrent append cannot pull the buffer out
    /// from under the copies). Advances the cursor. Returns the line count.
    pub fn drainLines(t: *Task, cursor: *usize, dst: []u8, sizes: []usize) usize {
        t.logLock();
        defer t.logUnlock();
        var n: usize = 0;
        var off: usize = 0;
        while (cursor.* < t.lines.items.len and n < sizes.len) : (cursor.* += 1) {
            const l = t.lines.items[cursor.*];
            if (off + l.len > dst.len) break;
            @memcpy(dst[off..][0..l.len], l);
            sizes[n] = l.len;
            off += l.len;
            n += 1;
        }
        return n;
    }

    // -------------------------------------------------- subprocess ------

    /// Run a command through the process engine: streamed into the task log,
    /// cancelled instantly on the task cancel token, stalled after `stall`.
    /// Runner-side only (spawning uses the io implementation).
    pub fn runCommand(
        t: *Task,
        argv: []const []const u8,
        stall: Clock.Duration,
    ) !void {
        return task_process.runCommand(t, argv, stall);
    }

    /// Same, with an environment map and working directory for the child
    /// (WINEPREFIX, WINEDLLOVERRIDES, a PATH pinned at the prefix's Wine…).
    /// `ok_any_exit` tolerates a nonzero exit — fire-and-forget steps such as
    /// `wineserver -k`.
    pub fn effectiveStall(t: *const Task, stall: Clock.Duration) Clock.Duration {
        if (t.stall_override_secs) |secs| {
            if (secs > 0) return .{ .raw = .fromSeconds(@intCast(secs)), .clock = .awake };
        }
        return stall;
    }

    pub fn runCommandEnv(
        t: *Task,
        argv: []const []const u8,
        stall: Clock.Duration,
        env: ?*const std.process.Environ.Map,
        cwd: ?[]const u8,
    ) !void {
        return task_process.runCommandEnv(t, argv, stall, env, cwd);
    }

    pub fn runCommandEnvCapture(
        t: *Task,
        argv: []const []const u8,
        stall: Clock.Duration,
        env: ?*const std.process.Environ.Map,
        cwd: ?[]const u8,
        capture_out: *std.ArrayList(u8),
    ) !void {
        return task_process.runCommandEnvCapture(t, argv, stall, env, cwd, capture_out);
    }

    /// Streaming run with an activity probe and/or hard limit (Python
    /// `run_command_streaming(..., activity_probe=..., hard_limit=...)`).
    pub fn runCommandEnvMonitored(
        t: *Task,
        argv: []const []const u8,
        stall: Clock.Duration,
        env: ?*const std.process.Environ.Map,
        cwd: ?[]const u8,
        monitor: process_mod.StreamMonitor,
    ) !void {
        return task_process.runCommandEnvMonitored(t, argv, stall, env, cwd, monitor);
    }

    /// "a b c" — for the channel logs; truncates past the buffer.




    // ------------------------------------------------------ prompts -----

    /// Ask the front end a question (§ Task model: "interactive prompts
    /// become engine requests"). In blocking mode (CLI) calls `prompt_fn`
    /// synchronously — there is no second thread to answer; otherwise
    /// raises a `prompt_request` event and spins until `answerPrompt` or
    /// cancel. Runner-side only. The returned text points into the task
    /// and is valid until the next prompt.
    pub fn askPrompt(t: *Task, kind: PromptView.Kind, title: []const u8, message: []const u8, choices: []const []const u8, default: u8) PromptAnswer {
        return task_prompt.askPrompt(t, kind, title, message, choices, default);
    }

    pub fn storeAnswer(t: *Task, answer: []const u8) void {
        return task_prompt.storeAnswer(t, answer);
    }

    /// Front end: a copy of the prompt now pending, if any. Poll-side safe.
    pub fn pendingPrompt(t: *Task, out: *PromptScratch) ?*const PromptScratch {
        return task_prompt.pendingPrompt(t, out);
    }

    /// Front end: answer the pending prompt with a choice text or typed
    /// text. Returns false if nothing is pending.
    pub fn answerPrompt(t: *Task, answer: []const u8) bool {
        return task_prompt.answerPrompt(t, answer);
    }

    /// Resolve an executable in PATH (from the child env when supplied, else
    /// the standard system dirs). Caller-owned path allocated in `t.alloc`.
    pub fn findExecutable(t: *Task, env: ?*const std.process.Environ.Map, name: []const u8) ?[]const u8 {
        return task_process.findExecutable(t, env, name);
    }

    /// Validate a sudo password with `sudo -S true` (15 s deadline, captured
    /// stderr summarised like the Python's validate_sudo_password).
    pub fn validateSudoPassword(t: *Task, password: []const u8) bool {
        return task_process.validateSudoPassword(t, password);
    }

    /// Ask for the sudo password (up to three attempts) and validate it.
    /// Runner-side only. The password is never logged.
    pub fn ensureSudoPassword(t: *Task) bool {
        return task_process.ensureSudoPassword(t);
    }

    /// `runCommandEnv` that succeeds regardless of the child's exit — for
    /// steps whose failure is not fatal (stopping wine processes).
    pub fn runBestEffort(
        t: *Task,
        argv: []const []const u8,
        stall: Clock.Duration,
        env: ?*const std.process.Environ.Map,
    ) void {
        return task_process.runBestEffort(t, argv, stall, env);
    }

    /// Run a command and return its captured output (not streamed to the
    /// log) — for probes like `wine --version` comparisons. Caller frees.
    /// Runner-side only.
    pub fn captureCommand(
        t: *Task,
        argv: []const []const u8,
        stall: Clock.Duration,
        env: ?*const std.process.Environ.Map,
    ) ![]u8 {
        return task_process.captureCommand(t, argv, stall, env);
    }

    /// Append subprocess output to the log line by line.
    pub fn feedOutput(t: *Task, bytes: []const u8) void {
        return task_process.feedOutput(t, bytes);
    }

    // --------------------------------------------------------- events ---

    pub fn emitJson(t: *Task, comptime fmt: []const u8, args: anytype) void {
        return task_events.emitJson(t, comptime fmt, args);
    }

    pub fn emitStart(t: *Task) void {
        return task_events.emitStart(t);
    }

    pub fn emitStep(t: *Task, index: usize, step_name: []const u8) void {
        return task_events.emitStep(t, index, step_name);
    }

    pub fn emitProgress(t: *Task, index: usize, step_name: []const u8) void {
        return task_events.emitProgress(t, index, step_name);
    }

    pub fn emitDone(t: *Task, st: State) void {
        return task_events.emitDone(t, st);
    }
};

/// JSON-escape `s` into `scratch`; returns the escaped slice (may be `s` itself
/// when nothing needs escaping).
pub fn escape(s: []const u8, scratch: []u8) []const u8 {
    var needs = false;
    for (s) |c| {
        if (c == '"' or c == '\\' or c < 0x20) {
            needs = true;
            break;
        }
    }
    if (!needs) return s;
    var w: usize = 0;
    for (s) |c| {
        if (w + 6 > scratch.len) break;
        switch (c) {
            '"' => {
                @memcpy(scratch[w..][0..2], "\\\"");
                w += 2;
            },
            '\\' => {
                @memcpy(scratch[w..][0..2], "\\\\");
                w += 2;
            },
            '\n' => {
                @memcpy(scratch[w..][0..2], "\\n");
                w += 2;
            },
            '\t' => {
                @memcpy(scratch[w..][0..2], "\\t");
                w += 2;
            },
            else => {
                if (c < 0x20) {
                    _ = std.fmt.bufPrint(scratch[w..][0..6], "\\u{x:0>4}", .{c}) catch {};
                    w += 6;
                } else {
                    scratch[w] = c;
                    w += 1;
                }
            },
        }
    }
    return scratch[0..w];
}

