//! System dependency installation and the Ubuntu-family WineHQ repository
//! setup (§2.6 `install_system_dependencies`, `install_dependencies`,
//! `install_ubuntu_winehq_staging` / `install_ubuntu_official_wine`).
//!
//! The pure tables (`pkgs.zig`) were already ported; this module turns them
//! into real task steps: missing-package probe, non-interactive env, the
//! distro package command through sudo, and the WineHQ key/sources/apt flow
//! for the Ubuntu-family distros. No command here is destructive outside the
//! package manager's own transaction.

const std = @import("std");
const Io = std.Io;
const task_mod = @import("../core/task.zig");
const provision = @import("../wine/provision.zig");
const distro_mod = @import("../platform/distro.zig");
const pkgs = @import("pkgs.zig");
const fetch = @import("../net/fetch.zig");
const dotnet_mod = @import("dotnet.zig");
const log = @import("../core/applog.zig");

const RunCtx = provision.RunCtx;
const Task = task_mod.Task;
const Distro = distro_mod.Distro;

fn rcOf(t: *const Task) *const RunCtx {
    return @ptrCast(@alignCast(t.run_ctx.?));
}

/// Preferred WineHQ staging version, as the Python pins it.
pub fn preferredWineHqVersion(alloc: std.mem.Allocator, codename: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "10.20~{s}-1", .{codename});
}

/// The Ubuntu codename WineHQ should use. Mint/Zorin map their own version
/// onto the Ubuntu release they are based on; unknown codenames fall back to
/// jammy, exactly like the Python.
pub fn ubuntuCodename(d: *const Distro) []const u8 {
    if (std.mem.eql(u8, d.id, "linuxmint")) {
        if (std.mem.eql(u8, d.debian_codename, "noble") or std.mem.startsWith(u8, d.version_id, "22")) return "noble";
        return "jammy";
    }
    if (std.mem.eql(u8, d.id, "zorin")) {
        if (std.mem.eql(u8, d.debian_codename, "noble") or std.mem.startsWith(u8, d.version_id, "18")) return "noble";
        return "jammy";
    }
    const c = if (d.version_codename.len > 0) d.version_codename else "jammy";
    if (std.mem.eql(u8, c, "noble") or std.mem.eql(u8, c, "jammy") or std.mem.eql(u8, c, "focal")) return c;
    return "jammy";
}

/// Python: Ubuntu >= 24.04 (not Mint/Zorin) uses official Ubuntu Wine. A
/// promoted derivative (AnduinOS etc.) reports its own VERSION_ID; its
/// Ubuntu base codename (noble = 24.04) is authoritative.
pub fn usesOfficialUbuntuWine(d: *const Distro) bool {
    if (!std.mem.eql(u8, d.id, "ubuntu")) return false;
    if (std.mem.eql(u8, d.version_codename, "noble") or std.mem.eql(u8, d.ubuntu_codename, "noble")) return true;
    if (std.mem.eql(u8, d.version_codename, "jammy") or std.mem.eql(u8, d.version_codename, "focal")) return false;
    if (std.fmt.parseFloat(f32, d.version_id)) |v| return v >= 24.04 else |_| {}
    return false;
}

fn nonInteractiveEnv(alloc: std.mem.Allocator, rc: *const RunCtx) !std.process.Environ.Map {
    var env = try provision.baseEnv(alloc, rc);
    errdefer env.deinit();
    try env.put("DEBIAN_FRONTEND", "noninteractive");
    try env.put("NEEDRESTART_MODE", "a");
    try env.put("DEBIAN_PRIORITY", "critical");
    try env.put("APT_LISTCHANGES_FRONTEND", "none");
    try env.put("LANG", "C");
    try env.put("LC_ALL", "C");
    if (!env.contains("WINEBOOT_HIDE_DIALOG")) try env.put("WINEBOOT_HIDE_DIALOG", "1");
    return env;
}

fn commandMissing(t: *Task, name: []const u8) bool {
    const script = std.fmt.allocPrint(t.alloc, "command -v {s} >/dev/null 2>&1", .{name}) catch return true;
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    _ = t.captureCommand(&argv, .{ .raw = .fromSeconds(10), .clock = .awake }, null) catch return true;
    return false;
}

fn aptPackageAvailable(t: *Task, package: []const u8) bool {
    const argv = [_][]const u8{ "apt-cache", "policy", package };
    const out = t.captureCommand(&argv, .{ .raw = .fromSeconds(15), .clock = .awake }, null) catch return false;
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        const s = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, s, "Candidate:")) {
            const v = std.mem.trim(u8, s["Candidate:".len..], " \t\r");
            return v.len > 0 and !std.mem.eql(u8, v, "(none)");
        }
    }
    return false;
}

