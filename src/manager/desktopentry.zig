//! Menu entries for a prefix's commands (port of desktopentry.py).
//! Entries written here carry `X-AffinityManager-Prefix`, so the manager can
//! tell its own entries from AffinityOnLinux's fixed-name ones and never edit
//! or remove somebody else's.

const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;
const commands = @import("commands.zig");

pub const MARKER = "X-AffinityManager-Prefix";
pub const COMMAND_MARKER = "X-AffinityManager-Command";

pub fn applicationsDir(ctx: *const Ctx) ![]const u8 {
    const data = try ctx.xdgDataHome();
    return std.fmt.allocPrint(ctx.alloc, "{s}/applications", .{data});
}

pub fn slug(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var last_dash = true;
    for (text) |raw| {
        const c = std.ascii.toLower(raw);
        if ((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9')) {
            try out.append(alloc, c);
            last_dash = false;
        } else if (!last_dash) {
            try out.append(alloc, '-');
            last_dash = true;
        }
    }
    if (out.items.len == 0) return alloc.dupe(u8, "entry");
    return std.mem.trimEnd(u8, out.items, "-");
}

pub fn entryPath(ctx: *const Ctx, prefix_name: []const u8, command_label: []const u8) ![]const u8 {
    const dir = try applicationsDir(ctx);
    const ps = try slug(ctx.alloc, prefix_name);
    const cs = try slug(ctx.alloc, command_label);
    return std.fmt.allocPrint(ctx.alloc, "{s}/affinity-manager-{s}-{s}.desktop", .{ dir, ps, cs });
}

fn hasFileNamedRecursive(ctx: *const Ctx, dir_path: []const u8, target: []const u8, depth: usize) bool {
    if (depth == 0) return false;
    var dir = std.Io.Dir.cwd().openDir(ctx.io, dir_path, .{ .iterate = true }) catch return false;
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (it.next(ctx.io) catch null) |e| {
        if (e.kind == .file and std.mem.eql(u8, e.name, target)) return true;
        if (e.kind == .directory and depth > 1) {
            const child = std.fmt.allocPrint(ctx.alloc, "{s}/{s}", .{ dir_path, e.name }) catch continue;
            if (hasFileNamedRecursive(ctx, child, target, depth - 1)) return true;
        }
    }
    return false;
}

/// An icon name already present on this system, or null. Only ever a name,
/// never a bundled file (the Affinity artwork is Serif's).
pub fn findIcon(ctx: *const Ctx) ?[]const u8 {
    const names = [_][]const u8{ "Affinity", "affinity", "AffinityPhoto", "affinity-photo" };
    const exts = [_][]const u8{ ".png", ".svg", ".xpm" };
    var roots: std.ArrayList([]const u8) = .empty;
    defer roots.deinit(ctx.alloc);
    if (std.fmt.allocPrint(ctx.alloc, "{s}/.local/share/icons", .{ctx.home})) |p| roots.append(ctx.alloc, p) catch {} else |_| {}
    roots.append(ctx.alloc, "/usr/share/icons") catch {};
    roots.append(ctx.alloc, "/usr/share/pixmaps") catch {};
    for (roots.items) |root| {
        if (!ctx.dirExists(root)) continue;
        for (names) |name| {
            for (exts) |ext| {
                const target = std.fmt.allocPrint(ctx.alloc, "{s}{s}", .{ name, ext }) catch continue;
                if (hasFileNamedRecursive(ctx, root, target, 6)) return name;
            }
        }
    }
    return null;
}

/// Characters the Desktop Entry spec reserves in Exec.
fn isReserved(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', '"', '\'', '\\', '>', '<', '~', '|', '&', ';', '$', '*', '?', '#', '(', ')', '`' => true,
        else => false,
    };
}

