//! Desktop entries, the affinity:// URL handler, file-manager integration, and
//! the Canva sign-in callback flow.

const std = @import("std");
const task_mod = @import("../../core/task.zig");
const provision = @import("../../wine/provision.zig");
const winetricks = @import("../../wine/winetricks.zig");
const paths = @import("../../platform/paths.zig");
const gpucfg = @import("../gpucfg.zig");
const winmeta = @import("../winmeta.zig");
const log = @import("../../core/applog.zig");
const snapshot_mod = @import("../snapshot.zig");
const snapshot = snapshot_mod;
const launch_env = @import("../launch_env.zig");
const assets = @import("assets.zig");
const pins = @import("../../platform/pins.zig");
const AppInfo = assets.AppInfo;
const apps = assets.apps;
const lowerShort = assets.lowerShort;
const mime = @import("mime.zig");
const Io = std.Io;
const RunCtx = provision.RunCtx;
const Task = task_mod.Task;

const EnvVar = gpucfg.EnvVar;
const url_handler_file = mime.url_handler_file;
const rcOf = assets.rcOf;
const homeDir = assets.homeDir;
const fetchAsset = assets.fetchAsset;
const installAppIcons = assets.installAppIcons;
const vulkanRuntimeEnvVars = assets.vulkanRuntimeEnvVars;
const desktopLaunchEnvParts = assets.desktopLaunchEnvParts;
const appByShort = assets.appByShort;
const registerDocumentTypes = mime.registerDocumentTypes;
const defaultUrlHandler = mime.defaultUrlHandler;
const writeMimeappsDefault = mime.writeMimeappsDefault;
const setDefaultUrlHandler = mime.setDefaultUrlHandler;

pub fn handlerUsable(t: *Task, rc: *const RunCtx, app_dir: []const u8) bool {
    const handler_path = std.fmt.allocPrint(t.alloc, "{s}/affinity-on-linux.exe", .{app_dir}) catch return false;
    _ = Io.Dir.cwd().statFile(t.io, handler_path, .{}) catch return false;
    return winmeta.wineResolvesWinrtNamespaces(t.alloc, t.io, rc);
}


