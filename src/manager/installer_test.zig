//! Tests split out from src/manager/installer.zig.

const std = @import("std");
const testing = std.testing;
const mod = @import("installer.zig");

const ctx_mod = @import("ctx.zig");
const registry = @import("registry.zig");
const settings = @import("settings.zig");
const probe = @import("probe.zig");
const commands = @import("commands.zig");
const ENV_SCRIPT = mod.ENV_SCRIPT;
const ENV_INSTALL_DIR = mod.ENV_INSTALL_DIR;
const ENV_INSTALLER_FILE = mod.ENV_INSTALLER_FILE;
const SCRIPT_NAME = mod.SCRIPT_NAME;
const DEFAULT_REMOTE = mod.DEFAULT_REMOTE;
const DEFAULT_BRANCH = mod.DEFAULT_BRANCH;
const Error = mod.Error;
const preferredRemote = mod.preferredRemote;
const preferredBranch = mod.preferredBranch;
const managedCheckout = mod.managedCheckout;
const vendoredInstaller = mod.vendoredInstaller;
const candidatePaths = mod.candidatePaths;
const missingMessage = mod.missingMessage;
const tooOldMessage = mod.tooOldMessage;
const findInstaller = mod.findInstaller;
const supportsInstallDir = mod.supportsInstallDir;
const checkInstaller = mod.checkInstaller;
const buildLaunchEnv = mod.buildLaunchEnv;
const buildLaunchArgv = mod.buildLaunchArgv;
const SpawnHook = mod.SpawnHook;
const LaunchOptions = mod.LaunchOptions;
const launch = mod.launch;
const AffinityLaunch = mod.AffinityLaunch;
const buildAffinityLaunch = mod.buildAffinityLaunch;
const launchAffinityWith = mod.launchAffinityWith;
const launchAffinity = mod.launchAffinity;
const Info = mod.Info;
const describe = mod.describe;
const summary = mod.summary;
const summaryCtx = mod.summaryCtx;
const FetchReport = mod.FetchReport;
const captureGit = mod.captureGit;
const fetchManagedCheckout = mod.fetchManagedCheckout;
const vendored_installer = mod.vendored_installer;
const managed_checkout = mod.managed_checkout;
const candidate_paths = mod.candidate_paths;
const find_installer = mod.find_installer;
const supports_install_dir = mod.supports_install_dir;
const check_installer = mod.check_installer;
const launch_affinity = mod.launch_affinity;
const fetch_managed_checkout = mod.fetch_managed_checkout;
const Ctx = ctx_mod.Ctx;

fn initTestRepo(ctx: *const Ctx, repo: []const u8) !bool {
    try ctx.makeDir(repo);
    const init_args = [_][]const u8{ "init", "-q", repo };
    if (!(try captureGit(ctx, null, &init_args, true)).ok) return false;
    const head_args = [_][]const u8{ "-C", repo, "symbolic-ref", "HEAD", "refs/heads/main" };
    _ = try captureGit(ctx, null, &head_args, true);
    const email_args = [_][]const u8{ "-C", repo, "config", "user.email", "test@example.invalid" };
    _ = try captureGit(ctx, null, &email_args, true);
    const name_args = [_][]const u8{ "-C", repo, "config", "user.name", "Test" };
    _ = try captureGit(ctx, null, &name_args, true);
    return true;
}

fn commitTestRepo(ctx: *const Ctx, repo: []const u8) !bool {
    const add_args = [_][]const u8{ "-C", repo, "add", "." };
    if (!(try captureGit(ctx, null, &add_args, true)).ok) return false;
    const commit_args = [_][]const u8{ "-C", repo, "commit", "-q", "-m", "init" };
    return (try captureGit(ctx, null, &commit_args, true)).ok;
}

const Base = struct {
    root: []const u8,
    home: []const u8,
    base: []const u8,
};

fn makeBase(arena: *std.heap.ArenaAllocator) !Base {
    const alloc = arena.allocator();
    const io = std.testing.io;
    const stamp = std.Io.Timestamp.now(io, .awake);
    const token: i64 = @intCast(@mod(stamp.nanoseconds, 1_000_000_000_000));
    const root = try std.fmt.allocPrint(alloc, "/tmp/aol-installer-test-{d}-{d}", .{ std.os.linux.getpid(), token });
    const home = try std.fs.path.join(alloc, &.{ root, "home" });
    const base = try std.fs.path.join(alloc, &.{ root, "meta" });
    const ctx = Ctx{ .alloc = alloc, .io = io, .home = home, .environ = &.{} };
    try ctx.makeDir(home);
    try ctx.makeDir(base);
    return .{ .root = root, .home = home, .base = base };
}

