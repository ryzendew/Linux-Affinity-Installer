//! JSONL task event emission helpers.

const std = @import("std");
const State = @import("task.zig").State;
const escape = @import("task.zig").escape;

pub fn emitJson(t: anytype, comptime fmt: []const u8, args: anytype) void {
        var buf: [640]u8 = undefined;
        const ev = std.fmt.bufPrint(&buf, fmt, args) catch return;
        t.logLock();
        t.events.appendSlice(t.alloc, ev) catch {};
        t.events.append(t.alloc, '\n') catch {};
        t.logUnlock();
        if (t.emit_fn) |f| f(t.emit_ctx, ev);
    }

pub fn emitStart(t: anytype) void {
        var s1: [256]u8 = undefined;
        t.emitJson("{{\"event\":\"task_started\",\"task\":\"{s}\"}}", .{escape(t.name, &s1)});
    }

pub fn emitStep(t: anytype, index: usize, step_name: []const u8) void {
        var s1: [128]u8 = undefined;
        var s2: [256]u8 = undefined;
        t.emitJson("{{\"event\":\"step\",\"task\":\"{s}\",\"index\":{d},\"name\":\"{s}\"}}", .{ escape(t.name, &s1), index, escape(step_name, &s2) });
    }

pub fn emitProgress(t: anytype, index: usize, step_name: []const u8) void {
        var s1: [128]u8 = undefined;
        var s2: [256]u8 = undefined;
        t.emitJson("{{\"event\":\"progress\",\"task\":\"{s}\",\"index\":{d},\"name\":\"{s}\"}}", .{ escape(t.name, &s1), index, escape(step_name, &s2) });
    }

pub fn emitDone(t: anytype, st: State) void {
        var s1: [256]u8 = undefined;
        t.emitJson("{{\"event\":\"task_done\",\"task\":\"{s}\",\"state\":\"{s}\"}}", .{ escape(t.name, &s1), @tagName(st) });
    }
