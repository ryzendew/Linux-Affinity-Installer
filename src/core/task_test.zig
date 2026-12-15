//! Tests split out from src/core/task.zig.

const std = @import("std");
const testing = std.testing;
const mod = @import("task.zig");

const log = @import("applog.zig");
const builtin = @import("builtin");
const process_mod = @import("../platform/process.zig");
const task_util = @import("task_util.zig");
const task_process = @import("task_process.zig");
const task_prompt = @import("task_prompt.zig");
const task_events = @import("task_events.zig");
const monoNs = mod.monoNs;
const creep = mod.creep;
const simulatedSeconds = mod.simulatedSeconds;
const State = mod.State;
const StepKind = mod.StepKind;
const PromptView = mod.PromptView;
const PromptAnswer = mod.PromptAnswer;
const PromptScratch = mod.PromptScratch;
const RunFn = mod.RunFn;
const Step = mod.Step;
const Task = mod.Task;
const escape = mod.escape;
const posix = std.posix;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Clock = std.Io.Clock;



fn stepEcho(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    const argvp: *const []const []const u8 = @ptrCast(@alignCast(ctx.?));
    try t.runCommand(argvp.*, process_mod.stall_default);
}

fn spinWaitMs(io: Io, ms: u64) void {
    // io-free wait so the poll side stays io-free (module doc)
    _ = io;
    const deadline = monoNs() + @as(i96, @intCast(ms)) * std.time.ns_per_ms;
    while (monoNs() < deadline) std.atomic.spinLoopHint();
}

test "creep curve matches the Python installer" {
    try testing.expectApproxEqAbs(@as(f64, 0.95 * (1.0 - @exp(-1.0))), creep(10, 10), 1e-9);
    try testing.expect(creep(0, 10) == 0);
    try testing.expect(creep(1000, 10) > 0.94);
}

test "task runs a real command step and completes" {
    const alloc = std.heap.smp_allocator; // runner thread allocates concurrently
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const argv = [_][]const u8{ "/bin/sh", "-c", "echo hello-from-engine" };
    const spec = try alloc.create([]const []const u8);
    defer alloc.destroy(spec);
    spec.* = &argv;

    const steps = [_]Step{
        .{ .name = "echo", .kind = .real, .expected_s = 5, .run = &stepEcho, .ctx = @ptrCast(spec) },
        .{ .name = "wrap up", .expected_s = 1 },
    };
    const t = try Task.init(alloc, io, "test run", &steps);
    defer t.deinit();

    try t.spawn();
    var spins: usize = 0;
    while (!t.finished()) {
        spinWaitMs(io, 10);
        spins += 1;
        try testing.expect(spins < 1000);
    }
    t.join();
    if (t.stateOf() != .done) std.debug.print("EVENTS:\n{s}", .{t.events.items});
    try testing.expectEqual(State.done, t.stateOf());
    try testing.expect(t.overall() >= 0.99);
    var found = false;
    for (t.lines.items) |l| {
        if (std.mem.indexOf(u8, l, "hello-from-engine") != null) found = true;
    }
    try testing.expect(found);
    try testing.expect(std.mem.indexOf(u8, t.events.items, "\"event\":\"task_started\"") != null);
    try testing.expect(std.mem.indexOf(u8, t.events.items, "\"event\":\"task_done\"") != null);
}

test "cancel stops a planned task promptly" {
    const alloc = std.heap.smp_allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const steps = [_]Step{
        .{ .name = "long planned step", .expected_s = 120 },
    };
    const t = try Task.init(alloc, io, "cancel test", &steps);
    defer t.deinit();
    try t.spawn();
    spinWaitMs(io, 200);
    t.cancel();
    var spins: usize = 0;
    while (!t.finished()) {
        spinWaitMs(io, 10);
        spins += 1;
        try testing.expect(spins < 1000);
    }
    t.join();
    try testing.expectEqual(State.cancelled, t.stateOf());
}

test "drainLines copies under the spinlock and advances the cursor" {
    const alloc = std.heap.smp_allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const t = try Task.init(alloc, io, "drain", &.{});
    defer t.deinit();
    t.logLine("first");
    t.logLine("second");
    var cursor: usize = 0;
    var dst: [512]u8 = undefined;
    var sizes: [8]usize = undefined;
    const n = t.drainLines(&cursor, &dst, &sizes);
    try testing.expect(n > 0);
    var off: usize = 0;
    for (sizes[0..n]) |sz| {
        try testing.expect(sz > 0);
        off += sz;
    }
    // cursor consumed everything
    try testing.expectEqual(@as(usize, 0), t.drainLines(&cursor, &dst, &sizes));
}
test "blocking-mode prompt calls prompt_fn synchronously" {
    const alloc = std.heap.smp_allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const steps = [_]Step{.{ .name = "x" }};
    const t = try Task.init(alloc, io, "prompt test", &steps);
    defer t.deinit();

    t.prompt_fn = struct {
        fn ask(_: ?*anyopaque, p: *const PromptView) ?[]const u8 {
            if (!std.mem.eql(u8, p.title, "Install from MSI?")) return null;
            if (p.choice_lens.len != 2) return null;
            return p.choices[0][0..p.choice_lens[0]];
        }
    }.ask;
    const a = t.askPrompt(.question, "Install from MSI?", "msg", &.{ "Yes", "No" }, 1);
    try testing.expect(a.kind == .answered);
    try testing.expect(a.eqlStr("Yes"));
    // a null answer means the front end dismissed the prompt
    t.prompt_fn = struct {
        fn ask(_: ?*anyopaque, _: *const PromptView) ?[]const u8 {
            return null;
        }
    }.ask;
    const b = t.askPrompt(.question, "Again?", "msg", &.{"No"}, 0);
    try testing.expect(b.kind == .cancelled);
}

test "spawned prompt is answered by the front end" {
    const alloc = std.heap.smp_allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const Steps = struct {
        fn asker(t: *Task, _: ?*const anyopaque) anyerror!void {
            const a = t.askPrompt(.question, "Proceed?", "msg", &.{ "Yes", "No" }, 0);
            if (!a.eqlStr("Yes")) return error.Failed;
            t.logLine("   answered yes");
        }
    };
    const steps = [_]Step{.{ .name = "ask", .kind = .real, .run = &Steps.asker }};
    const t = try Task.init(alloc, io, "spawned prompt", &steps);
    defer t.deinit();
    try t.spawn();

    var scratch: PromptScratch = .{};
    var spins: usize = 0;
    while (t.pendingPrompt(&scratch) == null) {
        spinWaitMs(io, 20);
        spins += 1;
        try testing.expect(spins < 500);
    }
    try testing.expectEqualStrings("Proceed?", scratch.title());
    try testing.expectEqualStrings("Yes", scratch.choice(0));
    try testing.expect(t.answerPrompt("Yes"));
    t.join();
    try testing.expect(t.state() == .done);
}
