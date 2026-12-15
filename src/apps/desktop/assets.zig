//! Desktop integration assets: icons, launch environment, checkout asset lookup.

const std = @import("std");
const task_mod = @import("../../core/task.zig");
const provision = @import("../../wine/provision.zig");
const paths = @import("../../platform/paths.zig");
const fetch = @import("../../net/fetch.zig");
const pins = @import("../../platform/pins.zig");
const gpucfg = @import("../gpucfg.zig");
const Io = std.Io;
const RunCtx = provision.RunCtx;
const Task = task_mod.Task;

pub const checkout_hint =
    \\The checkout and this binary are out of step: rebuild, or install from
    \\a checkout of this repository so the assets beside it are current.
;

pub const app_icon_urls = [_]struct { url: []const u8, file: []const u8 }{
    .{ .url = "https://github.com/user-attachments/assets/c7b70ee5-58e3-46c6-b385-7c3d02749664", .file = "AffinityPhoto.svg" },
    .{ .url = "https://github.com/user-attachments/assets/8ea7f748-c455-4ee8-9a94-775de40dbbf3", .file = "AffinityDesigner.svg" },
    .{ .url = "https://github.com/user-attachments/assets/96ae06f8-470b-451f-ba29-835324b5b552", .file = "AffinityPublisher.svg" },
    .{ .url = "https://raw.githubusercontent.com/seapear/AffinityOnLinux/main/Assets/Icons/Affinity-Canva.svg", .file = "Affinity.svg" },
};

const EnvVar = gpucfg.EnvVar;

pub fn lowerShort(info: *const AppInfo) []const u8 {
    return info.short; // display-only; comment phrasing uses the short name as-is
}


pub fn rcOf(t: *Task) *const RunCtx {
    return @ptrCast(@alignCast(t.run_ctx.?));
}


pub fn homeDir(t: *Task, rc: *const RunCtx) []const u8 {
    if (rc.home.len > 0) return rc.home;
    return paths.envValue(t.alloc, rc.environ_entries, "HOME") orelse "";
}



fn hasAssetMarkers(t: *Task, dir: []const u8) bool {
    for ([_][]const u8{ "mime", "icons", "AffinityHandler" }) |marker| {
        const p = std.fmt.allocPrint(t.alloc, "{s}/{s}", .{ dir, marker }) catch return false;
        _ = Io.Dir.cwd().statFile(t.io, p, .{}) catch return false;
    }
    return true;
}

pub fn checkoutRoot(t: *Task) ?[]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.process.executablePath(t.io, &buf) catch return null;
    const exe = buf[0..n];
    const alloc = t.alloc;
    const exe_dir = std.fs.path.dirname(exe) orelse return null;
    // Walk up from the executable: a dev checkout is <root>/zig-out/bin/aol;
    // a release tarball is <pkg>/bin/aol with asset symlinks at <pkg>; an
    // AppDir/system install has them under <prefix>/share/aol.
    var dir: ?[]const u8 = exe_dir;
    var depth: usize = 0;
    while (dir) |d| : (depth += 1) {
        if (depth > 6) break;
        if (hasAssetMarkers(t, d)) return alloc.dupe(u8, d) catch null;
        const shared = std.fmt.allocPrint(alloc, "{s}/share/aol", .{d}) catch null;
        if (shared) |sd| {
            if (hasAssetMarkers(t, sd)) return sd;
        }
        dir = std.fs.path.dirname(d);
    }
    return null;
}


