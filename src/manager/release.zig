//! The Affinity version an installer holds — without running it
//! (port of release.py). Reads the standard Windows PE resource directory:
//! section table → resource tree → RT_VERSION → VS_FIXEDFILEINFO. The same
//! parser reads an installer kept on disk or a server's byte range.

const std = @import("std");
const Io = std.Io;

pub const CURRENT_URL = "https://downloads.affinity.studio/Affinity%20x64.exe";
const RT_VERSION: u32 = 16;
const FIXED_SIGNATURE = [_]u8{ 0xbd, 0x04, 0xef, 0xfe };
const HEADER_BYTES: usize = 4096;
const DIRECTORY_BYTES: usize = 64 * 1024;

pub const Error = error{Unknown};
pub const Release = struct {
    version: []const u8,
    published: []const u8 = "",
    size: u64 = 0,

    pub fn format(self: *const Release, w: *std.Io.Writer) !void {
        try w.print("Affinity {s}", .{self.version});
    }
};

/// Random-access reader over the installer bytes. `length` is the maximum
/// number of bytes to return; it may return fewer at EOF.
pub const Reader = struct {
    ctx: ?*anyopaque,
    readFn: *const fn (ctx: ?*anyopaque, offset: u64, length: usize, alloc: std.mem.Allocator) anyerror![]u8,
    alloc: std.mem.Allocator,

    pub fn read(self: *const Reader, offset: u64, length: usize) ![]u8 {
        return self.readFn(self.ctx, offset, length, self.alloc);
    }
};