/// One Exec argument: double-quoted if needed, with ", `, $ and \\ escaped
/// inside, then backslashes doubled for the string escape, and % doubled.
pub fn execQuote(alloc: std.mem.Allocator, arg: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (arg.len == 0) {
        try out.append(alloc, '"');
        try out.append(alloc, '"');
        return out.items;
    }
    var reserved = false;
    for (arg) |c| {
        if (isReserved(c)) {
            reserved = true;
            break;
        }
    }
    if (!reserved) {
        for (arg) |c| {
            if (c == '%') try out.append(alloc, '%');
            try out.append(alloc, c);
        }
        return out.items;
    }
    try out.append(alloc, '"');
    for (arg) |c| {
        if (c == '"' or c == '`' or c == '$' or c == '\\') try out.append(alloc, '\\');
        try out.append(alloc, c);
    }
    try out.append(alloc, '"');
    // backslashes doubled for the Desktop Entry string escape, then % doubled
    var final: std.ArrayList(u8) = .empty;
    for (out.items) |c| {
        if (c == '\\') try final.append(alloc, '\\');
        if (c == '%') try final.append(alloc, '%');
        try final.append(alloc, c);
    }
    return final.items;
}

pub fn execLine(ctx: *const Ctx, command: *const commands.Command) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (command.env.len > 0) {
        try out.appendSlice(ctx.alloc, "env");
        const sorted = try ctx.alloc.dupe(commands.EnvVar, command.env);
        std.mem.sort(commands.EnvVar, sorted, {}, struct {
            fn lt(_: void, a: commands.EnvVar, b: commands.EnvVar) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lt);
        for (sorted) |v| {
            try out.append(ctx.alloc, ' ');
            const pair = try std.fmt.allocPrint(ctx.alloc, "{s}={s}", .{ v.name, v.value });
            try out.appendSlice(ctx.alloc, try execQuote(ctx.alloc, pair));
        }
    }
    for (command.argv) |a| {
        if (out.items.len > 0) try out.append(ctx.alloc, ' ');
        try out.appendSlice(ctx.alloc, try execQuote(ctx.alloc, a));
    }
    return out.items;
}

pub fn build(ctx: *const Ctx, prefix_name: []const u8, command: *const commands.Command, name_opt: ?[]const u8, comment_opt: ?[]const u8, categories_opt: ?[]const u8) ![]const u8 {
    const icon = findIcon(ctx);
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.append(ctx.alloc, "[Desktop Entry]");
    try lines.append(ctx.alloc, "Type=Application");
    const name = name_opt orelse try std.fmt.allocPrint(ctx.alloc, "{s} ({s})", .{ command.label, prefix_name });
    const comment = comment_opt orelse command.detail;
    const categories = categories_opt orelse "Graphics;2DGraphics;RasterGraphics;VectorGraphics;";
    try lines.append(ctx.alloc, try std.fmt.allocPrint(ctx.alloc, "Name={s}", .{name}));
    try lines.append(ctx.alloc, try std.fmt.allocPrint(ctx.alloc, "Comment={s}", .{comment}));
    try lines.append(ctx.alloc, try std.fmt.allocPrint(ctx.alloc, "Exec={s}", .{try execLine(ctx, command)}));
    try lines.append(ctx.alloc, "Terminal=false");
    if (icon) |ic| try lines.append(ctx.alloc, try std.fmt.allocPrint(ctx.alloc, "Icon={s}", .{ic}));
    try lines.append(ctx.alloc, try std.fmt.allocPrint(ctx.alloc, "Categories={s}", .{categories}));
    try lines.append(ctx.alloc, "StartupNotify=true");
    try lines.append(ctx.alloc, try std.fmt.allocPrint(ctx.alloc, "{s}={s}", .{ MARKER, prefix_name }));
    try lines.append(ctx.alloc, try std.fmt.allocPrint(ctx.alloc, "{s}={s}", .{ COMMAND_MARKER, command.label }));
    var out: std.ArrayList(u8) = .empty;
    for (lines.items) |ln| {
        try out.appendSlice(ctx.alloc, ln);
        try out.append(ctx.alloc, '\n');
    }
    return out.items;
}

