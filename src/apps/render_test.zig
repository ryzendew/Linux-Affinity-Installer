//! Tests split out from src/apps/render.zig.

const std = @import("std");
const testing = std.testing;
const mod = @import("render.zig");
const syncIntoAppDir = mod.syncIntoAppDir;
const dxvk_system_dlls = mod.dxvk_system_dlls;
const dxvk_reg_dlls = mod.dxvk_reg_dlls;
const d3d12_dlls = mod.d3d12_dlls;
const vkd3d_file_name = mod.vkd3d_file_name;
const vkd3d_url = mod.vkd3d_url;

const task_mod = @import("../core/task.zig");
const provision = @import("../wine/provision.zig");
const winetricks = @import("../wine/winetricks.zig");
const reg = @import("../wine/reg.zig");
const fetch = @import("../net/fetch.zig");
const pins = @import("../platform/pins.zig");
const gpucfg = @import("gpucfg.zig");
const fonts = @import("fonts.zig");
const log = @import("../core/applog.zig");
const vkd3d_version = mod.vkd3d_version;
const rcOf = mod.rcOf;
const hasNvidiaGpu = mod.hasNvidiaGpu;
const installedVkd3dVersion = mod.installedVkd3dVersion;
const userRegOverride = mod.userRegOverride;
const applyD3d12Overrides = mod.applyD3d12Overrides;
const removeDxvkAll = mod.removeDxvkAll;
const installDxvkDlls = mod.installDxvkDlls;
const steps = mod.steps;
const configureOpenclForApp = mod.configureOpenclForApp;
const appDirForCode = mod.appDirForCode;
const RunCtx = provision.RunCtx;
const Task = task_mod.Task;
const Io = std.Io;



test "vkd3d version and URL match the pin table" {
    try testing.expectEqualStrings("3.1", vkd3d_version);
    try testing.expect(std.mem.indexOf(u8, vkd3d_url, "vkd3d-proton-3.1.tar.zst") != null);
}

test "dxvk dll name lists" {
    try testing.expectEqual(dxvk_reg_dlls.len, 7);
    try testing.expectEqual(dxvk_system_dlls.len, 5);
    // system32 names are the "dll" + ".dll" of the reg names' subset
    for ([_][]const u8{ "d3d8", "d3d9", "d3d10core", "d3d11", "dxgi" }) |base| {
        const ext = std.fmt.allocPrint(testing.allocator, "{s}.dll", .{base}) catch unreachable;
        defer testing.allocator.free(ext);
        var found = false;
        for (dxvk_system_dlls) |d| if (std.mem.eql(u8, d, ext)) {
            found = true;
        };
        try testing.expect(found);
    }
}

test "syncIntoAppDir copies the d3d12 pair from the Wine lib dir" {
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = "/tmp/aol-render-sync-test";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const lib = dir ++ "/ElementalWarriorWine/lib/wine/vkd3d-proton/x86_64-windows";
    const app = dir ++ "/drive_c/Program Files/Affinity/Affinity";
    try std.Io.Dir.cwd().createDirPath(io, lib);
    try std.Io.Dir.cwd().createDirPath(io, app);
    for (d3d12_dlls) |dll| {
        const p = try std.fmt.allocPrint(a, "{s}/{s}", .{ lib, dll });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = "fake-d3d12" });
    }
    // testing.allocator poisons freed memory, so a dangling source path in
    // syncIntoAppDir fails here instead of crashing the live task
    const t = try Task.init(testing.allocator, io, "render-sync", &.{});
    defer t.deinit();
    const rc = RunCtx{ .prefix_path = dir, .home = dir };
    try testing.expectEqual(@as(usize, 2), syncIntoAppDir(t, &rc, "Affinity", "Affinity"));
    for (d3d12_dlls) |dll| {
        const p = try std.fmt.allocPrint(a, "{s}/{s}", .{ app, dll });
        const text = try std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(64));
        try testing.expectEqualStrings("fake-d3d12", text);
    }
    // a second sync sees matching sizes and copies nothing
    try testing.expectEqual(@as(usize, 0), syncIntoAppDir(t, &rc, "Affinity", "Affinity"));
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
}
