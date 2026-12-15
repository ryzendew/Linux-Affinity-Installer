//! Small filesystem/environment helpers shared by the manager engine
//! (`src/manager/`, a native port of AffinityManager/affinity_manager).
//!
//! The Python modules lean on pathlib/os for a handful of operations. In Zig
//! 0.18 every filesystem call goes through `std.Io`, so those helpers live
//! here once: environment lookup, home expansion, atomic writes with fsync,
//! directory listing and the common "does this exist / is this a directory"
//! questions. All returned paths are allocated in the caller's allocator (an
//! arena in tasks/tests), matching the rest of the engine.

const std = @import("std");

pub const Ctx = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    /// Raw POSIX environment block (`[*:0]const u8` entries), as carried by
    /// `provision.RunCtx.environ_entries`. May be empty; lookups then return
    /// null and callers use defaults.
    environ: []const [*:0]const u8 = &.{},

    pub fn getenv(self: *const Ctx, key: []const u8) ?[]const u8 {
        for (self.environ) |entry| {
            const s = std.mem.span(entry);
            if (s.len > key.len and std.mem.startsWith(u8, s, key) and s[key.len] == '=') {
                const v = std.mem.trim(u8, s[key.len + 1 ..], " \t\r\n");
                if (v.len > 0) return v;
            }
        }
        return null;
    }

    pub fn path(self: *const Ctx, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.alloc, fmt, args);
    }

    pub fn join(self: *const Ctx, parts: []const []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (parts, 0..) |part, i| {
            if (i > 0 and !(out.items.len > 0 and out.items[out.items.len - 1] == '/')) try out.append(self.alloc, '/');
            try out.appendSlice(self.alloc, part);
        }
        return out.items;
    }

    /// `Path.expanduser()`: leading `~` or `~/…` becomes `home/…`.
    pub fn expandHome(self: *const Ctx, p: []const u8) ![]const u8 {
        if (std.mem.eql(u8, p, "~")) return self.alloc.dupe(u8, self.home);
        if (std.mem.startsWith(u8, p, "~/")) return std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ self.home, p[2..] });
        return self.alloc.dupe(u8, p);
    }

    pub fn xdgDataHome(self: *const Ctx) ![]const u8 {
        if (self.getenv("XDG_DATA_HOME")) |v| return self.expandHome(v);
        return std.fmt.allocPrint(self.alloc, "{s}/.local/share", .{self.home});
    }

    pub fn xdgConfigHome(self: *const Ctx) ![]const u8 {
        if (self.getenv("XDG_CONFIG_HOME")) |v| return self.expandHome(v);
        return std.fmt.allocPrint(self.alloc, "{s}/.config", .{self.home});
    }

    pub fn exists(self: *const Ctx, p: []const u8) bool {
        _ = std.Io.Dir.cwd().statFile(self.io, p, .{}) catch return false;
        return true;
    }

    pub fn fileExists(self: *const Ctx, p: []const u8) bool {
        const st = std.Io.Dir.cwd().statFile(self.io, p, .{}) catch return false;
        return st.kind == .file;
    }

    pub fn dirExists(self: *const Ctx, p: []const u8) bool {
        const st = std.Io.Dir.cwd().statFile(self.io, p, .{}) catch return false;
        return st.kind == .directory;
    }

    pub fn isSymlink(self: *const Ctx, p: []const u8) bool {
        const st = std.Io.Dir.cwd().statFile(self.io, p, .{ .follow_symlinks = false }) catch return false;
        return st.kind == .sym_link;
    }

    pub fn readLink(self: *const Ctx, p: []const u8) ![]const u8 {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = try std.Io.Dir.cwd().readLink(self.io, p, &buf);
        return self.alloc.dupe(u8, buf[0..n]);
    }

    pub fn readFile(self: *const Ctx, p: []const u8, max: usize) ![]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(self.io, p, self.alloc, .limited(max));
    }

    pub fn readFileOrNull(self: *const Ctx, p: []const u8, max: usize) ?[]const u8 {
        return self.readFile(p, max) catch null;
    }

    pub fn makeDir(self: *const Ctx, p: []const u8) !void {
        std.Io.Dir.cwd().createDirPath(self.io, p) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }

    /// Write a file atomically: parent directories, `.tmp` beside it, flush +
    /// fsync, rename over the target. The same discipline as registry.py's
    /// save() and settings.py.
    pub fn writeFileAtomic(self: *const Ctx, p: []const u8, data: []const u8, mode: ?u32) !void {
        if (std.fs.path.dirname(p)) |dir| try self.makeDir(dir);
        const tmp = try std.fmt.allocPrint(self.alloc, "{s}.tmp", .{p});
        {
            const f = try std.Io.Dir.cwd().createFile(self.io, tmp, .{ .truncate = true });
            defer f.close(self.io);
            try f.writeStreamingAll(self.io, data);
            f.sync(self.io) catch {};
            if (mode) |m| f.setPermissions(self.io, std.Io.File.Permissions.fromMode(m)) catch {};
        }
        errdefer std.Io.Dir.cwd().deleteFile(self.io, tmp) catch {};
        try std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), p, self.io);
    }

    pub fn writeFile(self: *const Ctx, p: []const u8, data: []const u8, mode: ?u32) !void {
        if (std.fs.path.dirname(p)) |dir| try self.makeDir(dir);
        {
            const f = try std.Io.Dir.cwd().createFile(self.io, p, .{ .truncate = true });
            defer f.close(self.io);
            try f.writeStreamingAll(self.io, data);
            if (mode) |m| f.setPermissions(self.io, std.Io.File.Permissions.fromMode(m)) catch {};
        }
    }

    pub fn removeFile(self: *const Ctx, p: []const u8) bool {
        std.Io.Dir.cwd().deleteFile(self.io, p) catch return false;
        return true;
    }

    pub fn removeTree(self: *const Ctx, p: []const u8) bool {
        std.Io.Dir.cwd().deleteTree(self.io, p) catch return false;
        return true;
    }

    pub fn rename(self: *const Ctx, old: []const u8, new: []const u8) !void {
        if (std.fs.path.dirname(new)) |dir| try self.makeDir(dir);
        try std.Io.Dir.cwd().rename(old, std.Io.Dir.cwd(), new, self.io);
    }

    pub fn nowSecs(self: *const Ctx) i64 {
        return std.Io.Timestamp.now(self.io, .real).toSeconds();
    }

    pub fn physicalDisk(self: *const Ctx, p: []const u8) ?[]const u8 {
        _ = self;
        _ = p;
        return null;
    }
};

