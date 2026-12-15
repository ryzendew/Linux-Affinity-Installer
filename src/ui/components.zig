//! Reusable page components: hero, card grids, rows, pickers, strips.

const std = @import("std");
const cairo = @import("cairoc");
const theme = @import("theme.zig");
const forms = @import("forms.zig");
const dialogs = @import("dialogs.zig");

const F_BOLD15 = theme.F_BOLD15;
const F_BOLD22 = theme.F_BOLD22;
const F_REG = theme.F_REG;
const F_REG12 = theme.F_REG12;
const F_REG11 = theme.F_REG11;
const F_BOLD13 = theme.F_BOLD13;
const F_BOLD18 = theme.F_BOLD18;
const Col = theme.Col;
const rgb = theme.rgb;
const pal = theme.pal;
const isMatt = theme.isMatt;
const BtnKind = forms.BtnKind;
const RowSpec = forms.RowSpec;
const ColCard = forms.ColCard;

const ID_ACTION0: u32 = 200;
const ID_SEG0: u32 = 1000;
const ID_CHECK0: u32 = 2000;
const ID_INST0: u32 = 4500;
const ID_THEME_SEL: u32 = 4600;

    /// Hero card (mockup .hero): uppercase label, big title, small sub,
    /// actions right. The first action renders as .pc (ok-coloured).
pub fn hero(app: anytype, cr: ?*cairo.cairo_t, x: f64, y: f64, w: f64, label: []const u8, title: []const u8, sub: []const u8, actions: []const []const u8) f64 {
        const fs_l = app.textSize(cr, F_REG11, label);
        const fs_t = app.textSize(cr, F_BOLD18, title);
        const fs_s = app.textSize(cr, F_REG12, sub);
        const h: f64 = 16 + fs_l.h + 2 + fs_t.h + 2 + fs_s.h + 16;
        app.fillRound(cr, x, y, w, h, 14, pal().card);
        app.strokeRound(cr, x + 0.5, y + 0.5, w - 1, h - 1, 14, pal().edge, 1);
        app.text(cr, x + 18, y + 16, F_REG11, label, pal().dim);
        app.text(cr, x + 18, y + 18 + fs_l.h, F_BOLD18, title, pal().tx);
        app.text(cr, x + 18, y + 20 + fs_l.h + fs_t.h, F_REG12, sub, pal().dim);
        // actions right-aligned, vertically centred; last is primary-cyan
        app.current_row = "";
        var bx = x + w - 18;
        var i: usize = actions.len;
        while (i > 0) {
            i -= 1;
            const kind: BtnKind = if (i + 1 == actions.len) .pc else .plain;
            const bw = app.textSize(cr, if (kind == .pc) F_BOLD13 else F_REG, actions[i]).w + 28;
            bx -= bw;
            _ = app.button(cr, bx, y + (h - 30) / 2, actions[i], kind, ID_ACTION0 + @as(u32, @intCast(app.action_count)));
            bx -= 10;
        }
        return y + h + 12;
    }

    /// Two-column card grid (mockup .cols): the columns draw side by side,
    /// each as tall as its cards need; the row is as tall as the taller one.
pub fn cols(app: anytype, cr: ?*cairo.cairo_t, x: f64, y: f64, w: f64, left: []const ColCard, right: []const ColCard) f64 {
        const gap: f64 = 16;
        const cw = (w - gap) / 2;
        const yl = cardStack(app, cr, x, y, cw, left);
        const yr = cardStack(app, cr, x + cw + gap, y, cw, right);
        return @max(yl, yr);
    }

pub fn cardStack(app: anytype, cr: ?*cairo.cairo_t, x: f64, y: f64, w: f64, cards: []const ColCard) f64 {
        var yy = y;
        for (cards, 0..) |cc, ci| {
            // a card with a section header needs extra air above it
            if (ci > 0 and cc.header.len > 0) yy += 6;
            yy = cardD(app, cr, x, yy, w, cc);
        }
        return yy;
    }

    /// One card from a ColCard (danger tint when set). The plain `card` wraps
    /// this for the full-width pages.
