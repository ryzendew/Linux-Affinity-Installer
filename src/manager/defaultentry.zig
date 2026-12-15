//! The Default Affinity: the menu's "Affinity" entry, and what opens
//! documents (port of defaultentry.py).
//!
//! One fixed-name Affinity.desktop, one default handler per Affinity document
//! type and one for affinity://, system-wide. Entries written here carry both
//! DEFAULT_MARKER and desktopentry.MARKER, so the Default can be read back and
//! removing its prefix knows the entries are its own. Somebody else's copy is
//! moved aside into the manager's directory before being replaced, never
//! deleted.

const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;
const commands = @import("commands.zig");
const desktopentry = @import("desktopentry.zig");
const hoststate = @import("hoststate.zig");
const probe = @import("probe.zig");
const registry = @import("registry.zig");

pub const DEFAULT_MARKER = "X-AffinityManager-Default";
pub const MAIN = "Affinity.desktop";
pub const URL_HANDLER = "affinity-url-handler.desktop";
pub const URL_SCHEME = "x-scheme-handler/affinity";
pub const DOCUMENT_TYPES = hoststate.DOCUMENT_TYPES;
pub const MENU_LABEL = "Affinity";

pub fn mainEntry(ctx: *const Ctx) ![]const u8 {
    return std.fmt.allocPrint(ctx.alloc, "{s}/{s}", .{ try desktopentry.applicationsDir(ctx), MAIN });
}

pub fn urlHandler(ctx: *const Ctx) ![]const u8 {
    return std.fmt.allocPrint(ctx.alloc, "{s}/{s}", .{ try desktopentry.applicationsDir(ctx), URL_HANDLER });
}

pub fn backupDir(ctx: *const Ctx) ![]const u8 {
    return std.fmt.allocPrint(ctx.alloc, "{s}/host-backups", .{try registry.managerDir(ctx)});
}

fn marker(ctx: *const Ctx, path: []const u8, key: []const u8) ?[]const u8 {
    const text = ctx.readFileOrNull(path, 256 * 1024) orelse return null;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (std.mem.startsWith(u8, line, key) and line.len > key.len and line[key.len] == '=') {
            const v = std.mem.trim(u8, line[key.len + 1 ..], " \t\r");
            if (v.len > 0) return ctx.alloc.dupe(u8, v) catch null;
        }
    }
    return null;
}

/// The managed prefix that is the Default, or null (reads the marker from
/// the fixed-name entry).
pub fn current(ctx: *const Ctx) ?[]const u8 {
    return marker(ctx, mainEntry(ctx) catch return null, DEFAULT_MARKER);
}

/// The WINEPREFIX a desktop entry runs, as written, or null.
pub fn launchedPrefix(ctx: *const Ctx, path: []const u8) ?[]const u8 {
    const exec_line = marker(ctx, path, "Exec") orelse return null;
    // Python regex: "WINEPREFIX=([^"]+)" first (execQuote produces the whole
    // quoted assignment for paths with spaces), then WINEPREFIX="..."/'...'/word.
    const quoted_assignment = "\"WINEPREFIX=";
    if (std.mem.indexOf(u8, exec_line, quoted_assignment)) |at| {
        const start = at + quoted_assignment.len;
        if (std.mem.indexOfScalarPos(u8, exec_line, start, '"')) |end| {
            if (end > start) return ctx.alloc.dupe(u8, exec_line[start..end]) catch null;
        }
    }
    const needle = "WINEPREFIX=";
    const at = std.mem.indexOf(u8, exec_line, needle) orelse return null;
    var i = at + needle.len;
    if (i >= exec_line.len) return null;
    if (exec_line[i] == '"') {
        i += 1;
        const end = std.mem.indexOfScalarPos(u8, exec_line, i, '"') orelse return null;
        return ctx.alloc.dupe(u8, exec_line[i..end]) catch null;
    }
    if (exec_line[i] == '\'') {
        i += 1;
        const end = std.mem.indexOfScalarPos(u8, exec_line, i, '\'') orelse return null;
        return ctx.alloc.dupe(u8, exec_line[i..end]) catch null;
    }
    var end = i;
    while (end < exec_line.len and exec_line[end] != ' ' and exec_line[end] != '\t') end += 1;
    if (end == i) return null;
    return ctx.alloc.dupe(u8, exec_line[i..end]) catch null;
}

