//! GPU configuration state + env vars: the `.gpu_config` selection file,
//! `.dxvk_vkd3d_preference` for NVIDIA users, the launch env vars for a
//! chosen GPU, and the OpenCL deadlock logic — `disable_opencl_if_needed`.
//!
//! Ports of `get_selected_gpu` / `get_gpu_env_vars` /
//! `get_vulkan_device_select_env` / `get_dxvk_vkd3d_preference` /
//! `wine_deadlocks_on_opencl` / `disable_opencl_if_needed` /
//! `is_opencl_enabled` (AffinityLinuxInstaller.py). The desktop-entry side
//! of the launcher rewrite is Phase 4; this is everything the engine and
//! the launch env need.

const std = @import("std");
const task_mod = @import("../core/task.zig");
const provision = @import("../wine/provision.zig");
const winetricks = @import("../wine/winetricks.zig");
const log = @import("../core/applog.zig");

const RunCtx = provision.RunCtx;
const Clock = std.Io.Clock;

// ------------------------------------------------ selections on disk ----

/// `get_selected_gpu`: the saved GPU id from `<prefix>/.gpu_config`,
/// "auto" when absent or empty. The slice is allocated on `t.alloc`.
pub fn selectedGpu(t: *task_mod.Task, rc: *const RunCtx) []const u8 {
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "{s}/.gpu_config", .{rc.prefix_path}) catch return "auto";
    const text = std.Io.Dir.cwd().readFileAlloc(t.io, path, t.alloc, .limited(256)) catch return "auto";
    const trimmed = std.mem.trim(u8, text, " \r\n\t");
    if (trimmed.len == 0) return "auto";
    // the trimmed slice points into the buffer — keep an owned copy
    return t.alloc.dupe(u8, trimmed) catch "auto";
}

/// `get_dxvk_vkd3d_preference` for NVIDIA users; null when unset.
pub fn dxvkVkd3dPreference(t: *task_mod.Task, rc: *const RunCtx) ?[]const u8 {
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "{s}/.dxvk_vkd3d_preference", .{rc.prefix_path}) catch return null;
    const text = std.Io.Dir.cwd().readFileAlloc(t.io, path, t.alloc, .limited(64)) catch return null;
    const trimmed = std.mem.trim(u8, text, " \r\n\t");
    if (trimmed.len == 0) return null;
    return t.alloc.dupe(u8, trimmed) catch null;
}

pub fn writePreferenceFile(t: *task_mod.Task, rc: *const RunCtx, name: []const u8, content: []const u8) !void {
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ rc.prefix_path, name }) catch return error.NameTooLong;
    const f = try std.Io.Dir.cwd().createFile(t.io, path, .{ .truncate = true });
    defer f.close(t.io);
    var wbuf: [256]u8 = undefined;
    var w = f.writer(t.io, &wbuf);
    try w.interface.writeAll(content);
    try w.interface.flush();
}

// ------------------------------------------------ launch env vars -------

pub const EnvVar = struct { name: []const u8, value: []const u8 };

/// `get_gpu_env_vars`: env vars for the saved GPU selection. "auto"
/// (or empty) means the system default — no vars at all. Values are
/// allocated on `t.alloc` and feed `env.put`.
pub fn gpuEnvVars(alloc: std.mem.Allocator, out: *std.ArrayList(EnvVar), gpu_id: []const u8) !void {
    if (gpu_id.len == 0 or std.mem.eql(u8, gpu_id, "auto")) return;
    if (std.mem.startsWith(u8, gpu_id, "nvidia_")) {
        try out.appendSlice(alloc, &.{
            .{ .name = "__NV_PRIME_RENDER_OFFLOAD", .value = "1" },
            .{ .name = "__GLX_VENDOR_LIBRARY_NAME", .value = "nvidia" },
            // also for Vulkan
            .{ .name = "__VK_LAYER_NV_optimus", .value = "NVIDIA_only" },
        });
    } else if (std.mem.startsWith(u8, gpu_id, "amd_")) {
        // AMD discrete GPU (using DRI_PRIME)
        var index: usize = 1;
        if (std.mem.indexOfScalar(u8, gpu_id, '_')) |us| {
            index = std.fmt.parseInt(usize, gpu_id[us + 1 ..], 10) catch 1;
        }
        const v = try std.fmt.allocPrint(alloc, "{d}", .{index});
        try out.append(alloc, .{ .name = "DRI_PRIME", .value = v });
    } else if (std.mem.startsWith(u8, gpu_id, "intel_")) {
        // Intel GPU (usually integrated → DRI_PRIME=0)
        try out.append(alloc, .{ .name = "DRI_PRIME", .value = "0" });
    }
}

