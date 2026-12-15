//! Tests split out from src/manager/backups.zig.

const std = @import("std");
const testing = std.testing;
const mod = @import("backups.zig");

const ctx_mod = @import("ctx.zig");
const desktopentry = @import("desktopentry.zig");
const hoststate = @import("hoststate.zig");
const liveness = @import("liveness.zig");
const maintenance = @import("maintenance.zig");
const probe = @import("probe.zig");
const registry = @import("registry.zig");
const settings = @import("settings.zig");
const commands = @import("commands.zig");
const loc_mod = @import("backups/location.zig");
const mime_mod = @import("backups/mimeapps.zig");
const SETTING_DEFAULT_LOCATION = mod.SETTING_DEFAULT_LOCATION;
const SETTING_RECENT_LOCATIONS = mod.SETTING_RECENT_LOCATIONS;
const RECENT_KEEP = mod.RECENT_KEEP;
const ActivityFn = mod.ActivityFn;
const FsTypeFn = mod.FsTypeFn;
const DiskFn = mod.DiskFn;
const RefreshFn = mod.RefreshFn;
const stampNow = mod.stampNow;
const activity = mod.activity;
const requireQuiet = mod.requireQuiet;
const require_quiet = mod.require_quiet;
const _require_quiet = mod._require_quiet;
const physicalDiskForDevice = mod.physicalDiskForDevice;
const physicalDisk = mod.physicalDisk;
const physical_disk = mod.physical_disk;
const filesystemTypeFromMounts = mod.filesystemTypeFromMounts;
const filesystemType = mod.filesystemType;
const filesystem_type = mod.filesystem_type;
const Location = mod.Location;
const describeLocation = mod.describeLocation;
const describe_location = mod.describe_location;
const defaultLocation = mod.defaultLocation;
const default_location = mod.default_location;
const setDefaultLocation = mod.setDefaultLocation;
const set_default_location = mod.set_default_location;
const recentLocations = mod.recentLocations;
const recent_locations = mod.recent_locations;
const rememberLocation = mod.rememberLocation;
const _remember_location = mod._remember_location;
const candidateLocations = mod.candidateLocations;
const candidate_locations = mod.candidate_locations;
const Pattern = mod.Pattern;
const ProgressFn = mod.ProgressFn;
const MimeEntry = mod.MimeEntry;
const MimeSection = mod.MimeSection;
const MimeApps = mod.MimeApps;
const MimeappsFile = mod.MimeappsFile;
const Mimeapps = mod.Mimeapps;
const readMimeapps = mod.readMimeapps;
const _read_mimeapps = mod._read_mimeapps;
const writeMimeapps = mod.writeMimeapps;
const _write_mimeapps = mod._write_mimeapps;
const VERSION = mod.VERSION;
const MANIFEST = mod.MANIFEST;
const MARKER = mod.MARKER;
const PARTIAL = mod.PARTIAL;
const FORMAT = mod.FORMAT;
const STAMP = mod.STAMP;
const BackupError = mod.BackupError;
const NotABackup = mod.NotABackup;
const InUse = mod.InUse;
const HostFile = mod.HostFile;
const Backup = mod.Backup;
const safeLabel = mod.safeLabel;
const _safe_label = mod._safe_label;
const Measure = mod.Measure;
const measure = mod.measure;
const _measure = mod._measure;
const BackupPlan = mod.BackupPlan;
const PlanOptions = mod.PlanOptions;
const planBackup = mod.planBackup;
const plan_backup = mod.plan_backup;
const HostCapture = mod.HostCapture;
const _copy_home_file = mod._copy_home_file;
const _capture_host = mod._capture_host;
const CreateOptions = mod.CreateOptions;
const create = mod.create;
const read = mod.read;
const indexPath = mod.indexPath;
const _index_path = mod._index_path;
const _index = mod._index;
const _guess_name = mod._guess_name;
const indexList = mod.indexList;
const _index_write = mod._index_write;
const indexAdd = mod.indexAdd;
const indexDrop = mod.indexDrop;
const _index_add = mod._index_add;
const _index_drop = mod._index_drop;
const listing = mod.listing;
const verify = mod.verify;
const remove = mod.remove;
const RestorePlan = mod.RestorePlan;
const asideName = mod.asideName;
const aside_name = mod.aside_name;
const _current_host_files = mod._current_host_files;
const PlanRestoreOptions = mod.PlanRestoreOptions;
const planRestore = mod.planRestore;
const plan_restore = mod.plan_restore;
const RestoreOptions = mod.RestoreOptions;
const restore = mod.restore;
const restoreHost = mod.restoreHost;
const _restore_host = mod._restore_host;
const refreshDatabases = mod.refreshDatabases;
const _refresh_databases = mod._refresh_databases;
const Ctx = ctx_mod.Ctx;
const humanU64 = loc_mod.humanU64;
const homeDir = loc_mod.homeDir;
const underHome = loc_mod.underHome;
const relativeToHome = loc_mod.relativeToHome;
const fileGlobs = loc_mod.fileGlobs;
const globMatch = loc_mod.globMatch;
const globFiles = loc_mod.globFiles;
const launcherFiles = loc_mod.launcherFiles;
const mimeAppsEql = mime_mod.mimeAppsEql;

