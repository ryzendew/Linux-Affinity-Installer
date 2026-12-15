//! Every way a prefix can be run, as a copyable command (port of
//! commands.py). Each entry carries argv + env for running and a shell
//! line built from the same data so the thing copied is the thing run.

const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;

pub const EnvVar = struct { name: []const u8, value: []const u8 };

/// Affinity deadlocks at startup when OpenCL initialises on a real GPU on
/// Wine 11.11–11.18; the patch set fixes it from 11.19.
pub const AFFINITY_ENV = [_]EnvVar{.{ .name = "WINEDLLOVERRIDES", .value = "opencl=d" }};
pub const OPENCL_DEADLOCK = struct { low: [2]u32, high: [2]u32 }{ .low = .{ 11, 11 }, .high = .{ 11, 19 } };

pub fn wineBuildVersion(name: []const u8) ?[2]u32 {
    const at = std.mem.indexOf(u8, name, "wine-") orelse return null;
    var i = at + 5;
    const maj_start = i;
    while (i < name.len and name[i] >= '0' and name[i] <= '9') i += 1;
    if (i == maj_start or i >= name.len or name[i] != '.') return null;
    const maj = std.fmt.parseInt(u32, name[maj_start..i], 10) catch return null;
    i += 1;
    const min_start = i;
    while (i < name.len and name[i] >= '0' and name[i] <= '9') i += 1;
    if (i == min_start) return null;
    const min = std.fmt.parseInt(u32, name[min_start..i], 10) catch return null;
    return .{ maj, min };
}

fn tupleLT(a: [2]u32, b: [2]u32) bool {
    if (a[0] != b[0]) return a[0] < b[0];
    return a[1] < b[1];
}

/// Environment Affinity is launched with on this Wine build.
pub fn affinityEnv(alloc: std.mem.Allocator, build: []const u8) ![]EnvVar {
    const version = wineBuildVersion(build);
    const deadlock = if (version) |v|
        !tupleLT(v, OPENCL_DEADLOCK.low) and tupleLT(v, OPENCL_DEADLOCK.high)
    else
        true; // unknown (system wine) keeps OpenCL off
    if (!deadlock) return try alloc.alloc(EnvVar, 0);
    const out = try alloc.alloc(EnvVar, 1);
    out[0] = AFFINITY_ENV[0];
    return out;
}

pub const VULKAN_ENV = [_]EnvVar{
    .{ .name = "WINEDEBUG", .value = "-all" },
    .{ .name = "DXVK_ASYNC", .value = "0" },
    .{ .name = "DXVK_CONFIG", .value = "d3d9.deferSurfaceCreation = True; d3d9.shaderModel = 1" },
    .{ .name = "DXVK_LOG_LEVEL", .value = "none" },
    .{ .name = "VKD3D_DEBUG", .value = "none" },
    .{ .name = "VKD3D_FEATURE_LEVEL", .value = "12_1" },
    .{ .name = "VKD3D_SHADER_DEBUG", .value = "none" },
    .{ .name = "VKD3D_SHADER_MODEL", .value = "6_5" },
};
pub const D3D12_OVERRIDES = "d3d12=n,b;d3d12core=n,b";

/// Renderer setting from `<prefix>/user.reg`, or null.
pub fn rendererSetting(ctx: *const Ctx, prefix: []const u8) ?[]const u8 {
    const reg_path = ctx.path("{s}/user.reg", .{prefix}) catch return null;
    const text = ctx.readFileOrNull(reg_path, 16 * 1024 * 1024) orelse return null;
    const want = "software\\\\wine\\\\direct3d";
    var inside = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len > 0 and line[0] == '[') {
            const close = std.mem.indexOfScalar(u8, line, ']') orelse continue;
            if (close <= 1) {
                inside = false;
                continue;
            }
            const body = line[1..close];
            var lbuf: [128]u8 = undefined;
            const n = @min(body.len, lbuf.len);
            const section = std.ascii.lowerString(lbuf[0..n], body[0..n]);
            inside = std.mem.eql(u8, section, want);
            continue;
        }
        if (!inside) continue;
        if (line.len < 5 or line[0] != '"') continue;
        const q = std.mem.indexOfScalarPos(u8, line, 1, '"') orelse continue;
        const key = line[1..q];
        if (!std.ascii.eqlIgnoreCase(key, "renderer")) continue;
        const rest = std.mem.trimStart(u8, line[q + 1 ..], " \t");
        if (rest.len < 3 or rest[0] != '=') continue;
        const vstart = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse continue;
        const vend = std.mem.indexOfScalarPos(u8, rest, vstart + 1, '"') orelse continue;
        return rest[vstart + 1 .. vend];
    }
    return null;
}