pub const Launch = struct { command: commands.Command, takes_files: bool };

/// How this prefix's Affinity is started from a menu, and whether that
/// command takes documents: affinity-on-linux.exe first, then
/// AffinityHook.exe, then Affinity.exe.
pub fn launchCommand(ctx: *const Ctx, prefix_in: []const u8) !Launch {
    const prefix = try ctx.expandHome(prefix_in);
    const app = try ctx.join(&.{ prefix, probe.AFFINITY_SUBDIR });
    const link = try ctx.join(&.{ prefix, "ElementalWarriorWine" });
    const link_wine = try ctx.join(&.{ link, "bin/wine" });
    var build: []const u8 = "";
    var wine = link_wine;
    if (ctx.isSymlink(link)) {
        if (ctx.readLink(link)) |target| {
            build = try ctx.alloc.dupe(u8, std.fs.path.basename(std.mem.trimEnd(u8, target, "/")));
        } else |_| {}
    }
    if (!ctx.fileExists(wine)) {
        const builds = try probe.wineBuilds(ctx, prefix);
        if (builds.len == 0) return error.NoWine;
        build = builds[0];
        wine = try ctx.join(&.{ prefix, build, "bin/wine" });
    }
    var exe: ?[]const u8 = null;
    for ([_][]const u8{ "affinity-on-linux.exe", "AffinityHook.exe", "Affinity.exe" }) |name| {
        const candidate = try ctx.join(&.{ app, name });
        if (ctx.fileExists(candidate)) {
            exe = candidate;
            break;
        }
    }
    const exe_path = exe orelse return error.NotInstalled;
    const argv = try ctx.alloc.alloc([]const u8, 2);
    argv[0] = wine;
    argv[1] = exe_path;
    const env = try commands.launchEnv(ctx.alloc, ctx, prefix, build, null, null);
    const base = std.fs.path.basename(std.mem.trimEnd(u8, prefix, "/"));
    const command = commands.Command{
        .group = "Menu",
        .label = MENU_LABEL,
        .detail = try std.fmt.allocPrint(ctx.alloc, "Affinity in {s}", .{base}),
        .argv = argv,
        .env = env,
    };
    const takes_files = std.mem.eql(u8, std.fs.path.basename(exe_path), "affinity-on-linux.exe");
    return .{ .command = command, .takes_files = takes_files };
}

/// Can this prefix's Wine take the Canva sign-in callback? Wine 9 and 10 can;
/// on 11.x only a build resolving WinRT namespaces (the Affinity patches, and
/// upstream 11.19+) may install the handler.
pub fn signInSupported(ctx: *const Ctx, prefix: []const u8) bool {
    const launch = launchCommand(ctx, prefix) catch return false;
    const wine = launch.command.argv[0];
    if (std.fs.path.dirname(wine)) |bin_dir| {
        if (std.fs.path.dirname(bin_dir)) |root| {
            const wintypes_path = std.fmt.allocPrint(ctx.alloc, "{s}/lib/wine/x86_64-windows/wintypes.dll", .{root}) catch return false;
            if (ctx.readFileOrNull(wintypes_path, 64 * 1024 * 1024)) |data| {
                for ([_][]const u8{ "WinMetadata", "WinMetaData" }) |name| {
                    var utf16: [24]u16 = undefined;
                    const n = std.unicode.utf8ToUtf16Le(&utf16, name) catch continue;
                    if (std.mem.indexOf(u8, data, std.mem.sliceAsBytes(utf16[0..n])) != null) return true;
                }
            }
            const build = std.fs.path.basename(root);
            if (commands.wineBuildVersion(build)) |v| {
                return v[0] == 9 or v[0] == 10;
            }
        }
    }
    return false;
}

pub const DefaultPlan = struct {
    to_name: []const u8,
    to_path: []const u8,
    from_name: ?[]const u8,
    from_launches: ?[]const u8,
    foreign: bool,
    sign_in: bool,

    pub fn summary(self: *const DefaultPlan, alloc: std.mem.Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        if (self.from_name != null and std.mem.eql(u8, self.from_name.?, self.to_name)) {
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s} is already the Default; its entries will be rewritten.", .{self.to_name}));
        } else if (self.from_name) |fnm| {
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "The Default is {s} now. The menu's Affinity entry and double-clicked documents would open {s} instead.", .{ fnm, self.to_name }));
        } else if (self.foreign) {
            if (self.from_launches) |fl| {
                try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "The menu's Affinity entry was not written by the manager, which runs {s}. It would be moved aside, and the entry and double-clicked documents would open {s}.", .{ fl, self.to_name }));
            } else {
                try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "The menu's Affinity entry was not written by the manager. It would be moved aside, and the entry and double-clicked documents would open {s}.", .{self.to_name}));
            }
        } else {
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "The menu's Affinity entry and double-clicked documents will open {s}.", .{self.to_name}));
        }
        if (!self.sign_in) {
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "\n\nCanva sign-in stays where it is: {s}'s Wine cannot take the sign-in callback.", .{self.to_name}));
        }
        return out.items;
    }
};

