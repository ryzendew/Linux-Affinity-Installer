//! The record of which prefixes this manager knows about.
//!
//! Port of `AffinityManager/affinity_manager/registry.py`.
//!
//! Everything sits under one base directory the user picks:
//!
//!     <base>/Manager/prefixes.json    the registry
//!     <base>/Affinity_2026-09-15_01/  a managed prefix
//!
//! The base directory is remembered in ~/.config/AffinityLinuxManager/base_dir
//! (or AFFINITY_MANAGER_HOME), since it cannot live inside itself. The registry
//! is not the source of truth about a prefix's contents -- that is probe.py.
//! It records only what cannot be discovered: that a directory is managed, its
//! name, and what it was created from.

const std = @import("std");
const ctx_mod = @import("ctx.zig");
const probe = @import("probe.zig");
const prefixstate = @import("prefixstate.zig");
const maintenance = @import("maintenance.zig");
const Ctx = ctx_mod.Ctx;

pub const SCHEMA_VERSION = 1;
pub const ENV_BASE_DIR = "AFFINITY_MANAGER_HOME";
pub const MANAGER_SUBDIR = "Manager";

/// Where the base directory is remembered (outside the base directory).
pub fn configPath(ctx: *const Ctx) ![]const u8 {
    return std.fmt.allocPrint(ctx.alloc, "{s}/.config/AffinityLinuxManager/base_dir", .{ctx.home});
}

/// The chosen base directory: AFFINITY_MANAGER_HOME, else the remembered
/// config file, else `~/.AffinityLinuxManager`.
pub fn baseDir(ctx: *const Ctx) ![]const u8 {
    if (ctx.getenv(ENV_BASE_DIR)) |override| return ctx.expandHome(override);
    const cfg = try configPath(ctx);
    if (ctx.readFileOrNull(cfg, 4096)) |raw| {
        const saved = std.mem.trim(u8, raw, " \t\r\n");
        if (saved.len > 0) return ctx.expandHome(saved);
    }
    return std.fmt.allocPrint(ctx.alloc, "{s}/.AffinityLinuxManager", .{ctx.home});
}

/// False on a first run, so the window can ask instead of assuming.
pub fn baseDirIsConfigured(ctx: *const Ctx) bool {
    if (ctx.getenv(ENV_BASE_DIR) != null) return true;
    const cfg = configPath(ctx) catch return false;
    if (ctx.readFileOrNull(cfg, 4096)) |raw| {
        return std.mem.trim(u8, raw, " \t\r\n").len > 0;
    }
    return false;
}

/// Remember the base directory in the config file. Returns the expanded path.
pub fn setBaseDir(ctx: *const Ctx, path: []const u8) ![]const u8 {
    const resolved = try ctx.expandHome(path);
    const cfg = try configPath(ctx);
    const content = try std.fmt.allocPrint(ctx.alloc, "{s}\n", .{resolved});
    try ctx.writeFile(cfg, content, null);
    return resolved;
}

/// Metadata lives in its own subdirectory so the base contains prefixes and
/// exactly one non-prefix.
pub fn managerDir(ctx: *const Ctx) ![]const u8 {
    const base = try baseDir(ctx);
    return ctx.join(&.{ base, MANAGER_SUBDIR });
}

pub fn registryPath(ctx: *const Ctx) ![]const u8 {
    const md = try managerDir(ctx);
    return ctx.join(&.{ md, "prefixes.json" });
}

fn isNameChar(c: u8) bool {
    return ctx_mod.isAlnum(c) or c == ' ' or c == '.' or c == '_' or c == '-';
}

/// Validate a prefix name (1-64 chars: letters, digits, space, dot,
/// underscore or hyphen, starting with a letter or digit). Returns the
/// trimmed name; raises error.InvalidName.
pub fn validateName(name: []const u8) error{InvalidName}![]const u8 {
    const trimmed = std.mem.trim(u8, name, " \t\r\n\x0b\x0c");
    if (trimmed.len == 0 or trimmed.len > 64) return error.InvalidName;
    if (!ctx_mod.isAlnum(trimmed[0])) return error.InvalidName;
    for (trimmed[1..]) |c| {
        if (!isNameChar(c)) return error.InvalidName;
    }
    return trimmed;
}

