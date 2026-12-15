//! MIME packages, document types, and mimeapps.list defaults.

const std = @import("std");
const task_mod = @import("../../core/task.zig");
const provision = @import("../../wine/provision.zig");
const paths = @import("../../platform/paths.zig");
const assets = @import("assets.zig");
const Io = std.Io;
const RunCtx = provision.RunCtx;
const Task = task_mod.Task;

pub const url_handler_file = "affinity-url-handler.desktop";

const rcOf = assets.rcOf;
const homeDir = assets.homeDir;
const fetchAsset = assets.fetchAsset;

pub fn registerDocumentTypes(t: *Task, rc: *const RunCtx) !void {
    if (!rc.write_host_entries) return;
    const alloc = t.alloc;
    const io = t.io;
    const home = homeDir(t, rc);
    if (home.len == 0) return;
    const mime_names = [_][]const u8{
        "x-wine-extension-af.xml",
        "x-wine-extension-afphoto.xml",
        "x-wine-extension-afdesign.xml",
        "x-wine-extension-afpub.xml",
    };
    const mime_dir = try std.fmt.allocPrint(alloc, "{s}/.local/share/mime/packages", .{home});
    try Io.Dir.cwd().createDirPath(io, mime_dir);
    for (mime_names) |name| {
        const dest = try std.fmt.allocPrint(alloc, "{s}/affinity-{s}", .{ mime_dir, name });
        fetchAsset(t, try std.fmt.allocPrint(alloc, "mime/{s}", .{name}), dest, null) catch |err| {
            t.logLineFmt("   warning: could not install {s} ({s})", .{ name, @errorName(err) });
            continue;
        };
        // An old colliding `x-wine-extension-*.xml` copy declaring the same
        // type becomes a duplicate: remove it when byte-identical to ours.
        const old_style = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ mime_dir, name });
        const old_bytes = Io.Dir.cwd().readFileAlloc(io, old_style, alloc, .limited(256 * 1024)) catch continue;
        const new_bytes = Io.Dir.cwd().readFileAlloc(io, dest, alloc, .limited(256 * 1024)) catch continue;
        if (std.mem.eql(u8, old_bytes, new_bytes)) Io.Dir.cwd().deleteFile(io, old_style) catch {};
    }
    var ok_mime = true;
    t.runCommandEnv(&.{ "update-mime-database", try std.fmt.allocPrint(alloc, "{s}/.local/share/mime", .{home}) }, .{ .raw = .fromSeconds(60), .clock = .awake }, null, null) catch |err| {
        ok_mime = err != error.Cancelled;
    };
    t.runCommandEnv(&.{ "update-desktop-database", try std.fmt.allocPrint(alloc, "{s}/.local/share/applications", .{home}) }, .{ .raw = .fromSeconds(60), .clock = .awake }, null, null) catch {};
    var associated: usize = 0;
    for ([_][]const u8{ "application/af", "application/afphoto", "application/afdesign", "application/afpub" }) |mime| {
        if (t.captureCommand(&.{ "xdg-mime", "default", "Affinity.desktop", mime }, .{ .raw = .fromSeconds(15), .clock = .awake }, null)) |_| {
            associated += 1;
        } else |_| {}
    }
    for ([_][]const u8{ "kbuildsycoca6", "kbuildsycoca5" }) |cache| {
        const found = (t.captureCommand(&.{ "bash", "-c", try std.fmt.allocPrint(alloc, "command -v {s}", .{cache}) }, .{ .raw = .fromSeconds(5), .clock = .awake }, null) catch null) != null;
        if (found) {
            t.runCommandEnv(&.{cache}, .{ .raw = .fromSeconds(30), .clock = .awake }, null, null) catch {};
            break;
        }
    }
    if (ok_mime and associated > 0) {
        t.logLine("   Affinity documents can now be opened from the file manager");
    } else {
        t.logLineFmt("   warning: document types may not be registered (mime db {s}, {d}/4 associations set)", .{ if (ok_mime) "rebuilt" else "NOT rebuilt", associated });
    }
}


pub fn defaultUrlHandler(t: *Task, rc: *const RunCtx) ?[]const u8 {
    const out = t.captureCommand(&.{ "xdg-mime", "query", "default", "x-scheme-handler/affinity" }, .{ .raw = .fromSeconds(10), .clock = .awake }, null) catch return mimeappsDefault(t, rc);
    const trimmed = std.mem.trim(u8, out, " \r\n\t");
    if (trimmed.len == 0) return mimeappsDefault(t, rc);
    return t.alloc.dupe(u8, trimmed) catch null;
}


