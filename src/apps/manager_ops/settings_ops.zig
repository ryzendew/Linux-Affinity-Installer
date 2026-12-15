//! Manager operation steps (settings_ops).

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

pub fn copySettingsStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const mctx = ctxOf(t, rc);
    const path = targetPath(rc);
    const name = resolveName(t, &mctx, rc) catch |err| {
        t.logLineFmt("   cannot determine the destination install: {s}", .{@errorName(err)});
        return error.Failed;
    };
    const pids = probe.runningPids(&mctx, path) catch &.{};
    if (pids.len > 0) {
        t.logLineFmt("   Affinity is running in {s} (pid {d}) — close it first", .{ name, pids[0] });
        return error.Failed;
    }
    var source_opt: ?prefsseed.Settings = null;
    const given = std.mem.trim(u8, rc.dialog_file, " \t\r\n");
    if (given.len > 0) {
        source_opt = prefsseed.resolveSource(&mctx, given) catch null;
        if (source_opt == null) {
            t.logLineFmt("   no Affinity settings found in {s}", .{given});
            return error.Failed;
        }
    } else {
        var paths: std.ArrayList([]const u8) = .empty;
        var reg = registry.Registry.init(&mctx, null) catch null;
        if (reg) |*r| {
            defer r.deinit();
            for (r.entries.items) |e| paths.append(t.alloc, e.path) catch {};
        }
        if (mctx.home.len > 0) {
            const def = try std.fmt.allocPrint(t.alloc, "{s}/.AffinityLinux", .{mctx.home});
            if (mctx.dirExists(def)) paths.append(t.alloc, def) catch {};
        }
        const found = prefsseed.sources(&mctx, paths.items, path) catch |err| {
            t.logLineFmt("   could not look for settings: {s}", .{@errorName(err)});
            return error.Failed;
        };
        if (found.len > 0) source_opt = found[0];
        if (source_opt == null) {
            t.logLine("   no other install has Affinity settings to copy");
            return error.Failed;
        }
    }
    const source = source_opt.?;
    // Python destination_for uses the destination's own version folder, not
    // the source's (a source 3.0 carried into a 3.3-only prefix belongs in 3.3).
    const dest = prefsseed.destinationFor(&mctx, path, null) catch |err| {
        t.logLineFmt("   cannot determine where settings belong: {s}", .{@errorName(err)});
        return error.Failed;
    };
    const mode: prefsseed.Mode = if ((rc.dialog_checks & 1) != 0) prefsseed.REPLACE else prefsseed.FILL;
    t.logLineFmt("   source: {s} ({d} files, version {s})", .{ source.path, source.files, source.version });
    t.logLineFmt("   destination: {s} ({s})", .{ dest, if (mode == .replace) "replace existing" else "keep existing" });
    const result = prefsseed.seed(&mctx, source, dest, mode) catch |err| {
        t.logLineFmt("   copy failed: {s}", .{@errorName(err)});
        return error.Failed;
    };
    t.logLineFmt("   {d} added, {d} replaced, {d} kept", .{ result.added.len, result.replaced.len, result.kept.len });
    if (result.saved_aside) |aside| t.logLineFmt("   what was there is kept at {s}", .{aside});
    if (result.extras.len > 0) {
        const joined = try std.mem.join(t.alloc, ", ", result.extras);
        t.logLineFmt("   also copied: {s}", .{joined});
    }
    if (prefsseed.prefixOf(&mctx, source.path)) |src_prefix| {
        const letters = prefsseed.driveLetters(&mctx, src_prefix) catch &.{};
        if (letters.len > 0) {
            var chosen: std.ArrayList(prefsseed.DriveLetter) = .empty;
            if (!rc.dialog_checks_valid) {
                // CLI/non-UI: copy every drive letter (the Python default).
                chosen.appendSlice(t.alloc, letters) catch return error.OutOfMemory;
            } else if (rc.dialog_text2.len > 0) {
                var it = std.mem.splitScalar(u8, rc.dialog_text2, ',');
                while (it.next()) |piece| {
                    const want = std.mem.trim(u8, piece, " \t");
                    if (want.len == 0) continue;
                    for (letters) |l| {
                        if (std.ascii.eqlIgnoreCase(l.letter, want)) {
                            chosen.append(t.alloc, l) catch return error.OutOfMemory;
                            break;
                        }
                    }
                }
            }
            if (chosen.items.len == 0) {
                t.logLine("   no drive letters selected");
            } else {
                if (prefsseed.importDriveLetters(&mctx, path, chosen.items)) |notes| {
                    logNotes(t, notes);
                } else |err| {
                    // Settings were already copied; missing/uninitialised drive
                    // list is a warning, not a failed copy.
                    t.logLineFmt("   warning: drive letters not copied: {s}", .{@errorName(err)});
                    t.logLine("   run Set Up Wine/Configure first so Wine creates its drive list");
                }
            }
        } else {
            t.logLine("   the source has no drive letters beyond C: and Z:");
        }
    }
    prefixlog.write(&mctx, name, try std.fmt.allocPrint(t.alloc, "Settings copied from {s}: {d} added, {d} replaced, {d} kept", .{
        source.path, result.added.len, result.replaced.len, result.kept.len,
    }), true);
    // Carry is complete: forget the remembered source so it is not offered
    // again after the next operation (Python clears carry_from on success).
    if (registry.Registry.init(&mctx, null)) |reg_val| {
        var carry_reg = reg_val;
        defer carry_reg.deinit();
        if (carry_reg.byName(name)) |entry| {
            if (entry.carry_from != null) _ = carry_reg.setCarry(name, null) catch {};
        }
    } else |_| {}
}


