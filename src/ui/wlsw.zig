//! Native Wayland backend — the primary display path. X11 (x11sw) stays as
//! the fallback for X-only sessions.
//!
//! wl_compositor + xdg-shell toplevel + wl_shm software buffers, pointer
//! and keyboard (xkbcommon) events. Because the surface is a native
//! xdg_toplevel, the compositor's window shortcuts work natively: on
//! Hyprland, Super+Q (killactive) closes this app via `xdg_toplevel.close`.

const std = @import("std");
pub const c = @import("wlc");
pub const Input = @import("x11sw.zig").Input;

// raw fd helpers — std.posix lost these to the new Io layer in 0.18
extern "c" fn close(fd: c_int) c_int;
extern "c" fn ftruncate(fd: c_int, len: i64) c_int;
extern "c" fn lseek(fd: c_int, off: i64, whence: c_int) i64;
extern "c" fn pipe(fds: *[2]c_int) c_int;

const XK_q: u32 = 0x0071;
const XK_v: u32 = 0x0076;
const XK_V: u32 = 0x0056;
const XK_Escape: u32 = 0xff1b;
const XK_BackSpace: u32 = 0xff08;
const XK_Return: u32 = 0xff0d;
const XK_KP_Enter: u32 = 0xff8d;
const XK_Insert: u32 = 0xff63;

