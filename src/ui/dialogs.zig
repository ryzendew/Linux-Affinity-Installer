//! Dialog layout/rendering: modal frames, form dialogs, row and element
//! measurement. The modal chrome follows the main UX language: card surface
//! on a dimmed backdrop, accent icon tile, eyebrow/title header, hairline
//! dividers, recessed option cards and the same accent/danger/success buttons.

const std = @import("std");
const cairo = @import("cairoc");
const theme = @import("theme.zig");
const forms = @import("forms.zig");

const F_REG = theme.F_REG;
const F_REG12 = theme.F_REG12;
const F_REG11 = theme.F_REG11;
const F_BOLD13 = theme.F_BOLD13;
const F_BOLD18 = theme.F_BOLD18;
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

pub const MODAL_W: f64 = 520;
pub const PAD: f64 = 24;
pub const HEADER_DIVIDER: f64 = 68;
pub const BODY_TOP: f64 = 82;
pub const FOOTER_BOTTOM: f64 = 76;
pub const BUTTON_H: f64 = 32;
const FOOTER_BTN_BOTTOM_PAD: f64 = 18;
const FOOTER_DIV_GAP: f64 = 14;
const FIELD_H: f64 = 36;
const CHOICE_H: f64 = 32;
const CHOICE_GAP: f64 = 4;
const CHECK_H: f64 = 32;
const CHECK_GAP: f64 = 4;

pub const ButtonStyle = enum { primary, secondary, danger, success };

pub const Chrome = struct {
    dx: f64,
    dy: f64,
    dw: f64,
    dh: f64,
    x: f64,
    w: f64,
    body_y: f64,
    body_bottom: f64,
    by: f64,
    accent: Col,
};

pub fn contentWidth(dw: f64) f64 {
    return dw - PAD * 2;
}

fn labelHeight(app: anytype, cr: ?*cairo.cairo_t) f64 {
    return app.textSize(cr, F_BOLD13, "Ag").h + 8;
}

fn paraHeight(app: anytype, cr: ?*cairo.cairo_t, dw: f64, text: []const u8) f64 {
    return @max(24, app.textWrapH(cr, contentWidth(dw), F_REG, text) + 8);
}

fn checkRowH(app: anytype, cr: ?*cairo.cairo_t, dw: f64, opt: []const u8) f64 {
    const label_w = contentWidth(dw) - 78;
    return @max(CHECK_H, app.textWrapH(cr, label_w, F_REG, opt) + 14);
}

/// Modal backdrop, elevated card, accent icon tile + eyebrow/title header,
/// and hairline footer divider. Shared by form dialogs and engine prompts.
pub fn modalFrame(
    app: anytype,
    cr: ?*cairo.cairo_t,
    fw: f64,
    fh: f64,
    dw: f64,
    dh: f64,
    title: []const u8,
    icon: []const u8,
    category: []const u8,
    accent: Col,
) Chrome {
    cairo.cairo_set_source_rgba(cr, 0, 0, 0, 0.64);
    cairo.cairo_paint(cr);
    const dx = (fw - dw) / 2;
    const dy = (fh - dh) / 2;

    const shadows = [_]struct { grow: f64, off: f64, a: f64 }{
        .{ .grow = 12, .off = 10, .a = 0.05 },
        .{ .grow = 9, .off = 8, .a = 0.06 },
        .{ .grow = 6, .off = 6, .a = 0.07 },
        .{ .grow = 3, .off = 4, .a = 0.08 },
    };
    for (shadows) |sh| {
        app.fillRound(cr, dx - sh.grow, dy - sh.grow + sh.off, dw + sh.grow * 2, dh + sh.grow * 2, 10 + sh.grow, rgb.alpha(rgb.hex(0x000000), sh.a));
    }
    app.fillRound(cr, dx, dy, dw, dh, 8, pal().card);
    app.strokeRound(cr, dx + 0.5, dy + 0.5, dw - 1, dh - 1, 8, pal().edge, 1);

    // accent icon tile
    const tile_x = dx + PAD;
    const tile_y = dy + 18;
    const tile_s: f64 = 36;
    app.fillRound(cr, tile_x, tile_y, tile_s, tile_s, 8, rgb.alpha(accent, 0.13));
    app.strokeRound(cr, tile_x + 0.5, tile_y + 0.5, tile_s - 1, tile_s - 1, 8, rgb.alpha(accent, 0.30), 1);
    app.icon(cr, icon, tile_x + tile_s / 2, tile_y + tile_s / 2, 18, accent);

    // eyebrow + title, centered as a block beside the tile
    const text_x = tile_x + tile_s + 14;
    const title_w = dx + dw - PAD - text_x;
    const eb = app.textSize(cr, F_REG11, category);
    const th = app.textSize(cr, F_BOLD18, title);
    const block_h = eb.h + 2 + th.h;
    const text_y = dy + 18 + (tile_s - block_h) / 2;
    app.text(cr, text_x, text_y, F_REG11, category, pal().dim);
    app.textElided(cr, text_x, text_y + eb.h + 2, F_BOLD18, title, pal().tx, title_w);

    app.hline(cr, dx + PAD, dy + HEADER_DIVIDER, dw - PAD * 2, pal().line);
    const by = dy + dh - FOOTER_BTN_BOTTOM_PAD - BUTTON_H;
    const footer_div_y = by - FOOTER_DIV_GAP;
    app.hline(cr, dx + PAD, footer_div_y, dw - PAD * 2, pal().line);
    return .{
        .dx = dx,
        .dy = dy,
        .dw = dw,
        .dh = dh,
        .x = dx + PAD,
        .w = dw - PAD * 2,
        .body_y = dy + BODY_TOP,
        .body_bottom = dy + dh - FOOTER_BOTTOM,
        .by = by,
        .accent = accent,
    };
}

