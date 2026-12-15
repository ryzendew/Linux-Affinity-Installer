//! Finding and driving AffinityOnLinux's installer.
//!
//! Port of `AffinityManager/affinity_manager/installer.py`. The manager does
//! not install anything itself: it finds an installer that understands
//! `AFFINITY_INSTALL_DIR`, checks that support before launching, and can start
//! Affinity through the prefix's own Wine with the launch environment.

const std = @import("std");
const ctx_mod = @import("ctx.zig");
const registry = @import("registry.zig");
const settings = @import("settings.zig");
const probe = @import("probe.zig");
const commands = @import("commands.zig");
const Ctx = ctx_mod.Ctx;

pub const ENV_SCRIPT = "AFFINITY_INSTALLER_SCRIPT";
pub const ENV_INSTALL_DIR = "AFFINITY_INSTALL_DIR";
pub const ENV_INSTALLER_FILE = "AFFINITY_INSTALLER_FILE";
pub const SCRIPT_NAME = "AffinityLinuxInstaller.py";

pub const DEFAULT_REMOTE = "https://github.com/jfacemyer/Linux-Affinity-Manager";
pub const DEFAULT_BRANCH = "main";

pub const Error = error{ InstallerNotFound, InstallerTooOld };

/// The branch carrying AFFINITY_INSTALL_DIR and AFFINITY_INSTALLER_FILE.
pub fn preferredRemote(alloc: std.mem.Allocator, ctx: *const Ctx) ![]const u8 {
    var base = ctx.getenv("AFFINITY_MANAGER_REPO") orelse DEFAULT_REMOTE;
    base = std.mem.trimEnd(u8, base, "/");
    if (base.len == 0) base = DEFAULT_REMOTE;
    return std.fmt.allocPrint(alloc, "{s}.git", .{base});
}

pub fn preferredBranch(ctx: *const Ctx) []const u8 {
    return ctx.getenv("AFFINITY_MANAGER_BRANCH") orelse DEFAULT_BRANCH;
}

/// A checkout the manager owns, under its own metadata directory.
pub fn managedCheckout(ctx: *const Ctx) ![]const u8 {
    const dir = try registry.managerDir(ctx);
    return ctx.join(&.{ dir, "AffinityOnLinux" });
}

fn executablePathAlloc(ctx: *const Ctx) ?[]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = @import("../platform/paths.zig").executablePath(ctx.io, &buf) catch return null;
    return ctx.alloc.dupe(u8, buf[0..n]) catch null;
}

fn currentDir(ctx: *const Ctx) ![]const u8 {
    return std.process.currentPathAlloc(ctx.io, ctx.alloc) catch try ctx.alloc.dupe(u8, ".");
}

/// Checkout root: the directory containing `AffinityScripts/SCRIPT_NAME`.
/// Derived from the executable (walking up from `zig-out/bin` works), with
/// the current directory as the fallback used when the binary has no
/// AffinityScripts beside it.
fn checkoutRoot(ctx: *const Ctx) ![]const u8 {
    if (executablePathAlloc(ctx)) |exe| {
        var dir_opt: ?[]const u8 = std.fs.path.dirname(exe);
        var depth: usize = 0;
        while (dir_opt) |dir| : (depth += 1) {
            if (depth > 10) break;
            const candidate = try std.fmt.allocPrint(ctx.alloc, "{s}/AffinityScripts/{s}", .{ dir, SCRIPT_NAME });
            if (ctx.fileExists(candidate)) return dir;
            dir_opt = std.fs.path.dirname(dir);
        }
    }
    return currentDir(ctx);
}

/// The installer beside this manager, when the manager lives inside
/// AffinityOnLinux as AffinityManager/ (merged layout: root/AffinityScripts).
pub fn vendoredInstaller(ctx: *const Ctx) ![]const u8 {
    const root = try checkoutRoot(ctx);
    return ctx.join(&.{ root, "AffinityScripts", SCRIPT_NAME });
}

fn managerHere(ctx: *const Ctx) ![]const u8 {
    const root = try checkoutRoot(ctx);
    const in_tree = try ctx.join(&.{ root, "AffinityManager" });
    if (ctx.dirExists(in_tree)) return in_tree;
    return root;
}