fn monotonicMs() i64 {
    var ts: std.posix.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

const ShmBuf = struct {
    buf: ?*c.wl_buffer = null,
    released: bool = true,
    data: ?[]u8 = null,
    offset: usize = 0, // into the pool mapping
};

const OfferInfo = struct {
    window: *Window,
    offer: ?*c.wl_data_offer = null,
    has_utf8: bool = false,
    has_text: bool = false,
    is_selection: bool = false,
};

pub const Window = struct {
    display: ?*c.wl_display = null,
    registry: ?*c.wl_registry = null,
    compositor: ?*c.wl_compositor = null,
    shm: ?*c.wl_shm = null,
    seat: ?*c.wl_seat = null,
    data_device_manager: ?*c.wl_data_device_manager = null,
    data_device: ?*c.wl_data_device = null,
    clipboard_offer: ?*c.wl_data_offer = null,
    clipboard_info: ?*OfferInfo = null,
    offers: [16]?*OfferInfo = @splat(null),
    wm_base: ?*c.xdg_wm_base = null,
    surface: ?*c.wl_surface = null,
    xdg_surface: ?*c.xdg_surface = null,
    toplevel: ?*c.xdg_toplevel = null,
    pointer: ?*c.wl_pointer = null,
    keyboard: ?*c.wl_keyboard = null,
    pool: ?*c.wl_shm_pool = null,
    shm_fd: std.posix.fd_t = -1,
    pool_map: ?[]u8 = null,
    pool_size: usize = 0,
    bufs: [2]ShmBuf = .{ .{}, .{} },
    back: usize = 0, // buffer the app draws into next
    width: f32 = 1280,
    height: f32 = 800,
    stride: usize = 0,
    input: Input = .{},
    // keyboard state
    xkb_ctx: ?*c.struct_xkb_context = null,
    xkb_keymap: ?*c.struct_xkb_keymap = null,
    xkb_state: ?*c.struct_xkb_state = null,
    super_held: bool = false,
    ctrl_held: bool = false,
    shift_held: bool = false,
    // Client-side key repeat (Wayland compositors do not send repeated
    // key events; they advertise rate in keys/sec and delay in ms).
    repeat_rate: i32 = 25,
    repeat_delay_ms: i32 = 600,
    repeat_key: ?u32 = null,
    repeat_next_ms: i64 = 0,
    frames: u64 = 0,
    // pending xdg configure
    ack_serial: u32 = 0,
    pending_w: u32 = 0,
    pending_h: u32 = 0,
    configured: bool = false,
    // client-side decoration state: the UI's 48px header is the titlebar
    pointer_pressed: bool = false,
    pointer_press_serial: u32 = 0,
    drag_moving: bool = false,
    resizing: bool = false,
    suppress_click: bool = false,
    last_click_time: u32 = 0,
    last_click_x: f32 = 0,
    last_click_y: f32 = 0,
    last_click_valid: bool = false,
    maximized: bool = false,
    fullscreen: bool = false,
    restore_w: f32 = 1280,
    restore_h: f32 = 800,
    configure_bounds_w: i32 = 0,
    configure_bounds_h: i32 = 0,
    alloc: std.mem.Allocator,

    /// The Window must live on the heap: event listeners are registered
    /// against this instance and libwayland hands them the pointer on every
    /// dispatch, so a returned-by-value copy would dangle them.
    pub fn init(io: std.Io) !*Window {
        _ = io;
        const display = c.wl_display_connect(null) orelse return error.NoWaylandDisplay;
        const self = try std.heap.page_allocator.create(Window);
        errdefer std.heap.page_allocator.destroy(self);
        self.* = Window{ .display = display, .alloc = std.heap.page_allocator };

        self.registry = c.wl_display_get_registry(display);
        _ = c.wl_registry_add_listener(self.registry, &registry_listener, @ptrCast(self));
        // globals arrive here
        if (c.wl_display_roundtrip(display) < 0) return error.WaylandRoundtrip;
        if (self.compositor == null or self.shm == null or self.wm_base == null)
            return error.WaylandMissingGlobals;
        self.ensureDataDevice();

        self.xkb_ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS);

        // surface + roles
        self.surface = c.wl_compositor_create_surface(self.compositor);
        self.xdg_surface = c.xdg_wm_base_get_xdg_surface(self.wm_base, self.surface);
        _ = c.xdg_surface_add_listener(self.xdg_surface, &xdg_surface_listener, @ptrCast(self));
        self.toplevel = c.xdg_surface_get_toplevel(self.xdg_surface);
        _ = c.xdg_toplevel_add_listener(self.toplevel, &xdg_toplevel_listener, @ptrCast(self));
        c.xdg_toplevel_set_title(self.toplevel, "Affinity on Linux");
        c.xdg_toplevel_set_app_id(self.toplevel, "aol");
        // Keep the responsive layout usable: below this the rail + footer
        // controls would collide.
        c.xdg_toplevel_set_min_size(self.toplevel, 860, 560);

        // Initial commit requests the first xdg_surface.configure; the
        // configure listener acks it with the compositor's serial (acking 0
        // here instead was the "wrong configure serial" protocol error).
        c.wl_surface_commit(self.surface);
        if (c.wl_display_roundtrip(display) < 0) return error.WaylandRoundtrip;
        if (!self.configured) {
            // A roundtrip normally delivers the configure; give the
            // compositor one more dispatch if it was queued behind another event.
            if (c.wl_display_roundtrip(display) < 0) return error.WaylandRoundtrip;
        }

        try self.allocBuffers(@intFromFloat(self.width), @intFromFloat(self.height));
        // map the window
        c.wl_surface_attach(self.surface, self.bufs[self.back].buf, 0, 0);
        c.wl_surface_damage(self.surface, 0, 0, 1, 1);
        c.wl_surface_commit(self.surface);
        _ = c.wl_display_flush(display);
        // the first back buffer is now pending — flip
        self.back = (self.back + 1) % 2;

        return self;
    }

    pub fn deinit(self: *Window) void {
        self.dropOffers();
        self.dropBuffers();
        if (self.xkb_state) |s| c.xkb_state_unref(s);
        if (self.xkb_keymap) |k| c.xkb_keymap_unref(k);
        if (self.xkb_ctx) |ctx| c.xkb_context_unref(ctx);
        if (self.toplevel) |t| c.xdg_toplevel_destroy(t);
        if (self.xdg_surface) |x| c.xdg_surface_destroy(x);
        if (self.surface) |s| c.wl_surface_destroy(s);
        // NOTE: no roundtrip here — dispatching after proxy destruction would
        // run event handlers against freed objects (seen as a segfault on
        // exit); wl_display_disconnect tears everything down safely
        if (self.display) |d| _ = c.wl_display_disconnect(d);
        std.heap.page_allocator.destroy(self);
    }

    /// File descriptor of the wl_display connection — poll it for event-driven wakeups.
    pub fn fd(self: *Window) i32 {
        return @intCast(c.wl_display_get_fd(self.display));
    }

    // ------------------------------------------------- clipboard paste ---

    fn dropOffers(self: *Window) void {
        for (&self.offers) |*slot| {
            if (slot.*) |info| {
                if (info.offer) |offer| c.wl_data_offer_destroy(offer);
                self.alloc.destroy(info);
                slot.* = null;
            }
        }
        self.clipboard_offer = null;
        self.clipboard_info = null;
    }

    fn ensureDataDevice(self: *Window) void {
        if (self.data_device != null) return;
        if (self.data_device_manager == null or self.seat == null) return;
        self.data_device = @ptrCast(@alignCast(c.wl_data_device_manager_get_data_device(self.data_device_manager, self.seat)));
        if (self.data_device != null) {
            _ = c.wl_data_device_add_listener(self.data_device, &data_device_listener, self);
        }
    }

    fn readClipboardNow(self: *Window) void {
        const offer = self.clipboard_offer orelse return;
        const info = self.clipboard_info;
        const mime: [*:0]const u8 = if (info != null and info.?.has_utf8)
            "text/plain;charset=utf-8"
        else if (info != null and info.?.has_text)
            "text/plain"
        else
            "text/plain;charset=utf-8";
        var fds: [2]c_int = undefined;
        if (pipe(&fds) != 0) return;
        const fd_read = fds[0];
        const fd_write = fds[1];
        c.wl_data_offer_receive(offer, mime, fd_write);
        _ = c.wl_display_flush(self.display);
        _ = close(fd_write);
        var buf: [4096]u8 = undefined;
        var total: usize = 0;
        while (total < self.input.text_buf.len) {
            var pfd = [_]std.posix.pollfd{.{ .fd = fd_read, .events = std.posix.POLL.IN, .revents = 0 }};
            const pr = std.posix.poll(&pfd, 400) catch break;
            if (pr <= 0) break;
            const n = std.posix.read(fd_read, buf[0..]) catch break;
            if (n <= 0) break;
            self.input.pushText(buf[0..n]);
            total += n;
        }
        _ = close(fd_read);
    }

    fn dataOfferMime(data: ?*anyopaque, offer: ?*c.wl_data_offer, mime_type: [*c]const u8) callconv(.c) void {
        const info: *OfferInfo = @ptrCast(@alignCast(data.?));
        if (offer != info.offer or mime_type == null) return;
        const mime = std.mem.span(mime_type);
        if (std.ascii.eqlIgnoreCase(mime, "text/plain;charset=utf-8") or
            std.ascii.eqlIgnoreCase(mime, "UTF8_STRING") or
            std.ascii.eqlIgnoreCase(mime, "text/plain;charset=UTF-8"))
        {
            info.has_utf8 = true;
        }
        if (std.mem.startsWith(u8, mime, "text/plain") or
            std.ascii.eqlIgnoreCase(mime, "UTF8_STRING") or
            std.ascii.eqlIgnoreCase(mime, "STRING"))
        {
            info.has_text = true;
        }
    }

    fn dataOfferNoopU32(_: ?*anyopaque, _: ?*c.wl_data_offer, _: u32) callconv(.c) void {}

    fn dataDeviceDataOffer(data: ?*anyopaque, _: ?*c.wl_data_device, id: ?*c.wl_data_offer) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        const offer = id orelse return;
        var slot: ?*?*OfferInfo = null;
        for (&self.offers) |*candidate| {
            if (candidate.* == null) {
                slot = candidate;
                break;
            }
        }
        const target = slot orelse {
            c.wl_data_offer_destroy(offer);
            return;
        };
        const info = self.alloc.create(OfferInfo) catch {
            c.wl_data_offer_destroy(offer);
            return;
        };
        info.* = .{ .window = self, .offer = offer };
        _ = c.wl_data_offer_add_listener(offer, &data_offer_listener, info);
        target.* = info;
    }

    fn dataDeviceSelection(data: ?*anyopaque, _: ?*c.wl_data_device, id: ?*c.wl_data_offer) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        const offer = id orelse {
            self.dropOffers();
            return;
        };
        var matched: ?*OfferInfo = null;
        for (self.offers) |maybe| {
            if (maybe) |info| {
                if (info.offer == offer) {
                    matched = info;
                    break;
                }
            }
        }
        if (matched == null) {
            // Defensive: a selection event normally follows data_offer, but
            // create the info here if it did not.
            var target: ?*?*OfferInfo = null;
            for (&self.offers) |*slot| {
                if (slot.* == null) {
                    target = slot;
                    break;
                }
            }
            const slot = target orelse {
                c.wl_data_offer_destroy(offer);
                return;
            };
            const info = self.alloc.create(OfferInfo) catch {
                c.wl_data_offer_destroy(offer);
                return;
            };
            info.* = .{ .window = self, .offer = offer, .has_utf8 = true, .has_text = true };
            _ = c.wl_data_offer_add_listener(offer, &data_offer_listener, info);
            slot.* = info;
            matched = info;
        }
        // destroy every other offer (old selection and ignored DnD offers)
        for (&self.offers) |*slot| {
            if (slot.*) |info| {
                if (info != matched.?) {
                    if (info.offer) |other| c.wl_data_offer_destroy(other);
                    self.alloc.destroy(info);
                    slot.* = null;
                }
            }
        }
        matched.?.is_selection = true;
        self.clipboard_offer = offer;
        self.clipboard_info = matched;
    }

    fn dataDeviceNoopEnter(_: ?*anyopaque, _: ?*c.wl_data_device, _: u32, _: ?*c.wl_surface, _: c.wl_fixed_t, _: c.wl_fixed_t, _: ?*c.wl_data_offer) callconv(.c) void {}
    fn dataDeviceNoopLeave(_: ?*anyopaque, _: ?*c.wl_data_device) callconv(.c) void {}
    fn dataDeviceNoopMotion(_: ?*anyopaque, _: ?*c.wl_data_device, _: u32, _: c.wl_fixed_t, _: c.wl_fixed_t) callconv(.c) void {}
    fn dataDeviceNoopDrop(_: ?*anyopaque, _: ?*c.wl_data_device) callconv(.c) void {}

    pub fn consumeKeys(self: *Window) void {
        self.input.key_escape = false;
        self.input.key_quit = false;
        self.input.key_backspace = false;
        self.input.key_enter = false;
        self.input.text_len = 0;
    }

    fn dropBuffers(self: *Window) void {
        for (&self.bufs) |*b| {
            if (b.buf) |bb| c.wl_buffer_destroy(bb);
            b.buf = null;
            b.data = null;
        }
        if (self.pool) |p| c.wl_shm_pool_destroy(p);
        self.pool = null;
        if (self.pool_map) |m| _ = std.posix.munmap(@alignCast(m[0 .. self.pool_size]));
        self.pool_map = null;
        if (self.shm_fd >= 0) {
            _ = close(@intCast(self.shm_fd));
        }
        self.shm_fd = -1;
    }

    fn allocBuffers(self: *Window, width: u32, height: u32) !void {
        self.dropBuffers();
        const stride: usize = @as(usize, width) * 4;
        const size: usize = stride * @as(usize, height);
        if (size == 0) return error.BadSize;
        const total = size * 2;
        const mem_fd = try std.posix.memfd_create("aol-shm", 0);
        errdefer _ = close(@intCast(mem_fd));
        if (ftruncate(@intCast(mem_fd), @intCast(total)) != 0) return error.ShmTruncate;
        const map = try std.posix.mmap(null, total, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, mem_fd, 0);
        self.pool = c.wl_shm_create_pool(self.shm, mem_fd, @intCast(total));
        self.shm_fd = mem_fd;
        self.pool_map = map[0..total];
        self.pool_size = total;
        self.stride = stride;
        inline for (0..2) |i| {
            self.bufs[i].offset = size * i;
            self.bufs[i].buf = c.wl_shm_pool_create_buffer(
                self.pool,
                @intCast(self.bufs[i].offset),
                @intCast(width),
                @intCast(height),
                @intCast(stride),
                c.WL_SHM_FORMAT_ARGB8888,
            );
            _ = c.wl_buffer_add_listener(self.bufs[i].buf, &buffer_listener, @ptrCast(self));
            self.bufs[i].released = true;
            const start = self.bufs[i].offset;
            self.bufs[i].data = self.pool_map.?[start .. start + size];
        }
    }

    /// null: the app renders into its own cairo buffer and presentRaw
    /// copies it into a released shm buffer. Sharing shm memory directly
    /// with cairo would alias the buffer being scanned out.
    pub fn surfaceBuf(self: *Window) ?[]u8 {
        _ = self;
        return null;
    }

    pub fn bytesPerLine(self: *Window) usize {
        return self.stride;
    }

    /// Present: copy the app's frame into a free shm buffer, then
    /// attach + damage + commit.
    pub fn presentRaw(self: *Window, src: []const u8) void {
        const size = self.stride * @as(usize, @intFromFloat(self.height));
        // prefer the designated back buffer; fall back to the other if the
        // compositor has not released ours yet
        var idx = self.back;
        if (!self.bufs[idx].released) idx = (idx + 1) % 2;
        const dst = self.bufs[idx].data orelse return;
        const n = @min(src.len, dst.len);
        @memcpy(dst[0..n], src[0..n]);
        c.wl_surface_attach(self.surface, self.bufs[idx].buf, 0, 0);
        c.wl_surface_damage(self.surface, 0, 0, @intFromFloat(self.width), @intFromFloat(self.height));
        c.wl_surface_commit(self.surface);
        self.frames += 1;
        self.bufs[idx].released = false;
        self.back = (self.back + 1) % 2;
        _ = c.wl_display_flush(self.display);
        _ = size;
    }

    /// Drain queued Wayland events without blocking.
    pub fn pump(self: *Window) void {
        // Per-frame input flags, exactly like the X11 pump: callbacks below
        // repopulate them for this frame, and processInput consumes them once.
        self.input.clicked = false;
        self.input.resized = false;
        self.input.wheel = 0;
        const d = self.display;
        while (true) {
            while (c.wl_display_dispatch_pending(d) > 0) {}
            if (c.wl_display_prepare_read(d) != 0) continue; // events queued meanwhile
            // gate the read on a zero-timeout poll so it never blocks
            var fds = [_]std.posix.pollfd{.{ .fd = self.fd(), .events = std.posix.POLL.IN, .revents = 0 }};
            const n = std.posix.poll(&fds, 0) catch 0;
            if (n == 0 or (fds[0].revents & std.posix.POLL.IN) == 0) {
                c.wl_display_cancel_read(d);
                break;
            }
            if (c.wl_display_read_events(d) < 0) {
                c.wl_display_cancel_read(d);
                break;
            }
        }
        // apply a pending configure resize (already acked)
        if (self.pending_w != 0 or self.pending_h != 0) {
            const w: u32 = if (self.pending_w != 0) self.pending_w else @intFromFloat(self.width);
            const h: u32 = if (self.pending_h != 0) self.pending_h else @intFromFloat(self.height);
            self.pending_w = 0;
            self.pending_h = 0;
            const cur_w: u32 = @intFromFloat(self.width);
            const cur_h: u32 = @intFromFloat(self.height);
            if (w != cur_w or h != cur_h) {
                self.allocBuffers(w, h) catch {};
                self.width = @floatFromInt(w);
                self.height = @floatFromInt(h);
                self.input.resized = true;
            }
            // Remember the normal (non-maximized) size so unmaximizing can
            // restore it if the compositor lets the client pick.
            if (!self.maximized and !self.fullscreen and w > 0 and h > 0) {
                self.restore_w = @floatFromInt(w);
                self.restore_h = @floatFromInt(h);
            }
        }
        self.repeatTick();
    }

    // --------------------------------------------------- listeners ------

    fn registryGlobal(data: ?*anyopaque, reg: ?*c.wl_registry, name: u32, iface: [*c]const u8, version: u32) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        const iname = std.mem.span(iface);
        if (std.mem.eql(u8, iname, "wl_compositor")) {
            self.compositor = @ptrCast(@alignCast(c.wl_registry_bind(reg, name, &c.wl_compositor_interface, @min(version, 5))));
        } else if (std.mem.eql(u8, iname, "wl_shm")) {
            self.shm = @ptrCast(@alignCast(c.wl_registry_bind(reg, name, &c.wl_shm_interface, @min(version, 1))));
        } else if (std.mem.eql(u8, iname, "xdg_wm_base")) {
            self.wm_base = @ptrCast(@alignCast(c.wl_registry_bind(reg, name, &c.xdg_wm_base_interface, @min(version, 5))));
            _ = c.xdg_wm_base_add_listener(self.wm_base, &wm_base_listener, self);
        } else if (std.mem.eql(u8, iname, "wl_seat")) {
            self.seat = @ptrCast(@alignCast(c.wl_registry_bind(reg, name, &c.wl_seat_interface, @min(version, 7))));
            _ = c.wl_seat_add_listener(self.seat, &seat_listener, self);
        } else if (std.mem.eql(u8, iname, "wl_data_device_manager")) {
            self.data_device_manager = @ptrCast(@alignCast(c.wl_registry_bind(reg, name, &c.wl_data_device_manager_interface, @min(version, 3))));
        }
    }

    fn registryRemove(_: ?*anyopaque, _: ?*c.wl_registry, _: u32) callconv(.c) void {}

    fn wmBasePing(data: ?*anyopaque, base: ?*c.xdg_wm_base, serial: u32) callconv(.c) void {
        _ = data;
        c.xdg_wm_base_pong(base, serial);
    }

    fn xdgSurfaceConfigure(data: ?*anyopaque, _: ?*c.xdg_surface, serial: u32) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        c.xdg_surface_ack_configure(self.xdg_surface, serial);
        self.configured = true;
        // size 0 means "you pick" — the toplevel configure carries the real
        // state; resize lands via the toplevel listener below
    }

    /// Header yellow traffic light: ask the compositor to minimize us.
    pub fn minimize(self: *Window) void {
        if (self.toplevel) |t| c.xdg_toplevel_set_minimized(t);
        _ = c.wl_display_flush(self.display);
    }

    /// Header green traffic light (and header double-click).
    pub fn toggleMaximize(self: *Window) void {
        if (self.toplevel == null) return;
        if (self.maximized or self.fullscreen) {
            if (self.fullscreen) c.xdg_toplevel_unset_fullscreen(self.toplevel);
            if (self.maximized) c.xdg_toplevel_unset_maximized(self.toplevel);
        } else {
            self.restore_w = self.width;
            self.restore_h = self.height;
            c.xdg_toplevel_set_maximized(self.toplevel);
        }
        _ = c.wl_display_flush(self.display);
    }

    fn toplevelConfigure(data: ?*anyopaque, _: ?*c.xdg_toplevel, width: i32, height: i32, states: [*c]c.wl_array) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        if (states != null) {
            const raw_size: usize = states[0].size;
            const n = raw_size / @sizeOf(u32);
            if (@intFromPtr(states[0].data) != 0 and n > 0) {
                const vals: [*]const u32 = @ptrCast(@alignCast(states[0].data));
                var max = false;
                var fs = false;
                for (0..n) |i| {
                    switch (vals[i]) {
                        1 => max = true, // XDG_TOPLEVEL_STATE_MAXIMIZED
                        2 => fs = true, // XDG_TOPLEVEL_STATE_FULLSCREEN
                        else => {},
                    }
                }
                self.maximized = max;
                self.fullscreen = fs;
            }
        }
        if (width > 0 and height > 0) {
            self.pending_w = @intCast(width);
            self.pending_h = @intCast(height);
        } else if ((self.maximized or self.fullscreen) and self.configure_bounds_w > 0 and self.configure_bounds_h > 0) {
            self.pending_w = @intCast(self.configure_bounds_w);
            self.pending_h = @intCast(self.configure_bounds_h);
        } else if (!self.maximized and !self.fullscreen and self.restore_w >= 320 and self.restore_h >= 240) {
            // Compositor lets the client choose (0x0): restore the pre-max size.
            self.pending_w = @intFromFloat(self.restore_w);
            self.pending_h = @intFromFloat(self.restore_h);
        }
    }

    fn toplevelClose(data: ?*anyopaque, _: ?*c.xdg_toplevel) callconv(.c) void {
        // the compositor's window shortcut (e.g. Hyprland Super+Q) lands here
        const self: *Window = @ptrCast(@alignCast(data.?));
        self.input.closed = true;
    }

    fn seatCaps(data: ?*anyopaque, seat: ?*c.wl_seat, caps: u32) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        self.ensureDataDevice();
        if (caps & c.WL_SEAT_CAPABILITY_POINTER != 0 and self.pointer == null) {
            self.pointer = c.wl_seat_get_pointer(seat);
            _ = c.wl_pointer_add_listener(self.pointer, &pointer_listener, self);
        }
        if (caps & c.WL_SEAT_CAPABILITY_KEYBOARD != 0 and self.keyboard == null) {
            self.keyboard = c.wl_seat_get_keyboard(seat);
            _ = c.wl_keyboard_add_listener(self.keyboard, &keyboard_listener, self);
        }
    }

    fn seatName(_: ?*anyopaque, _: ?*c.wl_seat, _: [*c]const u8) callconv(.c) void {}

    fn bufferRelease(data: ?*anyopaque, buf: ?*c.wl_buffer) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        for (&self.bufs) |*b| {
            if (b.buf == buf) b.released = true;
        }
    }

    fn fixedToXY(fx: i32, fy: i32, into: *Input) void {
        into.mouse_x = @floatCast(@as(f64, @floatFromInt(fx)) / 256.0);
        into.mouse_y = @floatCast(@as(f64, @floatFromInt(fy)) / 256.0);
    }

    fn pointerEnter(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: ?*c.wl_surface, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        fixedToXY(sx, sy, &self.input);
    }

    fn pointerLeave(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: ?*c.wl_surface) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        // hover states reset on the next render pass; an in-flight titlebar
        // drag also ends if the pointer leaves the surface
        self.pointer_pressed = false;
        self.drag_moving = false;
        self.resizing = false;
        self.suppress_click = false;
        self.last_click_valid = false;
        self.input.mouse_down = false;
        self.input.mouse_x = -1;
        self.input.mouse_y = -1;
    }

    const resize_margin: f64 = 8.0;
    const header_h: f64 = 48.0;

    /// Which xdg_toplevel_resize_edge (bitmask) the pointer is over, or 0.
    fn resizeEdgeAt(self: *const Window, x: f64, y: f64) u32 {
        if (self.maximized or self.fullscreen) return 0;
        const w: f64 = self.width;
        const h: f64 = self.height;
        var edge: u32 = 0;
        if (x < resize_margin) edge |= 4 else if (x > w - resize_margin) edge |= 8;
        if (y < resize_margin) edge |= 1 else if (y > h - resize_margin) edge |= 2;
        return edge;
    }

    fn isHeaderTitleAt(self: *const Window, x: f64, y: f64) bool {
        if (y < 0 or y >= header_h) return false;
        // avoid the traffic lights on the left and the header buttons on the
        // right; the middle of the bar is the draggable title area
        return x >= 88.0 and x <= self.width - 330.0;
    }

    fn pointerMotion(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        fixedToXY(sx, sy, &self.input);
        if (self.resizing or self.suppress_click) return;
        // Client-side decorations: the 48px header bar doubles as the titlebar.
        // A press there followed by >4px of pointer motion hands the drag to the
        // compositor (`xdg_toplevel.move` with the press serial); labwc and other
        // compositors without SSD then move the window natively.
        if (self.pointer_pressed and !self.drag_moving and self.toplevel != null and self.seat != null) {
            const px = self.input.mouse_x - self.input.press_x;
            const py = self.input.mouse_y - self.input.press_y;
            if (self.input.press_y >= 0 and self.input.press_y < header_h and (px * px + py * py) > 16.0) {
                self.drag_moving = true;
                self.last_click_valid = false;
                c.xdg_toplevel_move(self.toplevel, self.seat, self.pointer_press_serial);
                _ = c.wl_display_flush(self.display);
            }
        }
    }

    fn pointerButton(data: ?*anyopaque, _: ?*c.wl_pointer, serial: u32, time: u32, button: u32, state: u32) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        if (button == 0x112) { // BTN_MIDDLE — middle-click paste
            if (state == c.WL_POINTER_BUTTON_STATE_PRESSED) self.readClipboardNow();
            return;
        }
        if (button != 0x110) return; // left button only, like the X11 path
        if (state == c.WL_POINTER_BUTTON_STATE_PRESSED) {
            const x: f64 = self.input.mouse_x;
            const y: f64 = self.input.mouse_y;
            // 1. window edge/corner → interactive resize via the compositor
            if (self.toplevel != null and self.seat != null) {
                const edge = self.resizeEdgeAt(x, y);
                if (edge != 0) {
                    self.resizing = true;
                    self.suppress_click = true;
                    self.pointer_pressed = false;
                    self.drag_moving = false;
                    self.last_click_valid = false;
                    self.input.mouse_down = false;
                    c.xdg_toplevel_resize(self.toplevel, self.seat, serial, edge);
                    _ = c.wl_display_flush(self.display);
                    return;
                }
            }
            // 2. double-click the header titlebar → toggle maximize
            if (self.isHeaderTitleAt(x, y)) {
                const elapsed: u32 = time -% self.last_click_time;
                const dx = x - self.last_click_x;
                const dy = y - self.last_click_y;
                if (self.last_click_valid and elapsed <= 400 and (dx * dx + dy * dy) <= 64.0) {
                    self.last_click_valid = false;
                    self.toggleMaximize();
                    self.suppress_click = true;
                    self.pointer_pressed = false;
                    self.drag_moving = false;
                    self.input.mouse_down = false;
                    return;
                }
                self.last_click_time = time;
                self.last_click_x = @floatCast(x);
                self.last_click_y = @floatCast(y);
                self.last_click_valid = true;
            } else {
                self.last_click_valid = false;
            }
            self.pointer_pressed = true;
            self.pointer_press_serial = serial;
            self.drag_moving = false;
            self.suppress_click = false;
            self.input.mouse_down = true;
            self.input.press_x = @floatCast(x);
            self.input.press_y = @floatCast(y);
        } else {
            self.pointer_pressed = false;
            self.input.mouse_down = false;
            if (self.resizing) {
                self.resizing = false;
                self.suppress_click = false;
                self.input.clicked = false;
            } else if (self.suppress_click) {
                self.suppress_click = false;
                self.input.clicked = false;
            } else if (self.drag_moving) {
                // the release belongs to the move, not to a UI click
                self.drag_moving = false;
                self.input.clicked = false;
            } else {
                self.input.clicked = true;
            }
        }
    }

    fn pointerAxis(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32, axis: u32, value: c.wl_fixed_t) callconv(.c) void {
        _ = value;
        // discrete steps arrive separately (below); the continuous value
        // duplicates them, so it is ignored here
        _ = data;
        _ = axis;
    }

    fn pointerAxisDiscrete(data: ?*anyopaque, _: ?*c.wl_pointer, axis: u32, discrete: i32) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        if (axis == c.WL_POINTER_AXIS_VERTICAL_SCROLL) {
            // up is positive, matching the X11 path
            self.input.wheel += @floatFromInt(-discrete);
        } else if (axis == c.WL_POINTER_AXIS_HORIZONTAL_SCROLL) {
            self.input.wheel += @floatFromInt(-discrete);
        }
    }

    // libwayland aborts the process ("listener function for opcode N ... is
    // NULL") when a compositor sends an event whose listener slot is null.
    // labwc sends axis_source/axis_stop with every wheel event and newer
    // compositors send axis_value120, so every slot must have a handler.
    fn pointerAxisSource(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32) callconv(.c) void {
        _ = data;
    }

    fn pointerAxisStop(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32, axis: u32) callconv(.c) void {
        _ = data;
        _ = axis;
    }

    fn pointerAxisValue120(data: ?*anyopaque, _: ?*c.wl_pointer, axis: u32, value120: i32) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        if (axis == c.WL_POINTER_AXIS_VERTICAL_SCROLL or axis == c.WL_POINTER_AXIS_HORIZONTAL_SCROLL) {
            self.input.wheel += @as(f32, @floatFromInt(-value120)) / 120.0;
        }
    }

    fn pointerAxisRelativeDirection(data: ?*anyopaque, _: ?*c.wl_pointer, axis: u32, direction: u32) callconv(.c) void {
        _ = data;
        _ = axis;
        _ = direction;
    }

    fn startKeyRepeat(self: *Window, key: u32) void {
        if (self.repeat_rate <= 0) {
            self.repeat_key = null;
            return;
        }
        self.repeat_key = key;
        self.repeat_next_ms = monotonicMs() + @max(@as(i64, 0), @as(i64, self.repeat_delay_ms));
    }

    fn repeatTick(self: *Window) void {
        const key = self.repeat_key orelse return;
        const st = self.xkb_state orelse {
            self.repeat_key = null;
            return;
        };
        if (self.repeat_rate <= 0) {
            self.repeat_key = null;
            return;
        }
        const now = monotonicMs();
        if (now < self.repeat_next_ms) return;
        const interval: i64 = @max(1, @divTrunc(1000, @as(i64, self.repeat_rate)));
        self.repeat_next_ms = now + interval;
        const sym = c.xkb_state_key_get_one_sym(st, key + 8);
        if (sym == XK_BackSpace) {
            self.input.key_backspace = true;
            return;
        }
        if (self.ctrl_held or self.super_held) return;
        var ubuf: [32]u8 = undefined;
        const n = c.xkb_state_key_get_utf8(st, key + 8, &ubuf, ubuf.len);
        if (n > 0) self.input.pushText(ubuf[0..@intCast(n)]);
    }

    fn keyboardKeymap(data: ?*anyopaque, _: ?*c.wl_keyboard, format: u32, keymap_fd: i32, size: u32) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        if (format != c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1 or self.xkb_ctx == null or size == 0) {
            _ = close(keymap_fd);
            return;
        }
        const buf = self.alloc.alloc(u8, size) catch {
            _ = close(keymap_fd);
            return;
        };
        defer self.alloc.free(buf);
        // the compositor leaves the fd's offset at the end of what it wrote —
        // rewind before reading
        _ = lseek(keymap_fd, 0, 0);
        // pipes hand out partial reads — loop until the whole keymap is in
        var got: usize = 0;
        while (got < buf.len) {
            const n = std.posix.read(@intCast(keymap_fd), buf[got..]) catch break;
            if (n == 0) break;
            got += n;
        }
        _ = close(keymap_fd);
        if (got == 0) {
            _ = close(keymap_fd);
            return;
        }
        // the compositor NUL-terminates the keymap string
        if (self.xkb_keymap) |k| c.xkb_keymap_unref(k);
        if (self.xkb_state) |s| c.xkb_state_unref(s);
        self.xkb_keymap = c.xkb_keymap_new_from_string(self.xkb_ctx, buf.ptr, c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS);
        self.xkb_state = if (self.xkb_keymap) |k| c.xkb_state_new(k) else null;
    }

    fn keyboardEnter(data: ?*anyopaque, _: ?*c.wl_keyboard, _: u32, _: ?*c.wl_surface, _: [*c]c.wl_array) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        self.repeat_key = null;
    }

    fn keyboardLeave(data: ?*anyopaque, _: ?*c.wl_keyboard, _: u32, _: ?*c.wl_surface) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        self.repeat_key = null;
    }

    fn keyboardKey(data: ?*anyopaque, _: ?*c.wl_keyboard, _: u32, _: u32, key: u32, state: u32) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        if (self.xkb_state == null) return;
        const pressed = state == c.WL_KEYBOARD_KEY_STATE_PRESSED;
        if (!pressed) {
            if (self.repeat_key) |rk| {
                if (rk == key) self.repeat_key = null;
            }
        }
        const sym = c.xkb_state_key_get_one_sym(self.xkb_state, key + 8);
        switch (sym) {
            XK_Escape => if (pressed) {
                self.input.key_escape = true;
                self.repeat_key = null;
            },
            XK_BackSpace => if (pressed) {
                self.input.key_backspace = true;
                self.startKeyRepeat(key);
            },
            XK_Return, XK_KP_Enter => if (pressed) {
                self.input.key_enter = true;
                self.repeat_key = null;
            },
            XK_q => {
                if (pressed and (self.super_held or self.ctrl_held)) self.input.key_quit = true;
            },
            XK_v, XK_V => {
                if (pressed and self.ctrl_held) {
                    self.readClipboardNow();
                    self.repeat_key = null;
                }
            },
            XK_Insert => {
                if (pressed and self.shift_held) {
                    self.readClipboardNow();
                    self.repeat_key = null;
                }
            },
            0xffe3, 0xffe4 => {
                self.ctrl_held = pressed; // Control_L/R
                if (pressed) self.repeat_key = null;
            },
            0xffe1, 0xffe2 => self.shift_held = pressed, // Shift_L/R
            0xffeb, 0xffec => {
                self.super_held = pressed; // Super_L/R
                if (pressed) self.repeat_key = null;
            },
            else => {
                if (pressed) {
                    if (!self.ctrl_held and !self.super_held) {
                        var ubuf: [32]u8 = undefined;
                        const n = c.xkb_state_key_get_utf8(self.xkb_state.?, key + 8, &ubuf, ubuf.len);
                        if (n > 0) {
                            const txt = ubuf[0..@intCast(n)];
                            self.input.pushText(txt);
                            var printable = false;
                            for (txt) |ch| {
                                if (ch >= 0x20 and ch != 0x7f) {
                                    printable = true;
                                    break;
                                }
                            }
                            if (printable) self.startKeyRepeat(key) else self.repeat_key = null;
                        } else {
                            self.repeat_key = null;
                        }
                    } else {
                        self.repeat_key = null;
                    }
                }
            },
        }
    }

    fn keyboardModifiers(data: ?*anyopaque, _: ?*c.wl_keyboard, _: u32, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        if (self.xkb_state) |st| {
            _ = c.xkb_state_update_mask(st, depressed, latched, locked, 0, 0, group);
            // held-modifier flags come from key events; the mask is the
            // source of truth when focus changes, so derive them here too
            const mods = c.xkb_state_serialize_mods(st, c.XKB_STATE_MODS_DEPRESSED);
            self.super_held = mods & (1 << 7) != 0 or mods & (1 << 6) != 0;
            self.ctrl_held = mods & (1 << 2) != 0;
            self.shift_held = mods & (1 << 0) != 0;
        }
    }

    fn toplevelConfigureBounds(data: ?*anyopaque, _: ?*c.xdg_toplevel, width: i32, height: i32) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        if (width > 0 and height > 0) {
            self.configure_bounds_w = width;
            self.configure_bounds_h = height;
        }
    }

    fn toplevelWmCaps(data: ?*anyopaque, _: ?*c.xdg_toplevel, _: [*c]c.wl_array) callconv(.c) void {
        _ = data;
    }

    fn frameNone(_: ?*anyopaque, _: ?*c.wl_pointer) callconv(.c) void {}
    fn keyboardRepeat(data: ?*anyopaque, _: ?*c.wl_keyboard, rate: i32, delay: i32) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        self.repeat_rate = rate;
        self.repeat_delay_ms = delay;
        if (rate <= 0) {
            self.repeat_key = null;
        } else if (self.repeat_key != null) {
            self.repeat_next_ms = monotonicMs() + @max(@as(i64, 0), @as(i64, delay));
        }
    }
};

