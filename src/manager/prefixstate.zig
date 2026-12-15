//! What condition a prefix is in, and what would fix it.
//!
//! Port of `AffinityManager/affinity_manager/prefixstate.py`. Every state is
//! decided from evidence on disk (`probe.describe`) except WORKING and
//! INCOMPLETE, which the registry records itself. ORDER is both display order
//! and classification precedence; classify() checks in the same order.

const std = @import("std");
const ctx_mod = @import("ctx.zig");
const probe = @import("probe.zig");
const Ctx = ctx_mod.Ctx;

pub const NEW = "new";
pub const MISSING = "missing";
pub const NOT_A_PREFIX = "not-a-prefix";
pub const NO_WINE = "no-wine";
pub const NO_AFFINITY = "no-affinity";
pub const INCOMPLETE = "incomplete";
pub const WORKING = "working";
pub const RUNNING = "running";
pub const READY = "ready";

/// Worst first; classify() checks in this same order.
pub const ORDER = [_][]const u8{
    NEW,
    MISSING,
    NOT_A_PREFIX,
    INCOMPLETE,
    WORKING,
    NO_WINE,
    NO_AFFINITY,
    RUNNING,
    READY,
};

pub const LABELS = std.StaticStringMap([]const u8).initComptime(.{
    .{ NEW, "Not set up yet" },
    .{ MISSING, "Missing" },
    .{ NOT_A_PREFIX, "Not a Wine prefix" },
    .{ NO_WINE, "No Wine build" },
    .{ NO_AFFINITY, "Affinity not installed" },
    .{ INCOMPLETE, "Unfinished" },
    .{ WORKING, "Working" },
    .{ RUNNING, "Running" },
    .{ READY, "Ready" },
});

/// Whether an operation may be started against a prefix in this state at all.
const BLOCKS_OPERATIONS = [_][]const u8{ MISSING, RUNNING, WORKING };
/// Wanting attention is not the same as being broken.
const NEEDS_ATTENTION = [_][]const u8{ MISSING, NOT_A_PREFIX, NO_WINE, NO_AFFINITY, INCOMPLETE };
/// A new prefix needs setting up, which is the next thing to do.
const NEEDS_SETUP = [_][]const u8{ NEW, NO_WINE, NO_AFFINITY };

