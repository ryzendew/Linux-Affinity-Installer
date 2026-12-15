//! Staged-installer marker record for update and custom installs.

const std = @import("std");
const Io = std.Io;
const task_mod = @import("../../core/task.zig");
const paths_mod = @import("paths.zig");
const affinity = @import("../affinity.zig");
const RunCtx = @import("../../wine/provision.zig").RunCtx;

const updaterMarkerPath = paths_mod.updaterMarkerPath;
const sanitizeFilename = paths_mod.sanitizeFilename;
const installerPath = paths_mod.installerPath;

pub const StagedInstaller = struct {
    copy: []const u8,
    app_code: []const u8, // "Affinity" / "Photo" / "Designer" / "Publisher" / "-"
    display_name: []const u8,
};
pub fn stageInstaller(t: *task_mod.Task, rc: *const RunCtx, source: []const u8, app_code: []const u8, display_name: []const u8) ![]const u8 {
    const io = t.io;
    // a stale copy from an earlier attempt must not survive this one
    var mbuf: [std.fs.max_path_bytes]u8 = undefined;
    if (updaterMarkerPath(rc, &mbuf)) |marker| {
        if (Io.Dir.cwd().readFileAlloc(io, marker, t.alloc, .limited(std.fs.max_path_bytes))) |old| {
            defer t.alloc.free(old);
            const old_copy = std.mem.trim(u8, std.mem.sliceTo(old, '\n'), " \r\t");
            if (old_copy.len > 0 and !std.mem.eql(u8, old_copy, source)) Io.Dir.cwd().deleteFile(io, old_copy) catch {};
        } else |_| {}
    }

    var bbuf: [std.fs.max_path_bytes]u8 = undefined;
    const base = std.fs.path.basename(source);
    const sanitized = try sanitizeFilename(t.alloc, base);
    if (sanitized.len >= bbuf.len) return error.NameTooLong;
    const copy = std.fmt.bufPrint(&bbuf, "{s}/{s}", .{ rc.prefix_path, sanitized }) catch return error.NameTooLong;
    if (!std.mem.eql(u8, source, copy)) try Io.Dir.copyFileAbsolute(source, copy, io, .{});
    t.logLineFmt("   installer copied to the Wine prefix: {s} (WINEPREFIX={s})", .{ copy, rc.prefix_path });
    try writeStagedInstaller(t, rc, .{ .copy = copy, .app_code = app_code, .display_name = display_name });
    return try t.alloc.dupe(u8, copy);
}


pub fn writeStagedInstaller(t: *task_mod.Task, rc: *const RunCtx, staged: StagedInstaller) !void {
    var mbuf: [std.fs.max_path_bytes]u8 = undefined;
    const marker = updaterMarkerPath(rc, &mbuf) orelse return error.NameTooLong;
    const f = try Io.Dir.cwd().createFile(t.io, marker, .{ .truncate = true });
    defer f.close(t.io);
    var wbuf: [256]u8 = undefined;
    var w = f.writer(t.io, &wbuf);
    try w.interface.print("{s}\n{s}\n{s}\n", .{ staged.copy, staged.app_code, staged.display_name });
    try w.interface.flush();
}


pub fn readStagedInstaller(t: *task_mod.Task, rc: *const RunCtx) ?StagedInstaller {
    var mbuf: [std.fs.max_path_bytes]u8 = undefined;
    const marker = updaterMarkerPath(rc, &mbuf) orelse return null;
    const raw = Io.Dir.cwd().readFileAlloc(t.io, marker, t.alloc, .limited(std.fs.max_path_bytes)) catch return null;
    var it = std.mem.splitScalar(u8, raw, '\n');
    const copy = std.mem.trim(u8, it.next() orelse return null, " \r\t");
    if (copy.len == 0) return null;
    const app_code = std.mem.trim(u8, it.next() orelse "-", " \r\t");
    const display = std.mem.trim(u8, it.next() orelse "Application", " \r\t");
    return .{
        .copy = copy,
        .app_code = if (app_code.len > 0) app_code else "-",
        .display_name = if (display.len > 0) display else "Application",
    };
}