pub fn fetchAsset(t: *Task, rel: []const u8, dest: []const u8, pin: ?*const pins.Pin) !void {
    const alloc = t.alloc;
    const io = t.io;
    if (checkoutRoot(t)) |root| {
        const src = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, rel });
        if (Io.Dir.cwd().statFile(io, src, .{})) |_| {
            if (pin) |p| fetch.verifyAgainstPin(t, p, src) catch {
                t.logLineFmt("   {s}\n   (checkout copy {s} refused)", .{ checkout_hint, src });
                return error.Failed;
            };
            try Io.Dir.copyFileAbsolute(src, dest, io, .{});
            return;
        } else |_| {}
    }
    // Python source_repo() / source_branch() / source_raw_url(): honour
    // AFFINITY_MANAGER_REPO and AFFINITY_MANAGER_BRANCH when set.
    const envs: []const [*:0]const u8 = if (t.run_ctx) |c| blk: {
        const rc: *const RunCtx = @ptrCast(@alignCast(c));
        break :blk rc.environ_entries;
    } else &.{};
    var repo: []const u8 = "https://github.com/jfacemyer/Linux-Affinity-Manager";
    if (paths.envValue(alloc, envs, "AFFINITY_MANAGER_REPO")) |v| {
        const trimmed = std.mem.trim(u8, v, " \t\r\n");
        if (trimmed.len > 0) repo = std.mem.trimEnd(u8, trimmed, "/");
    }
    var branch: []const u8 = "main";
    if (paths.envValue(alloc, envs, "AFFINITY_MANAGER_BRANCH")) |v| {
        const trimmed = std.mem.trim(u8, v, " \t\r\n");
        if (trimmed.len > 0) branch = trimmed;
    }
    const url = if (std.mem.startsWith(u8, repo, "https://github.com/"))
        try std.fmt.allocPrint(alloc, "{s}/raw/{s}/{s}", .{ repo, branch, rel })
    else
        try std.fmt.allocPrint(alloc, "{s}/raw/branch/{s}/{s}", .{ repo, branch, rel });
    const part = try std.fmt.allocPrint(alloc, "{s}.part", .{dest});
    defer Io.Dir.cwd().deleteFile(io, part) catch {};
    try fetch.download(alloc, io, url, part, &t.cancel_flag, .{ .ctx = @ptrCast(t), .onBytes = &fetchProgress });
    if (pin) |p| {
        fetch.verifyAgainstPin(t, p, part) catch {
            t.logLine("   REFUSED: downloaded asset does not match its pinned SHA-256");
            return error.Failed;
        };
    }
    Io.Dir.cwd().rename(part, Io.Dir.cwd(), dest, io) catch return error.Failed;
}


pub fn fetchProgress(opaque_ctx: ?*anyopaque, done: u64, total_opt: ?u64) void {
    const t: *Task = @ptrCast(@alignCast(opaque_ctx.?));
    if (total_opt) |total| if (total > 0) t.stepProgress(@as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(total)));
}


pub fn installAppIcons(t: *Task, rc: *const RunCtx) !void {
    if (!rc.write_host_entries) return;
    const alloc = t.alloc;
    const io = t.io;
    const home = homeDir(t, rc);
    if (home.len == 0) {
        t.logLine("   no HOME in the environment — icons skipped");
        return;
    }
    const icons_dir = try std.fmt.allocPrint(alloc, "{s}/.local/share/icons", .{home});
    try Io.Dir.cwd().createDirPath(io, icons_dir);
    for (app_icon_urls) |ic| {
        const dest = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ icons_dir, ic.file });
        if (Io.Dir.cwd().statFile(io, dest, .{})) |_| continue else |_| {}
        t.logLineFmt("   downloading the {s} icon…", .{ic.file});
        fetch.download(alloc, io, ic.url, dest, &t.cancel_flag, .{ .ctx = @ptrCast(t), .onBytes = &fetchProgress }) catch |err| {
            t.logLineFmt("   warning: {s} icon could not be downloaded ({s})", .{ ic.file, @errorName(err) });
        };
    }
}



fn installIconsStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    installAppIcons(t, rcOf(t)) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: application icons skipped ({s})", .{@errorName(err)});
    };
}

pub const install_icons = task_mod.Step{
    .name = "Download application icons",
    .kind = .real,
    .expected_s = 30,
    .run = &installIconsStep,
};

pub fn vulkanRuntimeEnvVars(t: *Task, rc: *const RunCtx, out: *std.ArrayList(EnvVar)) !void {
    const alloc = t.alloc;
    try out.append(alloc, .{ .name = "DXVK_ASYNC", .value = "0" });
    try out.append(alloc, .{ .name = "DXVK_CONFIG", .value = "d3d9.deferSurfaceCreation = True; d3d9.shaderModel = 1" });
    try out.append(alloc, .{ .name = "DXVK_LOG_LEVEL", .value = "none" });
    try out.append(alloc, .{ .name = "VKD3D_DEBUG", .value = "none" });
    try out.append(alloc, .{ .name = "VKD3D_FEATURE_LEVEL", .value = "12_1" });
    try out.append(alloc, .{ .name = "VKD3D_SHADER_DEBUG", .value = "none" });
    try out.append(alloc, .{ .name = "VKD3D_SHADER_MODEL", .value = "6_5" });

    const session = paths.envValue(alloc, rc.environ_entries, "XDG_SESSION_TYPE") orelse "";
    const wayland = std.ascii.eqlIgnoreCase(session, "wayland");
    if (wayland) {
        try out.append(alloc, .{ .name = "VKD3D_DISABLE_EXTENSIONS", .value = "VK_KHR_present_id,VK_KHR_present_wait" });
        // legacy swapchain: the NVIDIA driver on Wayland needs it (§ comment)
        if (@import("../render.zig").hasNvidiaGpu(t)) {
            const gpu_id = gpucfg.selectedGpu(t, rc);
            if (std.mem.startsWith(u8, gpu_id, "nvidia_") or std.mem.eql(u8, gpu_id, "auto")) {
                try out.append(alloc, .{ .name = "VKD3D_CONFIG", .value = "swapchain_legacy" });
            }
        }
    } else {
        try out.append(alloc, .{ .name = "VKD3D_DISABLE_EXTENSIONS", .value = "VK_KHR_present_id" });
    }
}


