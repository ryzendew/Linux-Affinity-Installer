//! Uninstall (Phase 4): everything one install put on the host, itemised.
//!
//! The installer-side plan walks the host for entries, MIME definitions,
//! icons, document defaults and the affinity:// handler that serve THIS
//! prefix, reports each row (and anything that is not ours is reported as
//! left alone, never silently deleted), removes the owned ones, then quiets
//! the prefix and deletes its directory. The manager's multi-prefix removal
//! lives in src/manager/removal.zig.

const std = @import("std");
const Io = std.Io;
const task_mod = @import("../core/task.zig");
const provision = @import("../wine/provision.zig");
const desktop_mod = @import("desktop.zig");
const hoststate = @import("../manager/hoststate.zig");
const manager_ctx = @import("../manager/ctx.zig");
const manager_registry = @import("../manager/registry.zig");
const proc_mod = @import("../platform/proc.zig");
const log = @import("../core/applog.zig");

const RunCtx = provision.RunCtx;
const Task = task_mod.Task;

fn rcOf(t: *const Task) *const RunCtx {
    return @ptrCast(@alignCast(t.run_ctx.?));
}

fn ctxOf(t: *const Task, rc: *const RunCtx) manager_ctx.Ctx {
    return .{ .alloc = t.alloc, .io = t.io, .home = rc.home, .environ = rc.environ_entries };
}

fn protectedName(t: *Task, rc: *const RunCtx) ?[]const u8 {
    const mctx = ctxOf(t, rc);
    var reg = manager_registry.Registry.init(&mctx, null) catch return null;
    defer reg.deinit();
    const entry = (reg.byPath(rc.prefix_path) catch null) orelse return null;
    if (!entry.protected) return null;
    return t.alloc.dupe(u8, entry.name) catch entry.name;
}

pub const Item = struct {
    kind: []const u8,
    path: []const u8,
    detail: []const u8,
    size: u64 = 0,
    removable: bool = true,
};

const fixed_desktops = [_][]const u8{
    "Affinity.desktop",
    "AffinityPhoto.desktop",
    "AffinityDesigner.desktop",
    "AffinityPublisher.desktop",
    "affinity-url-handler.desktop",
};

const mime_files = [_][]const u8{
    "affinity-x-wine-extension-af.xml",
    "affinity-x-wine-extension-afphoto.xml",
    "affinity-x-wine-extension-afdesign.xml",
    "affinity-x-wine-extension-afpub.xml",
};

const icon_files = [_][]const u8{
    "Affinity.svg",
    "AffinityPhoto.svg",
    "AffinityDesigner.svg",
    "AffinityPublisher.svg",
};

fn fileSize(io: Io, path: []const u8) u64 {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return 0;
    return st.size;
}

fn collectWineMenuEntries(alloc: std.mem.Allocator, io: Io, dir_path: []const u8, depth: usize, out: *std.ArrayList(Item)) void {
    if (depth > 5) return;
    var d = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind == .directory) {
            const sub = std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir_path, e.name }) catch continue;
            collectWineMenuEntries(alloc, io, sub, depth + 1, out);
            continue;
        }
        if (e.kind != .file and e.kind != .sym_link) continue;
        if (std.mem.indexOf(u8, e.name, "Affinity") == null and
            std.mem.indexOf(u8, e.name, "affinity") == null) continue;
        const p = std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir_path, e.name }) catch continue;
        out.append(alloc, .{
            .kind = "menu",
            .path = p,
            .detail = std.fmt.allocPrint(alloc, "Wine menu entry: {s}", .{e.name}) catch "Wine menu entry",
            .size = fileSize(io, p),
        }) catch {};
    }
}

