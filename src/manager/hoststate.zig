//! Host-side artifacts and which prefix each one belongs to (port of
//! hoststate.py). Every artifact gets an owner:
//!
//!   OURS     written by this app and tagged with its prefix
//!   FOREIGN  somebody else's (AffinityOnLinux's fixed entries, Wine's xmls)
//!   SHARED   one global setting with one value: the document default handler
//!
//! Read/edit/delete live here too; an edit or delete of a FOREIGN artifact
//! requires force=true and always keeps the previous copy aside.

const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;
const desktopentry = @import("desktopentry.zig");
const registry = @import("registry.zig");

fn indexOfIgnoreCase(hay: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (hay.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return i;
    }
    return null;
}

pub const Owner = enum { ours, foreign, shared };
pub const OURS: Owner = .ours;
pub const FOREIGN: Owner = .foreign;
pub const SHARED: Owner = .shared;

pub const DOCUMENT_TYPES = [_][]const u8{
    "application/af",
    "application/afdesign",
    "application/afphoto",
    "application/afpub",
};

pub const MIME_MARKER = "X-AffinityManager-Prefix";

pub const Artifact = struct {
    kind: []const u8,
    path: ?[]const u8,
    owner: Owner,
    prefix: ?[]const u8,
    detail: []const u8,
    size: u64 = 0,
    value: ?[]const u8 = null,
};

pub const Error = error{ NotOurs, NoFile, FileExists };

/// Directory form of a prefix name (registry.dir_name is the single source).
pub fn dirName(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    return registry.dirName(alloc, name);
}

pub fn mimeappsFiles(ctx: *const Ctx, alloc: std.mem.Allocator) ![][]const u8 {
    const cfg = try ctx.xdgConfigHome();
    const data = try ctx.xdgDataHome();
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(alloc, try std.fmt.allocPrint(alloc, "{s}/mimeapps.list", .{cfg}));
    try out.append(alloc, try std.fmt.allocPrint(alloc, "{s}/applications/mimeapps.list", .{data}));
    return out.items;
}

pub fn applicationsDir(ctx: *const Ctx) ![]const u8 {
    return desktopentry.applicationsDir(ctx);
}

pub fn mimePackagesDir(ctx: *const Ctx) ![]const u8 {
    return std.fmt.allocPrint(ctx.alloc, "{s}/mime/packages", .{try ctx.xdgDataHome()});
}

pub fn iconsDir(ctx: *const Ctx) ![]const u8 {
    return std.fmt.allocPrint(ctx.alloc, "{s}/icons", .{try ctx.xdgDataHome()});
}

pub fn mimePath(ctx: *const Ctx, prefix_name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(ctx.alloc, "{s}/affinity-{s}-documents.xml", .{ try mimePackagesDir(ctx), try dirName(ctx.alloc, prefix_name) });
}

pub fn iconPath(ctx: *const Ctx, prefix_name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(ctx.alloc, "{s}/affinity-{s}.svg", .{ try iconsDir(ctx), try dirName(ctx.alloc, prefix_name) });
}

fn fileSize(ctx: *const Ctx, path: []const u8) u64 {
    const st = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch return 0;
    return st.size;
}

const CaptureResult = struct { output: ?[]const u8, code: ?u32 };

fn runCaptureStatus(ctx: *const Ctx, argv: []const []const u8) CaptureResult {
    const opts: std.process.SpawnOptions = .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    };
    var child = std.process.spawn(ctx.io, opts) catch return .{ .output = null, .code = null };
    var out: std.ArrayList(u8) = .empty;
    if (child.stdout) |f| {
        var buf: [1024]u8 = undefined;
        while (true) {
            const n = f.readStreaming(ctx.io, &.{&buf}) catch break;
            if (n == 0) break;
            out.appendSlice(ctx.alloc, buf[0..n]) catch break;
        }
    }
    const term = child.wait(ctx.io) catch return .{ .output = out.items, .code = null };
    return switch (term) {
        .exited => |code| .{ .output = out.items, .code = code },
        else => .{ .output = out.items, .code = null },
    };
}

fn runCapture(ctx: *const Ctx, argv: []const []const u8) ?[]const u8 {
    const res = runCaptureStatus(ctx, argv);
    return res.output;
}

fn runQuiet(ctx: *const Ctx, argv: []const []const u8) void {
    const opts: std.process.SpawnOptions = .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    };
    var child = std.process.spawn(ctx.io, opts) catch return;
    _ = child.wait(ctx.io) catch {};
}