/// The installer's Vulkan runtime environment for a prefix on the Vulkan
/// renderer (or with none set, which the installer treats as Vulkan).
pub fn runtimeEnv(alloc: std.mem.Allocator, ctx: *const Ctx, prefix: []const u8, session_type_opt: ?[]const u8, nvidia_opt: ?bool) ![]EnvVar {
    const chosen_raw = rendererSetting(ctx, prefix) orelse "vulkan";
    if (!std.ascii.eqlIgnoreCase(chosen_raw, "vulkan")) return try alloc.alloc(EnvVar, 0);
    const session = session_type_opt orelse (ctx.getenv("XDG_SESSION_TYPE") orelse "");
    const nvidia = nvidia_opt orelse ctx.exists("/proc/driver/nvidia");
    var out: std.ArrayList(EnvVar) = .empty;
    try out.appendSlice(alloc, &VULKAN_ENV);
    try out.append(alloc, .{ .name = "WINEDLLOVERRIDES", .value = D3D12_OVERRIDES });
    if (std.ascii.eqlIgnoreCase(session, "wayland")) {
        try out.append(alloc, .{ .name = "VKD3D_DISABLE_EXTENSIONS", .value = "VK_KHR_present_id,VK_KHR_present_wait" });
        if (nvidia) try out.append(alloc, .{ .name = "VKD3D_CONFIG", .value = "swapchain_legacy" });
    } else {
        try out.append(alloc, .{ .name = "VKD3D_DISABLE_EXTENSIONS", .value = "VK_KHR_present_id" });
    }
    return out.items;
}

fn setVar(list: *std.ArrayList(EnvVar), alloc: std.mem.Allocator, name: []const u8, value: []const u8) !void {
    for (list.items) |*v| {
        if (std.mem.eql(u8, v.name, name)) {
            v.value = value;
            return;
        }
    }
    try list.append(alloc, .{ .name = name, .value = value });
}

fn getVar(list: []const EnvVar, name: []const u8) ?[]const u8 {
    for (list) |v| if (std.mem.eql(u8, v.name, name)) return v.value;
    return null;
}

/// Everything Affinity in this prefix is launched with on this build:
/// WINEPREFIX, the Vulkan runtime environment and the OpenCL guard, with
/// the DLL overrides joined rather than one replacing the other.
pub fn launchEnv(alloc: std.mem.Allocator, ctx: *const Ctx, prefix: []const u8, build: []const u8, session_type_opt: ?[]const u8, nvidia_opt: ?bool) ![]EnvVar {
    var out: std.ArrayList(EnvVar) = .empty;
    try out.append(alloc, .{ .name = "WINEPREFIX", .value = prefix });
    const rt = try runtimeEnv(alloc, ctx, prefix, session_type_opt, nvidia_opt);
    for (rt) |v| try setVar(&out, alloc, v.name, v.value);
    const guard = try affinityEnv(alloc, build);
    for (guard) |v| {
        if (std.mem.eql(u8, v.name, "WINEDLLOVERRIDES")) {
            if (getVar(out.items, "WINEDLLOVERRIDES")) |existing| {
                const joined = try std.fmt.allocPrint(alloc, "{s};{s}", .{ existing, v.value });
                try setVar(&out, alloc, v.name, joined);
                continue;
            }
        }
        try setVar(&out, alloc, v.name, v.value);
    }
    return out.items;
}

