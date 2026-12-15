//! Launching an installed Affinity app with the installer's environment
//! (§ `launch_affinity_v3`, Phase 4 "Launch: per-app run action wiring").
//!
//! The launch is detached (setsid) like the Python's `Popen(...,
//! start_new_session=True)`: the task finishes as soon as the process is
//! started, the app keeps running after the window closes. The environment is
//! the same one the desktop entry carries — prefix Wine, renderer/gpu vars,
//! Vulkan runtime constants, DLL overrides — plus the per-app exe selection
//! and the AffinityHook.exe preference for the Unified app.

const std = @import("std");
const Io = std.Io;
const task_mod = @import("../core/task.zig");
const provision = @import("../wine/provision.zig");
const winetricks = @import("../wine/winetricks.zig");
const gpucfg = @import("gpucfg.zig");
const desktop = @import("desktop.zig");
const reg = @import("../wine/reg.zig");
const log = @import("../core/applog.zig");
const paths = @import("../platform/paths.zig");
const proc_mod = @import("../platform/proc.zig");
const manager_ctx = @import("../manager/ctx.zig");
const manager_liveness = @import("../manager/liveness.zig");

const RunCtx = provision.RunCtx;
const Task = task_mod.Task;

fn rcOf(t: *const Task) *const RunCtx {
    return @ptrCast(@alignCast(t.run_ctx.?));
}

/// The exe to launch for this run's app: the handler-agnostic app exe, or the
/// plugin hook for the Unified app when AffinityPluginLoader installed it.
fn chooseExe(t: *Task, rc: *const RunCtx) ?[]const u8 {
    const dir = if (std.mem.eql(u8, rc.app_code, "Add") or rc.app_code.len == 0)
        "Affinity"
    else if (std.mem.eql(u8, rc.app_code, "Photo"))
        "Photo 2"
    else if (std.mem.eql(u8, rc.app_code, "Designer"))
        "Designer 2"
    else if (std.mem.eql(u8, rc.app_code, "Publisher"))
        "Publisher 2"
    else
        return null;
    const base = std.fmt.allocPrint(t.alloc, "{s}/drive_c/Program Files/Affinity/{s}", .{ rc.prefix_path, dir }) catch return null;
    const exe = if (std.mem.eql(u8, rc.app_code, "Add") or rc.app_code.len == 0)
        "Affinity.exe"
    else if (std.mem.eql(u8, rc.app_code, "Photo"))
        "Photo.exe"
    else if (std.mem.eql(u8, rc.app_code, "Designer"))
        "Designer.exe"
    else
        "Publisher.exe";

    // Unified: prefer AffinityHook.exe when the plugin loader is present.
    if (std.mem.eql(u8, dir, "Affinity")) {
        const hook = std.fmt.allocPrint(t.alloc, "{s}/AffinityHook.exe", .{base}) catch return null;
        if (Io.Dir.cwd().statFile(t.io, hook, .{})) |_| {
            t.logLine("   AffinityPluginLoader detected — launching via AffinityHook.exe");
            return hook;
        } else |_| {}
    }
    const full = std.fmt.allocPrint(t.alloc, "{s}/{s}", .{ base, exe }) catch return null;
    if (Io.Dir.cwd().statFile(t.io, full, .{})) |_| return full else |_| {}
    return null;
}

fn setEnv(alloc: std.mem.Allocator, env: *std.process.Environ.Map, key: []const u8, value: []const u8) !void {
    try env.put(key, value);
    _ = alloc;
}


fn userFromEnv(t: *Task, rc: *const RunCtx) []const u8 {
    if (paths.envValue(t.alloc, rc.environ_entries, "USER")) |v| if (v.len > 0) return v;
    if (paths.envValue(t.alloc, rc.environ_entries, "LOGNAME")) |v| if (v.len > 0) return v;
    const home = if (rc.home.len > 0) rc.home else (paths.envValue(t.alloc, rc.environ_entries, "HOME") orelse "");
    const trimmed = std.mem.trimEnd(u8, home, "/");
    return std.fs.path.basename(trimmed);
}

