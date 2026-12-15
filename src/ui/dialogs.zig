//! Dialog layout/rendering: form dialog, row and element measurement.

const std = @import("std");
const cairo = @import("cairoc");
const theme = @import("theme.zig");
const forms = @import("forms.zig");

const F_REG = theme.F_REG;
const F_REG12 = theme.F_REG12;
const F_BOLD13 = theme.F_BOLD13;
const F_BOLD15 = theme.F_BOLD15;
const Col = theme.Col;
const rgb = theme.rgb;
const pal = theme.pal;
const isMatt = theme.isMatt;
const Elem = forms.Elem;
const Form = forms.Form;

const ID_DLG_ELEM0: u32 = 3000;
const ID_DLG_CANCEL: u32 = 3900;
const ID_DLG_OK: u32 = 3901;
const ID_DLG_OB0: u32 = 3950;
const ID_DLG_BROWSE0: u32 = 3960;
const ID_DLG_SLIDER0: u32 = 3970;
const ID_DLG_TEXT0: u32 = 3990;

pub fn drawDialog(app: anytype, cr: ?*cairo.cairo_t, fw: f64, fh: f64) void {
        const form = app.dlg_form orelse return;
        // backdrop
        cairo.cairo_set_source_rgba(cr, 0, 0, 0, 0.56);
        cairo.cairo_paint(cr);
        const dw: f64 = 460;
        const title = dlgTitle(app);
        const ts = app.textSize(cr, F_BOLD15, title);
        _ = ts;
        // measure dialog height from elems
        var eh: f64 = 20 + 24 + 14; // pad + title + gap
        for (form.elems) |el| eh += elemH(app, cr, dw, el);
        eh += 40 + 20; // form row + pad
        const dh = @min(eh, fh * 0.9);
        const dx = (fw - dw) / 2;
        const dy = (fh - dh) / 2;
        app.fillRound(cr, dx, dy, dw, dh, 16, pal().card);
        app.strokeRound(cr, dx + 0.5, dy + 0.5, dw - 1, dh - 1, 16, pal().edge, 1);

        var y = dy + 20;
        const centered = std.mem.eql(u8, title, "Support This Project");
        if (centered) {
            const tw2 = app.textSize(cr, F_BOLD15, title).w;
            app.text(cr, dx + (dw - tw2) / 2, y, F_BOLD15, title, pal().tx);
        } else {
            app.text(cr, dx + 20, y, F_BOLD15, title, pal().tx);
        }
        y += 24 + 14;

        for (form.elems, 0..) |el, ei| {
            switch (el.kind) {
                .p => {
                    if (centered) {
                        const pw2 = app.textSize(cr, F_REG, el.text).w;
                        app.text(cr, dx + (dw - pw2) / 2, y, F_REG, el.text, pal().dim);
                    } else {
                        _ = app.textWrap(cr, dx + 20, y, dw - 40, F_REG, el.text, pal().dim);
                    }
                    y += elemH(app, cr, dw, el);
                },
                .gpu => {
                    // auto-detected graphics, the same data the GPU step logs
                    var card_y = y;
                    if (el.text.len > 0) {
                        const label_h = app.textSize(cr, F_REG, el.text).h;
                        app.text(cr, dx + 20, y, F_REG, el.text, pal().dim);
                        card_y = y + label_h + 6;
                    }
                    const info = app.gpu_info[0..app.gpu_info_len];
                    const ih_: f64 = 40;
                    app.fillRound(cr, dx + 20, card_y, dw - 40, ih_, 10, pal().btn);
                    app.strokeRound(cr, dx + 20.5, card_y + 0.5, dw - 41, ih_ - 1, 10, pal().edge, 1);
                    // green dot: OpenCL driver found; gray otherwise
                    const ocl_ok = std.mem.indexOf(u8, info, "OpenCL: none") == null;
                    cairo.cairo_set_source_rgba(cr, pal().ok.r, pal().ok.g, pal().ok.b, if (ocl_ok) 1 else 0.35);
                    cairo.cairo_new_sub_path(cr);
                    cairo.cairo_arc(cr, dx + 36, card_y + ih_ / 2, 4, 0, 2 * std.math.pi);
                    cairo.cairo_fill(cr);
                    // elide the end if it will not fit
                    var tbuf: [160]u8 = undefined;
                    var info_v = info;
                    const max_w = dw - 40 - 44;
                    var tw = app.textSize(cr, F_REG, info_v).w;
                    if (tw > max_w) {
                        var keep = info_v.len;
                        while (keep > 8) {
                            keep -= 1;
                            const s = std.fmt.bufPrint(&tbuf, "{s}…", .{info_v[0..keep]}) catch break;
                            tw = app.textSize(cr, F_REG, s).w;
                            if (tw <= max_w) {
                                info_v = s[0..s.len];
                                break;
                            }
                        }
                    }
                    app.text(cr, dx + 48, card_y + (ih_ - app.textSize(cr, F_REG, info_v).h) / 2 + 2, F_REG, info_v, pal().tx);
                    y = card_y + ih_ + 10;
                },
                .radio => {
                    // radio rows: ring + inner dot when selected, centered
                    // text, hover pill — the mockup's radio language
                    const dot: Col = if (isMatt()) pal().ok else pal().ac;
                    if (el.text.len > 0) {
                        app.text(cr, dx + 20, y + 2, F_REG, el.text, pal().dim);
                        y += 24;
                    }
                    for (el.opts, 0..) |opt, oi| {
                        const selr = app.dlg_sel[@min(ei, app.dlg_sel.len - 1)] == oi;
                        const hot = app.inRect(dx + 20, y, dw - 40, 26);
                        if (hot) app.fillRound(cr, dx + 20, y, dw - 40, 26, 13, rgb.alpha(pal().tx, 0.05));
                        const cy = y + 13;
                        cairo.cairo_set_source_rgba(cr, dot.r, dot.g, dot.b, if (selr) 1 else 0.55);
                        cairo.cairo_set_line_width(cr, if (selr) 2 else 1.5);
                        cairo.cairo_new_sub_path(cr);
                        cairo.cairo_arc(cr, dx + 33, cy, 8, 0, 2 * std.math.pi);
                        cairo.cairo_stroke(cr);
                        if (selr) {
                            cairo.cairo_set_source_rgba(cr, dot.r, dot.g, dot.b, 1);
                            cairo.cairo_new_sub_path(cr);
                            cairo.cairo_arc(cr, dx + 33, cy, 3.5, 0, 2 * std.math.pi);
                            cairo.cairo_fill(cr);
                        }
                        app.text(cr, dx + 52, cy - app.textSize(cr, F_REG, opt).h / 2 + 2, F_REG, opt, pal().tx);
                        app.register(dx + 20, y, dw - 40, 26, ID_DLG_ELEM0 + @as(u32, @intCast(ei * 16 + @as(usize, @intCast(oi)))));
                        y += 32;
                    }
                    y += 8;
                },
                .checks => {
                    // matt checkboxes accent cyan; other themes green (var(--ok))
                    const box: Col = pal().ok;
                    for (el.opts, 0..) |opt, ci| {
                        const gi = ei * 4 + @as(usize, @intCast(ci));
                        const onc = app.dlg_checks[@min(gi, app.dlg_checks.len - 1)];
                        const hot = app.inRect(dx + 20, y, dw - 40, 24);
                        if (hot) app.fillRound(cr, dx + 20, y, dw - 40, 24, 12, rgb.alpha(pal().tx, 0.05));
                        // mockup checkbox: pill track + white knob
                        if (onc) {
                            app.fillRound(cr, dx + 22, y + 3, 38, 22, 11, box);
                            cairo.cairo_set_source_rgb(cr, 1, 1, 1);
                            cairo.cairo_new_sub_path(cr);
                            cairo.cairo_arc(cr, dx + 22 + 29, y + 14, 9, 0, 2 * std.math.pi);
                            cairo.cairo_fill(cr);
                        } else {
                            app.fillRound(cr, dx + 22, y + 3, 38, 22, 11, rgb.alpha(pal().tx, 0.30));
                            cairo.cairo_set_source_rgb(cr, 1, 1, 1);
                            cairo.cairo_new_sub_path(cr);
                            cairo.cairo_arc(cr, dx + 22 + 11, y + 14, 9, 0, 2 * std.math.pi);
                            cairo.cairo_fill(cr);
                        }
                        app.text(cr, dx + 68, y + 2, F_REG, opt, pal().tx);
                        app.register(dx + 20, y, dw - 40, 28, ID_DLG_ELEM0 + 256 + @as(u32, @intCast(gi)));
                        y += 34;
                    }
                    y += 8;
                },
                .text, .file => {
                    const ti = @min(ei, app.dlg_texts.len - 1);
                    const val = app.dlg_texts[ti][0..app.dlg_text_lens[ti]];
                    if (el.text.len > 0) app.text(cr, dx + 20, y + 2, F_REG, el.text, pal().dim);
                    y += 26;
                    const is_file = el.kind == .file;
                    const browse_w: f64 = if (is_file) 86 else 0;
                    const box_w = dw - 40 - (if (is_file) @as(f64, 8) + browse_w else 0);
                    const focused = app.dlg_focus_text == @as(i32, @intCast(ei));
                    app.fillRound(cr, dx + 20, y, box_w, 34, 10, pal().btn);
                    app.strokeRound(cr, dx + 20.5, y + 0.5, box_w - 1, 33, 10, if (focused) pal().ac else pal().edge, 1);
                    app.register(dx + 20, y, box_w, 34, ID_DLG_TEXT0 + @as(u32, @intCast(ti)));
                    if (val.len > 0) {
                        const max_w = box_w - 20;
                        const line_h = app.textSize(cr, F_REG, "Ag").h;
                        if (is_file) {
                            // file paths show the tail (the filename) when long
                            var vbuf: [240]u8 = undefined;
                            var shown = val;
                            var bw = app.textSize(cr, F_REG, shown).w;
                            if (bw > max_w) {
                                var keep: usize = 4;
                                while (keep < val.len) : (keep += 1) {
                                    const s = std.fmt.bufPrint(&vbuf, "…{s}", .{val[val.len - keep ..]}) catch break;
                                    bw = app.textSize(cr, F_REG, s).w;
                                    if (bw <= max_w) {
                                        shown = s[0..s.len];
                                        break;
                                    }
                                }
                            }
                            app.text(cr, dx + 30, y + (34 - line_h) / 2 + 2, F_REG, shown, pal().tx);
                        } else {
                            // free-text values (URLs, names) show the start with
                            // a trailing ellipsis instead of the old filename-style tail
                            app.textElided(cr, dx + 30, y + (34 - line_h) / 2 + 2, F_REG, val, pal().tx, max_w);
                        }
                    }
                    if (is_file) {
                        const bxx = dx + 20 + box_w + 8;
                        const bf = app.textSize(cr, F_REG, "Browse");
                        const hot = app.inRect(bxx, y, browse_w, 34);
                        app.fillRound(cr, bxx, y, browse_w, 34, 10, pal().btn);
                        app.strokeRound(cr, bxx + 0.5, y + 0.5, browse_w - 1, 33, 10, if (hot) pal().ok else pal().edge, 1);
                        app.text(cr, bxx + (browse_w - bf.w) / 2, y + (34 - bf.h) / 2 + 2, F_REG, "Browse", pal().tx);
                        app.register(bxx, y, browse_w, 34, ID_DLG_BROWSE0 + @as(u32, @intCast(ti)));
                    }
                    y += 34 + 8;
                },
                .select => {
                    // full-width select box with chevron
                    const fsel = app.textSize(cr, F_REG, el.opts[0]);
                    app.fillRound(cr, dx + 20, y, dw - 40, 34, 99, pal().btn);
                    app.strokeRound(cr, dx + 20.5, y + 0.5, dw - 41, 33, 99, pal().edge, 1);
                    app.text(cr, dx + 34, y + (34 - fsel.h) / 2, F_REG, el.opts[0], pal().tx);
                    // chevron
                    cairo.cairo_set_source_rgba(cr, pal().dim.r, pal().dim.g, pal().dim.b, 1);
                    cairo.cairo_set_line_width(cr, 1.5);
                    cairo.cairo_move_to(cr, dx + dw - 42, y + 15);
                    cairo.cairo_line_to(cr, dx + dw - 37, y + 20);
                    cairo.cairo_line_to(cr, dx + dw - 32, y + 15);
                    cairo.cairo_stroke(cr);
                    y += 34 + 8;
                },
                .slider => {
                    if (el.text.len > 0) app.text(cr, dx + 20, y, F_REG, el.text, pal().tx);
                    y += 22;
                    const track_w = dw - 40;
                    const si = @min(ei, app.dlg_sliders.len - 1);
                    app.dlg_slider_x[si] = dx + 20;
                    app.dlg_slider_w[si] = track_w;
                    const val = app.dlg_sliders[si];
                    const frac = @as(f64, @floatFromInt(val - 96)) / @as(f64, @floatFromInt(480 - 96));
                    app.fillRound(cr, dx + 20, y + 8, track_w, 6, 3, pal().btn);
                    app.fillRound(cr, dx + 20, y + 8, track_w * frac, 6, 3, pal().ac);
                    cairo.cairo_set_source_rgb(cr, 1, 1, 1);
                    cairo.cairo_new_sub_path(cr);
                    cairo.cairo_arc(cr, dx + 20 + track_w * frac, y + 11, 9, 0, 2 * std.math.pi);
                    cairo.cairo_fill(cr);
                    const pct = (val * 100) / 96;
                    var vbuf: [48]u8 = undefined;
                    const vtxt = std.fmt.bufPrint(&vbuf, "DPI: {d} ({d}%)", .{ val, pct }) catch "";
                    app.text(cr, dx + 20, y + 24, F_REG, vtxt, pal().dim);
                    app.register(dx + 20, y - 2, track_w, 28, ID_DLG_SLIDER0 + @as(u32, @intCast(si)));
                    y += 34 + 8;
                },
                .buttons => {
                    // .links (donate): flex:1 gold buttons; .ob: small pills
                    const donate = std.mem.eql(u8, title, "Support This Project");
                    var bx = dx + 20;
                    for (el.opts) |ob| {
                        const fs2 = app.textSize(cr, if (donate) F_BOLD13 else F_REG, ob);
                        const bw = if (donate) (dw - 40 - 10) / 2 else fs2.w + 28;
                        const hot = app.inRect(bx, y, bw, 30);
                        if (donate) {
                            app.fillRound(cr, bx, y, bw, 30, 15, pal().ac);
                            app.strokeRound(cr, bx + 0.5, y + 0.5, bw - 1, 29, 15, pal().edge, 1);
                            app.text(cr, bx + (bw - fs2.w) / 2, y + (30 - fs2.h) / 2, F_BOLD13, ob, pal().on_ac);
                        } else {
                            app.fillRound(cr, bx, y, bw, 28, 14, pal().btn);
                            app.strokeRound(cr, bx + 0.5, y + 0.5, bw - 1, 27, 14, if (hot) pal().ok else pal().edge, 1);
                            app.text(cr, bx + 14, y + (28 - fs2.h) / 2, F_REG, ob, pal().tx);
                        }
                        if (app.dlg_ob_count < app.dlg_ob_labels.len) {
                            app.dlg_ob_labels[app.dlg_ob_count] = ob;
                            app.register(bx, y, bw, if (donate) 30 else 28, ID_DLG_OB0 + @as(u32, @intCast(app.dlg_ob_count)));
                            app.dlg_ob_count += 1;
                        }
                        bx += bw + (if (donate) @as(f64, 10) else @as(f64, 6));
                    }
                    y += (if (donate) @as(f64, 30) else @as(f64, 28)) + 8;
                },
            }
        }

        // form row: Cancel + Continue right-aligned (donate: one centered Close)
        const by = dy + dh - 20 - 30;
        const donate = std.mem.eql(u8, title, "Support This Project");
        if (donate) {
            const cf = app.textSize(cr, F_REG, "Close");
            const cw2 = cf.w + 28;
            const cx2 = dx + (dw - cw2) / 2;
            const hot = app.inRect(cx2, by, cw2, 30);
            app.fillRound(cr, cx2, by, cw2, 30, 15, pal().btn);
            app.strokeRound(cr, cx2 + 0.5, by + 0.5, cw2 - 1, 29, 15, if (hot) pal().ok else pal().edge, 1);
            app.text(cr, cx2 + 14, by + (30 - cf.h) / 2, F_REG, "Close", pal().tx);
            app.register(cx2, by, cw2, 30, ID_DLG_CANCEL);
            return;
        }
        var bx2 = dx + dw - 20;
        const ok_label = if (form.confirm_label.len > 0) form.confirm_label else "Continue";
        const agree_needed = form.danger;
        const agree_base = firstCheckBase(app, form);
        const agreed = !agree_needed or app.dlg_checks[@min(agree_base, app.dlg_checks.len - 1)];
        const okf = app.textSize(cr, F_BOLD13, ok_label);
        const okw = okf.w + 28;
        bx2 -= okw;
        const ok_bg: Col = if (!agreed)
            rgb.alpha(pal().tx, 0.10)
        else if (form.confirm_danger)
            pal().bad
        else
            pal().ac;
        const ok_fg: Col = if (!agreed)
            rgb.alpha(pal().dim, 0.4)
        else if (form.confirm_danger)
            rgb.hex(0xFFFFFF)
        else
            pal().on_ac;
        app.fillRound(cr, bx2, by, okw, 30, 15, ok_bg);
        app.strokeRound(cr, bx2 + 0.5, by + 0.5, okw - 1, 29, 15, pal().edge, 1);
        app.text(cr, bx2 + 14, by + (30 - okf.h) / 2, F_BOLD13, ok_label, ok_fg);
        app.register(bx2, by, okw, 30, ID_DLG_OK);
        if (form.single_action) return;
        bx2 -= 8;
        const nof = app.textSize(cr, F_REG, "Cancel");
        const now = nof.w + 28;
        bx2 -= now;
        const no_hot = app.inRect(bx2, by, now, 30);
        app.fillRound(cr, bx2, by, now, 30, 15, pal().btn);
        app.strokeRound(cr, bx2 + 0.5, by + 0.5, now - 1, 29, 15, if (no_hot) pal().ok else pal().edge, 1);
        app.text(cr, bx2 + 14, by + (30 - nof.h) / 2, F_REG, "Cancel", pal().tx);
        app.register(bx2, by, now, 30, ID_DLG_CANCEL);
    }

    /// Row height from the actually measured text: 12px above the title,
    /// 5px to the description, 12px below — nothing sits on an edge at any
    /// font scale.
