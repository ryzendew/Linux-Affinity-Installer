//! Manager settings, kept in `<manager_dir>/settings.json`.
//!
//! Port of `AffinityManager/affinity_manager/settings.py`. The base directory
//! pointer stays in ~/.config/AffinityLinuxManager/base_dir; everything else
//! lives with the rest of the manager's metadata.

const std = @import("std");
const ctx_mod = @import("ctx.zig");
const registry = @import("registry.zig");
const Ctx = ctx_mod.Ctx;

/// A JSON setting value. Scalars are the common case; arrays and objects
/// are kept too so loading/saving one setting never drops data written by a
/// newer manager (e.g. backup_recent_locations).
pub const Value = union(enum) {
    null,
    bool: bool,
    integer: i64,
    float: f64,
    string: []const u8,
    array: []Value,
    object: []Pair,
};

pub const Pair = struct {
    key: []const u8,
    value: Value,
};

/// Ordered settings dictionary (order preserved across load/save).
pub const Settings = struct {
    pairs: std.ArrayList(Pair) = .empty,

    pub fn get(self: *const Settings, key: []const u8) ?Value {
        for (self.pairs.items) |p| {
            if (std.mem.eql(u8, p.key, key)) return p.value;
        }
        return null;
    }

    /// Insert or replace a key. Keys and string values are duplicated into
    /// `alloc`.
    pub fn put(self: *Settings, alloc: std.mem.Allocator, key: []const u8, value: Value) !void {
        const owned = try ownValue(alloc, value);
        for (self.pairs.items) |*p| {
            if (std.mem.eql(u8, p.key, key)) {
                p.value = owned;
                return;
            }
        }
        try self.pairs.append(alloc, .{
            .key = try alloc.dupe(u8, key),
            .value = owned,
        });
    }

    pub fn deinit(self: *Settings, alloc: std.mem.Allocator) void {
        self.pairs.deinit(alloc);
    }
};

fn ownValue(alloc: std.mem.Allocator, value: Value) !Value {
    return switch (value) {
        .string => |s| Value{ .string = try alloc.dupe(u8, s) },
        .array => |items| blk: {
            const owned = try alloc.alloc(Value, items.len);
            for (items, 0..) |item, i| owned[i] = try ownValue(alloc, item);
            break :blk Value{ .array = owned };
        },
        .object => |pairs| blk: {
            const owned = try alloc.alloc(Pair, pairs.len);
            for (pairs, 0..) |pair, i| {
                owned[i] = .{
                    .key = try alloc.dupe(u8, pair.key),
                    .value = try ownValue(alloc, pair.value),
                };
            }
            break :blk Value{ .object = owned };
        },
        else => value,
    };
}

fn valueFromJson(alloc: std.mem.Allocator, v: std.json.Value) !Value {
    return switch (v) {
        .null => Value{ .null = {} },
        .bool => |b| Value{ .bool = b },
        .integer => |i| Value{ .integer = i },
        .float => |f| Value{ .float = f },
        .number_string => |s| blk: {
            if (std.fmt.parseInt(i64, s, 10)) |i| {
                break :blk Value{ .integer = i };
            } else |_| {}
            if (std.fmt.parseFloat(f64, s)) |f| {
                break :blk Value{ .float = f };
            } else |_| {}
            break :blk Value{ .null = {} };
        },
        .string => |s| Value{ .string = try alloc.dupe(u8, s) },
        .array => |items| blk: {
            const owned = try alloc.alloc(Value, items.items.len);
            for (items.items, 0..) |item, i| owned[i] = try valueFromJson(alloc, item);
            break :blk Value{ .array = owned };
        },
        .object => |obj| blk: {
            var owned = try alloc.alloc(Pair, obj.count());
            var it = obj.iterator();
            var i: usize = 0;
            while (it.next()) |entry| : (i += 1) {
                owned[i] = .{
                    .key = try alloc.dupe(u8, entry.key_ptr.*),
                    .value = try valueFromJson(alloc, entry.value_ptr.*),
                };
            }
            break :blk Value{ .object = owned };
        },
    };
}

/// Path to `<manager_dir>/settings.json`.
pub fn path(ctx: *const Ctx) ![]const u8 {
    const dir = try registry.managerDir(ctx);
    return ctx.join(&.{ dir, "settings.json" });
}

/// Load the settings dictionary; missing/corrupt/non-object files yield an
/// empty dictionary.
pub fn load(ctx: *const Ctx) !Settings {
    const alloc = ctx.alloc;
    var s = Settings{};
    const p = try path(ctx);
    const text = ctx.readFileOrNull(p, 16 * 1024 * 1024) orelse return s;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, text, .{}) catch return s;
    defer parsed.deinit();
    if (parsed.value != .object) return s;
    var it = parsed.value.object.iterator();
    while (it.next()) |entry| {
        const val = try valueFromJson(alloc, entry.value_ptr.*);
        try s.pairs.append(alloc, .{
            .key = try alloc.dupe(u8, entry.key_ptr.*),
            .value = val,
        });
    }
    return s;
}