fn quarantineCorruptProfile(t: *Task, rc: *const RunCtx) void {
    const user = userFromEnv(t, rc);
    if (user.len == 0) return;
    const dir = std.fmt.allocPrint(t.alloc, "{s}/drive_c/users/{s}/AppData/Roaming/Affinity/Affinity/3.0", .{ rc.prefix_path, user }) catch return;
    const log_path = std.fmt.allocPrint(t.alloc, "{s}/Log.txt", .{dir}) catch return;
    const content = Io.Dir.cwd().readFileAlloc(t.io, log_path, t.alloc, .limited(4 * 1024 * 1024)) catch return;
    if (std.mem.indexOf(u8, content, "JPEG XL: input does not have a valid signature") == null) return;
    t.logLine("   warning: Detected a previous Affinity v3 startup log with the JPEG XL corruption signature.");
    const parent = std.fs.path.dirname(dir) orelse return;
    const ts = std.Io.Timestamp.now(t.io, .real);
    const secs: u64 = @intCast(@max(0, @divTrunc(ts.nanoseconds, std.time.ns_per_s)));
    const backup = std.fmt.allocPrint(t.alloc, "{s}/3.0.backup-{d:0>10}", .{ parent, secs }) catch return;
    Io.Dir.cwd().rename(dir, Io.Dir.cwd(), backup, t.io) catch |err| {
        t.logLineFmt("   warning: Could not back up Affinity v3 user data: {s}", .{@errorName(err)});
        return;
    };
    Io.Dir.cwd().createDirPath(t.io, dir) catch {};
    t.logLineFmt("   Backing up Affinity v3 user data to {s}", .{backup});
    t.logLine("   Affinity v3 user data reset completed");
}

fn forceWineX11IfWayland(t: *Task, rc: *const RunCtx, env: *std.process.Environ.Map) void {
    const session = env.get("XDG_SESSION_TYPE") orelse "";
    if (!std.ascii.eqlIgnoreCase(session, "wayland")) return;
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse return;
    if (env.get("DISPLAY") == null) env.put("DISPLAY", ":0") catch {};
    t.logLine("   Wayland session detected; forcing Wine to use the X11 graphics driver.");
    const argv = [_][]const u8{
        wine_bin, "reg", "add", "HKCU\\Software\\Wine\\Drivers",
        "/v", "Graphics", "/t", "REG_SZ", "/d", "x11", "/f",
    };
    t.runCommandEnv(&argv, .{ .raw = .fromSeconds(120), .clock = .awake }, env, null) catch |err| {
        if (err == error.Cancelled) return;
        t.logLineFmt("   warning: Could not force Wine graphics driver to X11: {s}", .{@errorName(err)});
        return;
    };
    t.logLine("   Wine graphics driver forced to X11 for this prefix");
}

fn checkoutRootForShim(t: *Task) ?[]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.process.executablePath(t.io, &buf) catch return null;
    const exe_dir = std.fs.path.dirname(buf[0..n]) orelse return null;
    var dir: ?[]const u8 = exe_dir;
    var depth: usize = 0;
    while (dir) |d| : (depth += 1) {
        if (depth > 6) break;
        for ([_][]const u8{ "", "/share/aol" }) |suffix| {
            const root = if (suffix.len == 0)
                (t.alloc.dupe(u8, d) catch continue)
            else
                (std.fmt.allocPrint(t.alloc, "{s}{s}", .{ d, suffix }) catch continue);
            const src = std.fmt.allocPrint(t.alloc, "{s}/mscms_shim.c", .{root}) catch continue;
            if (Io.Dir.cwd().statFile(t.io, src, .{})) |_| return root else |_| {}
        }
        dir = std.fs.path.dirname(d);
    }
    return null;
}