pub fn cardD(app: anytype, cr: ?*cairo.cairo_t, x: f64, y: f64, w: f64, cc: ColCard) f64 {
        const gap: f64 = 10;
        const hdr_h: f64 = 40; // 12 above + label + 12 below — never touching the card
        var h: f64 = 0;
        for (cc.rows) |r| h += rowHeight(app, cr, w, r) + gap;
        h += if (cc.header.len > 0) hdr_h else 0;
        h -= gap;

        var ry = y;
        if (cc.header.len > 0) {
            app.text(cr, x + 20, ry + 12, F_BOLD13, cc.header, pal().tx);
            ry += hdr_h;
        }
        for (cc.rows) |r| {
            const rh = rowHeight(app, cr, w, r);
            app.fillRound(cr, x, ry, w, rh, 14, pal().card);
            app.strokeRound(cr, x + 0.5, ry + 0.5, w - 1, rh - 1, 14, if (cc.danger) rgb.alpha(pal().bad, 0.4) else pal().edge, 1);
            drawRow(app, cr, x, w, ry, r, 0);
            ry += rh + gap;
        }
        return y + h + 12;
    }

    /// Section header with right-aligned buttons (mockup .ih).
pub fn ih(app: anytype, cr: ?*cairo.cairo_t, x: f64, y: f64, w: f64, title: []const u8, actions: []const []const u8) f64 {
        const fs = app.textSize(cr, F_BOLD13, title);
        app.text(cr, x, y, F_BOLD13, title, pal().tx);
        app.current_row = "";
        var bx = x + w;
        var i: usize = actions.len;
        while (i > 0) {
            i -= 1;
            const bw = app.textSize(cr, F_REG, actions[i]).w + 28;
            bx -= bw;
            _ = app.button(cr, bx, y - 8, actions[i], .plain, ID_ACTION0 + @as(u32, @intCast(app.action_count)));
            bx -= 10;
        }
        return y + fs.h + 12;
    }

    /// Install picker (mockup .ipick): selectable cards in an auto-fit grid.
pub fn ipick(app: anytype, cr: ?*cairo.cairo_t, x: f64, y: f64, w: f64) f64 {
        const gap: f64 = 10;
        const min_cw: f64 = 220;
        const fit_cols: usize = @intFromFloat(@max(1, @floor((w + gap) / (min_cw + gap))));
        // CSS auto-fit: with fewer cards than fit, collapse the empty tracks
        // so the cards fill the row instead of bunching up at the left.
        const n_cols: usize = @max(1, @min(fit_cols, if (app.installs.len == 0) 1 else app.installs.len));
        const cw = (w - gap * @as(f64, @floatFromInt(n_cols - 1))) / @as(f64, @floatFromInt(n_cols));
        const rh: f64 = 62;
        var yy = y;
        for (app.installs, 0..) |inst, idx| {
            const i = idx;
            const col = i % n_cols;
            const row = i / n_cols;
            const cx = x + @as(f64, @floatFromInt(col)) * (cw + gap);
            const cy = y + @as(f64, @floatFromInt(row)) * (rh + gap);
            const selr = i == app.sel_install;
            app.fillRound(cr, cx, cy, cw, rh, 14, if (selr) rgb.alpha(pal().ok, 0.10) else pal().card);
            app.strokeRound(cr, cx + 0.5, cy + 0.5, cw - 1, rh - 1, 14, if (selr) pal().ok else if (app.inRect(cx, cy, cw, rh)) pal().dim else pal().edge, 1);
            // radio dot
            const dot: Col = if (isMatt()) pal().ok else pal().ac;
            cairo.cairo_set_source_rgba(cr, dot.r, dot.g, dot.b, if (selr) 1 else 0.55);
            cairo.cairo_set_line_width(cr, if (selr) 2 else 1.5);
            cairo.cairo_new_sub_path(cr);
            cairo.cairo_arc(cr, cx + 22, cy + rh / 2, 7, 0, 2 * std.math.pi);
            cairo.cairo_stroke(cr);
            if (selr) {
                cairo.cairo_set_source_rgba(cr, dot.r, dot.g, dot.b, 1);
                cairo.cairo_new_sub_path(cr);
                cairo.cairo_arc(cr, cx + 22, cy + rh / 2, 3, 0, 2 * std.math.pi);
                cairo.cairo_fill(cr);
            }
            const text_w = cw - 38 - 14;
            app.textElided(cr, cx + 38, cy + 12, F_BOLD13, inst.name, pal().tx, text_w);
            app.textElided(cr, cx + 38, cy + 32, F_REG11, inst.desc, pal().dim, text_w);
            app.register(cx, cy, cw, rh, ID_INST0 + @as(u32, @intCast(i)));
            const last_in_row = col == n_cols - 1 or i + 1 == app.installs.len;
            if (last_in_row) yy = cy + rh + gap;
        }
        return yy;
    }

    /// Selected strip (mockup .sh): uppercase label, big name, buttons right.
