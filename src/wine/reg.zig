//! `wine reg` access, the way the Python installer does it: the prefix's
//! own registry files (`system.reg` for HKLM, `user.reg` for HKCU) are read
//! directly — instant, unlike `wine reg query` which costs several seconds
//! per call due to wineserver startup (§ Phase 3).
//!
//! Faithful ports of `_wine_reg_key_exists`, `_read_wine_reg_value` and
//! `parse_reg_query` (AffinityLinuxInstaller.py). Returned strings point
//! into the caller-provided buffer/dup targets — dupe them if kept.

const std = @import("std");

pub const Value = union(enum) {
    /// `dword:00000001` — parsed hex, like Python's int(raw[6:], 16)
    dword: u32,
    /// `"quoted"` — the text between the quotes, escapes left as-is
    /// (the Python returns raw[1:-1] and never unescapes either)
    str: []const u8,
    /// anything else (e.g. hex streams) — the raw text after `=`
    raw: []const u8,
};

fn regFileName(hive: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, hive, "HKLM")) return "system.reg";
    if (std.mem.eql(u8, hive, "HKCU")) return "user.reg";
    return null;
}

/// `[` + path with doubled backslashes, lowercased — exactly the Python's
/// `target`/`target_section` construction.
fn sectionKey(buf: []u8, key_path: []const u8) []const u8 {
    var n: usize = 0;
    for (key_path) |ch| {
        if (ch == '\\' and n + 2 < buf.len) {
            buf[n] = '\\';
            buf[n + 1] = '\\';
            n += 2;
        } else if (n < buf.len) {
            buf[n] = ch;
            n += 1;
        }
    }
    return std.ascii.lowerString(buf[0..n], buf[0..n]);
}

/// True when the hive's key exists in the prefix's reg files.
pub fn keyExists(
    alloc: std.mem.Allocator,
    io: std.Io,
    prefix_dir: []const u8,
    hive: []const u8,
    key_path: []const u8,
) bool {
    const fname = regFileName(hive) orelse return false;
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ prefix_dir, fname }) catch return false;
    const text = readAlloc(alloc, io, path) catch return false;
    defer alloc.free(text);

    var kbuf: [512]u8 = undefined;
    const target = sectionKey(&kbuf, key_path);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0 or line[0] != '[') continue;
        const end = std.mem.indexOfScalar(u8, line, ']') orelse continue;
        var sbuf: [512]u8 = undefined;
        if (end > sbuf.len) continue;
        const section = std.ascii.lowerString(sbuf[0..end], line[1..end]);
        if (std.mem.eql(u8, section, target)) return true;
    }
    return false;
}

/// Read one registry value from the prefix's reg files. Returns null when
/// the file, section or value is missing (or the dword is malformed) —
/// exactly the Python's None cases. String/raw data is duped into `alloc`
/// (the Python returns owned strings; a slice into the reg-file buffer
/// would dangle as soon as that buffer is freed).
pub fn readValue(
    alloc: std.mem.Allocator,
    io: std.Io,
    prefix_dir: []const u8,
    hive: []const u8,
    key_path: []const u8,
    value_name: []const u8,
) ?Value {
    const fname = regFileName(hive) orelse return null;
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ prefix_dir, fname }) catch return null;
    const text = readAlloc(alloc, io, path) catch return null;
    defer alloc.free(text);

    var kbuf: [512]u8 = undefined;
    const target = sectionKey(&kbuf, key_path);
    var current_section: ?[]const u8 = null;
    var sbuf: [512]u8 = undefined;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        var line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            const end = std.mem.indexOfScalar(u8, line, ']') orelse {
                current_section = null;
                continue;
            };
            if (end > sbuf.len) {
                current_section = null;
                continue;
            }
            current_section = std.ascii.lowerString(sbuf[0..end], line[1..end]);
            continue;
        }
        if (current_section == null or !std.mem.eql(u8, current_section.?, target)) continue;
        // `"name"=data`
        if (line.len < 2 or line[0] != '"') continue;
        const qend = std.mem.indexOfScalarPos(u8, line, 1, '"') orelse continue;
        const eq = std.mem.indexOfScalarPos(u8, line, qend, '=') orelse continue;
        if (eq != qend + 1) continue; // Python's regex requires `=" immediately
        const name = line[1..qend];
        var nbuf: [256]u8 = undefined;
        var vbuf: [256]u8 = undefined;
        if (name.len > nbuf.len or value_name.len > vbuf.len) continue;
        // both sides lowered, like the Python's m.group(1).lower() != value_name.lower()
        const lname = std.ascii.lowerString(nbuf[0..name.len], name);
        const lvname = std.ascii.lowerString(vbuf[0..value_name.len], value_name);
        if (!std.mem.eql(u8, lname, lvname)) continue;
        const raw = std.mem.trim(u8, line[eq + 1 ..], " \t");
        _ = &line;
        if (raw.len >= 6 and std.ascii.eqlIgnoreCase(raw[0..6], "dword:")) {
            const hexd = std.fmt.parseInt(u32, raw[6..], 16) catch return null;
            return .{ .dword = hexd };
        }
        if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"') {
            return .{ .str = alloc.dupe(u8, raw[1 .. raw.len - 1]) catch return null };
        }
        return .{ .raw = alloc.dupe(u8, raw) catch return null };
    }
    return null;
}

