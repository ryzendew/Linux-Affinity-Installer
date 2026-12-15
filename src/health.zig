//! Detected state of the current prefix and host: WebView2, .NET/fonts/
//! WinMetadata/facades, GPU runtimes, host integration and system packages.
//! One file-read-only scan shared by the UI (Setup/Troubleshooting/Specs)
//! and `aol doctor`, so both report the same facts.

const std = @import("std");
const Io = std.Io;
const provision = @import("wine/provision.zig");
const winetricks = @import("wine/winetricks.zig");
const winmeta = @import("apps/winmeta.zig");
const reg = @import("wine/reg.zig");
const manager_ctx = @import("manager/ctx.zig");
const manager_commands = @import("manager/commands.zig");

const dxvk_names = [_][]const u8{ "d3d8", "d3d9", "d3d10", "d3d10_1", "d3d10core", "d3d11", "dxgi" };

pub const Components = struct {
    prefix_path: []const u8 = "",
    prefix_exists: bool = false,
    prefix_is_prefix: bool = false,
    has_affinity: bool = false,
    webview2: bool = false,
    dotnet48: bool = false,
    corefonts: bool = false,
    tahoma: bool = false,
    vcrun2022: bool = false,
    msxml3: bool = false,
    msxml6: bool = false,
    winmetadata: bool = false,
    winrt_facades: bool = false,
    plugin_loader: bool = false,
    winefix: bool = false,
    affinity_handler: bool = false,
    vkd3d: bool = false,
    vkd3d_version: []const u8 = "",
    dxvk: bool = false,
    renderer: []const u8 = "",
    renderer_configured: bool = false,
    backend_preference: []const u8 = "",
    opencl_enabled: bool = false,
    desktop_entry: bool = false,
    url_handler: bool = false,
    url_handler_default: bool = false,

    pub const winetricks_total = 6;

    pub fn winetricksCount(self: *const Components) usize {
        var n: usize = 0;
        if (self.dotnet48) n += 1;
        if (self.corefonts) n += 1;
        if (self.vcrun2022) n += 1;
        if (self.msxml3) n += 1;
        if (self.msxml6) n += 1;
        if (self.tahoma) n += 1;
        return n;
    }

    pub fn fontsReady(self: *const Components) bool {
        return self.corefonts and self.tahoma;
    }

    pub fn fontCount(self: *const Components) usize {
        return @as(usize, @intFromBool(self.corefonts)) + @as(usize, @intFromBool(self.tahoma));
    }

    pub fn gpuRuntimeCount(self: *const Components) usize {
        return @as(usize, @intFromBool(self.vkd3d)) + @as(usize, @intFromBool(self.dxvk));
    }
};

pub const SystemDeps = struct {
    wine: bool = false,
    winetricks: bool = false,
    wget: bool = false,
    curl: bool = false,
    tar: bool = false,
    jq: bool = false,
    archive_tool: []const u8 = "", // "7z" or "unzip"
    zstd_tool: []const u8 = "", // "zstd" or "unzstd"
    xz_tool: []const u8 = "", // "xz" or "unxz"
    dotnet_sdk: bool = false,
    missing_required: [][]const u8 = &.{},
    missing_optional: [][]const u8 = &.{},

    pub fn requiredPresent(self: *const SystemDeps) bool {
        return self.missing_required.len == 0;
    }

    pub fn missingRequiredCount(self: *const SystemDeps) usize {
        return self.missing_required.len;
    }
};

fn fileExists(io: Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn dirExists(io: Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .directory;
}

fn readSmall(alloc: std.mem.Allocator, io: Io, path: []const u8, max: usize) ?[]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(max)) catch null;
}

fn envValue(alloc: std.mem.Allocator, environ: []const [*:0]const u8, key: []const u8) ?[]const u8 {
    for (environ) |entry| {
        const s = std.mem.span(entry);
        if (s.len > key.len and std.mem.startsWith(u8, s, key) and s[key.len] == '=') {
            return std.mem.trim(u8, s[key.len + 1 ..], " \t\r\n");
        }
    }
    _ = alloc;
    return null;
}