fn u16le(b: []const u8, at: usize) !u16 {
    if (at + 2 > b.len) return error.Unknown;
    return std.mem.readInt(u16, b[at..][0..2], .little);
}
fn u32le(b: []const u8, at: usize) !u32 {
    if (at + 4 > b.len) return error.Unknown;
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

const RsEntry = struct { ident: u32, ptr: u32 };

fn entries(tree: []const u8, at: usize, alloc: std.mem.Allocator) ![]RsEntry {
    if (at + 16 > tree.len) return error.Unknown;
    const named = try u16le(tree, at + 12);
    const ids = try u16le(tree, at + 14);
    const total: usize = @as(usize, named) + @as(usize, ids);
    const list = try alloc.alloc(RsEntry, total);
    for (0..total) |i| {
        const off = at + 16 + 8 * i;
        list[i] = .{ .ident = try u32le(tree, off), .ptr = try u32le(tree, off + 4) };
    }
    return list;
}

/// `version_from(read)`: the file version from the installer's PE headers
/// and version resource. Returns error.Unknown for anything that does not
/// fit the standard layout (never guesses).
pub fn versionFrom(alloc: std.mem.Allocator, reader: *const Reader) ![]const u8 {
    const head = try reader.read(0, HEADER_BYTES);
    // read errors map to Unknown per release.py's contract
    if (head.len < 64 or !std.mem.eql(u8, head[0..2], "MZ")) return error.Unknown;
    const pe: usize = @intCast(try u32le(head, 0x3C));
    if (pe + 24 > head.len or !std.mem.eql(u8, head[pe .. pe + 4], "PE\x00\x00")) return error.Unknown;
    const sections = try u16le(head, pe + 6);
    const optional_size = try u16le(head, pe + 20);
    const optional = pe + 24;
    const magic = try u16le(head, optional);
    const directories = optional + (if (magic == 0x20B) @as(usize, 112) else @as(usize, 96));
    const rsrc_rva = try u32le(head, directories + 2 * 8);
    const rsrc_size = try u32le(head, directories + 2 * 8 + 4);
    const table = optional + optional_size;

    var found_va: u32 = 0;
    var found_raw: u32 = 0;
    var found = false;
    for (0..sections) |i| {
        const at = table + 40 * i;
        if (at + 40 > head.len) return error.Unknown;
        const vsize = try u32le(head, at + 8);
        const va = try u32le(head, at + 12);
        const rawsize = try u32le(head, at + 16);
        const raw = try u32le(head, at + 20);
        const span = @max(vsize, rawsize);
        if (rsrc_rva >= va and rsrc_rva < va + span) {
            found_va = va;
            found_raw = raw;
            found = true;
            break;
        }
    }
    if (rsrc_rva == 0 or !found) return error.Unknown;

    const offset = struct {
        fn f(rva: u32, va: u32, raw: u32) u64 {
            return @as(u64, raw) + (@as(u64, rva) - @as(u64, va));
        }
    }.f;

    const base = offset(rsrc_rva, found_va, found_raw);
    const tree_len: usize = @intCast(@min(@as(u32, @intCast(DIRECTORY_BYTES)), rsrc_size));
    const tree = try reader.read(base, tree_len);
    if (tree.len < 16) return error.Unknown;

    // root -> RT_VERSION entry
    const root_entries = entries(tree, 0, alloc) catch return error.Unknown;
    defer alloc.free(root_entries);
    var version_dir: ?u32 = null;
    for (root_entries) |e| {
        if (e.ident & 0x80000000 == 0 and e.ident == RT_VERSION) {
            version_dir = e.ptr;
            break;
        }
    }
    const vd = version_dir orelse return error.Unknown;
    if (vd & 0x80000000 == 0) return error.Unknown;
    var node: usize = @intCast(vd & 0x7FFFFFFF);
    // type -> name -> language -> data entry
    for (0..2) |_| {
        const node_entries = entries(tree, node, alloc) catch return error.Unknown;
        defer alloc.free(node_entries);
        if (node_entries.len == 0) return error.Unknown;
        node = @intCast(node_entries[0].ptr);
        if (node_entries[0].ptr & 0x80000000 != 0) node &= 0x7FFFFFFF;
        // second level points at a data entry (no high bit) — stop handling
        // falls through to reading the data entry like the Python
        if (node_entries[0].ptr & 0x80000000 == 0) break;
    }
    if (node + 8 > tree.len) return error.Unknown;
    const data_rva = try u32le(tree, node);
    const data_size = try u32le(tree, node + 4);
    const data = reader.read(offset(data_rva, found_va, found_raw), @min(@as(usize, data_size), 64 * 1024)) catch return error.Unknown;
    const at = std.mem.indexOf(u8, data, &FIXED_SIGNATURE) orelse return error.Unknown;
    if (at + 16 > data.len) return error.Unknown;
    const ms = try u32le(data, at + 8);
    const ls = try u32le(data, at + 12);
    return std.fmt.allocPrint(alloc, "{d}.{d}.{d}.{d}", .{
        ms >> 16, ms & 0xFFFF, ls >> 16, ls & 0xFFFF,
    });
}

const FileCtx = struct {
    io: Io,
    file: Io.File,
    fn read(ctx: ?*anyopaque, offset: u64, length: usize, alloc: std.mem.Allocator) anyerror![]u8 {
        const self: *FileCtx = @ptrCast(@alignCast(ctx.?));
        const buf = try alloc.alloc(u8, length);
        errdefer alloc.free(buf);
        const n = self.file.readPositionalAll(self.io, buf, offset) catch return error.Unknown;
        return buf[0..n];
    }
};

/// `of_file(path)`: the Affinity version in an installer on disk.
pub fn ofFile(alloc: std.mem.Allocator, io: Io, path: []const u8) !Release {
    var file = Io.Dir.cwd().openFile(io, path, .{}) catch return error.Unknown;
    defer file.close(io);
    const st = file.stat(io) catch return error.Unknown;
    var ctx = FileCtx{ .io = io, .file = file };
    const reader = Reader{ .ctx = &ctx, .readFn = &FileCtx.read, .alloc = alloc };
    const version = try versionFrom(alloc, &reader);
    return .{ .version = version, .size = st.size };
}

// -------------------------------------------------- live range requests --

fn headerValue(raw: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitSequence(u8, raw, "\r\n");
    while (it.next()) |line| {
        if (line.len > name.len + 1 and std.ascii.eqlIgnoreCase(line[0..name.len], name) and line[name.len] == ':') {
            return std.mem.trim(u8, line[name.len + 1 ..], " \t");
        }
    }
    return null;
}

const HttpCtx = struct {
    alloc: std.mem.Allocator,
    io: Io,
    url: []const u8,
    timeout_s: u32,
    modified: ?[]const u8 = null,
    total: u64 = 0,
};

fn curlRangeRead(self: *HttpCtx, offset: u64, length: usize, alloc: std.mem.Allocator) ![]u8 {
    const end = offset + @as(u64, @intCast(length)) -| 1;
    const range = try std.fmt.allocPrint(alloc, "bytes={d}-{d}", .{ offset, end });
    defer alloc.free(range);
    const max_time = try std.fmt.allocPrint(alloc, "{d}", .{self.timeout_s});
    defer alloc.free(max_time);
    // curl enforces a real wall-clock timeout (the native http.Client read has
    // no per-request deadline). -D - prepends the response headers to stdout;
    // --max-filesize aborts a server that ignored our Range request instead of
    // downloading the whole 670 MB installer.
    const argv = [_][]const u8{
        "curl", "-sS", "-L", "--max-time", max_time, "--range", range,
        "--max-filesize", "262144", "-D", "-", self.url,
    };
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(@intCast(self.timeout_s)), .clock = .awake } };
    const res = try std.process.run(alloc, self.io, .{
        .argv = &argv,
        .stdout_limit = .limited(300 * 1024),
        .stderr_limit = .limited(4096),
        .timeout = timeout,
    });
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return error.Unknown;
    const out = res.stdout;
    // Find the final HTTP header block (redirects produce several).
    var pos: usize = 0;
    var header_block: ?[]const u8 = null;
    var body_start: usize = 0;
    while (pos + 5 <= out.len and std.mem.eql(u8, out[pos .. pos + 5], "HTTP/")) {
        const sep = std.mem.indexOfPos(u8, out, pos, "\r\n\r\n") orelse return error.Unknown;
        const next = sep + 4;
        if (next + 5 <= out.len and std.mem.eql(u8, out[next .. next + 5], "HTTP/")) {
            pos = next;
            continue;
        }
        header_block = out[pos..sep];
        body_start = next;
        break;
    }
    const hb = header_block orelse return error.Unknown;
    const first_line_end = std.mem.indexOf(u8, hb, "\r\n") orelse hb.len;
    if (std.mem.indexOf(u8, hb[0..first_line_end], " 206") == null) return error.Unknown;
    if (self.modified == null) {
        if (headerValue(hb, "Last-Modified")) |v| self.modified = alloc.dupe(u8, v) catch null;
    }
    if (headerValue(hb, "Content-Range")) |v| {
        if (std.mem.lastIndexOfScalar(u8, v, '/')) |slash| {
            const total = std.mem.trim(u8, v[slash + 1 ..], " \t");
            self.total = std.fmt.parseInt(u64, total, 10) catch 0;
        }
    }
    return alloc.dupe(u8, out[body_start..]) catch return error.Unknown;
}

