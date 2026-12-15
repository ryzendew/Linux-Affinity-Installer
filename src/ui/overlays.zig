//! Overlay drawing: engine prompt modal and the theme select menu.

const std = @import("std");
const cairo = @import("cairoc");
const theme = @import("theme.zig");

const F_REG = theme.F_REG;
const F_BOLD13 = theme.F_BOLD13;
const F_BOLD15 = theme.F_BOLD15;
const Col = theme.Col;
const rgb = theme.rgb;
const pal = theme.pal;
const isMatt = theme.isMatt;

const ID_PROMPT0: u32 = 4700;
const ID_PROMPT_OK: u32 = 4710;
const ID_PROMPT_CANCEL: u32 = 4711;
const ID_THEME_SEL: u32 = 4600;
const ID_THEME_OPT0: u32 = 4610;
pub fn drawPrompt(app: anytype, cr: ?*cairo.cairo_t, fw: f64, fh: f64) void {
        cairo.cairo_set_source_rgba(cr, 0, 0, 0, 0.60);
        cairo.cairo_paint(cr);
        const dw: f64 = 500;
        const title = app.prompt_title_buf[0..app.prompt_title_len];
        const msg = app.prompt_msg_buf[0..app.prompt_msg_len];
        const msg_h = app.textWrapH(cr, dw - 40, F_REG, msg);
        var dh: f64 = 20 + 24 + 12 + msg_h + 14;
        switch (app.prompt_kind) {
            .question => dh += @as(f64, @floatFromInt(app.prompt_n_choices)) * 36 + 8,
            .text, .password => dh += 42 + 8,
        }
        dh += 40 + 20;
        const dx = (fw - dw) / 2;
        const dy = (fh - dh) / 2;
        app.fillRound(cr, dx, dy, dw, dh, 16, pal().card);
        app.strokeRound(cr, dx + 0.5, dy + 0.5, dw - 1, dh - 1, 16, pal().edge, 1);

        var y = dy + 20;
        app.text(cr, dx + 20, y, F_BOLD15, title, pal().tx);
        y += 24 + 12;
        y += app.textWrap(cr, dx + 20, y, dw - 40, F_REG, msg, pal().dim) + 6;

        switch (app.prompt_kind) {
            .question => {
                const dot: Col = if (isMatt()) pal().ok else pal().ac;
                for (0..app.prompt_n_choices) |i| {
                    const opt = app.prompt_choices[i][0..app.prompt_choice_lens[i]];
                    const sel = app.prompt_sel == i;
                    const hot = app.inRect(dx + 20, y, dw - 40, 30);
                    if (sel or hot) app.fillRound(cr, dx + 20, y, dw - 40, 30, 15, rgb.alpha(pal().tx, if (sel) 0.08 else 0.04));
                    const cy = y + 15;
                    cairo.cairo_set_source_rgba(cr, dot.r, dot.g, dot.b, if (sel) 1 else 0.55);
                    cairo.cairo_set_line_width(cr, if (sel) 2 else 1.5);
                    cairo.cairo_new_sub_path(cr);
                    cairo.cairo_arc(cr, dx + 36, cy, 8, 0, 2 * std.math.pi);
                    cairo.cairo_stroke(cr);
                    if (sel) {
                        cairo.cairo_set_source_rgba(cr, dot.r, dot.g, dot.b, 1);
                        cairo.cairo_new_sub_path(cr);
                        cairo.cairo_arc(cr, dx + 36, cy, 3.5, 0, 2 * std.math.pi);
                        cairo.cairo_fill(cr);
                    }
                    app.text(cr, dx + 54, cy - app.textSize(cr, F_REG, opt).h / 2 + 2, F_REG, opt, pal().tx);
                    app.register(dx + 20, y, dw - 40, 30, ID_PROMPT0 + @as(u32, @intCast(i)));
                    y += 36;
                }
            },
            .text, .password => {
                const box_w = dw - 40;
                app.fillRound(cr, dx + 20, y, box_w, 38, 10, pal().btn);
                app.strokeRound(cr, dx + 20.5, y + 0.5, box_w - 1, 37, 10, pal().ac, 1);
                const val = app.prompt_input[0..app.prompt_input_len];
                var shown_buf: [512]u8 = undefined;
                const shown: []const u8 = if (app.prompt_kind == .password) blk: {
                    const n = @min(val.len, shown_buf.len);
                    @memset(shown_buf[0..n], '*');
                    break :blk shown_buf[0..n];
                } else val;
                cairo.cairo_save(cr);
                cairo.cairo_rectangle(cr, dx + 20, y, box_w, 38);
                cairo.cairo_clip(cr);
                app.text(cr, dx + 32, y + 10, F_REG, shown, pal().tx);
                cairo.cairo_restore(cr);
                // caret (hidden once the pasted value is longer than the box)
                const cw = if (app.prompt_kind == .password and shown.len > 0)
                    0
                else if (shown.len > 512)
                    0
                else
                    app.textSize(cr, F_REG, shown).w;
                const hh = app.textSize(cr, F_REG, "Ag").h;
                if (cw > 0 and cw < box_w - 30) {
                    cairo.cairo_set_source_rgba(cr, pal().ac.r, pal().ac.g, pal().ac.b, 0.9);
                    cairo.cairo_rectangle(cr, dx + 33 + cw, y + 10, 1.5, hh);
                    cairo.cairo_fill(cr);
                }
                y += 42;
            },
        }

        const by = dy + dh - 20 - 30;
        var bx = dx + dw - 20;
        const okf = app.textSize(cr, F_BOLD13, "Continue");
        const okw = okf.w + 28;
        bx -= okw;
        const can_ok = app.prompt_kind != .question or app.prompt_n_choices > 0;
        app.fillRound(cr, bx, by, okw, 30, 15, if (can_ok) pal().ac else rgb.alpha(pal().tx, 0.10));
        app.strokeRound(cr, bx + 0.5, by + 0.5, okw - 1, 29, 15, pal().edge, 1);
        app.text(cr, bx + 14, by + (30 - okf.h) / 2, F_BOLD13, "Continue", if (can_ok) pal().on_ac else rgb.alpha(pal().dim, 0.4));
        if (can_ok) app.register(bx, by, okw, 30, ID_PROMPT_OK);
        bx -= 8;
        const nof = app.textSize(cr, F_REG, "Cancel");
        const now = nof.w + 28;
        bx -= now;
        const nhot = app.inRect(bx, by, now, 30);
        app.fillRound(cr, bx, by, now, 30, 15, pal().btn);
        app.strokeRound(cr, bx + 0.5, by + 0.5, now - 1, 29, 15, if (nhot) pal().ok else pal().edge, 1);
        app.text(cr, bx + 14, by + (30 - nof.h) / 2, F_REG, "Cancel", pal().tx);
        app.register(bx, by, now, 30, ID_PROMPT_CANCEL);
    }

    /// Native-style select dropdown (theme picker).
