//! X11 window + software blit (XCreateImage/XPutImage). No GLX, no GPU.

const std = @import("std");

pub const c = @import("x11c");

fn destroyImage(img: *c.XImage) void {
    if (img.f.destroy_image) |df| {
        _ = df(img);
    }
}

/// Swallow BadAccess from XGrabKey (combo owned by the WM or another
/// client) instead of killing the process through Xlib's default handler.
fn grabErrorHandler(_: ?*c.Display, _: ?*c.XErrorEvent) callconv(.c) c_int {
    return 0;
}

pub const Input = struct {
    mouse_x: f32 = 0,
    mouse_y: f32 = 0,
    mouse_down: bool = false,
    clicked: bool = false, // set on release inside this frame
    resized: bool = false,
    closed: bool = false,
    key_escape: bool = false, // pressed this frame
    key_quit: bool = false, // Super+Q (global) or Ctrl+Q pressed this frame
    wheel: f32 = 0, // +1 scrolled up this frame, -1 down
    press_x: f32 = 0,
    press_y: f32 = 0,
    release_x: f32 = 0,
    release_y: f32 = 0,
    /// UTF-8 text typed/pasted this frame (printable keys), for dialog inputs.
    text_buf: [8192]u8 = undefined,
    text_len: usize = 0,
    key_backspace: bool = false,
    key_enter: bool = false,

    pub fn pushText(self: *Input, bytes: []const u8) void {
        for (bytes) |b| {
            if (b < 0x20 or b == 0x7f) continue;
            if (self.text_len >= self.text_buf.len) break;
            self.text_buf[self.text_len] = b;
            self.text_len += 1;
        }
    }

    pub fn popText(self: *Input) void {
        if (self.text_len == 0) return;
        self.text_len -= 1;
        // drop a whole UTF-8 continuation sequence
        while (self.text_len > 0 and (self.text_buf[self.text_len] & 0xc0) == 0x80) self.text_len -= 1;
    }
};

