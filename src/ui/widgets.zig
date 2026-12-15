//! Low-level cairo/pango drawing primitives and hit registration.

//! Affinity on Linux — native GUI (cairo/pango vector UI, vendored m3 helpers).
//!
//! Design source: mockups/affinity-ux-mockup.html (the "matt" theme):
//! deep purple surfaces, gold primary, cyan positive. Header bar, icon rail,
//! row-card pages, Status & Log footer card, modal dialogs. All CPU rendering
//! (cairo rasterizes into our XImage buffer; XPutImage presents it).

const std = @import("std");
const cairo = @import("cairoc");
const layout = @import("../text/layout.zig");
const svg = @import("../ux/shared/svg_icons.zig");
const helpers = @import("../desktop_shell/shared/cairo_helpers.zig");
const x11 = @import("x11sw.zig");
const distro_mod = @import("../platform/distro.zig");
const gpu_mod = @import("../platform/gpu.zig");
const task_mod = @import("../core/task.zig");
const plans_mod = @import("../core/plans.zig");
const provision = @import("../wine/provision.zig");
const platform_process = @import("../platform/process.zig");
const manager_ctx = @import("../manager/ctx.zig");
const manager_settings = @import("../manager/settings.zig");
const manager_commands = @import("../manager/commands.zig");
const manager_desktopentry = @import("../manager/desktopentry.zig");
const manager_backups = @import("../manager/backups.zig");
const applog = @import("../core/applog.zig");
const manager_oplock = @import("../manager/oplock.zig");
const manager_prefixlog = @import("../manager/prefixlog.zig");
const manager_hoststate = @import("../manager/hoststate.zig");
const manager_prefsseed = @import("../manager/prefsseed.zig");

const theme = @import("theme.zig");
const types = @import("types.zig");
const forms = @import("forms.zig");

pub const Page = types.Page;
pub const WindowCmd = types.WindowCmd;
pub const PAGE_NAMES = types.PAGE_NAMES;
const PAGE_ICONS = types.PAGE_ICONS;
pub const Palette = theme.Palette;
pub const PALETTES = theme.PALETTES;
const Col = theme.Col;
const rgb = theme.rgb;
const F_REG = theme.F_REG;
const F_REG12 = theme.F_REG12;
const F_REG11 = theme.F_REG11;
const F_BOLD13 = theme.F_BOLD13;
const F_BOLD15 = theme.F_BOLD15;
const F_BOLD22 = theme.F_BOLD22;
const F_BOLD18 = theme.F_BOLD18;
const CORNER_RADIUS = theme.CORNER_RADIUS;
const WINDOW_RADIUS = theme.WINDOW_RADIUS;
const pal = theme.pal;
const isMatt = theme.isMatt;

const BtnKind = forms.BtnKind;
const Action = forms.Action;
const Hit = forms.Hit;
const ElemKind = forms.ElemKind;
const Elem = forms.Elem;
const Form = forms.Form;
const E = forms.E;
const FORMS = forms.FORMS;
const oc_gpu_form = forms.oc_gpu_form;
const oc_backend_form = forms.oc_backend_form;
const oc_wine_form = forms.oc_wine_form;
const oc_installer_form = forms.oc_installer_form;
const oc_file_form = forms.oc_file_form;
const donate_form = forms.donate_form;
const first_run_form = forms.first_run_form;
const RowSpec = forms.RowSpec;
const ColCard = forms.ColCard;
const pages = @import("pages.zig");
const dialogs = @import("dialogs.zig");
const overlays = @import("overlays.zig");
const components = @import("components.zig");
const chrome = @import("shell.zig");
const input_mod = @import("input.zig");
const dialog_actions = @import("dialog_actions.zig");
const platform_actions = @import("platform_actions.zig");
const flows = @import("flows.zig");
const actions = @import("actions.zig");

// ---------------------------------------------------------------- ids ---
const ID_PAGE0: u32 = 100;
const ID_DONATE: u32 = 110;
const ID_NEW_INSTALL: u32 = 111;
const ID_ONE_CLICK: u32 = 112;
const ID_ACTION0: u32 = 200; // row action buttons (dynamic)
const ID_SEG0: u32 = 1000;
const ID_CHECK0: u32 = 2000;
const ID_DLG_ELEM0: u32 = 3000;
const ID_DLG_CANCEL: u32 = 3900;
const ID_DLG_OK: u32 = 3901;
const ID_TXT_PLUS: u32 = 3910;
const ID_TXT_RESET: u32 = 3911;
const ID_TXT_MINUS: u32 = 3912;
const ID_DLG_OB0: u32 = 3950; // dialog .ob sim buttons
const ID_DLG_BROWSE0: u32 = 3960; // dialog file Browse buttons (elem index)
const ID_DLG_SLIDER0: u32 = 3970; // dialog slider tracks (elem index)
const ID_DLG_TEXT0: u32 = 3990; // dialog text/file boxes (elem index)
const ID_INST0: u32 = 4500; // install radio rows
const ID_THEME_SEL: u32 = 4600; // Settings theme select
const ID_THEME_OPT0: u32 = 4610; // theme dropdown options
const ID_CLOSE_WIN: u32 = 4601; // red traffic light
const ID_MIN_WIN: u32 = 4602; // yellow traffic light
const ID_MAX_WIN: u32 = 4603; // green traffic light
const ID_PROMPT0: u32 = 4700; // engine prompt choice rows
const ID_PROMPT_OK: u32 = 4710;
const ID_PROMPT_CANCEL: u32 = 4711;




