//! The Ubuntu Snapshot launchers (§ snapshot_launcher_applies,
//! get_ubuntu_snapshot_launcher_script, install_ubuntu_snapshot_launchers,
//! launch_affinity_v3_ubuntu_snapshot).
//!
//! One setup's workaround: an Ubuntu-family system with an NVIDIA driver and
//! the default prefix — its script launches ~/.AffinityLinux whatever was
//! installed. Elsewhere it made the menu entry start the wrong prefix,
//! without the document it was asked to open, under NVIDIA-specific Vulkan
//! settings, so it is gated on all three before it touches an entry.

const std = @import("std");
const task_mod = @import("../core/task.zig");
const provision = @import("../wine/provision.zig");
const process_mod = @import("../platform/process.zig");
const paths_mod = @import("../platform/paths.zig");
const applog = @import("../core/applog.zig");
const Io = std.Io;
const RunCtx = provision.RunCtx;
const Task = task_mod.Task;
const log = applog;

fn rcOf(t: *Task) *const RunCtx {
    return @ptrCast(@alignCast(t.run_ctx.?));
}

fn fileExists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// `snapshot_launcher_applies`, split for tests: prefix at the default
/// install spot, an NVIDIA driver on the host, and "ubuntu" among the
/// os-release ids.
pub fn appliesFor(prefix_path: []const u8, home: []const u8, nvidia: bool, os_release: ?[]const u8) bool {
    // Path compare: the Python compares expanded paths; the default install
    // dir is exactly <home>/.AffinityLinux
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const default_prefix = std.fmt.bufPrint(&buf, "{s}/.AffinityLinux", .{home}) catch return false;
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, prefix_path, "/"), default_prefix)) return false;
    if (!nvidia) return false;
    const text = os_release orelse return false;
    return osUbuntu(text);
}

/// os-release ids: the values of `id=` and `id_like=` lines, quotes stripped,
/// joined with spaces, then "ubuntu" looked up as a whole word.
pub fn osUbuntu(text: []const u8) bool {
    var ids: [512]u8 = undefined;
    var w: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        const lower = line[0..@min(line.len, 8)];
        if (!std.ascii.startsWithIgnoreCase(lower, "id=") and
            !std.ascii.startsWithIgnoreCase(lower, "id_like="))
        {
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        var value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        value = std.mem.trim(u8, value, "\"'");
        if (value.len == 0 or w + value.len + 1 > ids.len) continue;
        if (w > 0) {
            ids[w] = ' ';
            w += 1;
        }
        @memcpy(ids[w..][0..value.len], value);
        w += value.len;
    }
    var words = std.mem.splitScalar(u8, ids[0..w], ' ');
    while (words.next()) |word| {
        if (std.ascii.eqlIgnoreCase(word, "ubuntu")) return true;
    }
    return false;
}

/// `get_ubuntu_snapshot_launcher_script`: where the bundled launcher script
/// lives. The Python looks beside its own file; the binary looks beside
/// itself, then at the repo-relative scripts dir, then at whatever
/// AFFINITY_UBUNTU_LAUNCHER names. The first candidate that exists wins;
/// Phase 5 packaging pins the bundled copy for good.
pub fn scriptPath(t: *Task, rc: *const RunCtx) ?[]const u8 {
    if (paths_mod.envValue(t.alloc, rc.environ_entries, "AFFINITY_UBUNTU_LAUNCHER")) |raw| {
        if (paths_mod.expandUserPath(t.alloc, raw, rc.home)) |p| {
            if (fileExists(t.io, p)) return p;
        }
    }
    // Alongside the executable: dev checkout root, release tarball symlinks,
    // AppDir/system share/aol.
    var ebuf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.process.executablePath(t.io, &ebuf)) |n| {
        var dir: ?[]const u8 = std.fs.path.dirname(ebuf[0..n]);
        var depth: usize = 0;
        while (dir) |d| : (depth += 1) {
            if (depth > 6) break;
            const candidates = [_][]const u8{
                "/AffinityScripts/AffinityUbuntuLauncher.sh",
                "/share/aol/AffinityScripts/AffinityUbuntuLauncher.sh",
                "/share/aol/AffinityUbuntuLauncher.sh",
                "/AffinityUbuntuLauncher.sh",
            };
            for (candidates) |suffix| {
                if (std.fmt.allocPrint(t.alloc, "{s}{s}", .{ d, suffix })) |p| {
                    if (fileExists(t.io, p)) return p;
                } else |_| {}
            }
            dir = std.fs.path.dirname(d);
        }
    } else |_| {}
    const candidates = [_][]const u8{
        "AffinityScripts/AffinityUbuntuLauncher.sh",
        "AffinityUbuntuLauncher.sh",
    };
    for (candidates) |c| {
        if (fileExists(t.io, c)) return t.alloc.dupe(u8, c) catch null;
    }
    return null;
}