fn makeCtx(arena: *std.heap.ArenaAllocator, base: Base, extra_env: []const []const u8) !Ctx {
    const alloc = arena.allocator();
    var env_list: std.ArrayList([*:0]const u8) = .empty;
    try env_list.append(alloc, (try std.fmt.allocPrintSentinel(alloc, "AFFINITY_MANAGER_HOME={s}", .{base.base}, 0)).ptr);
    try env_list.append(alloc, (try std.fmt.allocPrintSentinel(alloc, "USER=aol-installer-test", .{}, 0)).ptr);
    for (extra_env) |e| {
        const z = try alloc.dupeSentinel(u8, e, 0);
        try env_list.append(alloc, z.ptr);
    }
    return .{ .alloc = alloc, .io = std.testing.io, .home = base.home, .environ = try env_list.toOwnedSlice(alloc) };
}

fn writeScript(ctx: *const Ctx, name: []const u8, body: []const u8) ![]const u8 {
    const p = try ctx.join(&.{ ctx.home, name });
    try ctx.writeFile(p, body, null);
    return p;
}

const TestCapture = struct {
    called: bool = false,
    argv: [][]const u8 = &.{},
    env_install_dir: ?[]const u8 = null,
    env_installer_file: ?[]const u8 = null,
    env_wineprefix: ?[]const u8 = null,
};

var test_capture: TestCapture = .{};
var test_capture_alloc: ?std.mem.Allocator = null;

fn testSpawnHook(_: ?*anyopaque, argv: []const []const u8, env: *const std.process.Environ.Map) anyerror!void {
    const a = test_capture_alloc.?;
    test_capture.called = true;
    const copied = try a.alloc([]const u8, argv.len);
    for (argv, 0..) |arg, i| copied[i] = try a.dupe(u8, arg);
    test_capture.argv = copied;
    test_capture.env_install_dir = if (env.get(ENV_INSTALL_DIR)) |v| try a.dupe(u8, v) else null;
    test_capture.env_installer_file = if (env.get(ENV_INSTALLER_FILE)) |v| try a.dupe(u8, v) else null;
    test_capture.env_wineprefix = if (env.get("WINEPREFIX")) |v| try a.dupe(u8, v) else null;
}

test "installer: refuses scripts without AFFINITY_INSTALL_DIR, accepts ones with it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try makeBase(&arena);
    const ctx = try makeCtx(&arena, base, &.{});
    defer _ = ctx.removeTree(base.root);

    const old = try writeScript(&ctx, "old.py", "print('old installer')\n");
    try std.testing.expect(!supportsInstallDir(&ctx, old));
    try std.testing.expectError(error.InstallerTooOld, checkInstaller(&ctx, old));

    const good = try writeScript(&ctx, "good.py", "X = 'AFFINITY_INSTALL_DIR'\n");
    try std.testing.expect(supportsInstallDir(&ctx, good));
    try std.testing.expectEqualStrings(good, try checkInstaller(&ctx, good));
    try std.testing.expectEqualStrings(good, try check_installer(&ctx, good));

    const missing_msg = try missingMessage(a);
    try std.testing.expect(std.mem.indexOf(u8, missing_msg, SCRIPT_NAME) != null);
    try std.testing.expect(std.mem.indexOf(u8, missing_msg, ENV_SCRIPT) != null);
    const old_msg = try tooOldMessage(a, old);
    try std.testing.expect(std.mem.indexOf(u8, old_msg, ENV_INSTALL_DIR) != null);
}