fn inList(list: []const []const u8, name: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

pub fn labelFor(name: []const u8) []const u8 {
    return LABELS.get(name) orelse name;
}

pub const State = struct {
    name: []const u8,
    label: []const u8,
    detail: []const u8,
    suggestion: ?[]const u8 = null,
    last_operation: ?[]const u8 = null,

    pub fn blocksOperations(self: *const State) bool {
        return inList(&BLOCKS_OPERATIONS, self.name);
    }

    pub fn needsAttention(self: *const State) bool {
        return inList(&NEEDS_ATTENTION, self.name);
    }

    pub fn needsSetup(self: *const State) bool {
        return inList(&NEEDS_SETUP, self.name);
    }

    // Python-parity aliases.
    pub fn blocks_operations(self: *const State) bool {
        return self.blocksOperations();
    }
    pub fn needs_attention(self: *const State) bool {
        return self.needsAttention();
    }
    pub fn needs_setup(self: *const State) bool {
        return self.needsSetup();
    }
};

/// The only registry-row fields classify() needs.
pub const EntryInfo = struct {
    state: ?[]const u8 = null,
    operation: ?[]const u8 = null,
};

fn stateIs(state: ?[]const u8, name: []const u8) bool {
    const st = state orelse return false;
    return std.mem.eql(u8, st, name);
}

/// The condition of one prefix.
///
/// `entry` is its registry row (state/operation); `facts` is a
/// `probe.describe()` result, accepted so a caller refreshing a whole list
/// pays for one pass per prefix rather than two.
pub fn classify(ctx: *const Ctx, prefix: []const u8, entry: EntryInfo, facts: ?probe.Facts) !State {
    const alloc = ctx.alloc;
    const path = try ctx.expandHome(prefix);
    const f = if (facts) |given| given else try probe.describe(ctx, path);
    const operation = entry.operation;

    // Before MISSING: "you added this and have not set it up" is more useful
    // than "there is nothing there" -- both true, one worth reading.
    if (stateIs(entry.state, NEW) and !f.is_prefix) {
        return .{
            .name = NEW,
            .label = labelFor(NEW),
            .detail = "Added to the list, but nothing has been installed into it yet.",
            .suggestion = "Run setup to create the prefix and install Affinity.",
        };
    }

    if (!f.exists) {
        return .{
            .name = MISSING,
            .label = labelFor(MISSING),
            .detail = try std.fmt.allocPrint(alloc, "Nothing at {s}.", .{path}),
            .suggestion = "Remove it from the list, or point the entry at where it moved to.",
        };
    }

    if (!f.is_prefix) {
        return .{
            .name = NOT_A_PREFIX,
            .label = labelFor(NOT_A_PREFIX),
            .detail = try std.fmt.allocPrint(alloc, "{s} has no drive_c and dosdevices.", .{path}),
            .suggestion = "Set it up as a new prefix, or remove it from the list. Nothing here will install into a directory that is not a prefix.",
        };
    }

    // An unfinished operation outranks what is on disk.
    if (stateIs(entry.state, INCOMPLETE)) {
        return .{
            .name = INCOMPLETE,
            .label = labelFor(INCOMPLETE),
            .detail = try interruptedDetail(alloc, operation),
            .suggestion = try interruptedSuggestion(alloc, operation, f),
            .last_operation = operation,
        };
    }

    if (stateIs(entry.state, WORKING)) {
        return .{
            .name = WORKING,
            .label = labelFor(WORKING),
            .detail = try std.fmt.allocPrint(alloc, "{s} is running.", .{operation orelse "An operation"}),
            .suggestion = null,
            .last_operation = operation,
        };
    }

    if (f.wine_builds.len == 0) {
        return .{
            .name = NO_WINE,
            .label = labelFor(NO_WINE),
            .detail = "The prefix has no Wine build in it.",
            .suggestion = "Run setup: it installs a Wine build into the prefix.",
        };
    }

    if (!f.has_affinity) {
        return .{
            .name = NO_AFFINITY,
            .label = labelFor(NO_AFFINITY),
            .detail = "Wine is here but Affinity is not installed.",
            .suggestion = "Run setup and give it the Affinity installer.",
        };
    }

    if (f.running) {
        const detail = if (f.pids.len > 0)
            try std.fmt.allocPrint(alloc, "Affinity is running (pid {d}).", .{f.pids[0]})
        else
            "Affinity is running.";
        return .{
            .name = RUNNING,
            .label = labelFor(RUNNING),
            .detail = detail,
            .suggestion = "Close Affinity before changing anything in this prefix.",
        };
    }

    var parts: std.ArrayList([]const u8) = .empty;
    if (f.affinity_version) |v| {
        if (v.len > 0) {
            try parts.append(alloc, try std.fmt.allocPrint(alloc, "Affinity {s}", .{v}));
        } else {
            try parts.append(alloc, "Affinity installed");
        }
    } else {
        try parts.append(alloc, "Affinity installed");
    }
    if (f.wine) |w| {
        if (w.len > 0) {
            try parts.append(alloc, try std.fmt.allocPrint(alloc, "Wine {s}", .{w}));
        }
    }
    return .{
        .name = READY,
        .label = labelFor(READY),
        .detail = try std.mem.join(alloc, " · ", parts.items),
    };
}

pub fn interruptedDetail(alloc: std.mem.Allocator, operation: ?[]const u8) ![]const u8 {
    const what = if (operation) |op| if (op.len > 0) op else "An operation" else "An operation";
    return std.fmt.allocPrint(alloc, "{s} was interrupted and did not finish.", .{what});
}

pub fn interrupted_detail(alloc: std.mem.Allocator, operation: ?[]const u8) ![]const u8 {
    return interruptedDetail(alloc, operation);
}

/// Say something useful, and only when there is something useful to say.
pub fn interruptedSuggestion(alloc: std.mem.Allocator, operation: ?[]const u8, facts: probe.Facts) ![]const u8 {
    const raw_op = operation orelse "";
    const op = try std.ascii.allocLowerString(alloc, raw_op);
    if (std.mem.indexOf(u8, op, "clone") != null or std.mem.indexOf(u8, op, "copy") != null) {
        return alloc.dupe(u8, "The copy is probably partial. Remove the destination and clone again rather than using it.");
    }
    if (std.mem.indexOf(u8, op, "clean") != null or std.mem.indexOf(u8, op, "remove") != null) {
        return alloc.dupe(u8, "Some of what was selected may still be there. Open Clean again to see what is left.");
    }
    if (facts.wine_builds.len == 0) {
        return alloc.dupe(u8, "No Wine build arrived. Run setup again; it will start over.");
    }
    if (!facts.has_affinity) {
        return alloc.dupe(u8, "Wine is installed but Affinity is not. Run setup again to finish.");
    }
    return alloc.dupe(u8, "Everything expected is present, so it may have finished after all. Run setup to check, or launch it and see.");
}

pub fn interrupted_suggestion(alloc: std.mem.Allocator, operation: ?[]const u8, facts: probe.Facts) ![]const u8 {
    return interruptedSuggestion(alloc, operation, facts);
}

/// Turn every WORKING row into INCOMPLETE. Generic over any mutable slice of
/// entries with a nullable `state` field (works for `registry.Entry`).
/// Returns the rows that changed.
pub fn recoverInterrupted(alloc: std.mem.Allocator, entries: anytype) ![]@TypeOf(&entries[0]) {
    const Ptr = @TypeOf(&entries[0]);
    var changed: std.ArrayList(Ptr) = .empty;
    for (entries) |*entry| {
        if (entry.state) |st| {
            if (std.mem.eql(u8, st, WORKING)) {
                entry.state = INCOMPLETE;
                try changed.append(alloc, entry);
            }
        }
    }
    return changed.toOwnedSlice(alloc);
}

pub fn recover_interrupted(alloc: std.mem.Allocator, entries: anytype) ![]@TypeOf(&entries[0]) {
    return recoverInterrupted(alloc, entries);
}

// ------------------------------------------------------------------- tests --

fn baseFacts() probe.Facts {
    return .{
        .path = "/tmp/prefix",
        .exists = true,
        .is_prefix = true,
        .has_affinity = true,
        .affinity_version = "3.3.0.4850",
        .wine = "ElementalWarrior-wine-11.16",
        .wine_builds = &[_][]const u8{"ElementalWarrior-wine-11.16"},
        .running = false,
        .pids = &[_]i32{},
    };
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) != null);
}