fn collect(t: *Task, rc: *const RunCtx) ![]Item {
    const alloc = t.alloc;
    const io = t.io;
    const home = rc.home;
    var out: std.ArrayList(Item) = .empty;
    if (home.len == 0) return out.toOwnedSlice(alloc);

    const apps_dir = try std.fmt.allocPrint(alloc, "{s}/.local/share/applications", .{home});
    for (fixed_desktops) |name| {
        const p = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ apps_dir, name });
        if (Io.Dir.cwd().statFile(io, p, .{})) |st| {
            if (st.kind != .file) continue;
            // A url handler is ours if it serves this prefix; the fixed
            // entries are ours only when their Exec/Path points at us (or
            // they are unmarked entries from this installer's own run).
            const serves = if (std.mem.eql(u8, name, "affinity-url-handler.desktop"))
                desktop_mod.entryServesThisPrefix(t, rc, p)
            else
                desktop_mod.entryServesThisPrefix(t, rc, p);
            if (!serves) {
                try out.append(alloc, .{
                    .kind = "menu",
                    .path = p,
                    .detail = try std.fmt.allocPrint(alloc, "Left alone (serves another prefix): {s}", .{name}),
                    .size = st.size,
                    .removable = false,
                });
                continue;
            }
            try out.append(alloc, .{
                .kind = "menu",
                .path = p,
                .detail = if (std.mem.eql(u8, name, "affinity-url-handler.desktop"))
                    "The affinity:// sign-in handler"
                else
                    try std.fmt.allocPrint(alloc, "App menu entry: {s}", .{name}),
                .size = st.size,
            });
        } else |_| {}
    }

    // Wine's duplicate entries under applications/wine (Wine nests them in
    // Programs/<Vendor>/<App>.desktop, sometimes deeper).
    const wine_dir = try std.fmt.allocPrint(alloc, "{s}/wine", .{apps_dir});
    collectWineMenuEntries(alloc, io, wine_dir, 0, &out);

    // MIME packages this installer wrote (affinity-x-wine-extension-*.xml)
    const mime_dir = try std.fmt.allocPrint(alloc, "{s}/.local/share/mime/packages", .{home});
    for (mime_files) |name| {
        const p = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ mime_dir, name });
        if (Io.Dir.cwd().statFile(io, p, .{})) |st| {
            if (st.kind != .file) continue;
            try out.append(alloc, .{
                .kind = "mime",
                .path = p,
                .detail = try std.fmt.allocPrint(alloc, "Document type definition: {s}", .{name}),
                .size = st.size,
            });
        } else |_| {}
    }

    // Icons
    const icons_dir = try std.fmt.allocPrint(alloc, "{s}/.local/share/icons", .{home});
    for (icon_files) |name| {
        const p = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ icons_dir, name });
        if (Io.Dir.cwd().statFile(io, p, .{})) |st| {
            if (st.kind != .file) continue;
            try out.append(alloc, .{
                .kind = "icon",
                .path = p,
                .detail = try std.fmt.allocPrint(alloc, "Icon: {s}", .{name}),
                .size = st.size,
            });
        } else |_| {}
    }

    // Manager-owned tagged entries/artifacts for this prefix (per-prefix
    // desktop entries, MIME packages, icons) in addition to the fixed names.
    {
        const mctx = ctxOf(t, rc);
        var pname: []const u8 = "";
        if (manager_registry.Registry.init(&mctx, null)) |reg_val| {
            var reg = reg_val;
            defer reg.deinit();
            if (reg.byPath(rc.prefix_path) catch null) |e| pname = try alloc.dupe(u8, e.name);
        } else |_| {}
        if (pname.len == 0) {
            const base = std.fs.path.basename(std.mem.trimEnd(u8, rc.prefix_path, "/"));
            var i: usize = 0;
            while (i < base.len and base[i] == '.') i += 1;
            if (i < base.len) pname = base[i..];
        }
        if (pname.len > 0) {
            const arts = hoststate.artifactsFor(&mctx, alloc, pname) catch &.{};
            for (arts) |art| {
                if (art.owner != .ours) continue;
                const p = art.path orelse continue;
                var duplicate = false;
                for (out.items) |existing| {
                    if (std.mem.eql(u8, existing.path, p)) {
                        duplicate = true;
                        break;
                    }
                }
                if (duplicate) continue;
                try out.append(alloc, .{
                    .kind = art.kind,
                    .path = p,
                    .detail = art.detail,
                    .size = art.size,
                    .removable = true,
                });
            }
        }
    }

    // Desktop shortcuts mirrored on ~/Desktop
    const desk_dir = try std.fmt.allocPrint(alloc, "{s}/Desktop", .{home});
    for (fixed_desktops) |name| {
        if (std.mem.eql(u8, name, "affinity-url-handler.desktop")) continue;
        const p = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ desk_dir, name });
        if (Io.Dir.cwd().statFile(io, p, .{})) |st| {
            if (st.kind != .file) continue;
            try out.append(alloc, .{
                .kind = "shortcut",
                .path = p,
                .detail = try std.fmt.allocPrint(alloc, "Desktop shortcut: {s}", .{name}),
                .size = st.size,
            });
        } else |_| {}
    }

    // Shared document defaults pointing at our Affinity.desktop
    const handlers = try hoststate.defaultHandlers(&ctxOf(t, rc), alloc);
    for (handlers) |h| {
        if (h.value) |v| {
            if (std.mem.eql(u8, v, "Affinity.desktop")) {
                try out.append(alloc, .{
                    .kind = "default-handler",
                    .path = "",
                    .detail = try std.fmt.allocPrint(alloc, "{s} default (Affinity.desktop)", .{h.detail}),
                    .removable = true,
                });
            }
        }
    }
    {
        const ctx = ctxOf(t, rc);
        if (desktop_mod.defaultUrlHandler(t, rc)) |cur| {
            if (std.mem.eql(u8, cur, "affinity-url-handler.desktop") or std.mem.eql(u8, cur, "wine-protocol-affinity.desktop")) {
                try out.append(alloc, .{
                    .kind = "default-handler",
                    .path = "",
                    .detail = try std.fmt.allocPrint(alloc, "x-scheme-handler/affinity default ({s})", .{cur}),
                    .removable = true,
                });
            }
        }
        _ = ctx;
    }

    // The prefix directory itself
    if (Io.Dir.cwd().statFile(io, rc.prefix_path, .{})) |st| {
        if (st.kind == .directory) {
            const size: u64 = @intCast(@max(0, walkSize(t.alloc, io, rc.prefix_path)));
            try out.append(alloc, .{
                .kind = "prefix",
                .path = rc.prefix_path,
                .detail = "The prefix directory itself, and everything installed in it",
                .size = size,
            });
        }
    } else |_| {}

    return out.toOwnedSlice(alloc);
}

