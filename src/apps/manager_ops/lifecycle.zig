//! Manager operation steps (lifecycle).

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
var last_removal: ?removal.Plan = null;


const common = @import("common.zig");
const rcOf = common.rcOf;
const ctxOf = common.ctxOf;
const targetPath = common.targetPath;
const targetName = common.targetName;
const resolveName = common.resolveName;
const logNotes = common.logNotes;

pub fn makeDefaultStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const mctx = ctxOf(t, rc);
    const name = targetName(rc);
    const path = targetPath(rc);
    const p = defaultentry.plan(&mctx, name, path) catch |err| {
        t.logLineFmt("   could not plan the Default change: {s}", .{@errorName(err)});
        return error.Failed;
    };
    const summary = try p.summary(t.alloc);
    var sit = std.mem.splitScalar(u8, summary, '\n');
    while (sit.next()) |ln| {
        if (ln.len > 0) t.logLineFmt("   {s}", .{ln});
    }
    const notes = defaultentry.apply(&mctx, &p) catch |err| {
        t.logLineFmt("   could not make {s} the Default: {s}", .{ name, @errorName(err) });
        return error.Failed;
    };
    for (notes) |n| t.logLineFmt("   {s}", .{n});
    t.logLineFmt("   Default is now {s}", .{name});
    log.info("manager: Default set to {s} ({s})", .{ name, path });
}


pub fn addMenuStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const mctx = ctxOf(t, rc);
    const name = targetName(rc);
    const p = defaultentry.addMenuEntry(&mctx, name, targetPath(rc)) catch |err| {
        t.logLineFmt("   could not add a menu entry: {s}", .{@errorName(err)});
        return error.Failed;
    };
    t.logLineFmt("   menu entry added: {s}", .{p});
}


pub fn removeMenuStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const mctx = ctxOf(t, rc);
    const name = targetName(rc);
    if (defaultentry.removeMenuEntry(&mctx, name)) {
        t.logLineFmt("   menu entry removed for {s}", .{name});
    } else {
        t.logLineFmt("   no menu entry to remove for {s}", .{name});
    }
}


pub fn forgetStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const mctx = ctxOf(t, rc);
    const name = targetName(rc);
    var reg = registry.Registry.init(&mctx, null) catch |err| {
        t.logLineFmt("   could not open the registry: {s}", .{@errorName(err)});
        return error.Failed;
    };
    defer reg.deinit();
    _ = reg.forget(name) catch |err| {
        t.logLineFmt("   {s} was not in the list ({s})", .{ name, @errorName(err) });
        return error.Failed;
    };
    t.logLineFmt("   stopped managing {s} — the directory was left alone", .{name});
}


pub fn buildRemovalStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const mctx = ctxOf(t, rc);
    const name = targetName(rc);
    var reg = registry.Registry.init(&mctx, null) catch |err| {
        t.logLineFmt("   could not open the registry: {s}", .{@errorName(err)});
        return error.Failed;
    };
    defer reg.deinit();
    if (reg.byName(name)) |entry| {
        if (entry.protected) {
            t.logLineFmt("   {s} is protected from deletion — turn Protection off first", .{name});
            return error.Failed;
        }
    }
    const p = removal.plan(&mctx, &reg, name) catch |err| {
        t.logLineFmt("   could not build a removal plan for {s}: {s}", .{ name, @errorName(err) });
        return error.Failed;
    };
    last_removal = p;
    var total: u64 = 0;
    for (p.items) |it| {
        if (!it.default) continue;
        total += it.size;
        const sz = if (it.size > 0) try std.fmt.allocPrint(t.alloc, " ({d} bytes)", .{it.size}) else "";
        t.logLineFmt("   [{s}] {s}{s} — {s}", .{ it.kind, it.label, sz, it.detail });
    }
    for (p.left_alone) |a| {
        t.logLineFmt("   left alone, not ours: {s}", .{a.path orelse a.detail});
    }
    t.logLineFmt("   {d} item(s) selected, {d} bytes", .{ p.items.len, total });
}


pub fn applyRemovalStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const mctx = ctxOf(t, rc);
    const p = last_removal orelse {
        t.logLine("   no removal plan — run the plan step first");
        return error.Failed;
    };
    const name = targetName(rc);
    var reg = registry.Registry.init(&mctx, null) catch |err| {
        t.logLineFmt("   could not open the registry: {s}", .{@errorName(err)});
        return error.Failed;
    };
    defer reg.deinit();
    const chosen = try p.chosen(t.alloc, null);
    const notes = removal.apply(&mctx, &reg, &p, chosen) catch |err| {
        t.logLineFmt("   removal failed: {s}", .{@errorName(err)});
        return error.Failed;
    };
    for (notes) |n| t.logLineFmt("   {s}", .{n});
    t.logLineFmt("   {s} removed", .{name});
    last_removal = null;
}


