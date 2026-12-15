//! mimeapps.list parsing, comparison, and in-place writing for backups.

const std = @import("std");
const ctx_mod = @import("../ctx.zig");
const hoststate = @import("../hoststate.zig");
const Ctx = ctx_mod.Ctx;

pub fn isAffinityKey(key: []const u8) bool {
    const k = std.mem.trim(u8, key, " \t\r");
    for (hoststate.DOCUMENT_TYPES) |t| {
        if (std.mem.eql(u8, k, t)) return true;
    }
    return std.mem.startsWith(u8, k, "application/x-wine-extension-");
}

pub const MimeEntry = struct { key: []const u8, value: []const u8 };
pub const MimeSection = struct { name: []const u8, entries: []MimeEntry };

pub const MimeApps = struct {
    sections: []MimeSection = &.{},

    pub fn getSection(self: *const MimeApps, name: []const u8) ?[]const MimeEntry {
        for (self.sections) |s| {
            if (std.mem.eql(u8, s.name, name)) return s.entries;
        }
        return null;
    }

    pub fn get(self: *const MimeApps, section: []const u8, key: []const u8) ?[]const u8 {
        const entries = self.getSection(section) orelse return null;
        for (entries) |e| {
            if (std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }

    pub fn isEmpty(self: *const MimeApps) bool {
        for (self.sections) |s| if (s.entries.len > 0) return false;
        return true;
    }
};

pub const MimeappsFile = struct {
    path: []const u8,
    present: bool = true,
    apps: MimeApps = .{},
};

pub const Mimeapps = struct {
    files: []MimeappsFile = &.{},

    pub fn get(self: *const Mimeapps, rel: []const u8) ?MimeApps {
        for (self.files) |f| {
            if (std.mem.eql(u8, f.path, rel)) return if (f.present) f.apps else null;
        }
        return null;
    }

    pub fn getSection(self: *const Mimeapps, rel: []const u8, section: []const u8) ?[]const MimeEntry {
        for (self.files) |f| {
            if (!std.mem.eql(u8, f.path, rel)) continue;
            if (!f.present) return null;
            return f.apps.getSection(section);
        }
        return null;
    }
};

pub fn splitLines(alloc: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        if (it.peek() == null and raw.len == 0 and text.len > 0 and text[text.len - 1] == '\n') break;
        try out.append(alloc, std.mem.trimEnd(u8, raw, "\r"));
    }
    return out.toOwnedSlice(alloc);
}

pub fn readMimeapps(ctx: *const Ctx, path: []const u8) MimeApps {
    const alloc = ctx.alloc;
    const raw = ctx.readFileOrNull(path, 8 * 1024 * 1024) orelse return .{};
    const lines = splitLines(alloc, raw) catch return .{};
    var sections: std.array_hash_map.String(std.array_hash_map.String([]const u8)) = .empty;
    var section: []const u8 = "";
    for (lines) |line| {
        const stripped = std.mem.trim(u8, line, " \t\r");
        if (stripped.len >= 2 and stripped[0] == '[' and stripped[stripped.len - 1] == ']') {
            section = alloc.dupe(u8, stripped) catch return .{};
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key_raw = line[0..eq];
        if (!isAffinityKey(key_raw)) continue;
        const key = std.mem.trim(u8, key_raw, " \t\r");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t\r");
        const gop = sections.getOrPut(alloc, section) catch return .{};
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        gop.value_ptr.put(alloc, alloc.dupe(u8, key) catch return .{}, alloc.dupe(u8, value) catch return .{}) catch return .{};
    }
    var sec_list: std.ArrayList(MimeSection) = .empty;
    var sit = sections.iterator();
    while (sit.next()) |sec_entry| {
        var entries: std.ArrayList(MimeEntry) = .empty;
        var eit = sec_entry.value_ptr.iterator();
        while (eit.next()) |e| {
            entries.append(alloc, .{ .key = e.key_ptr.*, .value = e.value_ptr.* }) catch return .{};
        }
        sec_list.append(alloc, .{
            .name = sec_entry.key_ptr.*,
            .entries = entries.toOwnedSlice(alloc) catch return .{},
        }) catch return .{};
    }
    return .{ .sections = sec_list.toOwnedSlice(alloc) catch return .{} };
}

pub fn _read_mimeapps(ctx: *const Ctx, path: []const u8) MimeApps {
    return readMimeapps(ctx, path);
}

pub fn mimeAppsEql(a: *const MimeApps, b: *const MimeApps) bool {
    if (a.isEmpty() and b.isEmpty()) return true;
    if (a.sections.len != b.sections.len) {
        // Ignore empty sections when comparing.
        var ac: usize = 0;
        for (a.sections) |s| if (s.entries.len > 0) {
            ac += 1;
        };
        var bc: usize = 0;
        for (b.sections) |s| if (s.entries.len > 0) {
            bc += 1;
        };
        if (ac != bc) return false;
    }
    for (a.sections) |sa| {
        if (sa.entries.len == 0) continue;
        const sb = b.getSection(sa.name) orelse return false;
        if (sb.len != sa.entries.len) return false;
        for (sa.entries) |ea| {
            var found = false;
            for (sb) |eb| {
                if (std.mem.eql(u8, ea.key, eb.key)) {
                    if (!std.mem.eql(u8, ea.value, eb.value)) return false;
                    found = true;
                    break;
                }
            }
            if (!found) return false;
        }
    }
    for (b.sections) |sb| {
        if (sb.entries.len > 0 and a.getSection(sb.name) == null) return false;
    }
    return true;
}

pub fn makeDoneKey(alloc: std.mem.Allocator, section: []const u8, key: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}\x00{s}", .{ section, key });
}

/// Make the Affinity keys in one mimeapps.list exactly `wanted`, leaving every
/// other line byte for byte as it is.
pub fn writeMimeapps(ctx: *const Ctx, path: []const u8, wanted: *const MimeApps) ![][]const u8 {
    const alloc = ctx.alloc;
    const raw = ctx.readFileOrNull(path, 8 * 1024 * 1024);
    const lines: [][]const u8 = if (raw) |r| try splitLines(alloc, r) else &.{};
    const file_name = std.fs.path.basename(path);

    var notes: std.ArrayList([]const u8) = .empty;
    var out: std.ArrayList([]const u8) = .empty;
    var done = std.StringHashMap(void).init(alloc);
    var section: []const u8 = "";

    for (lines) |line| {
        const stripped = std.mem.trim(u8, line, " \t\r");
        if (stripped.len >= 2 and stripped[0] == '[' and stripped[stripped.len - 1] == ']') {
            if (wanted.getSection(section)) |entries| {
                for (entries) |e| {
                    const dk = try makeDoneKey(alloc, section, e.key);
                    if (done.contains(dk)) continue;
                    try out.append(alloc, try std.fmt.allocPrint(alloc, "{s}={s}", .{ e.key, e.value }));
                    try done.put(dk, {});
                    try notes.append(alloc, try std.fmt.allocPrint(alloc, "{s}: {s} set in {s}", .{ file_name, e.key, section }));
                }
            }
            section = try alloc.dupe(u8, stripped);
            try out.append(alloc, line);
            continue;
        }
        if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
            const key = std.mem.trim(u8, line[0..eq], " \t\r");
            if (isAffinityKey(key)) {
                var value: ?[]const u8 = null;
                if (wanted.getSection(section)) |entries| {
                    for (entries) |e| {
                        if (std.mem.eql(u8, e.key, key)) {
                            value = e.value;
                            break;
                        }
                    }
                }
                if (value == null) {
                    try notes.append(alloc, try std.fmt.allocPrint(alloc, "{s}: {s} removed from {s}", .{ file_name, key, section }));
                    continue;
                }
                try out.append(alloc, try std.fmt.allocPrint(alloc, "{s}={s}", .{ key, value.? }));
                const dk = try makeDoneKey(alloc, section, key);
                try done.put(dk, {});
                continue;
            }
        }
        try out.append(alloc, line);
    }

    if (wanted.getSection(section)) |entries| {
        for (entries) |e| {
            const dk = try makeDoneKey(alloc, section, e.key);
            if (done.contains(dk)) continue;
            try out.append(alloc, try std.fmt.allocPrint(alloc, "{s}={s}", .{ e.key, e.value }));
            try done.put(dk, {});
        }
    }
    for (wanted.sections) |sec| {
        var missing: std.ArrayList(MimeEntry) = .empty;
        for (sec.entries) |e| {
            const dk = try makeDoneKey(alloc, sec.name, e.key);
            if (!done.contains(dk)) try missing.append(alloc, e);
        }
        if (missing.items.len == 0) continue;
        try out.append(alloc, sec.name);
        for (missing.items) |e| {
            const dk = try makeDoneKey(alloc, sec.name, e.key);
            try out.append(alloc, try std.fmt.allocPrint(alloc, "{s}={s}", .{ e.key, e.value }));
            try done.put(dk, {});
            try notes.append(alloc, try std.fmt.allocPrint(alloc, "{s}: {s} set in {s}", .{ file_name, e.key, sec.name }));
        }
    }

    if (std.fs.path.dirname(path)) |parent| try ctx.makeDir(parent);
    const body = try std.mem.join(alloc, "\n", out.items);
    const text = try std.fmt.allocPrint(alloc, "{s}\n", .{body});
    try ctx.writeFile(path, text, null);
    return notes.toOwnedSlice(alloc);
}

pub fn _write_mimeapps(ctx: *const Ctx, path: []const u8, wanted: *const MimeApps) ![][]const u8 {
    return writeMimeapps(ctx, path, wanted);
}