pub fn modalButtonWidth(app: anytype, cr: ?*cairo.cairo_t, label: []const u8, bold: bool) f64 {
    const fs = app.textSize(cr, if (bold) F_BOLD13 else F_REG, label);
    return fs.w + 32;
}

pub fn modalButton(
    app: anytype,
    cr: ?*cairo.cairo_t,
    x: f64,
    y: f64,
    label: []const u8,
    style: ButtonStyle,
    enabled: bool,
    bold: bool,
    id: u32,
) f64 {
    const font: []const u8 = if (bold) F_BOLD13 else F_REG;
    const fs = app.textSize(cr, font, label);
    const bw = fs.w + 32;
    const bh = BUTTON_H;
    const hot = enabled and app.inRect(x, y, bw, bh);
    var fill = pal().btn;
    var edge = pal().edge;
    var fg = pal().tx;
    switch (style) {
        .primary => {
            if (enabled) {
                fill = pal().ac;
                fg = pal().on_ac;
            } else {
                fill = rgb.alpha(pal().tx, 0.08);
                fg = rgb.alpha(pal().dim, 0.45);
            }
        },
        .success => {
            if (enabled) {
                fill = pal().ok;
                fg = rgb.hex(0x04202E);
            } else {
                fill = rgb.alpha(pal().tx, 0.08);
                fg = rgb.alpha(pal().dim, 0.45);
            }
        },
        .danger => {
            if (enabled) {
                fill = rgb.alpha(pal().bad, if (hot) 0.24 else 0.14);
                edge = rgb.alpha(pal().bad, if (hot) 0.85 else 0.48);
                fg = pal().bad;
            } else {
                fill = rgb.alpha(pal().tx, 0.08);
                fg = rgb.alpha(pal().dim, 0.45);
            }
        },
        .secondary => {
            fill = pal().btn;
            fg = pal().tx;
            edge = if (hot) pal().ok else pal().edge;
        },
    }
    const pressed = enabled and hot and app.mouse_down;
    app.fillRound(cr, x, y, bw, bh, 8, fill);
    if (enabled and hot) {
        const overlay: Col = if (pressed)
            rgb.alpha(rgb.hex(0x000000), 0.14)
        else switch (style) {
            .secondary => rgb.alpha(pal().tx, 0.06),
            .danger => rgb.alpha(pal().bad, 0.10),
            .primary, .success => rgb.alpha(rgb.hex(0xFFFFFF), 0.17),
        };
        app.fillRound(cr, x, y, bw, bh, 8, overlay);
        if (style == .primary or style == .success) edge = rgb.alpha(rgb.hex(0xFFFFFF), if (pressed) 0.30 else 0.50);
    }
    app.strokeRound(cr, x + 0.5, y + 0.5, bw - 1, bh - 1, 8, edge, 1);
    app.text(cr, x + 16, y + (bh - fs.h) / 2 + (if (pressed) @as(f64, 1) else 0), font, label, fg);
    if (enabled and id != 0) app.register(x, y, bw, bh, id);
    return bw;
}

