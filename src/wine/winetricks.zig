//! Winetricks runner (§2.7 `configure_wine`): the verb table, the child env
//! that pins the prefix's Wine on PATH, the per-verb run with the .NET retry,
//! and the no-crypt32 rule.
//!
//! A verb that fails is logged and the rest go on — exactly the Python's
//! rule: only cancellation stops the loop. Progress comes from the task
//! engine's creep over the verb's expected duration (winetricks says nothing
//! until it is done; its own percent is the download's, not the install's).

const std = @import("std");
const log = @import("../core/applog.zig");
const Io = std.Io;
const task_mod = @import("../core/task.zig");
const provision = @import("provision.zig");
const reg = @import("reg.zig");
const proc_mod = @import("../platform/proc.zig");
const fetch = @import("../net/fetch.zig");
const distro_mod = @import("../platform/distro.zig");
const process_mod = @import("../platform/process.zig");

pub const RunCtx = provision.RunCtx;

pub const Component = struct {
    /// The winetricks verb ("renderer=vulkan" keeps its =value form).
    verb: []const u8,
    /// Display name shown in the UI.
    display: []const u8,
    /// Roughly how long the verb takes (seconds) — drives the creep and the
    /// per-verb share of the bar. Measured on a fresh 11.21 prefix.
    expected_s: f32,
};

pub const dotnet48 = Component{ .verb = "dotnet48", .display = ".NET Framework 4.8", .expected_s = 360 };
pub const corefonts = Component{ .verb = "corefonts", .display = "Windows Core Fonts", .expected_s = 10 };
pub const vcrun2022 = Component{ .verb = "vcrun2022", .display = "Visual C++ Redistributables 2022", .expected_s = 20 };
pub const msxml3 = Component{ .verb = "msxml3", .display = "MSXML 3.0", .expected_s = 15 };
pub const msxml6 = Component{ .verb = "msxml6", .display = "MSXML 6.0", .expected_s = 10 };
pub const tahoma = Component{ .verb = "tahoma", .display = "Tahoma Font", .expected_s = 8 };
pub const renderer_vulkan = Component{ .verb = "renderer=vulkan", .display = "Vulkan Renderer", .expected_s = 8 };

// NOTE: no "crypt32" entry on purpose. winetricks' crypt32 verb installs
// Microsoft's native crypt32.dll + a native override, but native crypt32
// cannot validate chains against Wine's registry certificate stores, so
// every TLS handshake fails at cert verification (12157 /
// ERROR_INTERNET_SECURITY_CHANNEL_ERROR). Wine's builtin crypt32 reads
// the prefix ROOT store correctly. Existing prefixes are migrated by
// repair_crypt32_override() (Phase 3, with the wine reg wrapper).

pub const components = [_]*const Component{
    &dotnet48, &corefonts, &vcrun2022, &msxml3, &msxml6, &tahoma, &renderer_vulkan,
};

/// Verbs for which `--force` must not be passed: forcing re-runs the whole
/// multi-minute .NET chain on every attempt, and that chain is exactly where
/// Wine wedges (the 64-bit ngen.exe never returns). Without --force,
/// winetricks skips a verb it can already see is installed.
const skip_force = [_][]const u8{
    "dotnet20", "dotnet20sp1", "dotnet30", "dotnet30sp1", "dotnet35", "dotnet35sp1",
    "dotnet40", "dotnet45", "dotnet471", "dotnet472", "dotnet48",
};

fn needsForce(verb: []const u8) bool {
    const bare = verb[0 .. std.mem.indexOfScalar(u8, verb, '=') orelse verb.len];
    for (skip_force) |s| if (std.mem.eql(u8, s, bare)) return false;
    return true;
}

/// `build_winetricks_command`: one verb, unattended; `verbose` adds
/// `--verbose` (DXVK passes verbose=False in Python); `extra_flags` go before
/// the verb.
pub fn buildCommandEx(alloc: std.mem.Allocator, component: []const u8, verbose: bool, extra_flags: []const []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(alloc, &.{ "winetricks", "--unattended" });
    if (verbose) try argv.append(alloc, "--verbose");
    try argv.appendSlice(alloc, &.{ "--no-isolate", "--optout" });
    if (needsForce(component)) try argv.append(alloc, "--force");
    try argv.appendSlice(alloc, extra_flags);
    try argv.append(alloc, try alloc.dupe(u8, component));
    return argv.toOwnedSlice(alloc);
}

pub fn buildCommand(alloc: std.mem.Allocator, component: []const u8) ![]const []const u8 {
    return buildCommandEx(alloc, component, true, &.{});
}

fn hasExecutableOnEnvPath(alloc: std.mem.Allocator, env: *const std.process.Environ.Map, name: []const u8) bool {
    const path = env.get("PATH") orelse "/usr/local/bin:/usr/bin:/bin";
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const p = std.fmt.allocPrintSentinel(alloc, "{s}/{s}", .{ dir, name }, 0) catch continue;
        defer alloc.free(p);
        if (std.c.access(p.ptr, 0) == 0) return true;
    }
    return false;
}

