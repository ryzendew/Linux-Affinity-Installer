//! One log per prefix, under `<manager_dir>/logs/<slug>.log`.
//!
//! Port of `AffinityManager/affinity_manager/prefixlog.py`. The registry
//! records the offset a log had reached when an operation began; together
//! they let a recovery message quote where something stopped.

const std = @import("std");
const ctx_mod = @import("ctx.zig");
const registry = @import("registry.zig");
const applog = @import("../core/applog.zig");
const Ctx = ctx_mod.Ctx;

/// One previous log is kept; two would be an archive.
pub const MAX_BYTES: usize = 4 * 1024 * 1024;

pub fn logsDir(ctx: *const Ctx) ![]const u8 {
    const md = try registry.managerDir(ctx);
    return ctx.join(&.{ md, "logs" });
}

pub fn pathFor(ctx: *const Ctx, prefix_name: []const u8) ![]const u8 {
    const dir = try logsDir(ctx);
    const base = try registry.dirName(ctx.alloc, prefix_name);
    return std.fmt.allocPrint(ctx.alloc, "{s}/{s}.log", .{ dir, base });
}

fn rotatedPath(ctx: *const Ctx, path: []const u8) ![]const u8 {
    if (std.mem.endsWith(u8, path, ".log")) {
        return std.fmt.allocPrint(ctx.alloc, "{s}.1", .{path});
    }
    return std.fmt.allocPrint(ctx.alloc, "{s}.log.1", .{path});
}

/// Where the log has reached (0 when absent).
pub fn offset(ctx: *const Ctx, prefix_name: []const u8) u64 {
    const path = pathFor(ctx, prefix_name) catch return 0;
    const st = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch return 0;
    return st.size;
}

fn rotateIfLarge(ctx: *const Ctx, path: []const u8, max_bytes: usize) void {
    const st = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch return;
    if (st.size < max_bytes) return;
    const target = rotatedPath(ctx, path) catch return;
    std.Io.Dir.cwd().rename(path, std.Io.Dir.cwd(), target, ctx.io) catch {};
}

fn stampNow(ctx: *const Ctx) ![]const u8 {
    const secs = ctx.nowSecs();
    const clamped: u64 = if (secs < 0) 0 else @intCast(secs);
    const es = std.time.epoch.EpochSeconds{ .secs = clamped };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(ctx.alloc, "[{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}] ", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    });
}

fn writeImpl(ctx: *const Ctx, prefix_name: []const u8, text: []const u8, stamp: bool, max_bytes: usize) !void {
    const alloc = ctx.alloc;
    const path = try pathFor(ctx, prefix_name);
    if (std.fs.path.dirname(path)) |dir| try ctx.makeDir(dir);
    rotateIfLarge(ctx, path, max_bytes);

    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    if (stamp) try line.appendSlice(alloc, try stampNow(ctx));
    try line.appendSlice(alloc, std.mem.trimEnd(u8, text, " \t\r\n\x0b\x0c"));
    try line.append(alloc, '\n');

    const f = try std.Io.Dir.cwd().createFile(ctx.io, path, .{ .truncate = false });
    defer f.close(ctx.io);
    const end = try f.length(ctx.io);
    try f.writePositionalAll(ctx.io, line.items, end);
}

/// Append a line. Never raises: losing a log line must not take down the
/// operation it was describing.
pub fn write(ctx: *const Ctx, prefix_name: []const u8, text: []const u8, stamp: bool) void {
    applog.info("prefix {s}: {s}", .{ prefix_name, text });
    writeImpl(ctx, prefix_name, text, stamp, MAX_BYTES) catch {};
}

/// Test-friendly variant of write() with an explicit rotation threshold.
pub fn writeWithLimit(ctx: *const Ctx, prefix_name: []const u8, text: []const u8, stamp: bool, max_bytes: usize) void {
    writeImpl(ctx, prefix_name, text, stamp, max_bytes) catch {};
}

/// Mark the start of an operation and return the offset it began at.
pub fn begin(ctx: *const Ctx, prefix_name: []const u8, operation: []const u8) u64 {
    const where = offset(ctx, prefix_name);
    const line = std.fmt.allocPrint(ctx.alloc, "=== {s} ===", .{operation}) catch return where;
    write(ctx, prefix_name, line, true);
    return where;
}

/// Read up to `limit` bytes starting at `start`; "" on any error.
pub fn readFrom(ctx: *const Ctx, prefix_name: []const u8, start: u64, limit: usize) []const u8 {
    if (limit == 0) return "";
    const path = pathFor(ctx, prefix_name) catch return "";
    const st = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch return "";
    if (start >= st.size) return "";
    const want: usize = @intCast(@min(@as(u64, @intCast(limit)), st.size - start));
    const buf = ctx.alloc.alloc(u8, want) catch return "";
    const f = std.Io.Dir.cwd().openFile(ctx.io, path, .{}) catch return "";
    defer f.close(ctx.io);
    const got = f.readPositionalAll(ctx.io, buf, start) catch return "";
    return buf[0..got];
}

fn splitLines(alloc: std.mem.Allocator, text: []const u8) !std.ArrayList([]const u8) {
    var lines: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\n') {
            var line = text[start..i];
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            try lines.append(alloc, line);
            i += 1;
            start = i;
        } else if (text[i] == '\r') {
            try lines.append(alloc, text[start..i]);
            if (i + 1 < text.len and text[i + 1] == '\n') i += 2 else i += 1;
            start = i;
        } else {
            i += 1;
        }
    }
    if (start < text.len) {
        var line = text[start..];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        try lines.append(alloc, line);
    }
    return lines;
}