test "installer: describe reports unusable scripts plainly; summary formats vendored/branch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try makeBase(&arena);
    const ctx = try makeCtx(&arena, base, &.{});
    defer _ = ctx.removeTree(base.root);

    const old = try writeScript(&ctx, "old.py", "print('old installer')\n");
    const info = try describe(&ctx, old);
    try std.testing.expect(info.found);
    try std.testing.expect(!info.supports_install_dir);
    try std.testing.expectEqualStrings(old, info.script);
    try std.testing.expect(std.mem.indexOf(u8, try summary(a, info), "cannot be pointed at a prefix") != null);

    var vend = Info{
        .found = true,
        .script = "/x/AffinityScripts/AffinityLinuxInstaller.py",
        .branch = "some-feature",
        .commit = "abc1234",
        .dirty = false,
        .supports_install_dir = true,
        .on_preferred_branch = false,
        .vendored = true,
    };
    const vend_line = try summary(a, vend);
    try std.testing.expect(std.mem.indexOf(u8, vend_line, DEFAULT_BRANCH) == null);
    try std.testing.expect(std.mem.indexOf(u8, vend_line, "shipped with this manager") != null);
    try std.testing.expect(std.mem.indexOf(u8, vend_line, "branch some-feature") != null);
    try std.testing.expect(std.mem.indexOf(u8, vend_line, "abc1234") != null);

    vend.vendored = false;
    vend.dirty = true;
    const branch_line = try summary(a, vend);
    try std.testing.expect(std.mem.indexOf(u8, branch_line, DEFAULT_BRANCH) != null);
    try std.testing.expect(std.mem.indexOf(u8, branch_line, "abc1234+changes") != null);

    // Downloaded source only fills detail when there is no git detail.
    const dl = Info{
        .found = true,
        .script = "/x/AffinityLinuxInstaller.py",
        .supports_install_dir = true,
        .vendored = true,
        .source = "zip-123",
    };
    const dl_line = try summary(a, dl);
    try std.testing.expect(std.mem.indexOf(u8, dl_line, "shipped with this manager, downloaded: zip-123") != null);

    const missing = try summary(a, Info{ .found = false, .@"error" = "nowhere" });
    try std.testing.expectEqualStrings("nowhere", missing);
}

test "installer: configured setting wins over discovery; env wins over setting; vendored outranks managed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try makeBase(&arena);
    const ctx = try makeCtx(&arena, base, &.{});
    defer _ = ctx.removeTree(base.root);

    const script = try writeScript(&ctx, "configured.py", "X = 'AFFINITY_INSTALL_DIR'\n");
    const paths = try candidatePaths(&ctx);
    const vendored_path = try vendoredInstaller(&ctx);
    const vendored_pos = blk: {
        for (paths, 0..) |p, i| if (std.mem.eql(u8, p, vendored_path)) break :blk i;
        unreachable;
    };
    const managed_path = try ctx.join(&.{ try managedCheckout(&ctx), "AffinityScripts", SCRIPT_NAME });
    const managed_pos = blk: {
        for (paths, 0..) |p, i| if (std.mem.eql(u8, p, managed_path)) break :blk i;
        unreachable;
    };
    try std.testing.expect(vendored_pos < managed_pos);

    try settings.setString(&ctx, "installer_script", script);
    try std.testing.expectEqualStrings(script, try findInstaller(&ctx));

    const other = try writeScript(&ctx, "other.py", "X = 'AFFINITY_INSTALL_DIR'\n");
    const env_line = try std.fmt.allocPrint(a, "{s}={s}", .{ ENV_SCRIPT, other });
    const ctx2 = try makeCtx(&arena, base, &.{env_line});
    try std.testing.expectEqualStrings(other, try findInstaller(&ctx2));
}