const TestEnv = struct {
    ctx: Ctx,
    root: []const u8,
    home: []const u8,
    prefix: []const u8,
    apps: []const u8,
    mime: []const u8,
    location: []const u8,
    base: []const u8,

    fn take(self: *const TestEnv, label: []const u8) !Backup {
        const plan = try planBackup(&self.ctx, "AffinityLinux", self.prefix, self.location, .{ .label = label });
        return create(&self.ctx, plan, .{});
    }
};

fn testActivityQuiet(_: *const Ctx, prefix: []const u8) anyerror!liveness.Activity {
    return .{ .prefix = prefix, .procs = &.{} };
}

fn testActivityRunning(ctx: *const Ctx, prefix: []const u8) anyerror!liveness.Activity {
    const procs = try ctx.alloc.alloc(liveness.Proc, 1);
    procs[0] = .{ .pid = 4242, .comm = "Affinity.exe", .started = 1e9, .group = liveness.AFFINITY };
    return .{ .prefix = prefix, .procs = procs };
}

fn testActivityLeftovers(ctx: *const Ctx, prefix: []const u8) anyerror!liveness.Activity {
    const procs = try ctx.alloc.alloc(liveness.Proc, 1);
    procs[0] = .{ .pid = 4343, .comm = "services.exe", .started = 1e9, .group = liveness.SERVICE };
    return .{ .prefix = prefix, .procs = procs };
}

fn fakeFsType(_: *const Ctx, _: []const u8) ?[]const u8 {
    return "ext4";
}

fn noopRefresh(_: *const Ctx) void {}

fn resetHooks() void {
    loc_mod.activity_fn = null;
    loc_mod.filesystem_type_fn = null;
    loc_mod.physical_disk_fn = null;
    loc_mod.refresh_databases_fn = null;
    loc_mod.stamp_override = null;
    loc_mod.mounts_path = "/proc/self/mounts";
    maintenance.launcher_dirs = &maintenance.LAUNCHER_DIRS;
}