fn buildLocalMscmsShim(t: *Task, rc: *const RunCtx) ?[]const u8 {
    const alloc = t.alloc;
    const build_dir = std.fmt.allocPrint(alloc, "{s}/wine_shims", .{rc.prefix_path}) catch return null;
    const output = std.fmt.allocPrint(alloc, "{s}/mscms.dll", .{build_dir}) catch return null;
    const root = checkoutRootForShim(t) orelse return null;
    const source = std.fmt.allocPrint(alloc, "{s}/mscms_shim.c", .{root}) catch return null;
    if (Io.Dir.cwd().statFile(t.io, output, .{})) |ost| {
        if (Io.Dir.cwd().statFile(t.io, source, .{})) |sst| {
            if (ost.mtime.nanoseconds >= sst.mtime.nanoseconds) return output;
        } else |_| {}
    } else |_| {}
    // find the mingw compiler on PATH
    var compiler: ?[]const u8 = null;
    const path_val = paths.envValue(alloc, rc.environ_entries, "PATH") orelse "/usr/local/bin:/usr/bin:/bin";
    var it = std.mem.splitScalar(u8, path_val, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const p = std.fmt.bufPrint(&pbuf, "{s}/x86_64-w64-mingw32-gcc", .{dir}) catch continue;
        const st = Io.Dir.cwd().statFile(t.io, p, .{}) catch continue;
        if (st.kind == .file and (st.permissions.toMode() & 0o111) != 0) {
            compiler = alloc.dupe(u8, p) catch null;
            break;
        }
    }
    const cc = compiler orelse {
        t.logLine("   Warning: x86_64-w64-mingw32-gcc not found; mscms compatibility shim will be skipped");
        return null;
    };
    Io.Dir.cwd().createDirPath(t.io, build_dir) catch return null;
    const argv = [_][]const u8{ cc, "-shared", "-O2", "-Wl,--export-all-symbols", "-o", output, source };
    t.runCommand(&argv, .{ .raw = .fromSeconds(120), .clock = .awake }) catch {
        t.logLine("   Warning: Failed to build the mscms compatibility shim");
        return null;
    };
    if (Io.Dir.cwd().statFile(t.io, output, .{})) |_| {
        t.logLine("   Built the local mscms compatibility shim");
        return output;
    } else |_| {}
    t.logLine("   Warning: Failed to build the mscms compatibility shim");
    return null;
}

fn syncMscmsShim(t: *Task, rc: *const RunCtx, app_dir: []const u8, label: []const u8) usize {
    const shim = buildLocalMscmsShim(t, rc) orelse return 0;
    const alloc = t.alloc;
    const builtin = std.fmt.allocPrint(alloc, "{s}/drive_c/windows/system32/mscms.dll", .{rc.prefix_path}) catch return 0;
    const bst = Io.Dir.cwd().statFile(t.io, builtin, .{}) catch {
        t.logLineFmt("   Warning: Could not find Wine's builtin mscms.dll for {s}", .{label});
        return 0;
    };
    const copies = [_]struct { src: []const u8, dst: []const u8 }{
        .{ .src = shim, .dst = std.fmt.allocPrint(alloc, "{s}/mscms.dll", .{app_dir}) catch return 0 },
        .{ .src = builtin, .dst = std.fmt.allocPrint(alloc, "{s}/mscms_builtin.dll", .{app_dir}) catch return 0 },
    };
    var copied: usize = 0;
    for (copies) |c| {
        const sst = Io.Dir.cwd().statFile(t.io, c.src, .{}) catch continue;
        var needs = true;
        if (Io.Dir.cwd().statFile(t.io, c.dst, .{})) |dst_st| {
            needs = dst_st.size != sst.size;
        } else |_| {}
        if (needs) {
            if (Io.Dir.copyFileAbsolute(c.src, c.dst, t.io, .{})) |_| {
                t.logLineFmt("   Copied {s} to {s}", .{ std.fs.path.basename(c.dst), label });
                copied += 1;
            } else |_| {}
        }
    }
    _ = bst;
    return copied;
}

