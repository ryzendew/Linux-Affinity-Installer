//! Wine provisioning (§2.5, `setup_wine`): version configs, pinned download,
//! verification, extraction, symlink, and the first contact with the prefix.
//! Ported step by step from the Python installer — the flow, the messages and
//! the failure behaviour follow it.

const std = @import("std");
const Io = std.Io;
const task_mod = @import("../core/task.zig");
const fetch = @import("../net/fetch.zig");
const pins_mod = @import("../platform/pins.zig");
const distro_mod = @import("../platform/distro.zig");
const proc_mod = @import("../platform/proc.zig");
const paths_mod = @import("../platform/paths.zig");

/// Per-run context a plan needs from the caller: where to install and which
/// Wine build. Steps receive it as `ctx`.
pub const RunCtx = struct {
    /// The install dir (e.g. ~/.AffinityLinux) — the Wine prefix lives here.
    prefix_path: []const u8,
    /// Which pinned build to provision ("12.0" default, "11.21" stable fallback…).
    wine_version: []const u8 = "12.0",
    /// Which application the run is for — the installer's app codes: "Add"
    /// (the Unified v3 app, the default), "Photo", "Designer", "Publisher".
    /// Per-app install/update flows pick the right exe, desktop entry and
    /// post-install extras from it (§ run_installation / run_update).
    app_code: []const u8 = "Add",
    home: []const u8 = "",
    /// DPI scaling selected in the UI (96–480; 96 = 100%).
    dpi: u32 = 96,
    /// For manager actions: the selected managed prefix (name + path). Empty
    /// falls back to prefix_path (the single-install flow).
    manager_name: []const u8 = "",
    manager_prefix: []const u8 = "",
    /// Values collected from the modal dialog that launched this run.
    dialog_name: []const u8 = "",
    dialog_file: []const u8 = "",
    dialog_text2: []const u8 = "",
    dialog_option: u8 = 0,
    /// False for a manager-managed prefix: the manager owns the fixed-name
    /// host entries (the Python hosted installer's manages_host_entries()).
    write_host_entries: bool = true,
    /// Install Components retries any failed verb once (Python
    /// `_install_winetricks_deps`); configure_wine only retries dotnet verbs.
    retry_all_components: bool = false,
    /// First radio/select choice and the checked boxes (bit `ei * 4 + ci`)
    /// from the dialog, for manager actions with several modes.
    dialog_select: u8 = 0,
    /// Renderer segment click from Setup (0 Vulkan, 1 OpenGL, 2 GDI): skips
    /// the renderer prompt in Set Windows 11 + Renderer.
    renderer_override: ?u8 = null,
    dialog_checks: u64 = 0,
    /// True when the dialog supplied checkbox state (so an all-zero mask is
    /// "nothing ticked", not "no checkboxes in this form").
    dialog_checks_valid: bool = false,
    /// The host environment block (pointers into the process's own environ).
    /// Child environments are built by inheriting this and then overriding —
    /// `environ_map` REPLACES the child env, so a child that gets only the
    /// overrides loses HOME/PATH and winetricks looks for its cache in
    /// `/.cache`.
    environ_entries: []const [*:0]const u8 = &.{},
};

/// The base child environment: the host environment plus WINEPREFIX.
pub fn baseEnv(alloc: std.mem.Allocator, rc: *const RunCtx) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(alloc);
    errdefer env.deinit();
    try env.putPosixBlock(.{ .slice = rc.environ_entries });
    try env.put("WINEPREFIX", rc.prefix_path);
    return env;
}

pub const Version = struct {
    id: []const u8,
    url: []const u8,
    /// Tarball name while it sits in the prefix (deleted after extraction).
    file_name: []const u8,
    /// Name in pins.zig — the pinned SHA-256 this tarball must match.
    pin_name: []const u8,
    /// The stable symlink the rest of the install goes through.
    symlink_name: []const u8 = "ElementalWarriorWine",
    /// Prefix of the directory the tarball extracts to ("…11.21*").
    dir_prefix: []const u8,
    display_name: []const u8,
};