/// Where to look, in order of how deliberate the choice is.
pub fn candidatePaths(ctx: *const Ctx) ![][]const u8 {
    const alloc = ctx.alloc;
    var out: std.ArrayList([]const u8) = .empty;

    if (ctx.getenv(ENV_SCRIPT)) |override_raw| {
        const override = std.mem.trim(u8, override_raw, " \t\r\n");
        if (override.len > 0) try out.append(alloc, try ctx.expandHome(override));
    }
    if (settings.getString(ctx, "installer_script")) |configured_raw| {
        const configured = std.mem.trim(u8, configured_raw, " \t\r\n");
        if (configured.len > 0) try out.append(alloc, try ctx.expandHome(configured));
    }
    try out.append(alloc, try vendoredInstaller(ctx));

    const managed = try managedCheckout(ctx);
    try out.append(alloc, try ctx.join(&.{ managed, "AffinityScripts", SCRIPT_NAME }));

    const here = try managerHere(ctx);
    try out.append(alloc, try ctx.join(&.{ here, SCRIPT_NAME }));
    const here_parent = std.fs.path.dirname(here) orelse here;
    try out.append(alloc, try ctx.join(&.{ here_parent, "AffinityOnLinux", "AffinityScripts", SCRIPT_NAME }));

    try out.append(alloc, try ctx.join(&.{ ctx.home, ".AffinityLinuxManager", SCRIPT_NAME }));
    try out.append(alloc, try ctx.join(&.{ ctx.home, ".local", "share", "AffinityOnLinux", SCRIPT_NAME }));
    return out.toOwnedSlice(alloc);
}

pub fn missingMessage(alloc: std.mem.Allocator) ![]const u8 {
    return std.fmt.allocPrint(alloc, "Could not find {s}. Set ${s} to its path, or put a checkout of AffinityOnLinux beside this project.", .{ SCRIPT_NAME, ENV_SCRIPT });
}

pub fn tooOldMessage(alloc: std.mem.Allocator, script: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s} does not understand {s}, so it would install into ~/.AffinityLinux regardless of which prefix was asked for. Update AffinityOnLinux before creating prefixes.", .{ script, ENV_INSTALL_DIR });
}

pub fn findInstaller(ctx: *const Ctx) ![]const u8 {
    const paths = try candidatePaths(ctx);
    for (paths) |path| {
        if (ctx.fileExists(path)) return path;
    }
    return error.InstallerNotFound;
}

/// Whether this installer honours AFFINITY_INSTALL_DIR, read from its source.
pub fn supportsInstallDir(ctx: *const Ctx, script: []const u8) bool {
    const text = ctx.readFileOrNull(script, 128 * 1024 * 1024) orelse return false;
    return std.mem.indexOf(u8, text, ENV_INSTALL_DIR) != null;
}

pub fn checkInstaller(ctx: *const Ctx, script_opt: ?[]const u8) ![]const u8 {
    const script = if (script_opt) |s| s else try findInstaller(ctx);
    if (!supportsInstallDir(ctx, script)) return error.InstallerTooOld;
    return script;
}

// -------------------------------------------------------------- launching --

/// Build the child environment for `launch`: the host/base environment plus
/// AFFINITY_INSTALL_DIR, with AFFINITY_INSTALLER_FILE set when a pin was given
/// and removed when it was not (a stale pin must never leak to the next
/// prefix). Returned map owns its allocations and must be deinit()'d.
pub fn buildLaunchEnv(
    ctx: *const Ctx,
    base_env: ?*const std.process.Environ.Map,
    install_dir: []const u8,
    installer_file: ?[]const u8,
) !std.process.Environ.Map {
    const alloc = ctx.alloc;
    var child = if (base_env) |b| try b.clone(alloc) else blk: {
        var m = std.process.Environ.Map.init(alloc);
        errdefer m.deinit();
        try m.putPosixBlock(.{ .slice = ctx.environ });
        break :blk m;
    };
    errdefer child.deinit();

    const expanded_dir = try ctx.expandHome(install_dir);
    try child.put(ENV_INSTALL_DIR, expanded_dir);
    if (installer_file) |f| {
        if (f.len > 0) {
            const expanded_file = try ctx.expandHome(f);
            try child.put(ENV_INSTALLER_FILE, expanded_file);
        } else {
            _ = child.swapRemove(ENV_INSTALLER_FILE);
        }
    } else {
        _ = child.swapRemove(ENV_INSTALLER_FILE);
    }
    return child;
}

