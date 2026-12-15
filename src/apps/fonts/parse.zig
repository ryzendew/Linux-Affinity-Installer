//! Font-file name parsing and foreign-Wine-font detection.

const std = @import("std");
const Io = std.Io;

const mac_roman_hi = [_]u21{
    0x00C4, 0x00C5, 0x00C7, 0x00C9, 0x00D1, 0x00D6, 0x00DC, 0x00E1, 0x00E0, 0x00E2, 0x00E4, 0x00E3, 0x00E5, 0x00E7, 0x00E9, 0x00E8,
    0x00EA, 0x00EB, 0x00ED, 0x00EC, 0x00EE, 0x00EF, 0x00F1, 0x00F3, 0x00F2, 0x00F4, 0x00F6, 0x00F5, 0x00FA, 0x00F9, 0x00FB, 0x00FC,
    0x2020, 0x00B0, 0x00A2, 0x00A3, 0x00A7, 0x2022, 0x00B6, 0x00DF, 0x00AE, 0x00A9, 0x2122, 0x00B4, 0x00A8, 0x2260, 0x00C6, 0x00D8,
    0x221E, 0x00B1, 0x2264, 0x2265, 0x00A5, 0x00B5, 0x2202, 0x2211, 0x220F, 0x03C0, 0x222B, 0x00AA, 0x00BA, 0x03A9, 0x00E6, 0x00F8,
    0x00BF, 0x00A1, 0x00AC, 0x221A, 0x0192, 0x2248, 0x2206, 0x00AB, 0x00BB, 0x2026, 0x00A0, 0x00C0, 0x00C3, 0x00D5, 0x0152, 0x0153,
    0x2013, 0x2014, 0x201C, 0x201D, 0x2018, 0x2019, 0x00F7, 0x25CA, 0x00FF, 0x0178, 0x2044, 0x20AC, 0x2039, 0x203A, 0xFB01, 0xFB02,
    0x2021, 0x00B7, 0x201A, 0x201E, 0x2030, 0x00C2, 0x00CA, 0x00C1, 0x00CB, 0x00C8, 0x00CD, 0x00CE, 0x00CF, 0x00CC, 0x00D3, 0x00D4,
};

// -------------------------------------------- _foreign_wine_font ---------

extern "c" fn realpath(path: [*:0]const u8, resolved: ?[*:0]u8) ?[*:0]u8;

/// libc realpath into `buf`; null when resolution failed.
/// Does this registration point into a Wine font folder other than the
/// prefix's own Wine's? Those are left by running a different Wine on the
/// prefix, and are not fonts anyone installed.
// ------------------------------------------- plan_font_registry_repair ---

/// `key` indexes font_keys_64, or is 2 for External Fonts.

pub const font_keys_64 = [_][]const u8{
    "HKLM\\Software\\Microsoft\\Windows NT\\CurrentVersion\\Fonts",
    "HKLM\\Software\\Microsoft\\Windows\\CurrentVersion\\Fonts",
};
pub const external_fonts_key = "HKCU\\Software\\Wine\\Fonts\\External Fonts";
pub const font_file_suffixes = [_][]const u8{ ".ttf", ".otf" };

pub fn fontFullName(alloc: std.mem.Allocator, io: Io, path: []const u8) ?[]const u8 {
    const data = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(32 * 1024 * 1024)) catch return null;
    defer alloc.free(data);
    if (data.len < 12) return null;
    const num_tables = be16(data, 4);
    var table: ?usize = null;
    var i: usize = 0;
    while (i < num_tables) : (i += 1) {
        const rec = 12 + 16 * i;
        if (rec + 16 > data.len) return null;
        if (std.mem.eql(u8, data[rec .. rec + 4], "name")) {
            table = be32(data, rec + 8);
            break;
        }
    }
    const t = table orelse return null;
    if (t + 6 > data.len) return null;
    const n = be16(data, t + 2);
    const strings = be16(data, t + 4);

    // found priorities: 0 = platform 3, en-US; 1 = platform 3, any locale;
    // 2 = platform 1 (Mac, decodes as mac_roman)
    var found: [3]?[]const u8 = .{ null, null, null };
    var j: usize = 0;
    while (j < n) : (j += 1) {
        const rec = t + 6 + 12 * j;
        if (rec + 12 > data.len) break;
        const platform_id = be16(data, rec);
        const language = be16(data, rec + 4);
        const name_id = be16(data, rec + 6);
        const length = be16(data, rec + 8);
        const offset = be16(data, rec + 10);
        if (name_id != 4) continue;
        const start = t + strings + offset;
        if (start + @as(usize, length) > data.len) continue;
        const slot: usize = switch (platform_id) {
            3 => if (language == 0x409) 0 else 1,
            1 => 2,
            else => continue,
        };
        if (found[slot] != null) continue;
        found[slot] = switch (slot) {
            2 => decodeMacRoman(alloc, data[start .. start + length]) catch null,
            else => decodeUtf16Be(alloc, data[start .. start + length]) catch null,
        };
    }
    const name = found[0] orelse found[1] orelse found[2] orelse return null;
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    if (trimmed.len == 0) return null;
    return alloc.dupe(u8, trimmed) catch null; // `name` may be the scratch — keep the trimmed read
}