/// `get_vulkan_device_select_env`: AMD/Intel DRI_PRIME only drives GL; the
/// Vulkan side needs an explicit device selection. Runs `lspci -nn`, keeps
/// the display-controller lines matching the vendor keyword, picks the
/// saved index (stale index → first match, as in the Python), and exports
/// `MESA_VK_DEVICE_SELECT=0000:0021:00.0`-style PCI ids plus
/// `MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE=1`.
pub fn vulkanDeviceSelectEnv(t: *task_mod.Task, out: *std.ArrayList(EnvVar), gpu_id: []const u8) !void {
    if (gpu_id.len == 0 or std.mem.eql(u8, gpu_id, "auto")) return;
    var kind: ?enum { nvidia, amd, intel } = null;
    var index: usize = 0;
    if (std.mem.startsWith(u8, gpu_id, "nvidia_")) {
        kind = .nvidia;
        index = std.fmt.parseInt(usize, gpu_id["nvidia_".len..], 10) catch 0;
    } else if (std.mem.startsWith(u8, gpu_id, "amd_")) {
        kind = .amd;
        index = std.fmt.parseInt(usize, gpu_id["amd_".len..], 10) catch 0;
    } else if (std.mem.startsWith(u8, gpu_id, "intel_")) {
        kind = .intel;
        index = std.fmt.parseInt(usize, gpu_id["intel_".len..], 10) catch 0;
    }
    const target = kind orelse return;

    // lspci output, lower-cased line by line
    const lspci = t.captureCommand(&.{ "lspci", "-nn" }, .{ .raw = .fromSeconds(10), .clock = .awake }, null) catch return;
    defer t.alloc.free(lspci);

    var matches: std.ArrayList(usize) = .empty; // line-start offsets
    defer matches.deinit(t.alloc);
    var pos: usize = 0;
    while (pos < lspci.len) {
        const nend = std.mem.indexOfScalarPos(u8, lspci, pos, '\n') orelse lspci.len;
        const raw = lspci[pos..nend];
        var lbuf: [256]u8 = undefined;
        const n = @min(raw.len, lbuf.len);
        const line = std.ascii.lowerString(lbuf[0..n], raw[0..n]);
        const is_gpu = std.mem.indexOf(u8, line, "vga") != null or
            std.mem.indexOf(u8, line, "3d controller") != null or
            std.mem.indexOf(u8, line, "display controller") != null or
            std.mem.indexOf(u8, line, "graphics") != null;
        if (is_gpu) {
            const is_match = switch (target) {
                .nvidia => std.mem.indexOf(u8, line, "nvidia") != null,
                .amd => std.mem.indexOf(u8, line, "amd") != null or
                    std.mem.indexOf(u8, line, "radeon") != null or
                    std.mem.indexOf(u8, line, "amd/ati") != null,
                .intel => std.mem.indexOf(u8, line, "intel") != null,
            };
            if (is_match) try matches.append(t.alloc, pos);
        }
        pos = nend + 1;
    }
    if (matches.items.len == 0) return;
    if (index >= matches.items.len) index = 0; // stale saved index → first match

    // PCI id in brackets: `... [1002:7448]`
    const chosen = lspci[matches.items[index]..];
    const full_line = chosen[0 .. std.mem.indexOfScalar(u8, chosen, '\n') orelse chosen.len];
    const br = std.mem.lastIndexOfScalar(u8, full_line, '[');
    const bclose = std.mem.lastIndexOfScalar(u8, full_line, ']');
    if (br == null or bclose == null or bclose.? != br.? + 10) return; // [1234:5678]
    const id = full_line[br.? + 1 .. bclose.?];
    var sel: [11]u8 = undefined;
    const lowered = std.ascii.lowerString(sel[0..id.len], id);
    const value = try t.alloc.dupe(u8, lowered[0..id.len]);
    try out.append(t.alloc, .{ .name = "MESA_VK_DEVICE_SELECT", .value = value });
    try out.append(t.alloc, .{ .name = "MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE", .value = "1" });
}