/// `get_winetricks_env` + `_use_wine_in_env`: inherits the host environment
/// (a child env replaces, not extends), sets WINEPREFIX and WINETRICKS_GUI=0,
/// defaults DISPLAY, merges the Mono/Gecko download-prompt suppression into
/// WINEDLLOVERRIDES, and — when the prefix has its own Wine build — pins
/// WINE/WINELOADER/WINESERVER/PATH at it, so two wineservers never alternate
/// on one prefix (which is where the .NET installers wedge).
pub fn buildEnvMap(alloc: std.mem.Allocator, rc: *const RunCtx, prefix_wine: ?[]const u8) !std.process.Environ.Map {
    var env = try provision.baseEnv(alloc, rc);
    errdefer env.deinit();
    try env.put("WINETRICKS_GUI", "none");
    // aria2c / curl / wget downloader selection (Python get_winetricks_env_with_tkg)
    if (hasExecutableOnEnvPath(alloc, &env, "aria2c")) {
        try env.put("WINETRICKS_DOWNLOADER", "aria2c");
    } else if (hasExecutableOnEnvPath(alloc, &env, "curl")) {
        try env.put("WINETRICKS_DOWNLOADER", "curl");
    } else {
        try env.put("WINETRICKS_DOWNLOADER", "wget");
    }
    if (env.get("DISPLAY") == null) try env.put("DISPLAY", ":0");
    if (env.get("WINEDEBUG") == null) try env.put("WINEDEBUG", "-all,fixme-all");
    if (env.get("WINESERVER_TIMEOUT") == null) try env.put("WINESERVER_TIMEOUT", "60");

    // merge, don't clobber: keep any overrides the user environment set
    const existing = env.get("WINEDLLOVERRIDES") orelse "";
    var overrides: std.ArrayList(u8) = .empty;
    if (existing.len > 0) try overrides.appendSlice(alloc, existing);
    for ([_][]const u8{ "mscoree=", "mshtml=" }) |req| {
        var it = std.mem.splitScalar(u8, existing, ';');
        var found = false;
        while (it.next()) |e| {
            if (std.mem.startsWith(u8, e, req)) found = true;
        }
        if (!found) {
            if (overrides.items.len > 0) try overrides.append(alloc, ';');
            try overrides.appendSlice(alloc, req);
        }
    }
    try env.put("WINEDLLOVERRIDES", overrides.items);
    overrides.deinit(alloc); // put() duped it

    if (prefix_wine) |wine_bin| {
        try env.put("WINE", wine_bin);
        try env.put("WINELOADER", wine_bin);
        // PATH gets the build's bin dir first; the rest of the host PATH after
        if (std.mem.lastIndexOfScalar(u8, wine_bin, '/')) |slash| {
            const bin_dir = wine_bin[0..slash];
            const base_path = env.get("PATH") orelse "";
            const joined = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ bin_dir, base_path });
            try env.put("PATH", joined);
            alloc.free(joined); // put() duped it
            const ws = try std.fmt.allocPrint(alloc, "{s}/wineserver", .{bin_dir});
            try env.put("WINESERVER", ws);
            alloc.free(ws); // put() duped it
        }
    }
    return env;
}

/// The prefix's own wine binary, when the symlinked build is in place.
pub fn prefixWinePath(rc: *const RunCtx, buf: []u8) ?[]const u8 {
    const v = provision.byId(rc.wine_version) orelse provision.default_version;
    const p = std.fmt.bufPrint(buf, "{s}/{s}/bin/wine", .{ rc.prefix_path, v.symlink_name }) catch return null;
    return p;
}

fn rcOf(t: *task_mod.Task) *const RunCtx {
    return @ptrCast(@alignCast(t.run_ctx.?));
}

/// `stop_prefix_wine_processes`: /proc WINEPREFIX scan → SIGTERM →
/// `wineserver -k` → wait → SIGKILL stragglers. Never touches anything
/// outside the prefix (and never our own process group).
pub fn stopPrefixWine(t: *task_mod.Task, env: *const std.process.Environ.Map) void {
    _ = proc_mod.stopPrefixWineProcesses(t, env, 8);
}

/// `ensure_vulkan_renderer`: set Wine's renderer to Vulkan again if the
/// prefix has no renderer setting. Without it Wine draws with OpenGL, where
/// Affinity's popups come up black. The setting is lost when Wine was
/// stopped before writing the registry to disk. A renderer that was chosen
/// (OpenGL) is kept. The reg files are read directly, so Wine is stopped
/// first to make them current (the Python does the same).
pub fn ensureVulkanRenderer(t: *task_mod.Task, rc: *const RunCtx) !void {
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = prefixWinePath(rc, &wbuf) orelse return error.Failed;
    var env = try buildEnvMap(t.alloc, rc, wine_bin);
    defer env.deinit();
    stopPrefixWine(t, &env);

    const key = "Software\\Wine\\Direct3D";
    if (reg.readValue(t.alloc, t.io, rc.prefix_path, "HKCU", key, "renderer") != null) return;

    t.logLine("   Wine's renderer setting is missing; setting it to Vulkan again");
    log.warn("prefix {s}: renderer setting missing — setting Vulkan again", .{rc.prefix_path});
    const argv_add = [_][]const u8{
        wine_bin, "reg", "add", "HKCU\\" ++ key, "/v", "renderer", "/d", "vulkan", "/f",
    };
    t.runBestEffort(&argv_add, .{ .raw = .fromSeconds(120), .clock = .awake }, &env);
    var sbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wineserver = std.fmt.bufPrint(&sbuf, "{s}/wineserver", .{std.fs.path.dirname(wine_bin).?}) catch "wineserver";
    const argv_wait = [_][]const u8{ wineserver, "-w" };
    t.runBestEffort(&argv_wait, .{ .raw = .fromSeconds(60), .clock = .awake }, &env);

    if (reg.readValue(t.alloc, t.io, rc.prefix_path, "HKCU", key, "renderer") == null) {
        t.logLine("   Could not set Wine's renderer to Vulkan");
        log.err("prefix {s}: could not set Wine's renderer to Vulkan", .{rc.prefix_path});
        return error.Failed;
    }
    t.logLine("   Wine's renderer is set to Vulkan");
}

fn ensureRendererStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    try ensureVulkanRenderer(t, rcOf(t));
}

/// `repair_crypt32_override`: force Wine's builtin crypt32 (migrates
/// prefixes harmed by native crypt32).
///
/// Older installer runs executed `winetricks crypt32`, which drops in
/// Microsoft's native crypt32.dll and sets a native override. Native
/// crypt32 cannot validate certificate chains against Wine's registry
/// stores, so all HTTPS from the prefix fails at cert verification
/// (ERROR_INTERNET_SECURITY_CHANNEL_ERROR 12157): Affinity update checks,
/// CanvaAI/cloud features, asset downloads. Wine's builtin crypt32 handles
/// the prefix ROOT store correctly. The leftover native file in system32 is
/// inert once the override is builtin. Only affects new processes; running
/// apps pick it up on restart.
pub fn repairCrypt32Override(t: *task_mod.Task, rc: *const RunCtx) void {
    t.logLine("   ensuring Wine builtin crypt32 for working TLS…");
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = prefixWinePath(rc, &wbuf) orelse {
        t.logLine("   warning: the prefix's Wine was not found — crypt32 left as it is");
        return;
    };
    var env = buildEnvMap(t.alloc, rc, wine_bin) catch {
        t.logLine("   warning: could not build the Wine environment — crypt32 left as it is");
        return;
    };
    defer env.deinit();
    const argv = [_][]const u8{
        wine_bin, "reg", "add", "HKEY_CURRENT_USER\\Software\\Wine\\DllOverrides",
        "/v", "*crypt32", "/t", "REG_SZ", "/d", "builtin", "/f",
    };
    t.runCommandEnv(&argv, .{ .raw = .fromSeconds(120), .clock = .awake }, &env, null) catch |err| {
        if (err == error.Cancelled) return;
        t.logLineFmt("   warning: Could not set crypt32 override ({s})", .{@errorName(err)});
        return;
    };
    t.logLine("   DLL override '*crypt32' set to builtin (TLS chain validation fixed)");
}