pub const MimeOwner = struct { owner: Owner, prefix: ?[]const u8 };

/// (owner, prefix name) for a MIME package: the XML comment marker
/// `<!-- X-AffinityManager-Prefix: Name -->` attributes it as ours.
pub fn mimeOwner(ctx: *const Ctx, path: []const u8) MimeOwner {
    const text = ctx.readFileOrNull(path, 2 * 1024 * 1024) orelse return .{ .owner = .foreign, .prefix = null };
    const marker = std.mem.indexOf(u8, text, MIME_MARKER) orelse return .{ .owner = .foreign, .prefix = null };
    var i = marker + MIME_MARKER.len;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
    if (i >= text.len or text[i] != ':') return .{ .owner = .foreign, .prefix = null };
    i += 1;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
    const start = i;
    const close = std.mem.indexOfScalarPos(u8, text, i, '>') orelse text.len;
    var end = close;
    while (end > start and (text[end - 1] == ' ' or text[end - 1] == '\t' or text[end - 1] == '\r' or text[end - 1] == '\n')) end -= 1;
    if (end >= start + 2 and std.mem.eql(u8, text[end - 2 .. end], "--")) end -= 2;
    while (end > start and (text[end - 1] == ' ' or text[end - 1] == '\t')) end -= 1;
    if (end <= start) return .{ .owner = .foreign, .prefix = null };
    return .{ .owner = .ours, .prefix = ctx.alloc.dupe(u8, text[start..end]) catch null };
}

/// What the desktop currently opens Affinity documents with. One value per
/// type, system-wide → SHARED (no prefix owns it).
pub fn defaultHandlers(ctx: *const Ctx, alloc: std.mem.Allocator) ![]Artifact {
    var out: std.ArrayList(Artifact) = .empty;
    for (DOCUMENT_TYPES) |mime| {
        const query = runCapture(ctx, &.{ "xdg-mime", "query", "default", mime });
        const value: ?[]const u8 = if (query) |q| blk: {
            const trimmed = std.mem.trim(u8, q, " \t\r\n");
            break :blk if (trimmed.len > 0) try alloc.dupe(u8, trimmed) else null;
        } else null;
        const detail = try std.fmt.allocPrint(alloc, "{s} opens with {s}", .{ mime, value orelse "nothing" });
        try out.append(alloc, .{
            .kind = "default-handler",
            .path = null,
            .owner = SHARED,
            .prefix = null,
            .detail = detail,
            .value = value,
        });
    }
    return out.items;
}

/// The prefix that currently owns the document types, when the default
/// handler is one of our own tagged entries.
pub fn handlerPrefix(ctx: *const Ctx, handlers_opt: ?[]const Artifact) ?[]const u8 {
    const handlers = if (handlers_opt) |h| h else blk: {
        const hs = defaultHandlers(ctx, ctx.alloc) catch return null;
        break :blk hs;
    };
    const apps = applicationsDir(ctx) catch return null;
    for (handlers) |a| {
        const value = a.value orelse continue;
        const candidate = std.fmt.allocPrint(ctx.alloc, "{s}/{s}", .{ apps, value }) catch continue;
        const text = ctx.readFileOrNull(candidate, 256 * 1024) orelse continue;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            const prefix_marker = desktopentry.MARKER ++ "=";
            if (std.mem.startsWith(u8, line, prefix_marker)) {
                const v = std.mem.trim(u8, line[prefix_marker.len..], " \t\r");
                if (v.len > 0) return v;
            }
        }
    }
    return null;
}

pub fn artifactsFor(ctx: *const Ctx, alloc: std.mem.Allocator, prefix_name: []const u8) ![]Artifact {
    var out: std.ArrayList(Artifact) = .empty;
    const entries = try desktopentry.entriesFor(ctx, alloc, prefix_name);
    for (entries) |path| {
        try out.append(alloc, .{
            .kind = "menu",
            .path = path,
            .owner = OURS,
            .prefix = prefix_name,
            .detail = try std.fmt.allocPrint(alloc, "Menu entry: {s}", .{std.fs.path.basename(path)}),
            .size = fileSize(ctx, path),
        });
    }
    const mime = try mimePath(ctx, prefix_name);
    if (ctx.exists(mime)) {
        const mo = mimeOwner(ctx, mime);
        try out.append(alloc, .{
            .kind = "mime",
            .path = mime,
            .owner = mo.owner,
            .prefix = mo.prefix orelse prefix_name,
            .detail = try std.fmt.allocPrint(alloc, "Document type definitions for {s}", .{prefix_name}),
            .size = fileSize(ctx, mime),
        });
    }
    const icon = try iconPath(ctx, prefix_name);
    if (ctx.exists(icon)) {
        try out.append(alloc, .{
            .kind = "icon",
            .path = icon,
            .owner = OURS,
            .prefix = prefix_name,
            .detail = try std.fmt.allocPrint(alloc, "Icon: {s}", .{std.fs.path.basename(icon)}),
            .size = fileSize(ctx, icon),
        });
    }
    return out.items;
}