pub fn createDesktopEntry(t: *Task, rc: *const RunCtx, short: []const u8) !void {
    if (!rc.write_host_entries) {
        t.logLine("   Menu entries for this prefix are kept by the manager, not written here");
        return;
    }
    // § create_desktop_entry: the Ubuntu Snapshot launchers replace the
    // built-in entry for the Unified app on Ubuntu-family + NVIDIA when the
    // bundled script is present. This lives here (not only in desktopStepFn)
    // so custom installs and hook repairs get the same branch as the Python.
    if (std.mem.eql(u8, short, "Affinity") and snapshotApplies(t, rc)) {
        if (snapshot.installLaunchers(t, rc) catch false) {
            t.logLine("   the Unified Affinity desktop entry now uses the Ubuntu Snapshot launcher");
            createAffinityUrlHandler(t, rc) catch {};
            return;
        }
        t.logLine("   Ubuntu Snapshot launcher installation failed, falling back to the built-in desktop entry writer");
    }
    const info = appByShort(short) orelse return error.UnknownApp;
    const alloc = t.alloc;
    const io = t.io;
    const home = homeDir(t, rc);
    if (home.len == 0) {
        t.logLine("   no HOME in the environment — desktop entry skipped");
        return;
    }

    const app_dir = try std.fmt.allocPrint(alloc, "{s}/drive_c/Program Files/Affinity/{s}", .{ rc.prefix_path, info.dir_name });
    _ = Io.Dir.cwd().statFile(io, app_dir, .{}) catch {
        t.logLineFmt("   {s} is not installed in this prefix — no {s}", .{ info.dir_name, info.file_name });
        return error.NotInstalled;
    };
    const app_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ app_dir, info.exe });

    // Launch through affinity-on-linux.exe when it is installed (and the
    // Wine build can act on a document) — see AffinityHandler/README.md.
    const has_handler = handlerUsable(t, rc, app_dir);
    const launched = if (has_handler)
        try std.fmt.allocPrint(alloc, "{s}/affinity-on-linux.exe", .{app_dir})
    else
        app_path;

    // The prefix's own wine, resolved like the desktop user would run it:
    // the symlinked build path (ElementalWarriorWine), not a volatile
    // versioned build dir.
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine = winetricks.prefixWinePath(rc, &wbuf) orelse return error.NoWine;

    const desktop_dir = try std.fmt.allocPrint(alloc, "{s}/.local/share/applications", .{home});
    try Io.Dir.cwd().createDirPath(io, desktop_dir);
    const desktop_file = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ desktop_dir, info.file_name });

    var env_parts: std.ArrayList([]const u8) = .empty;
    defer env_parts.deinit(alloc);
    try desktopLaunchEnvParts(t, rc, &env_parts);

    var f = try Io.Dir.cwd().createFile(io, desktop_file, .{ .truncate = true });
    defer f.close(io);
    var wbuf2: [512]u8 = undefined;
    var w = f.writer(io, &wbuf2);
    const wi = &w.interface;

    try wi.writeAll("[Desktop Entry]\n");
    if (std.mem.eql(u8, info.short, "Affinity")) {
        try wi.writeAll("Name=Affinity Suite\n");
        try wi.writeAll("Comment=A powerful creative suite.\n");
    } else {
        try wi.print("Name=Affinity {s}\n", .{info.short});
        try wi.print("Comment=A powerful {s} software.\n", .{lowerShort(info)});
    }
    const prefix_str = std.mem.trimEnd(u8, rc.prefix_path, "/");
    try wi.print("Icon={s}/.local/share/icons/{s}\n", .{ home, info.icon });
    try wi.print("Path={s}\n", .{prefix_str});
    // switcherooctl launch wrapper for a selected NVIDIA GPU
    const sw = t.captureCommand(&.{ "bash", "-c", "command -v switcherooctl" }, .{ .raw = .fromSeconds(5), .clock = .awake }, null) catch null;
    const gpu_id = gpucfg.selectedGpu(t, rc);
    if (sw != null and std.mem.startsWith(u8, gpu_id, "nvidia_")) {
        try wi.print("Exec={s} launch env WINEPREFIX={s}", .{ std.mem.trim(u8, sw.?, " \r\n"), prefix_str });
    } else {
        try wi.print("Exec=env WINEPREFIX={s}", .{prefix_str});
    }
    for (env_parts.items) |part| try wi.print(" {s}", .{part});
    try wi.print(" {s}", .{wine});
    try wi.print(" \"{s}\"", .{launched});
    if (has_handler) try wi.writeAll(" %F");
    try wi.writeAll("\n");
    try wi.writeAll("Terminal=false\nType=Application\nCategories=Graphics;\nStartupNotify=true\n");
    if (std.mem.eql(u8, info.short, "Affinity")) {
        try wi.writeAll("StartupWMClass=affinity.exe\n");
    } else {
        var club: [32]u8 = undefined;
        const lower = std.ascii.lowerString(&club, info.short);
        try wi.print("StartupWMClass={s}.exe\n", .{lower});
    }
    if (has_handler) try wi.print("MimeType={s}\n", .{info.mime});
    try wi.flush();
    t.logLineFmt("   desktop entry written: {s}", .{info.file_name});

    // Wine's own menu entries for these apps would double up or steal the
    // associations — remove them, like the Python does.
    for ([_][]const u8{
        try std.fmt.allocPrint(alloc, "{s}/wine/Programs/Affinity {s} 2.desktop", .{ desktop_dir, info.short }),
        try std.fmt.allocPrint(alloc, "{s}/wine-protocol-affinity.desktop", .{desktop_dir}),
    }) |wine_entry| {
        if (Io.Dir.cwd().deleteFile(io, wine_entry)) {
            t.logLineFmt("   removed Wine's duplicate entry: {s}", .{std.fs.path.basename(wine_entry)});
        } else |_| {}
    }
    if (std.mem.eql(u8, info.short, "Affinity")) {
        const unified_wine_entry = try std.fmt.allocPrint(alloc, "{s}/wine/Programs/Affinity.desktop", .{desktop_dir});
        if (Io.Dir.cwd().deleteFile(io, unified_wine_entry)) {
            t.logLine("   removed Wine's duplicate entry: Affinity.desktop");
        } else |_| {}
    }
    if (std.mem.eql(u8, info.short, "Affinity")) {
        // after Affinity.desktop is written, so the handler reuses its Exec= line
        _ = createAffinityUrlHandler(t, rc) catch |err| {
            t.logLineFmt("   warning: affinity:// handler not registered ({s})", .{@errorName(err)});
        };
    }

    // desktop shortcut copy
    if (std.fmt.allocPrint(alloc, "{s}/Desktop", .{home})) |desk_path| {
        if (Io.Dir.cwd().statFile(io, desk_path, .{})) |_| {
            const shortcut = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ desk_path, info.file_name });
            Io.Dir.copyFileAbsolute(desktop_file, shortcut, io, .{}) catch {};
        } else |_| {}
    } else |_| {}

    // Only claim the document types when the handler is there to open them
    // (Python create_desktop_entry tail). Custom installs go through here too.
    if (has_handler) registerDocumentTypes(t, rc) catch {};
}