fn runSudo(t: *Task, env: *const std.process.Environ.Map, argv: []const []const u8) !void {
    const seconds: i64 = 3600;
    try t.runCommandEnv(argv, .{ .raw = .fromSeconds(seconds), .clock = .awake }, env, null);
}

/// Run a package-manager transaction with optional .NET SDK handling:
/// - when a 10.0+ SDK is already on the system, omit the optional package
///   (e.g. Arch's `dotnet-sdk` conflicts with an installed `dotnet-sdk-10.0`);
/// - if the transaction still fails, retry once without the optional .NET
///   package so a package conflict cannot block the core dependencies.
/// .NET is then checked/installed separately by `ensureDotnetSdk`.
fn runPackageTransaction(t: *Task, env: *const std.process.Environ.Map, argv: []const []const u8, sdk_present: bool) !void {
    var has_dotnet = false;
    for (argv) |a| {
        if (pkgs.isDotnetPackage(a)) {
            has_dotnet = true;
            break;
        }
    }
    if (has_dotnet and sdk_present) {
        t.logLine("   .NET SDK 10+ already available — skipping the optional .NET package");
        const core = try pkgs.withoutDotnetPackages(t.alloc, argv);
        try runSudo(t, env, core);
        return;
    }
    runSudo(t, env, argv) catch |err| {
        if (!has_dotnet or err == error.Cancelled or err == error.AuthFailed) return err;
        t.logLineFmt("   package transaction failed ({s}) — retrying core packages without the optional .NET SDK", .{@errorName(err)});
        const core = try pkgs.withoutDotnetPackages(t.alloc, argv);
        try runSudo(t, env, core);
    };
}

fn installUbuntuOfficial(t: *Task, env: *const std.process.Environ.Map, sdk_present: bool) !void {
    try runSudo(t, env, &.{ "sudo", "dpkg", "--add-architecture", "i386" });
    try runSudo(t, env, &.{ "sudo", "apt", "update" });
    t.logLine("   installing Wine from Ubuntu's official repositories…");
    try runSudo(t, env, &.{ "sudo", "apt", "install", "-y", "wine", "wine64", "wine32", "libwine", "libwine:i386", "fonts-wine" });
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(t.alloc);
    try argv.appendSlice(t.alloc, &.{ "sudo", "apt", "install", "-y" });
    for ([_][]const u8{ "winetricks", "wget", "curl", "tar", "jq", "zstd" }) |p| try argv.append(t.alloc, p);
    if (aptPackageAvailable(t, "p7zip-full")) {
        try argv.append(t.alloc, "p7zip-full");
    } else {
        try argv.append(t.alloc, "7zip");
    }
    if (!sdk_present and aptPackageAvailable(t, "dotnet-sdk-10.0")) try argv.append(t.alloc, "dotnet-sdk-10.0");
    try runPackageTransaction(t, env, argv.items, sdk_present);
    t.logLine("   system dependencies installed (official Ubuntu Wine)");
}

/// `install_system_dependencies`: probe what is missing; on apt install the
/// Ubuntu packages (or the base tools for a WineHQ-family distro), on the
/// other families run the distro package command from `pkgs.zig`.

/// Fedora/Nobara: install the msttcore-fonts RPM the Python pulls after its
/// dependency transaction (fixes font rendering). Best-effort with warnings.
fn installMsttcoreFonts(t: *Task, env: *const std.process.Environ.Map) void {
    const rpm_path = "/tmp/msttcore-fonts-installer-2.6-1.noarch.rpm";
    const url = "https://github.com/isboston/msttcore-fonts/releases/download/fonts/msttcore-fonts-installer-2.6-1.noarch.rpm";
    t.logLine("   downloading msttcore-fonts to fix font rendering…");
    fetch.download(t.alloc, t.io, url, rpm_path, &t.cancel_flag, null) catch |err| {
        if (err == error.Cancelled) return;
        t.logLineFmt("   warning: could not download msttcore-fonts ({s})", .{@errorName(err)});
        return;
    };
    defer Io.Dir.cwd().deleteFile(t.io, rpm_path) catch {};
    t.logLine("   installing msttcore-fonts…");
    t.runCommandEnv(&.{ "sudo", "dnf", "install", "-y", rpm_path }, .{ .raw = .fromSeconds(300), .clock = .awake }, env, null) catch |err| {
        if (err == error.Cancelled) return;
        t.logLineFmt("   warning: msttcore-fonts could not be installed ({s})", .{@errorName(err)});
        return;
    };
    t.logLine("   msttcore-fonts installed");
}