fn repairCrypt32Step(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    repairCrypt32Override(t, rcOf(t));
}

/// `.NET can be complete while its installer is still being waited on` —
/// go by what is registered in the prefix, not by winetricks' exit code.
pub fn hasDotnet48(alloc: std.mem.Allocator, rc: *const RunCtx, io: Io) bool {
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const reg_path = std.fmt.bufPrint(&pbuf, "{s}/system.reg", .{rc.prefix_path}) catch return false;
    const content = Io.Dir.cwd().readFileAlloc(io, reg_path, alloc, .limited(16 * 1024 * 1024)) catch return false;
    defer alloc.free(content);
    // system.reg spells keys with doubled backslashes
    const keys = [_][]const u8{
        "[Software\\\\Microsoft\\\\NET Framework Setup\\\\NDP\\\\v4\\\\Full]",
        "[Software\\\\Wow6432Node\\\\Microsoft\\\\NET Framework Setup\\\\NDP\\\\v4\\\\Full]",
    };
    for (keys) |key| {
        var idx: usize = 0;
        while (std.mem.indexOfPos(u8, content, idx, key)) |at| {
            idx = at + key.len;
            const block = content[idx..@min(content.len, idx + 4096)];
            const end = std.mem.indexOf(u8, block, "\n[") orelse block.len;
            const b = block[0..end];
            if (std.mem.indexOf(u8, b, "\"Install\"=dword:00000001") == null) continue;
            if (std.mem.indexOf(u8, b, "\"Release\"=dword:")) |ri| {
                const hexs = std.mem.trim(u8, b[ri + 16 ..][0 .. std.mem.indexOfScalarPos(u8, b[ri + 16 ..], 0, '\n') orelse (b.len - ri - 16)], " \r\t");
                const rel = std.fmt.parseInt(u32, hexs[0..@min(hexs.len, 8)], 16) catch 0;
                if (rel >= 0x80e18) return true;
            }
            if (std.mem.indexOf(u8, b, "\"Version\"=\"4.8") != null) return true;
        }
    }
    return false;
}


fn findWineBinary(alloc: std.mem.Allocator, io: Io, root: []const u8, depth: usize) ?[]const u8 {
    if (depth > 5) return null;
    var dir = Io.Dir.openDirAbsolute(io, root, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        const full = std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, e.name }) catch continue;
        switch (e.kind) {
            .file, .sym_link => if (std.mem.eql(u8, e.name, "wine")) return full,
            .directory => if (findWineBinary(alloc, io, full, depth + 1)) |w| return w,
            else => {},
        }
    }
    return null;
}

fn wineMajorOf(t: *task_mod.Task, wine_bin: []const u8) ?u32 {
    const out = t.captureCommand(&.{ wine_bin, "--version" }, .{ .raw = .fromSeconds(15), .clock = .awake }, null) catch return null;
    const marker = std.mem.indexOf(u8, out, "wine-") orelse return null;
    var end = marker + 5;
    while (end < out.len and out[end] >= '0' and out[end] <= '9') end += 1;
    if (end == marker + 5) return null;
    return std.fmt.parseInt(u32, out[marker + 5 .. end], 10) catch null;
}

fn wineFunctional(t: *task_mod.Task, wine_bin: []const u8) bool {
    _ = t.captureCommand(&.{ wine_bin, "--version" }, .{ .raw = .fromSeconds(15), .clock = .awake }, null) catch return false;
    return true;
}

/// Python `ensure_wine_tkg`: only used as a fallback when the prefix has no
/// Wine yet on a non-Ubuntu distro (so winetricks can run under a tkg build).
fn ensureWineTkgBinDir(t: *task_mod.Task, rc: *const RunCtx) ?[]const u8 {
    const alloc = t.alloc;
    const io = t.io;
    const root = std.fmt.allocPrint(alloc, "{s}/wine-tkg", .{rc.prefix_path}) catch return null;
    if (findWineBinary(alloc, io, root, 0)) |w| {
        if (wineFunctional(t, w)) {
            if (std.fs.path.dirname(w)) |d| return alloc.dupe(u8, d) catch null;
        }
    }
    Io.Dir.cwd().createDirPath(io, root) catch return null;
    var release_version: []const u8 = "11.0";
    const json_path = std.fmt.allocPrint(alloc, "{s}/release.json", .{root}) catch return null;
    defer Io.Dir.cwd().deleteFile(io, json_path) catch {};
    t.logLine("   Fetching latest wine-tkg version from GitHub…");
    if (fetch.download(alloc, io, "https://api.github.com/repos/Kron4ek/Wine-Builds/releases/latest", json_path, &t.cancel_flag, .{})) |_| {
        if (Io.Dir.cwd().readFileAlloc(io, json_path, alloc, .limited(2 * 1024 * 1024))) |txt| {
            if (std.json.parseFromSlice(std.json.Value, alloc, txt, .{})) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    if (parsed.value.object.get("tag_name")) |tv| {
                        if (tv == .string) {
                            const v = std.mem.trimStart(u8, tv.string, "vV");
                            if (v.len > 0) release_version = alloc.dupe(u8, v) catch release_version;
                        }
                    }
                }
            } else |_| {}
        } else |_| {}
    } else |err| {
        t.logLineFmt("   Failed to fetch latest wine-tkg version ({s}) — falling back to 11.0", .{@errorName(err)});
    }
    const filename = std.fmt.allocPrint(alloc, "wine-{s}-staging-tkg-amd64-wow64.tar.xz", .{release_version}) catch return null;
    const url = std.fmt.allocPrint(alloc, "https://github.com/Kron4ek/Wine-Builds/releases/download/{s}/{s}", .{ release_version, filename }) catch return null;
    const tarball = std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, filename }) catch return null;
    defer Io.Dir.cwd().deleteFile(io, tarball) catch {};
    t.logLineFmt("   downloading wine-tkg {s}…", .{release_version});
    fetch.download(alloc, io, url, tarball, &t.cancel_flag, .{ .ctx = @ptrCast(t), .onBytes = &fetchProgress }) catch |err| {
        if (err == error.Cancelled) return null;
        t.logLineFmt("   warning: wine-tkg download failed ({s})", .{@errorName(err)});
        return null;
    };
    const argv = [_][]const u8{ "tar", "-xJf", tarball, "-C", root };
    t.runCommand(&argv, .{ .raw = .fromSeconds(300), .clock = .awake }) catch return null;
    const w = findWineBinary(alloc, io, root, 0) orelse return null;
    if (!wineFunctional(t, w)) return null;
    if (wineMajorOf(t, w)) |tkg_major| {
        if (tkg_major >= 11) {
            if (wineMajorOf(t, "wine")) |sys_major| {
                if (sys_major < 11) {
                    t.logLineFmt("   Preferring system Wine {d}.x over wine-tkg {d}.x for winetricks (Wine 11+ new WoW64 hangs winetricks).", .{ sys_major, tkg_major });
                    return null;
                }
            }
        }
    }
    const dir = std.fs.path.dirname(w) orelse return null;
    t.logLineFmt("   Using wine-tkg from: {s}", .{dir});
    return alloc.dupe(u8, dir) catch null;
}