test "prefixstate: ready reports what is there" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = Ctx{ .alloc = arena.allocator(), .io = std.testing.io, .home = "/nonexistent", .environ = &.{} };
    const s = try classify(&ctx, "/tmp/prefix", .{}, baseFacts());
    try std.testing.expectEqualStrings(READY, s.name);
    try expectContains(s.detail, "3.3.0.4850");
    try std.testing.expect(!s.needsAttention());
    try std.testing.expect(!s.blocksOperations());
}

test "prefixstate: missing directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = Ctx{ .alloc = arena.allocator(), .io = std.testing.io, .home = "/nonexistent", .environ = &.{} };
    var f = baseFacts();
    f.exists = false;
    const s = try classify(&ctx, "/tmp/gone", .{}, f);
    try std.testing.expectEqualStrings(MISSING, s.name);
    try std.testing.expect(s.blocksOperations());
    try std.testing.expect(s.suggestion != null);
}

test "prefixstate: a directory that is not a prefix is not told to install Affinity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = Ctx{ .alloc = arena.allocator(), .io = std.testing.io, .home = "/nonexistent", .environ = &.{} };
    var f = baseFacts();
    f.is_prefix = false;
    const s = try classify(&ctx, "/tmp/prefix", .{}, f);
    try std.testing.expectEqualStrings(NOT_A_PREFIX, s.name);
    const sugg = try std.ascii.allocLowerString(arena.allocator(), s.suggestion.?);
    try expectContains(sugg, "not a prefix");
}

test "prefixstate: worst first -- no wine outranks no affinity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = Ctx{ .alloc = arena.allocator(), .io = std.testing.io, .home = "/nonexistent", .environ = &.{} };
    var f = baseFacts();
    f.wine_builds = &[_][]const u8{};
    f.has_affinity = false;
    const s = try classify(&ctx, "/tmp/prefix", .{}, f);
    try std.testing.expectEqualStrings(NO_WINE, s.name);
}

test "prefixstate: running blocks operations and names the pid" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = Ctx{ .alloc = arena.allocator(), .io = std.testing.io, .home = "/nonexistent", .environ = &.{} };
    var f = baseFacts();
    f.running = true;
    f.pids = &[_]i32{4242};
    const s = try classify(&ctx, "/tmp/prefix", .{}, f);
    try std.testing.expectEqualStrings(RUNNING, s.name);
    try std.testing.expect(s.blocksOperations());
    try expectContains(s.detail, "4242");
}

test "prefixstate: an interrupted install does not report ready" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = Ctx{ .alloc = arena.allocator(), .io = std.testing.io, .home = "/nonexistent", .environ = &.{} };
    const entry = EntryInfo{ .state = INCOMPLETE, .operation = "Install Affinity" };
    const s = try classify(&ctx, "/tmp/prefix", entry, baseFacts());
    try std.testing.expectEqualStrings(INCOMPLETE, s.name);
    try std.testing.expect(s.needsAttention());
    try std.testing.expectEqualStrings("Install Affinity", s.last_operation.?);
    try expectContains(s.detail, "did not finish");
}