/// Python `NewPrefixDialog._why_not`: name the specific problem instead of
/// repeating the rule line. Returned strings are plain text for the UI/log.
pub fn whyNotName(alloc: std.mem.Allocator, raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n\x0b\x0c");
    if (trimmed.len == 0) return "Give the prefix a name.";
    var bad: [32]u8 = undefined;
    var bad_len: usize = 0;
    for (trimmed) |c| {
        if (std.ascii.isAlphanumeric(c) or c == ' ' or c == '.' or c == '_' or c == '-') continue;
        if (std.mem.indexOfScalar(u8, bad[0..bad_len], c) != null) continue;
        if (bad_len < bad.len) {
            bad[bad_len] = c;
            bad_len += 1;
        }
    }
    if (bad_len > 0) {
        var out: std.ArrayList(u8) = .empty;
        out.appendSlice(alloc, "Not allowed in a name: ") catch return "This name is not usable.";
        for (bad[0..bad_len], 0..) |c, i| {
            if (i > 0) out.appendSlice(alloc, "  ") catch {};
            if (c >= 32 and c < 127) {
                out.appendSlice(alloc, "\"") catch {};
                out.append(alloc, c) catch {};
                out.appendSlice(alloc, "\"") catch {};
            } else {
                out.appendSlice(alloc, "?") catch {};
            }
        }
        return out.items;
    }
    if (!std.ascii.isAlphanumeric(trimmed[0])) {
        return std.fmt.allocPrint(alloc, "A name has to start with a letter or digit, not \"{c}\".", .{trimmed[0]}) catch "This name is not usable.";
    }
    if (trimmed.len > 64) {
        return std.fmt.allocPrint(alloc, "That is {d} characters; the limit is 64.", .{trimmed.len}) catch "This name is not usable.";
    }
    return "This name is not usable.";
}

/// Directory form of a name: spaces become underscores, forbidden characters
/// are removed, leading/trailing underscores stripped, empty -> "prefix".
pub fn dirName(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, name, " \t\r\n\x0b\x0c");
    var out: std.ArrayList(u8) = .empty;
    var prev_space = false;
    for (trimmed) |c| {
        if (!isNameChar(c)) continue;
        if (c == ' ') {
            if (!prev_space) try out.append(alloc, '_');
            prev_space = true;
        } else {
            try out.append(alloc, c);
            prev_space = false;
        }
    }
    const stripped = std.mem.trim(u8, out.items, "_");
    if (stripped.len == 0) return alloc.dupe(u8, "prefix");
    return alloc.dupe(u8, stripped);
}

/// Alias for dirName (Python's `slug`).
pub fn slug(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    return dirName(alloc, name);
}

/// Where a managed prefix goes: directly under the base directory.
pub fn pathFor(ctx: *const Ctx, name: []const u8, base: ?[]const u8) ![]const u8 {
    const root = if (base) |b| if (b.len > 0) try ctx.expandHome(b) else try baseDir(ctx) else try baseDir(ctx);
    const dn = try dirName(ctx.alloc, name);
    return ctx.join(&.{ root, dn });
}

/// Pathlib's `with_suffix(suffix)` for a file whose last component has a dot.
fn pathWithSuffix(ctx: *const Ctx, path: []const u8, suffix: []const u8) ![]const u8 {
    const base = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.');
    const stem = if (dot) |i| if (i > 0) base[0..i] else base else base;
    const leaf = try std.fmt.allocPrint(ctx.alloc, "{s}{s}", .{ stem, suffix });
    if (std.fs.path.dirname(path)) |dir| {
        return std.fs.path.join(ctx.alloc, &.{ dir, leaf });
    }
    return leaf;
}

/// Canonical path used for by_path comparisons: expand ~, resolve every
/// existing symlinked ancestor (even when the leaf does not exist yet), like
/// Python's Path.resolve().
fn resolvedPath(ctx: *const Ctx, p: []const u8) ![]const u8 {
    return maintenance.resolvePath(ctx, p);
}

pub const ExtraField = struct {
    key: []const u8,
    /// The field's value as serialized JSON; unknown fields written by
    /// another/newer manager version are preserved verbatim across save.
    raw_json: []const u8,
};

