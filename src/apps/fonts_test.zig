//! Tests split out from src/apps/fonts.zig.

const std = @import("std");
const testing = std.testing;
const mod = @import("fonts.zig");

const task_mod = @import("../core/task.zig");
const reg_mod = @import("../wine/reg.zig");
const provision = @import("../wine/provision.zig");
const winetricks_mod = @import("../wine/winetricks.zig");
const fetch = @import("../net/fetch.zig");
const pins = @import("../platform/pins.zig");
const log = @import("../core/applog.zig");
const parse = @import("fonts/parse.zig");
const registry = @import("fonts/registry.zig");
const verb_mod = @import("fonts/verb.zig");
const repair = @import("fonts/repair.zig");
const resolvePath = mod.resolvePath;
const decodeMacRoman = mod.decodeMacRoman;
const appendCp = mod.appendCp;
const decodeUtf16Be = mod.decodeUtf16Be;
const be32 = mod.be32;
const be16 = mod.be16;
const font_keys_64 = mod.font_keys_64;
const external_fonts_key = mod.external_fonts_key;
const font_file_suffixes = mod.font_file_suffixes;
const fontFullName = mod.fontFullName;
const foreignWineFont = mod.foreignWineFont;
const esc = mod.esc;
const sortStrings = mod.sortStrings;
const hasFontSuffix = mod.hasFontSuffix;
const baseName = mod.baseName;
const lowerName = mod.lowerName;
const finishRemovals = mod.finishRemovals;
const Pair = mod.Pair;
const Add = mod.Add;
const Removal = mod.Removal;
const Plan = mod.Plan;
const planFontRegistryRepair = mod.planFontRegistryRepair;
const fontRegistryPatch = mod.fontRegistryPatch;
const writeUtf16RegPatch = mod.writeUtf16RegPatch;
const prefixTempDir = mod.prefixTempDir;
const appendWinetricksLog = mod.appendWinetricksLog;
const winetricksCacheDir = mod.winetricksCacheDir;
const cacheIsGood = mod.cacheIsGood;
const doInstallFontVerb = mod.doInstallFontVerb;
const findExecutable = mod.findExecutable;
const FontPair = mod.FontPair;
const Package = mod.Package;
const VerbDef = mod.VerbDef;
const corefonts_def = mod.corefonts_def;
const tahoma_def = mod.tahoma_def;
const defsFor = mod.defsFor;
const installFontVerb = mod.installFontVerb;
const wildcardMatches = mod.wildcardMatches;
const repairInner = mod.repairInner;
const repairStepFn = mod.repairStepFn;
const repairFontRegistrations = mod.repairFontRegistrations;
const verbsLogged = mod.verbsLogged;
const steps = mod.steps;
const Io = std.Io;
const RunCtx = provision.RunCtx;
const Clock = std.Io.Clock;