/// Locate an executable through PATH (or the standard paths when PATH is
/// unset). Returns the allocated full path, or null.
pub fn which(alloc: std.mem.Allocator, io: Io, environ: []const [*:0]const u8, name: []const u8) ?[]const u8 {
    const path_env = envValue(alloc, environ, "PATH") orelse "/usr/local/bin:/usr/bin:/bin";
    if (path_env.len == 0) return null;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const p = std.fmt.allocPrint(alloc, "{s}/{s}", .{ std.mem.trimEnd(u8, dir, "/"), name }) catch continue;
        const st = std.Io.Dir.cwd().statFile(io, p, .{}) catch continue;
        if (st.kind != .directory) return p;
    }
    return null;
}

const FontFlags = struct { corefonts: bool = false, tahoma: bool = false };

fn scanFonts(alloc: std.mem.Allocator, io: Io, prefix: []const u8) FontFlags {
    var flags = FontFlags{};
    if (prefix.len == 0) return flags;
    var fbuf: [std.fs.max_path_bytes]u8 = undefined;
    const fonts_dir = std.fmt.bufPrint(&fbuf, "{s}/drive_c/windows/Fonts", .{prefix}) catch return flags;
    var dir = Io.Dir.cwd().openDir(io, fonts_dir, .{ .iterate = true }) catch return flags;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (entry.name.len == 0 or entry.name.len > 128) continue;
        var lbuf: [128]u8 = undefined;
        const lower = std.ascii.lowerString(lbuf[0..entry.name.len], entry.name);
        if (std.mem.eql(u8, lower, "arial.ttf") or std.mem.eql(u8, lower, "times.ttf") or
            std.mem.eql(u8, lower, "cour.ttf") or std.mem.eql(u8, lower, "courier.ttf") or
            std.mem.eql(u8, lower, "corefonts.installed"))
        {
            flags.corefonts = true;
        }
        if (std.mem.eql(u8, lower, "tahoma.ttf")) flags.tahoma = true;
    }
    _ = alloc;
    return flags;
}

fn hasWinMetadataOrFacades(alloc: std.mem.Allocator, io: Io, prefix: []const u8, home: []const u8, environ: []const [*:0]const u8, comps: *Components) void {
    var rc = provision.RunCtx{
        .prefix_path = prefix,
        .home = home,
        .environ_entries = environ,
    };
    comps.webview2 = winmeta.webview2RuntimePresent(alloc, io, &rc);
    if (!comps.webview2) {
        // Older/simple layouts keep msedgewebview2.exe directly in
        // Application rather than in a per-version subfolder.
        for ([_][]const u8{ "Program Files (x86)", "Program Files" }) |pf| {
            var ebuf: [std.fs.max_path_bytes]u8 = undefined;
            const exe = std.fmt.bufPrint(&ebuf, "{s}/drive_c/{s}/Microsoft/EdgeWebView/Application/msedgewebview2.exe", .{ prefix, pf }) catch continue;
            if (fileExists(io, exe)) {
                comps.webview2 = true;
                break;
            }
        }
    }
    comps.dotnet48 = winetricks.hasDotnet48(alloc, &rc, io);
    comps.winmetadata = winmeta.winmetadataInstalled(alloc, io, &rc);
    comps.winrt_facades = winmeta.facadesInstalled(alloc, io, &rc);
}

fn hasBothFiles(io: Io, dir: []const u8, names: []const []const u8) bool {
    for (names) |n| {
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const p = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ dir, n }) catch return false;
        if (!fileExists(io, p)) return false;
    }
    return true;
}