// POC SOURCE — the fork's releases of the Affinity patch sets (the Python
// installer's _pinned_wine_version_config, transcribed).
pub const v11_18 = Version{
    .id = "11.18",
    .url = "https://github.com/jfacemyer/Affinity-Wine-Builder/releases/download/11.18-r1/ElementalWarrior-wine-11.18.tar.xz",
    .file_name = "ElementalWarrior-wine-11.18.tar.xz",
    .pin_name = "wine-11.18",
    .dir_prefix = "ElementalWarrior-wine-11.18",
    .display_name = "Wine 11.18 (Affinity login fix + performance patches)",
};

pub const v11_19 = Version{
    .id = "11.19",
    .url = "https://github.com/jfacemyer/Affinity-Wine-Builder/releases/download/11.19-r10/ElementalWarrior-wine-11.19.tar.xz",
    .file_name = "ElementalWarrior-wine-11.19.tar.xz",
    .pin_name = "wine-11.19",
    .dir_prefix = "ElementalWarrior-wine-11.19",
    .display_name = "Wine 11.19 (full Affinity patch set)",
};

pub const v11_20 = Version{
    .id = "11.20",
    .url = "https://github.com/jfacemyer/Affinity-Wine-Builder/releases/download/11.20-r8/ElementalWarrior-wine-11.20.tar.xz",
    .file_name = "ElementalWarrior-wine-11.20.tar.xz",
    .pin_name = "wine-11.20",
    .dir_prefix = "ElementalWarrior-wine-11.20",
    .display_name = "Wine 11.20 (full Affinity patch set)",
};

pub const v11_21 = Version{
    .id = "11.21",
    .url = "https://github.com/jfacemyer/Affinity-Wine-Builder/releases/download/11.21-r6/ElementalWarrior-wine-11.21.tar.xz",
    .file_name = "ElementalWarrior-wine-11.21.tar.xz",
    .pin_name = "wine-11.21",
    .dir_prefix = "ElementalWarrior-wine-11.21",
    .display_name = "Wine 11.21 (stable fallback - full Affinity patch set)",
};

pub const v12_0 = Version{
    .id = "12.0",
    .url = "https://github.com/jfacemyer/Affinity-on-Linux-Wine-Builder/releases/download/12.0-rc1-r5/ElementalWarrior-wine-12.0-rc1.tar.xz",
    .file_name = "ElementalWarrior-wine-12.0-rc1.tar.xz",
    .pin_name = "wine-12.0",
    .dir_prefix = "ElementalWarrior-wine-12.0-rc1",
    .display_name = "Wine 12.0-rc1 (release candidate - full Affinity patch set)",
};

pub const default_version = &v12_0;
/// Unknown/older version ids fall back to the 11.21 build, like the
/// Python's `_get_wine_version_config` else branch.
pub const fallback_version = &v11_21;

pub fn byId(id: []const u8) ?*const Version {
    const all = [_]*const Version{ &v11_18, &v11_19, &v11_20, &v11_21, &v12_0 };
    for (&all) |v| if (std.mem.eql(u8, v.id, id)) return v;
    return null;
}

/// `release_download_url`: AFFINITY_RELEASES_FROM=https://<host>/<owner>
/// rewrites only the fork's github.com/jfacemyer release downloads; pins do
/// not change (the substituted host must serve the identical pinned bytes).
pub fn releaseDownloadUrl(alloc: std.mem.Allocator, rc: *const RunCtx, url: []const u8) ![]const u8 {
    const raw = paths_mod.envValue(alloc, rc.environ_entries, "AFFINITY_RELEASES_FROM") orelse return url;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const alt = std.mem.trimEnd(u8, trimmed, "/");
    const home = "https://github.com/jfacemyer";
    if (alt.len == 0 or !std.mem.startsWith(u8, url, home ++ "/")) return url;
    return std.fmt.allocPrint(alloc, "{s}{s}", .{ alt, url[home.len..] });
}

fn ctxOf(ctx: ?*const anyopaque) *const RunCtx {
    return @ptrCast(@alignCast(ctx.?));
}

fn versionOf(rc: *const RunCtx) *const Version {
    return byId(rc.wine_version) orelse fallback_version;
}

/// Build a path on the stack — no allocation, no cleanup.
fn pathIn(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, fmt, args) catch "";
}