const registry_listener = c.wl_registry_listener{
    .global = &Window.registryGlobal,
    .global_remove = &Window.registryRemove,
};
const wm_base_listener = c.xdg_wm_base_listener{
    .ping = &Window.wmBasePing,
};
const xdg_surface_listener = c.xdg_surface_listener{
    .configure = &Window.xdgSurfaceConfigure,
};
const xdg_toplevel_listener = c.xdg_toplevel_listener{
    .configure = &Window.toplevelConfigure,
    .close = &Window.toplevelClose,
    .configure_bounds = &Window.toplevelConfigureBounds,
    .wm_capabilities = &Window.toplevelWmCaps,
};
const seat_listener = c.wl_seat_listener{
    .capabilities = &Window.seatCaps,
    .name = &Window.seatName,
};
const buffer_listener = c.wl_buffer_listener{
    .release = &Window.bufferRelease,
};
const pointer_listener = c.wl_pointer_listener{
    .enter = &Window.pointerEnter,
    .leave = &Window.pointerLeave,
    .motion = &Window.pointerMotion,
    .button = &Window.pointerButton,
    .axis = &Window.pointerAxis,
    .frame = &Window.frameNone,
    .axis_source = &Window.pointerAxisSource,
    .axis_stop = &Window.pointerAxisStop,
    .axis_discrete = &Window.pointerAxisDiscrete,
    .axis_value120 = &Window.pointerAxisValue120,
    .axis_relative_direction = &Window.pointerAxisRelativeDirection,
};
const keyboard_listener = c.wl_keyboard_listener{
    .keymap = &Window.keyboardKeymap,
    .enter = &Window.keyboardEnter,
    .leave = &Window.keyboardLeave,
    .key = &Window.keyboardKey,
    .modifiers = &Window.keyboardModifiers,
    .repeat_info = &Window.keyboardRepeat,
};
const data_offer_listener = c.wl_data_offer_listener{
    .offer = &Window.dataOfferMime,
    .source_actions = &Window.dataOfferNoopU32,
    .action = &Window.dataOfferNoopU32,
};
const data_device_listener = c.wl_data_device_listener{
    .data_offer = &Window.dataDeviceDataOffer,
    .enter = &Window.dataDeviceNoopEnter,
    .leave = &Window.dataDeviceNoopLeave,
    .motion = &Window.dataDeviceNoopMotion,
    .drop = &Window.dataDeviceNoopDrop,
    .selection = &Window.dataDeviceSelection,
};