pub fn buildLaunchArgv(ctx: *const Ctx, script: []const u8) ![][]const u8 {
    const argv = try ctx.alloc.alloc([]const u8, 2);
    argv[0] = "python3";
    argv[1] = script;
    return argv;
}

pub const SpawnHook = *const fn (context: ?*anyopaque, argv: []const []const u8, env: *const std.process.Environ.Map) anyerror!void;
pub var spawn_hook: ?SpawnHook = null;
pub var spawn_hook_ctx: ?*anyopaque = null;

/// Detach a long-running GUI/application: setsid -f forks a new session and
/// the setsid parent is reaped immediately; the child is not waited on.
fn spawnDetached(ctx: *const Ctx, argv: []const []const u8, env: *const std.process.Environ.Map) !void {
    if (spawn_hook) |hook| return hook(spawn_hook_ctx, argv, env);

    var full: std.ArrayList([]const u8) = .empty;
    defer full.deinit(ctx.alloc);
    try full.ensureTotalCapacity(ctx.alloc, argv.len + 3);
    try full.appendSlice(ctx.alloc, &.{ "setsid", "-f", "--" });
    try full.appendSlice(ctx.alloc, argv);
    const opts: std.process.SpawnOptions = .{
        .argv = full.items,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .environ_map = env,
    };
    var child = try std.process.spawn(ctx.io, opts);
    _ = child.wait(ctx.io) catch {};
}

pub const LaunchOptions = struct {
    installer_file: ?[]const u8 = null,
    script: ?[]const u8 = null,
    env: ?*const std.process.Environ.Map = null,
};

/// Start the installer against one prefix. Not waited on.
pub fn launch(ctx: *const Ctx, install_dir: []const u8, opts: LaunchOptions) !void {
    const script = try checkInstaller(ctx, opts.script);
    var env = try buildLaunchEnv(ctx, opts.env, install_dir, opts.installer_file);
    defer env.deinit();
    const argv = try buildLaunchArgv(ctx, script);
    try spawnDetached(ctx, argv, &env);
}

pub const AffinityLaunch = struct {
    argv: [][]const u8,
    env: std.process.Environ.Map,
};

fn stripLinkSuffix(build: []const u8) []const u8 {
    const suffix = " (link)";
    if (std.mem.endsWith(u8, build, suffix)) return build[0 .. build.len - suffix.len];
    return build;
}

/// Build the argv and environment for starting Affinity in a prefix, without
/// spawning it. Caller owns `env` and must deinit it.
pub fn buildAffinityLaunch(ctx: *const Ctx, prefix_in: []const u8, wine_build: ?[]const u8) !AffinityLaunch {
    const alloc = ctx.alloc;
    const prefix = try ctx.expandHome(prefix_in);
    const app = try ctx.join(&.{ prefix, probe.AFFINITY_SUBDIR });

    var exe = try ctx.join(&.{ app, "AffinityHook.exe" });
    if (!ctx.fileExists(exe)) {
        exe = try ctx.join(&.{ app, "Affinity.exe" });
        if (!ctx.fileExists(exe)) return error.NoAffinity;
    }

    var build_opt: ?[]const u8 = null;
    if (wine_build) |wb| {
        if (wb.len > 0) build_opt = wb;
    }
    if (build_opt == null) build_opt = probe.activeWine(ctx, prefix);
    const build_raw = build_opt orelse return error.NoWineBuild;
    const build = stripLinkSuffix(build_raw);

    var wine = try ctx.join(&.{ prefix, build, "bin/wine" });
    if (!ctx.fileExists(wine)) {
        wine = try ctx.join(&.{ prefix, "ElementalWarriorWine", "bin/wine" });
        if (!ctx.fileExists(wine)) return error.NoWineBinary;
    }

    var env = std.process.Environ.Map.init(alloc);
    errdefer env.deinit();
    try env.putPosixBlock(.{ .slice = ctx.environ });
    const overrides = try commands.launchEnv(alloc, ctx, prefix, build, null, null);
    for (overrides) |v| try env.put(v.name, v.value);

    const argv = try alloc.alloc([]const u8, 2);
    argv[0] = wine;
    argv[1] = exe;
    return .{ .argv = argv, .env = env };
}