pub fn rowH(app: anytype, cr: ?*cairo.cairo_t, desc: []const u8) f64 {
        const th = app.textSize(cr, F_BOLD13, "Ag").h;
        var h = 12 + th + 12;
        if (desc.len > 0) h = 12 + th + 5 + app.textSize(cr, F_REG12, "Ag").h + 12;
        return h;
    }

pub fn elemH(app: anytype, cr: ?*cairo.cairo_t, dw: f64, el: Elem) f64 {
        return switch (el.kind) {
            .p => @max(26, app.textWrapH(cr, dw - 40, F_REG, el.text) + 8),
            .radio => (if (el.text.len > 0) @as(f64, 24) else 0) + @as(f64, @floatFromInt(el.opts.len)) * 32 + 8,
            .checks => @as(f64, @floatFromInt(el.opts.len)) * 34 + 8,
            .text, .file => 70,
            .select => 42,
            .slider => 68,
            .buttons => 36,
            // A detected-graphics label sits above the info card; include its
            // measured line height so the dialog reserves room and nothing
            // overlaps the card text.
            .gpu => if (el.text.len > 0)
                app.textSize(cr, F_REG, el.text).h + 6 + 40 + 10
            else
                50,
        };
    }

pub fn dlgTitle(app: anytype) []const u8 {
        return app.dlg_title_buf[0..app.dlg_title_len];
    }

    /// Checkbox storage base (`elem index * 4`) of the first checks element.
    /// Danger dialogs require the "I understand" box there; it is not always
    /// element 0 (a leading paragraph pushes it to element 1).
pub fn firstCheckBase(app: anytype, form: *const Form) usize {
        _ = app;
        for (form.elems, 0..) |el, ei| {
            if (el.kind == .checks) return ei * 4;
        }
        return 0;
    }

