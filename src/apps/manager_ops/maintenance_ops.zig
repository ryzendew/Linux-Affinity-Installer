//! Manager operation steps (maintenance_ops).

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


const common = @import("common.zig");
const rcOf = common.rcOf;
const ctxOf = common.ctxOf;
const targetPath = common.targetPath;
const targetName = common.targetName;
const resolveName = common.resolveName;
const logNotes = common.logNotes;

var clean_items: []maintenance.Item = &.{};
var clean_prefix: []const u8 = "";
var clean_arena: ?*std.heap.ArenaAllocator = null;

pub fn cleanScanStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const mctx = ctxOf(t, rc);
    const path = targetPath(rc);
    if (clean_arena) |a| {
        a.deinit();
        t.alloc.destroy(a);
        clean_arena = null;
    }
    clean_arena = t.alloc.create(std.heap.ArenaAllocator) catch null;
    if (clean_arena) |a| a.* = std.heap.ArenaAllocator.init(t.alloc);
    const ca = if (clean_arena) |a| a.allocator() else t.alloc;
    const cctx = manager_ctx.Ctx{ .alloc = ca, .io = mctx.io, .home = mctx.home, .environ = mctx.environ };
    const items = maintenance.cleanable(&cctx, path) catch |err| {
        t.logLineFmt("   cannot scan {s}: {s}", .{ path, @errorName(err) });
        return error.Failed;
    };
    clean_items = items;
    clean_prefix = try ca.dupe(u8, path);
    if (items.len == 0) {
        t.logLine("   nothing to clean — the prefix is already tidy");
        return;
    }
    var total: u64 = 0;
    for (items) |it| {
        total += it.size;
        const human = try probe.humanSize(t.alloc, @intCast(it.size));
        t.logLineFmt("   {s}  {s}  ({s}) — {s}", .{ it.kind, std.fs.path.basename(it.path), human, it.reason });
    }
    const human_total = try probe.humanSize(t.alloc, @intCast(total));
    t.logLineFmt("   {d} item(s), {s} reclaimable", .{ items.len, human_total });
}


pub fn cleanDeleteStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const path = if (clean_prefix.len > 0) clean_prefix else targetPath(rc);
    const ca = if (clean_arena) |a| a.allocator() else t.alloc;
    const cctx = manager_ctx.Ctx{ .alloc = ca, .io = t.io, .home = rc.home, .environ = rc.environ_entries };
    if (clean_items.len == 0) {
        t.logLine("   nothing selected to delete");
        return;
    }
    // The UI passes the exact paths it showed checked (dialog_text2), so a
    // filesystem change between opening the dialog and running the task can
    // never shift a checkbox index onto a different item. Without a path list
    // (CLI) the scan-order bit mask is used.
    var selected: std.ArrayList(maintenance.Item) = .empty;
    const wanted_paths = std.mem.trim(u8, rc.dialog_text2, " \t\r\n");
    if (wanted_paths.len > 0) {
        var pit = std.mem.splitScalar(u8, wanted_paths, '\n');
        while (pit.next()) |raw_path| {
            const want = std.mem.trim(u8, raw_path, " \t\r");
            if (want.len == 0) continue;
            for (clean_items) |it| {
                if (std.mem.eql(u8, it.path, want)) {
                    selected.append(t.alloc, it) catch return error.OutOfMemory;
                    break;
                }
            }
        }
    } else {
        for (clean_items, 0..) |it, i| {
            if (rc.dialog_checks_valid) {
                if (i >= 64 or (rc.dialog_checks & (@as(u64, 1) << @intCast(i))) == 0) continue;
            }
            selected.append(t.alloc, it) catch return error.OutOfMemory;
        }
    }
    if (selected.items.len == 0) {
        t.logLine("   nothing selected to delete");
        clean_items = &.{};
        return;
    }
    var chosen_total: u64 = 0;
    for (selected.items) |it| chosen_total += it.size;
    const planned_h = try probe.humanSize(t.alloc, @intCast(chosen_total));
    t.logLineFmt("   removing {d} of {d} item(s), about {s}", .{ selected.items.len, clean_items.len, planned_h });
    const result = maintenance.clean(&cctx, path, selected.items, .{}) catch |err| {
        t.logLineFmt("   cleanup failed: {s}", .{@errorName(err)});
        return error.Failed;
    };
    const human = try probe.humanSize(t.alloc, @intCast(result.freed));
    t.logLineFmt("   freed {s}", .{human});
    for (result.problems) |p| t.logLineFmt("   warning: {s}", .{p});
    clean_items = &.{};
}