pub fn launchAffinityWith(ctx: *const Ctx, prefix: []const u8, wine_build: ?[]const u8) !void {
    var plan = try buildAffinityLaunch(ctx, prefix, wine_build);
    defer plan.env.deinit();
    try spawnDetached(ctx, plan.argv, &plan.env);
}

/// Start Affinity in a prefix through AffinityHook.exe when present, else
/// Affinity.exe, using the prefix's own Wine build.
pub fn launchAffinity(ctx: *const Ctx, prefix: []const u8) !void {
    return launchAffinityWith(ctx, prefix, null);
}

// ------------------------------------------------------------------- git ---

const GitResult = struct {
    ok: bool = false,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
};

fn readPipe(alloc: std.mem.Allocator, io: std.Io, file: std.Io.File, max: usize) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (out.items.len < max) {
        const n = file.readStreaming(io, &.{&buf}) catch break;
        if (n == 0) break;
        const want = @min(n, max - out.items.len);
        out.appendSlice(alloc, buf[0..want]) catch break;
    }
    return out.items;
}

pub fn captureGit(ctx: *const Ctx, repo: ?[]const u8, args: []const []const u8, capture_stderr: bool) !GitResult {
    const alloc = ctx.alloc;
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.append(alloc, "git");
    if (repo) |r| {
        try argv.append(alloc, "-C");
        try argv.append(alloc, r);
    }
    try argv.appendSlice(alloc, args);

    const err_io: std.process.SpawnOptions.StdIo = if (capture_stderr) .pipe else .ignore;
    const opts: std.process.SpawnOptions = .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = err_io,
        .pgid = 0,
    };
    var child = std.process.spawn(ctx.io, opts) catch return .{ .ok = false };
    var out: std.ArrayList(u8) = .empty;
    var err_out: std.ArrayList(u8) = .empty;
    const out_file = child.stdout;
    const err_file = child.stderr;
    var open_out = out_file != null;
    var open_err = err_file != null;
    const max_out: usize = 16 * 1024 * 1024;
    const max_err: usize = 4 * 1024 * 1024;
    const start = std.Io.Clock.Timestamp.now(ctx.io, .awake);
    var timed_out = false;
    var buf: [4096]u8 = undefined;
    while (open_out or open_err) {
        const elapsed = start.durationTo(std.Io.Clock.Timestamp.now(ctx.io, .awake)).raw.nanoseconds;
        if (elapsed >= 30 * std.time.ns_per_s) {
            timed_out = true;
            if (child.id) |id| {
                const pid: std.posix.pid_t = @intCast(id);
                if (pid > 0) std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
            }
            child.kill(ctx.io);
            break;
        }
        var fds: [2]std.posix.pollfd = undefined;
        var nfds: usize = 0;
        var out_idx: ?usize = null;
        var err_idx: ?usize = null;
        if (open_out) {
            if (out_file) |f| {
                out_idx = nfds;
                fds[nfds] = .{ .fd = f.handle, .events = std.posix.POLL.IN, .revents = 0 };
                nfds += 1;
            } else open_out = false;
        }
        if (open_err) {
            if (err_file) |f| {
                err_idx = nfds;
                fds[nfds] = .{ .fd = f.handle, .events = std.posix.POLL.IN, .revents = 0 };
                nfds += 1;
            } else open_err = false;
        }
        if (nfds == 0) break;
        const n = std.posix.poll(fds[0..nfds], 100) catch 0;
        if (n == 0) continue;
        if (out_idx) |oi| {
            if (fds[oi].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) != 0) {
                const got = std.posix.read(fds[oi].fd, &buf) catch 0;
                if (got == 0) open_out = false else if (out.items.len < max_out) {
                    const want = @min(got, max_out - out.items.len);
                    out.appendSlice(alloc, buf[0..want]) catch {};
                }
            }
        }
        if (err_idx) |ei| {
            if (fds[ei].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) != 0) {
                const got = std.posix.read(fds[ei].fd, &buf) catch 0;
                if (got == 0) open_err = false else if (err_out.items.len < max_err) {
                    const want = @min(got, max_err - err_out.items.len);
                    err_out.appendSlice(alloc, buf[0..want]) catch {};
                }
            }
        }
    }
    if (timed_out) return .{ .ok = false, .stdout = out.items, .stderr = err_out.items };
    const term = child.wait(ctx.io) catch return .{ .ok = false, .stdout = out.items, .stderr = err_out.items };
    const ok = switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
    return .{ .ok = ok, .stdout = out.items, .stderr = err_out.items };
}
fn trimOutput(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n\x0b\x0c");
}

