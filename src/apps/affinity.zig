//! The Affinity installer download (§2.10 `download_affinity_installer`).
//! Pulled from Affinity Studio to ~/Downloads, progress in the log. Unlike
//! the Wine tarballs this one has no SHA pin — it is a rolling URL the
//! publisher updates in place — so there is nothing to verify against and
//! the plans honestly show a single download step.

const std = @import("std");
const Io = std.Io;
const task_mod = @import("../core/task.zig");
const fetch = @import("../net/fetch.zig");
const provision = @import("../wine/provision.zig");

pub const installer_url = "https://downloads.affinity.studio/Affinity%20x64.exe";
pub const installer_name = "Affinity-x64.exe";

fn downloadInstaller(t: *task_mod.Task) !void {
    const rc: *const provision.RunCtx = @ptrCast(@alignCast(t.run_ctx.?));
    if (rc.home.len == 0 or std.mem.eql(u8, rc.home, "~")) return error.NoHome;

    var dbuf: [std.fs.max_path_bytes]u8 = undefined;
    const downloads = std.fmt.bufPrint(&dbuf, "{s}/Downloads", .{rc.home}) catch return error.NameTooLong;
    const raw_chosen = std.mem.trim(u8, rc.dialog_file, " \t\r\n");
    const chosen_path: ?[]const u8 = if (raw_chosen.len > 0) blk: {
        const home = if (rc.home.len > 0) rc.home else "";
        const expanded = @import("../platform/paths.zig").expandUserPath(t.alloc, raw_chosen, home) orelse break :blk null;
        break :blk expanded;
    } else null;
    const dest: []const u8 = if (chosen_path) |p| p else blk: {
        Io.Dir.cwd().createDirPath(t.io, downloads) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => {
                t.logLineFmt("   could not create {s}: {s}", .{ downloads, @errorName(err) });
                return error.Failed;
            },
        };
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        break :blk std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ downloads, installer_name }) catch return error.NameTooLong;
    };
    if (std.fs.path.dirname(dest)) |dir| {
        Io.Dir.cwd().createDirPath(t.io, dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => {
                t.logLineFmt("   could not create {s}: {s}", .{ dir, @errorName(err) });
                return error.Failed;
            },
        };
    }
    t.logLineFmt("   {s} ← {s}", .{ std.fs.path.basename(dest), installer_url });
    t.logLineFmt("   saving to {s}", .{dest});

    var watch = fetch.MilestoneWatch{ .t = t };
    try fetch.download(t.alloc, t.io, installer_url, dest, &t.cancel_flag, .{
        .ctx = &watch,
        .onBytes = &fetch.MilestoneWatch.onBytes,
    });
    t.logLineFmt("   installer saved to {s}", .{dest});
}

fn downloadStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    try downloadInstaller(t);
}

pub const steps = struct {
    /// The "Download" action's own plan row.
    pub const download_installer = task_mod.Step{
        .name = "Download from Affinity Studio",
        .kind = .real,
        .expected_s = 400,
        .run = &downloadStep,
    };
    /// One-click's row.
    pub const download_affinity = task_mod.Step{
        .name = "Download Affinity",
        .kind = .real,
        .expected_s = 400,
        .run = &downloadStep,
    };
};

test "installer constants" {
    try std.testing.expect(std.mem.startsWith(u8, installer_url, "https://downloads.affinity.studio/"));
    try std.testing.expect(std.mem.endsWith(u8, installer_name, ".exe"));
}