pub fn isOurs(ctx: *const Ctx, path: []const u8) bool {
    const text = ctx.readFileOrNull(path, 256 * 1024) orelse return false;
    return std.mem.indexOf(u8, text, MARKER) != null;
}

pub const WriteError = error{ ForeignEntry, OutOfMemory };
pub fn write(ctx: *const Ctx, prefix_name: []const u8, command: *const commands.Command, name_opt: ?[]const u8, comment_opt: ?[]const u8, categories_opt: ?[]const u8) ![]const u8 {
    const path = try entryPath(ctx, prefix_name, command.label);
    if (ctx.exists(path) and !isOurs(ctx, path)) return error.ForeignEntry;
    if (std.fs.path.dirname(path)) |dir| try ctx.makeDir(dir);
    const body = try build(ctx, prefix_name, command, name_opt, comment_opt, categories_opt);
    try ctx.writeFile(path, body, 0o755);
    refreshMenu(ctx);
    return path;
}

pub fn readName(ctx: *const Ctx, prefix_name: []const u8, command: *const commands.Command) ?[]const u8 {
    const path = entryPath(ctx, prefix_name, command.label) catch return null;
    const text = ctx.readFileOrNull(path, 256 * 1024) orelse return null;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |ln| {
        if (std.mem.startsWith(u8, ln, "Name=")) return ctx.alloc.dupe(u8, ln["Name=".len..]) catch null;
    }
    return null;
}

pub fn exists(ctx: *const Ctx, prefix_name: []const u8, command: *const commands.Command) bool {
    const path = entryPath(ctx, prefix_name, command.label) catch return false;
    return ctx.fileExists(path);
}

pub fn remove(ctx: *const Ctx, prefix_name: []const u8, command: *const commands.Command) !bool {
    const path = try entryPath(ctx, prefix_name, command.label);
    if (!ctx.fileExists(path)) return false;
    if (!isOurs(ctx, path)) return error.ForeignEntry;
    _ = ctx.removeFile(path);
    refreshMenu(ctx);
    return true;
}

pub fn ownerOf(ctx: *const Ctx, path: []const u8) ?[]const u8 {
    const text = ctx.readFileOrNull(path, 256 * 1024) orelse return null;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |ln| {
        const eq = std.mem.indexOfScalar(u8, ln, '=') orelse continue;
        const key = std.mem.trim(u8, ln[0..eq], " \t\r");
        if (std.mem.eql(u8, key, MARKER)) return std.mem.trim(u8, ln[eq + 1 ..], " \t\r");
    }
    return null;
}

/// Every entry this application wrote for ONE prefix, including the fixed
/// Default entries when they carry this prefix's marker. The whole marker
/// line is compared — substring matching confused "Test" with "Test 33".
pub fn entriesFor(ctx: *const Ctx, alloc: std.mem.Allocator, prefix_name: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const dir_path = try applicationsDir(ctx);
    if (!ctx.dirExists(dir_path)) return out.items;
    var dir = std.Io.Dir.cwd().openDir(ctx.io, dir_path, .{ .iterate = true }) catch return out.items;
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (it.next(ctx.io) catch null) |e| {
        if (e.kind != .file and e.kind != .sym_link) continue;
        const match = (std.mem.startsWith(u8, e.name, "affinity-manager-") and std.mem.endsWith(u8, e.name, ".desktop")) or
            std.mem.eql(u8, e.name, "Affinity.desktop") or std.mem.eql(u8, e.name, "affinity-url-handler.desktop");
        if (!match) continue;
        const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir_path, e.name });
        if (ownerOf(ctx, path)) |owner| {
            if (std.mem.eql(u8, owner, prefix_name)) try out.append(alloc, try alloc.dupe(u8, path));
        }
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return out.items;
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