/// `get_winetricks_env`: prefer the prefix's own Wine; with no prefix Wine,
/// Ubuntu-family falls back to system Wine, others try wine-tkg first.
fn warnNewWow64Wine(t: *task_mod.Task, wine_bin: []const u8) void {
    const major = wineMajorOf(t, wine_bin) orelse return;
    if (major >= 11) {
        t.logLineFmt("   winetricks is running on Wine {d}.x. Wine 11+ new WoW64 mode is known to hang the .NET installers — if a component stalls, switch to the other Wine version (11.21 / 12.0-rc1) and try again.", .{major});
    }
}

fn pinSystemWineInEnv(t: *task_mod.Task, env: *std.process.Environ.Map) void {
    const wine = t.findExecutable(env, "wine") orelse return;
    env.put("WINE", wine) catch return;
    env.put("WINELOADER", wine) catch return;
    if (std.fs.path.dirname(wine)) |dir| {
        const old = env.get("PATH") orelse "";
        const joined = std.fmt.allocPrint(t.alloc, "{s}:{s}", .{ dir, old }) catch return;
        env.put("PATH", joined) catch {};
        t.alloc.free(joined);
        const ws = std.fmt.allocPrint(t.alloc, "{s}/wineserver", .{dir}) catch return;
        defer t.alloc.free(ws);
        if (std.c.access((std.fmt.allocPrintSentinel(t.alloc, "{s}", .{ws}, 0) catch return).ptr, 0) == 0) {
            env.put("WINESERVER", ws) catch {};
        }
    }
}

pub fn buildWinetricksEnv(t: *task_mod.Task, rc: *const RunCtx) !std.process.Environ.Map {
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    if (prefixWinePath(rc, &wbuf)) |wb| {
        if (Io.Dir.cwd().access(t.io, wb, .{})) |_| {
            warnNewWow64Wine(t, wb);
            return buildEnvMap(t.alloc, rc, wb);
        } else |_| {}
    }
    const d = distro_mod.detect(t.alloc, t.io) catch distro_mod.Distro{};
    const ubuntu_family = std.mem.eql(u8, d.id, "ubuntu") or std.mem.eql(u8, d.id, "linuxmint") or
        std.mem.eql(u8, d.id, "zorin") or std.mem.eql(u8, d.id, "pop") or
        std.mem.indexOf(u8, d.id_like, "ubuntu") != null;
    if (ubuntu_family) {
        t.logLine("   Local installer Wine not found; winetricks will fall back to system Wine.");
        var env = try buildEnvMap(t.alloc, rc, null);
        pinSystemWineInEnv(t, &env);
        return env;
    }
    t.logLine("   Setting up wine-tkg for winetricks…");
    if (ensureWineTkgBinDir(t, rc)) |dir| {
        var env = try buildEnvMap(t.alloc, rc, null);
        const old_path = env.get("PATH") orelse "";
        const joined = try std.fmt.allocPrint(t.alloc, "{s}:{s}", .{ dir, old_path });
        try env.put("PATH", joined);
        t.alloc.free(joined);
        return env;
    }
    t.logLine("   Failed to setup wine-tkg, continuing with system wine");
    var env = try buildEnvMap(t.alloc, rc, null);
    pinSystemWineInEnv(t, &env);
    return env;
}

const ActivityCtx = struct {
    t: *task_mod.Task,
    prefix: []const u8,
    /// winetricks' shared download cache; file growth counts as progress while
    /// the prefix itself is untouched (e.g. a slow installer download).
    cache: ?[]const u8 = null,
};

const CacheStamp = struct {
    newest_ns: i128 = 0,
    total_size: u64 = 0,
};

fn scanCacheStamp(io: Io, path: []const u8, depth: usize, stamp: *CacheStamp) void {
    var dir = Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const child = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ path, entry.name }) catch continue;
        if (entry.kind == .directory) {
            if (depth < 2) scanCacheStamp(io, child, depth + 1, stamp);
            continue;
        }
        const st = Io.Dir.cwd().statFile(io, child, .{}) catch continue;
        if (st.mtime.nanoseconds > stamp.newest_ns) stamp.newest_ns = st.mtime.nanoseconds;
        stamp.total_size +%= st.size;
    }
}

fn winetricksCachePath(alloc: std.mem.Allocator, env: *const std.process.Environ.Map) ?[]const u8 {
    for ([_][]const u8{ "W_CACHE", "WINETRICKS_CACHE" }) |key| {
        if (env.get(key)) |v| {
            const t = std.mem.trim(u8, v, " \t\r\n");
            if (t.len > 0) return alloc.dupe(u8, t) catch null;
        }
    }
    if (env.get("XDG_CACHE_HOME")) |v| {
        const t = std.mem.trimEnd(u8, std.mem.trim(u8, v, " \t\r\n"), "/");
        if (t.len > 0) return std.fmt.allocPrint(alloc, "{s}/winetricks", .{t}) catch null;
    }
    if (env.get("HOME")) |v| {
        const t = std.mem.trimEnd(u8, std.mem.trim(u8, v, " \t\r\n"), "/");
        if (t.len > 0) return std.fmt.allocPrint(alloc, "{s}/.cache/winetricks", .{t}) catch null;
    }
    return null;
}

fn activityProbeCb(opaque_ctx: ?*anyopaque) u64 {
    const self: *ActivityCtx = @ptrCast(@alignCast(opaque_ctx.?));
    var snap = proc_mod.prefixActivity(self.t.alloc, self.t.io, self.prefix);
    var stamp = CacheStamp{};
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.fmt.bufPrint(&pbuf, "{s}/winetricks.log", .{self.prefix})) |p| {
        if (Io.Dir.cwd().statFile(self.t.io, p, .{})) |st| {
            if (st.mtime.nanoseconds > stamp.newest_ns) stamp.newest_ns = st.mtime.nanoseconds;
            stamp.total_size +%= st.size;
        } else |_| {}
    } else |_| {}
    if (self.cache) |cd| scanCacheStamp(self.t.io, cd, 0, &stamp);
    const newest_u: u128 = @bitCast(stamp.newest_ns);
    const mix: u64 = (stamp.total_size *% 0x9E3779B97F4A7C15) ^ @as(u64, @truncate(newest_u));
    snap +%= mix;
    return snap;
}