pub fn createAffinityUrlHandler(t: *Task, rc: *const RunCtx) !void {
    if (!rc.write_host_entries) return;
    const alloc = t.alloc;
    const io = t.io;
    const home = homeDir(t, rc);
    if (home.len == 0) return error.NoHome;

    const v3_exe = try std.fmt.allocPrint(alloc, "{s}/drive_c/Program Files/Affinity/Affinity/Affinity.exe", .{rc.prefix_path});
    _ = Io.Dir.cwd().statFile(io, v3_exe, .{}) catch return error.NotInstalled;

    const desktop_dir = try std.fmt.allocPrint(alloc, "{s}/.local/share/applications", .{home});
    const handler_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ desktop_dir, url_handler_file });

    const support = winmeta.canvaSignInWineSupport(t, rc);
    if (support != .supported) {
        if (support == .unknown) {
            t.logLine("   could not run the prefix's Wine — not changing the affinity:// handler");
            return error.Unsupported;
        }
        // A handler left from an earlier Wine version would crash the running Affinity.
        if (Io.Dir.cwd().statFile(io, handler_path, .{})) |_| removeAffinityUrlHandler(t, rc) else |_| {}
        t.logLine("   not registering the affinity:// handler: the Canva sign-in fix supports Wine 11.18+ with login metadata");
        return error.Unsupported;
    }
    if (!winmeta.facadesInstalled(t.alloc, t.io, rc) or !winmeta.winmetadataInstalled(t.alloc, t.io, rc)) {
        t.logLine("   WinRT facades or WinMetadata missing — not registering the affinity:// handler");
        return error.Prereq;
    }

    const current = defaultUrlHandler(t, rc);
    if (current) |c| {
        const ours = std.mem.eql(u8, c, url_handler_file) or std.mem.eql(u8, c, "wine-protocol-affinity.desktop");
        if (!ours) {
            t.logLineFmt("   affinity:// is handled by {s}; leaving it. Use Troubleshooting > Fix Canva Sign-in (v3) to claim it for this prefix", .{c});
            return error.NotOurs;
        }
    }

    try Io.Dir.cwd().createDirPath(io, desktop_dir);
    // Exec= reuses Affinity.desktop's when it runs Wine directly
    const exec_line = try urlHandlerExec(t, rc, home);
    const f = try Io.Dir.cwd().createFile(io, handler_path, .{ .truncate = true });
    defer f.close(io);
    var wbuf: [512]u8 = undefined;
    var w = f.writer(io, &wbuf);
    try w.interface.writeAll("[Desktop Entry]\nType=Application\nName=Affinity sign-in handler\n");
    try w.interface.print("{s} %u\n", .{exec_line});
    try w.interface.writeAll("MimeType=x-scheme-handler/affinity;\nNoDisplay=true\nTerminal=false\n");
    try w.interface.flush();

    t.runCommandEnv(&.{ "update-desktop-database", desktop_dir }, .{ .raw = .fromSeconds(30), .clock = .awake }, null, null) catch {};
    if (!setDefaultUrlHandler(t, rc, url_handler_file, "affinity")) return error.Mimeapps;

    const proto_entry = try std.fmt.allocPrint(alloc, "{s}/wine-protocol-affinity.desktop", .{desktop_dir});
    Io.Dir.cwd().deleteFile(io, proto_entry) catch {};
    if (current == null or !std.mem.eql(u8, current.?, url_handler_file)) {
        t.logLine("   registered the affinity:// handler used by the Canva sign-in");
    }
}