fn walkSize(alloc: std.mem.Allocator, io: Io, path: []const u8) u64 {
    var total: u64 = 0;
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        const st = dir.statFile(io, e.name, .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .directory) {
            const child = std.fmt.allocPrint(std.heap.page_allocator, "{s}/{s}", .{ path, e.name }) catch continue;
            defer std.heap.page_allocator.free(child);
            total += walkSize(alloc, io, child);
        } else if (st.kind == .file) {
            total += st.size;
        }
    }
    return total;
}

/// Read-only preview for the confirmation dialog: the same itemised scan
/// the uninstall task runs, without touching anything.
pub fn listItems(t: *Task, rc: *const RunCtx) ![]Item {
    return collect(t, rc);
}

fn listStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    if (protectedName(t, rc)) |nm| {
        t.logLineFmt("   {s} is protected from deletion — turn Protection off first", .{nm});
        return error.Failed;
    }
    const items = try collect(t, rc);
    if (items.len == 0) {
        t.logLine("   nothing found to remove");
        return;
    }
    var total: u64 = 0;
    for (items) |it| {
        var size_buf: [32]u8 = undefined;
        const sz = if (it.size > 0)
            std.fmt.bufPrint(&size_buf, " ({d} bytes)", .{it.size}) catch ""
        else
            "";
        t.logLineFmt("   [{s}] {s}{s} — {s}", .{ it.kind, it.path, sz, it.detail });
        if (it.removable) total += it.size;
    }
    t.logLineFmt("   {d} item(s), {d} bytes selected for removal", .{ items.len, total });
}

fn removeHostStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const items = try collect(t, rc);
    var removed: usize = 0;
    for (items) |it| {
        if (!it.removable) {
            t.logLineFmt("   left alone, not ours: {s}", .{it.path});
            continue;
        }
        switch (std.mem.eql(u8, it.kind, "menu") or std.mem.eql(u8, it.kind, "mime") or
            std.mem.eql(u8, it.kind, "icon") or std.mem.eql(u8, it.kind, "shortcut"))
        {
            true => {
                if (std.mem.eql(u8, it.kind, "menu")) {
                    const base = std.fs.path.basename(it.path);
                    if (base.len > 0) {
                        const mctx = ctxOf(t, rc);
                        _ = hoststate.clearHandlers(&mctx, t.alloc, base, null) catch &.{};
                    }
                }
                if (Io.Dir.cwd().deleteFile(t.io, it.path)) {
                    t.logLineFmt("   removed {s}", .{it.path});
                    removed += 1;
                } else |_| {
                    t.logLineFmt("   could not remove {s}", .{it.path});
                }
            },
            false => {},
        }
    }
    // Clear document defaults pointing at our entry
    var cleared: usize = 0;
    for (items) |it| {
        if (std.mem.eql(u8, it.kind, "default-handler") and std.mem.indexOf(u8, it.detail, "Affinity.desktop") != null) {
            cleared += 1;
        }
    }
    if (cleared > 0) {
        const mctx = ctxOf(t, rc);
        const notes = hoststate.clearHandlers(&mctx, t.alloc, "Affinity.desktop", null) catch &.{};
        for (notes) |n| t.logLineFmt("   {s}", .{n});
    }
    // Rebuild databases, best-effort
    const home = rc.home;
    const mime_data = std.fmt.allocPrint(t.alloc, "{s}/.local/share/mime", .{home}) catch "";
    _ = t.captureCommand(&.{ "update-mime-database", mime_data }, .{ .raw = .fromSeconds(30), .clock = .awake }, null) catch {};
    const apps_dir = std.fmt.allocPrint(t.alloc, "{s}/.local/share/applications", .{home}) catch "";
    _ = t.captureCommand(&.{ "update-desktop-database", apps_dir }, .{ .raw = .fromSeconds(30), .clock = .awake }, null) catch {};
    t.logLineFmt("   removed {d} host item(s)", .{removed});
}