pub fn shStrip(app: anytype, cr: ?*cairo.cairo_t, x: f64, y: f64, w: f64, actions: []const []const u8) f64 {
        const fs_l = app.textSize(cr, F_REG11, "Selected");
        const sel_i = if (app.installs.len == 0) 0 else @min(app.sel_install, app.installs.len - 1);
        const name = if (app.installs.len == 0) "No installs" else app.installs[sel_i].name;
        const fs_n = app.textSize(cr, F_BOLD18, name);
        const h = fs_l.h + 3 + fs_n.h;
        app.text(cr, x, y, F_REG11, "Selected", pal().dim);
        app.text(cr, x, y + fs_l.h + 3, F_BOLD18, name, pal().tx);
        app.current_row = "";
        var bx = x + w;
        var i: usize = actions.len;
        while (i > 0) {
            i -= 1;
            const kind: BtnKind = if (i + 1 == actions.len) .pc else .plain;
            const bw = app.textSize(cr, if (kind == .pc) F_BOLD13 else F_REG, actions[i]).w + 28;
            bx -= bw;
            _ = app.button(cr, bx, y + (h - 30) / 2 + 4, actions[i], kind, ID_ACTION0 + @as(u32, @intCast(app.action_count)));
            bx -= 10;
        }
        return y + h + 16;
    }

    /// A section: an optional header, then each option in its own rounded
    /// rectangle (the mockup's card language), stacked with gaps.
pub fn card(app: anytype, cr: ?*cairo.cairo_t, x: f64, y: f64, w: f64, header: []const u8, rows: []const RowSpec) f64 {
        const gap: f64 = 10; // between option cards
        var h: f64 = 0;
        for (rows) |r| h += rowHeight(app, cr, w, r) + gap;
        h += if (header.len > 0) @as(f64, 40) else @as(f64, 0);
        h -= gap;

        // header
        var ry = y;
        if (header.len > 0) {
            app.text(cr, x + 20, ry + 12, F_BOLD13, header, pal().tx);
            ry += 40;
        }
        // each option is its own card
        for (rows) |r| {
            const rh = rowHeight(app, cr, w, r);
            app.fillRound(cr, x, ry, w, rh, 14, pal().card);
            app.strokeRound(cr, x + 0.5, ry + 0.5, w - 1, rh - 1, 14, pal().edge, 1);
            drawRow(app, cr, x, w, ry, r, 0);
            ry += rh + gap;
        }
        return y + h + 12;
    }

