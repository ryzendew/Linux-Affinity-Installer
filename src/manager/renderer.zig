//! Wine's renderer setting: put back `renderer=vulkan` when a prefix has
//! lost it (port of renderer.py). Without it wined3d draws with OpenGL,
//! where Affinity's flyouts and tooltips have come up as black boxes. Only a
//! missing setting is put back; a chosen renderer ("gl") is left alone.
//!
//! The value goes straight into user.reg, and only while nothing runs in the
//! prefix: the wineserver holds the registry in memory and writes it back on
//! exit, overwriting an edit made under a live one.

const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;
const liveness = @import("liveness.zig");
const probe = @import("probe.zig");

pub const KEY = "Software\\\\Wine\\\\Direct3D";
pub const VALUE = "renderer";

fn sectionHeader(line: []const u8) ?[]const u8 {
    if (line.len == 0 or line[0] != '[') return null;
    const end = std.mem.indexOfScalar(u8, line, ']') orelse return null;
    if (end <= 1) return null;
    return line[1..end];
}

fn eqIgnoreCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// The prefix's renderer setting, or null if it has none.
pub fn rendererSetting(ctx: *const Ctx, prefix_in: []const u8) ?[]const u8 {
    const prefix = ctx.expandHome(prefix_in) catch return null;
    const reg_path = ctx.path("{s}/user.reg", .{prefix}) catch return null;
    const text = ctx.readFileOrNull(reg_path, 64 * 1024 * 1024) orelse return null;
    var inside = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (sectionHeader(line)) |header| {
            inside = eqIgnoreCase(header, KEY);
            continue;
        }
        if (!inside) continue;
        // ^"([^"]*)"="([^"]*)"
        if (line.len < 5 or line[0] != '"') continue;
        const q1 = std.mem.indexOfScalarPos(u8, line, 1, '"') orelse continue;
        const key = line[1..q1];
        if (!eqIgnoreCase(key, VALUE)) continue;
        if (q1 + 1 >= line.len or line[q1 + 1] != '=') continue;
        if (q1 + 2 >= line.len or line[q1 + 2] != '"') continue;
        const q2 = std.mem.indexOfScalarPos(u8, line, q1 + 3, '"') orelse continue;
        return ctx.alloc.dupe(u8, line[q1 + 3 .. q2]) catch null;
    }
    return null;
}

/// `_with_vulkan(text)`: user.reg with "renderer"="vulkan" in the Direct3D
/// key, added to the key if it is there and as a new key at the end if not.
/// Keeps the trailing-newline shape of the input.
pub fn withVulkan(alloc: std.mem.Allocator, text: []const u8, epoch_secs: i64) ![]const u8 {
    const value_line = "\"renderer\"=\"vulkan\"";
    // split without dropping trailing empty line exactly like text.split("\n")
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(alloc);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |ln| try lines.append(alloc, ln);

    for (lines.items, 0..) |line, i| {
        if (sectionHeader(line)) |h| {
            if (eqIgnoreCase(h, KEY)) {
                var j = i + 1;
                while (j < lines.items.len and std.mem.startsWith(u8, lines.items[j], "#")) j += 1;
                try lines.insert(alloc, j, value_line);
                return std.mem.join(alloc, "\n", lines.items);
            }
        }
    }
    const tail: []const u8 = if (std.mem.endsWith(u8, text, "\n")) "" else "\n";
    return std.fmt.allocPrint(alloc, "{s}{s}\n[{s}] {d}\n{s}\n", .{ text, tail, KEY, epoch_secs, value_line });
}

pub const QuietFn = *const fn (ctx: ?*anyopaque, prefix: []const u8) bool;

fn defaultQuiet(_: ?*anyopaque, prefix: []const u8) bool {
    // handled by caller path; kept for shape compatibility
    _ = prefix;
    return true;
}

fn restoreVulkanImpl(ctx: *const Ctx, prefix_in: []const u8, forced_state: ?[]const u8) !bool {
    const prefix = try ctx.expandHome(prefix_in);
    const reg_path = try ctx.path("{s}/user.reg", .{prefix});
    if (!ctx.fileExists(reg_path) or !probe.hasAffinity(ctx, prefix)) return false;
    if (rendererSetting(ctx, prefix) != null) return false;
    const state = if (forced_state) |s| s else (try liveness.scan(ctx, prefix, "/proc")).state();
    if (!std.mem.eql(u8, state, liveness.QUIET)) return false;

    const st = std.Io.Dir.cwd().statFile(ctx.io, reg_path, .{}) catch return false;
    const mode = st.permissions.toMode();
    const text = try ctx.readFile(reg_path, 64 * 1024 * 1024);
    const updated = try withVulkan(ctx.alloc, text, ctx.nowSecs());
    const tmp = try std.fmt.allocPrint(ctx.alloc, "{s}/.user.reg.aol-tmp", .{prefix});
    defer _ = ctx.removeFile(tmp);
    try ctx.writeFile(tmp, updated, mode);
    // Checked again just before the swap: a Wine started meanwhile writes
    // its own copy back when it exits, and that one would win anyway.
    const state2 = if (forced_state) |s| s else (try liveness.scan(ctx, prefix, "/proc")).state();
    if (!std.mem.eql(u8, state2, liveness.QUIET)) {
        _ = ctx.removeFile(tmp);
        return false;
    }
    try ctx.rename(tmp, reg_path);
    return true;
}