fn installPackagesStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const d = distro_mod.detect(t.alloc, t.io) catch Distro{};
    t.logLineFmt("   detected distribution: {s} ({s})", .{ d.pretty_name, d.id });
    var missing: std.ArrayList([]const u8) = .empty;
    defer missing.deinit(t.alloc);
    for ([_][]const u8{ "wine", "winetricks", "wget", "curl", "tar", "jq" }) |dep| {
        if (commandMissing(t, dep)) try missing.append(t.alloc, dep);
    }
    if (commandMissing(t, "7z") and commandMissing(t, "unzip")) try missing.append(t.alloc, "7z or unzip");
    if (commandMissing(t, "unzstd") and commandMissing(t, "zstd")) try missing.append(t.alloc, "zstd");

    var env = try nonInteractiveEnv(t.alloc, rc);
    defer env.deinit();
    const sdk_present = if (!commandMissing(t, "dotnet")) dotnet_mod.dotnetSdkPath(t, rc) != null else false;

    if (d.family() == .apt) {
        if (usesOfficialUbuntuWine(&d)) {
            try installUbuntuOfficial(t, &env, sdk_present);
            _ = dotnet_mod.ensureDotnetSdk(t, rc);
            return;
        }
        const pikaos = std.mem.eql(u8, d.id, "pikaos") or std.mem.eql(u8, d.id, "pika");
        if (pikaos) {
            // Python install_pikaos_dependencies: remaining tools only — Wine
            // comes from WineHQ staging and winetricks is built from source
            // in the repository step (distro winetricks pulls the wrong Wine).
            t.logLine("   PikaOS: installing the remaining dependencies (winetricks is built from source)…");
            runSudo(t, &env, &.{ "sudo", "apt", "install", "-y", "wget", "curl", "p7zip-full", "tar", "jq", "zstd" }) catch |err| {
                if (err == error.Cancelled) return error.Cancelled;
                t.logLineFmt("   warning: remaining PikaOS dependencies could not be installed ({s})", .{@errorName(err)});
            };
            t.logLine("   remaining PikaOS dependencies installed");
            _ = dotnet_mod.ensureDotnetSdk(t, rc);
            return;
        }
        // WineHQ-family apt (Ubuntu < 24.04, Mint, Zorin, Pop, Debian): the
        // repository step installs Wine packages; here install the remaining
        // tools, exactly like the Python's remaining_packages list.
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(t.alloc);
        try argv.appendSlice(t.alloc, &.{ "sudo", "apt", "install", "-y", "winetricks", "wget", "curl", "tar", "jq", "zstd" });
        if (aptPackageAvailable(t, "p7zip-full")) {
            try argv.append(t.alloc, "p7zip-full");
        } else {
            try argv.append(t.alloc, "7zip");
        }
        if (!sdk_present and aptPackageAvailable(t, "dotnet-sdk-10.0")) try argv.append(t.alloc, "dotnet-sdk-10.0");
        try runPackageTransaction(t, &env, argv.items, sdk_present);
        t.logLine("   system dependencies installed");
        _ = dotnet_mod.ensureDotnetSdk(t, rc);
        return;
    }

    const argv = (try pkgs.installCommand(t.alloc, &d)) orelse {
        t.logLineFmt("   unsupported distribution {s}; install the packages manually:", .{d.id});
        if (try pkgs.adminInstallCommand(t.alloc, &d)) |cmd| t.logLineFmt("     {s}", .{cmd});
        return error.UnsupportedDistro;
    };
    t.logLineFmt("   installing dependencies with {s}", .{argv[1]});
    try runPackageTransaction(t, &env, argv, sdk_present);
    t.logLine("   system dependencies installed");
    if (std.mem.eql(u8, d.id, "fedora") or std.mem.eql(u8, d.id, "nobara")) {
        installMsttcoreFonts(t, &env);
    }
    if (std.mem.startsWith(u8, d.id, "opensuse") and !sdk_present) {
        t.logLine("   installing .NET SDK packages separately…");
        runSudo(t, &env, &.{ "sudo", "zypper", "install", "-y", "dotnet-sdk-10.0" }) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: dotnet-sdk-10.0 could not be installed ({s})", .{@errorName(err)});
        };
    }
    _ = dotnet_mod.ensureDotnetSdk(t, rc);
}