/// One managed prefix record. All fields are preserved across load/save.
pub const Entry = struct {
    name: []const u8,
    path: []const u8,
    created: []const u8 = "",
    installer_file: ?[]const u8 = null,
    notes: []const u8 = "",
    protected: bool = false,
    state: ?[]const u8 = null,
    operation: ?[]const u8 = null,
    operation_started: ?[]const u8 = null,
    log_offset: ?i64 = null,
    carry_from: ?[]const u8 = null,
    moved: ?[]const u8 = null,
    /// Path of this prefix's operation log (Python entry["log"]), kept by
    /// renaming and serialized when set.
    log: ?[]const u8 = null,
    /// Any fields this struct does not model (forward compatibility).
    extras: []const ExtraField = &.{},

    /// The subset prefixstate.classify() needs.
    pub fn info(self: *const Entry) prefixstate.EntryInfo {
        return .{ .state = self.state, .operation = self.operation };
    }
};

pub const AddOptions = struct {
    installer_file: ?[]const u8 = null,
    notes: []const u8 = "",
};

pub const Registry = struct {
    ctx: Ctx,
    path: []const u8,
    entries: std.ArrayList(Entry) = .empty,
    recovered_from_backup: bool = false,

    /// Load (or create empty) a registry at `path`, defaulting to
    /// `<manager_dir>/prefixes.json`.
    pub fn init(ctx: *const Ctx, path: ?[]const u8) !Registry {
        const p = if (path) |given| try ctx.expandHome(given) else try registryPath(ctx);
        var self = Registry{
            .ctx = ctx.*,
            .path = p,
            .entries = .empty,
            .recovered_from_backup = false,
        };
        try self.load();
        return self;
    }

    pub fn deinit(self: *Registry) void {
        self.entries.deinit(self.ctx.alloc);
    }

    // ── persistence ─────────────────────────────────────────────────────────

    fn entryFromObject(alloc: std.mem.Allocator, obj: std.json.ObjectMap) !?Entry {
        const path_v = obj.get("path") orelse return null;
        if (path_v != .string or path_v.string.len == 0) return null;

        const name = (try optString(alloc, obj, "name")) orelse try alloc.dupe(u8, "");
        const created = (try optString(alloc, obj, "created")) orelse try alloc.dupe(u8, "");
        const notes = (try optString(alloc, obj, "notes")) orelse try alloc.dupe(u8, "");
        const protected_v = obj.get("protected") orelse null;
        const prot = if (protected_v) |v| switch (v) {
            .bool => |b| b,
            else => false,
        } else false;

        var extras: std.ArrayList(ExtraField) = .empty;
        var oit = obj.iterator();
        while (oit.next()) |kv| {
            if (isKnownEntryKey(kv.key_ptr.*)) continue;
            const raw = std.fmt.allocPrint(alloc, "{f}", .{std.json.fmt(kv.value_ptr.*, .{})}) catch continue;
            extras.append(alloc, .{
                .key = try alloc.dupe(u8, kv.key_ptr.*),
                .raw_json = raw,
            }) catch {};
        }
        var e = Entry{
            .name = name,
            .path = try alloc.dupe(u8, path_v.string),
            .created = created,
            .installer_file = try optString(alloc, obj, "installer_file"),
            .notes = notes,
            .protected = prot,
            .state = try optString(alloc, obj, "state"),
            .operation = try optString(alloc, obj, "operation"),
            .operation_started = try optString(alloc, obj, "operation_started"),
            .carry_from = try optString(alloc, obj, "carry_from"),
            .moved = try optString(alloc, obj, "moved"),
            .log = try optString(alloc, obj, "log"),
            .extras = try extras.toOwnedSlice(alloc),
        };
        if (obj.get("log_offset")) |v| {
            e.log_offset = switch (v) {
                .integer => |i| i,
                .float => |f| if (std.math.isFinite(f)) @intFromFloat(f) else null,
                .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
                else => null,
            };
        }
        return e;
    }

    fn importValue(self: *Registry, value: std.json.Value) !void {
        if (value != .object) return;
        const prefixes = value.object.get("prefixes") orelse return;
        if (prefixes != .array) return;
        for (prefixes.array.items) |item| {
            if (item != .object) continue;
            if (try entryFromObject(self.ctx.alloc, item.object)) |entry| {
                try self.entries.append(self.ctx.alloc, entry);
            }
        }
    }

    /// Read the registry; if the primary file is missing or corrupt, fall back
    /// to the `.json.bak` copy kept by the previous save.
    pub fn load(self: *Registry) !void {
        self.entries.clearRetainingCapacity();
        self.recovered_from_backup = false;
        const ctx = &self.ctx;
        if (!ctx.fileExists(self.path)) return;

        var primary = parseJsonFile(ctx, self.path);
        if (primary) |*parsed| {
            defer parsed.deinit();
            try self.importValue(parsed.value);
            return;
        }
        const bak_path = try pathWithSuffix(ctx, self.path, ".json.bak");
        var backup = parseJsonFile(ctx, bak_path);
        if (backup) |*parsed| {
            defer parsed.deinit();
            self.recovered_from_backup = true;
            try self.importValue(parsed.value);
        }
    }

    fn serializeEntry(self: *const Registry, out: *std.ArrayList(u8), e: *const Entry) !void {
        const alloc = self.ctx.alloc;
        try out.appendSlice(alloc, "    {\n");
        var first = true;

        try fieldStart(out, alloc, &first);
        try out.appendSlice(alloc, "\"name\": ");
        try ctx_mod.jsonQuote(out, alloc, e.name);

        try fieldStart(out, alloc, &first);
        try out.appendSlice(alloc, "\"path\": ");
        try ctx_mod.jsonQuote(out, alloc, e.path);

        try fieldStart(out, alloc, &first);
        try out.appendSlice(alloc, "\"created\": ");
        try ctx_mod.jsonQuote(out, alloc, e.created);

        try fieldStart(out, alloc, &first);
        try out.appendSlice(alloc, "\"installer_file\": ");
        if (e.installer_file) |f| {
            try ctx_mod.jsonQuote(out, alloc, f);
        } else {
            try out.appendSlice(alloc, "null");
        }

        try fieldStart(out, alloc, &first);
        try out.appendSlice(alloc, "\"notes\": ");
        try ctx_mod.jsonQuote(out, alloc, e.notes);

        try fieldStart(out, alloc, &first);
        try out.appendSlice(alloc, "\"protected\": ");
        try out.appendSlice(alloc, if (e.protected) "true" else "false");

        if (e.state) |v| {
            try fieldStart(out, alloc, &first);
            try out.appendSlice(alloc, "\"state\": ");
            try ctx_mod.jsonQuote(out, alloc, v);
        }
        if (e.operation) |v| {
            try fieldStart(out, alloc, &first);
            try out.appendSlice(alloc, "\"operation\": ");
            try ctx_mod.jsonQuote(out, alloc, v);
        }
        if (e.operation_started) |v| {
            try fieldStart(out, alloc, &first);
            try out.appendSlice(alloc, "\"operation_started\": ");
            try ctx_mod.jsonQuote(out, alloc, v);
        }
        if (e.log_offset) |v| {
            try fieldStart(out, alloc, &first);
            try out.appendSlice(alloc, "\"log_offset\": ");
            try out.print(alloc, "{d}", .{v});
        }
        if (e.carry_from) |v| {
            try fieldStart(out, alloc, &first);
            try out.appendSlice(alloc, "\"carry_from\": ");
            try ctx_mod.jsonQuote(out, alloc, v);
        }
        if (e.moved) |v| {
            try fieldStart(out, alloc, &first);
            try out.appendSlice(alloc, "\"moved\": ");
            try ctx_mod.jsonQuote(out, alloc, v);
        }
        if (e.log) |v| {
            try fieldStart(out, alloc, &first);
            try out.appendSlice(alloc, "\"log\": ");
            try ctx_mod.jsonQuote(out, alloc, v);
        }
        for (e.extras) |extra| {
            try fieldStart(out, alloc, &first);
            try ctx_mod.jsonQuote(out, alloc, extra.key);
            try out.appendSlice(alloc, ": ");
            try out.appendSlice(alloc, extra.raw_json);
        }
        try out.appendSlice(alloc, "\n    }");
    }

    fn serialize(self: *const Registry, out: *std.ArrayList(u8)) !void {
        const alloc = self.ctx.alloc;
        try out.appendSlice(alloc, "{\n  \"version\": ");
        try out.print(alloc, "{d}", .{SCHEMA_VERSION});
        try out.appendSlice(alloc, ",\n  \"prefixes\": [");
        if (self.entries.items.len > 0) {
            try out.append(alloc, '\n');
            for (self.entries.items, 0..) |*e, i| {
                if (i > 0) try out.appendSlice(alloc, ",\n");
                try self.serializeEntry(out, e);
            }
            try out.appendSlice(alloc, "\n  ]");
        } else {
            try out.appendSlice(alloc, "]");
        }
        try out.appendSlice(alloc, "\n}\n");
    }

    /// Save atomically: keep the previous copy as `.json.bak`, fsync the new
    /// bytes in `.json.tmp`, then rename over the registry.
    pub fn save(self: *Registry) !void {
        const ctx = &self.ctx;
        const alloc = ctx.alloc;
        if (std.fs.path.dirname(self.path)) |dir| try ctx.makeDir(dir);
        if (ctx.fileExists(self.path)) {
            const bak = try pathWithSuffix(ctx, self.path, ".json.bak");
            ctx.rename(self.path, bak) catch {};
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        try self.serialize(&out);
        const tmp_path = try pathWithSuffix(ctx, self.path, ".json.tmp");
        {
            const f = std.Io.Dir.cwd().createFile(ctx.io, tmp_path, .{ .truncate = true }) catch |err| return err;
            f.writeStreamingAll(ctx.io, out.items) catch |err| {
                f.close(ctx.io);
                _ = ctx.removeFile(tmp_path);
                return err;
            };
            f.sync(ctx.io) catch |err| {
                f.close(ctx.io);
                _ = ctx.removeFile(tmp_path);
                return err;
            };
            f.close(ctx.io);
        }
        std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), self.path, ctx.io) catch |err| {
            _ = ctx.removeFile(tmp_path);
            return err;
        };
    }

    // ── queries ─────────────────────────────────────────────────────────────

    pub fn byName(self: *Registry, name: []const u8) ?*Entry {
        const target = std.mem.trim(u8, name, " \t\r\n");
        for (self.entries.items) |*e| {
            if (std.ascii.eqlIgnoreCase(e.name, target)) return e;
        }
        return null;
    }

    pub fn byPath(self: *Registry, path: []const u8) !?*Entry {
        const target = try resolvedPath(&self.ctx, path);
        for (self.entries.items) |*e| {
            const ep = resolvedPath(&self.ctx, e.path) catch continue;
            if (std.mem.eql(u8, ep, target)) return e;
        }
        return null;
    }

    // ── mutation ────────────────────────────────────────────────────────────

    fn checkSlug(self: *Registry, name: []const u8, allow: ?[]const u8) !void {
        const target_slug = try dirName(self.ctx.alloc, name);
        for (self.entries.items) |e| {
            if (allow) |a| {
                if (std.mem.eql(u8, e.name, a)) continue;
            }
            const entry_slug = try dirName(self.ctx.alloc, e.name);
            if (std.ascii.eqlIgnoreCase(target_slug, entry_slug)) return error.DuplicateName;
        }
    }

    /// Add a managed prefix; saves immediately. Raises error.InvalidName,
    /// error.DuplicateName or error.PathInUse.
    pub fn add(self: *Registry, name: []const u8, path: []const u8, opts: AddOptions) !*Entry {
        const alloc = self.ctx.alloc;
        const trimmed = try validateName(name);
        if (self.byName(trimmed) != null) return error.DuplicateName;
        try self.checkSlug(trimmed, null);
        const resolved = try self.ctx.expandHome(path);
        if ((try self.byPath(resolved)) != null) return error.PathInUse;
        const installer_file: ?[]const u8 = if (opts.installer_file) |f|
            if (f.len > 0) try alloc.dupe(u8, f) else null
        else
            null;
        try self.entries.append(alloc, .{
            .name = try alloc.dupe(u8, trimmed),
            .path = try alloc.dupe(u8, resolved),
            .created = try ctx_mod.isoNow(alloc, self.ctx.nowSecs()),
            .installer_file = installer_file,
            .notes = try alloc.dupe(u8, opts.notes),
            .protected = false,
            .state = try alloc.dupe(u8, "new"),
        });
        try self.save();
        return &self.entries.items[self.entries.items.len - 1];
    }

    /// Point an existing entry at a new path (keeping its name). Raises
    /// error.NotFound or error.PathInUse.
    pub fn repoint(self: *Registry, name: []const u8, path: []const u8) !*Entry {
        const entry = self.byName(name) orelse return error.NotFound;
        const resolved = try self.ctx.expandHome(path);
        if (try self.byPath(resolved)) |clash| {
            if (clash != entry) return error.PathInUse;
        }
        entry.path = resolved;
        entry.moved = try ctx_mod.isoNow(self.ctx.alloc, self.ctx.nowSecs());
        try self.save();
        return entry;
    }

    /// Rename a managed prefix. Raises error.NotFound, error.InvalidName or
    /// error.DuplicateName.
    pub fn rename(self: *Registry, old: []const u8, new: []const u8) !*Entry {
        const entry = self.byName(old) orelse return error.NotFound;
        const trimmed = try validateName(new);
        if (self.byName(trimmed)) |clash| {
            if (clash != entry) return error.DuplicateName;
        }
        try self.checkSlug(trimmed, old);
        entry.name = try self.ctx.alloc.dupe(u8, trimmed);
        try self.save();
        return entry;
    }

    pub fn setProtected(self: *Registry, name: []const u8, value: bool) !*Entry {
        const entry = self.byName(name) orelse return error.NotFound;
        entry.protected = value;
        try self.save();
        return entry;
    }

    /// Remember (or, with null/empty, forget) the prefix whose settings to
    /// carry into this one.
    pub fn setCarry(self: *Registry, name: []const u8, source: ?[]const u8) !*Entry {
        const entry = self.byName(name) orelse return error.NotFound;
        if (source) |src| {
            if (src.len > 0) {
                entry.carry_from = try self.ctx.alloc.dupe(u8, src);
            } else {
                entry.carry_from = null;
            }
        } else {
            entry.carry_from = null;
        }
        try self.save();
        return entry;
    }

    // ── operation state ─────────────────────────────────────────────────────

    /// Mark an operation as running (written before the work starts).
    pub fn setWorking(self: *Registry, name: []const u8, operation: []const u8, log_offset: ?i64) !*Entry {
        const entry = self.byName(name) orelse return error.NotFound;
        entry.state = try self.ctx.alloc.dupe(u8, "working");
        entry.operation = try self.ctx.alloc.dupe(u8, operation);
        entry.operation_started = try ctx_mod.isoNow(self.ctx.alloc, self.ctx.nowSecs());
        if (log_offset) |off| entry.log_offset = off;
        try self.save();
        return entry;
    }

    /// The operation finished; forget it happened.
    pub fn clearState(self: *Registry, name: []const u8, keep_operation: bool) !*Entry {
        const entry = self.byName(name) orelse return error.NotFound;
        entry.state = null;
        entry.operation_started = null;
        entry.log_offset = null;
        if (!keep_operation) entry.operation = null;
        try self.save();
        return entry;
    }

    /// Turn every row still marked working into incomplete, keeping the
    /// operation name and log offset. Returns the rows that changed.
    pub fn recover(self: *Registry) ![]*Entry {
        const changed = try prefixstate.recoverInterrupted(self.ctx.alloc, self.entries.items);
        if (changed.len > 0) try self.save();
        return changed;
    }

    /// Stop managing a prefix; never touches its directory.
    pub fn forget(self: *Registry, name: []const u8) !Entry {
        const entry = self.byName(name) orelse return error.NotFound;
        var idx: usize = 0;
        while (idx < self.entries.items.len) : (idx += 1) {
            if (&self.entries.items[idx] == entry) break;
        }
        const removed = self.entries.orderedRemove(idx);
        try self.save();
        return removed;
    }

    pub fn by_name(self: *Registry, name: []const u8) ?*Entry { return self.byName(name); }
    pub fn by_path(self: *Registry, path: []const u8) !?*Entry { return self.byPath(path); }
    pub fn set_protected(self: *Registry, name: []const u8, value: bool) !*Entry { return self.setProtected(name, value); }
    pub fn set_carry(self: *Registry, name: []const u8, source: ?[]const u8) !*Entry { return self.setCarry(name, source); }
    pub fn set_working(self: *Registry, name: []const u8, operation: []const u8, log_offset: ?i64) !*Entry { return self.setWorking(name, operation, log_offset); }
    pub fn clear_state(self: *Registry, name: []const u8, keep_operation: bool) !*Entry { return self.clearState(name, keep_operation); }
    pub fn suggest_path(self: *const Registry, name: []const u8) ![]const u8 { return self.suggestPath(name); }
    pub fn suggest_name(self: *const Registry, when_secs: ?i64, base: ?[]const u8) ![]const u8 { return self.suggestName(when_secs, base); }

    pub fn suggestPath(self: *const Registry, name: []const u8) ![]const u8 {
        return pathFor(&self.ctx, name, null);
    }

    /// The name offered for a new prefix: `AffinityLinux YYYY-MM-DD 0N`,
    /// skipping anything already taken by an entry or by a directory in the
    /// base. `when_secs` is epoch seconds (null = now).
    pub fn suggestName(self: *const Registry, when_secs: ?i64, base: ?[]const u8) ![]const u8 {
        const alloc = self.ctx.alloc;
        const ref_secs = when_secs orelse self.ctx.nowSecs();
        const day = try dateString(alloc, ref_secs);
        const root = if (base) |b| if (b.len > 0) try self.ctx.expandHome(b) else try baseDir(&self.ctx) else try baseDir(&self.ctx);

        var taken_dirs: std.ArrayList([]const u8) = .empty;
        const dir_opt = openDirMaybe(&self.ctx, root);
        if (dir_opt) |dir_val| {
            var dir = dir_val;
            defer dir.close(self.ctx.io);
            var it = dir.iterate();
            while (it.next(self.ctx.io) catch null) |entry| {
                try taken_dirs.append(alloc, try alloc.dupe(u8, entry.name));
            }
        }

        var n: usize = 1;
        while (n < 100) : (n += 1) {
            const candidate = try std.fmt.allocPrint(alloc, "AffinityLinux {s} {d:0>2}", .{ day, n });
            var taken = false;
            for (self.entries.items) |e| {
                if (std.ascii.eqlIgnoreCase(e.name, candidate)) {
                    taken = true;
                    break;
                }
            }
            if (!taken) {
                const cand_slug = try dirName(alloc, candidate);
                for (taken_dirs.items) |dn| {
                    if (std.ascii.eqlIgnoreCase(dn, cand_slug)) {
                        taken = true;
                        break;
                    }
                }
            }
            if (!taken) return candidate;
        }
        const now_secs = self.ctx.nowSecs();
        const now_u: u64 = if (now_secs < 0) 0 else @intCast(now_secs);
        const es = std.time.epoch.EpochSeconds{ .secs = now_u };
        const ds = es.getDaySeconds();
        return std.fmt.allocPrint(alloc, "AffinityLinux {s} {d:0>2}{d:0>2}{d:0>2}", .{
            day,
            ds.getHoursIntoDay(),
            ds.getMinutesIntoHour(),
            ds.getSecondsIntoMinute(),
        });
    }
};