test "prefixstate: the suggestion fits the operation that was interrupted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ctx = Ctx{ .alloc = a, .io = std.testing.io, .home = "/nonexistent", .environ = &.{} };
    {
        const entry = EntryInfo{ .state = INCOMPLETE, .operation = "Clone prefix" };
        const s = try classify(&ctx, "/tmp/prefix", entry, baseFacts());
        const sugg = try std.ascii.allocLowerString(a, s.suggestion.?);
        try expectContains(sugg, "partial");
    }
    {
        var f = baseFacts();
        f.has_affinity = false;
        const entry = EntryInfo{ .state = INCOMPLETE, .operation = "Install Affinity" };
        const s = try classify(&ctx, "/tmp/prefix", entry, f);
        const sugg = try std.ascii.allocLowerString(a, s.suggestion.?);
        try expectContains(sugg, "setup again");
    }
    {
        var f = baseFacts();
        f.wine_builds = &[_][]const u8{};
        const entry = EntryInfo{ .state = INCOMPLETE, .operation = "Install Affinity" };
        const s = try classify(&ctx, "/tmp/prefix", entry, f);
        try expectContains(s.suggestion.?, "No Wine build arrived");
    }
    {
        const entry = EntryInfo{ .state = INCOMPLETE, .operation = "Clean prefix" };
        const s = try classify(&ctx, "/tmp/prefix", entry, baseFacts());
        try expectContains(s.suggestion.?, "Clean again");
    }
}

test "prefixstate: working blocks operations and names the operation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = Ctx{ .alloc = arena.allocator(), .io = std.testing.io, .home = "/nonexistent", .environ = &.{} };
    const entry = EntryInfo{ .state = WORKING, .operation = "Install Affinity" };
    const s = try classify(&ctx, "/tmp/prefix", entry, baseFacts());
    try std.testing.expectEqualStrings(WORKING, s.name);
    try std.testing.expect(s.blocksOperations());
    try expectContains(s.detail, "Install Affinity");
}

const TestEntry = struct {
    name: []const u8 = "",
    state: ?[]const u8 = null,
    operation: ?[]const u8 = null,
};

test "prefixstate: recovery turns working into incomplete and reports it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var entries = [_]TestEntry{
        .{ .name = "A", .state = WORKING, .operation = "Install Affinity" },
        .{ .name = "B", .state = READY },
        .{ .name = "C" },
    };
    const changed = try recoverInterrupted(a, entries[0..]);
    try std.testing.expectEqual(@as(usize, 1), changed.len);
    try std.testing.expectEqualStrings("A", changed[0].name);
    try std.testing.expectEqualStrings(INCOMPLETE, entries[0].state.?);
    try std.testing.expectEqualStrings("Install Affinity", entries[0].operation.?);
    try std.testing.expectEqualStrings(READY, entries[1].state.?);
    try std.testing.expect(entries[2].state == null);

    // idempotent
    const again = try recoverInterrupted(a, entries[0..]);
    try std.testing.expectEqual(@as(usize, 0), again.len);
}

test "prefixstate: declared order is the precedence" {
    const expected = [_][]const u8{ NEW, MISSING, NOT_A_PREFIX, INCOMPLETE, WORKING, NO_WINE, NO_AFFINITY, RUNNING, READY };
    try std.testing.expectEqual(expected.len, ORDER.len);
    for (expected, ORDER) |e, o| try std.testing.expectEqualStrings(e, o);
    for (ORDER) |name| try std.testing.expect(LABELS.get(name) != null);
    try std.testing.expectEqualStrings("Unfinished", labelFor(INCOMPLETE));
}

test "prefixstate: a new entry does not read missing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = Ctx{ .alloc = arena.allocator(), .io = std.testing.io, .home = "/nonexistent", .environ = &.{} };
    var f = baseFacts();
    f.exists = false;
    f.is_prefix = false;
    const s = try classify(&ctx, "/tmp/nothing-here", .{ .state = NEW }, f);
    try std.testing.expectEqualStrings(NEW, s.name);
    try std.testing.expect(s.needsSetup());
    try std.testing.expect(!s.needsAttention());
    try expectContains(try std.ascii.allocLowerString(arena.allocator(), s.suggestion.?), "setup");
}

test "prefixstate: new stops applying once the prefix exists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = Ctx{ .alloc = arena.allocator(), .io = std.testing.io, .home = "/nonexistent", .environ = &.{} };
    const s = try classify(&ctx, "/tmp/prefix", .{ .state = NEW }, baseFacts());
    try std.testing.expectEqualStrings(READY, s.name);
}