pub fn plan(ctx: *const Ctx, name: []const u8, path: []const u8) !DefaultPlan {
    const entry = try mainEntry(ctx);
    const exists = ctx.fileExists(entry);
    const ours = exists and marker(ctx, entry, DEFAULT_MARKER) != null;
    const from_name = if (exists) marker(ctx, entry, DEFAULT_MARKER) else null;
    return .{
        .to_name = name,
        .to_path = try ctx.expandHome(path),
        .from_name = from_name,
        .from_launches = if (ours) null else launchedPrefix(ctx, entry),
        .foreign = exists and !ours,
        .sign_in = signInSupported(ctx, path),
    };
}

fn setAside(ctx: *const Ctx, path: []const u8, notes: *std.ArrayList([]const u8)) !void {
    if (!ctx.fileExists(path) or marker(ctx, path, DEFAULT_MARKER) != null) return;
    const stamp = try @import("ctx.zig").compactStamp(ctx.alloc, ctx.nowSecs());
    const dest = try std.fmt.allocPrint(ctx.alloc, "{s}/{s}.{s}", .{ try backupDir(ctx), std.fs.path.basename(path), stamp });
    if (std.fs.path.dirname(dest)) |dir| try ctx.makeDir(dir);
    try ctx.rename(path, dest);
    try notes.append(ctx.alloc, try std.fmt.allocPrint(ctx.alloc, "{s} was not the manager's; moved to {s}", .{ std.fs.path.basename(path), dest }));
}

pub fn xdgMimeDefault(ctx: *const Ctx, entry_name: []const u8, mime: []const u8) ?[]const u8 {
    if (xdg_stub) |stub| return stub(entry_name, mime);
    const opts: std.process.SpawnOptions = .{
        .argv = &.{ "xdg-mime", "default", entry_name, mime },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    };
    var child = std.process.spawn(ctx.io, opts) catch return std.fmt.allocPrint(ctx.alloc, "{s}: could not run xdg-mime", .{mime}) catch null;
    const term = child.wait(ctx.io) catch return std.fmt.allocPrint(ctx.alloc, "{s}: xdg-mime failed", .{mime}) catch null;
    switch (term) {
        .exited => |code| {
            if (code != 0) return std.fmt.allocPrint(ctx.alloc, "{s}: xdg-mime exited {d}", .{ mime, code }) catch null;
            return null;
        },
        else => return std.fmt.allocPrint(ctx.alloc, "{s}: xdg-mime terminated", .{mime}) catch null,
    }
}

pub var xdg_stub: ?*const fn ([]const u8, []const u8) ?[]const u8 = null;

fn execWithField(ctx: *const Ctx, command: *const commands.Command, field: []const u8) ![]const u8 {
    const line = try desktopentry.execLine(ctx, command);
    if (field.len == 0) return line;
    return std.fmt.allocPrint(ctx.alloc, "{s} {s}", .{ line, field });
}

fn writeLines(ctx: *const Ctx, path: []const u8, lines: []const []const u8) !void {
    var body: std.ArrayList(u8) = .empty;
    for (lines) |ln| {
        try body.appendSlice(ctx.alloc, ln);
        try body.append(ctx.alloc, '\n');
    }
    const tmp = try std.fmt.allocPrint(ctx.alloc, "{s}.new", .{path});
    try ctx.writeFile(tmp, body.items, null);
    try ctx.rename(tmp, path);
}