pub fn urlHandlerExec(t: *Task, rc: *const RunCtx, home: []const u8) ![]const u8 {
    const alloc = t.alloc;
    const desktop_file = try std.fmt.allocPrint(alloc, "{s}/.local/share/applications/Affinity.desktop", .{home});
    if (Io.Dir.cwd().readFileAlloc(t.io, desktop_file, alloc, .limited(64 * 1024))) |text| {
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            if (!std.mem.startsWith(u8, line, "Exec=")) continue;
            const trimmed = std.mem.trimEnd(u8, line, " \r\t");
            // Python: re.search(r'(Affinity|AffinityHook)\.exe"\s*$', line)
            const ends_ok = std.mem.endsWith(u8, trimmed, "Affinity.exe\"") or
                std.mem.endsWith(u8, trimmed, "AffinityHook.exe\"");
            if (ends_ok) {
                t.logLine("   handler reuses the Affinity.desktop Exec= line");
                return alloc.dupe(u8, trimmed) catch return error.NoMemory;
            }
        }
    } else |_| {}
    // build the equivalent (prefer_hook form of _build_affinity_exec_line):
    // handler > AffinityHook.exe > Affinity.exe
    const built = try affinityExecLine(t, rc, true);
    const line = alloc.dupe(u8, built.line) catch return error.NoMemory;
    return line;
}


pub fn removeAffinityUrlHandler(t: *Task, rc: *const RunCtx) void {
    if (!rc.write_host_entries) return;
    const alloc = t.alloc;
    const io = t.io;
    const home = homeDir(t, rc);
    if (home.len == 0) return;
    const handler_path = std.fmt.allocPrint(alloc, "{s}/.local/share/applications/{s}", .{ home, url_handler_file }) catch return;
    if (Io.Dir.cwd().statFile(io, handler_path, .{})) |_| {
        if (!entryServesThisPrefix(t, rc, handler_path)) {
            t.logLine("   leaving the affinity:// handler: it serves another prefix");
            return;
        }
    } else |_| {}
    const was_default = blk: {
        const cur = defaultUrlHandler(t, rc) orelse break :blk false;
        break :blk std.mem.eql(u8, cur, url_handler_file);
    };
    if (Io.Dir.cwd().deleteFile(io, handler_path)) {
        t.logLineFmt("   removed {s}", .{url_handler_file});
    } else |_| {}
    if (was_default) _ = writeMimeappsDefault(t, rc, null, url_handler_file);
    const desktop_dir = std.fmt.allocPrint(alloc, "{s}/.local/share/applications", .{home}) catch return;
    t.runCommandEnv(&.{ "update-desktop-database", desktop_dir }, .{ .raw = .fromSeconds(30), .clock = .awake }, null, null) catch {};
}


pub fn entryServesThisPrefix(t: *Task, rc: *const RunCtx, path: []const u8) bool {
    const text = Io.Dir.cwd().readFileAlloc(t.io, path, t.alloc, .limited(64 * 1024)) catch return false;
    const prefix = std.mem.trimEnd(u8, rc.prefix_path, "/");
    for ([_][]const u8{ "", "\"", "'" }) |q| {
        for ([_][]const u8{ " ", "\"", "'", "/" }) |tail| {
            const needle = std.fmt.allocPrint(t.alloc, "WINEPREFIX={s}{s}{s}", .{ q, prefix, tail }) catch return false;
            if (std.mem.indexOf(u8, text, needle) != null) return true;
        }
    }
    return false;
}


pub fn affinityExecLine(t: *Task, rc: *const RunCtx, prefer_hook: bool) !struct { line: []const u8, exe_name: []const u8 } {
    const alloc = t.alloc;
    const io = t.io;
    const install_dir = try std.fmt.allocPrint(alloc, "{s}/drive_c/Program Files/Affinity/Affinity", .{rc.prefix_path});

    const handler_exe = try std.fmt.allocPrint(alloc, "{s}/affinity-on-linux.exe", .{install_dir});
    const hook_exe = try std.fmt.allocPrint(alloc, "{s}/AffinityHook.exe", .{install_dir});
    const exe_name: []const u8 = blk: {
        const have_handler = if (Io.Dir.cwd().statFile(io, handler_exe, .{})) |_| true else |_| false;
        if (have_handler) break :blk "affinity-on-linux.exe";
        const have_hook = prefer_hook and if (Io.Dir.cwd().statFile(io, hook_exe, .{})) |_| true else |_| false;
        break :blk if (have_hook) "AffinityHook.exe" else "Affinity.exe";
    };
    const app_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ install_dir, exe_name });

    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine = winetricks.prefixWinePath(rc, &wbuf) orelse return error.NoWine;
    const prefix_str = std.mem.trimEnd(u8, rc.prefix_path, "/");

    var parts: std.ArrayList([]const u8) = .empty;
    try desktopLaunchEnvParts(t, rc, &parts);

    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(alloc, try std.fmt.allocPrint(alloc, "Exec=env WINEPREFIX={s}", .{prefix_str}));
    for (parts.items) |p| try line.appendSlice(alloc, try std.fmt.allocPrint(alloc, " {s}", .{p}));
    try line.appendSlice(alloc, try std.fmt.allocPrint(alloc, " {s}", .{wine}));
    try line.appendSlice(alloc, try std.fmt.allocPrint(alloc, " \"{s}\"", .{app_path}));
    if (std.mem.eql(u8, exe_name, "affinity-on-linux.exe")) try line.appendSlice(alloc, " %F");
    return .{ .line = line.items, .exe_name = exe_name };
}