/// `which wine` — the patched build needs system Wine's plumbing for first
/// contact (the Python installer refuses to run without it).
fn checkSystemWine(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const argv = [_][]const u8{ "/bin/sh", "-c", "command -v wine" };
    t.runCommand(&argv, .{ .raw = .fromSeconds(15), .clock = .awake }) catch {
        t.logLine("   System Wine not found. System Wine is required for installation:");
        t.logLine("     Arch:     sudo pacman -S wine");
        t.logLine("     Fedora:   sudo dnf install wine");
        t.logLine("     Ubuntu:   sudo apt install wine");
        return error.Failed;
    };
}

/// `wineserver -k` scoped to this prefix — nothing should be holding the
/// prefix while its Wine is replaced. Not fatal if there is nothing running.
fn stopWineProcesses(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    const rc = ctxOf(ctx);
    var env = try baseEnv(t.alloc, rc);
    defer env.deinit();
    const argv = [_][]const u8{ "wineserver", "-k" };
    t.runBestEffort(&argv, .{ .raw = .fromSeconds(30), .clock = .awake }, &env);
    t.logLine("   (prefix cleared of running Wine processes)");
}

fn createInstallDir(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    const rc = ctxOf(ctx);
    Io.Dir.cwd().createDirPath(t.io, rc.prefix_path) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => {
            t.logLineFmt("   could not create {s}: {s}", .{ rc.prefix_path, @errorName(err) });
            return error.Failed;
        },
    };
    t.logLineFmt("   {s} ready", .{rc.prefix_path});
}


fn compactStamp(alloc: std.mem.Allocator, secs_in: i64) ![]const u8 {
    const secs: u64 = if (secs_in < 0) 0 else @intCast(secs_in);
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(alloc, "{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{
        yd.year, md.month.numeric(), md.day_index + 1,
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    });
}

fn ubuntuFamily(d: *const distro_mod.Distro) bool {
    if (std.mem.eql(u8, d.id, "ubuntu") or std.mem.eql(u8, d.id, "linuxmint") or
        std.mem.eql(u8, d.id, "zorin") or std.mem.eql(u8, d.id, "pop")) return true;
    if (std.mem.indexOf(u8, d.id_like, "ubuntu") != null) return true;
    return false;
}

fn prefixHasInstalledAffinity(t: *task_mod.Task, rc: *const RunCtx) bool {
    const exes = [_][]const u8{
        "drive_c/Program Files/Affinity/Photo 2/Photo.exe",
        "drive_c/Program Files/Affinity/Designer 2/Designer.exe",
        "drive_c/Program Files/Affinity/Publisher 2/Publisher.exe",
        "drive_c/Program Files/Affinity/Affinity/Affinity.exe",
    };
    for (exes) |rel| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ rc.prefix_path, rel }) catch continue;
        if (Io.Dir.cwd().statFile(t.io, p, .{})) |_| return true else |_| {}
    }
    return false;
}

/// `backup_incomplete_ubuntu_prefix`: an existing Ubuntu-family prefix with
/// no installed Affinity app (system.reg exists) is moved beside itself so
/// setup can continue from a clean prefix. Affinity-containing prefixes are
/// never touched.
fn backupIncompletePrefix(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    const rc = ctxOf(ctx);
    const d = distro_mod.detect(t.alloc, t.io) catch return;
    if (!ubuntuFamily(&d)) return;
    const prefix_trim = std.mem.trimEnd(u8, rc.prefix_path, "/");
    var rbuf: [std.fs.max_path_bytes]u8 = undefined;
    const reg_path = std.fmt.bufPrint(&rbuf, "{s}/system.reg", .{prefix_trim}) catch return;
    if (Io.Dir.cwd().statFile(t.io, reg_path, .{})) |_| {} else |_| return;
    if (prefixHasInstalledAffinity(t, rc)) return;

    const parent = std.fs.path.dirname(prefix_trim) orelse ".";
    const base_name = std.fs.path.basename(prefix_trim);
    const stamp = try compactStamp(t.alloc, std.Io.Timestamp.now(t.io, .real).toSeconds());
    const backup = try std.fmt.allocPrint(t.alloc, "{s}/{s}.backup-{s}", .{ parent, base_name, stamp });
    t.logLine("   detected an existing Ubuntu-family Wine prefix without installed Affinity applications");
    t.logLineFmt("   backing it up to {s} so setup can continue from a clean prefix", .{backup});
    var env = try baseEnv(t.alloc, rc);
    defer env.deinit();
    _ = proc_mod.stopPrefixWineProcesses(t, &env, 8);
    Io.Dir.cwd().rename(prefix_trim, Io.Dir.cwd(), backup, t.io) catch |err| {
        t.logLineFmt("   failed to back up incomplete Wine prefix: {s}", .{@errorName(err)});
        return error.Failed;
    };
    try Io.Dir.cwd().createDirPath(t.io, rc.prefix_path);
    t.logLine("   incomplete Wine prefix backed up");
}