/// Make the prefix in the plan the Default. Returns notes for the user.
pub fn apply(ctx: *const Ctx, p: *const DefaultPlan) ![][]const u8 {
    const launch = try launchCommand(ctx, p.to_path);
    var notes: std.ArrayList([]const u8) = .empty;
    const apps = try desktopentry.applicationsDir(ctx);
    try ctx.makeDir(apps);
    const marker_default = try std.fmt.allocPrint(ctx.alloc, "{s}={s}", .{ DEFAULT_MARKER, p.to_name });
    const marker_prefix = try std.fmt.allocPrint(ctx.alloc, "{s}={s}", .{ desktopentry.MARKER, p.to_name });

    const main_path = try mainEntry(ctx);
    try setAside(ctx, main_path, &notes);
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.appendSlice(ctx.alloc, &.{
        "[Desktop Entry]",
        "Type=Application",
        "Name=Affinity",
        try std.fmt.allocPrint(ctx.alloc, "Comment=Default Affinity: {s}", .{p.to_name}),
        try std.fmt.allocPrint(ctx.alloc, "Exec={s}", .{try execWithField(ctx, &launch.command, if (launch.takes_files) "%F" else "")}),
        try std.fmt.allocPrint(ctx.alloc, "Path={s}", .{p.to_path}),
        "Terminal=false",
        "Categories=Graphics;2DGraphics;RasterGraphics;VectorGraphics;",
        "StartupNotify=true",
        "StartupWMClass=affinity.exe",
    });
    if (desktopentry.findIcon(ctx)) |ic| {
        try lines.insert(ctx.alloc, 4, try std.fmt.allocPrint(ctx.alloc, "Icon={s}", .{ic}));
    }
    if (launch.takes_files) {
        var mime_line: std.ArrayList(u8) = .empty;
        try mime_line.appendSlice(ctx.alloc, "MimeType=");
        for (DOCUMENT_TYPES) |t| {
            try mime_line.appendSlice(ctx.alloc, t);
            try mime_line.append(ctx.alloc, ';');
        }
        try lines.append(ctx.alloc, mime_line.items);
    }
    try lines.append(ctx.alloc, marker_default);
    try lines.append(ctx.alloc, marker_prefix);
    try writeLines(ctx, main_path, lines.items);

    if (p.sign_in) {
        const url_path = try urlHandler(ctx);
        try setAside(ctx, url_path, &notes);
        const url_lines = [_][]const u8{
            "[Desktop Entry]",
            "Type=Application",
            try std.fmt.allocPrint(ctx.alloc, "Name=Affinity sign-in handler ({s})", .{p.to_name}),
            try std.fmt.allocPrint(ctx.alloc, "Exec={s}", .{try execWithField(ctx, &launch.command, "%u")}),
            try std.fmt.allocPrint(ctx.alloc, "MimeType={s};", .{URL_SCHEME}),
            "NoDisplay=true",
            "Terminal=false",
            marker_default,
            marker_prefix,
        };
        try writeLines(ctx, url_path, &url_lines);
    }

    var problems: std.ArrayList([]const u8) = .empty;
    if (launch.takes_files) {
        for (DOCUMENT_TYPES) |t| {
            if (xdgMimeDefault(ctx, MAIN, t)) |e| try problems.append(ctx.alloc, e);
        }
    } else {
        try notes.append(ctx.alloc, try std.fmt.allocPrint(ctx.alloc, "{s} has no affinity-on-linux.exe, so double-clicked documents are not handed to it; run Setup there to add it.", .{p.to_name}));
    }
    if (p.sign_in) {
        if (xdgMimeDefault(ctx, URL_HANDLER, URL_SCHEME)) |e| try problems.append(ctx.alloc, e);
    }
    for (problems.items) |x| {
        try notes.append(ctx.alloc, try std.fmt.allocPrint(ctx.alloc, "Could not set a default: {s}", .{x}));
    }
    desktopentry.refreshMenu(ctx);
    return notes.items;
}

// ----------------------------------------------- a named entry per prefix --

pub fn menuName(alloc: std.mem.Allocator, prefix_name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "Affinity — {s}", .{prefix_name});
}

pub fn hasMenuEntry(ctx: *const Ctx, prefix_name: []const u8) bool {
    const p = desktopentry.entryPath(ctx, prefix_name, MENU_LABEL) catch return false;
    return ctx.fileExists(p);
}

pub fn addMenuEntry(ctx: *const Ctx, prefix_name: []const u8, path: []const u8) ![]const u8 {
    const launch = try launchCommand(ctx, path);
    const name = try menuName(ctx.alloc, prefix_name);
    const comment = try std.fmt.allocPrint(ctx.alloc, "Affinity in the {s} prefix", .{prefix_name});
    return desktopentry.write(ctx, prefix_name, &launch.command, name, comment, null);
}