fn isKnownEntryKey(k: []const u8) bool {
    const known = [_][]const u8{
        "name", "path", "created", "installer_file", "notes", "protected",
        "state", "operation", "operation_started", "log_offset", "log",
        "carry_from", "moved",
    };
    for (known) |x| if (std.mem.eql(u8, k, x)) return true;
    return false;
}

fn optString(alloc: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) !?[]const u8 {
    const v = obj.get(key) orelse return null;
    if (v != .string) return null;
    return try alloc.dupe(u8, v.string);
}

fn fieldStart(out: *std.ArrayList(u8), alloc: std.mem.Allocator, first: *bool) !void {
    if (!first.*) try out.appendSlice(alloc, ",\n");
    first.* = false;
    try out.appendSlice(alloc, "      ");
}

fn parseJsonFile(ctx: *const Ctx, path: []const u8) ?std.json.Parsed(std.json.Value) {
    const text = ctx.readFile(path, 16 * 1024 * 1024) catch return null;
    return std.json.parseFromSlice(std.json.Value, ctx.alloc, text, .{}) catch null;
}

fn dateString(alloc: std.mem.Allocator, secs: i64) ![]const u8 {
    const clamped: u64 = if (secs < 0) 0 else @intCast(secs);
    const es = std.time.epoch.EpochSeconds{ .secs = clamped };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    return std.fmt.allocPrint(alloc, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
    });
}