/// Make a Ctx from the run context fields used across the codebase.
pub fn fromParts(alloc: std.mem.Allocator, io: std.Io, home: []const u8, environ: []const [*:0]const u8) Ctx {
    return .{ .alloc = alloc, .io = io, .home = home, .environ = environ };
}

/// Serialize a string as a JSON string literal (quotes included).
pub fn jsonQuote(out: *std.ArrayList(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    try out.append(alloc, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(alloc, "\\\""),
            '\\' => try out.appendSlice(alloc, "\\\\"),
            '\n' => try out.appendSlice(alloc, "\\n"),
            '\r' => try out.appendSlice(alloc, "\\r"),
            '\t' => try out.appendSlice(alloc, "\\t"),
            0...8, 11, 12, 14...31 => {
                var buf: [8]u8 = undefined;
                const esc = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c}) catch unreachable;
                try out.appendSlice(alloc, esc);
            },
            else => try out.append(alloc, c),
        }
    }
    try out.append(alloc, '"');
}

/// Format a UTC timestamp close to Python's `datetime.now(timezone.utc)
/// .replace(microsecond=0).isoformat()` (e.g. 2026-12-14T23:00:00+00:00).
pub fn isoNow(alloc: std.mem.Allocator, secs: i64) ![]const u8 {
    if (secs < 0) return std.fmt.allocPrint(alloc, "{d}", .{secs});
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(secs) };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(alloc, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}+00:00", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    });
}

const LocalTm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long,
    tm_zone: ?[*:0]const u8,
};
extern "c" fn localtime_r(timep: *const c_long, result: *LocalTm) ?*LocalTm;

/// Local wall-clock `YYYYmmdd-HHMMSS` like Python's `time.strftime(STAMP)`
/// (backup/snapshot directory names and `taken` fields are local time).
pub fn compactStamp(alloc: std.mem.Allocator, secs: i64) ![]const u8 {
    if (secs < 0) return alloc.dupe(u8, "19700101-000000");
    var t: c_long = @intCast(secs);
    var tm: LocalTm = undefined;
    if (localtime_r(&t, &tm) != null) {
        const mon: u32 = @intCast(tm.tm_mon + 1);
        const mday: u32 = @intCast(tm.tm_mday);
        const hour: u32 = @intCast(tm.tm_hour);
        const min: u32 = @intCast(tm.tm_min);
        const sec: u32 = @intCast(tm.tm_sec);
        const year_i: i32 = tm.tm_year + 1900;
        const year: u32 = if (year_i > 0) @intCast(year_i) else 1970;
        return std.fmt.allocPrint(alloc, "{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{
            year, mon, mday, hour, min, sec,
        });
    }
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(secs) };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(alloc, "{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    });
}

pub fn epochFromFields(year: u16, month: u8, day: u8, hour: u8, min: u8, sec: u8) i64 {
    var days: i64 = 0;
    var y: u16 = 1970;
    while (y < year) : (y += 1) {
        days += if (std.time.epoch.isLeapYear(y)) 366 else 365;
    }
    var m: u4 = 1;
    while (m < month) : (m += 1) {
        const months = [_]u5{ 0, 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
        var add: i64 = months[m];
        if (m == 2 and std.time.epoch.isLeapYear(year)) add += 1;
        days += add;
    }
    days += @as(i64, day) - 1;
    return days * 86400 + @as(i64, hour) * 3600 + @as(i64, min) * 60 + sec;
}

pub fn isAlnum(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9');
}

test "context helpers: expandHome, xdg homes, jsonQuote" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = [_][*:0]const u8{ "XDG_DATA_HOME=/tmp/data", "XDG_CONFIG_HOME=" };
    const ctx = Ctx{ .alloc = a, .io = std.testing.io, .home = "/home/u", .environ = &env };
    try std.testing.expectEqualStrings("/home/u/x", try ctx.expandHome("~/x"));
    try std.testing.expectEqualStrings("/tmp/data", try ctx.xdgDataHome());
    try std.testing.expectEqualStrings("/home/u/.config", try ctx.xdgConfigHome());
    try std.testing.expectEqualStrings("/home/u/.AffinityLinux", try ctx.expandHome("~/.AffinityLinux"));
    var out: std.ArrayList(u8) = .empty;
    try jsonQuote(&out, a, "a\"b\\c\n");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\n\"", out.items);
}