pub fn patchAffinityDesktopForHook(t: *Task, rc: *const RunCtx) !void {
    if (!rc.write_host_entries) return;
    const alloc = t.alloc;
    const io = t.io;
    const home = homeDir(t, rc);
    if (home.len == 0) return error.NoHome;
    const desktop_file = try std.fmt.allocPrint(alloc, "{s}/.local/share/applications/Affinity.desktop", .{home});

    if (Io.Dir.cwd().statFile(io, desktop_file, .{})) |_| {
        if (!entryServesThisPrefix(t, rc, desktop_file)) {
            t.logLine("   leaving Affinity.desktop: it launches another prefix");
            return error.NotOurs;
        }
    } else |_| {
        t.logLine("   Affinity.desktop not found — creating it");
        createDesktopEntry(t, rc, "Affinity") catch |err| {
            t.logLineFmt("   could not create Affinity.desktop: {s}", .{@errorName(err)});
            return err;
        };
        // created from this prefix a moment ago; the rewrite below is still
        // worth it (it re-adds the hook preference on top of our own line)
    }

    const text = try Io.Dir.cwd().readFileAlloc(io, desktop_file, alloc, .limited(256 * 1024));
    const built = try affinityExecLine(t, rc, true);
    // affinityExecLine already returns the full `Exec=...` line (Python's
    // _build_affinity_exec_line does too); do not prepend a second Exec=.
    const new_exec = built.line;

    var out: std.ArrayList(u8) = .empty;
    var patched = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try out.append(alloc, '\n');
        first = false;
        if (std.mem.startsWith(u8, line, "Exec=")) {
            const original = std.mem.trimEnd(u8, line, " \r");
            t.logLineFmt("   before: {s}", .{original});
            t.logLineFmt("   after:  {s}", .{new_exec});
            try out.appendSlice(alloc, new_exec);
            patched = true;
        } else {
            try out.appendSlice(alloc, line);
        }
    }
    if (!patched) {
        try out.append(alloc, '\n');
        try out.appendSlice(alloc, new_exec);
        patched = true;
    }
    {
        const f = try Io.Dir.cwd().createFile(io, desktop_file, .{ .truncate = true });
        defer f.close(io);
        var wbuf: [512]u8 = undefined;
        var w = f.writer(io, &wbuf);
        try w.interface.writeAll(out.items);
        try w.interface.flush();
    }
    t.logLineFmt("   Affinity.desktop updated to launch {s}", .{built.exe_name});

    // the handler rides along, as in the Python's create_affinity_url_handler()
    createAffinityUrlHandler(t, rc) catch |err| {
        if (err == error.NotOurs) {
            // createAffinityUrlHandler already said what it is handled by
        } else if (err != error.Cancelled) {
            t.logLineFmt("   warning: affinity:// handler not re-registered ({s})", .{@errorName(err)});
        }
    };
}


pub fn repairUrlProtocolCommand(t: *Task, rc: *const RunCtx) !void {
    const alloc = t.alloc;
    const drive_c = try std.fmt.allocPrint(alloc, "{s}/drive_c", .{rc.prefix_path});
    const exe = try std.fmt.allocPrint(alloc, "{s}/Program Files/Affinity/Affinity/Affinity.exe", .{drive_c});
    _ = Io.Dir.cwd().statFile(t.io, exe, .{}) catch return error.NotInstalled;

    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse return error.NoWine;
    var env = try winetricks.buildEnvMap(alloc, rc, wine_bin);
    defer env.deinit();

    const win_path = try std.fmt.allocPrint(alloc, "C:\\Program Files\\Affinity\\Affinity\\Affinity.exe", .{});
    const data = try std.fmt.allocPrint(alloc, "\"{s}\" \"%1\"", .{win_path});
    const argv = [_][]const u8{ wine_bin, "reg", "add", "HKEY_CLASSES_ROOT\\affinity\\shell\\open\\command", "/ve", "/d", data, "/f" };
    try t.runCommandEnv(&argv, .{ .raw = .fromSeconds(60), .clock = .awake }, &env, null);
    t.logLine("   affinity:// protocol command points at the v3 exe");
}