// ----------------------------------------------------------- OpenCL ------

/// Affinity deadlocks at startup when OpenCL initialises on a real GPU on
/// Wine 11.11 through 11.18 (fixed from 11.19) — the interval is a tuple
/// comparison on the Wine version's first two components.
pub const opencl_deadlock_from = [2]u32{ 11, 11 };
pub const opencl_fixed_from = [2]u32{ 11, 19 };

/// `wine_deadlocks_on_opencl("11.16")` → true (interval is [from, fixed)).
pub fn wineDeadlocksOnOpencl(version: []const u8) bool {
    var parts: [4]u32 = undefined;
    var nparts: usize = 0;
    var it = std.mem.splitScalar(u8, version, '.');
    while (it.next()) |piece| {
        if (nparts >= parts.len) break;
        // digits only, like the Python's every-c-is-digit scan
        var digits: [16]u8 = undefined;
        var n: usize = 0;
        for (piece) |ch| {
            if (ch >= '0' and ch <= '9') {
                if (n == digits.len) break;
                digits[n] = ch;
                n += 1;
            }
        }
        if (n == 0) break;
        parts[nparts] = std.fmt.parseInt(u32, digits[0..n], 10) catch break;
        nparts += 1;
    }
    if (nparts < 2) return false;
    const tuple = [2]u32{ parts[0], parts[1] };
    return order(tuple, opencl_deadlock_from) != .lt and order(tuple, opencl_fixed_from) == .lt;
}

fn order(a: [2]u32, b: [2]u32) std.math.Order {
    if (a[0] != b[0]) return std.math.order(a[0], b[0]);
    return std.math.order(a[1], b[1]);
}

/// The current ElementalWarrior Wine version, such as "11.20" — parsed
/// from the prefix's own `wine --version` output (`wine-11.20-...`).
pub fn currentWineVersion(t: *task_mod.Task, rc: *const RunCtx) ?[]const u8 {
    var env = provision.baseEnv(t.alloc, rc) catch return null;
    defer env.deinit();
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse return null;
    const out = t.captureCommand(&.{ wine_bin, "--version" }, .{ .raw = .fromSeconds(30), .clock = .awake }, &env) catch return null;
    defer t.alloc.free(out);
    const marker = std.mem.indexOf(u8, out, "wine-") orelse return null;
    var end = marker + 5;
    while (end < out.len and ((out[end] >= '0' and out[end] <= '9') or out[end] == '.')) end += 1;
    if (end == marker + 5) return null;
    return t.alloc.dupe(u8, out[marker + 5 .. end]) catch null;
}

/// `is_opencl_enabled`: the `.opencl_enabled` preference file says "1".
pub fn openclEnabled(t: *task_mod.Task, rc: *const RunCtx) bool {
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "{s}/.opencl_enabled", .{rc.prefix_path}) catch return false;
    const text = std.Io.Dir.cwd().readFileAlloc(t.io, path, t.alloc, .limited(8)) catch return false;
    return std.mem.eql(u8, std.mem.trim(u8, text, " \r\n\t"), "1");
}