fn makeWorld(arena: *std.heap.ArenaAllocator) !TestEnv {
    const alloc = arena.allocator();
    const io = std.testing.io;
    const ts = std.Io.Timestamp.now(io, .awake);
    const token: i64 = @intCast(@mod(ts.nanoseconds, 1_000_000_000_000));
    const root = try std.fmt.allocPrint(alloc, "/tmp/aol-backups-test-{d}-{d}", .{ std.os.linux.getpid(), token });
    const home = try std.fs.path.join(alloc, &.{ root, "home" });
    const data = try std.fs.path.join(alloc, &.{ home, ".local", "share" });
    const apps = try std.fs.path.join(alloc, &.{ data, "applications" });
    const mime = try std.fs.path.join(alloc, &.{ data, "mime", "packages" });
    const bin_dir = try std.fs.path.join(alloc, &.{ home, ".local", "bin" });
    const meta = try std.fs.path.join(alloc, &.{ root, "meta" });
    const base = try std.fs.path.join(alloc, &.{ root, "base" });
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(alloc, &.{ apps, "wine", "Programs" }));
    try std.Io.Dir.cwd().createDirPath(io, mime);
    try std.Io.Dir.cwd().createDirPath(io, bin_dir);
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(alloc, &.{ home, ".config" }));
    try std.Io.Dir.cwd().createDirPath(io, meta);
    try std.Io.Dir.cwd().createDirPath(io, base);

    const env = try alloc.alloc([*:0]const u8, 6);
    env[0] = (try std.fmt.allocPrintSentinel(alloc, "HOME={s}", .{home}, 0)).ptr;
    env[1] = (try std.fmt.allocPrintSentinel(alloc, "XDG_DATA_HOME={s}", .{data}, 0)).ptr;
    env[2] = (try std.fmt.allocPrintSentinel(alloc, "XDG_CONFIG_HOME={s}", .{try std.fs.path.join(alloc, &.{ home, ".config" })}, 0)).ptr;
    env[3] = (try std.fmt.allocPrintSentinel(alloc, "AFFINITY_MANAGER_HOME={s}", .{base}, 0)).ptr;
    env[4] = "USER=joshua";
    env[5] = "LOGNAME=joshua";
    const ctx = Ctx{ .alloc = alloc, .io = io, .home = home, .environ = env };

    const prefix = try std.fs.path.join(alloc, &.{ home, ".AffinityLinux" });
    try ctx.makeDir(try std.fs.path.join(alloc, &.{ prefix, "drive_c", "windows" }));
    try ctx.makeDir(try std.fs.path.join(alloc, &.{ prefix, "dosdevices" }));
    try std.Io.Dir.cwd().symLink(io, "../drive_c", try std.fs.path.join(alloc, &.{ prefix, "dosdevices", "c:" }), .{ .is_directory = true });
    try std.Io.Dir.cwd().symLink(io, "/mnt/work", try std.fs.path.join(alloc, &.{ prefix, "dosdevices", "w:" }), .{ .is_directory = true });
    try ctx.writeFile(try std.fs.path.join(alloc, &.{ prefix, "system.reg" }), "WINE REGISTRY v1\n", null);
    try ctx.writeFile(try std.fs.path.join(alloc, &.{ prefix, "drive_c", "windows", "notepad.exe" }), "MZxxxx", null);
    const build = try std.fs.path.join(alloc, &.{ prefix, "ElementalWarrior-wine-11.12", "bin" });
    try ctx.makeDir(build);
    try ctx.writeFile(try std.fs.path.join(alloc, &.{ build, "wine" }), "#!/bin/sh\n", 0o755);
    try std.Io.Dir.cwd().symLink(io, "ElementalWarrior-wine-11.12", try std.fs.path.join(alloc, &.{ prefix, "ElementalWarriorWine" }), .{ .is_directory = true });

    try ctx.writeFile(try std.fs.path.join(alloc, &.{ apps, "Affinity.desktop" }), try std.fmt.allocPrint(alloc, "Exec=env WINEPREFIX={s} wine\n", .{prefix}), null);
    try ctx.writeFile(try std.fs.path.join(alloc, &.{ apps, "wine-extension-afphoto.desktop" }), try std.fmt.allocPrint(alloc, "WINEPREFIX={s}\n", .{prefix}), null);
    try ctx.writeFile(try std.fs.path.join(alloc, &.{ apps, "wine", "Programs", "Affinity.desktop" }), "old wine entry\n", null);
    try ctx.writeFile(try std.fs.path.join(alloc, &.{ apps, "firefox.desktop" }), "not ours\n", null);
    try ctx.writeFile(try std.fs.path.join(alloc, &.{ mime, "x-wine-extension-afphoto.xml" }), "<old/>", null);
    try ctx.writeFile(try std.fs.path.join(alloc, &.{ bin_dir, "affinity-gpu" }), try std.fmt.allocPrint(alloc, "PFX=\"{s}\"\n", .{prefix}), null);
    try ctx.writeFile(try std.fs.path.join(alloc, &.{ home, ".config", "mimeapps.list" }),
        "[Default Applications]\napplication/afphoto=Affinity.desktop;\napplication/pdf=okular.desktop;\n[Added Associations]\napplication/x-wine-extension-afphoto=wine-extension-afphoto.desktop;\n", null);

    const location = try std.fs.path.join(alloc, &.{ root, "backups" });
    const dirs = try alloc.alloc([]const u8, 1);
    dirs[0] = bin_dir;
    maintenance.launcher_dirs = dirs;
    loc_mod.activity_fn = testActivityQuiet;
    loc_mod.filesystem_type_fn = fakeFsType;
    loc_mod.refresh_databases_fn = noopRefresh;
    return .{
        .ctx = ctx,
        .root = root,
        .home = home,
        .prefix = prefix,
        .apps = apps,
        .mime = mime,
        .location = location,
        .base = base,
    };
}