fn openDirMaybe(ctx: *const Ctx, path: []const u8) ?std.Io.Dir {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.openDirAbsolute(ctx.io, path, .{ .iterate = true }) catch null;
    }
    return std.Io.Dir.cwd().openDir(ctx.io, path, .{ .iterate = true }) catch null;
}

// ── directory collisions ─────────────────────────────────────────────────────

/// An unused sibling name to move an existing directory to.
pub fn asidePath(ctx: *const Ctx, path: []const u8) ![]const u8 {
    const stamp = try ctx_mod.compactStamp(ctx.alloc, ctx.nowSecs());
    var candidate = try std.fmt.allocPrint(ctx.alloc, "{s}.old-{s}", .{ path, stamp });
    var n: usize = 2;
    while (ctx.exists(candidate)) : (n += 1) {
        candidate = try std.fmt.allocPrint(ctx.alloc, "{s}.old-{s}-{d}", .{ path, stamp, n });
    }
    return candidate;
}

/// Move an existing directory out of the way (never delete). Returns where it
/// went.
pub fn renameAside(ctx: *const Ctx, path: []const u8) ![]const u8 {
    const target = try asidePath(ctx, path);
    try ctx.rename(path, target);
    return target;
}

pub const CollisionInfo = struct {
    exists: bool,
    empty: bool = false,
    is_prefix: bool = false,
    has_affinity: bool = false,
    affinity_version: ?[]const u8 = null,
    managed: bool = false,
    entry_count: usize = 0,
};

