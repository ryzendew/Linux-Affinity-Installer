//! Font registry model: plan the repair and build/apply the .reg patch.

const std = @import("std");
const Io = std.Io;
const reg_mod = @import("../../wine/reg.zig");
const task_mod = @import("../../core/task.zig");
const provision = @import("../../wine/provision.zig");
const parse = @import("parse.zig");
const log = @import("../../core/applog.zig");

const Ref = struct { key: usize, name: []const u8 };
const Bucket = struct { file: []const u8, refs: std.ArrayList(Ref) };

/// What to add and remove. Touches nothing.
///
/// `registered` is one value list per font_keys_64 entry, `external` the
/// External Fonts values. A font file already registered under any name is
/// left as it is: the name is only made up when there is no registration
/// at all. Everything it allocates comes from `alloc`.
// ------------------------------------------- font_registry_patch ---------

/// The .reg text that applies a plan: additions to both 64-bit keys,
/// removals where they were found. CRLF line endings, like regedit writes.
// ----------------------------------------------- patch files on disk -----

/// A .reg patch written as UTF-16LE with BOM — how regedit reads them.
/// `prefix_temp_dir`: the prefix's C:\windows\temp as a host path, created
/// if missing. Wine names the folder "temp". Host file names are
/// case-sensitive and Wine's are not, so a second "Temp" beside it is what
/// Wine opens for C:\windows\Temp, while winetricks writes its .reg files
/// into "temp". The direct font install once created that "Temp", and every
/// winetricks registry change after it failed with "file not found":
/// vcrun2022's and msxml's DLL overrides and renderer=vulkan were never
/// set, and Affinity crashed on Wine's own C++ runtime. A stray copy in
/// another case is folded back into "temp" and removed.
// --------------------------------------------- direct font installs ------


const RunCtx = provision.RunCtx;
const fontFullName = parse.fontFullName;
const foreignWineFont = parse.foreignWineFont;
const font_keys_64 = parse.font_keys_64;
const external_fonts_key = parse.external_fonts_key;
const font_file_suffixes = parse.font_file_suffixes;

pub const Pair = reg_mod.RegEntry;
pub const Add = struct { name: []const u8, file: []const u8 };
pub const Removal = struct { key: usize, names: [][]const u8 };
pub const Plan = struct { add: []Add, remove: []Removal };


pub fn planFontRegistryRepair(
    alloc: std.mem.Allocator,
    io: Io,
    fonts_dir: []const u8,
    registered: [2][]const Pair,
    external: []const Pair,
    own_wine_dir: []const u8,
) !Plan {
    var by_file: std.ArrayList(Bucket) = .empty;
    defer {
        for (by_file.items) |*e| {
            e.refs.deinit(alloc);
            alloc.free(e.file);
        }
        by_file.deinit(alloc);
    }
    for (0..2) |key_i| {
        for (registered[key_i]) |p| {
            const lower = try lowerName(alloc, baseName(p.data));
            var slot: ?usize = null;
            for (by_file.items, 0..) |e, si| {
                if (std.mem.eql(u8, e.file, lower)) {
                    slot = si;
                    break;
                }
            }
            if (slot == null) {
                try by_file.append(alloc, .{ .file = lower, .refs = .empty });
                slot = by_file.items.len - 1;
            } else {
                alloc.free(lower);
            }
            try by_file.items[slot.?].refs.append(alloc, .{ .key = key_i, .name = p.name });
        }
    }

    var add: std.ArrayList(Add) = .empty;
    errdefer add.deinit(alloc);

    // every .ttf/.otf in the prefix's Fonts folder
    var files: std.ArrayList([]const u8) = .empty;
    defer {
        for (files.items) |f| alloc.free(f);
        files.deinit(alloc);
    }
    var dir = Io.Dir.openDirAbsolute(io, fonts_dir, .{ .iterate = true }) catch return .{
        .add = try add.toOwnedSlice(alloc),
        .remove = try finishRemovals(alloc, registered, external, own_wine_dir),
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .directory or entry.kind == .sym_link) continue;
        if (!hasFontSuffix(entry.name)) continue;
        try files.append(alloc, try alloc.dupe(u8, entry.name));
    }
    sortStrings(files.items);

    for (files.items) |fname| {
        // the refs for this file (name lowercased, like the plan keys)
        var keys_have = [_]bool{ false, false };
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(alloc);
        var flbuf: [256]u8 = undefined;
        if (fname.len > flbuf.len) continue;
        const flow = std.ascii.lowerString(&flbuf, fname);
        for (by_file.items) |e| {
            if (!std.mem.eql(u8, e.file, flow[0..fname.len])) continue;
            for (e.refs.items) |r| {
                keys_have[r.key] = true;
                try names.append(alloc, r.name);
            }
        }
        if (keys_have[0] and keys_have[1]) continue; // registered under both keys
        if (names.items.len > 0) {
            // keep the existing registration name (first sorted)
            var chosen = names.items[0];
            for (names.items) |nm| {
                if (std.mem.order(u8, nm, chosen) == .lt) chosen = nm;
            }
            // the plan outlives `files`, whose strings are freed on return —
            // the add entries need their own copies
            try add.append(alloc, .{
                .name = chosen,
                .file = try alloc.dupe(u8, fname),
            });
        } else {
            const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ fonts_dir, fname });
            const full = fontFullName(alloc, io, path) orelse continue;
            const reg_name = try std.fmt.allocPrint(alloc, "{s} (TrueType)", .{full});
            try add.append(alloc, .{
                .name = reg_name,
                .file = try alloc.dupe(u8, fname),
            });
        }
    }

    return .{
        .add = try add.toOwnedSlice(alloc),
        .remove = try finishRemovals(alloc, registered, external, own_wine_dir),
    };
}


