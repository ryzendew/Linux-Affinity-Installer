//! Manager operation steps (backup_ops).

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

pub fn backupStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const mctx = ctxOf(t, rc);
    const path = targetPath(rc);
    const name = resolveName(t, &mctx, rc) catch |err| {
        t.logLineFmt("   cannot determine which install to back up: {s}", .{@errorName(err)});
        return error.Failed;
    };
    if (!probe.isPrefix(&mctx, path)) {
        t.logLineFmt("   {s} is not a Wine prefix", .{path});
        return error.Failed;
    }
    const default_loc = backups.defaultLocation(&mctx) catch {
        t.logLine("   cannot determine the default backup folder");
        return error.Failed;
    };
    const use_other = rc.dialog_select == 1;
    const location: []const u8 = if (use_other) rc.dialog_file else default_loc;
    if (location.len == 0) {
        t.logLine("   choose a backup folder (Another folder… needs a path)");
        return error.Failed;
    }
    const make_default = (rc.dialog_checks & 1) != 0;
    const include_host = (rc.dialog_checks & 2) != 0;
    const plan = backups.planBackup(&mctx, name, path, location, .{
        .label = rc.dialog_name,
        .include_host = include_host,
    }) catch |err| {
        t.logLineFmt("   cannot back up to {s}: {s}", .{ location, @errorName(err) });
        return error.Failed;
    };
    const human = try probe.humanSize(t.alloc, @intCast(plan.size));
    if (plan.location.describe(&mctx, t.alloc, plan.size)) |desc| {
        t.logLineFmt("   backup location: {s}", .{desc});
    } else |_| {}
    t.logLineFmt("   {s} → {s} ({s})", .{ path, plan.dest, human });
    if (include_host) t.logLine("   including desktop files and document associations");
    if (make_default) {
        backups.setDefaultLocation(&mctx, location) catch |err| {
            t.logLineFmt("   warning: could not save the default location: {s}", .{@errorName(err)});
        };
    }
    const result = backups.create(&mctx, plan, .{}) catch |err| {
        t.logLineFmt("   backup failed: {s}", .{@errorName(err)});
        return error.Failed;
    };
    const files_h = try probe.humanSize(t.alloc, @intCast(result.bytes));
    // Python manager verifies right after a backup and warns if it doesn't
    // match the manifest.
    if (backups.verify(&mctx, &result)) |problems| {
        if (problems.len == 0) {
            t.logLineFmt("   verified {s}: {d} files, {s}, as recorded", .{ result.name(), result.files, files_h });
            t.logLineFmt("   backed up {d} file(s), {s} at {s}", .{ result.files, files_h, result.path });
        } else {
            t.logLine("   warning: backup was written but does not verify:");
            logNotes(t, problems);
            return error.Failed;
        }
    } else |err| {
        t.logLineFmt("   warning: could not verify the backup ({s})", .{@errorName(err)});
        t.logLineFmt("   backed up {d} file(s), {s} at {s}", .{ result.files, files_h, result.path });
    }
    prefixlog.write(&mctx, name, try std.fmt.allocPrint(t.alloc, "Back up: {s} ({d} files, {s})", .{ result.path, result.files, files_h }), true);
    log.info("manager: backed up {s} to {s}", .{ name, result.path });
}


pub fn matchBackup(t: *Task, mctx: *const manager_ctx.Ctx, selector: []const u8) ?backups.Backup {
    if (selector.len > 0) {
        const expanded = mctx.expandHome(selector) catch selector;
        if (mctx.exists(expanded)) {
            if (backups.read(mctx, expanded)) |b| return b else |_| {}
        }
        const all = backups.listing(mctx, null) catch return null;
        for (all) |b| {
            if (std.mem.eql(u8, b.name(), selector) or std.mem.eql(u8, b.path, expanded) or
                (b.label.len > 0 and std.mem.eql(u8, b.label, selector)) or
                std.mem.eql(u8, b.prefix_name, selector) or
                std.mem.indexOf(u8, b.path, selector) != null) return b;
        }
        t.logLineFmt("   no backup matches \"{s}\"", .{selector});
        return null;
    }
    const all = backups.listing(mctx, null) catch |err| {
        t.logLineFmt("   cannot list backups: {s}", .{@errorName(err)});
        return null;
    };
    if (all.len == 0) {
        t.logLine("   no backups found");
        return null;
    }
    return all[0];
}


pub fn openPathDetached(t: *Task, path: []const u8) void {
    const argv = [_][]const u8{ "setsid", "-f", "--", "xdg-open", path };
    const opts: std.process.SpawnOptions = .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    };
    var child = std.process.spawn(t.io, opts) catch {
        t.logLineFmt("   folder: {s}", .{path});
        return;
    };
    _ = child.wait(t.io) catch {};
    t.logLineFmt("   opened {s}", .{path});
}