pub fn rendererSetting(t: *Task, rc: *const RunCtx) ?[]const u8 {
    const v = @import("../../wine/reg.zig").readValue(t.alloc, t.io, rc.prefix_path, "HKCU", "Software\\Wine\\Direct3D", "renderer") orelse return null;
    return switch (v) {
        .str => |s| s,
        else => null,
    };
}


pub fn desktopLaunchEnvParts(t: *Task, rc: *const RunCtx, out: *std.ArrayList([]const u8)) !void {
    const alloc = t.alloc;
    var gpu_vars: std.ArrayList(EnvVar) = .empty;
    defer gpu_vars.deinit(alloc);
    try gpucfg.gpuEnvVars(alloc, &gpu_vars, gpucfg.selectedGpu(t, rc));
    for (gpu_vars.items) |v| try appendEnvAssignment(alloc, out, v.name, v.value);

    // Python get_renderer_setting defaults to vulkan when the value is
    // missing (a prefix that lost it after a wineserver stop), so the desktop
    // entry still carries the Vulkan runtime env.
    const is_vulkan = if (rendererSetting(t, rc)) |rs|
        std.ascii.eqlIgnoreCase(rs, "vulkan")
    else
        true;
    if (is_vulkan) {
        var vk_vars: std.ArrayList(EnvVar) = .empty;
        defer vk_vars.deinit(alloc);
        try vulkanRuntimeEnvVars(t, rc, &vk_vars);
        for (vk_vars.items) |v| try appendEnvAssignment(alloc, out, v.name, v.value);
        var dev_vars: std.ArrayList(EnvVar) = .empty;
        defer dev_vars.deinit(alloc);
        try gpucfg.vulkanDeviceSelectEnv(t, &dev_vars, gpucfg.selectedGpu(t, rc));
        for (dev_vars.items) |v| try appendEnvAssignment(alloc, out, v.name, v.value);
    }
}


pub fn appendEnvAssignment(alloc: std.mem.Allocator, out: *std.ArrayList([]const u8), name: []const u8, value: []const u8) !void {
    if (std.mem.indexOfAny(u8, value, " \t") != null) {
        try out.append(alloc, try std.fmt.allocPrint(alloc, "{s}=\"{s}\"", .{ name, value }));
    } else {
        try out.append(alloc, try std.fmt.allocPrint(alloc, "{s}={s}", .{ name, value }));
    }
}


pub fn appByShort(short: []const u8) ?*const AppInfo {
    for (&apps) |*a| if (std.mem.eql(u8, a.short, short)) return a;
    return null;
}


pub const AppInfo = struct {
    short: []const u8, // "Photo" / "Affinity" — also the WM class stem
    exe: []const u8, // inside the app dir
    dir_name: []const u8, // under drive_c/Program Files/Affinity
    icon: []const u8, // file name under ~/.local/share/icons
    /// The desktop file's base name ("" = "Affinity" — the suite entry).
    file_name: []const u8,
    /// MimeType= value used when the file-manager handler is installed.
    mime: []const u8,
};


pub const apps = [_]AppInfo{
    .{ .short = "Photo", .exe = "Photo.exe", .dir_name = "Photo 2", .icon = "AffinityPhoto.svg", .file_name = "AffinityPhoto.desktop", .mime = "application/afphoto;" },
    .{ .short = "Designer", .exe = "Designer.exe", .dir_name = "Designer 2", .icon = "AffinityDesigner.svg", .file_name = "AffinityDesigner.desktop", .mime = "application/afdesign;" },
    .{ .short = "Publisher", .exe = "Publisher.exe", .dir_name = "Publisher 2", .icon = "AffinityPublisher.svg", .file_name = "AffinityPublisher.desktop", .mime = "application/afpub;" },
    .{ .short = "Affinity", .exe = "Affinity.exe", .dir_name = "Affinity", .icon = "Affinity.svg", .file_name = "Affinity.desktop", .mime = "application/af;application/afphoto;application/afdesign;application/afpub;" },
};
