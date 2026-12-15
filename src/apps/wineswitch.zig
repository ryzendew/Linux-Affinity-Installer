//! Switching a prefix's Wine build to another pinned version without
//! reconfiguring the prefix (`_setup_wine_switch` + `_apply_wine_version_fixes`).
//!
//! Keeps `<prefix>/Wine-Switch/<id>` as a cache; copies the chosen build into
//! `<prefix>/<ElementalWarrior-wine-…>` when it is not already there, then
//! repoints the stable `ElementalWarriorWine` symlink and re-applies the
//! per-version fixes (OpenCL guard, renderer).

const std = @import("std");
const Io = std.Io;
const task_mod = @import("../core/task.zig");
const provision = @import("../wine/provision.zig");
const winetricks = @import("../wine/winetricks.zig");
const gpucfg = @import("gpucfg.zig");
const log = @import("../core/applog.zig");
const winmeta = @import("winmeta.zig");
const desktop = @import("desktop.zig");
const fonts_mod = @import("fonts.zig");

const RunCtx = provision.RunCtx;
const Task = task_mod.Task;

fn rcOf(t: *const Task) *const RunCtx {
    return @ptrCast(@alignCast(t.run_ctx.?));
}

fn versionOf(rc: *const RunCtx) !*const provision.Version {
    return provision.byId(rc.wine_version) orelse error.UnknownWineVersion;
}

fn cacheDir(alloc: std.mem.Allocator, rc: *const RunCtx) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}/Wine-Switch", .{rc.prefix_path});
}

fn ensureCachedStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const v = try versionOf(rc);
    t.logLineFmt("   switching to {s}", .{v.display_name});
    const target = try std.fmt.allocPrint(t.alloc, "{s}/{s}", .{ rc.prefix_path, v.dir_prefix });
    const target_wine = try std.fmt.allocPrint(t.alloc, "{s}/bin/wine", .{target});
    if (Io.Dir.cwd().statFile(t.io, target_wine, .{})) |_| {
        t.logLineFmt("   {s} is already in the prefix", .{v.id});
        return;
    } else |_| {}
    const cache = try cacheDir(t.alloc, rc);
    try provision.cacheWineVersion(t, cache, v);
    const cached_dir = try std.fmt.allocPrint(t.alloc, "{s}/{s}", .{ cache, v.id });
    const argv = [_][]const u8{ "cp", "-a", cached_dir, target };
    t.runCommand(&argv, .{ .raw = .fromSeconds(300), .clock = .awake }) catch return error.Failed;
    t.logLineFmt("   copied Wine {s} from the cache", .{v.id});
}

fn stopProcessesStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse "wine";
    var env = try winetricks.buildEnvMap(t.alloc, rc, if (wine_bin.len > 0) wine_bin else null);
    defer env.deinit();
    winetricks.stopPrefixWine(t, &env);
}

fn pointPrefixStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const v = try versionOf(rc);
    const target = try std.fmt.allocPrint(t.alloc, "{s}/{s}", .{ rc.prefix_path, v.dir_prefix });
    const target_wine = try std.fmt.allocPrint(t.alloc, "{s}/bin/wine", .{target});
    if (Io.Dir.cwd().statFile(t.io, target_wine, .{})) |_| {} else |_| {
        t.logLineFmt("   {s} is not present in the prefix", .{v.dir_prefix});
        return error.Failed;
    }
    const link_path = try std.fmt.allocPrint(t.alloc, "{s}/{s}", .{ rc.prefix_path, v.symlink_name });
    if (Io.Dir.cwd().statFile(t.io, link_path, .{})) |st| {
        if (st.kind == .sym_link) {
            Io.Dir.cwd().deleteFile(t.io, link_path) catch {};
        } else {
            Io.Dir.cwd().deleteTree(t.io, link_path) catch {};
        }
    } else |_| {}
    try Io.Dir.cwd().symLink(t.io, v.dir_prefix, link_path, .{ .is_directory = true });
    t.logLineFmt("   {s} → {s}", .{ v.symlink_name, v.dir_prefix });
    // verify the binary runs
    const argv = [_][]const u8{ target_wine, "--version" };
    try t.runCommand(&argv, .{ .raw = .fromSeconds(30), .clock = .awake });
}

fn applyFixesStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    // OpenCL guard for the switched build (removes stale overrides on fixed
    // builds, adds them on the deadlocking ones).
    _ = gpucfg.disableOpenclIfNeeded(t, rc);
    winetricks.ensureVulkanRenderer(t, rc) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: renderer check failed ({s})", .{@errorName(err)});
    };
    // The fixes a new install applies for this Wine version (`_apply_wine_version_fixes`):
    // combined WinMetadata where the build reads it, then facades + file-manager
    // handler when the Unified app is present, and the font registrations last.
    if (winmeta.wineResolvesWinrtNamespaces(t.alloc, t.io, rc)) {
        winmeta.installCombinedWinMetadata(t, rc) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: WinMetadata setup failed ({s})", .{@errorName(err)});
        };
    }
    var ebuf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = std.fmt.bufPrint(&ebuf, "{s}/drive_c/Program Files/Affinity/Affinity/Affinity.exe", .{rc.prefix_path}) catch "";
    const has_v3 = exe.len > 0 and (if (Io.Dir.cwd().statFile(t.io, exe, .{})) |_| true else |_| false);
    if (has_v3) {
        winmeta.steps.winrt_facades.run.?(t, null) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: WinRT facades skipped ({s})", .{@errorName(err)});
        };
        desktop.installFileManagerHandler(t, rc) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: file-manager handler skipped ({s})", .{@errorName(err)});
        };
    }
    _ = fonts_mod.repairFontRegistrations(t, rc);
    log.info("prefix {s}: switched Wine to {s}", .{ rc.prefix_path, rc.wine_version });
    t.logLineFmt("   fixes for Wine {s} applied", .{rc.wine_version});
}

pub const steps = struct {
    pub const ensure_cached = task_mod.Step{
        .name = "Ensure the chosen build is cached",
        .kind = .real,
        .expected_s = 120,
        .run = &ensureCachedStep,
    };
    pub const stop_processes = task_mod.Step{
        .name = "Stop the prefix's Wine processes",
        .kind = .real,
        .expected_s = 15,
        .run = &stopProcessesStep,
    };
    pub const point_prefix = task_mod.Step{
        .name = "Point the prefix at the new build",
        .kind = .real,
        .expected_s = 30,
        .run = &pointPrefixStep,
    };
    pub const apply_fixes = task_mod.Step{
        .name = "Apply per-version fixes",
        .kind = .real,
        .expected_s = 30,
        .run = &applyFixesStep,
    };
};