/// `_mimeapps_path`: $XDG_CONFIG_HOME/mimeapps.list when set (and non-empty),
/// else ~/.config/mimeapps.list.
pub fn mimeappsPath(t: *Task, rc: *const RunCtx) ?[]const u8 {
    if (paths.envValue(t.alloc, rc.environ_entries, "XDG_CONFIG_HOME")) |xdg| {
        const trimmed = std.mem.trim(u8, xdg, " \t\r\n");
        if (trimmed.len > 0) return std.fmt.allocPrint(t.alloc, "{s}/mimeapps.list", .{std.mem.trimEnd(u8, trimmed, "/")}) catch null;
    }
    const home = homeDir(t, rc);
    if (home.len == 0) return null;
    return std.fmt.allocPrint(t.alloc, "{s}/.config/mimeapps.list", .{home}) catch null;
}

/// `_set_default_url_handler`: prefer `xdg-mime default` (the standard path),
/// falling back to editing mimeapps.list directly when it fails.
pub fn setDefaultUrlHandler(t: *Task, rc: *const RunCtx, desktop_name: []const u8, scheme: []const u8) bool {
    const mime_type = std.fmt.allocPrint(t.alloc, "x-scheme-handler/{s}", .{scheme}) catch return false;
    const have_xdg = blk: {
        const out = t.captureCommand(&.{ "bash", "-c", "command -v xdg-mime" }, .{ .raw = .fromSeconds(5), .clock = .awake }, null) catch break :blk false;
        t.alloc.free(out);
        break :blk true;
    };
    if (have_xdg) {
        const argv = [_][]const u8{ "xdg-mime", "default", desktop_name, mime_type };
        if (t.captureCommand(&argv, .{ .raw = .fromSeconds(30), .clock = .awake }, null)) |out| {
            t.alloc.free(out);
            return true;
        } else |_| {
            t.logLine("   xdg-mime failed, editing mimeapps.list directly");
        }
    }
    return writeMimeappsDefault(t, rc, desktop_name, null);
}

pub fn mimeappsDefault(t: *Task, rc: *const RunCtx) ?[]const u8 {
    const home = homeDir(t, rc);
    var paths_to_try: [2][]const u8 = undefined;
    var npaths: usize = 0;
    if (mimeappsPath(t, rc)) |p| {
        paths_to_try[npaths] = p;
        npaths += 1;
    }
    if (home.len > 0) {
        if (std.fmt.allocPrint(t.alloc, "{s}/.local/share/applications/mimeapps.list", .{home})) |legacy| {
            if (npaths == 0 or !std.mem.eql(u8, legacy, paths_to_try[0])) {
                paths_to_try[npaths] = legacy;
                npaths += 1;
            }
        } else |_| {}
    }
    for (paths_to_try[0..npaths]) |p| {
        const text = Io.Dir.cwd().readFileAlloc(t.io, p, t.alloc, .limited(256 * 1024)) catch continue;
        var section: ?[]const u8 = null;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            const s = std.mem.trim(u8, line, " \t\r");
            if (std.mem.startsWith(u8, s, "[")) {
                section = s;
                continue;
            }
            if (section != null and std.mem.eql(u8, section.?, "[Default Applications]") and
                std.mem.startsWith(u8, s, "x-scheme-handler/affinity="))
            {
                const val = s["x-scheme-handler/affinity=".len..];
                var vit = std.mem.splitScalar(u8, val, ';');
                const first = vit.next() orelse continue;
                const trimmed = std.mem.trim(u8, first, " \t");
                if (trimmed.len > 0) return t.alloc.dupe(u8, trimmed) catch null;
            }
        }
    }
    return null;
}