fn appendValue(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: Value) !void {
    switch (value) {
        .null => try out.appendSlice(alloc, "null"),
        .bool => |b| try out.appendSlice(alloc, if (b) "true" else "false"),
        .integer => |i| try out.print(alloc, "{d}", .{i}),
        .float => |f| try out.print(alloc, "{d}", .{f}),
        .string => |s| try ctx_mod.jsonQuote(out, alloc, s),
        .array => |items| {
            try out.append(alloc, '[');
            for (items, 0..) |item, i| {
                if (i > 0) try out.appendSlice(alloc, ", ");
                try appendValue(out, alloc, item);
            }
            try out.append(alloc, ']');
        },
        .object => |pairs| {
            try out.append(alloc, '{');
            for (pairs, 0..) |pair, i| {
                if (i > 0) try out.appendSlice(alloc, ", ");
                try ctx_mod.jsonQuote(out, alloc, pair.key);
                try out.appendSlice(alloc, ": ");
                try appendValue(out, alloc, pair.value);
            }
            try out.append(alloc, '}');
        },
    }
}

/// Write the settings dictionary atomically (`.json.tmp` then rename).
pub fn save(ctx: *const Ctx, s: *const Settings) !void {
    const alloc = ctx.alloc;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    if (s.pairs.items.len == 0) {
        try out.appendSlice(alloc, "{}\n");
    } else {
        try out.appendSlice(alloc, "{\n");
        for (s.pairs.items, 0..) |p, i| {
            if (i > 0) try out.appendSlice(alloc, ",\n");
            try out.appendSlice(alloc, "  ");
            try ctx_mod.jsonQuote(&out, alloc, p.key);
            try out.appendSlice(alloc, ": ");
            try appendValue(&out, alloc, p.value);
        }
        try out.appendSlice(alloc, "\n}\n");
    }
    const p = try path(ctx);
    try ctx.writeFileAtomic(p, out.items, null);
}

/// Get one setting (null when missing or unreadable). The returned string
/// slice is allocated in `ctx.alloc`.
pub fn get(ctx: *const Ctx, key: []const u8) ?Value {
    var s = load(ctx) catch return null;
    defer s.deinit(ctx.alloc);
    return s.get(key);
}

/// Get a setting or a caller-provided default Value.
pub fn getOr(ctx: *const Ctx, key: []const u8, default: Value) Value {
    return get(ctx, key) orelse default;
}