pub fn finishRemovals(
    alloc: std.mem.Allocator,
    registered: [2][]const Pair,
    external: []const Pair,
    own_wine_dir: []const u8,
) ![]Removal {
    var remove: std.ArrayList(Removal) = .empty;
    for (0..2) |key_i| {
        var names: std.ArrayList([]const u8) = .empty;
        for (registered[key_i]) |p| {
            if (foreignWineFont(alloc, p.data, own_wine_dir)) {
                try names.append(alloc, try alloc.dupe(u8, p.name));
            }
        }
        if (names.items.len > 0) try remove.append(alloc, .{ .key = key_i, .names = try names.toOwnedSlice(alloc) });
    }
    var names: std.ArrayList([]const u8) = .empty;
    for (external) |p| {
        if (foreignWineFont(alloc, p.data, own_wine_dir)) {
            try names.append(alloc, try alloc.dupe(u8, p.name));
        }
    }
    if (names.items.len > 0) try remove.append(alloc, .{ .key = 2, .names = try names.toOwnedSlice(alloc) });
    return remove.toOwnedSlice(alloc);
}


pub fn lowerName(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    const dup = try alloc.dupe(u8, name[0..@min(name.len, 256)]);
    _ = std.ascii.lowerString(dup[0..dup.len], dup[0..dup.len]);
    return dup;
}


pub fn baseName(data: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfAny(u8, data, "\\/");
    return if (slash) |s| data[s + 1 ..] else data;
}


pub fn hasFontSuffix(name: []const u8) bool {
    if (name.len < 4) return false;
    for (font_file_suffixes) |s| {
        const lext = name[name.len - 4 ..];
        if ((lext[0] | 32) == s[0] and (lext[1] | 32) == s[1] and
            (lext[2] | 32) == s[2] and (lext[3] | 32) == s[3]) return true;
    }
    return false;
}


pub fn sortStrings(items: [][]const u8) void {
    std.mem.sort([]const u8, items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
}


pub fn fontRegistryPatch(alloc: std.mem.Allocator, add: []const Add, remove: []const Removal) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "Windows Registry Editor Version 5.00\r\n\r\n");

    for (font_keys_64, 0..) |key, key_i| {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(alloc);
        // additions sorted by name
        const sorted = try alloc.dupe(Add, add);
        defer alloc.free(sorted);
        std.mem.sort(Add, sorted, {}, struct {
            fn lt(_: void, a: Add, b: Add) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lt);
        for (sorted) |a| {
            const en = esc(alloc, a.name) catch continue;
            const ef = esc(alloc, a.file) catch continue;
            try body.print(alloc, "\"{s}\"=\"{s}\"\r\n", .{ en, ef });
        }
        for (remove) |r| {
            if (r.key != key_i) continue;
            const sorted_r = try alloc.dupe([]const u8, r.names);
            defer alloc.free(sorted_r);
            std.mem.sort([]const u8, sorted_r, {}, struct {
                fn lt(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            }.lt);
            for (sorted_r) |nm| {
                const en = esc(alloc, nm) catch continue;
                try body.print(alloc, "\"{s}\"=-\r\n", .{en});
            }
        }
        if (body.items.len > 0) {
            const fk = fullKeyName(alloc, key) catch continue;
            try out.print(alloc, "[{s}]\r\n", .{fk});
            try out.appendSlice(alloc, body.items);
            try out.appendSlice(alloc, "\r\n");
        }
    }
    // External Fonts key: removals only
    for (remove) |r| {
        if (r.key != 2) continue;
        const sorted_r = try alloc.dupe([]const u8, r.names);
        defer alloc.free(sorted_r);
        std.mem.sort([]const u8, sorted_r, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        const fk = fullKeyName(alloc, external_fonts_key) catch continue;
        try out.print(alloc, "[{s}]\r\n", .{fk});
        for (sorted_r) |nm| {
            const en = esc(alloc, nm) catch continue;
            try out.print(alloc, "\"{s}\"=-\r\n", .{en});
        }
        try out.appendSlice(alloc, "\r\n");
    }

    return out.toOwnedSlice(alloc);
}


pub fn esc(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |ch| {
        switch (ch) {
            '\\' => try out.appendSlice(alloc, "\\\\"),
            '"' => try out.appendSlice(alloc, "\\\""),
            else => try out.append(alloc, ch),
        }
    }
    return out.toOwnedSlice(alloc);
}


fn fullKeyName(alloc: std.mem.Allocator, key: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, key, "HKLM\\")) {
        return std.fmt.allocPrint(alloc, "HKEY_LOCAL_MACHINE\\{s}", .{key[5..]});
    }
    if (std.mem.startsWith(u8, key, "HKCU\\")) {
        return std.fmt.allocPrint(alloc, "HKEY_CURRENT_USER\\{s}", .{key[5..]});
    }
    return alloc.dupe(u8, key);
}