/// Make the menu notice (KDE caches desktop files in ksycoca). Best-effort.
pub fn refreshMenu(ctx: *const Ctx) void {
    const apps_dir = applicationsDir(ctx) catch return;
    inline for (.{ "kbuildsycoca6", "kbuildsycoca5" }) |tool| {
        if (commands.which(ctx, ctx.alloc, tool) catch null) |p| {
            runQuiet(ctx, &.{p});
        }
    }
    if (commands.which(ctx, ctx.alloc, "update-desktop-database") catch null) |p| {
        runQuiet(ctx, &.{ p, apps_dir });
    }
}

const testing = std.testing;

test "exec quoting follows the desktop entry spec" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("/plain/path", try execQuote(a, "/plain/path"));
    try testing.expectEqualStrings("\"A=b c\"", try execQuote(a, "A=b c"));
    try testing.expectEqualStrings("\"d3d12=n,b;d3d12core=n,b\"", try execQuote(a, "d3d12=n,b;d3d12core=n,b"));
    try testing.expectEqualStrings("50%%", try execQuote(a, "50%"));
    try testing.expectEqualStrings("\"say \\\\\"hi\\\\\"\"", try execQuote(a, "say \"hi\""));
}

test "desktop entry write/read/remove and refuse foreign" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = "/tmp/aol-desktopentry-test";
    std.Io.Dir.cwd().deleteTree(testing.io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, dir ++ "/data/applications");
    defer std.Io.Dir.cwd().deleteTree(testing.io, dir) catch {};
    const env = [_][*:0]const u8{"XDG_DATA_HOME=/tmp/aol-desktopentry-test/data"};
    const ctx = Ctx{ .alloc = a, .io = testing.io, .home = dir, .environ = &env };
    const argv = try a.alloc([]const u8, 2);
    argv[0] = "/opt/wine bin/wine";
    argv[1] = "/prefix/Program Files/App.exe";
    const env_list = try a.alloc(commands.EnvVar, 1);
    env_list[0] = .{ .name = "WINEPREFIX", .value = "/prefix with space" };
    const cmd = commands.Command{ .group = "Affinity (test)", .label = "Affinity, with plugins", .detail = "detail", .argv = argv, .env = env_list };
    try testing.expect(!exists(&ctx, "Test Prefix", &cmd));
    const path = try write(&ctx, "Test Prefix", &cmd, "Custom Label", null, null);
    try testing.expect(ctx.fileExists(path));
    try testing.expect(exists(&ctx, "Test Prefix", &cmd));
    try testing.expectEqualStrings("Custom Label", readName(&ctx, "Test Prefix", &cmd).?);
    const list = try entriesFor(&ctx, a, "Test Prefix");
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expectEqualStrings(path, list[0]);
    const line = try execLine(&ctx, &cmd);
    try testing.expect(std.mem.indexOf(u8, line, "\"WINEPREFIX=/prefix with space\"") != null);
    try testing.expect(std.mem.indexOf(u8, line, "\"/opt/wine bin/wine\"") != null);
    try testing.expect(std.mem.startsWith(u8, line, "env "));
    // refuse to overwrite somebody else's entry
    const foreign = "/tmp/aol-desktopentry-test/data/applications/affinity-manager-test-prefix-affinity-with-plugins.desktop";
    _ = foreign;
    _ = try remove(&ctx, "Test Prefix", &cmd);
    try testing.expect(!exists(&ctx, "Test Prefix", &cmd));

    const foreign_path = try entryPath(&ctx, "Other", cmd.label);
    try ctx.writeFile(foreign_path, "[Desktop Entry]\nName=Somebody else's\n", null);
    try testing.expectError(error.ForeignEntry, write(&ctx, "Other", &cmd, null, null, null));
    try testing.expect(std.mem.indexOf(u8, ctx.readFileOrNull(foreign_path, 1024).?, "Somebody else") != null);
}