fn containsAnyDocumentType(body: []const u8) bool {
    for (DOCUMENT_TYPES) |t| if (std.mem.indexOf(u8, body, t) != null) return true;
    return false;
}

pub fn foreignArtifacts(ctx: *const Ctx, alloc: std.mem.Allocator) ![]Artifact {
    var out: std.ArrayList(Artifact) = .empty;
    const apps = try applicationsDir(ctx);
    if (ctx.dirExists(apps)) {
        var dir = std.Io.Dir.cwd().openDir(ctx.io, apps, .{ .iterate = true }) catch null;
        if (dir) |*d| {
            var names: std.ArrayList([]const u8) = .empty;
            var it = d.iterate();
            while (it.next(ctx.io) catch null) |e| {
                if (e.kind != .file and e.kind != .sym_link) continue;
                if (!std.mem.endsWith(u8, e.name, ".desktop")) continue;
                if (indexOfIgnoreCase(e.name, "affinity") == null) continue;
                const name = try alloc.dupe(u8, e.name);
                const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ apps, name });
                if (desktopentry.isOurs(ctx, path)) continue;
                try names.append(alloc, path);
            }
            d.close(ctx.io);
            std.mem.sort([]const u8, names.items, {}, struct {
                fn lt(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.lt);
            for (names.items) |path| {
                try out.append(alloc, .{
                    .kind = "menu",
                    .path = path,
                    .owner = FOREIGN,
                    .prefix = null,
                    .detail = try std.fmt.allocPrint(alloc, "Not ours: {s}", .{std.fs.path.basename(path)}),
                    .size = fileSize(ctx, path),
                });
            }
        }
    }
    const packages = try mimePackagesDir(ctx);
    if (ctx.dirExists(packages)) {
        var dir = std.Io.Dir.cwd().openDir(ctx.io, packages, .{ .iterate = true }) catch null;
        if (dir) |*d| {
            var names: std.ArrayList([]const u8) = .empty;
            var it = d.iterate();
            while (it.next(ctx.io) catch null) |e| {
                if (e.kind != .file and e.kind != .sym_link) continue;
                if (!std.mem.endsWith(u8, e.name, ".xml")) continue;
                const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ packages, e.name });
                if (mimeOwner(ctx, path).owner == .ours) continue;
                const body = ctx.readFileOrNull(path, 2 * 1024 * 1024) orelse continue;
                if (!containsAnyDocumentType(body)) continue;
                try names.append(alloc, path);
            }
            d.close(ctx.io);
            std.mem.sort([]const u8, names.items, {}, struct {
                fn lt(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.lt);
            for (names.items) |path| {
                try out.append(alloc, .{
                    .kind = "mime",
                    .path = path,
                    .owner = FOREIGN,
                    .prefix = null,
                    .detail = try std.fmt.allocPrint(alloc, "Not ours: {s}", .{std.fs.path.basename(path)}),
                    .size = fileSize(ctx, path),
                });
            }
        }
    }
    return out.items;
}

/// Every Affinity-related artifact on the host: ours grouped by prefix,
/// then foreign ones, then the shared handlers.
pub fn allArtifacts(ctx: *const Ctx, alloc: std.mem.Allocator, prefix_names: []const []const u8) ![]Artifact {
    var out: std.ArrayList(Artifact) = .empty;
    for (prefix_names) |name| {
        const items = try artifactsFor(ctx, alloc, name);
        try out.appendSlice(alloc, items);
    }
    const foreign = try foreignArtifacts(ctx, alloc);
    try out.appendSlice(alloc, foreign);
    const handlers = try defaultHandlers(ctx, alloc);
    try out.appendSlice(alloc, handlers);
    return out.items;
}

pub fn read(ctx: *const Ctx, artifact: *const Artifact) ![]const u8 {
    const p = artifact.path orelse return error.NoFile;
    return ctx.readFile(p, 8 * 1024 * 1024);
}