fn activitySnapshotCb(opaque_ctx: ?*anyopaque) void {
    const self: *ActivityCtx = @ptrCast(@alignCast(opaque_ctx.?));
    proc_mod.logPrefixSnapshot(self.t, self.prefix);
}

/// `run_command_streaming(..., stall_timeout=180, activity_probe=..., hard_limit=2700)`:
/// a quiet .NET installer still counts as working while its Wine processes
/// use CPU or write files (including winetricks' download cache); 45 min is
/// the absolute backstop. A heartbeat every 30 s makes a genuinely stuck verb
/// visible in real time instead of silently sitting behind a progress bar.
fn runMonitoredVerb(t: *task_mod.Task, argv: []const []const u8, stall: std.Io.Clock.Duration, env: *const std.process.Environ.Map, rc: *const RunCtx) !void {
    const cache = winetricksCachePath(t.alloc, env);
    defer if (cache) |c| t.alloc.free(c);
    var activity = ActivityCtx{ .t = t, .prefix = rc.prefix_path, .cache = cache };
    const monitor = process_mod.StreamMonitor{
        .activity_probe = &activityProbeCb,
        .activity_ctx = &activity,
        .probe_interval = .{ .raw = .fromSeconds(15), .clock = .awake },
        .heartbeat_interval = .{ .raw = .fromSeconds(30), .clock = .awake },
        .hard_limit = .{ .raw = .fromSeconds(2700), .clock = .awake },
        .display_cmd = if (argv.len > 0) argv[argv.len - 1] else "winetricks",
        .snapshot_ctx = &activity,
        .snapshot = &activitySnapshotCb,
    };
    return t.runCommandEnvMonitored(argv, stall, env, null, monitor);
}

fn pathExists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (hay.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Whether the result of a verb is present in the prefix. Used after a
/// reported failure/hang so a component that actually landed is not needlessly
/// uninstalled/reinstalled, and at the end as a final all-components gate.
fn componentInstalled(alloc: std.mem.Allocator, io: Io, rc: *const RunCtx, verb: []const u8) bool {
    if (std.mem.eql(u8, verb, "dotnet48")) return hasDotnet48(alloc, rc, io);
    if (std.mem.eql(u8, verb, "corefonts")) {
        for ([_][]const u8{ "arial.ttf", "times.ttf", "cour.ttf" }) |name| {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const p = std.fmt.bufPrint(&buf, "{s}/drive_c/windows/Fonts/{s}", .{ rc.prefix_path, name }) catch return false;
            if (!pathExists(io, p)) return false;
        }
        return true;
    }
    if (std.mem.eql(u8, verb, "tahoma")) {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "{s}/drive_c/windows/Fonts/tahoma.ttf", .{rc.prefix_path}) catch return false;
        return pathExists(io, p);
    }
    if (std.mem.eql(u8, verb, "vcrun2022")) {
        for ([_][]const u8{ "system32", "syswow64" }) |sub| {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const p = std.fmt.bufPrint(&buf, "{s}/drive_c/windows/{s}/vcruntime140.dll", .{ rc.prefix_path, sub }) catch continue;
            if (pathExists(io, p)) return true;
        }
        return false;
    }
    if (std.mem.eql(u8, verb, "msxml3")) {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "{s}/drive_c/windows/system32/msxml3.dll", .{rc.prefix_path}) catch return false;
        return pathExists(io, p);
    }
    if (std.mem.eql(u8, verb, "msxml6")) {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "{s}/drive_c/windows/system32/msxml6.dll", .{rc.prefix_path}) catch return false;
        return pathExists(io, p);
    }
    if (std.mem.startsWith(u8, verb, "renderer=")) {
        const val = std.mem.trimStart(u8, verb["renderer=".len..], " \t\r\n");
        const got = reg.readValue(alloc, io, rc.prefix_path, "HKCU", "Software\\Wine\\Direct3D", "renderer") orelse return false;
        return switch (got) {
            .str => |s2| containsIgnoreCase(s2, val),
            else => false,
        };
    }
    return false;
}

fn runOneVerb(t: *task_mod.Task, rc: *const RunCtx, c: *const Component) !bool {
    _ = @import("../apps/fonts.zig").prefixTempDir(t.alloc, t.io, rc.prefix_path) catch {};
    var env = try buildWinetricksEnv(t, rc);
    defer env.deinit();

    // every verb starts from a quiet prefix: leftovers from the previous
    // verb are what make Windows Installer queue and the run hang
    stopPrefixWine(t, &env);

    const argv = try buildCommand(t.alloc, c.verb);
    defer t.alloc.free(argv);
    t.logLineFmt("   winetricks {s}", .{c.verb});
    const stall: std.Io.Clock.Duration = .{ .raw = .fromSeconds(180), .clock = .awake };
    const max_attempts: usize = 3;
    var attempts: usize = 1;
    var ok = false;
    while (true) {
        t.last_command_stalled = false;
        var failed = false;
        runMonitoredVerb(t, argv, stall, &env, rc) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            failed = true;
        };
        if (!failed) {
            ok = true;
            break;
        }
        if (t.cancelled()) return error.Cancelled;

        // A verb can finish its install and still report an error/hang while a
        // waiter is being torn down (.NET 4.8 especially). Trust the prefix,
        // not the exit code, when we can verify the component.
        if (componentInstalled(t.alloc, t.io, rc, c.verb)) {
            t.logLineFmt("   winetricks '{s}' reported a problem, but {s} is installed", .{ c.verb, c.display });
            log.warn("winetricks '{s}' reported a problem, but the component is present — continuing", .{c.verb});
            ok = true;
            break;
        }

        const stalled = t.last_command_stalled;
        if (attempts < max_attempts) {
            attempts += 1;
            if (stalled) {
                t.logLineFmt("   winetricks '{s}' is stuck — stopping only this prefix's Wine and restarting it ({d}/{d})…", .{ c.verb, attempts, max_attempts });
                log.warn("winetricks verb '{s}' stalled — restarting it ({d}/{d})", .{ c.verb, attempts, max_attempts });
            } else {
                t.logLineFmt("   winetricks '{s}' failed — stopping this prefix's Wine and retrying it ({d}/{d})…", .{ c.verb, attempts, max_attempts });
                log.warn("winetricks verb '{s}' failed — retrying it ({d}/{d})", .{ c.verb, attempts, max_attempts });
            }
            stopPrefixWine(t, &env);
            continue;
        }
        const how: []const u8 = if (stalled) "still stuck" else "failed";
        t.logLineFmt("   winetricks '{s}' is required for Affinity and {s} after {d} attempts", .{ c.verb, how, attempts });
        log.warn("winetricks required verb '{s}' {s} after {d} attempts", .{ c.verb, how, attempts });
        break;
    }
    return ok;
}