fn detectVkd3d(alloc: std.mem.Allocator, io: Io, prefix: []const u8) struct { present: bool, version: []const u8 } {
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.fmt.bufPrint(&pbuf, "{s}/dxvk/.vkd3d_version", .{prefix})) |path| {
        if (readSmall(alloc, io, path, 128)) |raw| {
            const v = std.mem.trim(u8, raw, " \t\r\n");
            if (v.len > 0) return .{ .present = true, .version = alloc.dupe(u8, v) catch "" };
        }
    } else |_| {}
    const dirs = [_][]const u8{
        "ElementalWarriorWine/lib/wine/vkd3d-proton/x86_64-windows",
        "vkd3d_dlls",
        "drive_c/Program Files/Affinity/Affinity",
        "drive_c/Program Files/Affinity/Photo 2",
        "drive_c/Program Files/Affinity/Designer 2",
        "drive_c/Program Files/Affinity/Publisher 2",
    };
    for (dirs) |rel| {
        var dbuf: [std.fs.max_path_bytes]u8 = undefined;
        const dir = std.fmt.bufPrint(&dbuf, "{s}/{s}", .{ prefix, rel }) catch continue;
        if (hasBothFiles(io, dir, &.{ "d3d12.dll", "d3d12core.dll" })) return .{ .present = true, .version = "" };
    }
    return .{ .present = false, .version = "" };
}

fn detectDxvk(alloc: std.mem.Allocator, io: Io, prefix: []const u8) bool {
    var values: std.ArrayList(reg.RegEntry) = .empty;
    reg.listValues(alloc, io, prefix, "HKCU", "Software\\Wine\\DllOverrides", &values) catch return false;
    for (values.items) |e| {
        var lbuf: [128]u8 = undefined;
        if (e.name.len > lbuf.len) continue;
        const lower = std.ascii.lowerString(lbuf[0..e.name.len], e.name);
        const name = if (lower.len > 0 and lower[0] == '*') lower[1..] else lower;
        var matched = false;
        for (dxvk_names) |dll| if (std.mem.eql(u8, name, dll)) {
            matched = true;
            break;
        };
        if (!matched) continue;
        if (e.data.len <= 128) {
            var data_lower: [128]u8 = undefined;
            const dl = std.ascii.lowerString(data_lower[0..e.data.len], e.data);
            if (std.mem.indexOf(u8, dl, "native") != null) return true;
        }
    }
    return false;
}

fn hasAffinityExe(io: Io, prefix: []const u8) bool {
    const dirs = [_][]const u8{
        "Affinity/Affinity.exe",
        "Photo 2/Photo.exe",
        "Designer 2/Designer.exe",
        "Publisher 2/Publisher.exe",
    };
    for (dirs) |rel| {
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const p = std.fmt.bufPrint(&pbuf, "{s}/drive_c/Program Files/Affinity/{s}", .{ prefix, rel }) catch continue;
        if (fileExists(io, p)) return true;
    }
    return false;
}

fn hasDesktopEntry(alloc: std.mem.Allocator, io: Io, ctx: *const manager_ctx.Ctx, prefix: []const u8) bool {
    if (ctx.home.len == 0) return false;
    const data_dir = ctx.xdgDataHome() catch return false;
    const apps_dir = std.fmt.allocPrint(alloc, "{s}/applications", .{data_dir}) catch return false;
    const names = [_][]const u8{
        "Affinity.desktop",
        "AffinityPhoto.desktop",
        "AffinityDesigner.desktop",
        "AffinityPublisher.desktop",
    };
    const trimmed = std.mem.trimEnd(u8, prefix, "/");
    for (names) |name| {
        const path = std.fmt.allocPrint(alloc, "{s}/{s}", .{ apps_dir, name }) catch continue;
        const text = readSmall(alloc, io, path, 256 * 1024) orelse continue;
        if (trimmed.len == 0) return true;
        var b1: [std.fs.max_path_bytes]u8 = undefined;
        var b2: [std.fs.max_path_bytes]u8 = undefined;
        var b3: [std.fs.max_path_bytes]u8 = undefined;
        if (std.fmt.bufPrint(&b1, "WINEPREFIX={s}", .{trimmed})) |needle| {
            if (std.mem.indexOf(u8, text, needle) != null) return true;
        } else |_| {}
        if (std.fmt.bufPrint(&b2, "WINEPREFIX=\"{s}\"", .{trimmed})) |needle| {
            if (std.mem.indexOf(u8, text, needle) != null) return true;
        } else |_| {}
        if (std.fmt.bufPrint(&b3, "WINEPREFIX='{s}'", .{trimmed})) |needle| {
            if (std.mem.indexOf(u8, text, needle) != null) return true;
        } else |_| {}
    }
    return false;
}