test "installer: launch env carries prefix and pin, clears a stale pin; hook sees argv" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try makeBase(&arena);
    const ctx = try makeCtx(&arena, base, &.{});
    defer _ = ctx.removeTree(base.root);

    const script = try writeScript(&ctx, "good.py", "X = 'AFFINITY_INSTALL_DIR'\n");
    const pin = "/tmp/some/installer.exe";

    var env = try buildLaunchEnv(&ctx, null, "/prefixes/Test", pin);
    defer env.deinit();
    try std.testing.expectEqualStrings("/prefixes/Test", env.get(ENV_INSTALL_DIR).?);
    try std.testing.expectEqualStrings(pin, env.get(ENV_INSTALLER_FILE).?);
    // Host environment is inherited.
    try std.testing.expectEqualStrings(base.base, env.get("AFFINITY_MANAGER_HOME").?);

    // Stale pin in an explicit base env is removed; inherited host env too.
    var stale = std.process.Environ.Map.init(a);
    try stale.put(ENV_INSTALLER_FILE, "/left/over.exe");
    try stale.put("KEEP", "1");
    var env2 = try buildLaunchEnv(&ctx, &stale, "~/prefix", null);
    defer env2.deinit();
    try std.testing.expectEqualStrings(try ctx.join(&.{ base.home, "prefix" }), env2.get(ENV_INSTALL_DIR).?);
    try std.testing.expect(env2.get(ENV_INSTALLER_FILE) == null);
    try std.testing.expectEqualStrings("1", env2.get("KEEP").?);

    const stale_line = try std.fmt.allocPrint(a, "{s}=/left/over.exe", .{ENV_INSTALLER_FILE});
    const ctx_stale = try makeCtx(&arena, base, &.{stale_line});
    var env3 = try buildLaunchEnv(&ctx_stale, null, "/p", null);
    defer env3.deinit();
    try std.testing.expect(env3.get(ENV_INSTALLER_FILE) == null);
    try std.testing.expectEqualStrings("/p", env3.get(ENV_INSTALL_DIR).?);

    // Launch through the hook.
    test_capture = .{};
    test_capture_alloc = a;
    mod.spawn_hook = &testSpawnHook;
    defer mod.spawn_hook = null;
    try launch(&ctx, "/prefixes/Test", .{ .installer_file = pin, .script = script });
    try std.testing.expect(test_capture.called);
    try std.testing.expectEqual(@as(usize, 2), test_capture.argv.len);
    try std.testing.expectEqualStrings("python3", test_capture.argv[0]);
    try std.testing.expectEqualStrings(script, test_capture.argv[1]);
    try std.testing.expectEqualStrings("/prefixes/Test", test_capture.env_install_dir.?);
    try std.testing.expectEqualStrings(pin, test_capture.env_installer_file.?);

    // launch with no pin clears a stale one from the inherited env.
    test_capture = .{};
    const stale_map = blk: {
        var m = std.process.Environ.Map.init(a);
        try m.put(ENV_INSTALLER_FILE, "/stale.exe");
        break :blk m;
    };
    try launch(&ctx, "/prefixes/Test", .{ .script = script, .env = &stale_map });
    try std.testing.expect(test_capture.called);
    try std.testing.expect(test_capture.env_installer_file == null);
    try std.testing.expectEqualStrings("/prefixes/Test", test_capture.env_install_dir.?);
}

test "installer: launchAffinity prefers hook, strips (link), uses prefix wine and launch env" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try makeBase(&arena);
    const ctx = try makeCtx(&arena, base, &.{});
    defer _ = ctx.removeTree(base.root);

    const prefix = try ctx.join(&.{ base.root, "prefix" });
    try ctx.makeDir(try ctx.join(&.{ prefix, "drive_c" }));
    try ctx.makeDir(try ctx.join(&.{ prefix, "dosdevices" }));
    const app = try ctx.join(&.{ prefix, probe.AFFINITY_SUBDIR });
    try ctx.makeDir(app);
    const hook_exe = try ctx.join(&.{ app, "AffinityHook.exe" });
    const plain_exe = try ctx.join(&.{ app, "Affinity.exe" });
    try ctx.writeFile(hook_exe, "MZ", null);
    try ctx.writeFile(plain_exe, "MZ", null);
    const wine_bin = try ctx.join(&.{ prefix, "ElementalWarrior-wine-11.16", "bin", "wine" });
    try ctx.writeFile(wine_bin, "#!/bin/sh\n", null);
    const link = try ctx.join(&.{ prefix, "ElementalWarriorWine" });
    try std.Io.Dir.symLinkAbsolute(std.testing.io, try ctx.join(&.{ prefix, "ElementalWarrior-wine-11.16" }), link, .{ .is_directory = true });

    var plan = try buildAffinityLaunch(&ctx, prefix, null);
    defer plan.env.deinit();
    try std.testing.expectEqualStrings(wine_bin, plan.argv[0]);
    try std.testing.expectEqualStrings(hook_exe, plan.argv[1]);
    try std.testing.expectEqualStrings(prefix, plan.env.get("WINEPREFIX").?);
    try std.testing.expect(std.mem.indexOf(u8, plan.env.get("WINEDLLOVERRIDES").?, "opencl=d") != null);

    // Explicit wine build also strips the "(link)" label.
    const wine20 = try ctx.join(&.{ prefix, "ElementalWarrior-wine-11.20", "bin", "wine" });
    try ctx.writeFile(wine20, "#!/bin/sh\n", null);
    var plan20 = try buildAffinityLaunch(&ctx, prefix, "ElementalWarrior-wine-11.20 (link)");
    defer plan20.env.deinit();
    try std.testing.expectEqualStrings(wine20, plan20.argv[0]);
    try std.testing.expect(std.mem.indexOf(u8, plan20.env.get("WINEDLLOVERRIDES").?, "opencl=d") == null);

    // Without the hook, Affinity.exe is used.
    _ = ctx.removeFile(hook_exe);
    var fallback = try buildAffinityLaunch(&ctx, prefix, null);
    defer fallback.env.deinit();
    try std.testing.expectEqualStrings(plain_exe, fallback.argv[1]);

    // launchAffinity spawns the same plan.
    test_capture = .{};
    test_capture_alloc = a;
    mod.spawn_hook = &testSpawnHook;
    defer mod.spawn_hook = null;
    try launchAffinity(&ctx, prefix);
    try std.testing.expect(test_capture.called);
    try std.testing.expectEqualStrings(wine_bin, test_capture.argv[0]);
    try std.testing.expectEqualStrings(plain_exe, test_capture.argv[1]);
    try std.testing.expectEqualStrings(prefix, test_capture.env_wineprefix.?);
}