fn downloadSmall(t: *Task, url: []const u8, dest: []const u8) !void {
    t.logLineFmt("   downloading {s}", .{url});
    try fetch.download(t.alloc, t.io, url, dest, &t.cancel_flag, null);
}

fn installFileSudo(t: *Task, env: *const std.process.Environ.Map, src: []const u8, dest: []const u8) !void {
    try runSudo(t, env, &.{ "sudo", "install", "-D", "-m", "0644", src, dest });
}

/// `install_ubuntu_winehq_staging`: GPG key, sources file, i386 arch, apt
/// update, then the pinned winehq-staging package set when available.
fn setupWineHqStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const d = distro_mod.detect(t.alloc, t.io) catch Distro{};
    if (d.family() != .apt) {
        t.logLine("   not an apt-family distro — WineHQ repository setup skipped");
        return;
    }
    if (usesOfficialUbuntuWine(&d)) {
        t.logLine("   official Ubuntu Wine packages are used — WineHQ repository setup skipped");
        return;
    }
    const pikaos = std.mem.eql(u8, d.id, "pikaos") or std.mem.eql(u8, d.id, "pika");
    const codename = if (pikaos) "forky" else ubuntuCodename(&d);
    t.logLineFmt("   setting up WineHQ staging for {s} ({s})", .{ d.pretty_name, codename });

    var env = try nonInteractiveEnv(t.alloc, rc);
    defer env.deinit();

    try runSudo(t, &env, &.{ "sudo", "mkdir", "-pm755", "/etc/apt/keyrings" });
    if (pikaos) {
        // PikaOS: drop any stale WineHQ sources before writing the forky one.
        runSudo(t, &env, &.{ "sudo", "bash", "-c", "rm -f /etc/apt/sources.list.d/winehq-*.sources" }) catch {};
    }

    // key: download, dearmor as the user (binary key → ascii keyring), install
    const tmp_key = try std.fmt.allocPrint(t.alloc, "/tmp/aol-winehq-{s}.key", .{codename});
    const tmp_gpg = try std.fmt.allocPrint(t.alloc, "/tmp/aol-winehq-{s}.gpg", .{codename});
    defer Io.Dir.cwd().deleteFile(t.io, tmp_key) catch {};
    defer Io.Dir.cwd().deleteFile(t.io, tmp_gpg) catch {};
    try downloadSmall(t, "https://dl.winehq.org/wine-builds/winehq.key", tmp_key);
    try t.runCommandEnv(&.{ "gpg", "--batch", "--yes", "--dearmor", "-o", tmp_gpg, tmp_key }, .{ .raw = .fromSeconds(60), .clock = .awake }, &env, null);
    try installFileSudo(t, &env, tmp_gpg, "/etc/apt/keyrings/winehq-archive.key");
    t.logLine("   WineHQ GPG key added");

    // sources file: PikaOS is Debian-based and uses the Debian WineHQ tree
    const distro_path = if (pikaos) "debian" else "ubuntu";
    const src_url = try std.fmt.allocPrint(t.alloc, "https://dl.winehq.org/wine-builds/{s}/dists/{s}/winehq-{s}.sources", .{ distro_path, codename, codename });
    const tmp_sources = try std.fmt.allocPrint(t.alloc, "/tmp/aol-winehq-{s}.sources", .{codename});
    defer Io.Dir.cwd().deleteFile(t.io, tmp_sources) catch {};
    try downloadSmall(t, src_url, tmp_sources);
    const dest_sources = try std.fmt.allocPrint(t.alloc, "/etc/apt/sources.list.d/winehq-{s}.sources", .{codename});
    try installFileSudo(t, &env, tmp_sources, dest_sources);
    t.logLine("   WineHQ repository added");

    if (t.captureCommand(&.{ "sudo", "dpkg", "--add-architecture", "i386" }, .{ .raw = .fromSeconds(120), .clock = .awake }, &env)) |_| {} else |_| {
        t.logLine("   warning: adding i386 architecture failed");
    }
    try runSudo(t, &env, &.{ "sudo", "apt", "update" });

    const preferred = try preferredWineHqVersion(t.alloc, codename);
    var have_preferred = false;
    if (!pikaos) {
        if (t.captureCommand(&.{ "apt-cache", "madison", "winehq-staging" }, .{ .raw = .fromSeconds(30), .clock = .awake }, &env)) |out| {
            have_preferred = std.mem.indexOf(u8, out, preferred) != null;
        } else |_| {}
    }

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(t.alloc);
    try argv.appendSlice(t.alloc, &.{ "sudo", "apt", "install", "--install-recommends" });
    if (have_preferred) {
        t.logLineFmt("   pinning WineHQ staging to {s}", .{preferred});
        try argv.append(t.alloc, "--allow-downgrades");
        try argv.appendSlice(t.alloc, &.{ "-y", try std.fmt.allocPrint(t.alloc, "winehq-staging={s}", .{preferred}), try std.fmt.allocPrint(t.alloc, "wine-staging={s}", .{preferred}), try std.fmt.allocPrint(t.alloc, "wine-staging-amd64={s}", .{preferred}), try std.fmt.allocPrint(t.alloc, "wine-staging-i386:i386={s}", .{preferred}) });
    } else {
        t.logLine("   preferred WineHQ version unavailable — installing the latest winehq-staging");
        try argv.appendSlice(t.alloc, &.{ "-y", "winehq-staging" });
    }
    try runSudo(t, &env, argv.items);
    if (pikaos) {
        t.logLine("   installing remaining PikaOS dependencies…");
        runSudo(t, &env, &.{ "sudo", "apt", "install", "-y", "wget", "curl", "p7zip-full", "tar", "jq", "zstd" }) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: remaining dependencies could not be installed ({s})", .{@errorName(err)});
        };
        // PikaOS ships an old winetricks; install it from source like the Python.
        const wt_dir = "/tmp/aol-winetricks-src";
        Io.Dir.cwd().deleteTree(t.io, wt_dir) catch {};
        t.logLine("   installing winetricks from source…");
        t.runCommandEnv(&.{ "git", "clone", "https://github.com/Winetricks/winetricks", wt_dir }, .{ .raw = .fromSeconds(180), .clock = .awake }, &env, null) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: could not clone winetricks ({s})", .{@errorName(err)});
        };
        t.runCommandEnv(&.{ "sudo", "make", "install" }, .{ .raw = .fromSeconds(180), .clock = .awake }, &env, wt_dir) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            t.logLineFmt("   warning: could not install winetricks ({s})", .{@errorName(err)});
        };
        Io.Dir.cwd().deleteTree(t.io, wt_dir) catch {};
    }
    t.logLine("   WineHQ staging installed");
    log.info("WineHQ staging installed ({s}, codename {s})", .{ if (have_preferred) preferred else "latest", codename });
}