pub fn fillRound(app: anytype, cr: ?*cairo.cairo_t, x: f64, y: f64, w: f64, h: f64, r: f64, c: Col) void {
        _ = app;
        helpers.roundedRect(cr, x, y, w, h, cornerRadius(r));
        cairo.cairo_set_source_rgba(cr, c.r, c.g, c.b, c.a);
        cairo.cairo_fill(cr);
    }

pub fn strokeRound(app: anytype, cr: ?*cairo.cairo_t, x: f64, y: f64, w: f64, h: f64, r: f64, c: Col, width: f64) void {
        _ = app;
        helpers.roundedRect(cr, x, y, w, h, cornerRadius(r));
        cairo.cairo_set_source_rgba(cr, c.r, c.g, c.b, c.a);
        cairo.cairo_set_line_width(cr, width);
        cairo.cairo_stroke(cr);
    }

pub fn hline(app: anytype, cr: ?*cairo.cairo_t, x: f64, y: f64, w: f64, c: Col) void {
        _ = app;
        cairo.cairo_set_source_rgba(cr, c.r, c.g, c.b, c.a);
        cairo.cairo_set_line_width(cr, 1);
        cairo.cairo_move_to(cr, x, y + 0.5);
        cairo.cairo_line_to(cr, x + w, y + 0.5);
        cairo.cairo_stroke(cr);
    }

pub fn text(app: anytype, cr: ?*cairo.cairo_t, x: f64, y: f64, font: []const u8, s: []const u8, c: Col) void {
        _ = app;
        var l = layout.Layout.createForCairo(cr);
        defer l.destroy();
        l.setText(s);
        l.setFont(font);
        cairo.cairo_set_source_rgba(cr, c.r, c.g, c.b, c.a);
        cairo.cairo_move_to(cr, x, y);
        l.show(cr);
    }

pub fn textElided(app: anytype, cr: ?*cairo.cairo_t, x: f64, y: f64, font: []const u8, s: []const u8, c: Col, max_w: f64) void {
        _ = app;
        if (max_w <= 0) return;
        var l = layout.Layout.createForCairo(cr);
        defer l.destroy();
        l.setText(s);
        l.setFont(font);
        l.setWidthUnits(@intFromFloat(max_w * layout.PANGO_SCALE));
        l.setWrap(layout.WRAP_WORD_CHAR);
        l.setSingleParagraph(true);
        l.setEllipsize(layout.ELLIPSIZE_END);
        cairo.cairo_set_source_rgba(cr, c.r, c.g, c.b, c.a);
        cairo.cairo_move_to(cr, x, y);
        l.show(cr);
    }

pub const Size = struct { w: f64, h: f64 };

pub fn textSize(app: anytype, cr: ?*cairo.cairo_t, font: []const u8, s: []const u8) Size {
        _ = app;
        var l = layout.Layout.createForCairo(cr);
        defer l.destroy();
        l.setText(s);
        l.setFont(font);
        const ps = l.pixelSize();
        return .{ .w = @floatFromInt(ps.w), .h = @floatFromInt(ps.h) };
    }

pub fn icon(app: anytype, cr: ?*cairo.cairo_t, name: []const u8, cx: f64, cy: f64, px: f64, c: Col) void {
        _ = app;
        _ = svg.draw(cr, name, cx, cy, px, c.r, c.g, c.b, c.a, false);
    }

pub fn textWrap(app: anytype, cr: ?*cairo.cairo_t, x: f64, y: f64, w: f64, font: []const u8, s: []const u8, c: Col) f64 {
        _ = app;
        var l = layout.Layout.createForCairo(cr);
        defer l.destroy();
        l.setText(s);
        l.setFont(font);
        l.setWidthUnits(@intFromFloat(w * layout.PANGO_SCALE));
        // WORD_CHAR also breaks long unbreakable paths/commands/URLs instead
        // of letting them spill out of their card or pane.
        l.setWrap(layout.WRAP_WORD_CHAR);
        const ps = l.pixelSize();
        cairo.cairo_set_source_rgba(cr, c.r, c.g, c.b, c.a);
        cairo.cairo_move_to(cr, x, y);
        l.show(cr);
        return @floatFromInt(ps.h);
    }

pub fn textWrapH(app: anytype, cr: ?*cairo.cairo_t, w: f64, font: []const u8, s: []const u8) f64 {
        _ = app;
        var l = layout.Layout.createForCairo(cr);
        defer l.destroy();
        l.setText(s);
        l.setFont(font);
        l.setWidthUnits(@intFromFloat(w * layout.PANGO_SCALE));
        l.setWrap(layout.WRAP_WORD_CHAR);
        const ps = l.pixelSize();
        return @floatFromInt(ps.h);
    }

