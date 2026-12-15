//! Shared manager-op run context helpers.

//! Engine steps for manager actions that operate on a managed prefix from
//! the UI task plans: Make Default, menu entry add/remove, Forget, Delete
//! (itemised removal), Find Installs. Uses the selected prefix from the run
//! context (`manager_name` / `manager_prefix`), falling back to the
//! single-install path.

const std = @import("std");
const task_mod = @import("../../core/task.zig");
const provision = @import("../../wine/provision.zig");
const manager_ctx = @import("../../manager/ctx.zig");
const registry = @import("../../manager/registry.zig");
const removal = @import("../../manager/removal.zig");
const defaultentry = @import("../../manager/defaultentry.zig");
const discover = @import("../../manager/discover.zig");
const maintenance = @import("../../manager/maintenance.zig");
const probe = @import("../../manager/probe.zig");
const backups = @import("../../manager/backups.zig");
const snapshots = @import("../../manager/snapshots.zig");
const prefsseed = @import("../../manager/prefsseed.zig");
const renaming = @import("../../manager/renaming.zig");
const liveness = @import("../../manager/liveness.zig");
const prefixlog = @import("../../manager/prefixlog.zig");
const commands_mod = @import("../../manager/commands.zig");
const coldstart = @import("../../manager/coldstart.zig");
const log = @import("../../core/applog.zig");

const RunCtx = provision.RunCtx;
const Task = task_mod.Task;

pub fn rcOf(t: *const Task) *const RunCtx {
    return @ptrCast(@alignCast(t.run_ctx.?));
}


pub fn ctxOf(t: *const Task, rc: *const RunCtx) manager_ctx.Ctx {
    return .{ .alloc = t.alloc, .io = t.io, .home = rc.home, .environ = rc.environ_entries };
}


pub fn targetPath(rc: *const RunCtx) []const u8 {
    return if (rc.manager_prefix.len > 0) rc.manager_prefix else rc.prefix_path;
}


pub fn targetName(rc: *const RunCtx) []const u8 {
    if (rc.manager_name.len > 0) return rc.manager_name;
    return std.fs.path.basename(std.mem.trimEnd(u8, targetPath(rc), "/"));
}


pub fn resolveName(t: *Task, mctx: *const manager_ctx.Ctx, rc: *const RunCtx) ![]const u8 {
    if (rc.manager_name.len > 0) return rc.manager_name;
    const path = targetPath(rc);
    var reg = registry.Registry.init(mctx, null) catch return error.NoPrefix;
    defer reg.deinit();
    if (reg.byPath(path) catch null) |e| return e.name;
    const base = std.fs.path.basename(std.mem.trimEnd(u8, path, "/"));
    if (base.len > 0) return base;
    t.logLine("   no managed install selected");
    return error.NoPrefix;
}


pub fn logNotes(t: *Task, notes: []const []const u8) void {
    for (notes) |n| t.logLineFmt("   {s}", .{n});
}