pub fn installFileManagerHandler(t: *Task, rc: *const RunCtx) !void {
    const alloc = t.alloc;
    const io = t.io;
    const install_dir = try std.fmt.allocPrint(alloc, "{s}/drive_c/Program Files/Affinity/Affinity", .{rc.prefix_path});
    _ = Io.Dir.cwd().statFile(io, install_dir, .{}) catch {
        t.logLine("   Affinity install directory not found; skipping the file-manager handler");
        return error.NotInstalled;
    };

    // Useless on a build that stubs RoResolveNamespace: the handler would
    // install, the entry would claim the types, and a double-click would
    // still open an empty application.
    if (!winmeta.wineResolvesWinrtNamespaces(alloc, io, rc)) {
        t.logLine("   this Wine build cannot open documents handed to it — handler not installed (use Wine 11.19 or 11.18)");
        return error.Unsupported;
    }

    // The handler is useless against shadowed metadata; assert it here too.
    _ = winmeta.clearShadowingWinmds(t, rc);
    const dest = try std.fmt.allocPrint(alloc, "{s}/affinity-on-linux.exe", .{install_dir});
    try fetchAsset(t, "AffinityHandler/affinity-on-linux.exe", dest, pins.byName("affinity-on-linux.exe"));
    if (Io.Dir.cwd().openFile(io, dest, .{ .mode = .read_write })) |f| {
        defer f.close(io);
        f.setPermissions(io, Io.File.Permissions.fromMode(0o755)) catch {};
    } else |_| {}
    t.logLine("   file-manager handler installed");
}


pub fn snapshotApplies(t: *Task, rc: *const RunCtx) bool {
    const nvidia = Io.Dir.cwd().statFile(t.io, "/proc/driver/nvidia/version", .{}) catch return false;
    _ = nvidia;
    const rel = Io.Dir.cwd().readFileAlloc(t.io, "/etc/os-release", t.alloc, .limited(8192)) catch return false;
    return snapshot_mod.appliesFor(rc.prefix_path, rc.home, true, rel);
}


pub fn desktopStepFn(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const short: []const u8 = if (std.mem.eql(u8, rc.app_code, "Add")) "Affinity" else rc.app_code;
    if (rc.write_host_entries) installAppIcons(t, rc) catch {};

    // The handler goes in before the desktop entry, which only claims the
    // document types once the handler is usable. Python calls
    // install_file_manager_handler unconditionally here (it itself skips
    // when the Unified directory is not in the prefix).
    installFileManagerHandler(t, rc) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
    };

    // createDesktopEntry handles the Ubuntu Snapshot branch, writes the entry
    // and (when the handler is usable) registers the MIME definitions.
    createDesktopEntry(t, rc, short) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   desktop entry: {s}", .{@errorName(err)});
    };
}


