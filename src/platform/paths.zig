//! Install paths (§2.1). The install dir defaults to ~/.AffinityLinux and
//! can be overridden with AFFINITY_INSTALL_DIR — the Python installer honours
//! the same variable, and tests use it to point tasks at a throwaway prefix.

const std = @import("std");

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

/// Executable path. AppRun invokes the dynamic loader directly with
/// --library-path (so LD_LIBRARY_PATH stays out of child processes), which
/// makes /proc/self/exe point at ld.so; it exports AOL_APPIMAGE_EXE with the
/// real binary path so logs, assets and checkout lookups still resolve.
pub fn executablePath(io: std.Io, buf: []u8) !usize {
    if (getenv("AOL_APPIMAGE_EXE")) |z| {
        const p = std.mem.span(z);
        if (p.len > 0 and p.len <= buf.len) {
            @memcpy(buf[0..p.len], p);
            return p.len;
        }
    }
    return std.process.executablePath(io, buf);
}

/// Read one variable out of the raw POSIX environment block. Returns a
/// dupe; null when unset or empty.
pub fn envValue(alloc: std.mem.Allocator, entries: []const [*:0]const u8, key: []const u8) ?[]const u8 {
    for (entries) |entry| {
        const s = std.mem.span(entry);
        if (std.mem.startsWith(u8, s, key) and s.len > key.len and s[key.len] == '=') {
            return alloc.dupe(u8, s[key.len + 1 ..]) catch null;
        }
    }
    return null;
}

/// Trim an environment override and expand a leading `~` (Python's
/// override_install_dir/override_installer_file: .strip() + expanduser()).
pub fn expandUserPath(alloc: std.mem.Allocator, raw: []const u8, home: []const u8) ?[]const u8 {
    const v = std.mem.trim(u8, raw, " \t\r\n");
    if (v.len == 0) return null;
    if (v[0] == '~') {
        if (v.len == 1 or v[1] == '/') {
            if (home.len == 0 or std.mem.eql(u8, home, "~")) return alloc.dupe(u8, v) catch null;
            return std.fmt.allocPrint(alloc, "{s}{s}", .{ home, v[1..] }) catch null;
        }
    }
    return alloc.dupe(u8, v) catch null;
}

/// The install dir: AFFINITY_INSTALL_DIR if set, else ~/.AffinityLinux.
pub fn installDir(alloc: std.mem.Allocator, entries: []const [*:0]const u8, home: []const u8) ![]const u8 {
    if (envValue(alloc, entries, "AFFINITY_INSTALL_DIR")) |v| {
        if (expandUserPath(alloc, v, home)) |p| return p;
    }
    if (home.len == 0 or std.mem.eql(u8, home, "~")) return error.NoHome;
    return std.fmt.allocPrint(alloc, "{s}/.AffinityLinux", .{home});
}

/// `_load_persisted_install_location`: ~/.config/AffinityOnLinux/install_location
/// remembers a custom folder across restarts. An explicit AFFINITY_INSTALL_DIR
/// wins over the remembered one, exactly like the Python's forced override.
pub fn persistedInstallLocation(alloc: std.mem.Allocator, io: std.Io, home: []const u8) ?[]const u8 {
    if (home.len == 0 or std.mem.eql(u8, home, "~")) return null;
    const cfg = std.fmt.allocPrint(alloc, "{s}/.config/AffinityOnLinux/install_location", .{home}) catch return null;
    defer alloc.free(cfg);
    const data = std.Io.Dir.cwd().readFileAlloc(io, cfg, alloc, .limited(4096)) catch return null;
    defer alloc.free(data);
    const trimmed = std.mem.trim(u8, data, " \t\r\n");
    if (trimmed.len == 0) return null;
    return alloc.dupe(u8, trimmed) catch null;
}

/// IO-aware install dir: env override → saved custom location → default.
pub fn installDirIo(alloc: std.mem.Allocator, io: std.Io, entries: []const [*:0]const u8, home: []const u8) ![]const u8 {
    if (envValue(alloc, entries, "AFFINITY_INSTALL_DIR")) |v| {
        if (expandUserPath(alloc, v, home)) |p| return p;
    }
    if (persistedInstallLocation(alloc, io, home)) |saved| return saved;
    if (home.len == 0 or std.mem.eql(u8, home, "~")) return error.NoHome;
    return std.fmt.allocPrint(alloc, "{s}/.AffinityLinux", .{home});
}

/// `_save_install_location`: remember a custom folder. Returns error so the
/// caller can warn; creates the config directory.
pub fn saveInstallLocation(alloc: std.mem.Allocator, io: std.Io, home: []const u8, directory: []const u8) !void {
    if (home.len == 0 or std.mem.eql(u8, home, "~")) return error.NoHome;
    const cfg = try std.fmt.allocPrint(alloc, "{s}/.config/AffinityOnLinux/install_location", .{home});
    defer alloc.free(cfg);
    if (std.fs.path.dirname(cfg)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    const f = try std.Io.Dir.cwd().createFile(io, cfg, .{ .truncate = true });
    defer f.close(io);
    try f.writeStreamingAll(io, directory);
}

/// `_clear_persisted_install_location`.
pub fn clearInstallLocation(alloc: std.mem.Allocator, io: std.Io, home: []const u8) void {
    if (home.len == 0 or std.mem.eql(u8, home, "~")) return;
    const cfg = std.fmt.allocPrint(alloc, "{s}/.config/AffinityOnLinux/install_location", .{home}) catch return;
    defer alloc.free(cfg);
    std.Io.Dir.cwd().deleteFile(io, cfg) catch {};
}

test "installDir override and default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const none = [_][*:0]const u8{};
    const d1 = try installDir(a, &none, "/home/tester");
    try std.testing.expectEqualStrings("/home/tester/.AffinityLinux", d1);

    const some = [_][*:0]const u8{ "PATH=/bin", "AFFINITY_INSTALL_DIR=/tmp/throwaway" };
    const d2 = try installDir(a, &some, "/home/tester");
    try std.testing.expectEqualStrings("/tmp/throwaway", d2);

    // empty override falls back to the default
    const empty = [_][*:0]const u8{"AFFINITY_INSTALL_DIR="};
    const d3 = try installDir(a, &empty, "/home/tester");
    try std.testing.expectEqualStrings("/home/tester/.AffinityLinux", d3);
}


test "expandUserPath trims and expands tilde" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/home/tester/.AffinityLinux", expandUserPath(a, "  ~/.AffinityLinux \n", "/home/tester").?);
    try std.testing.expectEqualStrings("/home/tester", expandUserPath(a, "~", "/home/tester").?);
    try std.testing.expectEqualStrings("/tmp/scratch", expandUserPath(a, " /tmp/scratch ", "/home/tester").?);
    try std.testing.expect(expandUserPath(a, "   ", "/home/tester") == null);
    const envs = [_][*:0]const u8{ "AFFINITY_INSTALL_DIR=  ~/CustomPrefix  " };
    const got = try installDir(a, &envs, "/home/tester");
    try std.testing.expectEqualStrings("/home/tester/CustomPrefix", got);
}