pub fn drawSelMenu(app: anytype, cr: ?*cairo.cairo_t, fw: f64, fh: f64) void {
        const opts = [_][]const u8{ "Dark", "Light", "Mattscreative" };
        const w: f64 = 170;
        const ih_: f64 = 34;
        const h: f64 = ih_ * opts.len + 12;
        // click-away catcher
        app.register(0, 0, fw, fh, ID_THEME_SEL - 1); // no-op id; closes via outside check below
        app.fillRound(cr, app.sel_menu_x, app.sel_menu_y, w, h, 12, pal().card);
        app.strokeRound(cr, app.sel_menu_x + 0.5, app.sel_menu_y + 0.5, w - 1, h - 1, 12, pal().edge, 1);
        for (opts, 0..) |o, i| {
            const oy = app.sel_menu_y + 6 + @as(f64, @floatFromInt(i)) * ih_;
            const on = theme.themeIndex() == i;
            if (on) app.fillRound(cr, app.sel_menu_x + 6, oy, w - 12, ih_ - 6, 8, rgb.alpha(pal().ac, 0.15));
            app.text(cr, app.sel_menu_x + 16, oy + 8, if (on) F_BOLD13 else F_REG, o, if (on) pal().ac else pal().tx);
            app.register(app.sel_menu_x, oy, w, ih_, ID_THEME_OPT0 + @as(u32, @intCast(i)));
        }
    }