/// Set the renderer to Vulkan if the prefix has Affinity, nothing running in
/// it, and no renderer setting. Returns true when it changed the prefix.
pub fn restoreVulkan(ctx: *const Ctx, prefix: []const u8) !bool {
    return restoreVulkanImpl(ctx, prefix, null);
}

// ------------------------------------------------------------- tests -----

const testing = std.testing;

const HEADER = "WINE REGISTRY Version 2\n;; All keys relative to \\\\User\\\\S-1-5-21-0-0-0-1000\n\n#arch=win64\n";

fn setupPrefix(a: std.mem.Allocator, io: std.Io, root: []const u8) ![]const u8 {
    const ctx = Ctx{ .alloc = a, .io = io, .home = root, .environ = &.{} };
    const app = try std.fmt.allocPrint(a, "{s}/drive_c/Program Files/Affinity/Affinity", .{root});
    try ctx.makeDir(app);
    try ctx.writeFile(try std.fmt.allocPrint(a, "{s}/Affinity.exe", .{app}), "MZ", null);
    return root;
}

test "renderer: missing key added, existing key updated, chosen renderer kept" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const base = "/tmp/aol-renderer-test";
    const ctx = Ctx{ .alloc = a, .io = io, .home = base, .environ = &.{} };
    _ = ctx.removeTree(base);
    try ctx.makeDir(base);
    defer _ = ctx.removeTree(base);

    const p1 = try std.fmt.allocPrint(a, "{s}/p1", .{base});
    _ = try setupPrefix(a, io, p1);
    const reg1 = try std.fmt.allocPrint(a, "{s}/user.reg", .{p1});
    try ctx.writeFile(reg1, HEADER ++ "\n[Software\\\\Wine] 1\n\"Version\"=\"win11\"\n", null);
    try testing.expect(try restoreVulkanImpl(&ctx, p1, liveness.QUIET));
    try testing.expectEqualStrings("vulkan", rendererSetting(&ctx, p1).?);
    const text1 = try ctx.readFile(reg1, 1024 * 1024);
    try testing.expect(std.mem.startsWith(u8, text1, HEADER));
    try testing.expect(std.mem.indexOf(u8, text1, "\"Version\"=\"win11\"") != null);

    // value missing from an existing key is added after its # comment lines
    const p2 = try std.fmt.allocPrint(a, "{s}/p2", .{base});
    _ = try setupPrefix(a, io, p2);
    const reg2 = try std.fmt.allocPrint(a, "{s}/user.reg", .{p2});
    const orig2 = HEADER ++ "\n[Software\\\\Wine\\\\Direct3D] 1792152235\n#time=1dd5d666af3775a\n\"csmt\"=dword:00000001\n";
    try ctx.writeFile(reg2, orig2, null);
    try testing.expect(try restoreVulkanImpl(&ctx, p2, liveness.QUIET));
    const text2 = try ctx.readFile(reg2, 1024 * 1024);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text2, "[Software\\\\Wine\\\\Direct3D]"));
    try testing.expect(std.mem.indexOf(u8, text2, "#time=1dd5d666af3775a\n\"renderer\"=\"vulkan\"\n\"csmt\"") != null);

    // a chosen renderer is kept
    const p3 = try std.fmt.allocPrint(a, "{s}/p3", .{base});
    _ = try setupPrefix(a, io, p3);
    const reg3 = try std.fmt.allocPrint(a, "{s}/user.reg", .{p3});
    const orig3 = HEADER ++ "\n[Software\\\\Wine\\\\Direct3D] 1\n\"renderer\"=\"gl\"\n";
    try ctx.writeFile(reg3, orig3, null);
    try testing.expect(!try restoreVulkanImpl(&ctx, p3, liveness.QUIET));
    try testing.expectEqualStrings(orig3, try ctx.readFile(reg3, 1024 * 1024));

    // running prefix is not edited
    const p4 = try std.fmt.allocPrint(a, "{s}/p4", .{base});
    _ = try setupPrefix(a, io, p4);
    const reg4 = try std.fmt.allocPrint(a, "{s}/user.reg", .{p4});
    try ctx.writeFile(reg4, HEADER, null);
    try testing.expect(!try restoreVulkanImpl(&ctx, p4, liveness.RUNNING));
    try testing.expectEqualStrings(HEADER, try ctx.readFile(reg4, 1024 * 1024));

    // no affinity → untouched
    const p5 = try std.fmt.allocPrint(a, "{s}/p5", .{base});
    try ctx.makeDir(p5);
    const reg5 = try std.fmt.allocPrint(a, "{s}/user.reg", .{p5});
    try ctx.writeFile(reg5, HEADER, null);
    try testing.expect(!try restoreVulkanImpl(&ctx, p5, liveness.QUIET));
    try testing.expectEqualStrings(HEADER, try ctx.readFile(reg5, 1024 * 1024));

    // file mode preserved
    const p6 = try std.fmt.allocPrint(a, "{s}/p6", .{base});
    _ = try setupPrefix(a, io, p6);
    const reg6 = try std.fmt.allocPrint(a, "{s}/user.reg", .{p6});
    try ctx.writeFile(reg6, HEADER, 0o640);
    try testing.expect(try restoreVulkanImpl(&ctx, p6, liveness.QUIET));
    const st6 = try std.Io.Dir.cwd().statFile(io, reg6, .{});
    try testing.expectEqual(@as(u32, 0o640), st6.permissions.toMode() & 0o777);
}