/// One verb as a task step. Failure is logged and the plan goes on.
fn runVerbStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    const c: *const Component = @ptrCast(@alignCast(ctx.?));
    const rc = rcOf(t);
    t.logLineFmt("   Installing {s}…", .{c.display});

    // The fonts go in directly; winetricks only if that fails. An installed
    // font family is skipped first, like the one-click's component loop —
    // winetricks waits for Wine to shut down after each font family and
    // starts it again for every registry value (two regedit runs per name,
    // ~90 s for corefonts); the direct path is two regedit runs in all.
    const fonts_mod = @import("../apps/fonts.zig");
    if (fonts_mod.defsFor(c.verb)) |def| {
        if (fonts_mod.verbsLogged(t.alloc, t.io, rc, def)) {
            t.logLineFmt("   {s} is already installed", .{c.display});
            return;
        }
        var wbuf: [std.fs.max_path_bytes]u8 = undefined;
        const wine_bin = prefixWinePath(rc, &wbuf);
        if (wine_bin) |wb| {
            if (Io.Dir.cwd().access(t.io, wb, .{})) |_| {
                if (fonts_mod.installFontVerb(t, rc, wb, c.verb)) return;
            } else |_| {}
        }
        t.logLine("   falling back to winetricks for the fonts");
    }

    const ok = try runOneVerb(t, rc, c);
    if (!ok) {
        t.logLineFmt("   {s} is required for Affinity and could not be installed", .{c.display});
        return error.Failed;
    }
}

/// MSXML 3 and 6 share one display row in the plans; run both verbs.
fn runMsxmlStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    for ([_]*const Component{ &msxml3, &msxml6 }) |c| {
        t.logLineFmt("   Installing {s}…", .{c.display});
        if (!(try runOneVerb(t, rc, c))) {
            t.logLineFmt("   {s} is required for Affinity and could not be installed", .{c.display});
            return error.Failed;
        }
    }
}

/// The prefix gets bootstrapped before the first verb touches it
/// (`wineboot -u` from the prefix's own build).
fn bootstrapPrefix(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = prefixWinePath(rc, &wbuf) orelse return error.Failed;
    var env = try buildEnvMap(t.alloc, rc, wine_bin);
    defer env.deinit();
    stopPrefixWine(t, &env);
    var bbuf: [std.fs.max_path_bytes]u8 = undefined;
    const boot = std.fmt.bufPrint(&bbuf, "{s}/wineboot", .{std.fs.path.dirname(wine_bin).?}) catch return error.Failed;
    const argv = [_][]const u8{ boot, "-u" };
    try t.runCommandEnv(&argv, .{ .raw = .fromSeconds(300), .clock = .awake }, &env, null);
}


/// `_finish_wine_configuration`: after the winetricks verbs — ensure the
/// Vulkan renderer, set Windows 11, apply the Wine dark theme, and verify
/// .NET 4.8 is registered in the prefix (missing it makes Affinity's
/// SetupUI crash; setup aborts like the Python).
fn finishWineConfigStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    ensureVulkanRenderer(t, rc) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: could not ensure the Vulkan renderer ({s})", .{@errorName(err)});
    };
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = prefixWinePath(rc, &wbuf) orelse return error.NoWine;
    var env = try buildEnvMap(t.alloc, rc, wine_bin);
    defer env.deinit();
    stopPrefixWine(t, &env);
    const cfg_dir = std.fs.path.dirname(wine_bin) orelse ".";
    var cbuf: [std.fs.max_path_bytes]u8 = undefined;
    const winecfg = std.fmt.bufPrint(&cbuf, "{s}/winecfg", .{cfg_dir}) catch "winecfg";
    const cfg_argv = [_][]const u8{ winecfg, "-v", "win11" };
    t.runBestEffort(&cfg_argv, .{ .raw = .fromSeconds(120), .clock = .awake }, &env);
    t.logLine("   setting Windows version to 11…");
    t.logLine("   Windows version set to 11");

    // Wine dark theme: download the .reg into the prefix and run regedit.
    t.logLine("   applying Wine dark theme…");
    const theme_file = try std.fmt.allocPrint(t.alloc, "{s}/wine-dark-theme.reg", .{rc.prefix_path});
    defer Io.Dir.cwd().deleteFile(t.io, theme_file) catch {};
    const theme_url = "https://raw.githubusercontent.com/seapear/AffinityOnLinux/refs/heads/main/Auxiliary/Other/wine-dark-theme.reg";
    if (fetch.download(t.alloc, t.io, theme_url, theme_file, &t.cancel_flag, .{ .ctx = @ptrCast(t), .onBytes = &fetchProgress })) |_| {
        var rbuf: [std.fs.max_path_bytes]u8 = undefined;
        const regedit = std.fmt.bufPrint(&rbuf, "{s}/regedit", .{cfg_dir}) catch "regedit";
        const reg_argv = [_][]const u8{ regedit, theme_file };
        t.runBestEffort(&reg_argv, .{ .raw = .fromSeconds(120), .clock = .awake }, &env);
        Io.Dir.cwd().deleteFile(t.io, theme_file) catch {};
        t.logLine("   dark theme applied");
    } else |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: dark theme could not be downloaded ({s})", .{@errorName(err)});
    }

    if (!hasDotnet48(t.alloc, rc, t.io)) {
        t.logLine("   .NET Framework 4.8 is not installed in the Wine prefix.");
        t.logLine("   Affinity's SetupUI.exe crashes without it, which matches the JIT/debugger failures seen on Ubuntu.");
        const d = distro_mod.detect(t.alloc, t.io) catch distro_mod.Distro{};
        if (std.mem.eql(u8, d.id, "ubuntu") or std.mem.eql(u8, d.id, "linuxmint") or
            std.mem.eql(u8, d.id, "zorin") or std.mem.eql(u8, d.id, "pop") or
            std.mem.indexOf(u8, d.id_like, "ubuntu") != null)
        {
            t.logLine("   Ubuntu-family systems use Wine 12.0-rc1 by default; if winetricks stalls, switch to Wine 11.21 and try again.");
        }
        t.logLine("   aborting before launching the Affinity installer.");
        return error.Failed;
    }
    // Every required Windows component must really be present; a missing
    // runtime would leave Affinity broken even though the install "finished".
    var missing_any = false;
    for ([_][]const u8{ "corefonts", "vcrun2022", "msxml3", "msxml6", "tahoma" }) |verb| {
        if (!componentInstalled(t.alloc, t.io, rc, verb)) {
            t.logLineFmt("   required Windows component '{s}' is missing from the prefix", .{verb});
            log.warn("prefix {s}: required component '{s}' missing at final verification", .{ rc.prefix_path, verb });
            missing_any = true;
        }
    }
    if (missing_any) {
        t.logLine("   aborting before launching the Affinity installer.");
        return error.Failed;
    }
    t.logLine("   Wine configuration completed");
}