pub fn asidePath(ctx: *const Ctx, path: []const u8) ![]const u8 {
    return registry.asidePath(ctx, path);
}

/// Replace an artifact's text, keeping the previous copy aside (rename).
/// Returns where the previous copy went, or null if there was none.
pub fn write(ctx: *const Ctx, artifact: *const Artifact, text: []const u8, force: bool) !?[]const u8 {
    const p = artifact.path orelse return error.NoFile;
    if (artifact.owner != OURS and !force) return error.NotOurs;
    var kept: ?[]const u8 = null;
    if (ctx.exists(p)) {
        const k = try asidePath(ctx, p);
        try ctx.rename(p, k);
        kept = k;
    }
    ctx.writeFile(p, text, null) catch |err| {
        if (kept) |k| {
            if (!ctx.exists(p)) ctx.rename(k, p) catch {};
        }
        return err;
    };
    return kept;
}

/// Remove an artifact, keeping a copy aside. Returns where the copy went,
/// or null when it was already gone.
pub fn delete(ctx: *const Ctx, artifact: *const Artifact, force: bool) !?[]const u8 {
    const p = artifact.path orelse return error.NoFile;
    if (artifact.owner != OURS and !force) return error.NotOurs;
    if (!ctx.exists(p)) return null;
    const kept = try asidePath(ctx, p);
    try ctx.rename(p, kept);
    return kept;
}

/// Stop these document types being opened by one .desktop entry. There is no
/// `xdg-mime unset`: edit mimeapps.list's [Default Applications] section,
/// dropping this entry from each type's list (and the line if nothing left).
pub fn clearHandlers(ctx: *const Ctx, alloc: std.mem.Allocator, entry_name: []const u8, types_opt: ?[]const []const u8) ![][]const u8 {
    const types = types_opt orelse &DOCUMENT_TYPES;
    var changed: std.ArrayList([]const u8) = .empty;
    const files = try mimeappsFiles(ctx, alloc);
    for (files) |path| {
        const raw = ctx.readFileOrNull(path, 1024 * 1024) orelse continue;
        var out_lines: std.ArrayList([]const u8) = .empty;
        var section: []const u8 = "";
        var edited = false;
        // splitlines() semantics: a trailing newline doesn't create an empty
        // final line, so rewriting doesn't grow an extra blank line each run.
        var raw_lines: std.ArrayList([]const u8) = .empty;
        if (raw.len > 0) {
            const body_text = if (raw[raw.len - 1] == '\n') raw[0 .. raw.len - 1] else raw;
            var sit = std.mem.splitScalar(u8, body_text, '\n');
            while (sit.next()) |ln| raw_lines.append(alloc, ln) catch {};
        }
        for (raw_lines.items) |line_raw| {
            const line = std.mem.trimEnd(u8, line_raw, "\r");
            const stripped = std.mem.trim(u8, line, " \t\r");
            if (stripped.len > 0 and stripped[0] == '[' and stripped[stripped.len - 1] == ']') {
                section = stripped;
                try out_lines.append(alloc, line);
                continue;
            }
            if (!std.mem.eql(u8, section, "[Default Applications]")) {
                try out_lines.append(alloc, line);
                continue;
            }
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse {
                try out_lines.append(alloc, line);
                continue;
            };
            const mime = std.mem.trim(u8, line[0..eq], " \t");
            var wanted = false;
            for (types) |t| if (std.mem.eql(u8, t, mime)) {
                wanted = true;
                break;
            };
            if (!wanted) {
                try out_lines.append(alloc, line);
                continue;
            }
            const value = line[eq + 1 ..];
            var kept_list: std.ArrayList([]const u8) = .empty;
            var total_entries: usize = 0;
            var vit = std.mem.splitScalar(u8, value, ';');
            while (vit.next()) |e| {
                const ts = std.mem.trim(u8, e, " \t");
                if (ts.len == 0) continue;
                total_entries += 1;
                if (std.mem.eql(u8, ts, entry_name)) continue;
                try kept_list.append(alloc, ts);
            }
            if (kept_list.items.len == total_entries) {
                try out_lines.append(alloc, line);
                continue;
            }
            edited = true;
            if (kept_list.items.len > 0) {
                var joined: std.ArrayList(u8) = .empty;
                try joined.appendSlice(alloc, mime);
                try joined.append(alloc, '=');
                for (kept_list.items, 0..) |e, i| {
                    if (i > 0) try joined.append(alloc, ';');
                    try joined.appendSlice(alloc, e);
                }
                try joined.append(alloc, ';');
                try out_lines.append(alloc, joined.items);
                try changed.append(alloc, try std.fmt.allocPrint(alloc, "{s} no longer opens with {s}", .{ mime, entry_name }));
            } else {
                try changed.append(alloc, try std.fmt.allocPrint(alloc, "{s} has no default handler now", .{mime}));
            }
        }
        if (edited) {
            var body: std.ArrayList(u8) = .empty;
            for (out_lines.items) |ln| {
                try body.appendSlice(alloc, ln);
                try body.append(alloc, '\n');
            }
            ctx.writeFile(path, body.items, null) catch |err| {
                try changed.append(alloc, try std.fmt.allocPrint(alloc, "could not rewrite {s}: {s}", .{ path, @errorName(err) }));
            };
        }
    }
    return changed.items;
}