fn defaultAffinityHandler(alloc: std.mem.Allocator, io: Io, ctx: *const manager_ctx.Ctx) ?[]const u8 {
    if (ctx.home.len == 0) return null;
    var paths: [2][]const u8 = undefined;
    var n: usize = 0;
    if (ctx.xdgConfigHome()) |cfg| {
        paths[n] = std.fmt.allocPrint(alloc, "{s}/mimeapps.list", .{cfg}) catch "";
        if (paths[n].len > 0) n += 1;
    } else |_| {}
    if (ctx.xdgDataHome()) |data| {
        paths[n] = std.fmt.allocPrint(alloc, "{s}/applications/mimeapps.list", .{data}) catch "";
        if (paths[n].len > 0) n += 1;
    } else |_| {}
    for (paths[0..n]) |p| {
        const text = readSmall(alloc, io, p, 256 * 1024) orelse continue;
        var in_default = false;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            if (line[0] == '[') {
                in_default = std.mem.eql(u8, line, "[Default Applications]");
                continue;
            }
            if (!in_default) continue;
            if (!std.mem.startsWith(u8, line, "x-scheme-handler/affinity=")) continue;
            const value = line["x-scheme-handler/affinity=".len..];
            var vit = std.mem.splitScalar(u8, value, ';');
            const first = std.mem.trim(u8, vit.next() orelse continue, " \t");
            if (first.len > 0) return alloc.dupe(u8, first) catch null;
        }
    }
    return null;
}

fn detectHostIntegration(alloc: std.mem.Allocator, io: Io, home: []const u8, environ: []const [*:0]const u8, prefix: []const u8, comps: *Components) void {
    if (home.len == 0) return;
    const ctx = manager_ctx.Ctx{ .alloc = alloc, .io = io, .home = home, .environ = environ };
    comps.desktop_entry = hasDesktopEntry(alloc, io, &ctx, prefix);
    const data_dir = ctx.xdgDataHome() catch return;
    const apps_dir = std.fmt.allocPrint(alloc, "{s}/applications", .{data_dir}) catch return;
    const handler_path = std.fmt.allocPrint(alloc, "{s}/affinity-url-handler.desktop", .{apps_dir}) catch return;
    const wine_proto = std.fmt.allocPrint(alloc, "{s}/wine-protocol-affinity.desktop", .{apps_dir}) catch return;
    comps.url_handler = fileExists(io, handler_path) or fileExists(io, wine_proto);
    if (defaultAffinityHandler(alloc, io, &ctx)) |def| {
        comps.url_handler_default = std.mem.eql(u8, def, "affinity-url-handler.desktop") or
            std.mem.eql(u8, def, "wine-protocol-affinity.desktop");
    }
    if (prefix.len == 0) return;
    const app_dir = std.fmt.allocPrint(alloc, "{s}/drive_c/Program Files/Affinity/Affinity", .{prefix}) catch return;
    comps.plugin_loader = fileExists(io, std.fmt.allocPrint(alloc, "{s}/AffinityHook.exe", .{app_dir}) catch "");
    const apl_dir = std.fmt.allocPrint(alloc, "{s}/apl", .{app_dir}) catch "";
    const wf_cfg = std.fmt.allocPrint(alloc, "{s}/apl/config/winefix.toml", .{app_dir}) catch "";
    comps.winefix = fileExists(io, wf_cfg) or dirExists(io, apl_dir);
    comps.affinity_handler = fileExists(io, std.fmt.allocPrint(alloc, "{s}/affinity-on-linux.exe", .{app_dir}) catch "");
}

fn parseSdkMajor(name: []const u8) ?u32 {
    var i: usize = 0;
    while (i < name.len and name[i] >= '0' and name[i] <= '9') : (i += 1) {}
    if (i == 0) return null;
    if (i < name.len and name[i] != '.') return null;
    return std.fmt.parseInt(u32, name[0..i], 10) catch null;
}

