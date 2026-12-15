//! Main content frame, header, navigation rail, and Status & Log footer.

const std = @import("std");
const cairo = @import("cairoc");
const theme = @import("theme.zig");
const types = @import("types.zig");
const pages = @import("pages.zig");
const helpers = @import("../desktop_shell/shared/cairo_helpers.zig");

const F_BOLD15 = theme.F_BOLD15;
const F_BOLD18 = theme.F_BOLD18;
const F_REG = theme.F_REG;
const F_REG12 = theme.F_REG12;
const F_REG11 = theme.F_REG11;
const F_BOLD13 = theme.F_BOLD13;
const F_BOLD22 = theme.F_BOLD22;
const Col = theme.Col;
const rgb = theme.rgb;
const pal = theme.pal;
const isMatt = theme.isMatt;
const CORNER_RADIUS = theme.CORNER_RADIUS;
const PAGE_NAMES = types.PAGE_NAMES;
const PAGE_ICONS = types.PAGE_ICONS;

const ID_DLG_CANCEL: u32 = 3900;
const ID_TXT_PLUS: u32 = 3910;
const ID_TXT_RESET: u32 = 3911;
const ID_TXT_MINUS: u32 = 3912;
const ID_CLOSE_WIN: u32 = 4601;
const ID_MIN_WIN: u32 = 4602;
const ID_MAX_WIN: u32 = 4603;
const ID_PAGE0: u32 = 100;
const ID_DONATE: u32 = 110;
const ID_NEW_INSTALL: u32 = 111;
const ID_ONE_CLICK: u32 = 112;
const HEADER_H: f64 = 48;

    /// Scrollable card content inside the main panel.
pub fn drawContent(app: anytype, cr: ?*cairo.cairo_t, fw: f64, fh: f64) void {
        const m = mainRect(app, fw, fh);
        const has_footer = app.page == .setup;
        const f = footerRect(app, fw, fh);
        const cx = m[0] + 16;
        const cw = m[2] - 32;
        const ctop = m[1] + 16;
        app.fillRound(cr, m[0], m[1], m[2], m[3], 16, pal().bg);
        app.strokeRound(cr, m[0] + 0.5, m[1] + 0.5, m[2] - 1, m[3] - 1, 16, pal().edge, 1);

        cairo.cairo_save(cr);
        helpers.roundedRect(cr, m[0], m[1], m[2], m[3], CORNER_RADIUS);
        cairo.cairo_clip(cr);

        const name = PAGE_NAMES[@intFromEnum(app.page)];
        const title = if (app.page == .troubleshoot) "Troubleshooting" else name;
        var y: f64 = ctop - app.scroll[@intFromEnum(app.page)] + 4;
        const fs = app.textSize(cr, F_BOLD22, title);
        app.text(cr, cx, y, F_BOLD22, title, pal().tx);
        y += fs.h + 12;

        const scroll0 = app.scroll[@intFromEnum(app.page)];
        const base = ctop - scroll0;
        const end = switch (app.page) {
            .setup => pages.pageSetup(app, cr, cx, y, cw),
            .apps => pages.pageApps(app, cr, cx, y, cw),
            .installs => pages.pageInstalls(app, cr, cx, y, cw),
            .troubleshoot => pages.pageTroubleshoot(app, cr, cx, y, cw),
            .activity => pages.pageActivity(app, cr, cx, y, cw),
            .specs => pages.pageSpecs(app, cr, cx, y, cw),
            .log => pages.pageLog(app, cr, cx, y, cw),
            .host => pages.pageHost(app, cr, cx, y, cw),
            .settings => pages.pageSettings(app, cr, cx, y, cw),
        };
        app.extents[@intFromEnum(app.page)] = end - base;

        cairo.cairo_restore(cr);
        const visible = if (has_footer) f[1] - 12 - ctop else m[1] + m[3] - 16 - ctop;
        app.applyWheel(visible);
    }