pub const HandoverPlan = struct {
    to_prefix: []const u8,
    entry: []const u8,
    from_prefix: ?[]const u8,
    from_entry: ?[]const u8,
    types: []const []const u8 = &DOCUMENT_TYPES,
    foreign_current: bool = false,

    pub fn summary(self: HandoverPlan, alloc: std.mem.Allocator) ![]const u8 {
        if (self.from_entry == null) return std.fmt.allocPrint(alloc, "Affinity documents will open in {s}.", .{self.to_prefix});
        if (self.from_prefix) |fp| return std.fmt.allocPrint(alloc, "Affinity documents open in {s} now. They would open in {s} instead.", .{ fp, self.to_prefix });
        return std.fmt.allocPrint(alloc, "Affinity documents are handled by {s}, which this application did not create. They would open in {s} instead.", .{ self.from_entry.?, self.to_prefix });
    }
};

pub fn planHandoverWith(ctx: *const Ctx, prefix_name: []const u8, command_label: []const u8, handlers: ?[]const Artifact) !HandoverPlan {
    const entry_path_full = try desktopentry.entryPath(ctx, prefix_name, command_label);
    const current = if (handlers) |h| h else try defaultHandlers(ctx, ctx.alloc);
    var from_entry: ?[]const u8 = null;
    for (current) |a| {
        if (a.value) |v| {
            from_entry = v;
            break;
        }
    }
    const from_prefix = handlerPrefix(ctx, current);
    const entry_name = std.fs.path.basename(entry_path_full);
    return .{
        .to_prefix = prefix_name,
        .entry = entry_name,
        .from_prefix = from_prefix,
        .from_entry = from_entry,
        .foreign_current = from_entry != null and from_prefix == null,
    };
}

pub fn planHandover(ctx: *const Ctx, prefix_name: []const u8, command_label: []const u8) !HandoverPlan {
    return planHandoverWith(ctx, prefix_name, command_label, null);
}

pub fn applyHandover(ctx: *const Ctx, plan: HandoverPlan) ![][]const u8 {
    const apps = try applicationsDir(ctx);
    const entry_path_full = try std.fmt.allocPrint(ctx.alloc, "{s}/{s}", .{ apps, plan.entry });
    if (!ctx.fileExists(entry_path_full)) return error.FileExists;
    var problems: std.ArrayList([]const u8) = .empty;
    for (plan.types) |mime| {
        const res = runCaptureStatus(ctx, &.{ "xdg-mime", "default", plan.entry, mime });
        if (res.output == null) {
            try problems.append(ctx.alloc, try std.fmt.allocPrint(ctx.alloc, "{s}: xdg-mime could not run", .{mime}));
        } else if (res.code) |code| {
            if (code != 0) try problems.append(ctx.alloc, try std.fmt.allocPrint(ctx.alloc, "{s}: xdg-mime exited {d}", .{ mime, code }));
        } else {
            try problems.append(ctx.alloc, try std.fmt.allocPrint(ctx.alloc, "{s}: xdg-mime terminated", .{mime}));
        }
    }
    desktopentry.refreshMenu(ctx);
    return problems.items;
}

// ------------------------------------------------------------- tests -----

const testing = std.testing;

fn testCtx(a: std.mem.Allocator, io: std.Io, root: []const u8) Ctx {
    return Ctx{ .alloc = a, .io = io, .home = root, .environ = &.{} };
}