/// `update_existing_desktop_entries`: rewrite the Exec= line of existing
/// Affinity desktop entries after GPU selection / backend switch, preserving
/// the app exe each entry launches.
pub fn updateExistingDesktopEntries(t: *Task, rc: *const RunCtx) !void {
    if (!rc.write_host_entries) return;
    const alloc = t.alloc;
    const io = t.io;
    const home = homeDir(t, rc);
    if (home.len == 0) return;
    const desktop_dir = try std.fmt.allocPrint(alloc, "{s}/.local/share/applications", .{home});
    const names = [_][]const u8{ "AffinityPhoto.desktop", "AffinityDesigner.desktop", "AffinityPublisher.desktop", "Affinity.desktop" };

    var env_parts: std.ArrayList([]const u8) = .empty;
    try desktopLaunchEnvParts(t, rc, &env_parts);
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_path = winetricks.prefixWinePath(rc, &wbuf) orelse return;
    const prefix_str = std.mem.trimEnd(u8, rc.prefix_path, "/");
    const gpu_id = gpucfg.selectedGpu(t, rc);
    var switcherooctl: ?[]const u8 = null;
    if (std.mem.startsWith(u8, gpu_id, "nvidia_")) {
        const sw = t.captureCommand(&.{ "bash", "-c", "command -v switcherooctl" }, .{ .raw = .fromSeconds(5), .clock = .awake }, null) catch null;
        if (sw) |s| {
            const trimmed = std.mem.trim(u8, s, " \r\n\t");
            if (trimmed.len > 0) switcherooctl = trimmed;
        }
    }

    var updated: usize = 0;
    for (names) |name| {
        const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ desktop_dir, name });
        const text = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(256 * 1024)) catch continue;
        if (!entryServesThisPrefix(t, rc, path)) continue;
        // app path from `wine "..."` in the existing Exec=, else deterministic
        var app_path: ?[]const u8 = null;
        var fallback_buf: [std.fs.max_path_bytes]u8 = undefined;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "Exec=")) continue;
            const content = line[5..];
            if (std.mem.indexOf(u8, content, "wine \"")) |wi| {
                const qstart = wi + "wine \"".len;
                if (std.mem.indexOfScalarPos(u8, content, qstart, '"')) |qend| {
                    app_path = alloc.dupe(u8, content[qstart..qend]) catch null;
                }
            }
            break;
        }
        if (app_path == null) {
            const base_apps = try std.fmt.allocPrint(alloc, "{s}/drive_c/Program Files/Affinity", .{prefix_str});
            if (std.mem.eql(u8, name, "AffinityPhoto.desktop")) {
                app_path = std.fmt.bufPrint(&fallback_buf, "{s}/Photo 2/Photo.exe", .{base_apps}) catch null;
            } else if (std.mem.eql(u8, name, "AffinityDesigner.desktop")) {
                app_path = std.fmt.bufPrint(&fallback_buf, "{s}/Designer 2/Designer.exe", .{base_apps}) catch null;
            } else if (std.mem.eql(u8, name, "AffinityPublisher.desktop")) {
                app_path = std.fmt.bufPrint(&fallback_buf, "{s}/Publisher 2/Publisher.exe", .{base_apps}) catch null;
            } else if (std.mem.eql(u8, name, "Affinity.desktop")) {
                const hook = try std.fmt.allocPrint(alloc, "{s}/Affinity/AffinityHook.exe", .{base_apps});
                const has_hook = if (Io.Dir.cwd().access(io, hook, .{})) |_| true else |_| false;
                app_path = std.fmt.bufPrint(&fallback_buf, "{s}/Affinity/{s}", .{ base_apps, if (has_hook) "AffinityHook.exe" else "Affinity.exe" }) catch null;
            }
        }
        var new_line: std.ArrayList(u8) = .empty;
        if (switcherooctl) |sw| {
            try new_line.print(alloc, "Exec={s} launch env WINEPREFIX={s}", .{ sw, prefix_str });
        } else {
            try new_line.print(alloc, "Exec=env WINEPREFIX={s}", .{prefix_str});
        }
        for (env_parts.items) |part| try new_line.print(alloc, " {s}", .{part});
        try new_line.print(alloc, " {s}", .{wine_path});
        if (app_path) |ap| {
            if (std.mem.indexOfScalar(u8, ap, ' ') != null or !std.mem.startsWith(u8, ap, "/")) {
                try new_line.print(alloc, " \"{s}\"", .{ap});
            } else {
                try new_line.print(alloc, " {s}", .{ap});
            }
        }
        var out: std.ArrayList(u8) = .empty;
        var changed_exec = false;
        var it = std.mem.splitScalar(u8, text, '\n');
        var first = true;
        while (it.next()) |line| {
            if (!first) try out.append(alloc, '\n');
            first = false;
            if (std.mem.startsWith(u8, line, "Exec=")) {
                try out.appendSlice(alloc, new_line.items);
                changed_exec = true;
            } else {
                try out.appendSlice(alloc, line);
            }
        }
        if (!changed_exec) continue;
        const f = try Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, out.items);
        updated += 1;
        t.logLineFmt("   Updated desktop entry: {s}", .{name});
    }
    if (updated > 0) {
        t.logLineFmt("   updated {d} desktop entry/entries", .{updated});
    } else {
        t.logLine("   no desktop entries found to update");
    }
    // The affinity:// handler reuses Affinity.desktop's Exec= line.
    createAffinityUrlHandler(t, rc) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: could not refresh the affinity:// handler ({s})", .{@errorName(err)});
    };
}