pub const Command = struct {
    group: []const u8,
    label: []const u8,
    detail: []const u8,
    argv: [][]const u8,
    env: []EnvVar,
    risky: bool = false,

    pub fn shell(self: Command, alloc: std.mem.Allocator) ![]const u8 {
        // sort env keys alphabetically, shell-quote values
        const sorted = try alloc.dupe(EnvVar, self.env);
        std.mem.sort(EnvVar, sorted, {}, struct {
            fn lt(_: void, a: EnvVar, b: EnvVar) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lt);
        var out: std.ArrayList(u8) = .empty;
        for (sorted) |v| {
            if (out.items.len > 0) try out.append(alloc, ' ');
            try out.appendSlice(alloc, v.name);
            try out.append(alloc, '=');
            try appendShellQuote(&out, alloc, v.value);
        }
        for (self.argv) |a| {
            if (out.items.len > 0) try out.append(alloc, ' ');
            try appendShellQuote(&out, alloc, a);
        }
        return out.items;
    }
};

fn appendShellQuote(out: *std.ArrayList(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    var safe = s.len > 0;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == '/' or c == ':' or c == '=' or c == '+' or c == ',')) {
            safe = false;
            break;
        }
    }
    if (safe) {
        try out.appendSlice(alloc, s);
        return;
    }
    try out.append(alloc, '\'');
    for (s) |c| {
        try out.append(alloc, c);
        if (c == '\'') try out.append(alloc, '\'');
    }
    try out.append(alloc, '\'');
}

fn pathExecutable(ctx: *const Ctx, p: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(ctx.io, p, .{}) catch return false;
    if (st.kind != .file) return false;
    // mode check: owner/group/other executable bit
    const mode = st.permissions.toMode();
    return (mode & 0o111) != 0;
}

pub fn which(ctx: *const Ctx, alloc: std.mem.Allocator, name: []const u8) !?[]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        if (pathExecutable(ctx, name)) return try alloc.dupe(u8, name);
        return null;
    }
    const paths = ctx.getenv("PATH") orelse "/usr/bin:/bin";
    var it = std.mem.splitScalar(u8, paths, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, name });
        if (pathExecutable(ctx, candidate)) return candidate;
    }
    return null;
}