pub fn removeMenuEntry(ctx: *const Ctx, prefix_name: []const u8) bool {
    const argv = ctx.alloc.alloc([]const u8, 1) catch return false;
    argv[0] = "true";
    const env = ctx.alloc.alloc(commands.EnvVar, 0) catch return false;
    const cmd = commands.Command{ .group = "Menu", .label = MENU_LABEL, .detail = "", .argv = argv, .env = env };
    return desktopentry.remove(ctx, prefix_name, &cmd) catch false;
}

// ------------------------------------------------------------- tests -----

const testing = std.testing;

const StubDefaults = struct {
    var count: usize = 0;
    var last_entry: []const u8 = "";
    var last_mime: []const u8 = "";
    fn fnStub(entry: []const u8, mime: []const u8) ?[]const u8 {
        count += 1;
        last_entry = entry;
        last_mime = mime;
        return null;
    }
};

fn makePrefix(ctx: *const Ctx, a: std.mem.Allocator, root: []const u8, name: []const u8, build: []const u8, handler: bool) ![]const u8 {
    const prefix = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, name });
    const wine = try std.fmt.allocPrint(a, "{s}/{s}/bin/wine", .{ prefix, build });
    try ctx.makeDir(std.fs.path.dirname(wine).?);
    try ctx.writeFile(wine, "", 0o755);
    const lib = try std.fmt.allocPrint(a, "{s}/{s}/lib/wine/x86_64-windows", .{ prefix, build });
    try ctx.makeDir(lib);
    var utf16: [24]u16 = undefined;
    const n = try std.unicode.utf8ToUtf16Le(&utf16, "WinMetaData");
    try ctx.writeFile(try std.fmt.allocPrint(a, "{s}/wintypes.dll", .{lib}), std.mem.sliceAsBytes(utf16[0..n]), null);
    try std.Io.Dir.cwd().symLink(ctx.io, build, try std.fmt.allocPrint(a, "{s}/ElementalWarriorWine", .{prefix}), .{ .is_directory = true });
    const app = try std.fmt.allocPrint(a, "{s}/drive_c/Program Files/Affinity/Affinity", .{prefix});
    try ctx.makeDir(app);
    try ctx.writeFile(try std.fmt.allocPrint(a, "{s}/AffinityHook.exe", .{app}), "", null);
    if (handler) try ctx.writeFile(try std.fmt.allocPrint(a, "{s}/affinity-on-linux.exe", .{app}), "", null);
    return prefix;
}

test "defaultentry: making a prefix the default writes entries and markers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const base = "/tmp/aol-defaultentry-test";
    const root = base ++ "/root";
    const ctx0 = Ctx{ .alloc = a, .io = io, .home = base, .environ = &.{} };
    _ = ctx0.removeTree(base);
    try ctx0.makeDir(base);
    defer _ = ctx0.removeTree(base);
    const env = [_][*:0]const u8{
        "XDG_DATA_HOME=/tmp/aol-defaultentry-test/data",
        "AFFINITY_MANAGER_HOME=/tmp/aol-defaultentry-test/base",
    };
    const ctx = Ctx{ .alloc = a, .io = io, .home = base, .environ = &env };
    StubDefaults.count = 0;
    xdg_stub = &StubDefaults.fnStub;
    defer xdg_stub = null;

    const work = try makePrefix(&ctx, a, root, "Work", "ElementalWarrior-wine-11.19", true);
    var p = try plan(&ctx, "Work", work);
    try testing.expect(p.sign_in);
    const notes = try apply(&ctx, &p);
    _ = notes;
    try testing.expectEqualStrings("Work", current(&ctx).?);
    const main_text = try ctx.readFile(try mainEntry(&ctx), 64 * 1024);
    try testing.expect(std.mem.indexOf(u8, main_text, "WINEPREFIX=/tmp/aol-defaultentry-test/root/Work") != null);
    try testing.expect(std.mem.indexOf(u8, main_text, "affinity-on-linux.exe") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, main_text, "%F"));
    try testing.expect(std.mem.indexOf(u8, main_text, "MimeType=application/af;") != null);
    const url_text = try ctx.readFile(try urlHandler(&ctx), 64 * 1024);
    try testing.expect(std.mem.indexOf(u8, url_text, "%u") != null);
    try testing.expect(StubDefaults.count > 0);
    try testing.expectEqualStrings("affinity-url-handler.desktop", StubDefaults.last_entry);
    try testing.expectEqualStrings("x-scheme-handler/affinity", StubDefaults.last_mime);

    // switching Default names both prefixes in the summary
    const test_prefix = try makePrefix(&ctx, a, root, "Test", "ElementalWarrior-wine-11.19", true);
    const p2 = try plan(&ctx, "Test", test_prefix);
    const summary = try p2.summary(a);
    try testing.expect(std.mem.indexOf(u8, summary, "Work") != null);
    try testing.expect(std.mem.indexOf(u8, summary, "Test") != null);
    _ = try apply(&ctx, &p2);
    try testing.expectEqualStrings("Test", current(&ctx).?);
}

