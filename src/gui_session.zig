const std = @import("std");
const Clock = std.Io.Clock;
const paths_mod = @import("platform/paths.zig");
const app_mod = @import("ui/app.zig");
const x11 = @import("ui/x11sw.zig");
const wlsw = @import("ui/wlsw.zig");
const manager_ctx = @import("manager/ctx.zig");
const manager_registry = @import("manager/registry.zig");
const manager_singleinstance = @import("manager/singleinstance.zig");
const manager_coldstart = @import("manager/coldstart.zig");
const cli = @import("cli.zig");
const proc_mod = @import("platform/proc.zig");
const app_version = @import("version.zig");
const homeOf = cli.homeOf;

pub fn cmdGui(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, bench: bool, shot: ?[]const u8, run_action: ?[]const u8) !void {
    // Wayland first: a native xdg_toplevel means compositor window
    // shortcuts (Hyprland's Super+Q) close the app natively. X11 is the
    // fallback for X-only sessions.
    if (wlsw.Window.init(io)) |wl_win| {
        defer wl_win.deinit();
        return guiSession(alloc, io, environ, bench, shot, run_action, wl_win);
    } else |_| {}
    var x_win = x11.Window.init(io) catch |e| {
        std.debug.print("gui: {s} (is there a Wayland or X display?)\n", .{@errorName(e)});
        std.process.exit(1);
    };
    defer x_win.deinit();
    return guiSession(alloc, io, environ, bench, shot, run_action, &x_win);
}