test "installer: describe reads git repo metadata and dirty state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try makeBase(&arena);
    const ctx = try makeCtx(&arena, base, &.{});
    defer _ = ctx.removeTree(base.root);

    const repo = try std.fs.path.join(a, &.{ base.root, "checkout" });
    if (!try initTestRepo(&ctx, repo)) return;
    const script = try ctx.join(&.{ repo, SCRIPT_NAME });
    try ctx.writeFile(script, "X = 'AFFINITY_INSTALL_DIR'\n", null);
    if (!try commitTestRepo(&ctx, repo)) return;

    const info = try describe(&ctx, script);
    try std.testing.expect(info.found);
    try std.testing.expect(info.supports_install_dir);
    try std.testing.expectEqualStrings(repo, info.repo.?);
    try std.testing.expectEqualStrings("main", info.branch);
    try std.testing.expect(info.commit.len > 0);
    try std.testing.expect(!info.dirty);
    try std.testing.expect(info.on_preferred_branch);
    try std.testing.expect(!info.managed);
    try std.testing.expect(!info.vendored);
    const clean_line = try summary(a, info);
    try std.testing.expect(std.mem.indexOf(u8, clean_line, "branch main") != null);
    try std.testing.expect(std.mem.indexOf(u8, clean_line, "expected main") == null);

    try ctx.writeFile(script, "X = 'AFFINITY_INSTALL_DIR'\n# changed\n", null);
    const dirty_info = try describe(&ctx, script);
    try std.testing.expect(dirty_info.dirty);
    try std.testing.expect(std.mem.indexOf(u8, try summary(a, dirty_info), "+changes") != null);
}

test "installer: fetchManagedCheckout clones/updates a local checkout and saves setting" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try makeBase(&arena);
    const ctx = try makeCtx(&arena, base, &.{});
    defer _ = ctx.removeTree(base.root);

    const source = try std.fs.path.join(a, &.{ base.root, "source" });
    if (!try initTestRepo(&ctx, source)) return;
    const source_scripts = try ctx.join(&.{ source, "AffinityScripts" });
    try ctx.makeDir(source_scripts);
    try ctx.writeFile(try ctx.join(&.{ source_scripts, SCRIPT_NAME }), "X = 'AFFINITY_INSTALL_DIR'\n", null);
    if (!try commitTestRepo(&ctx, source)) return;

    const report = try fetchManagedCheckout(&ctx, source, "main");
    try std.testing.expect(report.ok);
    const target_script = try ctx.join(&.{ try managedCheckout(&ctx), "AffinityScripts", SCRIPT_NAME });
    try std.testing.expectEqualStrings(target_script, report.script.?);
    try std.testing.expectEqualStrings(target_script, settings.getString(&ctx, "installer_script").?);
    try std.testing.expect(report.lines.len >= 2);

    const again = try fetchManagedCheckout(&ctx, source, "main");
    try std.testing.expect(again.ok);
    try std.testing.expect(std.mem.startsWith(u8, again.lines[0], "Updating "));
}