pub fn wineBuilds(ctx: *const Ctx, alloc: std.mem.Allocator, prefix: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var dir = std.Io.Dir.cwd().openDir(ctx.io, prefix, .{ .iterate = true }) catch return out.items;
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (it.next(ctx.io) catch null) |e| {
        if (e.kind != .directory and e.kind != .sym_link) continue;
        const wine = try std.fmt.allocPrint(alloc, "{s}/{s}/bin/wine", .{ prefix, e.name });
        if (!pathExecutable(ctx, wine)) continue;
        try out.append(alloc, try alloc.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return out.items;
}

pub const WineBin = struct { label: []const u8, path: []const u8 };

pub fn wineBinaries(ctx: *const Ctx, alloc: std.mem.Allocator, prefix: []const u8) ![]WineBin {
    var out: std.ArrayList(WineBin) = .empty;
    const builds = try wineBuilds(ctx, alloc, prefix);
    for (builds) |name| {
        const binary = try std.fmt.allocPrint(alloc, "{s}/{s}/bin/wine", .{ prefix, name });
        if (pathExecutable(ctx, binary)) try out.append(alloc, .{ .label = name, .path = binary });
    }
    if (try which(ctx, alloc, "wine")) |sys| {
        try out.append(alloc, .{ .label = "system wine (wined3d fallback -- not comparable)", .path = sys });
    }
    return out.items;
}

pub fn forPrefix(ctx: *const Ctx, alloc: std.mem.Allocator, prefix: []const u8) ![]Command {
    const app = try std.fmt.allocPrint(alloc, "{s}/drive_c/Program Files/Affinity/Affinity", .{prefix});
    var out: std.ArrayList(Command) = .empty;
    const base_env = [_]EnvVar{.{ .name = "WINEPREFIX", .value = prefix }};

    const launchers = [_]struct { exe: []const u8, label: []const u8, detail: []const u8 }{
        .{ .exe = "AffinityHook.exe", .label = "Affinity, with plugins", .detail = "Starts Affinity through the plugin hook, so AffinityPluginLoader and WineFix load. This is what the desktop entry uses." },
        .{ .exe = "Affinity.exe", .label = "Affinity, no plugins", .detail = "Starts Affinity directly. Use this to find out whether a problem belongs to Affinity or to the plugins." },
        .{ .exe = "affinity-on-linux.exe", .label = "Affinity, as the file manager starts it", .detail = "The handler a double-clicked document goes through: converts the path, serialises launches, and hands warm documents to a running instance." },
    };
    const bins = try wineBinaries(ctx, alloc, prefix);
    for (launchers) |l| {
        const exe = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ app, l.exe });
        if (!ctx.fileExists(exe)) continue;
        for (bins) |b| {
            const argv = try alloc.alloc([]const u8, 2);
            argv[0] = b.path;
            argv[1] = exe;
            try out.append(alloc, .{
                .group = try std.fmt.allocPrint(alloc, "Affinity ({s})", .{b.label}),
                .label = l.label,
                .detail = l.detail,
                .argv = argv,
                .env = try launchEnv(alloc, ctx, prefix, b.label, null, null),
            });
        }
    }

    const tools = [_]struct { bin: []const u8, label: []const u8, detail: []const u8, risky: bool }{
        .{ .bin = "winecfg", .label = "Wine configuration", .detail = "Drives, graphics, DLL overrides and Windows version.", .risky = false },
        .{ .bin = "regedit", .label = "Registry editor", .detail = "Where the DLL overrides and the DPI setting actually live.", .risky = false },
        .{ .bin = "winefile", .label = "Wine file manager", .detail = "Browse the prefix as Windows sees it.", .risky = false },
        .{ .bin = "wineboot", .label = "Restart the prefix", .detail = "Re-runs prefix initialisation. Closes anything running in it.", .risky = true },
        .{ .bin = "winedbg", .label = "Wine debugger", .detail = "Attach to a hung Affinity: 'attach 0x<pid>', 'bt all', 'detach'.", .risky = false },
    };
    for (bins) |b| {
        const wine_dir = std.fs.path.dirname(b.path) orelse continue;
        for (tools) |tool| {
            const binary = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ wine_dir, tool.bin });
            if (!ctx.fileExists(binary)) continue;
            const argv = try alloc.alloc([]const u8, 1);
            argv[0] = binary;
            var env = try alloc.alloc(EnvVar, 1);
            env[0] = base_env[0];
            try out.append(alloc, .{
                .group = try std.fmt.allocPrint(alloc, "Wine tools ({s})", .{b.label}),
                .label = tool.label,
                .detail = tool.detail,
                .argv = argv,
                .env = env,
                .risky = tool.risky,
            });
        }
        const server = try std.fmt.allocPrint(alloc, "{s}/wineserver", .{wine_dir});
        if (ctx.fileExists(server)) {
            const argv = try alloc.alloc([]const u8, 2);
            argv[0] = server;
            argv[1] = "-k";
            const env = try alloc.alloc(EnvVar, 1);
            env[0] = base_env[0];
            try out.append(alloc, .{
                .group = try std.fmt.allocPrint(alloc, "Wine tools ({s})", .{b.label}),
                .label = "Shut the prefix down",
                .detail = "wineserver -k. Ends every process in this prefix, including anything unsaved. The orderly way to stop it -- kill -9 on wineserver orphans the prefix's services.",
                .argv = argv,
                .env = env,
                .risky = true,
            });
        }
    }

    if (try which(ctx, alloc, "winetricks")) |wt| {
        const argv = try alloc.alloc([]const u8, 1);
        argv[0] = wt;
        const env = try alloc.alloc(EnvVar, 1);
        env[0] = base_env[0];
        try out.append(alloc, .{ .group = "Other", .label = "Winetricks", .detail = "Install redistributables and fonts into this prefix.", .argv = argv, .env = env });
    }
    const opener = (try which(ctx, alloc, "xdg-open")) orelse "xdg-open";
    const open_argv = try alloc.alloc([]const u8, 2);
    open_argv[0] = opener;
    open_argv[1] = try alloc.dupe(u8, prefix);
    try out.append(alloc, .{
        .group = "Other",
        .label = "Open the prefix directory",
        .detail = "The prefix itself, in your file manager.",
        .argv = open_argv,
        .env = try alloc.alloc(EnvVar, 0),
    });
    return out.items;
}