/// What is sitting at a path, in the terms the collision dialog needs.
pub fn describeCollision(ctx: *const Ctx, path_in: []const u8) !CollisionInfo {
    const path = try ctx.expandHome(path_in);
    if (!ctx.exists(path)) return .{ .exists = false };
    var count: usize = 0;
    if (openDirMaybe(ctx, path)) |dir_val| {
        var dir = dir_val;
        defer dir.close(ctx.io);
        var it = dir.iterate();
        while (it.next(ctx.io) catch null) |_| count += 1;
    }
    return .{
        .exists = true,
        .empty = count == 0,
        .is_prefix = probe.isPrefix(ctx, path),
        .has_affinity = probe.hasAffinity(ctx, path),
        .affinity_version = probe.affinityVersion(ctx, path),
        .managed = false,
        .entry_count = count,
    };
}

pub fn isProtected(entry: *const Entry) bool {
    return entry.protected;
}

// Python-parity aliases.
pub fn config_path(ctx: *const Ctx) ![]const u8 { return configPath(ctx); }
pub fn base_dir(ctx: *const Ctx) ![]const u8 { return baseDir(ctx); }
pub fn base_dir_is_configured(ctx: *const Ctx) bool { return baseDirIsConfigured(ctx); }
pub fn set_base_dir(ctx: *const Ctx, path: []const u8) ![]const u8 { return setBaseDir(ctx, path); }
pub fn manager_dir(ctx: *const Ctx) ![]const u8 { return managerDir(ctx); }
pub fn registry_path(ctx: *const Ctx) ![]const u8 { return registryPath(ctx); }
pub fn validate_name(name: []const u8) error{InvalidName}![]const u8 { return validateName(name); }
pub fn dir_name(alloc: std.mem.Allocator, name: []const u8) ![]const u8 { return dirName(alloc, name); }
pub fn path_for(ctx: *const Ctx, name: []const u8, base: ?[]const u8) ![]const u8 { return pathFor(ctx, name, base); }
pub fn aside_path(ctx: *const Ctx, path: []const u8) ![]const u8 { return asidePath(ctx, path); }
pub fn rename_aside(ctx: *const Ctx, path: []const u8) ![]const u8 { return renameAside(ctx, path); }
pub fn describe_collision(ctx: *const Ctx, path: []const u8) !CollisionInfo { return describeCollision(ctx, path); }
pub fn is_protected(entry: *const Entry) bool { return isProtected(entry); }