fn sdkDirHas10(alloc: std.mem.Allocator, io: Io, sdk_dir: []const u8) bool {
    _ = alloc;
    var dir = Io.Dir.cwd().openDir(io, sdk_dir, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (parseSdkMajor(entry.name)) |major| {
            if (major >= 10) return true;
        }
    }
    return false;
}

fn detectDotnetSdk(alloc: std.mem.Allocator, io: Io, home: []const u8, environ: []const [*:0]const u8) bool {
    var roots: std.ArrayList([]const u8) = .empty;
    if (envValue(alloc, environ, "DOTNET_ROOT")) |root| {
        if (root.len > 0) roots.append(alloc, root) catch {};
    }
    roots.appendSlice(alloc, &.{
        "/usr/share/dotnet",
        "/usr/lib/dotnet",
        "/usr/lib64/dotnet",
        "/usr/local/share/dotnet",
        "/opt/dotnet",
    }) catch {};
    if (home.len > 0) {
        if (std.fmt.allocPrint(alloc, "{s}/.dotnet", .{home})) |p| roots.append(alloc, p) catch {} else |_| {}
    }
    if (which(alloc, io, environ, "dotnet")) |dotnet_path| {
        if (std.fs.path.dirname(dotnet_path)) |bin_dir| {
            if (std.fs.path.dirname(bin_dir)) |prefix_dir| {
                roots.append(alloc, prefix_dir) catch {};
                if (std.fmt.allocPrint(alloc, "{s}/share/dotnet", .{prefix_dir})) |p| roots.append(alloc, p) catch {} else |_| {}
            }
        }
    }
    for (roots.items) |root| {
        if (std.fmt.allocPrint(alloc, "{s}/sdk", .{std.mem.trimEnd(u8, root, "/")})) |sdk_dir| {
            if (sdkDirHas10(alloc, io, sdk_dir)) return true;
        } else |_| {}
    }
    return false;
}

pub fn detectSystemDeps(alloc: std.mem.Allocator, io: Io, home: []const u8, environ: []const [*:0]const u8) SystemDeps {
    var deps = SystemDeps{};
    deps.wine = which(alloc, io, environ, "wine") != null;
    deps.winetricks = which(alloc, io, environ, "winetricks") != null;
    deps.wget = which(alloc, io, environ, "wget") != null;
    deps.curl = which(alloc, io, environ, "curl") != null;
    deps.tar = which(alloc, io, environ, "tar") != null;
    deps.jq = which(alloc, io, environ, "jq") != null;
    if (which(alloc, io, environ, "7z") != null) {
        deps.archive_tool = "7z";
    } else if (which(alloc, io, environ, "unzip") != null) {
        deps.archive_tool = "unzip";
    }
    if (which(alloc, io, environ, "zstd") != null) {
        deps.zstd_tool = "zstd";
    } else if (which(alloc, io, environ, "unzstd") != null) {
        deps.zstd_tool = "unzstd";
    }
    if (which(alloc, io, environ, "xz") != null) {
        deps.xz_tool = "xz";
    } else if (which(alloc, io, environ, "unxz") != null) {
        deps.xz_tool = "unxz";
    }
    deps.dotnet_sdk = detectDotnetSdk(alloc, io, home, environ);

    var req: std.ArrayList([]const u8) = .empty;
    if (!deps.wine) req.append(alloc, "wine") catch {};
    if (!deps.winetricks) req.append(alloc, "winetricks") catch {};
    if (!deps.wget) req.append(alloc, "wget") catch {};
    if (!deps.curl) req.append(alloc, "curl") catch {};
    if (!deps.tar) req.append(alloc, "tar") catch {};
    if (!deps.jq) req.append(alloc, "jq") catch {};
    if (deps.archive_tool.len == 0) req.append(alloc, "7z or unzip") catch {};
    if (deps.zstd_tool.len == 0) req.append(alloc, "zstd") catch {};
    deps.missing_required = req.items;

    var opt: std.ArrayList([]const u8) = .empty;
    if (!deps.dotnet_sdk) opt.append(alloc, ".NET SDK 10") catch {};
    if (deps.xz_tool.len == 0) opt.append(alloc, "xz") catch {};
    deps.missing_optional = opt.items;
    return deps;
}