test "fontFullName parses a synthetic TTF" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const dir = "/tmp/aol-font-test";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().createDirPath(io, dir);

    // one 'name' table record: platform 3, encoding 1, language 0x409,
    // nameID 4, one UTF-16BE string "Tahoma Bold"
    const full = "Tahoma Bold";
    var data: std.ArrayList(u8) = .empty;
    try data.appendSlice(a, &.{ 0, 1, 0, 0 }); // sfnt version
    try data.appendSlice(a, &.{ 0, 1 }); // numTables
    try data.appendSlice(a, &.{ 0, 0, 0, 0, 0, 0 }); // searchRange/entrySelector/rangeShift
    try data.appendSlice(a, "name"); // tag (record starts at byte 12)
    try data.appendSlice(a, &.{ 0, 0, 0, 0 }); // checksum
    const name_off: u16 = 28; // 12 + one 16-byte record
    try data.appendSlice(a, &.{ 0, 0, 0, @intCast(name_off) }); // table offset
    const rec_total: u16 = 6 + 12; // header + 1 record; strings live here
    try data.appendSlice(a, &.{ 0, 0, @intCast(rec_total >> 8), @intCast(rec_total & 0xFF) }); // length
    const str_len: u16 = @intCast(2 * full.len);
    try data.appendSlice(a, &.{ 0, 0, 0, 1, 0, @intCast(rec_total) }); // format, count, stringOffset
    try data.appendSlice(a, &.{ 0, 3, 0, 1, 0x04, 0x09, 0, 4, @intCast(str_len >> 8), @intCast(str_len & 0xFF), 0, 0 });
    for (full) |ch| {
        const c: u16 = ch;
        try data.appendSlice(a, &.{ @intCast(c >> 8), @intCast(c & 0xFF) });
    }
    const path = try std.fmt.allocPrint(a, "{s}/test.ttf", .{dir});
    {
        const f = try Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, data.items);
    }
    try std.testing.expectEqualStrings("Tahoma Bold", fontFullName(a, io, path).?);
    // O Rodríguez style fallback: no table at all → null
    {
        const f2 = try Io.Dir.cwd().createFile(io, dir ++ "/empty.ttf", .{ .truncate = true });
        f2.close(io);
    }
    try std.testing.expect(fontFullName(a, io, dir ++ "/empty.ttf") == null);
    Io.Dir.cwd().deleteTree(io, dir) catch {};
}

test "foreignWineFont: Z: drive, wine-fonts folder, own-dir epsilon" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // not a Z: path at all
    try std.testing.expect(!foreignWineFont(a, "C:\\foo\\x.ttf", "/wine"));
    // host font (normal Wine integration): not foreign
    try std.testing.expect(!foreignWineFont(a, "Z:\\usr\\share\\fonts\\Noto.ttf", "/wine"));
    // another Wine's folder
    try std.testing.expect(foreignWineFont(a, "Z:\\opt\\other-wine\\share\\wine\\fonts\\mingliu.ttc", "/this/is/own/path"));
    // our own Wine's folder (both resolve on this machine: /usr exists)
    try std.testing.expect(!foreignWineFont(a, "Z:\\usr\\share\\wine\\fonts\\arial.ttf", "/usr"));
}