pub fn manageBackupsStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const mctx = ctxOf(t, rc);
    const selector = std.mem.trim(u8, rc.dialog_name, " \t\r\n");
    if (rc.dialog_select == 4) {
        const all = backups.listing(&mctx, null) catch |err| {
            t.logLineFmt("   cannot list backups: {s}", .{@errorName(err)});
            return error.Failed;
        };
        if (all.len == 0) {
            t.logLine("   no backups found");
            return;
        }
        var shown: usize = 0;
        for (all) |item| {
            if (selector.len > 0 and std.mem.indexOf(u8, item.path, selector) == null and
                std.mem.indexOf(u8, item.prefix_name, selector) == null and
                (item.label.len == 0 or std.mem.indexOf(u8, item.label, selector) == null)) continue;
            const lbl = item.str(t.alloc) catch item.path;
            var size_h: []const u8 = "?";
            if (probe.humanSize(t.alloc, @intCast(item.bytes))) |h| size_h = h else |_| {}
            t.logLineFmt("   [{s}] {s} — {d} file(s), {s}  {s}", .{ item.status, lbl, item.files, size_h, item.path });
            if (item.notes.len > 0) for (item.notes) |n| t.logLineFmt("     {s}", .{n});
            shown += 1;
        }
        if (shown == 0) t.logLine("   no backups match that filter");
        return;
    }
    const b = matchBackup(t, &mctx, selector) orelse {
        if (selector.len == 0) t.logLine("   back up an install first");
        return error.Failed;
    };
    const label = b.str(t.alloc) catch b.path;
    switch (rc.dialog_select) {
        0 => {
            const flags = rc.dialog_checks & 3;
            const restore_prefix = (flags & 1) != 0;
            const restore_host = (flags & 2) != 0;
            if (!restore_prefix and !restore_host) {
                t.logLine("   tick the prefix, the desktop files, or both");
                return error.Failed;
            }
            const plan = backups.planRestore(&mctx, b, .{
                .restore_prefix = restore_prefix,
                .restore_host = restore_host,
            }) catch |err| {
                t.logLineFmt("   cannot restore {s}: {s}", .{ label, @errorName(err) });
                return error.Failed;
            };
            const lines = plan.describe(t.alloc) catch &.{};
            logNotes(t, lines);
            const notes = backups.restore(&mctx, plan, .{}) catch |err| {
                t.logLineFmt("   restore failed: {s}", .{@errorName(err)});
                return error.Failed;
            };
            logNotes(t, notes);
            var reg = registry.Registry.init(&mctx, null) catch null;
            if (reg) |*r| {
                defer r.deinit();
                if (plan.moved_aside_to) |moved| {
                    if (mctx.exists(moved)) {
                        const aside = backups.asideName(&mctx, plan.backup.prefix_name, null) catch null;
                        if (aside) |an| {
                            if (r.add(an, moved, .{})) |entry| {
                                t.logLineFmt("   the prefix that was there is listed as {s}", .{entry.name});
                            } else |_| {}
                        }
                    }
                }
                if (plan.restore_prefix) {
                    if ((r.byPath(plan.target) catch null) == null) {
                        // Python tries the original prefix name, then
                        // "<name> restored" when that name is already taken.
                        const alt = std.fmt.allocPrint(t.alloc, "{s} restored", .{plan.backup.prefix_name}) catch plan.backup.prefix_name;
                        var last_err: ?anyerror = null;
                        var added = false;
                        for ([_][]const u8{ plan.backup.prefix_name, alt }) |candidate| {
                            if (r.add(candidate, plan.target, .{})) |entry| {
                                t.logLineFmt("   {s} is managed at {s}", .{ entry.name, entry.path });
                                added = true;
                                break;
                            } else |err| {
                                last_err = err;
                                if (err != error.DuplicateName and err != error.InvalidName and err != error.PathInUse) break;
                            }
                        }
                        if (!added) {
                            t.logLineFmt("   restored, but could not register it: {s}", .{@errorName(last_err orelse error.Failed)});
                        }
                    }
                }
            }
            prefixlog.write(&mctx, plan.backup.prefix_name, try std.fmt.allocPrint(t.alloc, "Restored backup {s}", .{b.path}), true);
            t.logLineFmt("   restored {s}", .{label});
        },
        1 => {
            const problems = backups.verify(&mctx, &b) catch |err| {
                t.logLineFmt("   could not verify {s}: {s}", .{ label, @errorName(err) });
                return error.Failed;
            };
            if (problems.len == 0) {
                const size_h = try probe.humanSize(t.alloc, @intCast(b.bytes));
                t.logLineFmt("   verified {s}: {d} files, {s}, as recorded", .{ label, b.files, size_h });
            } else {
                t.logLineFmt("   {s} does not match its record:", .{label});
                logNotes(t, problems);
            }
        },
        2 => openPathDetached(t, b.path),
        else => {
            const removed = backups.remove(&mctx, &b) catch |err| {
                t.logLineFmt("   could not delete {s}: {s}", .{ label, @errorName(err) });
                return error.Failed;
            };
            t.logLineFmt("   deleted backup {s}", .{removed});
            prefixlog.write(&mctx, b.prefix_name, try std.fmt.allocPrint(t.alloc, "Deleted backup {s}", .{b.path}), true);
        },
    }
}