fn downloadWine(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    const rc = ctxOf(ctx);
    const v = versionOf(rc);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dest = pathIn(&pbuf, "{s}/{s}", .{ rc.prefix_path, v.file_name });
    const url = try releaseDownloadUrl(t.alloc, rc, v.url);
    t.logLineFmt("   {s} ← {s}", .{ v.display_name, url });
    var watch = fetch.MilestoneWatch{ .t = t };
    try fetch.download(t.alloc, t.io, url, dest, &t.cancel_flag, .{
        .ctx = &watch,
        .onBytes = &fetch.MilestoneWatch.onBytes,
    });
}

fn verifyWine(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    const rc = ctxOf(ctx);
    const v = versionOf(rc);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = pathIn(&pbuf, "{s}/{s}", .{ rc.prefix_path, v.file_name });
    const pin = pins_mod.byName(v.pin_name) orelse return error.MissingPin;
    fetch.verifyAgainstPin(t, pin, path) catch {
        // a tarball that is not the pinned one is refused, not installed
        Io.Dir.cwd().deleteFile(t.io, path) catch {};
        return error.Failed;
    };
}

/// Extract into the prefix (`tar -xJf` — the engine orchestrates, it does not
/// reimplement xz), then link `ElementalWarriorWine` → the extracted build.
fn extractWine(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    const rc = ctxOf(ctx);
    const v = versionOf(rc);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const tarball = pathIn(&pbuf, "{s}/{s}", .{ rc.prefix_path, v.file_name });
    const extract_argv = [_][]const u8{ "tar", "-xJf", tarball, "-C", rc.prefix_path };
    try t.runCommand(&extract_argv, .{ .raw = .fromSeconds(180), .clock = .awake });
    Io.Dir.cwd().deleteFile(t.io, tarball) catch {};

    // find the extracted build directory and point the stable name at it
    var prefix_dir = Io.Dir.openDirAbsolute(t.io, rc.prefix_path, .{ .iterate = true }) catch return error.Failed;
    defer prefix_dir.close(t.io);
    var found: ?[]const u8 = null;
    var it = prefix_dir.iterate();
    while (it.next(t.io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (std.mem.startsWith(u8, entry.name, v.dir_prefix)) {
            found = try t.alloc.dupe(u8, entry.name);
            break;
        }
    }
    const src = found orelse {
        t.logLineFmt("   could not find the extracted Wine directory for {s}", .{v.id});
        return error.Failed;
    };

    var lbuf: [std.fs.max_path_bytes]u8 = undefined;
    const link_path = pathIn(&lbuf, "{s}/{s}", .{ rc.prefix_path, v.symlink_name });
    // replace an old symlink or directory from a previous install
    if (Io.Dir.cwd().statFile(t.io, link_path, .{})) |st| {
        if (st.kind == .sym_link) {
            Io.Dir.cwd().deleteFile(t.io, link_path) catch {};
        } else {
            Io.Dir.cwd().deleteTree(t.io, link_path) catch {};
        }
    } else |_| {}
    Io.Dir.cwd().symLink(t.io, src, link_path, .{ .is_directory = true }) catch |err| {
        t.logLineFmt("   could not symlink {s}: {s}", .{ v.symlink_name, @errorName(err) });
        return error.Failed;
    };
    t.logLineFmt("   {s} → {s}", .{ v.symlink_name, src });
    cacheAllVersionsIfRequested(t, rc, v.id);
}

/// First contact: the patched build's `wine` must exist and run.
fn verifyWineBinary(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    const rc = ctxOf(ctx);
    const v = versionOf(rc);
    var bbuf: [std.fs.max_path_bytes]u8 = undefined;
    const bin = pathIn(&bbuf, "{s}/{s}/bin/wine", .{ rc.prefix_path, v.symlink_name });
    Io.Dir.cwd().access(t.io, bin, .{}) catch {
        t.logLine("   Wine binary not found");
        return error.Failed;
    };
    const ver_argv = [_][]const u8{ bin, "--version" };
    try t.runCommand(&ver_argv, .{ .raw = .fromSeconds(30), .clock = .awake });
}

pub const all_versions = [_]*const Version{ &v11_18, &v11_19, &v11_20, &v11_21, &v12_0 };
/// The builds `_download_all_wine_versions_to_cache` caches (the offered ones).
pub const cacheable_versions = [_]*const Version{ &v11_21, &v12_0 };

/// Download + pin-verify + extract one Wine build into `cache_dir/<id>`
/// (the Python `_download_wine_to_cache`). Already cached = no-op.
pub fn cacheWineVersion(t: *task_mod.Task, cache_dir: []const u8, v: *const Version) !void {
    const alloc = t.alloc;
    const io = t.io;
    const target = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ cache_dir, v.id });
    const target_wine = try std.fmt.allocPrint(alloc, "{s}/bin/wine", .{target});
    if (Io.Dir.cwd().statFile(io, target_wine, .{})) |_| {
        t.logLineFmt("   {s} already cached", .{v.display_name});
        return;
    } else |_| {}

    try Io.Dir.cwd().createDirPath(io, cache_dir);
    const tarball = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ cache_dir, v.file_name });
    if (Io.Dir.cwd().statFile(io, tarball, .{})) |_| {} else |_| {
        t.logLineFmt("   caching {s}…", .{v.display_name});
        const url: []const u8 = blk: {
            if (t.run_ctx) |c| {
                const rc: *const RunCtx = @ptrCast(@alignCast(c));
                break :blk releaseDownloadUrl(alloc, rc, v.url) catch v.url;
            }
            break :blk v.url;
        };
        var watch = fetch.MilestoneWatch{ .t = t };
        fetch.download(alloc, io, url, tarball, &t.cancel_flag, .{
            .ctx = &watch,
            .onBytes = &fetch.MilestoneWatch.onBytes,
        }) catch |err| {
            t.logLineFmt("   warning: could not download {s}: {s}", .{ v.id, @errorName(err) });
            return err;
        };
    }
    const pin = pins_mod.byName(v.pin_name) orelse return error.MissingPin;
    fetch.verifyAgainstPin(t, pin, tarball) catch |err| {
        Io.Dir.cwd().deleteFile(io, tarball) catch {};
        return err;
    };
    const argv = [_][]const u8{ "tar", "-xJf", tarball, "-C", cache_dir };
    t.runCommand(&argv, .{ .raw = .fromSeconds(240), .clock = .awake }) catch |err| {
        Io.Dir.cwd().deleteFile(io, tarball) catch {};
        return err;
    };
    Io.Dir.cwd().deleteFile(io, tarball) catch {};

    // find the extracted directory and rename it to cache_dir/<id>
    var found: ?[]const u8 = null;
    if (Io.Dir.openDirAbsolute(io, cache_dir, .{ .iterate = true })) |d| {
        var dir = d;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind == .directory and std.mem.startsWith(u8, e.name, v.dir_prefix)) {
                found = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ cache_dir, e.name });
                break;
            }
        }
    } else |_| {}
    const extracted = found orelse {
        t.logLineFmt("   could not find the extracted Wine directory for {s}", .{v.id});
        return error.Failed;
    };
    if (!std.mem.eql(u8, extracted, target)) {
        Io.Dir.cwd().deleteTree(io, target) catch {};
        Io.Dir.cwd().rename(extracted, Io.Dir.cwd(), target, io) catch |err| {
            t.logLineFmt("   could not cache {s}: {s}", .{ v.id, @errorName(err) });
            return error.Failed;
        };
    }
    t.logLineFmt("   cached {s} for Wine switching", .{v.display_name});
}