/// `_git(repo, *args)`: trimmed stdout on exit 0, otherwise "".
fn gitIn(ctx: *const Ctx, repo: []const u8, args: []const []const u8) ![]const u8 {
    const res = try captureGit(ctx, repo, args, false);
    if (!res.ok) return "";
    return trimOutput(res.stdout);
}

fn resolvePath(ctx: *const Ctx, p: []const u8) ![]const u8 {
    const expanded = try ctx.expandHome(p);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.Io.Dir.cwd().realPathFile(ctx.io, expanded, &buf)) |n| {
        return ctx.alloc.dupe(u8, buf[0..n]);
    } else |_| {}
    if (std.fs.path.isAbsolute(expanded)) return std.fs.path.resolve(ctx.alloc, &.{expanded});
    const cwd = try currentDir(ctx);
    return std.fs.path.resolve(ctx.alloc, &.{ cwd, expanded });
}

fn samePath(ctx: *const Ctx, a: []const u8, b: []const u8) !bool {
    const ra = try resolvePath(ctx, a);
    const rb = try resolvePath(ctx, b);
    return std.mem.eql(u8, ra, rb);
}

pub const Info = struct {
    found: bool = false,
    @"error": ?[]const u8 = null,
    script: []const u8 = "",
    repo: ?[]const u8 = null,
    branch: []const u8 = "",
    commit: []const u8 = "",
    dirty: bool = false,
    supports_install_dir: bool = false,
    on_preferred_branch: bool = false,
    managed: bool = false,
    vendored: bool = false,
    /// Context values captured at describe() time so summary(info) is pure.
    preferred_branch: []const u8 = DEFAULT_BRANCH,
    source: ?[]const u8 = null,
};

/// Which installer is in use, from where, and whether it is the right one.
pub fn describe(ctx: *const Ctx, script_opt: ?[]const u8) !Info {
    const alloc = ctx.alloc;
    const script_raw = if (script_opt) |s| s else blk: {
        break :blk findInstaller(ctx) catch |err| switch (err) {
            error.InstallerNotFound => return .{
                .found = false,
                .@"error" = try missingMessage(alloc),
            },
            else => return err,
        };
    };
    const script = try alloc.dupe(u8, script_raw);

    const script_dir = std.fs.path.dirname(script) orelse ".";
    const repo_out = try gitIn(ctx, script_dir, &.{ "rev-parse", "--show-toplevel" });
    const repo_path: ?[]const u8 = if (repo_out.len > 0) repo_out else null;
    var branch: []const u8 = "";
    var commit: []const u8 = "";
    var dirty = false;
    if (repo_path) |rp| {
        branch = try gitIn(ctx, rp, &.{ "rev-parse", "--abbrev-ref", "HEAD" });
        commit = try gitIn(ctx, rp, &.{ "rev-parse", "--short", "HEAD" });
        const status = try gitIn(ctx, rp, &.{ "status", "--porcelain" });
        dirty = status.len > 0;
    }

    const vendored = try samePath(ctx, script, try vendoredInstaller(ctx));
    const managed = if (repo_path) |rp| try samePath(ctx, rp, try managedCheckout(ctx)) else false;
    const pref_branch = preferredBranch(ctx);
    const source: ?[]const u8 = if (ctx.getenv("AFFINITY_MANAGER_SOURCE")) |s| try alloc.dupe(u8, s) else null;
    return .{
        .found = true,
        .script = script,
        .repo = repo_path,
        .branch = branch,
        .commit = commit,
        .dirty = dirty,
        .supports_install_dir = supportsInstallDir(ctx, script),
        .on_preferred_branch = std.mem.eql(u8, branch, pref_branch),
        .managed = managed,
        .vendored = vendored,
        .preferred_branch = pref_branch,
        .source = source,
    };
}

