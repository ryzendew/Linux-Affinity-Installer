//! Manager operation steps (tools_ops).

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

pub fn fetchBranchStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const mctx = ctxOf(t, rc);
    const installer = @import("../../manager/installer.zig");
    t.logLine("   fetching the AffinityOnLinux installer branch…");
    const report = installer.fetchManagedCheckout(&mctx, null, null) catch |err| {
        t.logLineFmt("   could not fetch the branch: {s}", .{@errorName(err)});
        return error.Failed;
    };
    for (report.lines) |ln| t.logLineFmt("   {s}", .{ln});
    if (!report.ok) return error.Failed;
    if (report.script) |script| t.logLineFmt("   installer script ready: {s}", .{script});
}

pub fn commandsStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const mctx = ctxOf(t, rc);
    const path = targetPath(rc);
    const cmds = commands_mod.forPrefix(&mctx, t.alloc, path) catch |err| {
        t.logLineFmt("   cannot build commands: {s}", .{@errorName(err)});
        return error.Failed;
    };
    if (cmds.len == 0) {
        t.logLine("   no commands available for this prefix");
        return;
    }
    for (cmds) |c| {
        t.logLineFmt("   [{s}] {s}", .{ c.group, c.label });
        t.logLineFmt("     {s}", .{c.shell(t.alloc) catch ""});
    }
    t.logLineFmt("   {d} command(s)", .{cmds.len});
}


pub fn spawnDetachedWithEnv(t: *Task, argv: []const []const u8, env: *std.process.Environ.Map) anyerror!void {
    var full: std.ArrayList([]const u8) = .empty;
    try full.appendSlice(t.alloc, &.{ "setsid", "-f", "--" });
    try full.appendSlice(t.alloc, argv);
    const opts: std.process.SpawnOptions = .{
        .argv = full.items,
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    };
    var child = std.process.spawn(t.io, opts) catch |err| {
        t.logLineFmt("   could not start: {s}", .{@errorName(err)});
        return error.Failed;
    };
    const term = child.wait(t.io) catch |err| {
        t.logLineFmt("   launcher did not start: {s}", .{@errorName(err)});
        return error.Failed;
    };
    switch (term) {
        .exited => |code| if (code != 0) {
            t.logLineFmt("   launcher exited with code {d}", .{code});
            return error.Failed;
        },
        else => return error.Failed,
    }
}


pub fn openToolStep(t: *Task, ctx: ?*const anyopaque, label: []const u8) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const mctx = ctxOf(t, rc);
    const path = targetPath(rc);
    const cmds = commands_mod.forPrefix(&mctx, t.alloc, path) catch |err| {
        t.logLineFmt("   cannot build commands: {s}", .{@errorName(err)});
        return error.Failed;
    };
    // Python open_winecfg/open_winetricks use get_wine_path() =
    // <prefix>/ElementalWarriorWine/bin/<tool> — the active symlink, not an
    // arbitrary lexicographically first versioned build directory.
    const active_dir = try std.fmt.allocPrint(t.alloc, "{s}/ElementalWarriorWine/", .{path});
    var found: ?commands_mod.Command = null;
    if (std.mem.eql(u8, label, "Wine configuration")) {
        // Require the prefix to actually have its active Wine (Python shows
        // "Wine is not set up yet" instead of opening system winecfg).
        var wbuf: [std.fs.max_path_bytes]u8 = undefined;
        const cfg = std.fmt.bufPrint(&wbuf, "{s}/ElementalWarriorWine/bin/winecfg", .{path}) catch "";
        if (cfg.len == 0 or blk: { std.Io.Dir.cwd().access(t.io, cfg, .{}) catch break :blk true; break :blk false; }) {
            t.logLine("   Wine is not set up yet. Please run 'Set Up Wine' first.");
            return error.Failed;
        }
    }
    if (std.mem.eql(u8, label, "Winetricks")) {
        var wbuf: [std.fs.max_path_bytes]u8 = undefined;
        const cfg = std.fmt.bufPrint(&wbuf, "{s}/ElementalWarriorWine/bin/winecfg", .{path}) catch "";
        if (cfg.len == 0 or blk: { std.Io.Dir.cwd().access(t.io, cfg, .{}) catch break :blk true; break :blk false; }) {
            t.logLine("   Wine is not set up yet. Please run 'Set Up Wine' first.");
            return error.Failed;
        }
    }
    for (cmds) |c| {
        if (!std.mem.eql(u8, c.label, label)) continue;
        if (found == null) found = c;
        if (c.argv.len > 0 and std.mem.startsWith(u8, c.argv[0], active_dir)) {
            found = c;
            break;
        }
    }
    const cmd = found orelse {
        t.logLineFmt("   {s} is not available for this prefix", .{label});
        return error.Failed;
    };
    var env = std.process.Environ.Map.init(t.alloc);
    defer env.deinit();
    try env.putPosixBlock(.{ .slice = rc.environ_entries });
    try env.put("WINEPREFIX", path);
    for (cmd.env) |v| try env.put(v.name, v.value);
    t.logLineFmt("   running: {s}", .{cmd.label});
    try spawnDetachedWithEnv(t, cmd.argv, &env);
    t.logLineFmt("   {s} started", .{cmd.label});
}


pub fn openWineConfigStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    return openToolStep(t, ctx, "Wine configuration");
}


pub fn openWinetricksStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    return openToolStep(t, ctx, "Winetricks");
}


pub fn endLeftoversStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const mctx = ctxOf(t, rc);
    const path = targetPath(rc);
    const include_affinity = (rc.dialog_checks & 1) != 0;
    const notes = liveness.endLeftovers(&mctx, path, .{ .include_affinity = include_affinity, .grace = 1.0 }) catch |err| {
        if (err == error.StillRunning) {
            t.logLine("   Affinity is still running in this prefix — close it from its window or tick \"Also end Affinity\"");
            return error.Failed;
        }
        t.logLineFmt("   could not check processes: {s}", .{@errorName(err)});
        return error.Failed;
    };
    if (notes.len == 0) {
        t.logLine("   no leftover processes");
    } else {
        logNotes(t, notes);
        const name = resolveName(t, &mctx, rc) catch @as([]const u8, "");
        if (name.len > 0) prefixlog.write(&mctx, name, if (include_affinity) "Ended Affinity and leftover Wine processes" else "Ended leftover Wine processes", true);
    }
}


pub fn releaseLockStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const mctx = ctxOf(t, rc);
    const name = resolveName(t, &mctx, rc) catch {
        t.logLine("   no managed install is selected");
        return;
    };
    var reg = registry.Registry.init(&mctx, null) catch |err| {
        t.logLineFmt("   could not open the registry: {s}", .{@errorName(err)});
        return error.Failed;
    };
    defer reg.deinit();
    const entry = reg.byName(name) orelse {
        t.logLineFmt("   {s} is not in the managed list", .{name});
        return;
    };
    const working = if (entry.state) |s| std.mem.eql(u8, s, "working") else false;
    if (!working) {
        t.logLineFmt("   no operation is recorded as running on {s}", .{name});
        return;
    }
    const op = if (entry.operation) |o| o else "operation";
    _ = reg.clearState(name, false) catch |err| {
        t.logLineFmt("   could not clear the operation state: {s}", .{@errorName(err)});
        return error.Failed;
    };
    prefixlog.write(&mctx, name, try std.fmt.allocPrint(t.alloc, "{s} released by hand", .{op}), true);
    t.logLineFmt("   released {s} on {s} — the underlying work is not stopped", .{ op, name });
}