/// One row in a modal choice list: recessed card, accent-tinted border when
/// selected, radio indicator + label. Mirrors the main UX install cards.
pub fn drawChoiceRow(
    app: anytype,
    cr: ?*cairo.cairo_t,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    label: []const u8,
    selected: bool,
    id: u32,
) void {
    const dot: Col = if (isMatt()) pal().ok else pal().ac;
    const hot = app.inRect(x, y, w, h);
    app.fillRound(cr, x, y, w, h, 8, if (selected) rgb.alpha(dot, 0.11) else pal().bg);
    const edge: Col = if (selected)
        rgb.alpha(dot, 0.68)
    else if (hot)
        rgb.alpha(pal().tx, 0.22)
    else
        pal().edge;
    app.strokeRound(cr, x + 0.5, y + 0.5, w - 1, h - 1, 8, edge, 1);
    const cy = y + h / 2;
    cairo.cairo_set_source_rgba(cr, dot.r, dot.g, dot.b, if (selected) 1 else 0.55);
    cairo.cairo_set_line_width(cr, if (selected) 2 else 1.5);
    cairo.cairo_new_sub_path(cr);
    cairo.cairo_arc(cr, x + 18, cy, 7.5, 0, 2 * std.math.pi);
    cairo.cairo_stroke(cr);
    if (selected) {
        cairo.cairo_set_source_rgba(cr, dot.r, dot.g, dot.b, 1);
        cairo.cairo_new_sub_path(cr);
        cairo.cairo_arc(cr, x + 18, cy, 3.2, 0, 2 * std.math.pi);
        cairo.cairo_fill(cr);
    }
    const font: []const u8 = if (selected) F_BOLD13 else F_REG;
    const fs = app.textSize(cr, font, label);
    app.textElided(cr, x + 36, cy - fs.h / 2 + 1, font, label, if (selected) pal().tx else rgb.alpha(pal().tx, 0.86), w - 36 - 14);
    if (id != 0) app.register(x, y, w, h, id);
}