/// The default script location, for the not-found message (the engine does
/// not know the exe's own dir any better than the candidates above).
pub fn scriptPathDefault(t: *Task) []const u8 {
    return t.alloc.dupe(u8, "AffinityScripts/AffinityUbuntuLauncher.sh") catch "AffinityUbuntuLauncher.sh";
}

/// `install_ubuntu_snapshot_launchers`: run `bash <script> desktop` once per
/// target with AFFINITY_DESKTOP_FILE pointed at it. The applications-menu
/// entry is always a target; the Desktop one only when a Desktop dir exists.
/// Returns true when at least one target was written (which is what the
/// caller needs to decide whether the built-in entry writer must still run).
pub fn installLaunchers(t: *Task, rc: *const RunCtx) !bool {
    const script = scriptPath(t, rc) orelse {
        const p = scriptPathDefault(t);
        t.logLineFmt("   Ubuntu Snapshot launcher not found: {s}", .{p});
        return false;
    };

    t.logLine("» Installing the Ubuntu Snapshot launchers");
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const menu_target = try std.fmt.allocPrint(t.alloc, "{s}/.local/share/applications/Affinity.desktop", .{rc.home});
    const desktop_target = try std.fmt.allocPrint(t.alloc, "{s}/Desktop/Affinity.desktop", .{rc.home});
    const targets = [_]struct { label: []const u8, path: []const u8, chmod: bool }{
        .{ .label = "applications menu", .path = menu_target, .chmod = false },
        .{ .label = "desktop", .path = desktop_target, .chmod = true },
    };

    var installed: usize = 0;
    for (targets) |target| {
        if (target.chmod and !fileExists(t.io, std.fmt.bufPrint(&home_buf, "{s}/Desktop", .{rc.home}) catch break)) continue;
        var env = try provision.baseEnv(t.alloc, rc);
        defer env.deinit();
        try env.put("AFFINITY_DESKTOP_FILE", target.path);
        // Python captures and throws the output away unless it fails
        var child = try process_mod.spawnProcess(t.io, &.{ "bash", script, "desktop" }, &env, null);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(t.alloc);
        const term = process_mod.streamOutput(&child, &out, t.alloc, t.io, .{ .raw = .fromSeconds(60), .clock = .awake }, null) catch |err| {
            t.logLineFmt("   Failed to install the Ubuntu Snapshot launcher for {s}: {s}", .{ target.label, @errorName(err) });
            continue;
        };
        const ok = switch (term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (ok and fileExists(t.io, target.path)) {
            if (target.chmod) markExecutable(t, target.path);
            t.logLineFmt("   Ubuntu Snapshot launcher installed for {s}: {s}", .{ target.label, target.path });
            installed += 1;
        } else {
            // Python: stderr.strip() or stdout.strip() or "unknown error"
            const text = std.mem.trim(u8, out.items, " \n\t\r");
            t.logLineFmt("   Failed to install the Ubuntu Snapshot launcher for {s}: {s}", .{ target.label, if (text.len > 0) text else "unknown error" });
        }
    }
    return installed > 0;
}

fn markExecutable(t: *Task, path: []const u8) void {
    var file = Io.Dir.cwd().openFile(t.io, path, .{ .mode = .read_write }) catch {
        t.logLine("   Warning: could not mark the desktop launcher as executable");
        return;
    };
    defer file.close(t.io);
    file.setPermissions(t.io, Io.File.Permissions.fromMode(0o755)) catch {
        t.logLine("   Warning: could not mark the desktop launcher as executable");
    };
}

/// `launch_affinity_v3_ubuntu_snapshot`: run `bash <script> launch` detached
/// (the Python uses Popen with start_new_session; the launcher itself waits
/// through the 30–60 s cold start). We spawn and deliberately never wait —
/// the child is reparented when the engine exits, and its output is dropped
/// like the Python's DEVNULL.
fn launchStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const script = scriptPath(t, rc) orelse {
        const p = scriptPathDefault(t);
        t.logLineFmt("   Ubuntu Snapshot launcher not found: {s}", .{p});
        return error.NoLauncherScript;
    };
    t.logLine("» Launching Affinity v3 via the Ubuntu Snapshot launcher");
    log.info("Launching Affinity v3 via Ubuntu Snapshot launcher (prefix {s})", .{rc.prefix_path});
    // Python starts the launcher with start_new_session=True. `setsid -f`
    // detaches it into a new session; the wrapper exits immediately so it
    // can be reaped while the launcher outlives the engine.
    var child = std.process.spawn(t.io, .{
        .argv = &.{ "setsid", "-f", "--", "bash", script, "launch" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    }) catch |err| {
        t.logLineFmt("   failed to start the Ubuntu Snapshot launcher: {s}", .{@errorName(err)});
        log.warn("prefix {s}: {s}", .{ rc.prefix_path, @errorName(err) });
        return error.LaunchFailed;
    };
    _ = child.wait(t.io) catch {};
    t.logLine("   Ubuntu Snapshot launcher started");
    t.logLine("   Affinity should open in a moment…");
}

pub const steps = struct {
    pub const snapshot_launch = task_mod.Step{
        .name = "Launch Affinity v3 via the Ubuntu Snapshot launcher",
        .kind = .real,
        .expected_s = 5,
        .run = &launchStep,
    };
};

// ------------------------------------------------------------- tests -----

const testing = std.testing;

test "os-release ids decide the Ubuntu gate" {
    try testing.expect(osUbuntu(
        \\NAME="Ubuntu"
        \\ID=ubuntu
        \\ID_LIKE="debian"
        \\
    ));
    try testing.expect(osUbuntu(
        \\ID_LIKE="ubuntu debian"
        \\
    ));
    try testing.expect(!osUbuntu(
        \\ID=linuxmint
        \\ID_LIKE="debian"
        \\
    ));
    try testing.expect(!osUbuntu("ID=ubuntu-but-not\nID_LIKE=ubuntuish\n"));
    try testing.expect(!osUbuntu(""));
}

test "snapshot launcher applies: prefix, driver and distro all gate" {
    const home = "/home/somebody";
    // os-release irrelevant until the other two match
    const rel = "ID=ubuntu\n";
    try testing.expect(appliesFor("/home/somebody/.AffinityLinux", home, true, rel));
    try testing.expect(!appliesFor("/home/somebody/.AffinityLinux", home, false, rel));
    try testing.expect(!appliesFor("/home/somebody/.AffinityLinuxPhotos", home, true, rel));
    try testing.expect(!appliesFor("/tmp/throwaway", home, true, rel));
    // trailing slash on the prefix normalizes away
    try testing.expect(appliesFor("/home/somebody/.AffinityLinux/", home, true, rel));
    // no os-release to read → does not apply
    try testing.expect(!appliesFor("/home/somebody/.AffinityLinux", home, true, null));
}

test "installLaunchers drives the bundled script per target and reports failures" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dir = "/tmp/aol-snap-test";
    std.Io.Dir.cwd().deleteTree(testing.io, dir) catch {};
    Io.Dir.cwd().createDirPath(testing.io, dir) catch {};
    Io.Dir.cwd().createDirPath(testing.io, dir ++ "/Desktop") catch {};
    Io.Dir.cwd().createDirPath(testing.io, dir ++ "/.local/share/applications") catch {};
    const script_path = dir ++ "/stub-launcher.sh";
    Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = script_path, .data =
        "#!/usr/bin/env bash\n" ++
        "printf '[Desktop Entry]\\nName=Affinity\\n' > \"$AFFINITY_DESKTOP_FILE\"\n" ++
        "echo wrote it\n" ++
        "exit 0\n" }) catch {};

    const t = try task_mod.Task.init(a, testing.io, "snap", &.{});
    defer a.destroy(t);
    const rc = RunCtx{
        .prefix_path = dir ++ "/default-prefix",
        .home = dir,
        .environ_entries = &.{"AFFINITY_UBUNTU_LAUNCHER=" ++ script_path},
    };
    try testing.expect(try installLaunchers(t, &rc));

    const menu = try Io.Dir.cwd().readFileAlloc(testing.io, dir ++ "/.local/share/applications/Affinity.desktop", a, .limited(1024));
    try testing.expect(std.mem.indexOf(u8, menu, "[Desktop Entry]") != null);
    // the desktop copy exists and is executable
    const desktop = try Io.Dir.cwd().readFileAlloc(testing.io, dir ++ "/Desktop/Affinity.desktop", a, .limited(1024));
    try testing.expect(std.mem.indexOf(u8, desktop, "Name=Affinity") != null);
    try testing.expect((Io.Dir.cwd().statFile(testing.io, dir ++ "/Desktop/Affinity.desktop", .{}) catch unreachable).permissions.toMode() & 0o111 != 0);

    // a script that fails → no targets installed, honest failure logged
    Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = script_path, .data = "echo broken >&2\nexit 3\n" }) catch {};
    const t2 = try task_mod.Task.init(a, testing.io, "snap2", &.{});
    defer a.destroy(t2);
    try testing.expect(!(try installLaunchers(t2, &rc)));
    var said = false;
    for (t2.lines.items) |l| {
        if (std.mem.indexOf(u8, l, "Failed to install the Ubuntu Snapshot launcher") != null and
            std.mem.indexOf(u8, l, "broken") != null) said = true;
    }
    try testing.expect(said);

    std.Io.Dir.cwd().deleteTree(testing.io, dir) catch {};
}