pub fn extractAffinityCallbackUrl(alloc: std.mem.Allocator, pasted_in: []const u8) ?[]const u8 {
    const pasted = std.mem.trim(u8, pasted_in, " \t\r\n");
    if (pasted.len == 0) return null;
    var url: []const u8 = "";
    if (std.mem.startsWith(u8, pasted, "affinity://")) {
        url = pasted;
    } else {
        const qmark = std.mem.indexOfScalar(u8, pasted, '?') orelse return null;
        const rest = pasted[qmark + 1 ..];
        const end = std.mem.indexOfScalar(u8, rest, '#') orelse rest.len;
        var found = false;
        var it = std.mem.splitScalar(u8, rest[0..end], '&');
        while (it.next()) |pair| {
            if (!std.mem.startsWith(u8, pair, "url=")) continue;
            url = percentDecode(alloc, pair[4..]) catch return null;
            found = true;
            break;
        }
        if (!found) return null;
    }
    if (!std.mem.startsWith(u8, url, "affinity://")) return null;
    // a real callback is a URL, not a stray word; an absurdly long one is
    // not ours either
    if (url.len <= 20 or url.len >= 8192) return null;
    return url;
}


pub fn percentDecode(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    const out = try alloc.alloc(u8, s.len);
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '+') {
            out[w] = ' ';
            w += 1;
            i += 1;
        } else if (c == '%' and i + 2 < s.len) {
            const hi = std.fmt.charToDigit(s[i + 1], 16) catch {
                out[w] = c;
                w += 1;
                i += 1;
                continue;
            };
            const lo = std.fmt.charToDigit(s[i + 2], 16) catch {
                out[w] = c;
                w += 1;
                i += 1;
                continue;
            };
            out[w] = hi * 16 + lo;
            w += 1;
            i += 3;
        } else {
            out[w] = c;
            w += 1;
            i += 1;
        }
    }
    return out[0..w];
}


pub fn injectCallbackStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const exe = try std.fmt.allocPrint(t.alloc, "{s}/drive_c/Program Files/Affinity/Affinity/Affinity.exe", .{rc.prefix_path});
    _ = Io.Dir.cwd().statFile(t.io, exe, .{}) catch {
        t.logLineFmt("   Affinity v3 is not installed in this prefix ({s})", .{exe});
        return error.NotInstalled;
    };

    // The UI Paste Link form already collected the link into dialog_name;
    // only ask again for CLI/engine runs that did not supply one.
    const preset = std.mem.trim(u8, rc.dialog_name, " \t\r\n");
    var pasted_text: []const u8 = preset;
    if (preset.len == 0) {
        const a = t.askPrompt(
            .text,
            "Paste Sign-in URL",
            "Paste the sign-in callback URL from the browser, then continue. Either the full page address or the affinity:// link. Use this only when the browser handoff does not reach Affinity by itself.",
            &.{},
            0,
        );
        if (a.kind == .cancelled) return error.Cancelled;
        pasted_text = a.text;
    }
    const url = extractAffinityCallbackUrl(t.alloc, pasted_text) orelse {
        t.logLine("   That does not look like an affinity:// callback URL. Nothing was sent.");
        if (preset.len > 0) return error.Failed;
        return;
    };

    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse return error.NoWine;
    // The launch environment, not winetricks': its mscoree= and mshtml=
    // overrides keep .NET from loading, so this second Affinity exits (code
    // 53) without handing the link to the running one (#243).
    const app_dir = std.fs.path.dirname(exe) orelse "";
    var env = try launch_env.affinityLaunchBaseEnv(t, rc, app_dir, wine_bin, null);
    defer env.deinit();
    const win_exe = "C:\\Program Files\\Affinity\\Affinity\\Affinity.exe";
    t.logLineFmt("   handing a {d}-character callback URL to Affinity…", .{url.len});
    const argv = [_][]const u8{ wine_bin, win_exe, url };
    t.runCommandEnv(&argv, .{ .raw = .fromSeconds(120), .clock = .awake }, &env, null) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLine("   Affinity did not accept the callback. Make sure Affinity is running, then try again with a fresh URL.");
        log.warn("prefix {s}: callback handoff refused ({s}); url length {d} not logged", .{ rc.prefix_path, @errorName(err), url.len });
        return;
    };
    t.logLine("   callback handed to Affinity. If it does not sign in within a few seconds, the code expired: start the browser sign-in again and paste the fresh URL.");
}


pub fn canvaHandlerStepFn(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    repairUrlProtocolCommand(t, rc) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: protocol command fix failed ({s})", .{@errorName(err)});
    };
    createAffinityUrlHandler(t, rc) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: could not register the affinity:// handler ({s})", .{@errorName(err)});
    };
}


pub fn registerTypesStepFn(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    try registerDocumentTypes(t, rcOf(t));
}