fn fetchProgress(opaque_ctx: ?*anyopaque, done: u64, total_opt: ?u64) void {
    const t: *task_mod.Task = @ptrCast(@alignCast(opaque_ctx.?));
    if (total_opt) |total| if (total > 0) t.stepProgress(@as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(total)));
}

/// Task steps, one per display row of the plans.

/// `set_windows11_renderer` button: Windows 11 plus an explicit Vulkan or
/// OpenGL renderer choice (the Python dialog asked the user; here it is an
/// engine prompt so CLI and GUI both get the same question).
fn setWindows11RendererStep(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = prefixWinePath(rc, &wbuf) orelse return error.Failed;
    const renderer_value: []const u8 = blk: {
        if (rc.renderer_override) |choice| {
            break :blk switch (choice) {
                0 => "vulkan",
                1 => "gl",
                else => "gdi",
            };
        }
        const answer = t.askPrompt(
            .question,
            "Select Renderer",
            "Choose the graphics renderer Affinity should use. Vulkan is recommended (vkd3d-proton/DXVK need it).",
            &.{ "Vulkan (Recommended)", "OpenGL", "GDI (Fallback)" },
            0,
        );
        if (answer.kind == .cancelled) return error.Cancelled;
        break :blk if (answer.eqlStr("OpenGL")) "gl" else if (answer.eqlStr("GDI (Fallback)")) "gdi" else "vulkan";
    };
    var env = try buildEnvMap(t.alloc, rc, wine_bin);
    defer env.deinit();
    stopPrefixWine(t, &env);
    const cfg_dir = std.fs.path.dirname(wine_bin) orelse ".";
    var cbuf: [std.fs.max_path_bytes]u8 = undefined;
    const winecfg = std.fmt.bufPrint(&cbuf, "{s}/winecfg", .{cfg_dir}) catch "winecfg";
    const cfg_argv = [_][]const u8{ winecfg, "-v", "win11" };
    t.runBestEffort(&cfg_argv, .{ .raw = .fromSeconds(120), .clock = .awake }, &env);
    t.logLine("   Windows version set to 11");
    const reg_argv = [_][]const u8{
        wine_bin, "reg", "add", "HKCU\\Software\\Wine\\Direct3D",
        "/v", "renderer", "/d", renderer_value, "/f",
    };
    var set_ok = true;
    t.runCommandEnv(&reg_argv, .{ .raw = .fromSeconds(120), .clock = .awake }, &env, null) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        set_ok = false;
    };
    if (!set_ok) {
        // Python fallback: winetricks renderer=<vulkan|opengl|gdi>
        const verb = if (std.mem.eql(u8, renderer_value, "gl")) "renderer=opengl" else if (std.mem.eql(u8, renderer_value, "gdi")) "renderer=gdi" else "renderer=vulkan";
        const argv_wt = buildCommand(t.alloc, verb) catch null;
        if (argv_wt) |wargv| {
            defer t.alloc.free(wargv);
            t.runCommandEnv(wargv, .{ .raw = .fromSeconds(600), .clock = .awake }, &env, null) catch |err| {
                if (err == error.Cancelled) return error.Cancelled;
                t.logLineFmt("   warning: winetricks renderer fallback failed ({s})", .{@errorName(err)});
            };
        }
    }
    var sbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wineserver = std.fmt.bufPrint(&sbuf, "{s}/wineserver", .{cfg_dir}) catch "wineserver";
    const wait_argv = [_][]const u8{ wineserver, "-w" };
    t.runBestEffort(&wait_argv, .{ .raw = .fromSeconds(60), .clock = .awake }, &env);
    // Verify it actually landed in the registry (Python checks and retries once).
    const want_ok = blk: {
        const v = reg.readValue(t.alloc, t.io, rc.prefix_path, "HKCU", "Software\\Wine\\Direct3D", "renderer") orelse break :blk false;
        break :blk switch (v) {
            .str => |s2| (std.mem.eql(u8, renderer_value, "vulkan") and std.mem.indexOf(u8, s2, "vulkan") != null) or
                (std.mem.eql(u8, renderer_value, "gl") and (std.mem.indexOf(u8, s2, "gl") != null or std.mem.indexOf(u8, s2, "opengl") != null)) or
                (std.mem.eql(u8, renderer_value, "gdi") and std.mem.indexOf(u8, s2, "gdi") != null) or
                std.mem.eql(u8, s2, renderer_value),
            else => false,
        };
    };
    if (!want_ok) {
        t.runCommandEnv(&reg_argv, .{ .raw = .fromSeconds(120), .clock = .awake }, &env, null) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
        };
        t.runBestEffort(&wait_argv, .{ .raw = .fromSeconds(60), .clock = .awake }, &env);
    } else {
        t.logLineFmt("   {s} renderer verified in registry", .{renderer_value});
    }
    t.logLineFmt("   Renderer set to {s}", .{renderer_value});
}

