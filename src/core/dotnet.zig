//! `.NET SDK` discovery and auto-install (`check_dotnet_sdk` /
//! `install_dotnet_sdk` from AffinityLinuxInstaller.py). Shared by the
//! system-dependency step and the settings / Return Colors patchers.

const std = @import("std");
const Io = std.Io;
const task_mod = @import("task.zig");
const provision = @import("../wine/provision.zig");
const distro_mod = @import("../platform/distro.zig");
const paths_mod = @import("../platform/paths.zig");

const RunCtx = provision.RunCtx;
const Task = task_mod.Task;

fn homeDir(t: *Task, rc: *const RunCtx) []const u8 {
    if (rc.home.len > 0) return rc.home;
    return paths_mod.envValue(t.alloc, rc.environ_entries, "HOME") orelse "";
}

pub fn versionAtLeast10(v: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, v, '.') orelse return false;
    const major = std.fmt.parseInt(u32, v[0..dot], 10) catch return false;
    return major >= 10;
}

/// `check_dotnet_sdk`: 10.0+ available on PATH or the common locations.
pub fn dotnetSdkPath(t: *Task, rc: *const RunCtx) ?[]const u8 {
    const out = t.captureCommand(&.{ "dotnet", "--version" }, .{ .raw = .fromSeconds(30), .clock = .awake }, null) catch null;
    if (out) |o| {
        const v = std.mem.trim(u8, o, " \r\n\t");
        if (versionAtLeast10(v)) return "dotnet";
    }
    const home = homeDir(t, rc);
    var candidates: std.ArrayList([]const u8) = .empty;
    defer candidates.deinit(t.alloc);
    if (paths_mod.envValue(t.alloc, rc.environ_entries, "DOTNET_ROOT")) |root| {
        if (root.len > 0) {
            if (std.fmt.allocPrint(t.alloc, "{s}/dotnet", .{root})) |p| candidates.append(t.alloc, p) catch {} else |_| {}
            candidates.append(t.alloc, root) catch {};
        }
    }
    candidates.appendSlice(t.alloc, &.{
        "/usr/bin/dotnet",
        "/usr/local/bin/dotnet",
        "/opt/dotnet/dotnet",
        "~/.dotnet/dotnet",
        "~/bin/dotnet/dotnet",
        "~/bin/dotnet",
    }) catch {};
    for (candidates.items) |c| {
        const p = if (std.mem.startsWith(u8, c, "~/"))
            (std.fmt.allocPrint(t.alloc, "{s}{s}", .{ home, c[1..] }) catch continue)
        else
            (t.alloc.dupe(u8, c) catch continue);
        if (Io.Dir.cwd().statFile(t.io, p, .{})) |st| {
            if (st.kind != .file) continue;
            const out2 = t.captureCommand(&.{ p, "--version" }, .{ .raw = .fromSeconds(30), .clock = .awake }, null) catch continue;
            if (versionAtLeast10(std.mem.trim(u8, out2, " \r\n\t"))) return p;
        } else |_| {}
    }
    // Python's package-manager fallback: the SDK package can be installed
    // while `dotnet` is not on PATH (or PATH differs under a GUI launcher).
    if (packageSdkInstalled(t, rc)) {
        t.logLine("   .NET SDK package is installed but 'dotnet' command not found in PATH");
        t.logLine("   You may need to add /usr/bin to your PATH or restart your terminal");
        return "dotnet";
    }
    return null;
}

/// Python check_dotnet_sdk's package-manager fallback (dnf / pacman / dpkg /
/// zypper). The newest main commit makes .NET 10 the minimum SDK (Fedora 45
/// dropped dotnet-sdk-8.0; the patcher targets net10.0).
fn packageSdkInstalled(t: *Task, rc: *const RunCtx) bool {
    _ = rc;
    const d = distro_mod.detect(t.alloc, t.io) catch return false;
    const id = d.id;
    var argv: ?[]const []const u8 = null;
    if (std.mem.eql(u8, id, "fedora") or std.mem.eql(u8, id, "nobara")) {
        argv = &.{ "dnf", "list", "installed", "dotnet-sdk*" };
    } else if (std.mem.eql(u8, id, "arch") or std.mem.eql(u8, id, "cachyos") or std.mem.eql(u8, id, "endeavouros") or std.mem.eql(u8, id, "xerolinux") or std.mem.eql(u8, id, "omarchy")) {
        argv = &.{ "pacman", "-Q" };
    } else if (std.mem.eql(u8, id, "pikaos") or std.mem.eql(u8, id, "pop") or std.mem.eql(u8, id, "debian") or std.mem.eql(u8, id, "ubuntu") or std.mem.eql(u8, id, "linuxmint") or std.mem.eql(u8, id, "zorin")) {
        argv = &.{ "dpkg", "-l", "dotnet-sdk*" };
    } else if (std.mem.startsWith(u8, id, "opensuse")) {
        argv = &.{ "zypper", "search", "-i", "dotnet-sdk*" };
    }
    const cmd = argv orelse return false;
    const out = t.captureCommand(cmd, .{ .raw = .fromSeconds(30), .clock = .awake }, null) catch return false;
    defer t.alloc.free(out);
    if (out.len == 0) return false;
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const lower_buf = t.alloc.alloc(u8, line.len) catch continue;
        defer t.alloc.free(lower_buf);
        for (line, 0..) |c, i| lower_buf[i] = std.ascii.toLower(c);
        const key = std.mem.indexOf(u8, lower_buf, "dotnet-sdk") orelse continue;
        // first digit run after "dotnet-sdk"
        var j = key + "dotnet-sdk".len;
        while (j < lower_buf.len and (lower_buf[j] < '0' or lower_buf[j] > '9')) : (j += 1) {}
        if (j >= lower_buf.len) continue;
        var e = j;
        while (e < lower_buf.len and lower_buf[e] >= '0' and lower_buf[e] <= '9') : (e += 1) {}
        const major = std.fmt.parseInt(u32, lower_buf[j..e], 10) catch continue;
        if (major >= 10) return true;
    }
    return false;
}