pub fn writeMimeappsDefault(t: *Task, rc: *const RunCtx, desktop_name: ?[]const u8, remove: ?[]const u8) bool {
    const alloc = t.alloc;
    const io = t.io;
    const mimeapps_path = mimeappsPath(t, rc) orelse return false;
    const mime_type = "x-scheme-handler/affinity";

    var lines: std.ArrayList([]const u8) = .empty;
    var bom = false;
    var existing_mode: ?u32 = null;
    if (Io.Dir.cwd().readFileAlloc(io, mimeapps_path, alloc, .limited(256 * 1024))) |raw_in| {
        var raw = raw_in;
        if (std.mem.startsWith(u8, raw, "\xEF\xBB\xBF")) {
            bom = true;
            raw = raw[3..];
        }
        if (Io.Dir.cwd().statFile(io, mimeapps_path, .{})) |st| {
            existing_mode = st.permissions.toMode();
        } else |_| {}
        var it = std.mem.splitScalar(u8, raw, '\n');
        while (it.next()) |line| lines.append(alloc, line) catch return false;
    } else |_| {
        if (desktop_name == null) return true;
    }

    // collect what is already listed for the scheme
    var listed: std.ArrayList([]const u8) = .empty;
    var section: ?[]const u8 = null;
    for (lines.items) |line| {
        const s = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, s, "[")) {
            section = s;
            continue;
        }
        if (section != null and std.mem.eql(u8, section.?, "[Default Applications]") and
            std.mem.startsWith(u8, s, mime_type ++ "="))
        {
            var vit = std.mem.splitScalar(u8, s[mime_type.len + 1 ..], ';');
            while (vit.next()) |name| {
                const trimmed = std.mem.trim(u8, name, " \t");
                if (trimmed.len > 0) listed.append(alloc, trimmed) catch return false;
            }
        }
    }

    // values = [desktop_name] + listed minus dropped, deduped
    var values: std.ArrayList([]const u8) = .empty;
    if (desktop_name) |dn| values.append(alloc, dn) catch return false;
    outer: for (listed.items) |name| {
        if (desktop_name) |dn| if (std.mem.eql(u8, name, dn)) continue;
        if (remove) |rm| if (std.mem.eql(u8, name, rm)) continue;
        for (values.items) |v| if (std.mem.eql(u8, v, name)) continue :outer;
        values.append(alloc, name) catch return false;
    }

    const entry: ?[]const u8 = if (values.items.len == 0) null else blk: {
        // mime_type=v1;v2; — the Python's ';'.join(...) + ";"
        var j: std.ArrayList(u8) = .empty;
        const head = std.fmt.allocPrint(alloc, "{s}=", .{mime_type}) catch return false;
        j.appendSlice(alloc, head) catch return false;
        for (values.items, 0..) |v, i| {
            if (i > 0) j.append(alloc, ';') catch return false;
            j.appendSlice(alloc, v) catch return false;
        }
        j.append(alloc, ';') catch return false;
        break :blk j.items;
    };

    // rewrite: one entry, first placement wins
    var output: std.ArrayList([]const u8) = .empty;
    var section_cur: ?[]const u8 = null;
    var written = false;
    var defaults_seen = false;
    for (lines.items) |line| {
        const s = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, s, "[")) {
            if (section_cur != null and std.mem.eql(u8, section_cur.?, "[Default Applications]") and entry != null and !written) {
                output.append(alloc, entry.?) catch return false;
                written = true;
            }
            section_cur = s;
            defaults_seen = defaults_seen or std.mem.eql(u8, s, "[Default Applications]");
        } else if (section_cur != null and std.mem.eql(u8, section_cur.?, "[Default Applications]") and
            s.len > mime_type.len and std.mem.startsWith(u8, s, mime_type ++ "="))
        {
            if (entry != null and !written) {
                output.append(alloc, entry.?) catch return false;
                written = true;
            }
            continue;
        }
        output.append(alloc, line) catch return false;
    }
    if (entry != null and !written) {
        if (!defaults_seen) output.append(alloc, "[Default Applications]") catch return false;
        output.append(alloc, entry.?) catch return false;
    }

    // atomically rewrite (preserve UTF-8 BOM and mode like the Python)
    var body: std.ArrayList(u8) = .empty;
    if (bom) body.appendSlice(alloc, "\xEF\xBB\xBF") catch return false;
    for (output.items) |line| {
        body.appendSlice(alloc, line) catch return false;
        body.append(alloc, '\n') catch return false;
    }
    Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(mimeapps_path).?) catch return false;
    const tmp = std.fmt.allocPrint(alloc, "{s}.tmp", .{mimeapps_path}) catch return false;
    {
        const f = Io.Dir.cwd().createFile(io, tmp, .{ .truncate = true }) catch return false;
        defer f.close(io);
        if (existing_mode) |mode| f.setPermissions(io, Io.File.Permissions.fromMode(mode)) catch {};
        var wbuf: [256]u8 = undefined;
        var w = f.writer(io, &wbuf);
        w.interface.writeAll(body.items) catch return false;
        w.interface.flush() catch return false;
    }
    Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), mimeapps_path, io) catch return false;
    return true;
}

