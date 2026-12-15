//! CPU rasterizer — no GPU, no GL. Fills an RGBA8 buffer in scanline order
//! with painter's sorting (call order = z order, matching the immediate-mode
//! draw list). Rounded rects use per-pixel signed distance; glyphs are
//! alpha-masked from the atlas. Deterministic, allocation-free in the frame.

const std = @import("std");
const font_mod = @import("font.zig");

pub const RGBA = @import("draw.zig").RGBA;

pub const Surface = struct {
    pixels: []u8, // RGBA8, row 0 = top
    w: usize,
    h: usize,

    pub fn clear(self: *Surface, c: RGBA) void {
        const r: u8 = @intFromFloat(@min(255, @max(0, c[0] * 255 + 0.5)));
        const g: u8 = @intFromFloat(@min(255, @max(0, c[1] * 255 + 0.5)));
        const b: u8 = @intFromFloat(@min(255, @max(0, c[2] * 255 + 0.5)));
        const a: u8 = @intFromFloat(@min(255, @max(0, c[3] * 255 + 0.5)));
        var i: usize = 0;
        while (i + 3 < self.pixels.len) : (i += 4) {
            self.pixels[i] = r;
            self.pixels[i + 1] = g;
            self.pixels[i + 2] = b;
            self.pixels[i + 3] = a;
        }
    }

    inline fn blend(self: *Surface, x: usize, y: usize, c: RGBA, cov: f32) void {
        if (x >= self.w or y >= self.h) return;
        const i = (y * self.w + x) * 4;
        const sa = c[3] * cov;
        if (sa <= 0) return;
        // opaque fast path: direct store, no blending math
        if (sa >= 0.999) {
            self.pixels[i] = toByte(c[0]);
            self.pixels[i + 1] = toByte(c[1]);
            self.pixels[i + 2] = toByte(c[2]);
            self.pixels[i + 3] = 255;
            return;
        }
        const da: f32 = @as(f32, @floatFromInt(self.pixels[i + 3])) / 255.0;
        const oa = sa + da * (1 - sa);
        if (oa <= 0) return;
        const dst = [4]f32{
            @as(f32, @floatFromInt(self.pixels[i])) / 255.0,
            @as(f32, @floatFromInt(self.pixels[i + 1])) / 255.0,
            @as(f32, @floatFromInt(self.pixels[i + 2])) / 255.0,
            da,
        };
        const a1 = sa / oa;
        const a2 = 1 - a1;
        self.pixels[i] = toByte(c[0] * a1 + dst[0] * a2);
        self.pixels[i + 1] = toByte(c[1] * a1 + dst[1] * a2);
        self.pixels[i + 2] = toByte(c[2] * a1 + dst[2] * a2);
        self.pixels[i + 3] = toByte(oa);
    }

    /// Signed distance to a rounded-rect boundary at the pixel center.
    inline fn sdRoundRect(px: f32, py: f32, x: f32, y: f32, w: f32, h: f32, r: f32) f32 {
        const cx = x + w / 2;
        const cy = y + h / 2;
        const hw = w / 2;
        const hh = h / 2;
        const rad = @min(r, @min(hw, hh));
        const qx = @abs(px - cx) - hw + rad;
        const qy = @abs(py - cy) - hh + rad;
        const dx = @max(qx, 0);
        const dy = @max(qy, 0);
        return @sqrt(dx * dx + dy * dy) + @min(@max(qx, qy), 0) - rad;
    }

    pub fn rect(self: *Surface, x: f32, y: f32, w: f32, h: f32, radius: f32, c: RGBA) void {
        const x0: i64 = @intFromFloat(@max(0, @floor(x - 1)));
        const y0: i64 = @intFromFloat(@max(0, @floor(y - 1)));
        const x1: i64 = @min(@as(i64, @intCast(self.w)), @as(i64, @intFromFloat(@ceil(x + w + 1))));
        const y1: i64 = @min(@as(i64, @intCast(self.h)), @as(i64, @intFromFloat(@ceil(y + h + 1))));
        if (x1 <= x0 or y1 <= y0) return;
        // fast path: axis-aligned opaque rect
        if (radius <= 0 and c[3] >= 1) {
            const fx0: usize = @intFromFloat(@max(0, @floor(x)));
            const fy0: usize = @intFromFloat(@max(0, @floor(y)));
            const fx1: usize = @intFromFloat(@min(@as(f32, @floatFromInt(self.w)), @ceil(x + w)));
            const fy1: usize = @intFromFloat(@min(@as(f32, @floatFromInt(self.h)), @ceil(y + h)));
            if (fx1 <= fx0 or fy1 <= fy0) return;
            const r8: u8 = @intFromFloat(c[0] * 255 + 0.5);
            const g8: u8 = @intFromFloat(c[1] * 255 + 0.5);
            const b8: u8 = @intFromFloat(c[2] * 255 + 0.5);
            var yy = fy0;
            while (yy < fy1) : (yy += 1) {
                var xx = fx0;
                const row = self.pixels[yy * self.w * 4 ..][0 .. self.w * 4];
                while (xx < fx1) : (xx += 1) {
                    row[xx * 4] = r8;
                    row[xx * 4 + 1] = g8;
                    row[xx * 4 + 2] = b8;
                    row[xx * 4 + 3] = 255;
                }
            }
            return;
        }
        const rad = @min(radius, @min(w / 2, h / 2));
        var yy: i64 = y0;
        while (yy < y1) : (yy += 1) {
            const py = @as(f32, @floatFromInt(yy)) + 0.5;
            // vertical band classification
            const in_top = py < y + rad;
            const in_bot = py > y + h - rad;
            const xs: f32 = if (in_top or in_bot) x + rad else x;
            const xe: f32 = if (in_top or in_bot) x + w - rad else x + w;
            // solid middle span
            const sx0: i64 = @intFromFloat(@ceil(xs));
            const sx1: i64 = @intFromFloat(@floor(xe));
            if (sx1 > sx0) self.span(@intCast(@max(sx0, x0)), @intCast(@min(sx1, x1)), @intCast(yy), c);
            // left corner band (4-tap supersampled AA)
            if (sx0 > x0) {
                var xx: i64 = x0;
                while (xx < @min(sx0, x1)) : (xx += 1) {
                    const px = @as(f32, @floatFromInt(xx)) + 0.5;
                    const cov = cov4(px, py, x, y, w, h, radius);
                    if (cov > 0) self.blend(@intCast(xx), @intCast(yy), c, cov);
                }
            }
            // right corner band
            if (x1 > sx1 and sx1 >= x0) {
                var xx: i64 = @max(sx1, x0);
                while (xx < x1) : (xx += 1) {
                    const px = @as(f32, @floatFromInt(xx)) + 0.5;
                    const cov = cov4(px, py, x, y, w, h, radius);
                    if (cov > 0) self.blend(@intCast(xx), @intCast(yy), c, cov);
                }
            }
        }
    }

    /// 4-tap supersampled coverage — kills stair-stepping on rounded corners.
    inline fn cov4(px: f32, py: f32, x: f32, y: f32, w: f32, h: f32, radius: f32) f32 {
        const d00 = sdRoundRect(px - 0.25, py - 0.25, x, y, w, h, radius);
        const d10 = sdRoundRect(px + 0.25, py - 0.25, x, y, w, h, radius);
        const d01 = sdRoundRect(px - 0.25, py + 0.25, x, y, w, h, radius);
        const d11 = sdRoundRect(px + 0.25, py + 0.25, x, y, w, h, radius);
        return (coverage(d00) + coverage(d10) + coverage(d01) + coverage(d11)) * 0.25;
    }

    /// Anti-aliased rounded-rect outline (1px border).
    pub fn rectOutline(self: *Surface, x: f32, y: f32, w: f32, h: f32, radius: f32, c: RGBA, thickness: f32) void {
        const x0: i64 = @intFromFloat(@max(0, @floor(x - 1)));
        const y0: i64 = @intFromFloat(@max(0, @floor(y - 1)));
        const x1: i64 = @min(@as(i64, @intCast(self.w)), @as(i64, @intFromFloat(@ceil(x + w + 1))));
        const y1: i64 = @min(@as(i64, @intCast(self.h)), @as(i64, @intFromFloat(@ceil(y + h + 1))));
        if (x1 <= x0 or y1 <= y0) return;
        const half = thickness * 0.5;
        var yy: i64 = y0;
        while (yy < y1) : (yy += 1) {
            var xx: i64 = x0;
            while (xx < x1) : (xx += 1) {
                const px = @as(f32, @floatFromInt(xx)) + 0.5;
                const py = @as(f32, @floatFromInt(yy)) + 0.5;
                const d_far = sdRoundRect(px, py, x, y, w, h, radius);
                if (@abs(d_far) > half + 1) continue;
                const d00 = sdRoundRect(px - 0.25, py - 0.25, x, y, w, h, radius);
                const d10 = sdRoundRect(px + 0.25, py - 0.25, x, y, w, h, radius);
                const d01 = sdRoundRect(px - 0.25, py + 0.25, x, y, w, h, radius);
                const d11 = sdRoundRect(px + 0.25, py + 0.25, x, y, w, h, radius);
                var cov: f32 = 0;
                inline for ([4]f32{ d00, d10, d01, d11 }) |d| {
                    cov += coverage(d + half) * (1.0 - coverage(d - half));
                }
                cov *= 0.25;
                if (cov > 0) {
                    var col = c;
                    col[3] = c[3] * cov;
                    self.blend(@intCast(xx), @intCast(yy), col, 1);
                }
            }
        }
    }

    /// Fill a horizontal span: opaque rows store directly.
    inline fn span(self: *Surface, x0: usize, x1: usize, y: usize, c: RGBA) void {
        if (y >= self.h) return;
        const r8 = toByte(c[0]);
        const g8 = toByte(c[1]);
        const b8 = toByte(c[2]);
        const a8: u8 = @intFromFloat(@min(255, @max(0, c[3] * 255 + 0.5)));
        const row = self.pixels[y * self.w * 4 ..][0 .. self.w * 4];
        if (a8 >= 255) {
            var xx = x0;
            while (xx < x1) : (xx += 1) {
                row[xx * 4] = r8;
                row[xx * 4 + 1] = g8;
                row[xx * 4 + 2] = b8;
                row[xx * 4 + 3] = 255;
            }
        } else {
            // span blend: src-over with constant alpha, straight-line loop
            const sa = c[3];
            const ia = 1 - sa;
            var xx = x0;
            while (xx < x1) : (xx += 1) {
                const i = xx * 4;
                row[i] = toByte(c[0] * sa + @as(f32, @floatFromInt(row[i])) / 255.0 * ia);
                row[i + 1] = toByte(c[1] * sa + @as(f32, @floatFromInt(row[i + 1])) / 255.0 * ia);
                row[i + 2] = toByte(c[2] * sa + @as(f32, @floatFromInt(row[i + 2])) / 255.0 * ia);
                row[i + 3] = toByte(sa + @as(f32, @floatFromInt(row[i + 3])) / 255.0 * ia);
            }
        }
    }

    /// Vertical gradient rect with rounded corners.
    pub fn rectGradientV(self: *Surface, x: f32, y: f32, w: f32, h: f32, top: RGBA, bottom: RGBA) void {
        const x0: i64 = @intFromFloat(@max(0, @floor(x)));
        const y0: i64 = @intFromFloat(@max(0, @floor(y)));
        const x1: i64 = @min(@as(i64, @intCast(self.w)), @as(i64, @intFromFloat(@ceil(x + w))));
        const y1: i64 = @min(@as(i64, @intCast(self.h)), @as(i64, @intFromFloat(@ceil(y + h))));
        var yy: i64 = y0;
        while (yy < y1) : (yy += 1) {
            const t = (@as(f32, @floatFromInt(yy)) + 0.5 - y) / @max(h, 0.001);
            const tc = @max(0.0, @min(1.0, t));
            const c = [4]f32{
                top[0] + (bottom[0] - top[0]) * tc,
                top[1] + (bottom[1] - top[1]) * tc,
                top[2] + (bottom[2] - top[2]) * tc,
                top[3] + (bottom[3] - top[3]) * tc,
            };
            var xx: i64 = x0;
            while (xx < x1) : (xx += 1) {
                self.blend(@intCast(xx), @intCast(yy), c, 1);
            }
        }
    }

    /// Soft radial glow (src-over with falloff) — the wallpaper's amber pools.
    pub fn radial(self: *Surface, cx: f32, cy: f32, r: f32, c: RGBA) void {
        const x0: i64 = @intFromFloat(@max(0, @floor(cx - r)));
        const y0: i64 = @intFromFloat(@max(0, @floor(cy - r)));
        const x1: i64 = @min(@as(i64, @intCast(self.w)), @as(i64, @intFromFloat(@ceil(cx + r))));
        const y1: i64 = @min(@as(i64, @intCast(self.h)), @as(i64, @intFromFloat(@ceil(cy + r))));
        var yy: i64 = y0;
        while (yy < y1) : (yy += 1) {
            const dy = @as(f32, @floatFromInt(yy)) + 0.5 - cy;
            var xx: i64 = x0;
            while (xx < x1) : (xx += 1) {
                const dx = @as(f32, @floatFromInt(xx)) + 0.5 - cx;
                const dist = @sqrt(dx * dx + dy * dy) / r;
                if (dist >= 1) continue;
                const fall = (1 - dist) * (1 - dist);
                var col = c;
                col[3] = c[3] * fall;
                self.blend(@intCast(xx), @intCast(yy), col, 1);
            }
        }
    }

    pub fn circle(self: *Surface, cx: f32, cy: f32, d: f32, c: RGBA) void {
        self.rect(cx - d / 2, cy - d / 2, d, d, d / 2, c);
    }

    pub fn text(self: *Surface, atlas: *const font_mod.Atlas, fid: font_mod.FontId, x: f32, y: f32, str: []const u8, c: RGBA) void {
        const f = &atlas.fonts[@intFromEnum(fid)];
        var px = x;
        const top = y;
        var i: usize = 0;
        while (i < str.len) {
            const b0 = str[i];
            var cp: u32 = undefined;
            var n: usize = 1;
            if (b0 < 0x80) {
                cp = b0;
            } else if (b0 & 0xE0 == 0xC0 and i + 1 < str.len) {
                cp = (@as(u32, b0 & 0x1F) << 6) | (str[i + 1] & 0x3F);
                n = 2;
            } else if (b0 & 0xF0 == 0xE0 and i + 2 < str.len) {
                cp = (@as(u32, b0 & 0x0F) << 12) | (@as(u32, str[i + 1] & 0x3F) << 6) | (str[i + 2] & 0x3F);
                n = 3;
            } else {
                cp = ' ';
                n = 1;
            }
            i += n;
            const slot = font_mod.cpSlot(cp);
            if (slot == 0xFFFF or cp < 32) {
                px += f.glyphs[' '].advance;
                continue;
            }
            const g = &f.glyphs[slot];
            if (g.w > 0) {
                self.blitGlyph(atlas, g, px + g.bearing_x, top + f.ascent + g.bearing_y, c);
            }
            px += g.advance;
        }
    }

    /// Text vertically centered in a box using cap-height of 'H' (optical centering).
    pub fn textCentered(self: *Surface, atlas: *const font_mod.Atlas, fid: font_mod.FontId, x: f32, y: f32, w: f32, h: f32, str: []const u8, c: RGBA) void {
        _ = w;
        const f = &atlas.fonts[@intFromEnum(fid)];
        const hg = f.glyphs[font_mod.cpSlot('H')];
        const ty = y + (h - hg.h) / 2 - f.ascent - hg.bearing_y;
        self.text(atlas, fid, x, ty, str, c);
    }

    /// Text centered both axes in a box.
    pub fn textCenterH(self: *Surface, atlas: *const font_mod.Atlas, fid: font_mod.FontId, x: f32, y: f32, w: f32, h: f32, str: []const u8, c: RGBA) void {
        const tw = atlas.measure(fid, str);
        self.textCentered(atlas, fid, x + (w - tw) / 2, y, w, h, str, c);
    }

    fn blitGlyph(self: *Surface, atlas: *const font_mod.Atlas, g: *const font_mod.Glyph, gx: f32, gy: f32, c: RGBA) void {
        // atlas coords -> texel range
        const tx0: usize = @intFromFloat(g.u0 * font_mod.ATLAS_W);
        const ty0: usize = @intFromFloat(g.v0 * font_mod.ATLAS_H);
        const gw: usize = @intFromFloat(g.w);
        const gh: usize = @intFromFloat(g.h);
        const x0: i64 = @intFromFloat(@floor(gx));
        const y0: i64 = @intFromFloat(@floor(gy));
        var yy: i64 = 0;
        while (yy < @as(i64, @intCast(gh))) : (yy += 1) {
            const sy = ty0 + @as(usize, @intCast(yy));
            if (sy >= font_mod.ATLAS_H) break;
            var xx: i64 = 0;
            while (xx < @as(i64, @intCast(gw))) : (xx += 1) {
                const sx = tx0 + @as(usize, @intCast(xx));
                if (sx >= font_mod.ATLAS_W) break;
                const sa: f32 = @as(f32, @floatFromInt(atlas.pixels[sy * font_mod.ATLAS_W + sx])) / 255.0;
                if (sa <= 0) continue;
                const dx: i64 = x0 + xx;
                const dy: i64 = y0 + yy;
                if (dx < 0 or dy < 0) continue;
                const ux: usize = @intCast(dx);
                const uy: usize = @intCast(dy);
                if (ux >= self.w or uy >= self.h) continue;
                self.blend(ux, uy, c, sa);
            }
        }
    }
};

inline fn coverage(d: f32) f32 {
    // 1px soft edge
    return @max(0.0, @min(1.0, 0.5 - d));
}

inline fn toByte(v: f32) u8 {
    return @intFromFloat(@min(255, @max(0, v * 255 + 0.5)));
}