fn actionKind(label: []const u8) BtnKind {
        if (std.mem.eql(u8, label, "Open Affinity")) return .primary;
        if (std.mem.startsWith(u8, label, "Delete") or std.mem.eql(u8, label, "Uninstall")) return .danger;
        return .plain;
}

fn actionWidth(app: anytype, cr: ?*cairo.cairo_t, label: []const u8) f64 {
        const kind = actionKind(label);
        return app.textSize(cr, if (kind == .primary) F_BOLD13 else F_REG, label).w + 28;
}

const RowLayout = struct {
    h: f64,
    stack: bool,
    controls_w: f64,
    controls_h: f64,
    text_w: f64,
};

fn rowLayout(app: anytype, cr: ?*cairo.cairo_t, w: f64, r: RowSpec) RowLayout {
        const pad: f64 = 20;
        const right_pad: f64 = 16;
        const gap: f64 = 12;
        var cw: f64 = 0;
        var n: usize = 0;
        if (r.badge.len > 0) {
            cw += app.textSize(cr, F_REG, r.badge).w;
            n += 1;
        }
        if (r.toggle != null) {
            cw += 38;
            n += 1;
        }
        if (r.seg != null) {
            const segs = [_][]const u8{ "Vulkan", "OpenGL", "GDI" };
            cw += segWidth(app, cr, &segs);
            n += 1;
        }
        if (r.select) |opts| {
            cw += selectWidth(app, cr, opts[theme.themeIndex()]) + 32;
            n += 1;
        }
        for (r.actions) |a| {
            cw += actionWidth(app, cr, a);
            n += 1;
        }
        if (n > 1) cw += @as(f64, @floatFromInt(n - 1)) * 8.0;

        const title_w = app.textSize(cr, F_BOLD13, r.title).w;
        const desc_w = if (r.desc.len > 0) app.textSize(cr, F_REG12, r.desc).w else 0;
        const max_text = @max(title_w, desc_w);
        const side_text = w - pad - right_pad - (if (cw > 0) cw + gap else 0);
        const stack = cw > 0 and side_text < max_text;
        const th = app.textSize(cr, F_BOLD13, "Ag").h;
        const dh = if (r.desc.len > 0) app.textSize(cr, F_REG12, "Ag").h else 0;
        const text_h = th + (if (r.desc.len > 0) 5 + dh else 0);
        const controls_h: f64 = if (r.seg != null or r.select != null) 32 else 30;
        if (stack) {
            return .{
                .h = 12 + text_h + 10 + controls_h + 12,
                .stack = true,
                .controls_w = cw,
                .controls_h = controls_h,
                .text_w = @max(24, w - pad - right_pad),
            };
        }
        return .{
            .h = 12 + text_h + 12,
            .stack = false,
            .controls_w = cw,
            .controls_h = controls_h,
            .text_w = @max(24, side_text),
        };
}

pub fn rowHeight(app: anytype, cr: ?*cairo.cairo_t, w: f64, r: RowSpec) f64 {
        return rowLayout(app, cr, w, r).h;
}