test "defaultentry: foreign entry moved aside; no handler means no documents; named entries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const base = "/tmp/aol-defaultentry-test2";
    const root = base ++ "/root";
    const ctx0 = Ctx{ .alloc = a, .io = io, .home = base, .environ = &.{} };
    _ = ctx0.removeTree(base);
    try ctx0.makeDir(base);
    defer _ = ctx0.removeTree(base);
    const env = [_][*:0]const u8{
        "XDG_DATA_HOME=/tmp/aol-defaultentry-test2/data",
        "AFFINITY_MANAGER_HOME=/tmp/aol-defaultentry-test2/base",
    };
    const ctx = Ctx{ .alloc = a, .io = io, .home = base, .environ = &env };
    xdg_stub = &StubDefaults.fnStub;
    defer xdg_stub = null;

    const work = try makePrefix(&ctx, a, root, "Work", "ElementalWarrior-wine-11.19", true);
    const apps = try desktopentry.applicationsDir(&ctx);
    try ctx.makeDir(apps);
    try ctx.writeFile(try mainEntry(&ctx), "[Desktop Entry]\nName=Affinity\nExec=env WINEPREFIX=/old wine x\n", null);
    const p = try plan(&ctx, "Work", work);
    try testing.expect(p.foreign);
    try testing.expectEqualStrings("/old", p.from_launches.?);
    _ = try apply(&ctx, &p);
    // backup exists
    const bdir = try backupDir(&ctx);
    var bd = std.Io.Dir.cwd().openDir(io, bdir, .{ .iterate = true }) catch null;
    var found = false;
    if (bd) |*d| {
        var it = d.iterate();
        while (it.next(io) catch null) |e| {
            if (std.mem.startsWith(u8, e.name, "Affinity.desktop.")) found = true;
        }
        d.close(io);
    }
    try testing.expect(found);

    // no handler exe: no %F, no MimeType, no document defaults
    const nohandler = try makePrefix(&ctx, a, root, "NoHandler", "ElementalWarrior-wine-11.19", false);
    StubDefaults.count = 0;
    const pnf = try plan(&ctx, "NoHandler", nohandler);
    _ = try apply(&ctx, &pnf);
    const text = try ctx.readFile(try mainEntry(&ctx), 64 * 1024);
    try testing.expect(std.mem.indexOf(u8, text, "AffinityHook.exe") != null);
    try testing.expect(std.mem.indexOf(u8, text, "%F") == null);
    try testing.expect(std.mem.indexOf(u8, text, "MimeType") == null);

    // a wine that cannot take the sign-in leaves the handler alone
    const old = try makePrefix(&ctx, a, root, "Old", "ElementalWarrior-wine-11.12", true);
    try ctx.writeFile(try std.fmt.allocPrint(a, "{s}/ElementalWarrior-wine-11.12/lib/wine/x86_64-windows/wintypes.dll", .{old}), "", null);
    const po = try plan(&ctx, "Old", old);
    try testing.expect(!po.sign_in);
    // named entry separate and takes no documents
    const menupath = try addMenuEntry(&ctx, "Work", work);
    const mt = try ctx.readFile(menupath, 64 * 1024);
    try testing.expect(std.mem.indexOf(u8, mt, "Name=Affinity — Work") != null);
    try testing.expect(std.mem.indexOf(u8, mt, "MimeType") == null);
    try testing.expect(hasMenuEntry(&ctx, "Work"));
    try testing.expect(removeMenuEntry(&ctx, "Work"));
    try testing.expect(!ctx.exists(menupath));
}
