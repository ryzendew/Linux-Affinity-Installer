//! Overlay drawing: engine prompt modal and the theme select menu. Uses the
//! same modal chrome as form dialogs so every popup matches the main UX.

const std = @import("std");
const cairo = @import("cairoc");
const theme = @import("theme.zig");
const dialogs = @import("dialogs.zig");

const F_REG = theme.F_REG;
const F_BOLD13 = theme.F_BOLD13;
const rgb = theme.rgb;
const pal = theme.pal;
const isMatt = theme.isMatt;

const ID_PROMPT0: u32 = 4700;
const ID_PROMPT_OK: u32 = 4710;
const ID_PROMPT_CANCEL: u32 = 4711;
const ID_THEME_SEL: u32 = 4600;
const ID_THEME_OPT0: u32 = 4610;

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

fn promptMeta(kind: @import("../core/task.zig").PromptView.Kind, title: []const u8) struct { category: []const u8, icon: []const u8 } {
    switch (kind) {
        .password => return .{ .category = "AUTHENTICATION", .icon = "vpn_key" },
        .text => {
            if (contains(title, "Sign-in") or contains(title, "URL")) return .{ .category = "SIGN IN", .icon = "vpn_key" };
            if (contains(title, "Install") or contains(title, "Update")) return .{ .category = "INPUT REQUIRED", .icon = "install_desktop" };
            return .{ .category = "INPUT REQUIRED", .icon = "terminal" };
        },
        .question => {
            if (contains(title, "Renderer") or contains(title, "Vulkan") or contains(title, "DXVK") or contains(title, "Graphics"))
                return .{ .category = "GRAPHICS", .icon = "display_settings" };
            if (contains(title, "Install") or contains(title, "Affinity") or contains(title, "MSI"))
                return .{ .category = "INSTALL", .icon = "install_desktop" };
            return .{ .category = "CONFIRMATION", .icon = "widgets" };
        },
    }
}

pub fn drawPrompt(app: anytype, cr: ?*cairo.cairo_t, fw: f64, fh: f64) void {
    const dw: f64 = dialogs.MODAL_W;
    const title = app.prompt_title_buf[0..app.prompt_title_len];
    const msg = app.prompt_msg_buf[0..app.prompt_msg_len];
    const w = dialogs.contentWidth(dw);
    const msg_h = app.textWrapH(cr, w, F_REG, msg);
    var content_h: f64 = msg_h + 14;
    switch (app.prompt_kind) {
        .question => {
            const n: f64 = @floatFromInt(app.prompt_n_choices);
            content_h += n * 32 + @max(0, n - 1) * 4;
        },
        .text, .password => content_h += 36,
    }
    const dh = @min(dialogs.BODY_TOP + dialogs.FOOTER_BOTTOM + content_h, @max(240, fh - 32));
    const meta = promptMeta(app.prompt_kind, title);
    const accent = pal().ac;
    const chrome = dialogs.modalFrame(app, cr, fw, fh, dw, dh, title, meta.icon, meta.category, accent);
    const x = chrome.x;

    var y = chrome.body_y;
    _ = app.textWrap(cr, x, y, w, F_REG, msg, rgb.alpha(pal().tx, 0.84));
    y += msg_h + 14;

    switch (app.prompt_kind) {
        .question => {
            for (0..app.prompt_n_choices) |i| {
                const opt = app.prompt_choices[i][0..app.prompt_choice_lens[i]];
                const sel = app.prompt_sel == i;
                dialogs.drawChoiceRow(app, cr, x, y, w, 32, opt, sel, ID_PROMPT0 + @as(u32, @intCast(i)));
                y += 32;
                if (i + 1 < app.prompt_n_choices) y += 4;
            }
        },
        .text, .password => {
            app.fillRound(cr, x, y, w, 36, 8, pal().bg);
            app.strokeRound(cr, x + 0.5, y + 0.5, w - 1, 35, 8, pal().ac, 1);
            const val = app.prompt_input[0..app.prompt_input_len];
            var shown_buf: [512]u8 = undefined;
            const shown: []const u8 = if (app.prompt_kind == .password) blk: {
                const n = @min(val.len, shown_buf.len);
                @memset(shown_buf[0..n], '*');
                break :blk shown_buf[0..n];
            } else val;
            const line_h = app.textSize(cr, F_REG, "Ag").h;
            cairo.cairo_save(cr);
            cairo.cairo_rectangle(cr, x + 1, y + 1, w - 2, 34);
            cairo.cairo_clip(cr);
            app.text(cr, x + 12, y + (36 - line_h) / 2 + 1, F_REG, shown, pal().tx);
            // caret (hidden once the pasted value is longer than the box)
            const cw = app.textSize(cr, F_REG, shown).w;
            if (cw < w - 28 and app.caret_blink_on) {
                const caret_y = y + (36 - line_h) / 2;
                cairo.cairo_set_source_rgba(cr, pal().ac.r, pal().ac.g, pal().ac.b, 0.95);
                cairo.cairo_rectangle(cr, x + 12 + cw, caret_y, 1.5, line_h);
                cairo.cairo_fill(cr);
            }
            cairo.cairo_restore(cr);
            y += 36;
        },
    }

    const can_ok = app.prompt_kind != .question or app.prompt_n_choices > 0;
    var bx = chrome.dx + chrome.dw - dialogs.PAD;
    const okw = dialogs.modalButtonWidth(app, cr, "Continue", true);
    bx -= okw;
    _ = dialogs.modalButton(app, cr, bx, chrome.by, "Continue", .primary, can_ok, true, ID_PROMPT_OK);
    bx -= 8;
    const now = dialogs.modalButtonWidth(app, cr, "Cancel", false);
    bx -= now;
    _ = dialogs.modalButton(app, cr, bx, chrome.by, "Cancel", .secondary, true, false, ID_PROMPT_CANCEL);
}

