//! Golden-file fixtures ported from the Python tests' expectations:
//! distro tables (os-release + package-manager commands), Wine version
//! parsing / OpenCL deadlock range, and the font-registry patch output.
//!
//! Fixtures live in `tests/goldens/` so future refactors are checked against
//! the Python behaviour independently of the implementation details.

const std = @import("std");
const distro_mod = @import("../platform/distro.zig");
const pkgs = @import("pkgs.zig");
const commands = @import("../manager/commands.zig");
const gpucfg = @import("../apps/gpucfg.zig");
const fonts = @import("../apps/fonts.zig");

test "golden: distro os-release fixtures map to the Python command tables" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Fixture = struct { name: []const u8, text: []const u8 };
    const fixtures = [_]Fixture{
        .{ .name = "fedora", .text = @embedFile("golden_data/fedora.os-release") },
        .{ .name = "ubuntu", .text = @embedFile("golden_data/ubuntu.os-release") },
        .{ .name = "cachyos", .text = @embedFile("golden_data/cachyos.os-release") },
        .{ .name = "opensuse", .text = @embedFile("golden_data/opensuse.os-release") },
    };

    const golden = @embedFile("golden_data/distro_packages.golden");
    var lines = std.mem.splitScalar(u8, golden, '\n');
    var checked: usize = 0;
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \r\t");
        if (line.len == 0 or line[0] == '#') continue;
        var cols = std.mem.splitScalar(u8, line, '|');
        const fixture_name = cols.next() orelse return error.BadGolden;
        const want_id = cols.next() orelse return error.BadGolden;
        const want_family = cols.next() orelse return error.BadGolden;
        const want_cmd = cols.next() orelse return error.BadGolden;
        var found_text: ?[]const u8 = null;
        for (fixtures) |f| {
            if (std.mem.eql(u8, f.name, fixture_name)) found_text = f.text;
        }
        const text = found_text orelse return error.BadGolden;
        const d = try distro_mod.parse(a, std.testing.io, text);
        try std.testing.expectEqualStrings(want_id, d.id);
        try std.testing.expectEqualStrings(want_family, @tagName(d.family()));
        const cmd = (try pkgs.adminInstallCommand(a, &d)) orelse "";
        try std.testing.expectEqualStrings(want_cmd, cmd);
        checked += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), checked);
}

test "golden: Wine build version parsing and OpenCL deadlock range" {
    const golden = @embedFile("golden_data/versions.golden");
    var lines = std.mem.splitScalar(u8, golden, '\n');
    var checked: usize = 0;
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \r\t");
        if (line.len == 0 or line[0] == '#') continue;
        var cols = std.mem.splitScalar(u8, line, '|');
        const build = cols.next() orelse return error.BadGolden;
        const want_major = cols.next() orelse return error.BadGolden;
        const want_minor = cols.next() orelse return error.BadGolden;
        const want_deadlock = cols.next() orelse return error.BadGolden;
        const parsed = commands.wineBuildVersion(build);
        if (want_major.len == 0) {
            try std.testing.expect(parsed == null);
        } else {
            const p = parsed orelse return error.TestExpectedEqual;
            try std.testing.expectEqual(@as(u32, try std.fmt.parseInt(u32, want_major, 10)), p[0]);
            try std.testing.expectEqual(@as(u32, try std.fmt.parseInt(u32, want_minor, 10)), p[1]);
        }
        if (want_deadlock.len > 0) {
            const expected = std.mem.eql(u8, want_deadlock, "true");
            const version = if (parsed) |p|
                try std.fmt.allocPrint(std.testing.allocator, "{d}.{d}", .{ p[0], p[1] })
            else
                "";
            defer if (parsed != null) std.testing.allocator.free(version);
            try std.testing.expectEqual(expected, gpucfg.wineDeadlocksOnOpencl(version));
        }
        checked += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), checked);
}

test "golden: font registry patch matches the fixture bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const add = [_]fonts.Add{
        .{ .name = "Arial Bold (TrueType)", .file = "arialbd.ttf" },
        .{ .name = "Z\"q\\x", .file = "quote\\test.ttf" },
    };
    const removals = [_]fonts.Removal{
        .{ .key = 1, .names = try a.dupe([]const u8, &.{ "B Font (TrueType)", "A Font (TrueType)" }) },
        .{ .key = 2, .names = try a.dupe([]const u8, &.{"Ext Foreign"}) },
    };
    const patch = try fonts.fontRegistryPatch(a, add[0..], removals[0..]);
    const expected = @embedFile("golden_data/font_registry_patch.golden");
    try std.testing.expectEqualStrings(expected, patch);
}