pub fn be16(data: []const u8, at: usize) u16 {
    if (at + 2 > data.len) return 0;
    return (@as(u16, data[at]) << 8) | data[at + 1];
}


pub fn be32(data: []const u8, at: usize) u32 {
    if (at + 4 > data.len) return 0;
    return (@as(u32, data[at]) << 24) | (@as(u32, data[at + 1]) << 16) |
        (@as(u32, data[at + 2]) << 8) | data[at + 3];
}


pub fn decodeUtf16Be(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var pending_high: ?u16 = null;
    var i: usize = 0;
    while (i + 2 <= raw.len) : (i += 2) {
        const u = (@as(u16, raw[i]) << 8) | raw[i + 1];
        if (pending_high) |hi| {
            pending_high = null;
            if (u >= 0xDC00 and u <= 0xDFFF) {
                const cp: u32 = 0x10000 + (@as(u32, hi - 0xD800) << 10) + (u - 0xDC00);
                try appendCp(alloc, &out, cp);
            } else {
                try appendCp(alloc, &out, 0xFFFD); // the high half was unusable
                try appendCp(alloc, &out, u);
            }
            continue;
        }
        if (u >= 0xD800 and u <= 0xDBFF) {
            pending_high = u;
            continue;
        }
        try appendCp(alloc, &out, u);
    }
    if (pending_high != null) try appendCp(alloc, &out, 0xFFFD);
    return out.toOwnedSlice(alloc);
}


pub fn appendCp(alloc: std.mem.Allocator, out: *std.ArrayList(u8), cp: u32) !void {
    var buf: [4]u8 = undefined;
    const n: usize = std.unicode.utf8Encode(@intCast(cp), &buf) catch blk: {
        buf[0] = 0xEF;
        buf[1] = 0xBF;
        buf[2] = 0xBD; // U+FFFD
        break :blk 3;
    };
    try out.appendSlice(alloc, buf[0..n]);
}


pub fn decodeMacRoman(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (raw) |b| {
        const cp: u32 = if (b < 0x80)
            b
        else if (b >= 0x80 and b < 0x80 + mac_roman_hi.len)
            mac_roman_hi[b - 0x80]
        else
            0xFFFD;
        try appendCp(alloc, &out, cp);
    }
    return out.toOwnedSlice(alloc);
}


pub fn resolvePath(buf: []u8, path: []const u8) ?[]const u8 {
    var srcbuf: [std.fs.max_path_bytes]u8 = undefined;
    const src = std.fmt.bufPrint(&srcbuf, "{s}", .{path}) catch return null;
    if (src.len + 1 > srcbuf.len) return null;
    srcbuf[src.len] = 0; // NUL-terminate for realpath
    const cptr: [*:0]const u8 = @ptrCast(srcbuf[0..src.len :0]);
    var rbuf: [std.fs.max_path_bytes:0]u8 = undefined;
    const r = realpath(cptr, &rbuf) orelse return null;
    const s = std.mem.span(r);
    if (s.len > buf.len) return null;
    @memcpy(buf[0..s.len], s);
    return buf[0..s.len];
}


pub fn foreignWineFont(alloc: std.mem.Allocator, data: []const u8, own_wine_dir: []const u8) bool {
    // `Z:` drive letters map to the host filesystem root
    if (data.len <= 2) return false;
    if (data[1] != ':' or (data[0] != 'Z' and data[0] != 'z')) return false;
    const unix = std.mem.replaceOwned(u8, alloc, data[2..], "\\", "/") catch return false;
    defer alloc.free(unix);
    if (std.mem.indexOf(u8, unix, "/share/wine/fonts/") == null) return false;

    // both sides resolved: the stable Wine name is a symlink, so a
    // lexically-different but real match must still count as ours
    var obuf: [std.fs.max_path_bytes]u8 = undefined;
    var ubuf: [std.fs.max_path_bytes]u8 = undefined;
    const o = resolvePath(&obuf, own_wine_dir) orelse own_wine_dir;
    const u = resolvePath(&ubuf, unix) orelse unix;
    const ot = std.mem.trimEnd(u8, o, "/");
    const ut = std.mem.trimEnd(u8, u, "/");
    // under our own Wine's folder → not foreign; anywhere else in
    // share/wine/fonts is a registration left by a different Wine
    if (std.mem.startsWith(u8, ut, ot) and ut.len > ot.len and ut[ot.len] == '/') return false;
    if (std.mem.eql(u8, ut, ot)) return false;
    return true;
}