test "planFontRegistryRepair + patch golden" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const dir = "/tmp/aol-font-plan";
    const fonts_dir = dir ++ "/Fonts";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().createDirPath(io, fonts_dir);
    // two font files: one registered under both keys (skipped), one
    // registered under a single key (kept name), one unregistered (name
    // parsed fontFullName — reuse a registered name trick: make it fail
    // and skip), plus a foreign registration to remove.
    {
        const f = try Io.Dir.cwd().createFile(io, fonts_dir ++ "/arialbd.ttf", .{ .truncate = true });
        f.close(io);
        const f2 = try Io.Dir.cwd().createFile(io, fonts_dir ++ "/comic.ttf", .{ .truncate = true });
        f2.close(io);
    }
    const reg0 = [_]Pair{
        .{ .name = "Arial Bold (TrueType)", .data = "Z:\\fonts\\arialbd.ttf" },
        .{ .name = "@Microsoft YaHei (TrueType)", .data = "Z:\\opt\\tkg\\share\\wine\\fonts\\msyh.ttc" },
        .{ .name = "Dash Foreign (TrueType)", .data = "Z:\\usr\\share\\wine\\fonts\\foreign.ttf" },
    };
    const reg1 = [_]Pair{
        .{ .name = "Arial Bold (TrueType)", .data = "Z:\\fonts\\arialbd.ttf" },
    };
    const external = [_]Pair{.{ .name = "Ext Foreign", .data = "z:/other/share/wine/fonts/x.ttf" }};

    const plan = try planFontRegistryRepair(a, io, fonts_dir, .{ reg0[0..], reg1[0..] }, external[0..], "/this/is/own");

    // arialbd.ttf is in both keys → skipped; comic.ttf is unregistered and
    // its name parse fails (empty file) → skipped; removals: both foreign
    // entries in key 1 (one isn't Z:), none in key 0... wait — '@Microsoft
    // YaHei' and the en-dash Foreign both point into another wine's folder:
    // both removed. External: removed.
    try std.testing.expectEqual(@as(usize, 0), plan.add.len);
    var removed_names: usize = 0;
    for (plan.remove) |r| removed_names += r.names.len;
    try std.testing.expectEqual(@as(usize, 3), removed_names);
    // External Fonts removal present
    var has_external = false;
    for (plan.remove) |r| has_external = has_external or r.key == 2;
    try std.testing.expect(has_external);

    // golden patch
    const add = [_]Add{
        .{ .name = "Arial Bold (TrueType)", .file = "arialbd.ttf" },
        .{ .name = "Z\"q\\x", .file = "quote\\test.ttf" },
    };
    const removals = [_]Removal{
        .{ .key = 1, .names = try a.dupe([]const u8, &.{ "B Font (TrueType)", "A Font (TrueType)" }) },
        .{ .key = 2, .names = try a.dupe([]const u8, &.{"Ext Foreign"}) },
    };
    const patch = try fontRegistryPatch(a, add[0..], removals[0..]);
    const expected =
        "Windows Registry Editor Version 5.00\r\n" ++
        "\r\n" ++
        "[HKEY_LOCAL_MACHINE\\Software\\Microsoft\\Windows NT\\CurrentVersion\\Fonts]\r\n" ++
        "\"Arial Bold (TrueType)\"=\"arialbd.ttf\"\r\n" ++
        "\"Z\\\"q\\\\x\"=\"quote\\\\test.ttf\"\r\n" ++
        "\r\n" ++
        "[HKEY_LOCAL_MACHINE\\Software\\Microsoft\\Windows\\CurrentVersion\\Fonts]\r\n" ++
        "\"Arial Bold (TrueType)\"=\"arialbd.ttf\"\r\n" ++
        "\"Z\\\"q\\\\x\"=\"quote\\\\test.ttf\"\r\n" ++
        "\"A Font (TrueType)\"=-\r\n" ++
        "\"B Font (TrueType)\"=-\r\n" ++
        "\r\n" ++
        "[HKEY_CURRENT_USER\\Software\\Wine\\Fonts\\External Fonts]\r\n" ++
        "\"Ext Foreign\"=-\r\n" ++
        "\r\n";
    try std.testing.expectEqualStrings(expected, patch);
    Io.Dir.cwd().deleteTree(io, dir) catch {};
}

test "wildcardMatches" {
    try std.testing.expect(wildcardMatches("Arial*.TTF", "ArialBD.ttf"));
    try std.testing.expect(wildcardMatches("cour*.ttf", "Courier.ttf"));
    try std.testing.expect(!wildcardMatches("Verdana*.TTF", "Times.ttf"));
    try std.testing.expect(wildcardMatches("Webdings.TTF", "webdings.ttf"));
    try std.testing.expect(wildcardMatches("*.TTF", "anything.ttf"));
    try std.testing.expect(!wildcardMatches("Impact.TTF", "Impactx.ttf"));
}

test "utf16 patch round trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const path = "/tmp/aol-u16.reg";
    try writeUtf16RegPatch(a, io, path, "Windows Registry Editor Version 5.00\r\n\"X\"=\"Y\"\r\n");
    const back = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(256));
    try std.testing.expectEqual(@as(u8, 0xFF), back[0]);
    try std.testing.expectEqual(@as(u8, 0xFE), back[1]);
    // "W" = 0x57: little-endian 57 00
    try std.testing.expectEqual(@as(u8, 0x57), back[2]);
    try std.testing.expectEqual(@as(u8, 0x00), back[3]);
    Io.Dir.cwd().deleteFile(io, path) catch {};
}