pub fn drawHeader(app: anytype, cr: ?*cairo.cairo_t, fw: f64) void {
        const hh: f64 = HEADER_H;
        app.fillRound(cr, 0, 0, fw, hh, 0, pal().bar);
        // traffic lights: close (red), minimize (yellow), maximize/restore (green)
        const dots = [_]Col{ rgb.hex(0xFF5F57), rgb.hex(0xFEBC2E), rgb.hex(0x28C840) };
        const dot_ids = [_]u32{ ID_CLOSE_WIN, ID_MIN_WIN, ID_MAX_WIN };
        const dot_glyphs = [_][]const u8{ "close", "remove", "fullscreen" };
        for (dots, 0..) |dc, i| {
            const cx = 22 + @as(f64, @floatFromInt(i)) * 18;
            const cy = hh / 2;
            cairo.cairo_set_source_rgba(cr, dc.r, dc.g, dc.b, 1);
            cairo.cairo_new_sub_path(cr);
            cairo.cairo_arc(cr, cx, cy, 6, 0, 2 * std.math.pi);
            cairo.cairo_fill(cr);
            const hovered = app.inRect(cx - 8, cy - 8, 16, 16);
            if (hovered) {
                app.icon(cr, dot_glyphs[i], cx, cy, 9, rgb.alpha(rgb.hex(0x2A1A08), 0.85));
            }
            app.register(cx - 8, cy - 8, 16, 16, dot_ids[i]);
        }
        // centered title (header b: margin auto)
        const title = "Affinity on Linux";
        const fs = app.textSize(cr, F_BOLD15, title);
        app.text(cr, (fw - fs.w) / 2, (hh - fs.h) / 2, F_BOLD15, title, pal().tx);
        // right buttons
        var bx = fw - 16;
        const w_oc = app.textSize(cr, F_BOLD13, "One-Click Install").w + 28;
        bx -= w_oc;
        _ = app.button(cr, bx, 9, "One-Click Install", .primary, ID_ONE_CLICK);
        const w_ni = app.textSize(cr, F_REG, "New Install").w + 28;
        bx -= w_ni + 8;
        _ = app.button(cr, bx, 9, "New Install", .plain, ID_NEW_INSTALL);
        const w_dn = app.textSize(cr, F_REG, "Donate").w + 28;
        bx -= w_dn + 8;
        _ = app.button(cr, bx, 9, "Donate", .plain, ID_DONATE);
    }

pub fn drawRail(app: anytype, cr: ?*cairo.cairo_t, fh: f64) void {
        const bx: f64 = 6;
        const bw: f64 = 76;
        const bh: f64 = 52;
        // nav .on: cyan in matt, accent elsewhere; labels dim
        const on_bg: Col = if (isMatt()) rgb.alpha(pal().ok, 0.12) else rgb.alpha(pal().ac, 0.15);
        const on_border: Col = if (isMatt()) pal().ok else pal().ac;
        const on_text: Col = if (isMatt()) pal().ok else pal().ac;
        for (PAGE_NAMES, 0..) |name, i| {
            const active = i == @intFromEnum(app.page);
            const id = ID_PAGE0 + @as(u32, @intCast(i));
            // nav button:last-child { margin-top:auto } — Settings pinned to the bottom
            const settings_idx = PAGE_NAMES.len - 1;
            const y = if (i == settings_idx)
                fh - 8 - bh
            else
                HEADER_H + 8 + @as(f64, @floatFromInt(i)) * (bh + 3);
            if (active) {
                app.fillRound(cr, bx, y, bw, bh, 14, on_bg);
                app.strokeRound(cr, bx + 0.5, y + 0.5, bw - 1, bh - 1, 14, on_border, 1);
            } else if (app.inRect(bx, y, bw, bh)) {
                app.fillRound(cr, bx, y, bw, bh, 14, rgb.alpha(pal().tx, 0.06));
            }
            const icol: Col = if (active) on_text else pal().dim;
            // Shrink labels that don't fit the 76px button ("Troubleshoot",
            // which still overflowed at 11/10px); fall back to an ellipsis if
            // even the smallest rail size is too wide.
            const label_max = bw - 8;
            const label_fonts = [_][]const u8{ F_REG11, "Inter Variable 10", "Inter Variable 9", "Inter Variable 8" };
            var lf: []const u8 = label_fonts[label_fonts.len - 1];
            for (label_fonts) |cand| {
                if (app.textSize(cr, cand, name).w <= label_max) {
                    lf = cand;
                    break;
                }
            }
            // center the icon+label group as one unit inside the highlight
            const fs_t = app.textSize(cr, lf, name);
            const group_h: f64 = 20 + 4 + fs_t.h;
            const gtop = y + (bh - group_h) / 2;
            app.navIcon(cr, PAGE_ICONS[i], bx + bw / 2, gtop + 10, 20, icol);

            if (fs_t.w <= label_max) {
                app.text(cr, bx + (bw - fs_t.w) / 2, gtop + 24, lf, name, icol);
            } else {
                app.textElided(cr, bx + 4, gtop + 24, lf, name, icol, label_max);
            }
            app.register(bx, y, bw, bh, id);
        }
    }

    // content geometry: main panel + scrollable card area + footer card