pub fn guiSession(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, bench: bool, shot: ?[]const u8, run_action: ?[]const u8, win: anytype) !void {

    // strings the app keeps for its lifetime (home, install dir) live here;
    // declared before the app so it is freed after app.deinit
    var gui_arena = std.heap.ArenaAllocator.init(alloc);
    defer gui_arena.deinit();
    const ga = gui_arena.allocator();

    const app = try app_mod.App.init(alloc, io);
    defer app.deinit();
    app.home = homeOf(ga, environ);
    app.environ = environ;
    app.install_dir = paths_mod.installDirIo(ga, io, environ.block.view().slice, app.home orelse "") catch try std.fmt.allocPrint(ga, "{s}/.AffinityLinux", .{app.home orelse "~"});

    if (bench) {
        try app.doctor();
        return runBench(alloc, io, win, app);
    }
    if (shot != null) {
        try app.doctor();
        return runShot(io, win, app, if (shot.?.len > 0) shot.? else null, run_action);
    }

    // Python main(): clear stalled Wine helpers in the target prefix before
    // the window opens (scoped by WINEPREFIX; leaves a live Affinity alone).
    if (proc_mod.killStalledWineProcesses(alloc, io, app.install_dir)) |lines| {
        for (lines) |ln| app.logLine(ln);
    } else |_| {}

    // One manager at a time, and recover interrupted operations before
    // showing the list.
    const mctx = manager_ctx.Ctx{
        .alloc = ga,
        .io = io,
        .home = app.home orelse "",
        .environ = environ.block.view().slice,
    };
    if (manager_registry.managerDir(&mctx)) |md| {
        std.Io.Dir.cwd().createDirPath(io, md) catch {};
    } else |_| {}
    if (manager_singleinstance.check(&mctx, app_version.string)) |c| {
        if (!c.mayStart()) {
            app.logLine(c.detail);
            std.debug.print("{s}\n", .{c.detail});
            return;
        }
        if (std.mem.eql(u8, c.action, manager_singleinstance.WARN)) app.logLine(c.detail);
    } else |_| {}
    var lock_acquired = false;
    if (manager_singleinstance.acquire(&mctx, app_version.string)) |_| {
        lock_acquired = true;
    } else |_| {}
    defer if (lock_acquired) manager_singleinstance.release(&mctx);

    var reg_opt = manager_registry.Registry.init(&mctx, null) catch null;
    if (reg_opt) |*reg| {
        defer reg.deinit();
        if (reg.recover()) |changed| {
            for (changed) |e| {
                var buf: [280]u8 = undefined;
                if (std.fmt.bufPrint(&buf, "{s}: {s} was interrupted — marked unfinished", .{ e.name, e.operation orelse "operation" })) |m| {
                    app.logLine(m);
                } else |_| {}
            }
        } else |_| {}
        if (manager_coldstart.look(&mctx, reg, true)) |sit| {
            if (std.mem.eql(u8, sit.state, manager_coldstart.ADOPTABLE) and sit.installs.len > 0) {
                app.offerFirstRunList(sit.installs);
            } else if (std.mem.eql(u8, sit.state, manager_coldstart.FRESH)) {
                manager_coldstart.markAsked(&mctx);
            }
        } else |_| {}
    }
    try app.doctor();
    _ = app.maybeShowOmarchyWarning();

    var dirty = true;
    var last_tick = std.Io.Timestamp.now(io, .awake);
    var last_mouse_x = win.input.mouse_x;
    var last_mouse_y = win.input.mouse_y;
    // Python schedules the donation popup 700 ms after the window is built.
    // Wait for any startup modal (e.g. the Omarchy warning) to close first so
    // we never replace it.
    const donate_delay_ns: i64 = 700 * std.time.ns_per_ms;
    const donate_start_ns: i64 = @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
    var donation_attempted = false;
    while (!win.input.closed and !app.quit) {
        if (!donation_attempted) {
            const now_ns: i64 = @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
            if (now_ns - donate_start_ns >= donate_delay_ns and app.dlg_form == null and !app.prompt_active) {
                app.openForm("Donate");
                donation_attempted = true;
                dirty = true;
            }
        }
        // event-driven: block until X has something (or a tick while animating)
        if (!dirty and !win.input.mouse_down) {
            var timeout: i32 = if (app.caretBlinkActive()) 16 else if (app.needsTicks()) 60 else -1;
            if (!donation_attempted) {
                const now_ns: i64 = @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
                const remaining_ns = donate_delay_ns - (now_ns - donate_start_ns);
                if (remaining_ns > 0) {
                    const remaining_ms: i32 = @intCast(@max(@as(i64, 1), @divTrunc(remaining_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms)));
                    if (timeout < 0 or remaining_ms < timeout) timeout = remaining_ms;
                }
            }
            var fds = [_]std.posix.pollfd{.{ .fd = win.fd(), .events = std.posix.POLL.IN, .revents = 0 }};
            _ = std.posix.poll(&fds, timeout) catch 0;
            if (app.needsTicks()) {
                const now0 = std.Io.Timestamp.now(io, .awake);
                const dt = last_tick.durationTo(now0);
                last_tick = now0;
                const was_running = app.run_active;
                const was_caret = app.caret_blink_on;
                app.tick(@as(f32, @floatFromInt(dt.nanoseconds)) / std.time.ns_per_s);
                if (was_running or was_caret != app.caret_blink_on) dirty = true;
            }
        }
        win.pump();
        const mouse_moved = win.input.mouse_x != last_mouse_x or win.input.mouse_y != last_mouse_y;
        if (mouse_moved) {
            last_mouse_x = win.input.mouse_x;
            last_mouse_y = win.input.mouse_y;
        }
        if (win.input.key_quit) {
            // Super+Q (global grab) or Ctrl+Q — close the app cleanly; ask
            // first if an operation is still running.
            win.input.key_quit = false;
            if (app.run_active and app.dlg_form == null) {
                if (app.findForm("Exit")) |f| app.openDialog("Exit", f);
                dirty = true;
            } else {
                app.quit = true;
                break;
            }
        }
        const changed = app.processInput(&win.input);
        const omarchy_shown = app.maybeShowOmarchyWarning();
        win.consumeKeys();
        switch (app.window_cmd) {
            .none => {},
            .minimize => {
                win.minimize();
                app.window_cmd = .none;
            },
            .toggle_maximize => {
                win.toggleMaximize();
                app.window_cmd = .none;
            },
            .close => {
                app.window_cmd = .none;
                app.quit = true;
            },
        }
        if (changed or omarchy_shown or mouse_moved) dirty = true;
        // continuous drag while a button is held
        if (win.input.mouse_down) dirty = true;

        const iw: usize = @intFromFloat(win.width);
        const ih: usize = @intFromFloat(win.height);
        if (win.input.resized or app.surf_w != iw or app.surf_h != ih)
            try app.ensureSurface(iw, ih, win.surfaceBuf(), win.bytesPerLine());

        if (dirty) {
            dirty = false;
            const t0 = std.Io.Timestamp.now(io, .awake);
            app.render(win.width, win.height, &win.input);
            app.flush();
            win.presentRaw(app.pixels());
            app.frame_stats.cpu_ns = @intCast(t0.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds);
        }
    }
}