pub fn navIcon(app: anytype, cr: ?*cairo.cairo_t, icon_key: []const u8, cx: f64, cy: f64, px: f64, c: Col) void {
        _ = app;
        _ = svg.draw(cr, icon_key, cx, cy, px, c.r, c.g, c.b, c.a, false);
    }

pub fn button(app: anytype, cr: ?*cairo.cairo_t, x: f64, y: f64, label: []const u8, kind: BtnKind, id: u32) f64 {
        const bh: f64 = 30;
        const fs = app.textSize(cr, if (kind == .primary or kind == .pc) F_BOLD13 else F_REG, label);
        const hovered = app.inRect(x, y, fs.w + 28, bh);
        const bw = fs.w + 28;
        // .pc (hero primary): ok-coloured fill with dark text — the mockup's
        // `button.pc`; plain primary keeps the accent gold
        const fill: Col = switch (kind) {
            .primary => pal().ac,
            .pc => pal().ok,
            else => pal().btn,
        };
        const tcol: Col = switch (kind) {
            .primary => pal().on_ac,
            .pc => rgb.hex(0x04202E),
            .danger => pal().bad,
            else => pal().tx,
        };
        app.fillRound(cr, x, y, bw, bh, bh / 2, fill);
        // every button carries the --edge ring; hover turns it cyan (not on primary/pc)
        const ring: Col = if (!hovered) pal().edge else if (kind == .primary or kind == .pc) pal().edge else pal().ok;
        app.strokeRound(cr, x + 0.5, y + 0.5, bw - 1, bh - 1, bh / 2, ring, 1);
        app.text(cr, x + 14, y + (bh - fs.h) / 2, if (kind == .primary or kind == .pc) F_BOLD13 else F_REG, label, tcol);
        app.register(x, y, bw, bh, id);
        if (id >= ID_ACTION0 and id < ID_SEG0) {
            if (app.action_count < app.actions.len) {
                app.actions[app.action_count] = .{ .label = label, .row = app.current_row };
                app.action_count += 1;
            }
        }
        return bw;
    }

pub fn toggle(app: anytype, cr: ?*cairo.cairo_t, x: f64, y: f64, on: bool, id: u32) void {
        const w: f64 = 38;
        const h: f64 = 22;
        app.fillRound(cr, x, y, w, h, h / 2, if (on) pal().ok else rgb.alpha(pal().tx, 0.30));
        app.strokeRound(cr, x + 0.5, y + 0.5, w - 1, h - 1, h / 2, pal().edge, 1);
        const kx = if (on) x + w - 20 else x + 2;
        cairo.cairo_set_source_rgb(cr, 1, 1, 1);
        cairo.cairo_arc(cr, kx + 9, y + h / 2, 9, 0, 2 * std.math.pi);
        cairo.cairo_fill(cr);
        app.register(x, y, w, h, id);
    }

pub fn seg(app: anytype, cr: ?*cairo.cairo_t, x: f64, y: f64, opts: []const []const u8, sel_idx: usize, base_id: u32) f64 {
        const seg_h: f64 = 32;
        var total: f64 = 6;
        for (opts) |o| total += app.textSize(cr, F_REG, o).w + 28;
        app.fillRound(cr, x, y, total, seg_h, seg_h / 2, pal().btn);
        app.strokeRound(cr, x + 0.5, y + 0.5, total - 1, seg_h - 1, seg_h / 2, pal().edge, 1);
        var px = x + 3;
        for (opts, 0..) |o, i| {
            const ow = app.textSize(cr, F_REG, o).w + 28;
            const on = i == sel_idx;
            if (on) app.fillRound(cr, px, y + 3, ow, seg_h - 6, (seg_h - 6) / 2, pal().ac);
            const fs = app.textSize(cr, F_REG, o);
            app.text(cr, px + 14, y + 3 + (seg_h - 6 - fs.h) / 2, if (on) F_BOLD13 else F_REG, o, if (on) pal().on_ac else pal().dim);
            app.register(px, y + 3, ow, seg_h - 6, base_id + @as(u32, @intCast(i)));
            px += ow;
        }
        return total;
    }

pub fn register(app: anytype, x: f64, y: f64, w: f64, h: f64, id: u32) void {
        if (app.hit_count < app.hits.len) {
            app.hits[app.hit_count] = .{ .x = x, .y = y, .w = w, .h = h, .id = id };
            app.hit_count += 1;
        }
    }

pub fn inRect(app: anytype, x: f64, y: f64, w: f64, h: f64) bool {
        return app.mouse_x >= x and app.mouse_x <= x + w and app.mouse_y >= y and app.mouse_y <= y + h;
    }

pub fn cornerRadius(r: f64) f64 {
    return @min(r, CORNER_RADIUS);
}