/// One line for the status bar, saying the thing that matters most.
pub fn summary(alloc: std.mem.Allocator, info: Info) ![]const u8 {
    if (!info.found) {
        return alloc.dupe(u8, info.@"error" orelse "No installer found.");
    }
    if (!info.supports_install_dir) {
        if (info.branch.len > 0) {
            return std.fmt.allocPrint(alloc, "{s} cannot be pointed at a prefix (branch {s}) — it would install into ~/.AffinityLinux.", .{ info.script, info.branch });
        }
        return std.fmt.allocPrint(alloc, "{s} cannot be pointed at a prefix — it would install into ~/.AffinityLinux.", .{info.script});
    }

    var bits: std.ArrayList(u8) = .empty;
    if (info.branch.len > 0) {
        try bits.appendSlice(alloc, "branch ");
        try bits.appendSlice(alloc, info.branch);
    }
    if (info.commit.len > 0) {
        if (bits.items.len > 0) try bits.appendSlice(alloc, ", ");
        try bits.appendSlice(alloc, info.commit);
        if (info.dirty) try bits.appendSlice(alloc, "+changes");
    }

    var detail: []const u8 = bits.items;
    if (info.vendored) {
        var vend: std.ArrayList(u8) = .empty;
        try vend.appendSlice(alloc, "shipped with this manager");
        if (bits.items.len > 0) {
            try vend.appendSlice(alloc, ", ");
            try vend.appendSlice(alloc, bits.items);
        } else if (info.source) |source| {
            if (source.len > 0) {
                try vend.appendSlice(alloc, ", downloaded: ");
                try vend.appendSlice(alloc, source);
            }
        }
        detail = vend.items;
    }

    const warning: []const u8 = if (info.branch.len > 0 and !info.on_preferred_branch and !info.vendored)
        try std.fmt.allocPrint(alloc, "  (expected {s})", .{info.preferred_branch})
    else
        "";

    if (detail.len > 0) {
        return std.fmt.allocPrint(alloc, "Installer: {s}  [{s}]{s}", .{ info.script, detail, warning });
    }
    return std.fmt.allocPrint(alloc, "Installer: {s}{s}", .{ info.script, warning });
}

/// summary() with `None` meaning "describe the default installer now", and
/// context environment consulted for the fields Python reads as module globals.
pub fn summaryCtx(ctx: *const Ctx, info_opt: ?Info) ![]const u8 {
    var info = if (info_opt) |given| given else try describe(ctx, null);
    if (info.found) {
        if (info.preferred_branch.len == 0 or std.mem.eql(u8, info.preferred_branch, DEFAULT_BRANCH)) {
            info.preferred_branch = preferredBranch(ctx);
        }
        if (info.source == null) {
            if (ctx.getenv("AFFINITY_MANAGER_SOURCE")) |s| info.source = try ctx.alloc.dupe(u8, s);
        }
    }
    return summary(ctx.alloc, info);
}

// ----------------------------------------------------------- managed fetch --

pub const FetchReport = struct {
    ok: bool = false,
    lines: []const []const u8 = &.{},
    script: ?[]const u8 = null,
};

fn lastLine(trimmed: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, trimmed, '\n')) |at| return trimmed[at + 1 ..];
    return trimmed;
}