pub fn runBench(alloc: std.mem.Allocator, io: std.Io, win: anytype, app: *app_mod.App) !void {
    _ = alloc;
    win.pump();
    try app.ensureSurface(@intFromFloat(win.width), @intFromFloat(win.height), null, 0);
    const N: u32 = 600;
    var cpu_total: u64 = 0;
    var cpu_max: u64 = 0;
    var xbuf_opt = win.surfaceBuf();
    var xstride = win.bytesPerLine();
    var i: u32 = 0;
    while (i < N) : (i += 1) {
        win.pump();
        if (win.input.resized or app.surf_w != @as(usize, @intFromFloat(win.width)) or app.surf_h != @as(usize, @intFromFloat(win.height))) {
            try app.ensureSurface(@intFromFloat(win.width), @intFromFloat(win.height), null, 0);
            xbuf_opt = win.surfaceBuf();
            xstride = win.bytesPerLine();
        }
        _ = app.processInput(&win.input);
        const t0 = std.Io.Timestamp.now(io, .awake);
        app.render(win.width, win.height, &win.input);
        app.flush();
        // copy paint -> XImage (same work the live path skips via zero-copy)
        if (xbuf_opt) |xbuf| {
            if (xbuf.len == app.pixels().len and xstride == app.stride) {
                @memcpy(xbuf, app.pixels());
            }
        }
        const cpu: u64 = @intCast(t0.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds);
        win.presentRaw(app.pixels());
        cpu_total += cpu;
        if (cpu > cpu_max) cpu_max = cpu;
    }
    const f: f64 = @floatFromInt(N);
    var buf: [256]u8 = undefined;
    const out = try std.fmt.bufPrint(&buf,
        \\bench: {d} frames
        \\cpu raster+present: avg {d:.3} ms  max {d:.3} ms
        \\
    , .{ N, @as(f64, @floatFromInt(cpu_total)) / f / 1e6, @as(f64, @floatFromInt(cpu_max)) / 1e6 });
    try std.Io.File.stdout().writeStreamingAll(io, out);
}

pub fn runShot(io: std.Io, win: anytype, app: *app_mod.App, page: ?[]const u8, run_action: ?[]const u8) !void {
    if (page) |pg| {
        const names = app_mod.PAGE_NAMES;
        for (names, 0..) |n, idx2| {
            if (std.ascii.eqlIgnoreCase(pg, n)) app.page = @enumFromInt(@as(u4, @intCast(idx2)));
        }
        if (std.mem.eql(u8, pg, "dialog")) app.openForm("One-Click Install");
        if (std.mem.eql(u8, pg, "uninstall")) app.openForm("Uninstall");
        if (std.mem.eql(u8, pg, "donate")) app.openForm("Donate");
        if (std.mem.eql(u8, pg, "newinstall")) app.openForm("New Install");
        if (std.mem.eql(u8, pg, "switch")) app.openForm("Switch Wine Version");
        if (std.mem.eql(u8, pg, "renderer")) app.openForm("Set Windows 11 + Renderer");
        if (std.mem.eql(u8, pg, "uninstalled")) app.openUninstallCompleteDialog();
        if (std.mem.eql(u8, pg, "omarchy")) app.openOmarchyWarning();
        if (std.mem.eql(u8, pg, "pastelink")) {
            app.openForm("Paste Link");
            const sample = "https://login.canva.com/return?state=test&url=affinity%3A%2F%2Fsign-in%3Fcode%3Dvery-long-test-code";
            const n = @min(sample.len, app.dlg_texts[0].len);
            @memcpy(app.dlg_texts[0][0..n], sample[0..n]);
            app.dlg_text_lens[0] = n;
        }
    }
    // optionally start a real engine task and tick the UI into mid-run state
    if (run_action) |act| {
        app.runNamed(act);
        var i: u32 = 0;
        while (i < 10 and app.run_active) : (i += 1) {
            Clock.Duration.sleep(.{ .raw = .fromMilliseconds(120), .clock = .awake }, io) catch break;
            app.tick(0.12);
        }
    }
    const iw: usize = @intFromFloat(win.width);
    const ih: usize = @intFromFloat(win.height);
    try app.ensureSurface(iw, ih, null, 0);
    const input = x11.Input{};
    app.render(win.width, win.height, &input);
    app.flush();
    try writePng("/tmp/aol_shot.png", app.pixels(), app.surf_w, app.surf_h, app.stride);
    var ob: [96]u8 = undefined;
    const msg = std.fmt.bufPrint(&ob, "saved /tmp/aol_shot.png ({d}x{d})\n", .{ app.surf_w, app.surf_h }) catch "";
    try std.Io.File.stdout().writeStreamingAll(io, msg);
}