pub fn detect(alloc: std.mem.Allocator, io: Io, home: []const u8, environ: []const [*:0]const u8, prefix: []const u8) Components {
    var comps = Components{ .prefix_path = prefix };
    if (prefix.len == 0) return comps;
    comps.prefix_exists = dirExists(io, prefix);
    if (!comps.prefix_exists) return comps;
    const trimmed = std.mem.trimEnd(u8, prefix, "/");
    var b1: [std.fs.max_path_bytes]u8 = undefined;
    var b2: [std.fs.max_path_bytes]u8 = undefined;
    comps.prefix_is_prefix = if (std.fmt.bufPrint(&b1, "{s}/drive_c", .{trimmed})) |p| dirExists(io, p) else |_| false;
    comps.prefix_is_prefix = comps.prefix_is_prefix and (if (std.fmt.bufPrint(&b2, "{s}/dosdevices", .{trimmed})) |p| dirExists(io, p) else |_| false);
    if (!comps.prefix_is_prefix) {
        comps.prefix_exists = false;
        return comps;
    }
    comps.has_affinity = hasAffinityExe(io, trimmed);
    const fonts = scanFonts(alloc, io, trimmed);
    comps.corefonts = fonts.corefonts;
    comps.tahoma = fonts.tahoma;

    var s1: [std.fs.max_path_bytes]u8 = undefined;
    var s2: [std.fs.max_path_bytes]u8 = undefined;
    const system32 = std.fmt.bufPrint(&s1, "{s}/drive_c/windows/system32", .{trimmed}) catch "";
    const syswow64 = std.fmt.bufPrint(&s2, "{s}/drive_c/windows/syswow64", .{trimmed}) catch "";
    if (system32.len > 0) {
        comps.vcrun2022 = fileExists(io, std.fmt.allocPrint(alloc, "{s}/vcruntime140.dll", .{system32}) catch "") or
            fileExists(io, std.fmt.allocPrint(alloc, "{s}/vcruntime140.dll", .{syswow64}) catch "");
        comps.msxml3 = fileExists(io, std.fmt.allocPrint(alloc, "{s}/msxml3.dll", .{system32}) catch "");
        comps.msxml6 = fileExists(io, std.fmt.allocPrint(alloc, "{s}/msxml6.dll", .{system32}) catch "");
    }
    hasWinMetadataOrFacades(alloc, io, trimmed, home, environ, &comps);

    const vk = detectVkd3d(alloc, io, trimmed);
    comps.vkd3d = vk.present;
    comps.vkd3d_version = vk.version;
    comps.dxvk = detectDxvk(alloc, io, trimmed);

    const ctx = manager_ctx.Ctx{ .alloc = alloc, .io = io, .home = home, .environ = environ };
    if (manager_commands.rendererSetting(&ctx, trimmed)) |r| {
        comps.renderer = alloc.dupe(u8, r) catch "";
        comps.renderer_configured = true;
    }
    if (std.fmt.allocPrint(alloc, "{s}/.dxvk_vkd3d_preference", .{trimmed})) |p| {
        if (readSmall(alloc, io, p, 64)) |raw| {
            comps.backend_preference = alloc.dupe(u8, std.mem.trim(u8, raw, " \t\r\n")) catch "";
        }
    } else |_| {}
    if (std.fmt.allocPrint(alloc, "{s}/.opencl_enabled", .{trimmed})) |p| {
        if (readSmall(alloc, io, p, 16)) |raw| {
            comps.opencl_enabled = std.mem.eql(u8, std.mem.trim(u8, raw, " \t\r\n"), "1");
        }
    } else |_| {}
    detectHostIntegration(alloc, io, home, environ, trimmed, &comps);
    return comps;
}

// ------------------------------------------------------------- tests ----

const testing = std.testing;

