//! Font registration repair orchestration and task step wiring.

const std = @import("std");
const Io = std.Io;
const task_mod = @import("../../core/task.zig");
const reg_mod = @import("../../wine/reg.zig");
const provision = @import("../../wine/provision.zig");
const registry = @import("registry.zig");
const parse = @import("parse.zig");
const verb = @import("verb.zig");
const winetricks_mod = @import("../../wine/winetricks.zig");
const log = @import("../../core/applog.zig");

const RunCtx = provision.RunCtx;
const Pair = registry.Pair;
const Add = registry.Add;
const Removal = registry.Removal;
const Plan = registry.Plan;
const font_keys_64 = parse.font_keys_64;
const external_fonts_key = parse.external_fonts_key;
const font_file_suffixes = parse.font_file_suffixes;
const planFontRegistryRepair = registry.planFontRegistryRepair;
const fontRegistryPatch = registry.fontRegistryPatch;
const writeUtf16RegPatch = registry.writeUtf16RegPatch;
const prefixTempDir = registry.prefixTempDir;
const defsFor = verb.defsFor;
const VerbDef = verb.VerbDef;

pub fn repairFontRegistrations(t: *task_mod.Task, rc: *const RunCtx) [][]const u8 {
    return repairInner(t, rc) catch |e| {
        t.logLineFmt("   Could not check font registrations: {s}", .{@errorName(e)});
        log.warn("font-registration repair on {s} failed: {s}", .{ rc.prefix_path, @errorName(e) });
        return &.{};
    };
}


pub fn repairInner(t: *task_mod.Task, rc: *const RunCtx) ![][]const u8 {
    const alloc = t.alloc;
    const io = t.io;
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks_mod.prefixWinePath(rc, &wbuf) orelse return &.{};
    // own = wine.resolve().parent.parent — the Wine build's root
    const wine_root = std.fs.path.dirname(std.fs.path.dirname(wine_bin) orelse "") orelse "";

    var r0: std.ArrayList(Pair) = .empty;
    var r1: std.ArrayList(Pair) = .empty;
    var rx: std.ArrayList(Pair) = .empty;
    defer for ([_]*std.ArrayList(Pair){ &r0, &r1, &rx }) |l| l.deinit(alloc);
    // `wine reg query` keys carry the hive prefix; the reg files' section
    // headers do not — strip it before matching.
    try reg_mod.listValues(alloc, io, rc.prefix_path, "HKLM", font_keys_64[0]["HKLM\\".len..], &r0);
    try reg_mod.listValues(alloc, io, rc.prefix_path, "HKLM", font_keys_64[1]["HKLM\\".len..], &r1);
    try reg_mod.listValues(alloc, io, rc.prefix_path, "HKCU", external_fonts_key["HKCU\\".len..], &rx);

    var fbuf: [std.fs.max_path_bytes]u8 = undefined;
    const fonts_dir = std.fmt.bufPrint(&fbuf, "{s}/drive_c/windows/Fonts", .{rc.prefix_path}) catch return &.{};

    const plan = try planFontRegistryRepair(alloc, io, fonts_dir, .{ r0.items, r1.items }, rx.items, wine_root);
    if (plan.add.len == 0 and plan.remove.len == 0) return &.{};

    const temp_root = try prefixTempDir(alloc, io, rc.prefix_path);
    const patch_path = try std.fmt.allocPrint(alloc, "{s}/font-registrations.reg", .{temp_root});
    const patch_text = try fontRegistryPatch(alloc, plan.add, plan.remove);
    try writeUtf16RegPatch(alloc, io, patch_path, patch_text);
    Io.Dir.copyFileAbsolute(patch_path, "/tmp/aol-font-registrations.reg", io, .{}) catch {};

    defer Io.Dir.cwd().deleteFile(io, patch_path) catch {};

    var env = try provision.baseEnv(alloc, rc);
    defer env.deinit();
    try env.put("WINEDEBUG", "-all");
    var wb2: [std.fs.max_path_bytes]u8 = undefined;
    const wine_local = winetricks_mod.prefixWinePath(rc, &wb2) orelse wine_bin;
    const argv = [_][]const u8{ wine_local, "regedit", "/S", "C:\\windows\\temp\\font-registrations.reg" };
    t.runCommandEnv(&argv, .{ .raw = .fromSeconds(120), .clock = .awake }, &env, null) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   Could not update font registrations (regedit failed: {s})", .{@errorName(err)});
        log.warn("font-registration repair on {s}: regedit failed ({s})", .{ rc.prefix_path, @errorName(err) });
        return &.{};
    };

    var notes: std.ArrayList([]const u8) = .empty;
    for (plan.add) |a| {
        try notes.append(alloc, try std.fmt.allocPrint(alloc, "registered {s} ({s})", .{ a.name, a.file }));
    }
    for (plan.remove) |r| {
        for (r.names) |nm| {
            try notes.append(alloc, try std.fmt.allocPrint(alloc, "removed {s} -- it pointed into another Wine's font folder", .{nm}));
        }
    }
    return notes.toOwnedSlice(alloc);
}


pub fn repairStepFn(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc: *const RunCtx = @ptrCast(@alignCast(t.run_ctx.?));
    const notes = repairFontRegistrations(t, rc);
    if (notes.len > 0) {
        t.logLineFmt("   Font registrations repaired ({d} change(s)):", .{notes.len});
        for (notes, 0..) |n, i| {
            if (i >= 40) break; // the Python logs at most 40 notes
            t.logLineFmt("   {s}", .{n});
        }
    } else {
        t.logLine("   Font registrations checked: nothing to repair");
    }
}


pub fn verbsLogged(alloc: std.mem.Allocator, io: Io, rc: *const RunCtx, def: *const VerbDef) bool {
    const path = std.fmt.allocPrint(alloc, "{s}/winetricks.log", .{rc.prefix_path}) catch return false;
    const text = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1024 * 1024)) catch return false;
    var found: usize = 0;
    for (def.log_lines) |l| {
        if (std.mem.indexOf(u8, text, l) != null) found += 1;
    }
    return found == def.log_lines.len;
}