const testing = std.testing;

test "wine build version and OpenCL affinity env" {
    try testing.expectEqual(@as(?[2]u32, .{ 11, 16 }), wineBuildVersion("ElementalWarrior-wine-11.16"));
    try testing.expectEqual(@as(?[2]u32, null), wineBuildVersion("system wine"));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try affinityEnv(a, "ElementalWarrior-wine-11.16");
    try testing.expectEqual(@as(usize, 1), old.len);
    try testing.expectEqualStrings("opencl=d", old[0].value);
    const fixed = try affinityEnv(a, "ElementalWarrior-wine-11.19");
    try testing.expectEqual(@as(usize, 0), fixed.len);
    const unknown = try affinityEnv(a, "system wine (wined3d fallback -- not comparable)");
    try testing.expectEqual(@as(usize, 1), unknown.len);
}

test "runtime env follows renderer and session" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = "/tmp/aol-cmd-test";
    std.Io.Dir.cwd().deleteTree(testing.io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, dir);
    defer std.Io.Dir.cwd().deleteTree(testing.io, dir) catch {};
    const ctx = Ctx{ .alloc = a, .io = testing.io, .home = dir, .environ = &.{} };
    const pfx = dir ++ "/prefix";
    try ctx.makeDir(pfx);
    try ctx.writeFile(pfx ++ "/user.reg", "WINE REGISTRY Version 2\n\n[Software\\\\Wine\\\\Direct3D] 1700000000\n\"renderer\"=\"vulkan\"\n", null);

    const env_wl = try runtimeEnv(a, &ctx, pfx, "wayland", false);
    try testing.expectEqualStrings("VK_KHR_present_id,VK_KHR_present_wait", getVar(env_wl, "VKD3D_DISABLE_EXTENSIONS").?);
    try testing.expectEqualStrings(D3D12_OVERRIDES, getVar(env_wl, "WINEDLLOVERRIDES").?);
    try testing.expect(getVar(env_wl, "VKD3D_CONFIG") == null);

    const env_wl_nv = try runtimeEnv(a, &ctx, pfx, "wayland", true);
    try testing.expectEqualStrings("swapchain_legacy", getVar(env_wl_nv, "VKD3D_CONFIG").?);

    const env_x11 = try runtimeEnv(a, &ctx, pfx, "x11", true);
    try testing.expectEqualStrings("VK_KHR_present_id", getVar(env_x11, "VKD3D_DISABLE_EXTENSIONS").?);
    try testing.expect(getVar(env_x11, "VKD3D_CONFIG") == null);

    const launch = try launchEnv(a, &ctx, pfx, "ElementalWarrior-wine-11.16", "x11", false);
    try testing.expectEqualStrings(D3D12_OVERRIDES ++ ";opencl=d", getVar(launch, "WINEDLLOVERRIDES").?);
    try testing.expectEqualStrings(pfx, getVar(launch, "WINEPREFIX").?);

    // gl renderer → empty runtime env
    try ctx.writeFile(pfx ++ "/user.reg", "[Software\\\\Wine\\\\Direct3D] 1\n\"renderer\"=\"gl\"\n", null);
    const env_gl = try runtimeEnv(a, &ctx, pfx, "wayland", true);
    try testing.expectEqual(@as(usize, 0), env_gl.len);
}

test "command shell quoting" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = try a.alloc([]const u8, 2);
    argv[0] = "/bin/echo";
    argv[1] = "a b";
    const env = try a.alloc(EnvVar, 1);
    env[0] = .{ .name = "X", .value = "y z" };
    const cmd = Command{ .group = "g", .label = "l", .detail = "d", .argv = argv, .env = env };
    try testing.expectEqualStrings("X='y z' /bin/echo 'a b'", try cmd.shell(a));
}