pub fn findInstallsStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const mctx = ctxOf(t, rc);
    // UI discovery dialog: newline-separated "name<TAB>path" entries plus
    // dialog_select 1 = manage in place, 2 = move into the base folder.
    const list_in = std.mem.trim(u8, rc.dialog_text2, " \t\r\n");
    if (list_in.len > 0) {
        var reg = registry.Registry.init(&mctx, null) catch |err| {
            t.logLineFmt("   could not open the registry: {s}", .{@errorName(err)});
            return error.Failed;
        };
        defer reg.deinit();
        var added: usize = 0;
        var problems: usize = 0;
        var lit = std.mem.splitScalar(u8, list_in, '\n');
        while (lit.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            const tab = std.mem.indexOfScalar(u8, trimmed, '\t') orelse continue;
            const want_name = std.mem.trim(u8, trimmed[0..tab], " \t");
            const raw_path = std.mem.trim(u8, trimmed[tab + 1 ..], " \t");
            const folder = mctx.expandHome(raw_path) catch raw_path;
            if (!mctx.dirExists(folder)) {
                t.logLineFmt("   {s} is gone — skipped", .{folder});
                problems += 1;
                continue;
            }
            if ((reg.byPath(folder) catch null) != null) {
                t.logLineFmt("   {s} is already managed — skipped", .{folder});
                continue;
            }
            const name = if (want_name.len > 0) want_name else (discover.suggestNameFor(t.alloc, folder) catch "Affinity");
            if (rc.dialog_select == 2) {
                const adopted = coldstart.adoptByMoving(&mctx, &reg, folder, name, null, false) catch |err| {
                    t.logLineFmt("   could not move and manage {s}: {s}", .{ folder, @errorName(err) });
                    problems += 1;
                    continue;
                };
                t.logLineFmt("   moved and managed as {s}: {s}", .{ adopted.entry.name, adopted.entry.path });
                for (adopted.notes) |n| t.logLineFmt("   {s}", .{n});
                prefixlog.write(&mctx, adopted.entry.name, "Adopted (moved into the base folder)", true);
                added += 1;
            } else {
                const entry = reg.add(name, folder, .{}) catch |err| {
                    t.logLineFmt("   could not manage {s}: {s}", .{ folder, @errorName(err) });
                    problems += 1;
                    continue;
                };
                t.logLineFmt("   now managing {s} at {s}", .{ entry.name, entry.path });
                for (coldstart.explainInPlace(&mctx, folder) catch &.{}) |ln| t.logLineFmt("   {s}", .{ln});
                prefixlog.write(&mctx, entry.name, "Adopted in place", true);
                added += 1;
            }
        }
        t.logLineFmt("   {d} prefix(es) added, {d} skipped", .{ added, problems });
        if (added == 0 and problems > 0) return error.Failed;
        return;
    }
    const folder_in = std.mem.trim(u8, rc.dialog_name, " \t\r\n");
    if (folder_in.len > 0) {
        const folder = mctx.expandHome(folder_in) catch folder_in;
        if (!mctx.exists(folder)) {
            t.logLineFmt("   {s} does not exist", .{folder});
            return error.Failed;
        }
        const suggested = discover.suggestNameFor(t.alloc, folder) catch std.fs.path.basename(std.mem.trimEnd(u8, folder, "/"));
        const name = if (suggested.len > 0) suggested else "Affinity";
        var reg = registry.Registry.init(&mctx, null) catch |err| {
            t.logLineFmt("   could not open the registry: {s}", .{@errorName(err)});
            return error.Failed;
        };
        defer reg.deinit();
        const action = rc.dialog_select;
        if (action == 2) {
            const adopted = coldstart.adoptByMoving(&mctx, &reg, folder, name, null, false) catch |err| {
                t.logLineFmt("   could not move and manage {s}: {s}", .{ folder, @errorName(err) });
                return error.Failed;
            };
            t.logLineFmt("   moved and now managed as {s}: {s}", .{ adopted.entry.name, adopted.entry.path });
            for (adopted.notes) |n| t.logLineFmt("   {s}", .{n});
            prefixlog.write(&mctx, adopted.entry.name, "Adopted (moved into the base folder)", true);
            return;
        }
        if (action == 1) {
            const entry = reg.add(name, folder, .{}) catch |err| {
                t.logLineFmt("   could not manage {s}: {s}", .{ folder, @errorName(err) });
                return error.Failed;
            };
            t.logLineFmt("   now managing {s} at {s}", .{ entry.name, entry.path });
            for (coldstart.explainInPlace(&mctx, folder) catch &.{}) |ln| t.logLineFmt("   {s}", .{ln});
            prefixlog.write(&mctx, entry.name, "Adopted in place", true);
            return;
        }
        const facts = probe.describe(&mctx, folder) catch probe.Facts{};
        t.logLineFmt("   {s} — {}prefix, {}Affinity, Wine: {s}", .{
            folder, facts.is_prefix, facts.has_affinity, facts.wine orelse "none",
        });
        return;
    }
    const found = discover.findInstallations(&mctx, &.{}) catch |err| {
        t.logLineFmt("   discovery failed: {s}", .{@errorName(err)});
        return error.Failed;
    };
    if (found.len == 0) {
        t.logLine("   no Wine prefixes found");
        return;
    }
    for (found) |i| {
        const tag: []const u8 = if (i.managed_as != null) " [managed]" else "";
        const aff: []const u8 = if (i.has_affinity) "Affinity" else "no Affinity";
        t.logLineFmt("   {s}{s} — {s}, {s}, suggested name: {s}", .{
            i.path, tag, aff, i.wine orelse "no Wine", i.suggested_name,
        });
    }
    t.logLineFmt("   {d} prefix(es) found — enter a folder above to manage one", .{found.len});
}