fn appendGitStep(
    ctx: *const Ctx,
    repo: []const u8,
    args: []const []const u8,
    lines: *std.ArrayList([]const u8),
) !void {
    const alloc = ctx.alloc;
    const out = try gitIn(ctx, repo, args);
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(alloc, "  git");
    for (args) |a| {
        try line.append(alloc, ' ');
        try line.appendSlice(alloc, a);
    }
    if (out.len > 0) {
        const first = if (std.mem.indexOfScalar(u8, out, '\n')) |nl| out[0..nl] else out;
        try line.appendSlice(alloc, ": ");
        try line.appendSlice(alloc, first);
    }
    try lines.append(alloc, line.items);
}

/// Clone or update the manager's own checkout of the installer. Returns the
/// progress/status lines the Python generator yields. Best-effort; network
/// failures become a failed FetchReport line rather than an error.
pub fn fetchManagedCheckout(ctx: *const Ctx, remote_opt: ?[]const u8, branch_opt: ?[]const u8) !FetchReport {
    const alloc = ctx.alloc;
    var lines: std.ArrayList([]const u8) = .empty;
    const target = try managedCheckout(ctx);
    const remote = if (remote_opt) |r| if (r.len > 0) r else try preferredRemote(alloc, ctx) else try preferredRemote(alloc, ctx);
    const branch = if (branch_opt) |b| if (b.len > 0) b else preferredBranch(ctx) else preferredBranch(ctx);

    const git_dir = try ctx.join(&.{ target, ".git" });
    if (ctx.dirExists(git_dir)) {
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "Updating {s}", .{target}));
        try appendGitStep(ctx, target, &.{ "fetch", "origin", branch }, &lines);
        try appendGitStep(ctx, target, &.{ "checkout", branch }, &lines);
        const reset_ref = try std.fmt.allocPrint(alloc, "origin/{s}", .{branch});
        try appendGitStep(ctx, target, &.{ "reset", "--hard", reset_ref }, &lines);
    } else {
        if (std.fs.path.dirname(target)) |parent| try ctx.makeDir(parent);
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "Cloning {s} ({s}) into {s}", .{ remote, branch, target }));
        const clone_args = [_][]const u8{ "clone", "--quiet", "--branch", branch, remote, target };
        const res = try captureGit(ctx, null, &clone_args, true);
        if (!res.ok) {
            const err_trim = trimOutput(res.stderr);
            const msg = if (err_trim.len > 0) lastLine(err_trim) else "git clone failed";
            try lines.append(alloc, try std.fmt.allocPrint(alloc, "  failed: {s}", .{msg}));
            return .{ .ok = false, .lines = try lines.toOwnedSlice(alloc), .script = null };
        }
    }

    const script = try ctx.join(&.{ target, "AffinityScripts", SCRIPT_NAME });
    if (ctx.fileExists(script) and supportsInstallDir(ctx, script)) {
        try settings.setString(ctx, "installer_script", script);
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "  ready: {s}", .{script}));
        return .{ .ok = true, .lines = try lines.toOwnedSlice(alloc), .script = script };
    }
    try lines.append(alloc, "  that checkout has no installer that can be pointed at a prefix");
    return .{ .ok = false, .lines = try lines.toOwnedSlice(alloc), .script = null };
}

// Python-parity aliases.
pub fn vendored_installer(ctx: *const Ctx) ![]const u8 {
    return vendoredInstaller(ctx);
}
pub fn managed_checkout(ctx: *const Ctx) ![]const u8 {
    return managedCheckout(ctx);
}
pub fn candidate_paths(ctx: *const Ctx) ![][]const u8 {
    return candidatePaths(ctx);
}
pub fn find_installer(ctx: *const Ctx) ![]const u8 {
    return findInstaller(ctx);
}
pub fn supports_install_dir(ctx: *const Ctx, script: []const u8) bool {
    return supportsInstallDir(ctx, script);
}
pub fn check_installer(ctx: *const Ctx, script: ?[]const u8) ![]const u8 {
    return checkInstaller(ctx, script);
}
pub fn launch_affinity(ctx: *const Ctx, prefix: []const u8, wine_build: ?[]const u8) !void {
    return launchAffinityWith(ctx, prefix, wine_build);
}
pub fn fetch_managed_checkout(ctx: *const Ctx, remote: ?[]const u8, branch: ?[]const u8) !FetchReport {
    return fetchManagedCheckout(ctx, remote, branch);
}