pub fn cloneStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const mctx = ctxOf(t, rc);
    const source = targetPath(rc);
    const src_name = targetName(rc);
    var reg = registry.Registry.init(&mctx, null) catch |err| {
        t.logLineFmt("   could not open the registry: {s}", .{@errorName(err)});
        return error.Failed;
    };
    defer reg.deinit();

    var name: []const u8 = rc.dialog_name;
    if (name.len == 0) {
        var n: usize = 1;
        while (n < 100) : (n += 1) {
            const candidate = if (n == 1)
                try std.fmt.allocPrint(t.alloc, "{s} copy", .{src_name})
            else
                try std.fmt.allocPrint(t.alloc, "{s} copy {d}", .{ src_name, n });
            if (reg.byName(candidate) == null) {
                name = candidate;
                break;
            }
        }
        if (name.len == 0) name = try std.fmt.allocPrint(t.alloc, "{s} copy", .{src_name});
    }
    const valid_name = registry.validateName(name) catch {
        t.logLineFmt("   invalid name: {s}", .{name});
        return error.InvalidName;
    };
    if (reg.byName(valid_name) != null) {
        t.logLineFmt("   a prefix named {s} is already managed", .{valid_name});
        return error.DuplicateName;
    }
    const base = try registry.baseDir(&mctx);
    const dest = try std.fmt.allocPrint(t.alloc, "{s}/{s}", .{ base, try registry.dirName(t.alloc, valid_name) });
    // Which builds to carry: dialog selection (dialog_checks_valid + list in
    // dialog_text2) or all builds on the CLI.
    var keep_names: std.ArrayList([]const u8) = .empty;
    var keep_opt: ?[]const []const u8 = null;
    if (rc.dialog_checks_valid) {
        var it = std.mem.splitScalar(u8, rc.dialog_text2, ',');
        while (it.next()) |piece| {
            const nm = std.mem.trim(u8, piece, " \t");
            if (nm.len > 0) keep_names.append(t.alloc, nm) catch {};
        }
        keep_opt = keep_names.items;
    }
    const plan = maintenance.planClone(&mctx, source, dest, keep_opt) catch |err| {
        t.logLineFmt("   cannot clone {s}: {s}", .{ source, @errorName(err) });
        return error.Failed;
    };
    // Refuse before touching the registry when the source is running/busy:
    // maintenance.clone checks requireIdle too, but registering first left a
    // failed duplicate row behind on every refused clone.
    maintenance.requireIdle(&mctx, source) catch {
        t.logLineFmt("   {s} is busy — close Affinity and end leftovers before cloning", .{src_name});
        return error.Busy;
    };
    // Registered BEFORE the copy, like the Python: an interrupted clone leaves
    // a visible row marked unfinished rather than an unexplained directory.
    _ = reg.add(valid_name, dest, .{}) catch |err| {
        t.logLineFmt("   could not register {s}: {s}", .{ valid_name, @errorName(err) });
        return error.Failed;
    };
    _ = reg.setWorking(valid_name, "Clone", 0) catch {};
    t.logLineFmt("   cloning {s} → {s}", .{ source, dest });
    if (plan.keep_builds.len > 0) t.logLineFmt("   keeping {d} Wine build(s)", .{plan.keep_builds.len});
    if (plan.drop_builds.len > 0) t.logLineFmt("   leaving out {d} Wine build(s)", .{plan.drop_builds.len});
    const notes = maintenance.clone(&mctx, plan, .{}) catch |err| {
        _ = reg.setWorking(valid_name, "Clone (failed)", 0) catch {};
        t.logLineFmt("   clone failed: {s} — the partial copy stays at {s} and {s} is marked unfinished", .{ @errorName(err), dest, valid_name });
        return error.Failed;
    };
    _ = reg.clearState(valid_name, false) catch {};
    for (notes) |n| t.logLineFmt("   {s}", .{n});
    t.logLineFmt("   clone registered as {s}", .{valid_name});
    log.info("manager: cloned {s} to {s} ({s})", .{ source, dest, valid_name });
}


pub fn cloneRetagStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    t.logLine("   no per-prefix desktop files needed retagging");
}