/// `disable_opencl_if_needed`: turn opencl.dll off in the prefix where
/// leaving it on hangs startup.
///
/// Written to the prefix registry rather than into a launcher, so it holds
/// however Affinity is started — which matters, because the failure only
/// showed up through the desktop entry. Every test that launched the app by
/// hand passed WINEDLLOVERRIDES on the command line and started cleanly,
/// and the disagreement between those two took a long time to explain.
///
/// Not conditional on the OpenCL preference: answering yes to that question
/// installs OpenCL packages and vkd3d-proton, which is a different thing
/// from letting Affinity load opencl.dll and hang.
///
/// When this Wine does NOT deadlock, the override is removed rather than
/// just not added: the version-switch path swaps only the Wine directory,
/// so without the delete, moving to a build that predates the regression
/// would leave opencl disabled forever, with no way back short of editing
/// the registry by hand.
pub fn disableOpenclIfNeeded(t: *task_mod.Task, rc: *const RunCtx) bool {
    const version = currentWineVersion(t, rc) orelse "";
    var env = provision.baseEnv(t.alloc, rc) catch return false;
    defer env.deinit();
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse return false;
    if (!wineDeadlocksOnOpencl(version)) {
        const argv = [_][]const u8{
            wine_bin, "reg",    "delete",
            "HKCU\\Software\\Wine\\DllOverrides", "/v", "opencl",
            "/f",
        };
        t.runCommandEnv(&argv, .{ .raw = .fromSeconds(120), .clock = .awake }, &env, null) catch |err| {
            if (err == error.Cancelled) return false;
            // reg delete exits nonzero when the value is already absent; only
            // log when it was a real execution failure.
            if (err != error.Failed) t.logLineFmt("   warning: could not remove the opencl override ({s})", .{@errorName(err)});
            return false;
        };
        log.info("prefix {s}: opencl override removed (wine {s} does not deadlock)", .{ rc.prefix_path, version });
        return false;
    }
    const argv = [_][]const u8{
        wine_bin, "reg", "add",
        "HKCU\\Software\\Wine\\DllOverrides", "/v", "opencl",
        "/d",     "",
        "/f",
    };
    t.runCommandEnv(&argv, .{ .raw = .fromSeconds(120), .clock = .awake }, &env, null) catch |err| {
        if (err == error.Cancelled) return false;
        t.logLineFmt("   warning: Could not disable opencl.dll in the prefix ({s})", .{@errorName(err)});
        log.warn("prefix {s}: could not disable opencl.dll ({s})", .{ rc.prefix_path, @errorName(err) });
        return false;
    };
    t.logLine("   Disabled opencl.dll in the prefix: on this Wine, Affinity hangs during startup when OpenCL initialises on a real GPU");
    log.info("prefix {s}: opencl.dll disabled (wine {s} deadlocks on OpenCL)", .{ rc.prefix_path, version });
    return true;
}

// ------------------------------------------------------------ tests ------

test "wineDeadlocksOnOpencl range" {
    try std.testing.expect(wineDeadlocksOnOpencl("11.11"));
    try std.testing.expect(wineDeadlocksOnOpencl("11.16"));
    try std.testing.expect(!wineDeadlocksOnOpencl("11.21-ElementalWarrior"));
    try std.testing.expect(!wineDeadlocksOnOpencl("11.19"));
    try std.testing.expect(!wineDeadlocksOnOpencl("11.10"));
    try std.testing.expect(!wineDeadlocksOnOpencl("13.0"));
    try std.testing.expect(!wineDeadlocksOnOpencl("garbage"));
    try std.testing.expect(!wineDeadlocksOnOpencl("11"));
}

test "gpuEnvVars selection mapping" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(EnvVar) = .empty;

    try gpuEnvVars(a, &list, "auto");
    try gpuEnvVars(a, &list, "");
    try std.testing.expectEqual(@as(usize, 0), list.items.len);

    try gpuEnvVars(a, &list, "nvidia_1");
    try std.testing.expectEqual(@as(usize, 3), list.items.len);
    try std.testing.expectEqualStrings("__GLX_VENDOR_LIBRARY_NAME", list.items[1].name);
    try std.testing.expectEqualStrings("nvidia", list.items[1].value);

    try gpuEnvVars(a, &list, "amd_2");
    try std.testing.expectEqualStrings("DRI_PRIME", list.items[3].name);
    try std.testing.expectEqualStrings("2", list.items[3].value);

    try gpuEnvVars(a, &list, "intel_0");
    try std.testing.expectEqualStrings("DRI_PRIME", list.items[4].name);
    try std.testing.expectEqualStrings("0", list.items[4].value);

    try gpuEnvVars(a, &list, "amd_bogus");
    try std.testing.expectEqualStrings("1", list.items[5].value);
}

test "order of version tuples" {
    try std.testing.expectEqual(std.math.Order.gt, order(.{ 11, 12 }, .{ 11, 11 }));
}

// ----------------------------------------------------------- steps ------

fn openclGuardStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc: *const RunCtx = @ptrCast(@alignCast(t.run_ctx.?));
    _ = disableOpenclIfNeeded(t, rc);
}

pub const steps = struct {
    /// Before anything else uses the prefix: with OpenCL left on, Affinity
    /// hangs during startup on the deadlocking Wine versions and never
    /// finishes (`_apply_wine_version_fixes` ordering).
    pub const opencl_guard = task_mod.Step{
        .name = "OpenCL deadlock guard",
        .kind = .real,
        .expected_s = 30,
        .run = &openclGuardStep,
    };
};