test "backups: location describes fstype, disk and filesystem limits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeWorld(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer resetHooks();
    const a = arena.allocator();

    // ext4, same disk
    loc_mod.filesystem_type_fn = fakeFsType;
    loc_mod.physical_disk_fn = struct {
        fn f(_: *const Ctx, _: []const u8) ?[]const u8 {
            return "nvme0n1";
        }
    }.f;
    var loc = try describeLocation(&env.ctx, env.location, env.prefix, "default");
    try std.testing.expect(loc.usable());
    try std.testing.expect(loc.same_disk.?);
    const text = try loc.describe(&env.ctx, a, 1);
    try std.testing.expect(std.mem.indexOf(u8, text, "same physical disk") != null);

    // different disk
    loc_mod.physical_disk_fn = struct {
        fn f(_: *const Ctx, path: []const u8) ?[]const u8 {
            if (std.mem.indexOf(u8, path, ".AffinityLinux") != null) return "sda";
            return "nvme0n1";
        }
    }.f;
    loc = try describeLocation(&env.ctx, env.location, env.prefix, "default");
    try std.testing.expect(!loc.same_disk.?);
    try std.testing.expect(std.mem.indexOf(u8, try loc.describe(&env.ctx, a, 1), "different disk") != null);
    loc_mod.physical_disk_fn = null;

    // filesystem types
    const cases = [_]struct { fs: []const u8, usable: bool }{
        .{ .fs = "exfat", .usable = false },
        .{ .fs = "vfat", .usable = false },
        .{ .fs = "tmpfs", .usable = false },
        .{ .fs = "ramfs", .usable = false },
        .{ .fs = "ntfs3", .usable = true },
        .{ .fs = "btrfs", .usable = true },
    };
    for (cases) |c| {
        loc_mod.filesystem_type_fn = makeFsTypeFn(c.fs);
        loc = try describeLocation(&env.ctx, env.location, env.prefix, "");
        try std.testing.expectEqual(c.usable, loc.usable());
        if (!c.usable) {
            try std.testing.expectError(error.BackupError, planBackup(&env.ctx, "AffinityLinux", env.prefix, env.location, .{ .include_host = false }));
        } else if (std.mem.eql(u8, c.fs, "ntfs3")) {
            try std.testing.expect(std.mem.indexOf(u8, try loc.describe(&env.ctx, a, 1), "may not survive") != null);
        }
    }
    loc_mod.filesystem_type_fn = fakeFsType;

    // unwritable location names the folder in the way
    const locked = try std.fs.path.join(a, &.{ env.root, "locked" });
    try env.ctx.makeDir(locked);
    try std.Io.Dir.cwd().setFilePermissions(env.ctx.io, locked, .fromMode(0o555), .{});
    defer std.Io.Dir.cwd().setFilePermissions(env.ctx.io, locked, .fromMode(0o755), .{}) catch {};
    const locked_loc = try describeLocation(&env.ctx, try std.fs.path.join(a, &.{ locked, "backups" }), env.prefix, "");
    try std.testing.expect(!locked_loc.usable());
    try std.testing.expectEqualStrings(locked, locked_loc.blocker.?);
    try std.testing.expect(std.mem.indexOf(u8, try locked_loc.describe(&env.ctx, a, 1), locked) != null);
}