pub fn drawRow(app: anytype, cr: ?*cairo.cairo_t, x: f64, w: f64, y: f64, r: RowSpec, ri: usize) void {
        _ = ri;
        const pad: f64 = 20; // text block inset — nothing flush to the edge
        const layout = rowLayout(app, cr, w, r);
        const fs_t = app.textSize(cr, F_BOLD13, r.title);
        const fs_d = app.textSize(cr, F_REG12, if (r.desc.len > 0) r.desc else "Ag");
        const block = if (r.desc.len > 0) fs_t.h + 5 + fs_d.h else fs_t.h;
        const text_x = x + pad;
        const top = if (layout.stack)
            y + 12
        else
            y + @max(10, (layout.h - block) / 2);
        app.textElided(cr, text_x, top, F_BOLD13, r.title, pal().tx, layout.text_w + 1.5);
        if (r.desc.len > 0) {
            app.textElided(cr, text_x, top + fs_t.h + 5, F_REG12, r.desc, pal().dim, layout.text_w + 1.5);
        }

        const center_y = if (layout.stack)
            y + 12 + block + 10 + layout.controls_h / 2
        else
            y + layout.h / 2;
        var bx = x + w - 16;
        // right-to-left: controls are laid out from the right edge, with the
        // group centered vertically (or on its own line when stacked).
        if (r.toggle) |on| {
            app.toggle(cr, bx - 38, center_y - 11, on, ID_CHECK0 + @as(u32, @intCast(r.toggle_slot)));
            bx -= 38 + 8;
        }
        if (r.seg) |sel| {
            const segs = [_][]const u8{ "Vulkan", "OpenGL", "GDI" };
            const sw = segWidth(app, cr, &segs);
            _ = app.seg(cr, bx - sw, center_y - 16, &segs, sel, ID_SEG0);
            bx -= sw + 8;
        }
        if (r.select) |opts| {
            const sw = selectWidth(app, cr, opts[theme.themeIndex()]) + 32;
            const sy = center_y - 16;
            selectBox(app, cr, bx - sw, sy, sw, opts[theme.themeIndex()]);
            app.register(bx - sw, sy, sw, 32, ID_THEME_SEL);
            if (app.sel_menu_open) {
                app.sel_menu_x = bx - sw;
                app.sel_menu_y = sy + 32;
            }
            bx -= sw + 8;
        }
        if (r.badge.len > 0) {
            const bfs = app.textSize(cr, F_REG, r.badge);
            const bcol: Col = switch (r.badge_tone) {
                .ok => pal().ok,
                .warn => pal().ac,
                .bad => pal().bad,
                .neutral => pal().tx,
            };
            app.text(cr, bx - bfs.w, center_y - bfs.h / 2, F_REG, r.badge, bcol);
            bx -= bfs.w + 8;
        }
        app.current_row = r.title;
        var idx = r.actions.len;
        while (idx > 0) {
            idx -= 1;
            const a = r.actions[idx];
            const kind = actionKind(a);
            const bw = actionWidth(app, cr, a);
            bx -= bw;
            _ = app.button(cr, bx, center_y - 15, a, kind, ID_ACTION0 + @as(u32, @intCast(app.action_count)));
            bx -= 8;
        }
    }

pub fn segWidth(app: anytype, cr: ?*cairo.cairo_t, opts: []const []const u8) f64 {
        var total: f64 = 6;
        for (opts) |o| total += app.textSize(cr, F_REG, o).w + 28;
        return total;
    }

pub fn selectWidth(app: anytype, cr: ?*cairo.cairo_t, label: []const u8) f64 {
        return app.textSize(cr, F_REG, label).w + 20;
    }

    /// Pill select box with chevron (mockup `select` element).
pub fn selectBox(app: anytype, cr: ?*cairo.cairo_t, x: f64, y: f64, w: f64, label: []const u8) void {
        const h: f64 = 32;
        app.fillRound(cr, x, y, w, h, h / 2, pal().btn);
        app.strokeRound(cr, x + 0.5, y + 0.5, w - 1, h - 1, h / 2, pal().edge, 1);
        const fs = app.textSize(cr, F_REG, label);
        app.text(cr, x + 10, y + (h - fs.h) / 2, F_REG, label, pal().tx);
        cairo.cairo_set_source_rgba(cr, pal().dim.r, pal().dim.g, pal().dim.b, 1);
        cairo.cairo_set_line_width(cr, 1.5);
        cairo.cairo_move_to(cr, x + w - 18, y + h / 2 - 3);
        cairo.cairo_line_to(cr, x + w - 13, y + h / 2 + 2);
        cairo.cairo_line_to(cr, x + w - 8, y + h / 2 - 3);
        cairo.cairo_stroke(cr);
    }

    // ------------------------------------------------------ page bodies ---