/// Every string value of one key, straight from the prefix's reg files —
/// what `wine reg query <key> /reg:64` would list, without launching Wine.
/// Only quoted (`"..."`) values are returned — the REG_SZ set, which is all
/// the font-repair plan reads. The caller frees `out` items with `alloc`.
pub fn listValues(
    alloc: std.mem.Allocator,
    io: std.Io,
    prefix_dir: []const u8,
    hive: []const u8,
    key_path: []const u8,
    out: *std.ArrayList(RegEntry),
) !void {
    const fname = regFileName(hive) orelse return;
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ prefix_dir, fname }) catch return;
    const text = readAlloc(alloc, io, path) catch return;
    defer alloc.free(text);

    var kbuf: [512]u8 = undefined;
    const target = sectionKey(&kbuf, key_path);
    var current_section: ?[]const u8 = null;
    var sbuf: [512]u8 = undefined;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        var line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            const end = std.mem.indexOfScalar(u8, line, ']') orelse {
                current_section = null;
                continue;
            };
            if (end > sbuf.len) {
                current_section = null;
                continue;
            }
            current_section = std.ascii.lowerString(sbuf[0..end], line[1..end]);
            continue;
        }
        if (current_section == null or !std.mem.eql(u8, current_section.?, target)) continue;
        if (line.len < 2 or line[0] != '"') continue;
        const qend = std.mem.indexOfScalarPos(u8, line, 1, '"') orelse continue;
        const eq = std.mem.indexOfScalarPos(u8, line, qend, '=') orelse continue;
        if (eq != qend + 1) continue;
        const raw = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') continue; // REG_SZ only
        try out.append(alloc, .{
            .name = try alloc.dupe(u8, line[1..qend]),
            .data = try alloc.dupe(u8, raw[1 .. raw.len - 1]),
        });
    }

}

/// `{value name: data}` for the REG_SZ values in `wine reg query` output —
/// port of `parse_reg_query`. Lines look like `    Name    REG_SZ    data`.
/// Appends `{name, data}` pairs into `out`; returns how many were found.
pub fn parseRegQuery(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(RegEntry),
    text: []const u8,
) !usize {
    const sep = "    REG_SZ    ";
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const pos = std.mem.indexOf(u8, line, sep) orelse continue;
        const name = std.mem.trim(u8, line[0..pos], " \t");
        const data = std.mem.trim(u8, line[pos + sep.len ..], " \t");
        try out.append(alloc, .{ .name = name, .data = data });
        count += 1;
    }
    return count;
}

pub const RegEntry = struct { name: []const u8, data: []const u8 };

/// Regular file (reg files are not /proc — stat works). Explicit read loop:
/// `Dir.readFileAlloc` misbehaved here (progressively truncated reads across
/// successive calls on an arena allocator).
fn readAlloc(alloc: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    var f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);

    // Streaming read first — inside a task run a plain positional read of
    // a multi-megabyte reg file came back empty once, while streaming the
    // same handle worked (and /proc files stat as zero-length anyway —
    // see install.zig's processInPrefix).
    var rbuf: [64 * 1024]u8 = undefined;
    const slices = [_][]u8{&rbuf};
    while (list.items.len < 64 * 1024 * 1024) {
        // readStreaming signals end-of-stream with error.EndOfStream
        const n = f.readStreaming(io, &slices) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        if (n == 0) break;
        try list.appendSlice(alloc, rbuf[0..n]);
    }
    // Some Io backends return 0 bytes from readStreaming on regular files;
    // when streaming yielded nothing, fall back to a positional read.
    if (list.items.len == 0) {
        const stat = try f.stat(io);
        const size: usize = @intCast(@min(stat.size, 64 * 1024 * 1024));
        if (size > 0) {
            try list.resize(alloc, size);
            const got = try f.readPositionalAll(io, list.items, 0);
            list.shrinkRetainingCapacity(got);
        }
    }
    return list.toOwnedSlice(alloc);
}