var fs_test_current: []const u8 = "ext4";
fn dynamicFsType(_: *const Ctx, _: []const u8) ?[]const u8 {
    return fs_test_current;
}
fn makeFsTypeFn(fs: []const u8) FsTypeFn {
    fs_test_current = fs;
    return dynamicFsType;
}

test "backups: mounts decode octal escapes and match longest mount point" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeWorld(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer resetHooks();
    const a = arena.allocator();

    loc_mod.filesystem_type_fn = null;
    const drive = try std.fs.path.join(a, &.{ env.root, "Work Backup" });
    const sub = try std.fs.path.join(a, &.{ drive, "Work" });
    try env.ctx.makeDir(sub);
    const escaped = try std.mem.replaceOwned(u8, a, drive, " ", "\\040");
    const mounts_file = try std.fs.path.join(a, &.{ env.root, "mounts" });
    try env.ctx.writeFile(mounts_file, try std.fmt.allocPrint(a, "/dev/nvme0n1p3 / ext4 rw 0 0\n/dev/sda1 {s} exfat rw 0 0\n", .{escaped}), null);
    loc_mod.mounts_path = mounts_file;
    const target = try std.fs.path.join(a, &.{ sub, "Affinity backups" });
    try std.testing.expectEqualStrings("exfat", filesystemType(&env.ctx, target).?);
}