/// Native-style select dropdown (theme picker): card surface, shadow, hover
/// rows and a check icon on the active choice.
pub fn drawSelMenu(app: anytype, cr: ?*cairo.cairo_t, fw: f64, fh: f64) void {
    const opts = [_][]const u8{ "Dark", "Light", "Mattscreative" };
    const w: f64 = 184;
    const item_h: f64 = 34;
    const h: f64 = item_h * opts.len + 12;
    const x = app.sel_menu_x;
    const y = app.sel_menu_y;
    // click-away catcher
    app.register(0, 0, fw, fh, ID_THEME_SEL - 1); // no-op id; closes via outside check below
    const shadows = [_]struct { grow: f64, off: f64, a: f64 }{
        .{ .grow = 8, .off = 7, .a = 0.05 },
        .{ .grow = 5, .off = 5, .a = 0.07 },
        .{ .grow = 2, .off = 3, .a = 0.08 },
    };
    for (shadows) |sh| {
        app.fillRound(cr, x - sh.grow, y - sh.grow + sh.off, w + sh.grow * 2, h + sh.grow * 2, 8, rgb.alpha(rgb.hex(0x000000), sh.a));
    }
    app.fillRound(cr, x, y, w, h, 8, pal().card);
    app.strokeRound(cr, x + 0.5, y + 0.5, w - 1, h - 1, 8, pal().edge, 1);
    for (opts, 0..) |o, i| {
        const oy = y + 6 + @as(f64, @floatFromInt(i)) * item_h;
        const on = theme.themeIndex() == i;
        const hot = app.inRect(x + 6, oy, w - 12, item_h - 4);
        if (on or hot) app.fillRound(cr, x + 6, oy, w - 12, item_h - 4, 8, if (on) rgb.alpha(pal().ac, 0.14) else rgb.alpha(pal().tx, 0.05));
        app.text(cr, x + 16, oy + 7, if (on) F_BOLD13 else F_REG, o, if (on) pal().ac else pal().tx);
        if (on) app.icon(cr, "check", x + w - 18, oy + 15, 14, pal().ac);
        app.register(x, oy, w, item_h, ID_THEME_OPT0 + @as(u32, @intCast(i)));
    }
}