// ------------------------------------------------------------ tests -----

const sample =
    "[Software\\\\Wine\\\\Direct3D]\n" ++
    "\"renderer\"=\"vulkan\"\n" ++
    "\"max_version_gl\"=dword:00000004\n" ++
    "\n" ++
    "[Software\\\\Microsoft\\\\Windows\\\\CurrentVersion\\\\Fonts]\n" ++
    "\"Arial (TrueType)\"=\"Z:\\usr\\share\\wine\\fonts\\arial.ttf\"\n";

test "readValue: string, dword, missing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const dir = "/tmp/aol-reg-test";
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const w = try std.Io.Dir.cwd().createFile(io, dir ++ "/user.reg", .{ .truncate = true });
    var wb: [1024]u8 = undefined;
    var fw = w.writerStreaming(io, &wb);
    fw.interface.writeAll(sample) catch return error.WriteFailed;
    fw.interface.flush() catch return error.WriteFailed;
    w.close(io);

    try std.testing.expectEqualStrings("vulkan", (readValue(a, io, dir, "HKCU", "Software\\Wine\\Direct3D", "renderer") orelse return error.TestUnexpected).str);
    try std.testing.expectEqual(@as(u32, 4), (readValue(a, io, dir, "HKCU", "Software\\Wine\\Direct3D", "max_version_gl") orelse return error.TestUnexpected).dword);
    try std.testing.expectEqualStrings("Z:\\usr\\share\\wine\\fonts\\arial.ttf", (readValue(a, io, dir, "HKCU", "Software\\Microsoft\\Windows\\CurrentVersion\\Fonts", "arial (TrueType)") orelse return error.TestUnexpected).str);
    try std.testing.expect(readValue(a, io, dir, "HKCU", "Software\\Wine\\Direct3D", "nope") == null);
    try std.testing.expect(readValue(a, io, dir, "HKLM", "Software\\Wine\\Direct3D", "renderer") == null); // wrong hive
    try std.testing.expect(keyExists(a, io, dir, "HKCU", "Software\\Wine\\Direct3D"));
    try std.testing.expect(!keyExists(a, io, dir, "HKCU", "Software\\Wine\\Nope"));
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
}

test "readAlloc handles a file larger than one buffer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const dir = "/tmp/aol-reg-big";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);
    var big: std.ArrayList(u8) = .empty;
    try big.appendSlice(a, "[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion\\\\Fonts]\n");
    var i: usize = 0;
    while (i < 100000) : (i += 1) {
        try big.appendSlice(a, "\"Font i (TrueType)\"=\"font.ttf\"\n");
    }
    const path = try std.fmt.allocPrint(a, "{s}/user.reg", .{dir});
    {
        const w = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        defer w.close(io);
        try w.writeStreamingAll(io, big.items);
    }
    var vals: std.ArrayList(RegEntry) = .empty;
    // sanity: the section header actually made it to disk with doubled
    // backslashes, as Wine's reg format requires
    const back = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(8 * 1024 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, back, "Software\\\\Microsoft") != null);
    try std.testing.expectEqual(@as(usize, 100000), std.mem.count(u8, back, "Font i"));
    try listValues(a, io, dir, "HKCU", "Software\\Microsoft\\Windows NT\\CurrentVersion\\Fonts", &vals);
    try std.testing.expectEqual(@as(usize, 100000), vals.items.len);
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
}

test "parseRegQuery" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "HKCU\\Software\\Wine\n    renderer    REG_SZ    vulkan\n    other    REG_SZ    x y\n\nbad line\n";
    var list: std.ArrayList(RegEntry) = .empty;
    const n = try parseRegQuery(a, &list, text);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("renderer", list.items[0].name);
    try std.testing.expectEqualStrings("vulkan", list.items[0].data);
    try std.testing.expectEqualStrings("x y", list.items[1].data);
}