test "backups: create, read, verify, listing, host capture and mimeapps keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeWorld(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer resetHooks();

    const b = try env.take("");
    try std.testing.expectEqualStrings("ok", b.status);
    try std.testing.expect(b.files > 0 and b.bytes > 0);
    const copy = try std.fs.path.join(a, &.{ b.path, "prefix" });
    try std.testing.expectEqualStrings("MZxxxx", try env.ctx.readFile(try std.fs.path.join(a, &.{ copy, "drive_c", "windows", "notepad.exe" }), 1024));
    try std.testing.expectEqualStrings("../drive_c", try env.ctx.readLink(try std.fs.path.join(a, &.{ copy, "dosdevices", "c:" })));
    try std.testing.expectEqualStrings("/mnt/work", try env.ctx.readLink(try std.fs.path.join(a, &.{ copy, "dosdevices", "w:" })));
    try std.testing.expectEqualStrings("ElementalWarrior-wine-11.12", try env.ctx.readLink(try std.fs.path.join(a, &.{ copy, "ElementalWarriorWine" })));

    // host files captured and nothing else
    var captured = std.StringHashMap(void).init(a);
    for (b.host_files) |hf| try captured.put(hf.path, {});
    try std.testing.expect(captured.contains(".local/share/applications/Affinity.desktop"));
    try std.testing.expect(captured.contains(".local/share/applications/wine-extension-afphoto.desktop"));
    try std.testing.expect(captured.contains(".local/share/applications/wine/Programs/Affinity.desktop"));
    try std.testing.expect(captured.contains(".local/share/mime/packages/x-wine-extension-afphoto.xml"));
    try std.testing.expect(captured.contains(".local/bin/affinity-gpu"));
    try std.testing.expect(!captured.contains(".local/share/applications/firefox.desktop"));

    // only Affinity keys of mimeapps are recorded
    const sec = b.mimeapps.getSection(".config/mimeapps.list", "[Default Applications]").?;
    try std.testing.expectEqual(@as(usize, 1), sec.len);
    try std.testing.expectEqualStrings("application/afphoto", sec[0].key);
    try std.testing.expectEqualStrings("Affinity.desktop;", sec[0].value);
    var only_affinity = true;
    for (sec) |e| {
        if (std.mem.eql(u8, e.key, "application/pdf")) only_affinity = false;
    }
    try std.testing.expect(only_affinity);

    // verify clean, then notices damage
    try std.testing.expectEqual(@as(usize, 0), (try verify(&env.ctx, &b)).len);
    _ = env.ctx.removeFile(try std.fs.path.join(a, &.{ copy, "drive_c", "windows", "notepad.exe" }));
    try std.testing.expect((try verify(&env.ctx, &b)).len > 0);

    // listing finds it; index loss does not hide it
    try std.testing.expectEqual(@as(usize, 1), (try listing(&env.ctx, null)).len);
    _ = env.ctx.removeFile(try indexPath(&env.ctx));
    const found = try listing(&env.ctx, "AffinityLinux");
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings(b.path, found[0].path);

    // label cannot escape the location
    const escaped = try env.take("../../etc");
    try std.testing.expectEqualStrings(env.location, std.fs.path.dirname(escaped.path).?);

    // hyphenated prefix name keeps its date parse
    const plan = try planBackup(&env.ctx, "AffinityLinux-winetest", env.prefix, env.location, .{});
    const hb = try create(&env.ctx, plan, .{});
    try std.testing.expectEqualStrings("AffinityLinux-winetest", hb.prefix_name);
    const when = try hb.when(a);
    try std.testing.expect(when[0] >= '0' and when[0] <= '9');

    // hostile manifests report damaged, wrong types do not crash
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ hb.path, MANIFEST }), "[1, 2, 3]", null);
    try std.testing.expectEqualStrings("damaged", (try read(&env.ctx, hb.path)).status);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ hb.path, MANIFEST }), "{\"files\": \"lots\", \"prefix_name\": 7}", null);
    const again = try read(&env.ctx, hb.path);
    try std.testing.expectEqual(@as(usize, 0), again.files);
    try std.testing.expect(!std.mem.eql(u8, again.prefix_name, "7"));

    // only our own directories can be deleted
    const stranger = try std.fs.path.join(a, &.{ env.root, "someone-elses" });
    try env.ctx.makeDir(try std.fs.path.join(a, &.{ stranger, "prefix" }));
    const stranger_b = Backup{ .path = stranger };
    try std.testing.expectError(error.NotABackup, remove(&env.ctx, &stranger_b));
    try std.testing.expect(env.ctx.dirExists(stranger));
    loc_mod.stamp_override = "20260102-030405";
    const b_for_remove = try env.take("");
    loc_mod.stamp_override = null;
    _ = try remove(&env.ctx, &b_for_remove);
    try std.testing.expect(!env.ctx.exists(b_for_remove.path));

    // recent locations include the backup location
    const offered = try candidateLocations(&env.ctx, env.prefix);
    var has_loc = false;
    for (offered) |l| {
        if (std.mem.eql(u8, l.path, env.location)) has_loc = true;
    }
    try std.testing.expect(has_loc);

    // aside_name always produces a valid registry name
    const names = [_][]const u8{
        "AffinityLinux",
        "AffinityLinux 26-09-16 - Working Copy - 3.3 Test with a much longer name",
        "Weird (name) with [brackets]",
    };
    for (names) |nm| {
        const aside = try asideName(&env.ctx, nm, 1700000000);
        const validated = try registry.validateName(aside);
        try std.testing.expectEqualStrings(aside, validated);
        try std.testing.expect(std.mem.indexOf(u8, aside, "before restore") != null);
    }
}

test "backups: refusals -- inside prefix, running, leftovers, not enough space, overwrite, partial" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeWorld(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer resetHooks();

    try std.testing.expectError(error.BackupError, planBackup(&env.ctx, "AffinityLinux", env.prefix, try std.fs.path.join(a, &.{ env.prefix, "bk" }), .{}));

    // not enough space refused before anything is written
    try std.testing.expectError(error.NotEnoughSpace, planBackup(&env.ctx, "AffinityLinux", env.prefix, env.location, .{ .size = std.math.maxInt(u64) / 4 }));
    try std.testing.expect(!env.ctx.exists(env.location));

    const plan = try planBackup(&env.ctx, "AffinityLinux", env.prefix, env.location, .{});
    // running prefix refused
    loc_mod.activity_fn = testActivityRunning;
    try std.testing.expectError(error.InUse, create(&env.ctx, plan, .{}));
    try std.testing.expect(!env.ctx.exists(try plan.partial(a)));
    try std.testing.expect(!env.ctx.exists(plan.dest));

    // leftovers do not stop a backup
    loc_mod.activity_fn = testActivityLeftovers;
    const b = try create(&env.ctx, plan, .{});
    try std.testing.expectEqualStrings("ok", b.status);

    // overwrite refused when stamp collides with existing backup
    loc_mod.stamp_override = plan.stamp;
    try std.testing.expectError(error.BackupError, planBackup(&env.ctx, "AffinityLinux", env.prefix, env.location, .{}));
    loc_mod.stamp_override = null;

    // an interrupted backup is never listed as usable
    loc_mod.activity_fn = testActivityQuiet;
    const doomed_plan = try planBackup(&env.ctx, "AffinityLinux", env.prefix, env.location, .{ .label = "doomed" });
    _ = env.ctx.removeTree(env.prefix); // copy_tree will fail with CloneFailed
    try std.testing.expectError(error.CloneFailed, create(&env.ctx, doomed_plan, .{}));
    const listed = try listing(&env.ctx, null);
    var saw_partial = false;
    for (listed) |x| {
        if (std.mem.eql(u8, x.status, "partial")) {
            saw_partial = true;
            try std.testing.expectError(error.NotABackup, planRestore(&env.ctx, x, .{}));
        }
    }
    try std.testing.expect(saw_partial);
}

