//! The base environment Affinity is started with (`affinity_launch_base_env`
//! from AffinityLinuxInstaller.py). Shared by launching Affinity and by the
//! manual Paste Sign-in URL callback hand-off.
//!
//! Never winetricks' environment for starting Affinity: its `mscoree=` and
//! `mshtml=` overrides keep .NET from loading, so a second Affinity started
//! with them exits (code 53) before it can hand a sign-in link to the one
//! already running (discussion #243).

const std = @import("std");
const Io = std.Io;
const task_mod = @import("../core/task.zig");
const provision = @import("../wine/provision.zig");

const RunCtx = provision.RunCtx;
const Task = task_mod.Task;

/// Build the launch environment: prefix Wine on PATH, WINE/WINEPREFIX/
/// WINEDEBUG/WINESERVER/DISPLAY/XAUTHORITY, and `WINEDLLOVERRIDES` with the
/// vkd3d-proton pair plus `mscms=n,b` when the local color shim is present.
/// `mscms_opt` overrides the app-dir `mscms.dll` check (for example after the
/// launcher just synced the shim).
pub fn affinityLaunchBaseEnv(
    t: *Task,
    rc: *const RunCtx,
    app_dir: []const u8,
    wine_bin: []const u8,
    mscms_opt: ?bool,
) !std.process.Environ.Map {
    const alloc = t.alloc;
    var env = try provision.baseEnv(alloc, rc);
    errdefer env.deinit();

    // Prefix Wine binaries first on PATH (same as Python's get_wine_dir).
    if (std.fs.path.dirname(wine_bin)) |bin_dir| {
        if (bin_dir.len > 0) {
            const base_path = env.get("PATH") orelse "";
            try env.put("PATH", try std.fmt.allocPrint(alloc, "{s}:{s}", .{ bin_dir, base_path }));
        }
    }
    try env.put("WINE", wine_bin);
    try env.put("WINELOADER", wine_bin);
    try env.put("WINEPREFIX", rc.prefix_path);
    try env.put("WINEDEBUG", "-all,fixme-all");
    if (env.get("DISPLAY") == null) try env.put("DISPLAY", ":0");
    if (env.get("XAUTHORITY")) |xa| {
        if (xa.len > 0) try env.put("XAUTHORITY", xa);
    }

    var mscms = mscms_opt;
    if (mscms == null) {
        const shim = try std.fmt.allocPrint(alloc, "{s}/mscms.dll", .{app_dir});
        mscms = if (Io.Dir.cwd().statFile(t.io, shim, .{})) |_| true else |_| false;
    }
    var overrides: std.ArrayList(u8) = .empty;
    try overrides.appendSlice(alloc, "d3d12=n,b;d3d12core=n,b");
    if (mscms == true) try overrides.appendSlice(alloc, ";mscms=n,b");
    try env.put("WINEDLLOVERRIDES", overrides.items);

    if (std.fs.path.dirname(wine_bin)) |bin_dir| {
        const ws = try std.fmt.allocPrint(alloc, "{s}/wineserver", .{bin_dir});
        if (Io.Dir.cwd().statFile(t.io, ws, .{})) |_| {
            try env.put("WINESERVER", ws);
        } else |_| {}
    }
    return env;
}

const testing = std.testing;

test "affinityLaunchBaseEnv matches the installer launch environment" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = "/tmp/aol-launch-env-test";
    const io = testing.io;
    Io.Dir.cwd().deleteTree(io, root) catch {};
    try Io.Dir.cwd().createDirPath(io, root ++ "/pfx/ElementalWarriorWine/bin");
    try Io.Dir.cwd().createDirPath(io, root ++ "/app");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = root ++ "/pfx/ElementalWarriorWine/bin/wine", .data = "#!/bin/sh\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = root ++ "/pfx/ElementalWarriorWine/bin/wineserver", .data = "#!/bin/sh\n" });
    defer Io.Dir.cwd().deleteTree(io, root) catch {};

    const env_entries = [_][*:0]const u8{
        "WINEDLLOVERRIDES=mscoree=;mshtml=",
        "PATH=/usr/bin:/bin",
        "DISPLAY=:7",
    };
    const rc = RunCtx{ .prefix_path = root ++ "/pfx", .home = root, .environ_entries = &env_entries };
    const t = try Task.init(a, io, "test", &.{});
    var env = try affinityLaunchBaseEnv(t, &rc, root ++ "/app", root ++ "/pfx/ElementalWarriorWine/bin/wine", null);
    defer env.deinit();
    const overrides = env.get("WINEDLLOVERRIDES").?;
    try testing.expect(std.mem.indexOf(u8, overrides, "mscoree=") == null);
    try testing.expect(std.mem.indexOf(u8, overrides, "mshtml=") == null);
    try testing.expect(std.mem.indexOf(u8, overrides, "d3d12=n,b") != null);
    try testing.expect(std.mem.indexOf(u8, overrides, "d3d12core=n,b") != null);
    try testing.expect(std.mem.indexOf(u8, overrides, "mscms=n,b") == null);
    try testing.expectEqualStrings(root ++ "/pfx", env.get("WINEPREFIX").?);
    try testing.expectEqualStrings(root ++ "/pfx/ElementalWarriorWine/bin/wine", env.get("WINE").?);
    try testing.expectEqualStrings(root ++ "/pfx/ElementalWarriorWine/bin/wineserver", env.get("WINESERVER").?);
    try testing.expectEqualStrings(":7", env.get("DISPLAY").?);
    try testing.expect(std.mem.startsWith(u8, env.get("PATH").?, root ++ "/pfx/ElementalWarriorWine/bin:"));

    // The local mscms shim is kept in the hand-off environment.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = root ++ "/app/mscms.dll", .data = "" });
    var env2 = try affinityLaunchBaseEnv(t, &rc, root ++ "/app", root ++ "/pfx/ElementalWarriorWine/bin/wine", null);
    defer env2.deinit();
    try testing.expect(std.mem.indexOf(u8, env2.get("WINEDLLOVERRIDES").?, "mscms=n,b") != null);
}