pub fn renameMoveStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const mctx = ctxOf(t, rc);
    const old_name = resolveName(t, &mctx, rc) catch |err| {
        t.logLineFmt("   cannot determine which install to rename: {s}", .{@errorName(err)});
        return error.Failed;
    };
    var reg = registry.Registry.init(&mctx, null) catch |err| {
        t.logLineFmt("   could not open the registry: {s}", .{@errorName(err)});
        return error.Failed;
    };
    defer reg.deinit();
    _ = reg.byName(old_name) orelse {
        t.logLineFmt("   {s} is not in the managed list", .{old_name});
        return error.Failed;
    };
    const new_in = std.mem.trim(u8, rc.dialog_name, " \t\r\n");
    const new_name = if (new_in.len > 0) new_in else old_name;
    const want_move = (rc.dialog_checks & 1) != 0;
    if (std.mem.eql(u8, new_name, old_name) and !want_move) {
        t.logLine("   nothing to change — enter a new name or tick move");
        return;
    }
    if (new_name.len > 0 and !std.mem.eql(u8, new_name, old_name)) {
        const notes = renaming.rename(&mctx, &reg, old_name, new_name) catch |err| {
            t.logLineFmt("   cannot rename to \"{s}\": {s}", .{ new_name, @errorName(err) });
            return error.Failed;
        };
        logNotes(t, notes);
        t.logLineFmt("   renamed {s} → {s}", .{ old_name, new_name });
        prefixlog.write(&mctx, new_name, try std.fmt.allocPrint(t.alloc, "Renamed from {s}", .{old_name}), true);
    }
    if (want_move) {
        const cur = reg.byName(new_name) orelse {
            t.logLineFmt("   {s} is not in the managed list", .{new_name});
            return error.Failed;
        };
        const old_path = mctx.expandHome(cur.path) catch cur.path;
        const parent = std.fs.path.dirname(old_path) orelse mctx.home;
        const leaf = registry.dirName(t.alloc, new_name) catch new_name;
        const dest = try std.fmt.allocPrint(t.alloc, "{s}/{s}", .{ parent, leaf });
        const notes = renaming.move(&mctx, &reg, new_name, dest) catch |err| {
            const reason = if (renaming.last_reason.len > 0) renaming.last_reason else @errorName(err);
            t.logLineFmt("   folder not moved: {s}", .{reason});
            return error.Failed;
        };
        logNotes(t, notes);
        t.logLineFmt("   moved folder to {s}", .{dest});
        prefixlog.write(&mctx, new_name, try std.fmt.allocPrint(t.alloc, "Moved folder to {s}", .{dest}), true);
    }
}