pub const Window = struct {
    display: *c.Display,
    window: c.Window,
    gc: c.GC,
    width: f32 = 1280,
    height: f32 = 800,
    input: Input = .{},
    delete_atom: c.Atom = 0,
    clipboard_atom: c.Atom = 0,
    utf8_atom: c.Atom = 0,
    clipboard_prop: c.Atom = 0,
    clipboard_requested: bool = false,
    ximg: ?*c.XImage = null,
    bytes_per_pixel: usize = 4,

    pub fn init(io: std.Io) !Window {
        const display_opt = c.XOpenDisplay(null) orelse return error.NoDisplay;
        const display: *c.Display = @ptrCast(display_opt);
        const root = c.XDefaultRootWindow(display);

        var swa = c.XSetWindowAttributes{
            .background_pixmap = 0,
            .border_pixel = 0,
            .event_mask = c.ExposureMask | c.StructureNotifyMask |
                c.ButtonPressMask | c.ButtonReleaseMask | c.PointerMotionMask | c.KeyPressMask,
        };
        const win = c.XCreateWindow(display, root, 40, 40, 1280, 800, 0, c.CopyFromParent, c.InputOutput, null, c.CWEventMask | c.CWBorderPixel, &swa);

        const del = c.XInternAtom(display, "WM_DELETE_WINDOW", 0);
        _ = c.XSetWMProtocols(display, win, @constCast(@ptrCast(&del)), 1);
        _ = c.XMapWindow(display, win);
        _ = c.XFlush(display);

        const gc = c.XCreateGC(display, win, 0, null);

        // global Super+Q: kill the app from anywhere on the desktop. XGrabKey
        // raises BadAccess when the WM already owns the combo — trap the
        // error instead of dying in Xlib's default handler.
        const q_keycode = c.XKeysymToKeycode(display, 0x0071); // XK_q
        if (q_keycode != 0) {
            const prev_err = c.XSetErrorHandler(grabErrorHandler);
            const masks = [_]c_uint{ c.Mod4Mask, c.Mod4Mask | c.Mod2Mask, c.Mod4Mask | c.LockMask, c.Mod4Mask | c.Mod2Mask | c.LockMask };
            for (masks) |m| _ = c.XGrabKey(display, q_keycode, m, root, 1, c.GrabModeAsync, c.GrabModeAsync);
            _ = c.XSync(display, 0);
            _ = c.XSetErrorHandler(prev_err);
            _ = c.XFlush(display);
        }

        // clipboard paste (Ctrl+V / Shift+Insert / middle click) through the
        // standard X selection request; the reply arrives as SelectionNotify
        // in pump() and is pushed into the frame's text input.
        const clipboard_atom = c.XInternAtom(display, "CLIPBOARD", 0);
        const utf8_atom = c.XInternAtom(display, "UTF8_STRING", 0);
        const clipboard_prop = c.XInternAtom(display, "AOL_CLIPBOARD", 0);
        var w = Window{
            .display = display,
            .window = win,
            .gc = gc,
            .delete_atom = del,
            .clipboard_atom = clipboard_atom,
            .utf8_atom = utf8_atom,
            .clipboard_prop = clipboard_prop,
        };

        // wait for ConfigureNotify to get real size
        var ev: c.XEvent = undefined;
        var spins: u32 = 0;
        while (spins < 200) : (spins += 1) {
            if (c.XCheckWindowEvent(display, win, c.StructureNotifyMask, &ev) != 0) {
                if (ev.xconfigure.type == c.ConfigureNotify) {
                    w.width = @floatFromInt(ev.xconfigure.width);
                    w.height = @floatFromInt(ev.xconfigure.height);
                    if (ev.xconfigure.send_event != 0 or spins > 60) break;
                }
            } else {
                std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
            }
        }
        w.ensureImage();
        return w;
    }

    fn ensureImage(self: *Window) void {
        const iw: c_uint = @intFromFloat(self.width);
        const ih: c_uint = @intFromFloat(self.height);
        if (iw == 0 or ih == 0) return;
        if (self.ximg) |img| {
            if (img.*.width == @as(c_int, @intCast(iw)) and img.*.height == @as(c_int, @intCast(ih))) return;
            destroyImage(img);
            self.ximg = null;
        }
        const visual = c.XDefaultVisual(self.display, c.XDefaultScreen(self.display));
        const depth = c.XDefaultDepth(self.display, c.XDefaultScreen(self.display));
        const img = c.XCreateImage(self.display, visual, @intCast(depth), c.ZPixmap, 0, null, iw, ih, 32, 0);
        if (img == null) return;
        // allocate our own pixel buffer
        const bpp: c_int = @divTrunc(img.*.bits_per_pixel, 8);
        self.bytes_per_pixel = @intCast(bpp);
        const buf = std.c.malloc(@as(usize, @intCast(img.*.bytes_per_line)) * ih);
        if (buf == null) return;
        img.*.data = @ptrCast(buf);
        self.ximg = img;
    }

    pub fn surfaceBuf(self: *Window) ?[]u8 {
        self.ensureImage();
        const img = self.ximg orelse return null;
        const len: usize = @as(usize, @intCast(img.*.bytes_per_line)) * @as(usize, @intCast(img.*.height));
        return @as([*]u8, @ptrCast(img.*.data))[0..len];
    }

    pub fn bytesPerLine(self: *Window) usize {
        const img = self.ximg orelse return 0;
        return @intCast(img.*.bytes_per_line);
    }

    /// Present the buffer (converted to the server's pixel format).
    /// surface_rgba must be exactly iw*ih*4 (caller guarantees).
    pub fn present(self: *Window, surface_rgba: []const u8) void {
        self.ensureImage();
        const img = self.ximg orelse return;
        const iw: usize = @intCast(img.*.width);
        const ih: usize = @intCast(img.*.height);
        if (surface_rgba.len < iw * ih * 4) return; // stale surface, skip this frame
        const bpl: usize = @intCast(img.*.bytes_per_line);
        const bpp = self.bytes_per_pixel;
        const dst = @as([*]u8, @ptrCast(img.*.data))[0 .. bpl * ih];
        // little-endian X server: pixel 0xRRGGBB lays out in memory as B,G,R,pad
        var yy: usize = 0;
        while (yy < ih) : (yy += 1) {
            const srow = surface_rgba[yy * iw * 4 ..][0 .. iw * 4];
            const drow = dst[yy * bpl ..][0 .. iw * bpp];
            var xx: usize = 0;
            while (xx < iw) : (xx += 1) {
                const r = srow[xx * 4];
                const g = srow[xx * 4 + 1];
                const b = srow[xx * 4 + 2];
                if (bpp == 4) {
                    drow[xx * 4] = b;
                    drow[xx * 4 + 1] = g;
                    drow[xx * 4 + 2] = r;
                    drow[xx * 4 + 3] = 0xFF;
                } else if (bpp == 3) {
                    drow[xx * 3] = b;
                    drow[xx * 3 + 1] = g;
                    drow[xx * 3 + 2] = r;
                }
            }
        }
        _ = c.XPutImage(self.display, self.window, self.gc, img, 0, 0, 0, 0, @intCast(iw), @intCast(ih));
        _ = c.XFlush(self.display);
    }

    /// Present the raw BGRA buffer (cairo ARGB32 paints into it directly — no conversion).
    /// Present the frame. `src` is the app's pixel buffer — the X11 image
    /// already aliases it when surfaceBuf() was used, so it is ignored.
    pub fn presentRaw(self: *Window, src: []const u8) void {
        _ = src;
        self.ensureImage();
        const img = self.ximg orelse return;
        _ = c.XPutImage(self.display, self.window, self.gc, img, 0, 0, 0, 0, @intCast(img.*.width), @intCast(img.*.height));
        _ = c.XFlush(self.display);
    }

    pub fn deinit(self: *Window) void {
        if (self.ximg) |img| destroyImage(img);
        _ = c.XFreeGC(self.display, self.gc);
        _ = c.XDestroyWindow(self.display, self.window);
        _ = c.XCloseDisplay(self.display);
    }

    fn requestClipboard(self: *Window) void {
        if (self.clipboard_atom == 0 or self.clipboard_prop == 0) return;
        self.clipboard_requested = true;
        _ = c.XConvertSelection(self.display, self.clipboard_atom, self.utf8_atom, self.clipboard_prop, self.window, c.CurrentTime);
        _ = c.XFlush(self.display);
    }

    fn readClipboardProperty(self: *Window) void {
        if (self.clipboard_prop == 0) return;
        var actual_type: c.Atom = 0;
        var actual_format: c_int = 0;
        var nitems: c_ulong = 0;
        var bytes_after: c_ulong = 0;
        var prop: [*c]u8 = null;
        const status = c.XGetWindowProperty(
            self.display,
            self.window,
            self.clipboard_prop,
            0,
            1024 * 1024,
            1, // delete the property after reading
            c.AnyPropertyType,
            &actual_type,
            &actual_format,
            &nitems,
            &bytes_after,
            &prop,
        );
        if (status == 0 and prop != null) {
            if (actual_format == 8 and nitems > 0) {
                const bytes = @as([*]const u8, @ptrCast(prop))[0..@intCast(nitems)];
                self.input.pushText(bytes);
            }
            _ = c.XFree(@ptrCast(prop));
        }
    }

    /// Drain queued events without blocking.
    pub fn pump(self: *Window) void {
        self.input.clicked = false;
        self.input.resized = false;
        self.input.wheel = 0;
        var ev: c.XEvent = undefined;
        while (c.XEventsQueued(self.display, c.QueuedAfterReading) > 0) {
            _ = c.XNextEvent(self.display, &ev);
            switch (ev.type) {
                c.ConfigureNotify => {
                    self.width = @floatFromInt(ev.xconfigure.width);
                    self.height = @floatFromInt(ev.xconfigure.height);
                    self.input.resized = true;
                },
                c.Expose => {},
                c.MotionNotify => {
                    self.input.mouse_x = @floatFromInt(ev.xmotion.x);
                    self.input.mouse_y = @floatFromInt(ev.xmotion.y);
                },
                c.ButtonPress => {
                    if (ev.xbutton.button == 4) {
                        self.input.wheel += 1;
                        continue;
                    }
                    if (ev.xbutton.button == 5) {
                        self.input.wheel -= 1;
                        continue;
                    }
                    if (ev.xbutton.button == 2) {
                        // middle-click paste (X11's traditional text paste)
                        self.input.mouse_x = @floatFromInt(ev.xbutton.x);
                        self.input.mouse_y = @floatFromInt(ev.xbutton.y);
                        self.requestClipboard();
                        continue;
                    }
                    self.input.mouse_down = true;
                    self.input.press_x = @floatFromInt(ev.xbutton.x);
                    self.input.press_y = @floatFromInt(ev.xbutton.y);
                    self.input.mouse_x = @floatFromInt(ev.xbutton.x);
                    self.input.mouse_y = @floatFromInt(ev.xbutton.y);
                },
                c.ButtonRelease => {
                    self.input.mouse_down = false;
                    if (ev.xbutton.button == c.Button1) {
                        self.input.mouse_x = @floatFromInt(ev.xbutton.x);
                        self.input.mouse_y = @floatFromInt(ev.xbutton.y);
                        self.input.clicked = true;
                    }
                },
                c.KeyPress => {
                    const sym = c.XLookupKeysym(&ev.xkey, 0);
                    const ctrl = (ev.xkey.state & c.ControlMask) != 0;
                    const shift = (ev.xkey.state & c.ShiftMask) != 0;
                    if (sym == 0xff1b) self.input.key_escape = true; // XK_Escape
                    if (sym == 0xff08) self.input.key_backspace = true; // BackSpace
                    if (sym == 0xff0d or sym == 0xff8d) self.input.key_enter = true; // Return / KP_Enter
                    if ((sym == 0x0076 and ctrl) or (sym == 0xff63 and shift)) { // Ctrl+V / Shift+Insert
                        self.requestClipboard();
                        continue;
                    }
                    if (sym >= 0x20 and sym <= 0x7e and (ev.xkey.state & c.ControlMask) == 0 and (ev.xkey.state & c.Mod4Mask) == 0) {
                        var ch: [1]u8 = .{@intCast(sym)};
                        if (ch[0] >= 'a' and ch[0] <= 'z' and (ev.xkey.state & c.ShiftMask) != 0) ch[0] -= 32;
                        self.input.pushText(&ch);
                    }
                    // the grabbed global Super+Q arrives with the root
                    // window as event window; plain q with Super or Ctrl
                    // quits when the app window has focus
                    if (sym == 0x0071) { // XK_q
                        if (ev.xkey.window == c.XDefaultRootWindow(self.display)) {
                            self.input.key_quit = true;
                        } else if (ev.xkey.state & c.Mod4Mask != 0 or ev.xkey.state & c.ControlMask != 0) {
                            self.input.key_quit = true;
                        }
                    }
                },
                c.SelectionNotify => {
                    const sel = ev.xselection;
                    if (sel.selection == self.clipboard_atom and self.clipboard_requested) {
                        if (sel.property != 0) self.readClipboardProperty();
                        self.clipboard_requested = false;
                    }
                },
                c.ClientMessage => {
                    const xclient: *c.XClientMessageEvent = &ev.xclient;
                    if (xclient.message_type == self.delete_atom) self.input.closed = true;
                },
                else => {},
            }
        }
    }

    pub fn consumeKeys(self: *Window) void {
        self.input.key_escape = false;
        self.input.key_quit = false;
        self.input.key_backspace = false;
        self.input.key_enter = false;
        self.input.text_len = 0;
    }

    /// Header yellow traffic light: iconify through the window manager.
    pub fn minimize(self: *Window) void {
        _ = c.XIconifyWindow(self.display, self.window, c.XDefaultScreen(self.display));
        _ = c.XFlush(self.display);
    }

    /// Header green traffic light: EWMH _NET_WM_STATE toggle maximize.
    pub fn toggleMaximize(self: *Window) void {
        var ev: c.XEvent = undefined;
        ev.xclient = std.mem.zeroes(c.XClientMessageEvent);
        ev.xclient.type = c.ClientMessage;
        ev.xclient.window = self.window;
        ev.xclient.message_type = c.XInternAtom(self.display, "_NET_WM_STATE", 0);
        ev.xclient.format = 32;
        ev.xclient.data.l[0] = 2; // _NET_WM_STATE_TOGGLE
        ev.xclient.data.l[1] = @intCast(c.XInternAtom(self.display, "_NET_WM_STATE_MAXIMIZED_VERT", 0));
        ev.xclient.data.l[2] = @intCast(c.XInternAtom(self.display, "_NET_WM_STATE_MAXIMIZED_HORZ", 0));
        ev.xclient.data.l[3] = 2;
        _ = c.XSendEvent(self.display, c.XDefaultRootWindow(self.display), 0, c.SubstructureRedirectMask | c.SubstructureNotifyMask, &ev);
        _ = c.XFlush(self.display);
    }

    /// File descriptor of the X connection — poll it for event-driven wakeups.
    pub fn fd(self: *Window) i32 {
        return @intCast(c.XConnectionNumber(self.display));
    }
};