pub const steps = struct {
    pub const install_system_packages = task_mod.Step{
        .name = "Install system packages",
        .kind = .real,
        .expected_s = 300,
        .run = &installPackagesStep,
    };
    pub const setup_winehq = task_mod.Step{
        .name = "Set up WineHQ repository",
        .kind = .real,
        .expected_s = 120,
        .run = &setupWineHqStep,
    };
};

// ------------------------------------------------------------- tests -----

const testing = std.testing;

test "ubuntu codename mapping and official wine decision" {
    const ubuntu24 = Distro{ .id = "ubuntu", .version_id = "24.04", .version_codename = "noble" };
    try testing.expectEqualStrings("noble", ubuntuCodename(&ubuntu24));
    try testing.expect(usesOfficialUbuntuWine(&ubuntu24));

    const ubuntu22 = Distro{ .id = "ubuntu", .version_id = "22.04", .version_codename = "jammy" };
    try testing.expectEqualStrings("jammy", ubuntuCodename(&ubuntu22));
    try testing.expect(!usesOfficialUbuntuWine(&ubuntu22));

    // Mint 22 maps to noble but still uses WineHQ staging
    const mint22 = Distro{ .id = "linuxmint", .version_id = "22", .version_codename = "wilma" };
    try testing.expectEqualStrings("noble", ubuntuCodename(&mint22));
    try testing.expect(!usesOfficialUbuntuWine(&mint22));

    // Zorin 18 maps to noble; Zorin 17 maps to jammy
    const zorin18 = Distro{ .id = "zorin", .version_id = "18" };
    try testing.expectEqualStrings("noble", ubuntuCodename(&zorin18));
    const zorin17 = Distro{ .id = "zorin", .version_id = "17" };
    try testing.expectEqualStrings("jammy", ubuntuCodename(&zorin17));

    // unknown codename falls back to jammy
    const weird = Distro{ .id = "ubuntu", .version_id = "99.10", .version_codename = "plucky" };
    try testing.expectEqualStrings("jammy", ubuntuCodename(&weird));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("10.20~noble-1", try preferredWineHqVersion(arena.allocator(), "noble"));
}