pub fn writePng(path: []const u8, src: []const u8, width: usize, height: usize, stride: usize) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.heap.smp_allocator);
    const aw = std.heap.smp_allocator;

    try out.appendSlice(aw, &.{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A });
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], @intCast(width), .big);
    std.mem.writeInt(u32, ihdr[4..8], @intCast(height), .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 2; // truecolor RGB (writePng emits 3 bytes/px)
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try chunk(&out, aw, "IHDR", &ihdr);

    // raw scanlines (filter 0) — convert the window buffer (already RGBA? convert from BGRX if needed)
    const raw = try aw.alloc(u8, height * (width * 3 + 1));
    defer aw.free(raw);
    for (0..height) |yy| {
        raw[yy * (width * 3 + 1)] = 0;
        const srow = src[yy * stride ..][0 .. width * 4];
        for (0..width) |xx| {
            // cairo ARGB32 = BGRA bytes on little-endian
            const b = srow[xx * 4];
            const g = srow[xx * 4 + 1];
            const r = srow[xx * 4 + 2];
            raw[yy * (width * 3 + 1) + 1 + xx * 3 + 0] = r;
            raw[yy * (width * 3 + 1) + 1 + xx * 3 + 1] = g;
            raw[yy * (width * 3 + 1) + 1 + xx * 3 + 2] = b;
        }
    }
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(aw);
    try idat.appendSlice(aw, &.{ 0x78, 0x01 });
    var pos: usize = 0;
    while (pos < raw.len) {
        const n = @min(65535, raw.len - pos);
        const last: u8 = if (pos + n >= raw.len) 1 else 0;
        try idat.append(aw, last);
        try idat.append(aw, @intCast(n & 0xFF));
        try idat.append(aw, @intCast((n >> 8) & 0xFF));
        try idat.append(aw, @intCast(~n & 0xFF));
        try idat.append(aw, @intCast((~n >> 8) & 0xFF));
        try idat.appendSlice(aw, raw[pos .. pos + n]);
        pos += n;
    }
    var a1: u32 = 1;
    var a2: u32 = 0;
    for (raw) |b| {
        a1 = (a1 + b) % 65521;
        a2 = (a2 + a1) % 65521;
    }
    const adler = (a2 << 16) | a1;
    try idat.append(aw, @intCast((adler >> 24) & 0xFF));
    try idat.append(aw, @intCast((adler >> 16) & 0xFF));
    try idat.append(aw, @intCast((adler >> 8) & 0xFF));
    try idat.append(aw, @intCast(adler & 0xFF));
    try chunk(&out, aw, "IDAT", idat.items);
    try chunk(&out, aw, "IEND", &.{});

    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const fio = threaded.io();
    var f = try std.Io.Dir.cwd().createFile(fio, path, .{});
    defer f.close(fio);
    try f.writeStreamingAll(fio, out.items);
}

pub fn chunk(w: *std.ArrayList(u8), aw: std.mem.Allocator, kind: *const [4]u8, data: []const u8) !void {
    var hdr: [8]u8 = undefined;
    std.mem.writeInt(u32, hdr[0..4], @intCast(data.len), .big);
    @memcpy(hdr[4..8], kind);
    try w.appendSlice(aw, &hdr);
    try w.appendSlice(aw, data);
    var combined: std.ArrayList(u8) = .empty;
    defer combined.deinit(aw);
    try combined.appendSlice(aw, kind);
    try combined.appendSlice(aw, data);
    try w.appendSlice(aw, &std.mem.toBytes(std.mem.nativeTo(u32, std.hash.Crc32.hash(combined.items), .big)));
}