/// The last `lines` lines of a prefix log, joined with "\n".
pub fn tail(ctx: *const Ctx, prefix_name: []const u8, lines: usize) []const u8 {
    if (lines == 0) return "";
    const path = pathFor(ctx, prefix_name) catch return "";
    const text = ctx.readFileOrNull(path, 64 * 1024 * 1024) orelse return "";
    var all = splitLines(ctx.alloc, text) catch return "";
    defer all.deinit(ctx.alloc);
    if (all.items.len == 0) return "";
    const start_idx = if (all.items.len > lines) all.items.len - lines else 0;
    return std.mem.join(ctx.alloc, "\n", all.items[start_idx..]) catch "";
}

// Python-parity aliases.
pub fn logs_dir(ctx: *const Ctx) ![]const u8 { return logsDir(ctx); }
pub fn path_for(ctx: *const Ctx, prefix_name: []const u8) ![]const u8 { return pathFor(ctx, prefix_name); }
pub fn read_from(ctx: *const Ctx, prefix_name: []const u8, start: u64, limit: usize) []const u8 { return readFrom(ctx, prefix_name, start, limit); }
pub fn write_with_limit(ctx: *const Ctx, prefix_name: []const u8, text: []const u8, stamp: bool, max_bytes: usize) void { return writeWithLimit(ctx, prefix_name, text, stamp, max_bytes); }

// ------------------------------------------------------------------- tests --

const TestEnv = struct {
    ctx: Ctx,
    root: []const u8,
};

fn makeTestEnv(arena: *std.heap.ArenaAllocator) !TestEnv {
    const alloc = arena.allocator();
    const io = std.testing.io;
    const stamp = std.Io.Timestamp.now(io, .awake);
    const token: i64 = @intCast(@mod(stamp.nanoseconds, 1_000_000_000_000));
    const root = try std.fmt.allocPrint(alloc, "/tmp/aol-prefixlog-test-{d}-{d}", .{ std.os.linux.getpid(), token });
    const env_var = try std.fmt.allocPrintSentinel(alloc, "AFFINITY_MANAGER_HOME={s}", .{root}, 0);
    const env = try alloc.alloc([*:0]const u8, 1);
    env[0] = env_var.ptr;
    const ctx = Ctx{ .alloc = alloc, .io = io, .home = "/nonexistent-home", .environ = env };
    try ctx.makeDir(root);
    return .{ .ctx = ctx, .root = root };
}

test "prefixlog: two prefixes do not share a file and spacing stays distinct" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    write(&env.ctx, "Working", "one", true);
    write(&env.ctx, "3.3 Test", "two", true);
    const p1 = try pathFor(&env.ctx, "Working");
    const p2 = try pathFor(&env.ctx, "3.3 Test");
    try std.testing.expect(!std.mem.eql(u8, p1, p2));
    const content = try env.ctx.readFile(p1, 4096);
    try std.testing.expect(std.mem.indexOf(u8, content, "one") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "two") == null);
    try std.testing.expect(!std.mem.eql(u8, try pathFor(&env.ctx, "Affinity 33"), try pathFor(&env.ctx, "Affinity33")));
}

test "prefixlog: begin returns the offset the operation started at" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    write(&env.ctx, "Working", "before the operation", true);
    const start = begin(&env.ctx, "Working", "Install Affinity");
    write(&env.ctx, "Working", "during the operation", true);
    const text = readFrom(&env.ctx, "Working", start, 4096);
    try std.testing.expect(std.mem.indexOf(u8, text, "Install Affinity") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "during") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "before the operation") == null);
}

test "prefixlog: writing never raises even when the directory cannot be made" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    const blocker = try std.fs.path.join(arena.allocator(), &.{ env.root, "Manager" });
    try env.ctx.writeFile(blocker, "not a directory", null);
    write(&env.ctx, "Working", "this should vanish quietly", true);
    try std.testing.expect(!env.ctx.fileExists(try pathFor(&env.ctx, "Working")));
}

test "prefixlog: offset of an absent log is zero and reads are empty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    try std.testing.expectEqual(@as(u64, 0), offset(&env.ctx, "Never Used"));
    try std.testing.expectEqualStrings("", readFrom(&env.ctx, "Never Used", 0, 4096));
    try std.testing.expectEqualStrings("", tail(&env.ctx, "Never Used", 5));
}

test "prefixlog: a large log is rotated once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    var i: usize = 0;
    while (i < 60) : (i += 1) {
        const line = try std.fmt.allocPrint(arena.allocator(), "line {d} padding padding padding", .{i});
        writeWithLimit(&env.ctx, "Working", line, true, 200);
    }
    const path = try pathFor(&env.ctx, "Working");
    const rotated = try std.fmt.allocPrint(arena.allocator(), "{s}.1", .{path});
    try std.testing.expect(env.ctx.fileExists(rotated));
    const st = try std.Io.Dir.cwd().statFile(env.ctx.io, path, .{});
    try std.testing.expect(st.size < 2000);
}

test "prefixlog: tail returns the end and stamp works" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    var i: usize = 0;
    while (i < 50) : (i += 1) {
        const line = try std.fmt.allocPrint(arena.allocator(), "line {d}", .{i});
        write(&env.ctx, "Working", line, true);
    }
    const t = tail(&env.ctx, "Working", 3);
    try std.testing.expect(std.mem.indexOf(u8, t, "line 49") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, "line 10") == null);
    const all = readFrom(&env.ctx, "Working", 0, 100000);
    try std.testing.expect(all.len > 0 and all[0] == '[');

    write(&env.ctx, "Plain", "raw line\n", false);
    const raw = readFrom(&env.ctx, "Plain", 0, 4096);
    try std.testing.expectEqualStrings("raw line\n", raw);
}