pub fn getString(ctx: *const Ctx, key: []const u8) ?[]const u8 {
    const v = get(ctx, key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

pub fn getInt(ctx: *const Ctx, key: []const u8) ?i64 {
    const v = get(ctx, key) orelse return null;
    return switch (v) {
        .integer => |i| i,
        .float => |f| if (std.math.isFinite(f)) @intFromFloat(f) else null,
        else => null,
    };
}

pub fn getBool(ctx: *const Ctx, key: []const u8) ?bool {
    const v = get(ctx, key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

/// Set one setting, preserving all others.
pub fn set(ctx: *const Ctx, key: []const u8, value: Value) !void {
    var s = try load(ctx);
    defer s.deinit(ctx.alloc);
    try s.put(ctx.alloc, key, value);
    try save(ctx, &s);
}

pub fn setString(ctx: *const Ctx, key: []const u8, value: []const u8) !void {
    try set(ctx, key, .{ .string = value });
}

pub fn setInt(ctx: *const Ctx, key: []const u8, value: i64) !void {
    try set(ctx, key, .{ .integer = value });
}

pub fn setBool(ctx: *const Ctx, key: []const u8, value: bool) !void {
    try set(ctx, key, .{ .bool = value });
}

// Python-parity aliases.
pub fn get_or(ctx: *const Ctx, key: []const u8, default: Value) Value { return getOr(ctx, key, default); }
pub fn get_string(ctx: *const Ctx, key: []const u8) ?[]const u8 { return getString(ctx, key); }
pub fn get_int(ctx: *const Ctx, key: []const u8) ?i64 { return getInt(ctx, key); }
pub fn get_bool(ctx: *const Ctx, key: []const u8) ?bool { return getBool(ctx, key); }
pub fn set_string(ctx: *const Ctx, key: []const u8, value: []const u8) !void { return setString(ctx, key, value); }
pub fn set_int(ctx: *const Ctx, key: []const u8, value: i64) !void { return setInt(ctx, key, value); }
pub fn set_bool(ctx: *const Ctx, key: []const u8, value: bool) !void { return setBool(ctx, key, value); }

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
    const root = try std.fmt.allocPrint(alloc, "/tmp/aol-settings-test-{d}-{d}", .{ std.os.linux.getpid(), token });
    const env_var = try std.fmt.allocPrintSentinel(alloc, "AFFINITY_MANAGER_HOME={s}", .{root}, 0);
    const env = try alloc.alloc([*:0]const u8, 1);
    env[0] = env_var.ptr;
    const ctx = Ctx{ .alloc = alloc, .io = io, .home = "/nonexistent-home", .environ = env };
    try ctx.makeDir(root);
    return .{ .ctx = ctx, .root = root };
}

test "settings: path lives with the manager metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    try std.testing.expectEqualStrings(
        try std.fs.path.join(a, &.{ env.root, "Manager", "settings.json" }),
        try path(&env.ctx),
    );
}

test "settings: strings, ints and bools round trip; missing keys are null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);

    try std.testing.expect(get(&env.ctx, "absent") == null);
    try std.testing.expect(getString(&env.ctx, "absent") == null);
    try std.testing.expect(getInt(&env.ctx, "absent") == null);
    try std.testing.expect(getBool(&env.ctx, "absent") == null);

    try setString(&env.ctx, "installer_script", "/tmp/installer.py");
    try setInt(&env.ctx, "scale", 125);
    try setBool(&env.ctx, "dark", true);
    try setBool(&env.ctx, "remember", false);

    try std.testing.expectEqualStrings("/tmp/installer.py", getString(&env.ctx, "installer_script").?);
    try std.testing.expectEqual(@as(?i64, 125), getInt(&env.ctx, "scale"));
    try std.testing.expectEqual(@as(?bool, true), getBool(&env.ctx, "dark"));
    try std.testing.expectEqual(@as(?bool, false), getBool(&env.ctx, "remember"));
    try std.testing.expect(getString(&env.ctx, "scale") == null);
    try std.testing.expect(getBool(&env.ctx, "installer_script") == null);

    // Setting one key preserves the others.
    try setString(&env.ctx, "installer_script", "/tmp/other.py");
    try std.testing.expectEqualStrings("/tmp/other.py", getString(&env.ctx, "installer_script").?);
    try std.testing.expectEqual(@as(?i64, 125), getInt(&env.ctx, "scale"));
    try std.testing.expectEqual(@as(?bool, true), getBool(&env.ctx, "dark"));
    try std.testing.expectEqual(@as(?bool, false), getBool(&env.ctx, "remember"));

    const p = try path(&env.ctx);
    try std.testing.expect(env.ctx.fileExists(p));
    try std.testing.expect(!env.ctx.exists(try std.fmt.allocPrint(a, "{s}.tmp", .{p})));
}

test "settings: corrupt or non-object files yield defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    const p = try path(&env.ctx);
    try env.ctx.writeFile(p, "{ not json", null);
    try std.testing.expect(get(&env.ctx, "x") == null);
    try std.testing.expectEqual(@as(i64, 42), getOr(&env.ctx, "x", .{ .integer = 42 }).integer);
    try env.ctx.writeFile(p, "[1, 2, 3]\n", null);
    try std.testing.expect(getString(&env.ctx, "x") == null);
    try setBool(&env.ctx, "ok", true);
    try std.testing.expectEqual(@as(?bool, true), getBool(&env.ctx, "ok"));
}

test "settings: Value.null and float round trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    try set(&env.ctx, "nothing", .{ .null = {} });
    try set(&env.ctx, "ratio", .{ .float = 1.5 });
    const v = get(&env.ctx, "nothing").?;
    try std.testing.expect(v == .null);
    const f = get(&env.ctx, "ratio").?;
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), f.float, 1e-9);
}


test "settings: arrays and objects survive unrelated scalar writes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try makeTestEnv(&arena);
    defer _ = env.ctx.removeTree(env.root);
    const p = try path(&env.ctx);
    try env.ctx.writeFile(p,
        "{\"backup_recent_locations\": [\"/backups/a\", \"/backups/b\"], \"nested\": {\"x\": [1, true, null], \"y\": \"z\"}, \"theme\": \"dark\"}\n",
        null);
    try std.testing.expectEqualStrings("dark", getString(&env.ctx, "theme").?);
    try setInt(&env.ctx, "text_size", 15);
    const arr = get(&env.ctx, "backup_recent_locations").?;
    try std.testing.expect(arr == .array);
    try std.testing.expectEqual(@as(usize, 2), arr.array.len);
    try std.testing.expectEqualStrings("/backups/b", arr.array[1].string);
    const nested = get(&env.ctx, "nested").?;
    try std.testing.expect(nested == .object);
    try std.testing.expectEqualStrings("z", nested.object[1].value.string);
    // round-trip through another scalar write still keeps both
    try setString(&env.ctx, "theme", "light");
    var again = try load(&env.ctx);
    defer again.deinit(env.ctx.alloc);
    try std.testing.expect(again.get("nested").? == .object);
    try std.testing.expect((again.get("backup_recent_locations").?).array.len == 2);
}