test "backups: restore round trip keeps original prefix, restores host files and only affinity keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeWorld(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer resetHooks();

    const b = try env.take("before");
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ env.prefix, "system.reg" }), "WINE REGISTRY v2 -- changed\n", null);

    // simulate install rewriting shared files
    const new_prefix = try std.fs.path.join(a, &.{ env.home, ".AffinityLinuxManager", "AffinityLinux_3.3" });
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ env.apps, "Affinity.desktop" }), try std.fmt.allocPrint(a, "Exec=env WINEPREFIX={s} wine\n", .{new_prefix}), null);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ env.apps, "wine-extension-afphoto.desktop" }), try std.fmt.allocPrint(a, "WINEPREFIX={s}\n", .{new_prefix}), null);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ env.apps, "wine-extension-xaml.desktop" }), "WINEPREFIX=new\n", null);
    _ = env.ctx.removeFile(try std.fs.path.join(a, &.{ env.mime, "x-wine-extension-afphoto.xml" }));
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ env.mime, "affinity-x-wine-extension-afphoto.xml" }), "<new/>", null);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ env.home, ".config", "mimeapps.list" }),
        "[Default Applications]\napplication/afphoto=Affinity-new.desktop;\napplication/afpub=Affinity-new.desktop;\napplication/pdf=evince.desktop;\n[Added Associations]\napplication/x-wine-extension-afphoto=wine-extension-afphoto.desktop;\n", null);

    const plan = try planRestore(&env.ctx, b, .{});
    const desc = try std.mem.join(a, " ", try plan.describe(a));
    try std.testing.expect(std.mem.indexOf(u8, desc, "renamed") != null);
    try std.testing.expect(std.mem.indexOf(u8, desc, "not deleted") != null);
    try std.testing.expect(std.mem.indexOf(u8, desc, "moved aside") != null);

    // running/leftovers prevent restore
    loc_mod.activity_fn = testActivityRunning;
    try std.testing.expectError(error.InUse, restore(&env.ctx, plan, .{}));
    loc_mod.activity_fn = testActivityLeftovers;
    try std.testing.expectError(error.InUse, restore(&env.ctx, plan, .{}));
    loc_mod.activity_fn = testActivityQuiet;

    const notes = try restore(&env.ctx, plan, .{});
    try std.testing.expectEqualStrings("WINE REGISTRY v1\n", try env.ctx.readFile(try std.fs.path.join(a, &.{ env.prefix, "system.reg" }), 1024));
    try std.testing.expect(plan.moved_aside_to != null and env.ctx.dirExists(plan.moved_aside_to.?));
    try std.testing.expectEqualStrings("WINE REGISTRY v2 -- changed\n", try env.ctx.readFile(try std.fs.path.join(a, &.{ plan.moved_aside_to.?, "system.reg" }), 1024));
    try std.testing.expect(std.mem.indexOf(u8, try env.ctx.readFile(try std.fs.path.join(a, &.{ env.apps, "Affinity.desktop" }), 1024), env.prefix) != null);
    try std.testing.expectEqualStrings("<old/>", try env.ctx.readFile(try std.fs.path.join(a, &.{ env.mime, "x-wine-extension-afphoto.xml" }), 1024));
    try std.testing.expect(!env.ctx.exists(try std.fs.path.join(a, &.{ env.mime, "affinity-x-wine-extension-afphoto.xml" })));
    try std.testing.expect(!env.ctx.exists(try std.fs.path.join(a, &.{ env.apps, "wine-extension-xaml.desktop" })));
    var saw_kept = false;
    for (notes) |n| {
        if (std.mem.indexOf(u8, n, "kept in") != null) saw_kept = true;
    }
    try std.testing.expect(saw_kept);

    // what a restore replaced can itself be recovered
    const restores_dir = try std.fs.path.join(a, &.{ env.base, "Manager", "restores" });
    // search for the kept Affinity.desktop containing new prefix
    var found_kept = false;
    var stack: std.ArrayList([]const u8) = .empty;
    try stack.append(a, restores_dir);
    while (stack.pop()) |dirp| {
        const names = maintenance.listDirSorted(&env.ctx, dirp) catch continue;
        for (names) |nm| {
            const child = try std.fs.path.join(a, &.{ dirp, nm });
            if (env.ctx.dirExists(child)) {
                try stack.append(a, child);
            } else if (std.mem.eql(u8, nm, "Affinity.desktop")) {
                const text = try env.ctx.readFile(child, 1024);
                if (std.mem.indexOf(u8, text, "AffinityLinux_3.3") != null) found_kept = true;
            }
        }
    }
    try std.testing.expect(found_kept);

    // restore host only leaves prefix alone and only affinity associations
    const b2 = try env.take("");
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ env.prefix, "system.reg" }), "changed again\n", null);
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ env.home, ".config", "mimeapps.list" }),
        "[Default Applications]\napplication/afphoto=Affinity-new.desktop;\napplication/afpub=Affinity-new.desktop;\napplication/pdf=evince.desktop;\n[Added Associations]\napplication/x-wine-extension-afphoto=wine-extension-afphoto.desktop;\n", null);
    const host_plan = try planRestore(&env.ctx, b2, .{ .restore_prefix = false });
    _ = try restore(&env.ctx, host_plan, .{});
    try std.testing.expectEqualStrings("changed again\n", try env.ctx.readFile(try std.fs.path.join(a, &.{ env.prefix, "system.reg" }), 1024));
    const mime_text = try env.ctx.readFile(try std.fs.path.join(a, &.{ env.home, ".config", "mimeapps.list" }), 4096);
    try std.testing.expect(std.mem.indexOf(u8, mime_text, "application/afphoto=Affinity.desktop;") != null);
    try std.testing.expect(std.mem.indexOf(u8, mime_text, "application/afpub") == null);
    try std.testing.expect(std.mem.indexOf(u8, mime_text, "application/pdf=evince.desktop;") != null);
}

test "backups: failed restore leaves the current prefix in place" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeWorld(&arena);
    defer _ = env.ctx.removeTree(env.root);
    defer resetHooks();

    const b = try env.take("");
    try env.ctx.writeFile(try std.fs.path.join(a, &.{ env.prefix, "system.reg" }), "current\n", null);
    const plan = try planRestore(&env.ctx, b, .{});
    // make the backup prefix copy unreadable/nonexistent to force copy failure
    _ = env.ctx.removeTree(try std.fs.path.join(a, &.{ b.path, "prefix" }));
    try std.testing.expectError(error.CloneFailed, restore(&env.ctx, plan, .{}));
    try std.testing.expectEqualStrings("current\n", try env.ctx.readFile(try std.fs.path.join(a, &.{ env.prefix, "system.reg" }), 1024));
    try std.testing.expect(!env.ctx.exists(try std.fmt.allocPrint(a, "{s}.restoring", .{env.prefix})));
    try std.testing.expect(!env.ctx.exists(try std.fmt.allocPrint(a, "{s}.before-restore-unknown", .{env.prefix})));
}