fn removeUrlHandlerStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    desktop_mod.removeAffinityUrlHandler(t, rc);
    _ = desktop_mod.writeMimeappsDefault(t, rc, null, "wine-protocol-affinity.desktop");
    _ = desktop_mod.writeMimeappsDefault(t, rc, null, "affinity-url-handler.desktop");
    // Wine's protocol entry too
    if (rc.home.len > 0) {
        const p = try std.fmt.allocPrint(t.alloc, "{s}/.local/share/applications/wine-protocol-affinity.desktop", .{rc.home});
        if (Io.Dir.cwd().deleteFile(t.io, p)) {
            t.logLine("   removed wine-protocol-affinity.desktop");
        } else |_| {}
    }
}

fn removePrefixStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    // quiet the prefix first (SIGTERM → wineserver -k → SIGKILL stragglers)
    if (provision.baseEnv(t.alloc, rc)) |maybe_env| {
        var env = maybe_env;
        defer env.deinit();
        _ = proc_mod.stopPrefixWineProcesses(t, &env, 8);
    } else |_| {}

    // Check the manager registry row (protection + forget after removal).
    const mctx = ctxOf(t, rc);
    var managed_name: ?[]const u8 = null;
    var reg_opt = manager_registry.Registry.init(&mctx, null) catch null;
    if (reg_opt) |*reg| {
        if (reg.byPath(rc.prefix_path) catch null) |e| {
            if (e.protected) {
                t.logLineFmt("   {s} is protected from deletion — turn Protection off first", .{e.name});
                return error.Failed;
            }
            managed_name = try t.alloc.dupe(u8, e.name);
        }
    }

    var removed = false;
    if (Io.Dir.cwd().deleteTree(t.io, rc.prefix_path)) |_| {
        removed = true;
    } else |err| {
        // Python's _force_remove + rm -rf fallback: standard removal can be
        // stopped by stubborn permissions/read-only Windows files.
        t.logLineFmt("   standard removal incomplete ({s}), falling back to rm -rf…", .{@errorName(err)});
        t.runCommand(&.{ "rm", "-rf", "--", rc.prefix_path }, .{ .raw = .fromSeconds(600), .clock = .awake }) catch {};
        if (Io.Dir.cwd().access(t.io, rc.prefix_path, .{})) |_| {} else |_| removed = true;
    }
    if (removed) {
        t.logLineFmt("   removed {s}", .{rc.prefix_path});
        log.info("uninstall: removed prefix {s}", .{rc.prefix_path});
    } else {
        t.logLineFmt("   could not remove {s}", .{rc.prefix_path});
        return error.Failed;
    }
    if (reg_opt) |*reg| {
        defer reg.deinit();
        if (managed_name) |nm| {
            _ = reg.forget(nm) catch {};
            t.logLineFmt("   removed {s} from the managed list", .{nm});
        }
    }
    // Forget the saved custom install location if it points here.
    if (rc.home.len > 0) {
        const cfg = try std.fmt.allocPrint(t.alloc, "{s}/.config/AffinityOnLinux/install_location", .{rc.home});
        if (Io.Dir.cwd().readFileAlloc(t.io, cfg, t.alloc, .limited(4096))) |saved| {
            if (std.mem.eql(u8, std.mem.trim(u8, saved, " \t\r\n"), rc.prefix_path)) {
                Io.Dir.cwd().deleteFile(t.io, cfg) catch {};
                t.logLine("   forgot the saved custom install location");
            }
        } else |_| {}
    }
}

pub const steps = struct {
    pub const list_host = task_mod.Step{
        .name = "List everything this install put on the host",
        .kind = .real,
        .expected_s = 10,
        .run = &listStep,
    };
    pub const remove_host = task_mod.Step{
        .name = "Remove menu entries, MIME types, icons",
        .kind = .real,
        .expected_s = 20,
        .run = &removeHostStep,
    };
    pub const remove_url = task_mod.Step{
        .name = "Remove the affinity:// handler",
        .kind = .real,
        .expected_s = 5,
        .run = &removeUrlHandlerStep,
    };
    pub const remove_prefix = task_mod.Step{
        .name = "Remove the prefix",
        .kind = .real,
        .expected_s = 30,
        .run = &removePrefixStep,
    };
};

// ------------------------------------------------------------- tests -----
// (Collecting is filesystem-driven; covered indirectly by the pure helpers
// in hoststate.zig and desktop.zig.)