test "detect components from a synthetic prefix" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const root = "/tmp/aol-health-prefix";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/drive_c/windows/Fonts");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/drive_c/windows/system32/winmetadata");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/drive_c/Program Files (x86)/Microsoft/EdgeWebView/Application/120.0");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/dosdevices");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/dxvk");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/drive_c/Program Files/Affinity/Affinity/apl");
    {
        const f = try std.Io.Dir.cwd().createFile(io, root ++ "/drive_c/windows/Fonts/arial.ttf", .{ .truncate = true });
        f.close(io);
        const f2 = try std.Io.Dir.cwd().createFile(io, root ++ "/drive_c/windows/Fonts/tahoma.ttf", .{ .truncate = true });
        f2.close(io);
        const f3 = try std.Io.Dir.cwd().createFile(io, root ++ "/drive_c/windows/system32/winmetadata/windows.foundation.winmd", .{ .truncate = true });
        f3.close(io);
        const f4 = try std.Io.Dir.cwd().createFile(io, root ++ "/drive_c/Program Files (x86)/Microsoft/EdgeWebView/Application/120.0/msedgewebview2.exe", .{ .truncate = true });
        f4.close(io);
        const f5 = try std.Io.Dir.cwd().createFile(io, root ++ "/drive_c/Program Files/Affinity/Affinity/AffinityHook.exe", .{ .truncate = true });
        f5.close(io);
        const f6 = try std.Io.Dir.cwd().createFile(io, root ++ "/drive_c/windows/system32/vcruntime140.dll", .{ .truncate = true });
        f6.close(io);
        const f7 = try std.Io.Dir.cwd().createFile(io, root ++ "/dxvk/.vkd3d_version", .{ .truncate = true });
        try f7.writeStreamingAll(io, "3.1");
        f7.close(io);
    }
    const env = [_][*:0]const u8{"HOME=/tmp/aol-health-home"};
    const comps = detect(a, io, "/tmp/aol-health-home", &env, root);
    try testing.expect(comps.prefix_exists);
    try testing.expect(comps.prefix_is_prefix);
    try testing.expect(comps.webview2);
    try testing.expect(comps.corefonts);
    try testing.expect(comps.tahoma);
    try testing.expect(comps.vcrun2022);
    try testing.expect(comps.winmetadata);
    try testing.expect(comps.plugin_loader);
    try testing.expect(comps.winefix);
    try testing.expect(comps.vkd3d);
    try testing.expectEqualStrings("3.1", comps.vkd3d_version);
    try testing.expectEqual(@as(usize, 3), comps.winetricksCount());
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
}

test "system dependency scan honours PATH and .NET SDK dirs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const root = "/tmp/aol-health-bin";
    const home = "/tmp/aol-health-home2";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    std.Io.Dir.cwd().deleteTree(io, home) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root);
    try std.Io.Dir.cwd().createDirPath(io, home ++ "/.dotnet/sdk/10.0.100");
    for ([_][]const u8{ "wine", "winetricks", "wget", "curl", "tar", "jq", "7z", "zstd" }) |name| {
        const f = try std.Io.Dir.cwd().createFile(io, try std.fmt.allocPrint(a, "{s}/{s}", .{ root, name }), .{ .truncate = true });
        f.close(io);
    }
    const path_env = try std.fmt.allocPrintSentinel(a, "PATH={s}", .{root}, 0);
    const home_env = try std.fmt.allocPrintSentinel(a, "HOME={s}", .{home}, 0);
    const env = [_][*:0]const u8{ path_env, home_env };
    const deps = detectSystemDeps(a, io, home, &env);
    try testing.expect(deps.requiredPresent());
    try testing.expectEqualStrings("7z", deps.archive_tool);
    try testing.expectEqualStrings("zstd", deps.zstd_tool);
    try testing.expect(deps.dotnet_sdk);
    try testing.expectEqual(@as(usize, 0), deps.missing_required.len);
    try testing.expectEqual(@as(usize, 1), deps.missing_optional.len); // xz absent
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    std.Io.Dir.cwd().deleteTree(io, home) catch {};
}