pub fn matchSnapshot(mctx: *const manager_ctx.Ctx, name: []const u8, selector: []const u8) ?snapshots.Snapshot {
    if (selector.len > 0) {
        const expanded = mctx.expandHome(selector) catch selector;
        if (mctx.exists(expanded)) {
            if (snapshots.readManifest(mctx, expanded)) |s| return s else |_| {}
        }
    }
    const all = snapshots.listing(mctx, name) catch return null;
    if (selector.len == 0) return if (all.len > 0) all[0] else null;
    for (all) |s| {
        if (std.mem.eql(u8, s.name(), selector) or std.mem.eql(u8, s.path, selector) or
            std.mem.eql(u8, s.label, selector) or std.mem.indexOf(u8, s.path, selector) != null) return s;
    }
    return null;
}


pub fn snapshotsStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const mctx = ctxOf(t, rc);
    const path = targetPath(rc);
    const name = resolveName(t, &mctx, rc) catch |err| {
        t.logLineFmt("   cannot determine which install this is: {s}", .{@errorName(err)});
        return error.Failed;
    };
    const action = rc.dialog_select;
    if (action == 0) {
        const snap = snapshots.take(&mctx, name, path, rc.dialog_name, null) catch |err| {
            const why: []const u8 = switch (err) {
                error.NoSettings => "this prefix has no Affinity settings yet",
                error.NotASnapshot => "a snapshot with that name already exists",
                else => @errorName(err),
            };
            t.logLineFmt("   could not take a snapshot: {s}", .{why});
            return error.Failed;
        };
        const size_h = try probe.humanSize(t.alloc, @intCast(snap.bytes));
        t.logLineFmt("   took {s} — {d} file(s), {s}", .{ snap.name(), snap.files, size_h });
        prefixlog.write(&mctx, name, try std.fmt.allocPrint(t.alloc, "Took snapshot {s}", .{snap.name()}), true);
        return;
    }
    if (action == 3) {
        const all = snapshots.listing(&mctx, name) catch |err| {
            t.logLineFmt("   cannot list snapshots: {s}", .{@errorName(err)});
            return error.Failed;
        };
        if (all.len == 0) {
            t.logLine("   no snapshots yet");
            return;
        }
        for (all) |s| {
            const label = s.str(t.alloc) catch s.path;
            const size_h = try probe.humanSize(t.alloc, @intCast(s.bytes));
            t.logLineFmt("   {s} — {d} file(s), {s}  {s}", .{ label, s.files, size_h, s.path });
        }
        return;
    }
    const selector = std.mem.trim(u8, rc.dialog_text2, " \t\r\n");
    const snap = matchSnapshot(&mctx, name, selector) orelse {
        t.logLine(if (selector.len == 0) "   no snapshots yet" else "   no snapshot matches that name");
        return error.Failed;
    };
    if (action == 1) {
        const plan = snapshots.planRestore(&mctx, snap, name, path) catch |err| {
            t.logLineFmt("   cannot restore snapshot: {s}", .{@errorName(err)});
            return error.Failed;
        };
        const desc = plan.describe(t.alloc) catch &.{};
        logNotes(t, desc);
        const notes = snapshots.restore(&mctx, plan, .{}) catch |err| {
            t.logLineFmt("   restore failed: {s}", .{@errorName(err)});
            return error.Failed;
        };
        logNotes(t, notes);
        prefixlog.write(&mctx, name, try std.fmt.allocPrint(t.alloc, "Restored snapshot {s}", .{snap.name()}), true);
    } else {
        const removed = snapshots.remove(&mctx, snap) catch |err| {
            t.logLineFmt("   could not delete snapshot: {s}", .{@errorName(err)});
            return error.Failed;
        };
        t.logLineFmt("   deleted snapshot {s}", .{removed});
        prefixlog.write(&mctx, name, try std.fmt.allocPrint(t.alloc, "Deleted snapshot {s}", .{snap.name()}), true);
    }
}