fn httpRead(ctx: ?*anyopaque, offset: u64, length: usize, alloc: std.mem.Allocator) anyerror![]u8 {
    const self: *HttpCtx = @ptrCast(@alignCast(ctx.?));
    curlRangeRead(self, offset, length, alloc) catch |err| switch (err) {
        error.FileNotFound => {}, // curl not installed: fall back to std.http
        else => return error.Unknown,
    };
    var client: std.http.Client = .{ .allocator = alloc, .io = self.io };
    defer client.deinit();
    const uri = std.Uri.parse(self.url) catch return error.Unknown;
    const end = offset + @as(u64, @intCast(length)) -| 1;
    const range = try std.fmt.allocPrint(alloc, "bytes={d}-{d}", .{ offset, end });
    defer alloc.free(range);
    const headers = [_]std.http.Header{.{ .name = "Range", .value = range }};
    var req = client.request(.GET, uri, .{
        .redirect_behavior = @fromBackingInt(@intCast(5)),
        .keep_alive = false,
        .extra_headers = &headers,
    }) catch return error.Unknown;
    defer req.deinit();
    req.sendBodiless() catch return error.Unknown;
    var redirect_buffer: [8192]u8 = undefined;
    var response = req.receiveHead(&redirect_buffer) catch return error.Unknown;
    if (response.head.status != .partial_content) return error.Unknown;
    if (self.modified == null) {
        if (headerValue(response.head.bytes, "Last-Modified")) |v| {
            self.modified = alloc.dupe(u8, v) catch null;
        }
    }
    if (headerValue(response.head.bytes, "Content-Range")) |v| {
        if (std.mem.lastIndexOfScalar(u8, v, '/')) |slash| {
            const total = std.mem.trim(u8, v[slash + 1 ..], " \t");
            self.total = std.fmt.parseInt(u64, total, 10) catch 0;
        }
    }
    var rbuf: [16 * 1024]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    var reader = response.readerDecompressing(&rbuf, &decompress, &.{});
    return reader.allocRemaining(alloc, .limited(@min(length, 64 * 1024))) catch return error.Unknown;
}