pub fn writeUtf16RegPatch(alloc: std.mem.Allocator, io: Io, path: []const u8, text: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, &.{ 0xFF, 0xFE }); // BOM
    var i: usize = 0;
    while (i < text.len) {
        const cp_len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            try out.appendSlice(alloc, &.{ 0xFD, 0xFF }); // U+FFFD little-endian
            i += 1;
            continue;
        };
        if (i + cp_len > text.len) break;
        const cp = std.unicode.utf8Decode(text[i .. i + cp_len]) catch {
            try out.appendSlice(alloc, &.{ 0xFD, 0xFF });
            i += 1;
            continue;
        };
        const u: u32 = cp;
        if (u >= 0x10000) {
            const v = u - 0x10000;
            const hi: u16 = @intCast(0xD800 + (v >> 10));
            const lo: u16 = @intCast(0xDC00 + (v & 0x3FF));
            try out.appendSlice(alloc, &.{
                @intCast(hi & 0xFF), @intCast(hi >> 8), @intCast(lo & 0xFF), @intCast(lo >> 8),
            });
        } else {
            try out.appendSlice(alloc, &.{ @intCast(u & 0xFF), @intCast(u >> 8) });
        }
        i += cp_len;
    }
    const f = try Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer f.close(io);
    try f.writeStreamingAll(io, out.items);
}


pub fn prefixTempDir(alloc: std.mem.Allocator, io: Io, prefix: []const u8) ![]const u8 {
    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const windows = std.fmt.bufPrint(&wbuf, "{s}/drive_c/windows", .{prefix}) catch return error.NameTooLong;
    var tbuf: [std.fs.max_path_bytes]u8 = undefined;
    const temp = std.fmt.bufPrint(&tbuf, "{s}/temp", .{windows}) catch return error.NameTooLong;
    Io.Dir.cwd().createDirPath(io, temp) catch {};

    var dir = Io.Dir.openDirAbsolute(io, windows, .{ .iterate = true }) catch
        return alloc.dupe(u8, temp);
    defer dir.close(io);
    var it = dir.iterate();
    var stray: std.ArrayList([]const u8) = .empty;
    defer stray.deinit(alloc);
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        var lbuf: [64]u8 = undefined;
        if (entry.name.len > lbuf.len) continue;
        const ln = std.ascii.lowerString(lbuf[0..entry.name.len], entry.name);
        if (!std.mem.eql(u8, ln, "temp") or std.mem.eql(u8, entry.name, "temp")) continue;
        try stray.append(alloc, try alloc.dupe(u8, entry.name));
    }
    for (stray.items) |s| {
        // fold the contents in, then remove the stray copy
        var sbuf: [std.fs.max_path_bytes]u8 = undefined;
        const sdir = std.fmt.bufPrint(&sbuf, "{s}/{s}", .{ windows, s }) catch continue;
        var sdirh = Io.Dir.openDirAbsolute(io, sdir, .{ .iterate = true }) catch continue;
        defer sdirh.close(io);
        var sit = sdirh.iterate();
        while (sit.next(io) catch null) |item| {
            var dst: [std.fs.max_path_bytes]u8 = undefined;
            const target = std.fmt.bufPrint(&dst, "{s}/{s}", .{ temp, item.name }) catch continue;
            if (Io.Dir.cwd().access(io, target, .{})) |_| continue else |_| {}
            sdirh.rename(item.name, Io.Dir.cwd(), target, io) catch {};
        }
        Io.Dir.cwd().deleteTree(io, sdir) catch {};
        log.info("folded stray Windows/{s} folder into temp in {s}", .{ s, prefix });
    }
    return alloc.dupe(u8, temp);
}

