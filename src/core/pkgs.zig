//! Package-manager command construction — port of the installer's
//! `_distro_install_commands` / `admin_install_command` (app.md §2.6/§2.13).
//! Pure data + formatting, no I/O: the same command the Python builds is
//! built here, so `aol doctor` can show what it would run and the task
//! engine can execute it.

const std = @import("std");
const distro_mod = @import("../platform/distro.zig");

pub const Distro = distro_mod.Distro;

pub const Pkgs = struct {
    wine: []const u8 = "wine",
    winetricks: []const u8 = "winetricks",
    archive: []const u8 = "p7zip", // 7zip on zypper, p7zip-plugins on dnf
    dotnet: ?[]const u8 = "dotnet-sdk-10.0",
};

/// Optional .NET SDK packages that can conflict with each other or with an
/// already-installed SDK (Arch ships `dotnet-sdk` and `dotnet-sdk-10.0` as
/// conflicting packages). Package transactions must request at most one and
/// retry without them when needed.
pub fn isDotnetPackage(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "dotnet-sdk") or std.mem.startsWith(u8, arg, "dotnet-sdk-");
}

/// Copy of a package-manager argv with optional .NET SDK packages removed.
pub fn withoutDotnetPackages(alloc: std.mem.Allocator, argv: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    for (argv) |a| {
        if (isDotnetPackage(a)) continue;
        try out.append(alloc, a);
    }
    return out.toOwnedSlice(alloc);
}

/// The distro ids the Python installer keys on. Ubuntu/Mint/Zorin/Pop/Pika
/// go through the apt family path (WineHQ staging setup), not this table.
pub fn installCommand(alloc: std.mem.Allocator, d: *const Distro) !?[]const []const u8 {
    // argv slices are comptime constants; the allocator parameter is for
    // callers that later want distro-specific package lists assembled.
    _ = alloc;
    const id = d.id;
    const argv: []const []const u8 = argv_blk: {
        // arch family: pacman
        if (d.family() == .pacman) {
            break :argv_blk &.{
                "sudo",        "pacman", "-S", "--needed", "--noconfirm",
                "wine",        "winetricks", "wget", "curl", "p7zip",
                "tar",         "jq", "zstd", "dotnet-sdk-10.0",
            };
        }
        // fedora family: dnf
        if (d.family() == .rpm) {
            break :argv_blk &.{
                "sudo", "dnf", "install", "-y",
                "wine", "winetricks", "wget", "curl",
                "p7zip", "p7zip-plugins", "tar", "jq", "zstd", "dotnet-sdk-10.0",
            };
        }
        // opensuse: zypper — no dotnet in the bundled transaction: zypper
        // resolves the whole transaction as one unit, so a temporarily
        // unsatisfiable dotnet-sdk would fail the ENTIRE dependency install
        // (comment from install_dependencies, §2.6). .NET is installed
        // separately, best-effort.
        if (d.family() == .zypper) {
            break :argv_blk &.{
                "sudo", "zypper", "install", "-y",
                "wine", "winetricks", "wget", "curl",
                "7zip", "tar", "jq", "zstd",
            };
        }
        break :argv_blk &.{};
    };
    if (argv.len == 0) return null;
    _ = id;
    return argv;
}

/// The one command an administrator can run to install what the installer
/// needs, or null for an unknown distro (`admin_install_command`).
pub fn adminInstallCommand(alloc: std.mem.Allocator, d: *const Distro) !?[]const u8 {
    if (try installCommand(alloc, d)) |argv| {
        // shell-join, quoting as shlex.quote would
        var out: std.ArrayList(u8) = .empty;
        for (argv, 0..) |a, i| {
            if (i > 0) try out.append(alloc, ' ');
            if (needsQuote(a)) {
                try out.append(alloc, '\'');
                for (a) |c| {
                    try out.append(alloc, c);
                    if (c == '\'') try out.append(alloc, '\'');
                }
                try out.append(alloc, '\'');
            } else {
                try out.appendSlice(alloc, a);
            }
        }
        return out.items;
    }
    // Ubuntu-family fallback, verbatim from admin_install_command()
    if (d.family() == .apt) {
        return "sudo apt install wine winetricks wget curl p7zip-full tar jq zstd dotnet-sdk-10.0";
    }
    return null;
}