/// `install_dotnet_sdk`: install `dotnet-sdk-10.0` with the distro package
/// manager. Best-effort: returns null with manual instructions when the
/// package is unavailable (e.g. it needs Microsoft's .NET repository).
pub fn ensureDotnetSdk(t: *Task, rc: *const RunCtx) ?[]const u8 {
    if (dotnetSdkPath(t, rc)) |p| return p;
    const d = distro_mod.detect(t.alloc, t.io) catch {
        t.logLine("   .NET SDK not found — could not detect the distribution to install it");
        return null;
    };
    t.logLine("   .NET SDK not found — attempting to install dotnet-sdk-10.0…");
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(t.alloc);
    const id = d.id;
    if (std.mem.eql(u8, id, "pikaos") or std.mem.eql(u8, id, "pika") or std.mem.eql(u8, id, "pop") or
        std.mem.eql(u8, id, "debian") or std.mem.eql(u8, id, "ubuntu") or
        std.mem.eql(u8, id, "linuxmint") or std.mem.eql(u8, id, "zorin"))
    {
        argv.appendSlice(t.alloc, &.{ "sudo", "apt", "install", "-y", "dotnet-sdk-10.0" }) catch return null;
    } else if (std.mem.eql(u8, id, "arch") or std.mem.eql(u8, id, "cachyos") or
        std.mem.eql(u8, id, "endeavouros") or std.mem.eql(u8, id, "xerolinux") or std.mem.eql(u8, id, "omarchy") or
        std.mem.eql(u8, id, "manjaro") or std.mem.eql(u8, id, "artix") or std.mem.eql(u8, id, "garuda"))
    {
        argv.appendSlice(t.alloc, &.{ "sudo", "pacman", "-S", "--needed", "--noconfirm", "dotnet-sdk-10.0" }) catch return null;
    } else if (std.mem.eql(u8, id, "fedora") or std.mem.eql(u8, id, "nobara")) {
        argv.appendSlice(t.alloc, &.{ "sudo", "dnf", "install", "-y", "dotnet-sdk-10.0" }) catch return null;
    } else if (std.mem.startsWith(u8, id, "opensuse")) {
        argv.appendSlice(t.alloc, &.{ "sudo", "zypper", "install", "-y", "dotnet-sdk-10.0" }) catch return null;
    } else {
        t.logLineFmt("   Unsupported distribution for .NET SDK auto-install: {s}", .{d.pretty_name});
        t.logLine("   install the .NET 10 SDK from https://dotnet.microsoft.com/download");
        return null;
    }
    var env = provision.baseEnv(t.alloc, rc) catch return null;
    defer env.deinit();
    env.put("DEBIAN_FRONTEND", "noninteractive") catch {};
    t.runCommandEnv(argv.items, .{ .raw = .fromSeconds(900), .clock = .awake }, &env, null) catch |err| {
        if (err == error.Cancelled) return null;
        t.logLineFmt("   Failed to install .NET SDK: {s}", .{@errorName(err)});
        logManualInstructions(t, id);
        return null;
    };
    if (dotnetSdkPath(t, rc)) |p| {
        t.logLine("   .NET SDK installed successfully");
        return p;
    }
    t.logLine("   .NET SDK is still not available after installation");
    logManualInstructions(t, id);
    return null;
}

fn logManualInstructions(t: *Task, id: []const u8) void {
    if (std.mem.eql(u8, id, "arch") or std.mem.eql(u8, id, "cachyos") or
        std.mem.eql(u8, id, "endeavouros") or std.mem.eql(u8, id, "xerolinux") or std.mem.eql(u8, id, "omarchy") or
        std.mem.eql(u8, id, "manjaro") or std.mem.eql(u8, id, "artix") or std.mem.eql(u8, id, "garuda"))
    {
        t.logLine("   install it manually:  sudo pacman -S dotnet-sdk-10.0");
    } else if (std.mem.eql(u8, id, "fedora") or std.mem.eql(u8, id, "nobara")) {
        t.logLine("   install it manually:  sudo dnf install dotnet-sdk-10.0");
    } else if (std.mem.startsWith(u8, id, "opensuse")) {
        t.logLine("   install it manually:  sudo zypper install dotnet-sdk-10.0");
    } else if (std.mem.eql(u8, id, "pikaos") or std.mem.eql(u8, id, "pika") or std.mem.eql(u8, id, "pop") or
        std.mem.eql(u8, id, "debian") or std.mem.eql(u8, id, "ubuntu") or
        std.mem.eql(u8, id, "linuxmint") or std.mem.eql(u8, id, "zorin"))
    {
        t.logLine("   install it manually:  sudo apt install dotnet-sdk-10.0");
        t.logLine("   (may require Microsoft's .NET repository: https://learn.microsoft.com/dotnet/core/install/linux)");
    } else {
        t.logLine("   install the .NET 10 SDK from https://dotnet.microsoft.com/download");
    }
}

const testing = std.testing;

test "versionAtLeast10" {
    try testing.expect(versionAtLeast10("10.0.100"));
    try testing.expect(versionAtLeast10("11.2"));
    try testing.expect(!versionAtLeast10("9.0.1"));
    try testing.expect(!versionAtLeast10("8"));
    try testing.expect(!versionAtLeast10(""));
    try testing.expect(!versionAtLeast10("not-a-version"));
}