pub const steps = struct {
    pub const bootstrap_prefix = task_mod.Step{
        .name = "Create the prefix",
        .kind = .real,
        .expected_s = 60,
        .run = &bootstrapPrefix,
    };
    pub const dotnet48_step = task_mod.Step{
        .name = ".NET 4.8 runtime",
        .kind = .real,
        .expected_s = 360,
        .run = &runVerbStep,
        .ctx = &dotnet48,
    };
    pub const corefonts_step = task_mod.Step{
        .name = "Core fonts",
        .kind = .real,
        .expected_s = 10,
        .run = &runVerbStep,
        .ctx = &corefonts,
    };
    pub const vcrun2022_step = task_mod.Step{
        .name = "VC++ 2022 runtime",
        .kind = .real,
        .expected_s = 20,
        .run = &runVerbStep,
        .ctx = &vcrun2022,
    };
    pub const msxml_step = task_mod.Step{
        .name = "MSXML 3 and 6",
        .kind = .real,
        .expected_s = 25,
        .run = &runMsxmlStep,
    };
    pub const tahoma_step = task_mod.Step{
        .name = "Tahoma font",
        .kind = .real,
        .expected_s = 8,
        .run = &runVerbStep,
        .ctx = &tahoma,
    };
    pub const renderer_step = task_mod.Step{
        .name = "Vulkan renderer setting",
        .kind = .real,
        .expected_s = 8,
        .run = &ensureRendererStep,
    };
    pub const crypt32_step = task_mod.Step{
        .name = "Ensure builtin crypt32",
        .kind = .real,
        .expected_s = 10,
        .run = &repairCrypt32Step,
    };
    pub const finish_config = task_mod.Step{
        .name = "Finish Wine configuration",
        .kind = .real,
        .expected_s = 30,
        .run = &finishWineConfigStep,
    };
    pub const windows11_renderer = task_mod.Step{
        .name = "Set Windows 11 and renderer",
        .kind = .real,
        .expected_s = 30,
        .run = &setWindows11RendererStep,
    };
};

// ------------------------------------------------------------- tests -----

const testing = std.testing;

test "component table matches the Python's WINETRICKS_COMPONENTS" {
    // order matters (the plan order), and crypt32 is deliberately absent
    const want = [_][]const u8{ "dotnet48", "corefonts", "vcrun2022", "msxml3", "msxml6", "tahoma", "renderer=vulkan" };
    try testing.expectEqual(want.len, components.len);
    for (components, want) |c, w| try testing.expectEqualStrings(w, c.verb);
    for (components) |c| try testing.expect(!std.mem.eql(u8, c.verb, "crypt32"));
}

test "buildCommand forces everything but the dotnet chain" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const d = try buildCommand(a, "dotnet48");
    try testing.expectEqualStrings("winetricks", d[0]);
    try testing.expectEqualStrings("dotnet48", d[d.len - 1]);
    for (d) |arg| try testing.expect(!std.mem.eql(u8, arg, "--force"));

    const f = try buildCommand(a, "corefonts");
    var has_force = false;
    for (f) |arg| has_force = has_force or std.mem.eql(u8, arg, "--force");
    try testing.expect(has_force);

    const r = try buildCommand(a, "renderer=vulkan");
    try testing.expectEqualStrings("renderer=vulkan", r[r.len - 1]);
    var r_force = false;
    for (r) |arg| r_force = r_force or std.mem.eql(u8, arg, "--force");
    try testing.expect(r_force); // verb = "renderer", not in skip_force
}

test "env map inherits the host env and pins the prefix wine" {
    const entries = [_][*:0]const u8{
        "PATH=/usr/bin:/bin",
        "DISPLAY=:1",
        "WINEDLLOVERRIDES=winemenubuilder=",
        "HOME=/home/tester",
    };
    const rc = RunCtx{
        .prefix_path = "/tmp/pfx",
        .environ_entries = &entries,
    };
    var env = try buildEnvMap(testing.allocator, &rc, "/tmp/pfx/ElementalWarriorWine/bin/wine");
    defer env.deinit();
    try testing.expectEqualStrings("/tmp/pfx", env.get("WINEPREFIX").?);
    try testing.expectEqualStrings("none", env.get("WINETRICKS_GUI").?);
    try testing.expectEqualStrings(":1", env.get("DISPLAY").?); // inherited, not forced to :0
    try testing.expectEqualStrings("/home/tester", env.get("HOME").?); // inherited
    // user override kept, the two required ones appended
    try testing.expectEqualStrings("winemenubuilder=;mscoree=;mshtml=", env.get("WINEDLLOVERRIDES").?);
    try testing.expectEqualStrings("/tmp/pfx/ElementalWarriorWine/bin/wine", env.get("WINE").?);
    try testing.expectEqualStrings("/tmp/pfx/ElementalWarriorWine/bin:/usr/bin:/bin", env.get("PATH").?);
    try testing.expectEqualStrings("/tmp/pfx/ElementalWarriorWine/bin/wineserver", env.get("WINESERVER").?);

    // no prefix build → no WINE pinning
    var env2 = try buildEnvMap(testing.allocator, &rc, null);
    defer env2.deinit();
    try testing.expect(env2.get("WINE") == null);

    // empty host env: DISPLAY defaults to :0
    const rc3 = RunCtx{ .prefix_path = "/tmp/pfx" };
    var env3 = try buildEnvMap(testing.allocator, &rc3, null);
    defer env3.deinit();
    try testing.expectEqualStrings(":0", env3.get("DISPLAY").?);
}

test "hasDotnet48 reads the registered runtime out of system.reg" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    // scratch prefix
    var tmp: [64]u8 = undefined;
    const seed: u64 = @intCast(std.Io.Timestamp.now(testing.io, .awake).nanoseconds & 0xffff);
    const dir = try std.fmt.bufPrint(&tmp, "/tmp/aol-pfx-test-{d}", .{seed});
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().createDirPath(io, dir);
    const rc = RunCtx{ .prefix_path = try a.dupe(u8, dir) };

    try testing.expect(!hasDotnet48(a, &rc, io)); // no file at all

    var f = try Io.Dir.cwd().createFile(io, try std.fmt.allocPrint(a, "{s}/system.reg", .{dir}), .{ .truncate = true });
    defer f.close(io);
    const sample =
        "[Software\\\\Microsoft\\\\Windows\\\\CurrentVersion]\n" ++
        "\"Thing\"=\"x\"\n\n" ++
        "[Software\\\\Microsoft\\\\NET Framework Setup\\\\NDP\\\\v4\\\\Full]\n" ++
        "\"Install\"=dword:00000001\n" ++
        "\"Release\"=dword:00080e18\n" ++
        "\"Version\"=\"4.8.04084\"\n\n" ++
        "[Software\\\\Wow6432Node\\\\Whatever]\n";
    try f.writeStreamingAll(io, sample);
    try testing.expect(hasDotnet48(a, &rc, io));

    // same key but not installed
    const sample2 =
        "[Software\\\\Wow6432Node\\\\Microsoft\\\\NET Framework Setup\\\\NDP\\\\v4\\\\Full]\n" ++
        "\"Install\"=dword:00000000\n" ++
        "\"Version\"=\"4.7\"\n";
    var f2 = try Io.Dir.cwd().createFile(io, try std.fmt.allocPrint(a, "{s}/system.reg", .{dir}), .{ .truncate = true });
    defer f2.close(io);
    try f2.writeStreamingAll(io, sample2);
    try testing.expect(!hasDotnet48(a, &rc, io));
}