fn needsQuote(s: []const u8) bool {
    if (s.len == 0) return true;
    for (s) |c| {
        const safe = std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == '/';
        if (!safe) return true;
    }
    return false;
}

/// The dependencies the installer checks for (check_dependencies §2.6):
/// these commands must exist; either 7z or unzip satisfies the archive
/// slot; either zstd or unzstd satisfies zstd.
pub const check_deps = [_][]const u8{ "wine", "winetricks", "wget", "curl", "tar", "jq" };

pub fn checkDepsMissing(alloc: std.mem.Allocator, which_fn: *const fn ([]const u8) bool) ![][]const u8 {
    var missing: std.ArrayList([]const u8) = .empty;
    for (check_deps) |dep| {
        if (!which_fn(dep)) try missing.append(alloc, dep);
    }
    if (!which_fn("7z") and !which_fn("unzip")) try missing.append(alloc, "7z or unzip");
    if (!which_fn("unzstd") and !which_fn("zstd")) try missing.append(alloc, "zstd");
    return missing.toOwnedSlice(alloc);
}

// ------------------------------------------------------------- tests -----

const testing = std.testing;

test "package command per distro family" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const arch = Distro{ .id = "arch", .id_like = "arch" };
    const arch_cmd = (try installCommand(a, &arch)).?;
    try testing.expectEqualStrings("pacman", arch_cmd[1]);
    try testing.expectEqualStrings("dotnet-sdk-10.0", arch_cmd[arch_cmd.len - 1]);

    const fedora = Distro{ .id = "fedora" };
    const fed_cmd = (try installCommand(a, &fedora)).?;
    try testing.expectEqualStrings("dnf", fed_cmd[1]);
    try testing.expectEqualStrings("p7zip-plugins", fed_cmd[9]);

    const tumbleweed = Distro{ .id = "opensuse-tumbleweed", .id_like = "suse" };
    const zy_cmd = (try installCommand(a, &tumbleweed)).?;
    try testing.expectEqualStrings("zypper", zy_cmd[1]);
    // no dotnet bundled on zypper (transaction resolves as one unit)
    for (zy_cmd) |p| try testing.expect(std.mem.indexOf(u8, p, "dotnet") == null);
}

test "unknown distro yields null, ubuntu family falls back to apt" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const unknown = Distro{ .id = "bazzite", .id_like = "rpm fedora" };
    // bazzite is id_like fedora → rpm family still gets a dnf command
    try testing.expect((try installCommand(a, &unknown)) != null);

    const truly_unknown = Distro{ .id = "plan9" };
    try testing.expect((try installCommand(a, &truly_unknown)) == null);

    const ubuntu = Distro{ .id = "ubuntu" };
    const cmd = (try adminInstallCommand(a, &ubuntu)).?;
    try testing.expectEqualStrings(
        "sudo apt install wine winetricks wget curl p7zip-full tar jq zstd dotnet-sdk-10.0",
        cmd,
    );
}

test "admin command is shell-joined" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const arch = Distro{ .id = "cachyos", .id_like = "arch" };
    const cmd = (try adminInstallCommand(a, &arch)).?;
    try testing.expect(std.mem.startsWith(u8, cmd, "sudo pacman -S --needed --noconfirm"));
}

test "package commands request at most one non-conflicting .NET package" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const distros = [_]Distro{
        .{ .id = "arch", .id_like = "arch" },
        .{ .id = "cachyos", .id_like = "arch" },
        .{ .id = "fedora" },
        .{ .id = "opensuse-tumbleweed", .id_like = "suse" },
    };
    for (distros) |d| {
        const argv = (try installCommand(a, &d)).?;
        var dotnet_count: usize = 0;
        var has_generic = false;
        var has_versioned = false;
        for (argv) |arg| {
            if (!isDotnetPackage(arg)) continue;
            dotnet_count += 1;
            if (std.mem.eql(u8, arg, "dotnet-sdk")) has_generic = true else has_versioned = true;
        }
        try testing.expect(dotnet_count <= 1);
        try testing.expect(!(has_generic and has_versioned));
    }

    const arch = Distro{ .id = "arch", .id_like = "arch" };
    const arch_argv = (try installCommand(a, &arch)).?;
    const stripped = try withoutDotnetPackages(a, arch_argv);
    for (stripped) |arg| try testing.expect(!isDotnetPackage(arg));
    try testing.expect(std.mem.eql(u8, stripped[1], "pacman"));
}