fn parseHttpDate(alloc: std.mem.Allocator, raw: []const u8) ?[]const u8 {
    // "Tue, 15 Sep 2026 10:00:39 GMT"
    const comma = std.mem.indexOfScalar(u8, raw, ',') orelse return null;
    var it = std.mem.tokenizeAny(u8, raw[comma + 1 ..], " \t");
    const day = it.next() orelse return null;
    const mon = it.next() orelse return null;
    const year = it.next() orelse return null;
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    var m: ?usize = null;
    for (months, 1..) |name, i| if (std.mem.eql(u8, name, mon)) {
        m = i;
        break;
    };
    const mi = m orelse return null;
    const d = std.fmt.parseInt(u8, day, 10) catch return null;
    const y = std.fmt.parseInt(u16, year, 10) catch return null;
    return std.fmt.allocPrint(alloc, "{d:0>4}-{d:0>2}-{d:0>2}", .{ y, mi, d }) catch null;
}

/// `current(url)`: the version downloads.affinity.studio is serving now,
/// read with byte-range requests only (asserts 206; never downloads 670 MB
/// because a server ignored Range).
pub fn current(alloc: std.mem.Allocator, io: Io, url: []const u8) !Release {
    var ctx = HttpCtx{ .alloc = alloc, .io = io, .url = url, .timeout_s = 15 };
    const reader = Reader{ .ctx = &ctx, .readFn = &httpRead, .alloc = alloc };
    const version = try versionFrom(alloc, &reader);
    const published = if (ctx.modified) |raw| parseHttpDate(alloc, raw) orelse "" else "";
    return .{ .version = version, .published = published, .size = ctx.total };
}

// ------------------------------------------------------------- tests -----

const testing = std.testing;

const MemCtx = struct {
    data: []const u8,
    fn read(ctx: ?*anyopaque, offset: u64, length: usize, alloc: std.mem.Allocator) anyerror![]u8 {
        const self: *MemCtx = @ptrCast(@alignCast(ctx.?));
        const start: usize = @intCast(@min(offset, self.data.len));
        const end = @min(self.data.len, start + length);
        return alloc.dupe(u8, self.data[start..end]);
    }
};

fn appendInt(list: *std.ArrayList(u8), alloc: std.mem.Allocator, comptime T: type, v: T) !void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, v, .little);
    try list.appendSlice(alloc, &buf);
}