test "hoststate: mime marker attribution and foreign artifacts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const base = "/tmp/aol-hoststate-test";
    const ctx = testCtx(a, io, base);
    _ = ctx.removeTree(base);
    try ctx.makeDir(base ++ "/data/applications");
    try ctx.makeDir(base ++ "/data/mime/packages");
    try ctx.makeDir(base ++ "/data/icons");
    defer _ = ctx.removeTree(base);
    const env = [_][*:0]const u8{"XDG_DATA_HOME=/tmp/aol-hoststate-test/data"};
    const ctx2 = Ctx{ .alloc = a, .io = io, .home = base, .environ = &env };

    const mime = try mimePath(&ctx2, "Working");
    try ctx2.writeFile(mime, "<?xml version=\"1.0\"?>\n<!-- X-AffinityManager-Prefix: Working -->\n<mime-info><mime-type type=\"application/afphoto\"/></mime-info>\n", null);
    const mo = mimeOwner(&ctx2, mime);
    try testing.expectEqual(Owner.ours, mo.owner);
    try testing.expectEqualStrings("Working", mo.prefix.?);

    const foreign_mime = try std.fmt.allocPrint(a, "{s}/data/mime/packages/x-wine-extension-af.xml", .{base});
    try ctx2.writeFile(foreign_mime, "<mime-info><mime-type type=\"application/af\"/></mime-info>", null);
    const foreign_desktop = try std.fmt.allocPrint(a, "{s}/Affinity.desktop", .{try applicationsDir(&ctx2)});
    try ctx2.writeFile(foreign_desktop, "[Desktop Entry]\nName=Affinity\nExec=wine\n", null);
    const listed = try foreignArtifacts(&ctx2, a);
    var saw_desktop = false;
    var saw_mime = false;
    for (listed) |art| {
        if (std.mem.eql(u8, art.path.?, foreign_desktop)) saw_desktop = true;
        if (std.mem.eql(u8, art.path.?, foreign_mime)) saw_mime = true;
        try testing.expectEqual(Owner.foreign, art.owner);
    }
    try testing.expect(saw_desktop and saw_mime);

    // write/delete keep old copy aside; foreign refused without force
    const ours_art = Artifact{ .kind = "icon", .path = try iconPath(&ctx2, "Working"), .owner = .ours, .prefix = "Working", .detail = "icon" };
    try ctx2.writeFile(ours_art.path.?, "old", null);
    const kept = (try write(&ctx2, &ours_art, "new", false)).?;
    try testing.expect(ctx2.exists(kept));
    try testing.expectEqualStrings("new", try read(&ctx2, &ours_art));
    const kept_del = try delete(&ctx2, &ours_art, false);
    try testing.expect(kept_del == null or ctx2.exists(kept_del.?));
    try testing.expect(!ctx2.exists(ours_art.path.?));

    const foreign_art = Artifact{ .kind = "menu", .path = foreign_desktop, .owner = .foreign, .prefix = null, .detail = "foreign" };
    try testing.expectError(error.NotOurs, write(&ctx2, &foreign_art, "x", false));
    try testing.expectError(error.NotOurs, delete(&ctx2, &foreign_art, false));
    // force writes overwrite with backup kept
    const kept2 = try write(&ctx2, &foreign_art, "[Desktop Entry]\nName=New\n", true);
    try testing.expect(kept2 != null and ctx2.exists(kept2.?));
}

test "hoststate: clearHandlers drops only the named entry" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const base = "/tmp/aol-hoststate-clear-test";
    const ctx = Ctx{ .alloc = a, .io = io, .home = base, .environ = &.{} };
    _ = ctx.removeTree(base);
    try ctx.makeDir(base ++ "/.config");
    defer _ = ctx.removeTree(base);
    const list_path = base ++ "/.config/mimeapps.list";
    try ctx.writeFile(list_path, "[Default Applications]\napplication/afphoto=Affinity.desktop;Other.desktop;\napplication/afdesign=Other.desktop;\n[Added Associations]\napplication/afphoto=Affinity.desktop;\n", null);
    const changed = try clearHandlers(&ctx, a, "Affinity.desktop", null);
    try testing.expect(changed.len >= 1);
    const text = try ctx.readFile(list_path, 1024 * 1024);
    try testing.expect(std.mem.indexOf(u8, text, "application/afphoto=Other.desktop;") != null);
    try testing.expect(std.mem.indexOf(u8, text, "application/afdesign=Other.desktop;") != null);
    // Added Associations section untouched
    try testing.expect(std.mem.indexOf(u8, text, "[Added Associations]\napplication/afphoto=Affinity.desktop;") != null);
}