/// `AFFINITY_CACHE_ALL_WINE=1` caches every other pinned build in
/// `<prefix>/Wine-Switch` so switching needs no network later.
pub fn cacheAllVersionsIfRequested(t: *task_mod.Task, rc: *const RunCtx, selected_id: []const u8) void {
    const flag = @import("../platform/paths.zig").envValue(t.alloc, rc.environ_entries, "AFFINITY_CACHE_ALL_WINE") orelse return;
    if (!std.mem.eql(u8, std.mem.trim(u8, flag, " \t\r\n"), "1")) return;
    const cache_dir = std.fmt.allocPrint(t.alloc, "{s}/Wine-Switch", .{rc.prefix_path}) catch return;
    t.logLine("   caching all Wine versions for offline switching…");
    for (cacheable_versions) |v| {
        if (std.mem.eql(u8, v.id, selected_id)) continue;
        cacheWineVersion(t, cache_dir, v) catch |err| {
            if (err == error.Cancelled) return;
            t.logLineFmt("   warning: {s} was not cached ({s})", .{ v.id, @errorName(err) });
        };
    }
}

/// One-click's combined display row: verify, then extract.
fn verifyAndExtractWine(t: *task_mod.Task, ctx: ?*const anyopaque) anyerror!void {
    try verifyWine(t, ctx);
    try extractWine(t, ctx);
}