fn testInstallerBytes(alloc: std.mem.Allocator, a: u16, b: u16, c: u16, d: u16, with_version: bool) ![]u8 {
    const RSRC_RVA: u32 = 0x1000;
    const RSRC_RAW: u32 = 0x400;
    var fixed: std.ArrayList(u8) = .empty;
    try fixed.appendSlice(alloc, &FIXED_SIGNATURE);
    try appendInt(&fixed, alloc, u32, 0x10000);
    try appendInt(&fixed, alloc, u32, (@as(u32, a) << 16) | b);
    try appendInt(&fixed, alloc, u32, (@as(u32, c) << 16) | d);
    try fixed.appendNTimes(alloc, 0, 36);
    var blob: std.ArrayList(u8) = .empty;
    try blob.appendSlice(alloc, "VS_VERSION_INFO");
    try blob.appendNTimes(alloc, 0, 40 - "VS_VERSION_INFO".len);
    try blob.appendSlice(alloc, fixed.items);

    const dir = struct {
        fn build(alloc2: std.mem.Allocator, id: u32, ptr: u32) ![]u8 {
            var out: std.ArrayList(u8) = .empty;
            try out.appendNTimes(alloc2, 0, 12);
            try appendInt(&out, alloc2, u16, 0);
            try appendInt(&out, alloc2, u16, 1);
            try appendInt(&out, alloc2, u32, id);
            try appendInt(&out, alloc2, u32, ptr);
            return out.items;
        }
    };
    const root = try dir.build(alloc, if (with_version) 16 else 3, 0x80000000 | 0x18);
    const name = try dir.build(alloc, 1, 0x80000000 | 0x30);
    const lang = try dir.build(alloc, 0x409, 0x48);
    var entry: std.ArrayList(u8) = .empty;
    try appendInt(&entry, alloc, u32, RSRC_RVA + 0x58);
    try appendInt(&entry, alloc, u32, @intCast(blob.items.len));
    try appendInt(&entry, alloc, u32, 0);
    try appendInt(&entry, alloc, u32, 0);
    var rsrc: std.ArrayList(u8) = .empty;
    try rsrc.appendSlice(alloc, root);
    try rsrc.appendSlice(alloc, name);
    try rsrc.appendSlice(alloc, lang);
    try rsrc.appendSlice(alloc, entry.items);
    try rsrc.appendNTimes(alloc, 0, 0x58 - rsrc.items.len);
    try rsrc.appendSlice(alloc, blob.items);

    var head = try alloc.alloc(u8, RSRC_RAW);
    @memset(head, 0);
    head[0] = 'M';
    head[1] = 'Z';
    const pe: u32 = 0x80;
    std.mem.writeInt(u32, head[0x3C..][0..4], pe, .little);
    @memcpy(head[pe .. pe + 4], "PE\x00\x00");
    std.mem.writeInt(u16, head[pe + 4 ..][0..2], 0x8664, .little);
    std.mem.writeInt(u16, head[pe + 6 ..][0..2], 1, .little);
    const opt_size: u16 = 240;
    std.mem.writeInt(u16, head[pe + 20 ..][0..2], opt_size, .little);
    const optional = pe + 24;
    std.mem.writeInt(u16, head[optional..][0..2], 0x20B, .little);
    const rsrc_size: u32 = @intCast(rsrc.items.len);
    const off = optional + 112 + 2 * 8;
    std.mem.writeInt(u32, head[off..][0..4], RSRC_RVA, .little);
    std.mem.writeInt(u32, head[off + 4 ..][0..4], rsrc_size, .little);
    const table = optional + opt_size;
    @memcpy(head[table .. table + 8], ".rsrc\x00\x00\x00");
    std.mem.writeInt(u32, head[table + 8 ..][0..4], rsrc_size, .little);
    std.mem.writeInt(u32, head[table + 12 ..][0..4], RSRC_RVA, .little);
    std.mem.writeInt(u32, head[table + 16 ..][0..4], rsrc_size, .little);
    std.mem.writeInt(u32, head[table + 20 ..][0..4], RSRC_RAW, .little);

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, head);
    try out.appendSlice(alloc, rsrc.items);
    return out.items;
}

test "release version from PE" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try testInstallerBytes(a, 3, 3, 0, 4850, true);
    var ctx = MemCtx{ .data = data };
    const reader = Reader{ .ctx = &ctx, .readFn = &MemCtx.read, .alloc = a };
    try testing.expectEqualStrings("3.3.0.4850", try versionFrom(a, &reader));

    // not a PE / no version resource → Unknown
    const garbage = "not a program at all, not a program at all, not a program at all, not a program at all, not a program at all";
    var ctx_bad = MemCtx{ .data = garbage };
    const reader_bad = Reader{ .ctx = &ctx_bad, .readFn = &MemCtx.read, .alloc = a };
    try testing.expectError(error.Unknown, versionFrom(a, &reader_bad));

    const no_version = try testInstallerBytes(a, 3, 3, 0, 1, false);
    var ctx_nv = MemCtx{ .data = no_version };
    const reader_nv = Reader{ .ctx = &ctx_nv, .readFn = &MemCtx.read, .alloc = a };
    try testing.expectError(error.Unknown, versionFrom(a, &reader_nv));
}

test "release http date parsing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("2026-09-15", parseHttpDate(a, "Tue, 15 Sep 2026 10:00:39 GMT").?);
    try testing.expect(parseHttpDate(a, "garbage") == null);
}

test "release of_file uses positional reads" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try testInstallerBytes(a, 3, 2, 3, 4646, true);
    const dir = "/tmp/aol-release-test";
    std.Io.Dir.cwd().deleteTree(testing.io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, dir);
    defer std.Io.Dir.cwd().deleteTree(testing.io, dir) catch {};
    const path = dir ++ "/installer.exe";
    {
        const f = try std.Io.Dir.cwd().createFile(testing.io, path, .{ .truncate = true });
        defer f.close(testing.io);
        try f.writeStreamingAll(testing.io, data);
    }
    const rel = try ofFile(a, testing.io, path);
    try testing.expectEqualStrings("3.2.3.4646", rel.version);
    try testing.expectEqual(@as(u64, data.len), rel.size);
    try testing.expectError(error.Unknown, ofFile(a, testing.io, dir ++ "/missing.exe"));
}