fn launchStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);

    const exe = chooseExe(t, rc) orelse {
        t.logLine("   Affinity is not installed in this prefix");
        t.logLine("   Install Affinity first, then launch it from here.");
        return error.NotInstalled;
    };
    t.logLineFmt("   target: {s}", .{exe});

    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse {
        t.logLine("   Wine is not set up in this prefix");
        return error.NoWine;
    };
    if (Io.Dir.cwd().statFile(t.io, wine_bin, .{})) |_| {} else |_| {
        t.logLineFmt("   prefix Wine not found: {s}", .{wine_bin});
        return error.NoWine;
    }

    // Launching a second instance in the same prefix kills the running one,
    // taking unsaved work with it (Python manager launch_selected refuses).
    // Use liveness grouping: Affinity.exe, or an AffinityHook.exe young enough
    // to be a launch in progress (HOOK_GRACE_SECONDS); an old stranded hook
    // must not block a fresh launch.
    {
        const home = if (rc.home.len > 0) rc.home else (paths.envValue(t.alloc, rc.environ_entries, "HOME") orelse "");
        const mctx = manager_ctx.Ctx{ .alloc = t.alloc, .io = t.io, .home = home, .environ = rc.environ_entries };
        if (manager_liveness.scan(&mctx, rc.prefix_path, "/proc")) |act| {
            if (std.mem.eql(u8, act.state(), manager_liveness.RUNNING)) {
                var pid: i32 = 0;
                if (act.runningPids(t.alloc)) |pids| {
                    if (pids.len > 0) pid = pids[0];
                } else |_| {}
                t.logLineFmt("   Affinity is already running in this prefix (pid {d})", .{pid});
                t.logLine("   Starting a second instance would kill the first one — close it first.");
                return error.AlreadyRunning;
            }
        } else |_| {}
    }

    quarantineCorruptProfile(t, rc);
    const exe_dir_early = std.fs.path.dirname(exe) orelse "";
    const synced_mscms = syncMscmsShim(t, rc, exe_dir_early, "Affinity");
    if (synced_mscms > 0) t.logLine("   Enabled the local mscms compatibility shim for Affinity");
    var env = try provision.baseEnv(t.alloc, rc);
    defer env.deinit();
    try setEnv(t.alloc, &env, "WINE", wine_bin);
    try setEnv(t.alloc, &env, "WINELOADER", wine_bin);
    try setEnv(t.alloc, &env, "WINEPREFIX", rc.prefix_path);
    try setEnv(t.alloc, &env, "WINEDEBUG", "-all,fixme-all");
    if (env.get("DISPLAY") == null) try setEnv(t.alloc, &env, "DISPLAY", ":0");
    if (std.fs.path.dirname(wine_bin)) |bin_dir| {
        const base_path = env.get("PATH") orelse "";
        const joined = try std.fmt.allocPrint(t.alloc, "{s}:{s}", .{ bin_dir, base_path });
        try setEnv(t.alloc, &env, "PATH", joined);
        const ws = try std.fmt.allocPrint(t.alloc, "{s}/wineserver", .{bin_dir});
        try setEnv(t.alloc, &env, "WINESERVER", ws);
    }

    // DLL overrides: d3d12 pair, plus the local mscms compatibility shim
    // when it sits beside the exe.
    const exe_dir = std.fs.path.dirname(exe) orelse "";
    const mscms = try std.fmt.allocPrint(t.alloc, "{s}/mscms.dll", .{exe_dir});
    const has_mscms = if (Io.Dir.cwd().statFile(t.io, mscms, .{})) |_| true else |_| false;
    var overrides: std.ArrayList(u8) = .empty;
    try overrides.appendSlice(t.alloc, "d3d12=n,b;d3d12core=n,b");
    if (has_mscms or synced_mscms > 0) try overrides.appendSlice(t.alloc, ";mscms=n,b");

    forceWineX11IfWayland(t, rc, &env);

    // GPU selection env.
    const gpu_id = gpucfg.selectedGpu(t, rc);
    var gpu_vars: std.ArrayList(gpucfg.EnvVar) = .empty;
    try gpucfg.gpuEnvVars(t.alloc, &gpu_vars, gpu_id);
    for (gpu_vars.items) |v| try setEnv(t.alloc, &env, v.name, v.value);

    // Renderer: only Vulkan carries the DXVK/VKD3D runtime settings.
    const renderer: []const u8 = blk: {
        const v = reg.readValue(t.alloc, t.io, rc.prefix_path, "HKCU", "Software\\Wine\\Direct3D", "renderer") orelse break :blk "vulkan";
        break :blk switch (v) {
            .str => |s| s,
            else => "vulkan",
        };
    };
    if (std.mem.eql(u8, renderer, "vulkan")) {
        const dir_label = std.fs.path.basename(exe_dir);
        _ = @import("render.zig").syncIntoAppDir(t, rc, dir_label, dir_label);
        var vk_vars: std.ArrayList(gpucfg.EnvVar) = .empty;
        try desktop.vulkanRuntimeEnvVars(t, rc, &vk_vars);
        for (vk_vars.items) |v| try setEnv(t.alloc, &env, v.name, v.value);
        var dev_vars: std.ArrayList(gpucfg.EnvVar) = .empty;
        try gpucfg.vulkanDeviceSelectEnv(t, &dev_vars, gpu_id);
        for (dev_vars.items) |v| try setEnv(t.alloc, &env, v.name, v.value);
    } else {
        try setEnv(t.alloc, &env, "DXVK_STATE_CACHE", "0");
        try setEnv(t.alloc, &env, "DXVK_HUD", "0");
        t.logLineFmt("   renderer is {s}; DXVK/VKD3D runtime vars disabled", .{renderer});
        if (!gpucfg.openclEnabled(t, rc)) {
            t.logLine("   Removing d3d12 DLL overrides to prevent Vulkan initialization");
            for ([_][]const u8{ "d3d12", "d3d12core" }) |dll| {
                const argv_del = [_][]const u8{ wine_bin, "reg", "delete", "HKCU\\Software\\Wine\\DllOverrides", "/v", dll, "/f" };
                t.runBestEffort(&argv_del, .{ .raw = .fromSeconds(60), .clock = .awake }, &env);
            }
        }
    }

    // OpenCL deadlock guard: on the affected Wine builds clamp opencl off,
    // joining rather than replacing the existing overrides.
    if (gpucfg.currentWineVersion(t, rc)) |ver| {
        if (gpucfg.wineDeadlocksOnOpencl(ver)) {
            try overrides.appendSlice(t.alloc, ";opencl=d");
        }
    }
    try setEnv(t.alloc, &env, "WINEDLLOVERRIDES", overrides.items);

    // Optional switcherooctl wrapper for a selected NVIDIA GPU.
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(t.alloc);
    try argv.append(t.alloc, "setsid");
    try argv.append(t.alloc, "-f");
    try argv.append(t.alloc, "--");
    if (std.mem.startsWith(u8, gpu_id, "nvidia_")) {
        const sw = t.captureCommand(&.{ "bash", "-c", "command -v switcherooctl" }, .{ .raw = .fromSeconds(5), .clock = .awake }, null) catch null;
        if (sw) |s| {
            const trimmed = std.mem.trim(u8, s, " \r\n\t");
            if (trimmed.len > 0) {
                try argv.append(t.alloc, trimmed);
                try argv.append(t.alloc, "launch");
                try argv.append(t.alloc, "env");
            }
        }
    }
    try argv.append(t.alloc, wine_bin);
    try argv.append(t.alloc, exe);

    t.logLineFmt("   wine: {s}", .{wine_bin});
    t.logLineFmt("   WINEPREFIX: {s}", .{rc.prefix_path});
    t.logLine("   launching in the background…");

    const opts: std.process.SpawnOptions = .{
        .argv = argv.items,
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    };
    var child = std.process.spawn(t.io, opts) catch |err| {
        t.logLineFmt("   failed to launch Affinity: {s}", .{@errorName(err)});
        log.err("launch {s}: spawn failed: {s}", .{ exe, @errorName(err) });
        return error.Failed;
    };
    const term = child.wait(t.io) catch |err| {
        t.logLineFmt("   launcher did not start: {s}", .{@errorName(err)});
        return error.Failed;
    };
    switch (term) {
        .exited => |code| {
            if (code != 0) {
                t.logLineFmt("   launcher exited with code {d}", .{code});
                return error.Failed;
            }
        },
        else => {
            t.logLine("   launcher terminated unexpectedly");
            return error.Failed;
        },
    }
    t.logLine("   Affinity launched — it should open in a moment");
    log.info("prefix {s}: launched {s}", .{ rc.prefix_path, exe });
}

pub const steps = struct {
    pub const launch_app = task_mod.Step{
        .name = "Launch Affinity",
        .kind = .real,
        .expected_s = 5,
        .run = &launchStep,
    };
};