fn drawToggle(app: anytype, cr: ?*cairo.cairo_t, x: f64, y: f64, on: bool) void {
    app.fillRound(cr, x, y, 38, 22, 8, if (on) pal().ok else rgb.alpha(pal().tx, 0.24));
    app.strokeRound(cr, x + 0.5, y + 0.5, 37, 21, 8, pal().edge, 1);
    const cx = if (on) x + 27 else x + 11;
    cairo.cairo_set_source_rgb(cr, 1, 1, 1);
    cairo.cairo_new_sub_path(cr);
    cairo.cairo_arc(cr, cx, y + 11, 9, 0, 2 * std.math.pi);
    cairo.cairo_fill(cr);
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

const Meta = struct { category: []const u8, icon: []const u8 };

fn dialogMeta(form: *const Form, title: []const u8) Meta {
    const a = form.action;
    if (std.mem.eql(u8, a, "Donate") or std.mem.eql(u8, title, "Support This Project")) {
        return .{ .category = "SUPPORT", .icon = "star" };
    }
    if (std.mem.eql(u8, a, "Omarchy Warning")) {
        return .{ .category = "COMPATIBILITY WARNING", .icon = "notifications" };
    }
    if (std.mem.eql(u8, a, "Uninstall Complete")) {
        return .{ .category = "COMPLETE", .icon = "delete" };
    }
    if (form.confirm_danger or form.danger or std.mem.eql(u8, a, "Uninstall")) {
        return .{ .category = "CONFIRM ACTION", .icon = if (contains(title, "Delete") or contains(title, "Uninstall")) "delete" else if (contains(title, "Cancel")) "power_settings_new" else "notifications" };
    }
    if (std.mem.eql(u8, a, "Paste Link") or contains(title, "Sign-in")) {
        return .{ .category = "SIGN IN", .icon = "vpn_key" };
    }
    if (std.mem.startsWith(u8, a, "One-Click") or
        std.mem.eql(u8, title, "Use your graphics card?") or
        std.mem.eql(u8, title, "Install location") or
        std.mem.eql(u8, title, "GPU rendering backend") or
        std.mem.eql(u8, title, "Choose Wine Version") or
        std.mem.eql(u8, title, "Choose Affinity installer") or
        std.mem.eql(u8, title, "Choose the installer file"))
    {
        return .{ .category = "ONE-CLICK INSTALL", .icon = "rocket_launch" };
    }
    if (std.mem.eql(u8, a, "Base Folder") or std.mem.eql(u8, a, "Backup Location") or std.mem.eql(u8, a, "Installer Script")) {
        return .{ .category = "SETTINGS", .icon = "settings" };
    }
    if (std.mem.eql(u8, a, "Commands") or std.mem.eql(u8, a, "Commands Run")) {
        return .{ .category = "COMMANDS", .icon = "terminal" };
    }
    if (std.mem.eql(u8, a, "Download")) {
        return .{ .category = "APPS", .icon = "download" };
    }
    if (std.mem.eql(u8, a, "Update")) {
        return .{ .category = "APPS", .icon = "system_update" };
    }
    if (std.mem.eql(u8, a, "View Thanks")) {
        return .{ .category = "THANKS", .icon = "star" };
    }
    if (std.mem.eql(u8, a, "Set Windows 11 + Renderer") or
        std.mem.eql(u8, a, "Set Up") or std.mem.eql(u8, a, "Choose") or
        std.mem.eql(u8, a, "Adjust") or contains(title, "Renderer") or
        contains(title, "Graphics") or contains(title, "graphics"))
    {
        return .{ .category = "SETUP", .icon = "display_settings" };
    }
    if (std.mem.eql(u8, a, "Protection") or std.mem.eql(u8, a, "Unprotect") or std.mem.eql(u8, a, "Release Lock")) {
        return .{ .category = "MANAGE INSTALL", .icon = "lock" };
    }
    if (std.mem.eql(u8, a, "Back Up") or std.mem.eql(u8, a, "Manage Backups") or std.mem.eql(u8, a, "Snapshots")) {
        return .{ .category = "MANAGE INSTALL", .icon = "layers" };
    }
    if (std.mem.eql(u8, a, "Find Installs") or std.mem.eql(u8, a, "First Run") or std.mem.eql(u8, a, "First Run Pick")) {
        return .{ .category = "MANAGE INSTALL", .icon = "search" };
    }
    if (std.mem.eql(u8, a, "Clean") or std.mem.eql(u8, a, "Forget")) {
        return .{ .category = "MANAGE INSTALL", .icon = "delete" };
    }
    if (std.mem.eql(u8, a, "New Install") or std.mem.eql(u8, a, "Install") or
        std.mem.eql(u8, a, "Custom Install") or std.mem.eql(u8, a, "Kept Installer") or
        std.mem.startsWith(u8, a, "Install") or contains(title, "Install"))
    {
        return .{ .category = "MANAGE INSTALL", .icon = "install_desktop" };
    }
    if (std.mem.eql(u8, a, "Set Up Wine") or std.mem.eql(u8, a, "Switch") or std.mem.eql(u8, a, "Switch Wine Version")) {
        return .{ .category = "SETUP", .icon = "component" };
    }
    if (std.mem.eql(u8, a, "Configure") or std.mem.eql(u8, a, "Clone") or
        std.mem.eql(u8, a, "Rename / Move") or std.mem.eql(u8, a, "Copy Settings") or
        std.mem.eql(u8, a, "Make Default") or std.mem.eql(u8, a, "Default Offer") or
        std.mem.eql(u8, a, "End Them") or std.mem.eql(u8, a, "Exit"))
    {
        return .{ .category = "MANAGE INSTALL", .icon = if (std.mem.eql(u8, a, "Exit")) "power_settings_new" else "settings" };
    }
    return .{ .category = "AFFINITY ON LINUX", .icon = "widgets" };
}

fn dialogAccent(form: *const Form) Col {
    if (std.mem.eql(u8, form.action, "Uninstall Complete")) return pal().ok;
    if (form.confirm_danger or form.danger or std.mem.eql(u8, form.action, "Uninstall")) return pal().bad;
    return pal().ac;
}

fn regBody(app: anytype, chrome: Chrome, x: f64, y: f64, w: f64, h: f64, id: u32) void {
    if (id == 0) return;
    const y0 = @max(y, chrome.body_y);
    const y1 = @min(y + h, chrome.body_bottom);
    if (y1 <= y0) return;
    app.register(x, y0, w, y1 - y0, id);
}

pub fn drawDialog(app: anytype, cr: ?*cairo.cairo_t, fw: f64, fh: f64) void {
    const form = app.dlg_form orelse return;
    const dw: f64 = MODAL_W;
    const title = dlgTitle(app);
    // measure dialog height from elems; tall forms scroll inside the body
    var content_h: f64 = 0;
    for (form.elems) |el| content_h += elemH(app, cr, dw, el);
    const eh = BODY_TOP + FOOTER_BOTTOM + content_h;
    const max_dh = @max(240, fh - 32);
    const dh = @min(eh, max_dh);
    const avail_h = @max(0, dh - BODY_TOP - FOOTER_BOTTOM);
    const scroll_max = @max(0, content_h - avail_h);
    app.dlg_scroll_max = scroll_max;
    const scroll = std.math.clamp(app.dlg_scroll, 0, scroll_max);
    app.dlg_scroll = scroll;
    const meta = dialogMeta(form, title);
    const accent = dialogAccent(form);
    const chrome = modalFrame(app, cr, fw, fh, dw, dh, title, meta.icon, meta.category, accent);
    const x = chrome.x;
    const w = chrome.w;

    // clip the scrolling body between the header and the footer divider
    cairo.cairo_save(cr);
    cairo.cairo_rectangle(cr, chrome.dx + 1, chrome.body_y - 4, chrome.dw - 2, (chrome.body_bottom - chrome.body_y) + 8);
    cairo.cairo_clip(cr);

    var y = chrome.body_y - scroll;
    for (form.elems, 0..) |el, ei| {
        switch (el.kind) {
            .p => {
                if (el.text.len > 0) {
                    _ = app.textWrap(cr, x, y, w, F_REG, el.text, rgb.alpha(pal().tx, 0.84));
                }
                y += paraHeight(app, cr, dw, el.text);
            },
            .gpu => {
                // auto-detected graphics, the same data the GPU step logs
                if (el.text.len > 0) {
                    const lh = app.textSize(cr, F_REG11, el.text).h;
                    app.text(cr, x, y, F_REG11, el.text, pal().dim);
                    y += lh + 6;
                }
                const info = app.gpu_info[0..app.gpu_info_len];
                const ih_: f64 = 44;
                app.fillRound(cr, x, y, w, ih_, 8, pal().bg);
                app.strokeRound(cr, x + 0.5, y + 0.5, w - 1, ih_ - 1, 8, pal().edge, 1);
                const ocl_ok = std.mem.indexOf(u8, info, "OpenCL: none") == null;
                const dotc: Col = if (ocl_ok) pal().ok else pal().dim;
                if (ocl_ok) {
                    cairo.cairo_set_source_rgba(cr, dotc.r, dotc.g, dotc.b, 0.16);
                    cairo.cairo_new_sub_path(cr);
                    cairo.cairo_arc(cr, x + 20, y + ih_ / 2, 7, 0, 2 * std.math.pi);
                    cairo.cairo_fill(cr);
                }
                cairo.cairo_set_source_rgba(cr, dotc.r, dotc.g, dotc.b, if (ocl_ok) 1 else 0.6);
                cairo.cairo_new_sub_path(cr);
                cairo.cairo_arc(cr, x + 20, y + ih_ / 2, 3.5, 0, 2 * std.math.pi);
                cairo.cairo_fill(cr);
                // elide the end if it will not fit
                var tbuf: [160]u8 = undefined;
                var info_v = info;
                const max_w = w - 36 - 14;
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
                const ifs = app.textSize(cr, F_REG, info_v);
                app.text(cr, x + 34, y + (ih_ - ifs.h) / 2 + 1, F_REG, info_v, pal().tx);
                y += ih_ + 12;
            },
            .radio => {
                if (el.text.len > 0) {
                    app.text(cr, x, y, F_BOLD13, el.text, pal().tx);
                    y += labelHeight(app, cr);
                }
                for (el.opts, 0..) |opt, oi| {
                    const selr = app.dlg_sel[@min(ei, app.dlg_sel.len - 1)] == oi;
                    const cid = ID_DLG_ELEM0 + @as(u32, @intCast(ei * 16 + @as(usize, @intCast(oi))));
                    drawChoiceRow(app, cr, x, y, w, CHOICE_H, opt, selr, 0);
                    regBody(app, chrome, x, y, w, CHOICE_H, cid);
                    y += CHOICE_H;
                    if (oi + 1 < el.opts.len) y += CHOICE_GAP;
                }
                y += 6;
            },
            .checks => {
                for (el.opts, 0..) |opt, ci| {
                    const gi = ei * 4 + @as(usize, @intCast(ci));
                    const onc = app.dlg_checks[@min(gi, app.dlg_checks.len - 1)];
                    const row_h = checkRowH(app, cr, dw, opt);
                    const hot = app.inRect(x, y, w, row_h);
                    app.fillRound(cr, x, y, w, row_h, 8, pal().bg);
                    const edge: Col = if (onc)
                        rgb.alpha(pal().ok, 0.45)
                    else if (hot)
                        rgb.alpha(pal().tx, 0.22)
                    else
                        pal().edge;
                    app.strokeRound(cr, x + 0.5, y + 0.5, w - 1, row_h - 1, 8, edge, 1);
                    _ = app.textWrap(cr, x + 14, y + 7, w - 78, F_REG, opt, pal().tx);
                    drawToggle(app, cr, x + w - 14 - 38, y + (row_h - 22) / 2, onc);
                    regBody(app, chrome, x, y, w, row_h, ID_DLG_ELEM0 + 256 + @as(u32, @intCast(gi)));
                    y += row_h + CHECK_GAP;
                }
                y += 4;
            },
            .text, .file => {
                const ti = @min(ei, app.dlg_texts.len - 1);
                const val = app.dlg_texts[ti][0..app.dlg_text_lens[ti]];
                if (el.text.len > 0) {
                    app.text(cr, x, y, F_BOLD13, el.text, pal().tx);
                    y += labelHeight(app, cr);
                }
                const is_file = el.kind == .file;
                const browse_w: f64 = if (is_file) 84 else 0;
                const gap: f64 = if (is_file) 8 else 0;
                const box_w = w - (if (is_file) browse_w + gap else 0);
                const focused = app.dlg_focus_text == @as(i32, @intCast(ei));
                app.fillRound(cr, x, y, box_w, FIELD_H, 8, pal().bg);
                app.strokeRound(cr, x + 0.5, y + 0.5, box_w - 1, FIELD_H - 1, 8, if (focused) pal().ac else pal().edge, 1);
                regBody(app, chrome, x, y, box_w, FIELD_H, ID_DLG_TEXT0 + @as(u32, @intCast(ti)));
                const line_h = app.textSize(cr, F_REG, "Ag").h;
                const text_y = y + (FIELD_H - line_h) / 2 + 1;
                var caret_x: ?f64 = null;
                if (val.len > 0) {
                    const max_w = box_w - 24;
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
                        app.text(cr, x + 12, text_y, F_REG, shown, pal().tx);
                        const sw = app.textSize(cr, F_REG, shown).w;
                        if (sw <= max_w) caret_x = x + 12 + sw + 1;
                    } else {
                        // free-text values (URLs, names) show the start with
                        // a trailing ellipsis instead of the filename-style tail
                        const tw = app.textSize(cr, F_REG, val).w;
                        if (tw <= max_w) {
                            app.text(cr, x + 12, text_y, F_REG, val, pal().tx);
                            caret_x = x + 12 + tw + 1;
                        } else {
                            app.textElided(cr, x + 12, text_y, F_REG, val, pal().tx, max_w);
                        }
                    }
                } else {
                    caret_x = x + 12;
                }
                if (focused and app.caret_blink_on) {
                    if (caret_x) |cx| {
                        const caret_y = y + (FIELD_H - line_h) / 2;
                        cairo.cairo_set_source_rgba(cr, pal().ac.r, pal().ac.g, pal().ac.b, 0.95);
                        cairo.cairo_rectangle(cr, cx, caret_y, 1.5, line_h);
                        cairo.cairo_fill(cr);
                    }
                }
                if (is_file) {
                    const bxx = x + box_w + gap;
                    const bf = app.textSize(cr, F_REG, "Browse");
                    const hot = app.inRect(bxx, y, browse_w, FIELD_H);
                    app.fillRound(cr, bxx, y, browse_w, FIELD_H, 8, pal().btn);
                    app.strokeRound(cr, bxx + 0.5, y + 0.5, browse_w - 1, FIELD_H - 1, 8, if (hot) pal().ok else pal().edge, 1);
                    app.text(cr, bxx + (browse_w - bf.w) / 2, y + (FIELD_H - bf.h) / 2 + 1, F_REG, "Browse", pal().tx);
                    regBody(app, chrome, bxx, y, browse_w, FIELD_H, ID_DLG_BROWSE0 + @as(u32, @intCast(ti)));
                }
                y += FIELD_H + 10;
            },
            .select => {
                const fsel = app.textSize(cr, F_REG, el.opts[0]);
                app.fillRound(cr, x, y, w, FIELD_H, 8, pal().bg);
                app.strokeRound(cr, x + 0.5, y + 0.5, w - 1, FIELD_H - 1, 8, pal().edge, 1);
                app.text(cr, x + 12, y + (FIELD_H - fsel.h) / 2 + 1, F_REG, el.opts[0], pal().tx);
                cairo.cairo_set_source_rgba(cr, pal().dim.r, pal().dim.g, pal().dim.b, 1);
                cairo.cairo_set_line_width(cr, 1.5);
                const cxm = x + w - 18;
                const cym = y + FIELD_H / 2;
                cairo.cairo_move_to(cr, cxm - 5, cym - 2.5);
                cairo.cairo_line_to(cr, cxm, cym + 2.5);
                cairo.cairo_line_to(cr, cxm + 5, cym - 2.5);
                cairo.cairo_stroke(cr);
                y += FIELD_H + 10;
            },
            .slider => {
                if (el.text.len > 0) {
                    app.text(cr, x, y, F_BOLD13, el.text, pal().tx);
                    y += labelHeight(app, cr);
                }
                const track_y = y;
                const si = @min(ei, app.dlg_sliders.len - 1);
                app.dlg_slider_x[si] = x;
                app.dlg_slider_w[si] = w;
                const val = app.dlg_sliders[si];
                const frac = @as(f64, @floatFromInt(val - 96)) / @as(f64, @floatFromInt(480 - 96));
                app.fillRound(cr, x, track_y + 7, w, 6, 3, pal().btn);
                app.fillRound(cr, x, track_y + 7, w * frac, 6, 3, pal().ac);
                const thumb_x = x + w * frac;
                cairo.cairo_set_source_rgb(cr, 1, 1, 1);
                cairo.cairo_new_sub_path(cr);
                cairo.cairo_arc(cr, thumb_x, track_y + 10, 9, 0, 2 * std.math.pi);
                cairo.cairo_fill(cr);
                cairo.cairo_set_source_rgba(cr, pal().ac.r, pal().ac.g, pal().ac.b, 0.85);
                cairo.cairo_set_line_width(cr, 1.5);
                cairo.cairo_new_sub_path(cr);
                cairo.cairo_arc(cr, thumb_x, track_y + 10, 9, 0, 2 * std.math.pi);
                cairo.cairo_stroke(cr);
                const pct = (val * 100) / 96;
                var vbuf: [48]u8 = undefined;
                const vtxt = std.fmt.bufPrint(&vbuf, "DPI: {d} ({d}%)", .{ val, pct }) catch "";
                app.text(cr, x, track_y + 24, F_REG, vtxt, pal().dim);
                regBody(app, chrome, x, track_y - 4, w, 30, ID_DLG_SLIDER0 + @as(u32, @intCast(si)));
                y += 47;
            },
            .buttons => {
                const donate = std.mem.eql(u8, form.action, "Donate") or std.mem.eql(u8, title, "Support This Project");
                var bx = x;
                if (donate) {
                    const gap: f64 = 10;
                    const bw = (w - gap) / 2;
                    for (el.opts) |ob| {
                        const fs2 = app.textSize(cr, F_BOLD13, ob);
                        const hot = app.inRect(bx, y, bw, BUTTON_H);
                        const pressed = hot and app.mouse_down;
                        app.fillRound(cr, bx, y, bw, BUTTON_H, 8, pal().ac);
                        if (hot) app.fillRound(cr, bx, y, bw, BUTTON_H, 8, if (pressed) rgb.alpha(rgb.hex(0x000000), 0.15) else rgb.alpha(rgb.hex(0xFFFFFF), 0.18));
                        const ring: Col = if (pressed)
                            rgb.alpha(pal().on_ac, 0.45)
                        else if (hot)
                            rgb.alpha(rgb.hex(0xFFFFFF), 0.55)
                        else
                            pal().edge;
                        app.strokeRound(cr, bx + 0.5, y + 0.5, bw - 1, BUTTON_H - 1, 8, ring, 1);
                        app.text(cr, bx + (bw - fs2.w) / 2, y + (BUTTON_H - fs2.h) / 2 + (if (pressed) @as(f64, 1) else 0), F_BOLD13, ob, pal().on_ac);
                        if (app.dlg_ob_count < app.dlg_ob_labels.len) {
                            app.dlg_ob_labels[app.dlg_ob_count] = ob;
                            regBody(app, chrome, bx, y, bw, BUTTON_H, ID_DLG_OB0 + @as(u32, @intCast(app.dlg_ob_count)));
                            app.dlg_ob_count += 1;
                        }
                        bx += bw + gap;
                    }
                } else {
                    for (el.opts) |ob| {
                        const fs2 = app.textSize(cr, F_REG, ob);
                        const bw = fs2.w + 28;
                        const hot = app.inRect(bx, y, bw, BUTTON_H);
                        const pressed = hot and app.mouse_down;
                        app.fillRound(cr, bx, y, bw, BUTTON_H, 8, pal().btn);
                        if (hot) app.fillRound(cr, bx, y, bw, BUTTON_H, 8, if (pressed) rgb.alpha(rgb.hex(0x000000), 0.12) else rgb.alpha(pal().tx, 0.07));
                        app.strokeRound(cr, bx + 0.5, y + 0.5, bw - 1, BUTTON_H - 1, 8, if (hot) pal().ok else pal().edge, 1);
                        app.text(cr, bx + 14, y + (BUTTON_H - fs2.h) / 2 + (if (pressed) @as(f64, 1) else 0), F_REG, ob, pal().tx);
                        if (app.dlg_ob_count < app.dlg_ob_labels.len) {
                            app.dlg_ob_labels[app.dlg_ob_count] = ob;
                            regBody(app, chrome, bx, y, bw, BUTTON_H, ID_DLG_OB0 + @as(u32, @intCast(app.dlg_ob_count)));
                            app.dlg_ob_count += 1;
                        }
                        bx += bw + 6;
                    }
                }
                y += BUTTON_H + 10;
            },
        }
    }
    cairo.cairo_restore(cr);

    if (scroll_max > 0) {
        const track_x = chrome.dx + chrome.dw - 10;
        const track_y = chrome.body_y;
        const track_h = chrome.body_bottom - chrome.body_y;
        app.fillRound(cr, track_x, track_y, 4, track_h, 2, rgb.alpha(pal().tx, 0.06));
        const vis_frac = @min(1.0, avail_h / @max(1.0, content_h));
        const thumb_h = @max(28, track_h * vis_frac);
        const travel = @max(1, track_h - thumb_h);
        const thumb_y = track_y + travel * (scroll / scroll_max);
        app.fillRound(cr, track_x, thumb_y, 4, thumb_h, 2, rgb.alpha(pal().ac, 0.55));
    }

    // footer actions (right aligned; donate has a single Close)
    if (std.mem.eql(u8, form.action, "Donate") or std.mem.eql(u8, title, "Support This Project")) {
        const cw = modalButtonWidth(app, cr, "Close", false);
        _ = modalButton(app, cr, chrome.dx + chrome.dw - PAD - cw, chrome.by, "Close", .secondary, true, false, ID_DLG_CANCEL);
        return;
    }
    const ok_label = if (form.confirm_label.len > 0) form.confirm_label else "Continue";
    const agree_needed = form.danger;
    const agree_base = firstCheckBase(app, form);
    const agreed = !agree_needed or app.dlg_checks[@min(agree_base, app.dlg_checks.len - 1)];
    const success = std.mem.eql(u8, form.action, "Uninstall Complete");
    const ok_style: ButtonStyle = if (form.confirm_danger) .danger else if (success) .success else .primary;
    const ok_bold = ok_style == .danger or ok_style == .primary or ok_style == .success;
    const okw = modalButtonWidth(app, cr, ok_label, ok_bold);
    var bx = chrome.dx + chrome.dw - PAD;
    bx -= okw;
    _ = modalButton(app, cr, bx, chrome.by, ok_label, ok_style, agreed, ok_bold, ID_DLG_OK);
    if (form.single_action) return;
    bx -= 8;
    const now = modalButtonWidth(app, cr, "Cancel", false);
    bx -= now;
    _ = modalButton(app, cr, bx, chrome.by, "Cancel", .secondary, true, false, ID_DLG_CANCEL);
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
        .p => paraHeight(app, cr, dw, el.text),
        .radio => (if (el.text.len > 0) labelHeight(app, cr) else 0) +
            @as(f64, @floatFromInt(el.opts.len)) * CHOICE_H +
            (if (el.opts.len > 1) @as(f64, @floatFromInt(el.opts.len - 1)) * CHOICE_GAP else 0) + 6,
        .checks => blk: {
            var h: f64 = 4;
            for (el.opts) |opt| h += checkRowH(app, cr, dw, opt) + CHECK_GAP;
            break :blk h;
        },
        .text, .file => (if (el.text.len > 0) labelHeight(app, cr) else 0) + FIELD_H + 10,
        .select => FIELD_H + 10,
        .slider => (if (el.text.len > 0) labelHeight(app, cr) else 0) + 47,
        .buttons => BUTTON_H + 10,
        // A detected-graphics label sits above the info card; include its
        // measured line height so the dialog reserves room and nothing
        // overlaps the card text.
        .gpu => if (el.text.len > 0)
            app.textSize(cr, F_REG11, el.text).h + 6 + 44 + 12
        else
            44 + 12,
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