pub fn mainRect(app: anytype, fw: f64, fh: f64) [4]f64 {
        _ = app;
        // .main{margin:0 8px 8px 0;border-radius:16px}
        return .{ 88, HEADER_H, fw - 88 - 8, fh - HEADER_H - 8 };
    }

pub fn footerRect(app: anytype, fw: f64, fh: f64) [4]f64 {
        // footer{flex:1 0 210px;margin:12px 16px 16px} inside .main:
        // the footer fills the space left over under the content, min 210 tall.
        const m = mainRect(app, fw, fh);
        const avail = m[3] - 16 - 12; // main top margin + gap to content
        const extent = @min(app.extents[@intFromEnum(app.page)], avail - 210 - 12);
        const content_h = @max(0, extent + 4);
        const fheight = @max(@as(f64, 210), avail - content_h - 12);
        return .{ 88 + 16, m[1] + m[3] - 16 - fheight, m[2] - 32, fheight };
    }

pub fn drawFooter(app: anytype, cr: ?*cairo.cairo_t, fw: f64, fh: f64) void {
        const r = footerRect(app, fw, fh);
        const fx = r[0];
        const fy = r[1];
        const fwidth = r[2];
        const fheight = r[3];
        // band behind the footer: scrollable content scrolls under the card,
        // never peeking through the footer's margin gap (frame-independent)
        const m = mainRect(app, fw, fh);
        app.fillRound(cr, m[0], fy - 12, m[2], m[1] + m[3] - (fy - 12), 16, pal().bg);
        app.fillRound(cr, fx, fy, fwidth, fheight, 14, pal().card);
        app.strokeRound(cr, fx + 0.5, fy + 0.5, fwidth - 1, fheight - 1, 14, pal().edge, 1);

        // title row
        app.text(cr, fx + 12, fy + 12, F_BOLD13, "Status & Log", pal().tx);
        const stw = app.textSize(cr, F_BOLD13, "Status & Log").w;
        app.text(cr, fx + 12 + stw + 14, fy + 13, F_REG, app.status, pal().dim);
        var bx = fx + fwidth - 12;
        if (app.run_active) {
            const cw = app.textSize(cr, F_REG, "Cancel").w + 28;
            bx -= cw;
            const chot = app.inRect(bx, fy + 6, cw, 30);
            app.fillRound(cr, bx, fy + 6, cw, 30, 15, pal().btn);
            app.strokeRound(cr, bx + 0.5, fy + 6.5, cw - 1, 29, 15, if (chot) pal().ok else pal().edge, 1);
            const fs = app.textSize(cr, F_REG, "Cancel");
            app.text(cr, bx + 14, fy + 6 + (30 - fs.h) / 2, F_REG, "Cancel", pal().bad);
            app.register(bx, fy + 6, cw, 30, ID_DLG_CANCEL);
            bx -= 8;
        }
        // text size buttons: + ⟲ − (Lucide plus / rotate-cw / minus)
        const tids = [_]u32{ ID_TXT_PLUS, ID_TXT_RESET, ID_TXT_MINUS };
        const mats = [_][]const u8{ "add", "restart_alt", "remove" };
        for (tids, 0..) |tid, i| {
            const bw: f64 = 28;
            bx -= bw;
            if (app.inRect(bx, fy + 8, bw, 26)) app.fillRound(cr, bx, fy + 8, bw, 26, 13, pal().btn);
            app.icon(cr, mats[i], bx + bw / 2, fy + 8 + 13, 15, pal().dim);
            app.register(bx, fy + 8, bw, 26, tid);
            bx -= 6;
        }

        // progress block (while running). pango text is drawn top-down, so
        // each row is: label, 4px, 6px bar, 12px gap — no overlaps.
        var log_y = fy + 40;
        if (app.run_active) {
            var buf: [64]u8 = undefined;
            const tm = std.fmt.bufPrint(&buf, "{d} s", .{@as(u32, @intFromFloat(app.run_elapsed))}) catch "";
            const step_name = app.run_step_label[0..app.run_step_label_len];
            var sbuf: [160]u8 = undefined;
            const step_text = if (app.run_waiting)
                std.fmt.bufPrint(&sbuf, "{s} — waiting for you in its own window", .{step_name}) catch step_name
            else
                step_name;
            const sw = app.textSize(cr, F_REG, step_text).w;
            const capw = app.textSize(cr, F_REG, "Current step").w;

            app.text(cr, fx + 12, log_y, F_REG, "Overall", pal().dim);
            app.text(cr, fx + 12 + 70, log_y, F_REG, tm, pal().dim);
            const bar_y = log_y + 24;
            app.fillRound(cr, fx + 12, bar_y, fwidth - 24, 6, 3, pal().btn);
            app.fillRound(cr, fx + 12, bar_y, (fwidth - 24) * app.run_progress / 100.0, 6, 3, pal().ac);

            // current step: name after the caption; a waiting step says so
            // instead of a percentage (the installer's "waiting" spans)
            app.text(cr, fx + 12, bar_y + 18, F_REG, "Current step", pal().dim);
            if (sw <= fwidth - 24 - capw - 16) {
                app.text(cr, fx + 12 + capw + 16, bar_y + 18, F_REG, step_text, pal().tx);
            }
            const bar2_y = bar_y + 42;
            app.fillRound(cr, fx + 12, bar2_y, fwidth - 24, 6, 3, pal().btn);
            if (!app.run_waiting) {
                app.fillRound(cr, fx + 12, bar2_y, (fwidth - 24) * app.run_step_frac / 100.0, 6, 3, pal().ac);
            }
            log_y = bar2_y + 18;
        }

        // log pane: wrap long lines (including unbreakable paths/commands) and
        // clip painting to the rounded pane so nothing spills past its edge.
        const lgy = log_y + 4;
        const lgh = fy + fheight - 12 - lgy;
        if (lgh > 20) {
            const pane_x = fx + 12;
            const pane_w = fwidth - 24;
            app.log_rect = .{ pane_x, lgy, pane_w, lgh };
            app.fillRound(cr, pane_x, lgy, pane_w, lgh, 10, pal().bg);
            app.strokeRound(cr, pane_x + 0.5, lgy + 0.5, pane_w - 1, lgh - 1, 10, pal().edge, 1);
            var font_buf: [32]u8 = undefined;
            const font_s: []const u8 = std.fmt.bufPrint(&font_buf, "Monospace {d}", .{app.text_size}) catch "Monospace 11";
            const pad_x: f64 = 12;
            const pad_y: f64 = 10;
            const text_x = pane_x + pad_x;
            const text_w = @max(40, pane_w - pad_x * 2);
            const avail_h = lgh - pad_y * 2;
            const base_h: f64 = @max(12, @as(f64, @floatFromInt(app.text_size)) + 4);
            // collect the tail of the log that fits, plus scrollback
            var lines_buf: [256][]const u8 = undefined;
            var nlines: usize = 0;
            var it = std.mem.splitScalar(u8, app.log.items, '\n');
            while (it.next()) |ln| {
                if (ln.len == 0 and it.peek() == null) break;
                if (nlines < lines_buf.len) {
                    lines_buf[nlines] = ln;
                    nlines += 1;
                } else {
                    std.mem.copyForwards([]const u8, lines_buf[0 .. lines_buf.len - 1], lines_buf[1..]);
                    lines_buf[lines_buf.len - 1] = ln;
                }
            }
            if (avail_h > 4 and nlines > 0) {
                // scrollback: hold still while the user reads; new lines arrive
                // below the fold. 0 = follow the tail.
                const back = @min(app.log_scroll, nlines - 1);
                const end = nlines - back;
                // walk backwards to find the first logical line whose wrapped
                // height still fits in the pane
                var start = end;
                var used: f64 = 0;
                var idx = end;
                while (idx > 0) {
                    idx -= 1;
                    const h = @max(base_h, app.textWrapH(cr, text_w, font_s, lines_buf[idx])) + 2;
                    if (used > 0 and used + h > avail_h) break;
                    used += h;
                    start = idx;
                    if (used >= avail_h) break;
                }
                cairo.cairo_save(cr);
                cairo.cairo_new_path(cr);
                helpers.roundedRect(cr, pane_x, lgy, pane_w, lgh, 10);
                cairo.cairo_clip(cr);
                var yy = lgy + pad_y;
                for (lines_buf[start..end]) |ln| {
                    if (yy > lgy + lgh - pad_y + 1) break;
                    const h = app.textWrap(cr, text_x, yy, text_w, font_s, ln, pal().dim);
                    yy += @max(base_h, h) + 2;
                }
                cairo.cairo_restore(cr);
            }
        } else {
            app.log_rect = @splat(0);
        }
    }