/// The step list fragments the plans assemble. Each takes the RunCtx via
/// `step.ctx`; see `plans.build`.
pub const steps = struct {
    pub const check_system_wine = task_mod.Step{
        .name = "Check system Wine",
        .kind = .real,
        .expected_s = 5,
        .run = &checkSystemWine,
    };
    pub const stop_wine = task_mod.Step{
        .name = "Stop running Wine processes",
        .kind = .real,
        .expected_s = 10,
        .run = &stopWineProcesses,
    };
    pub const backup_prefix = task_mod.Step{
        .name = "Back up an incomplete prefix",
        .kind = .real,
        .expected_s = 10,
        .run = &backupIncompletePrefix,
    };
    pub const create_install_dir = task_mod.Step{
        .name = "Create the install folder",
        .kind = .real,
        .expected_s = 5,
        .run = &createInstallDir,
    };
    pub const download_wine = task_mod.Step{
        .name = "Download Wine 12.0",
        .kind = .real,
        .expected_s = 300,
        .run = &downloadWine,
    };
    pub const verify_wine = task_mod.Step{
        .name = "Verify against the pinned SHA-256",
        .kind = .real,
        .expected_s = 10,
        .run = &verifyWine,
    };
    pub const extract_wine = task_mod.Step{
        .name = "Extract into the prefix",
        .kind = .real,
        .expected_s = 60,
        .run = &extractWine,
    };
    pub const verify_extract_wine = task_mod.Step{
        .name = "Verify and extract Wine",
        .kind = .real,
        .expected_s = 60,
        .run = &verifyAndExtractWine,
    };
    pub const verify_binary = task_mod.Step{
        .name = "Check the Wine binary",
        .kind = .real,
        .expected_s = 10,
        .run = &verifyWineBinary,
    };
};

test "version table" {
    try std.testing.expectEqualStrings("12.0", default_version.id);
    try std.testing.expect(std.mem.indexOf(u8, v12_0.url, "12.0-rc1-r5") != null);
    try std.testing.expectEqualStrings("ElementalWarrior-wine-12.0-rc1.tar.xz", v12_0.file_name);
    try std.testing.expectEqualStrings("ElementalWarrior-wine-12.0-rc1", v12_0.dir_prefix);
    try std.testing.expect(std.mem.indexOf(u8, v11_21.url, "11.21-r6") != null);
    try std.testing.expect(byId("11.20") == &v11_20);
    try std.testing.expect(byId("12.0") == &v12_0);
    try std.testing.expect(byId("9.9") == null);
    try std.testing.expectEqualStrings("11.21", fallback_version.id);
    try std.testing.expect(pins_mod.byName("wine-12.0") != null);
    // every version must have a pin to verify against
    inline for (.{ &v11_18, &v11_19, &v11_20, &v11_21, &v12_0 }) |v| {
        try std.testing.expect(pins_mod.byName(v.pin_name) != null);
    }
}
