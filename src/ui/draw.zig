//! Draw list — the CPU side of the renderer. Fixed-capacity, allocation-free
//! in the frame loop: bounded buffers, deterministic cost, cache-friendly.
//! The GPU side consumes exactly one Vertex format for rects, gradients,
//! rounded corners and text (see shader in gl.zig).

const std = @import("std");
const font_mod = @import("font.zig");

pub const MAX_QUADS = 8192;

pub const Vertex = extern struct {
    pos: [2]f32,
    uv: [2]f32,
    color: [4]f32,
    color2: [4]f32,
    center: [2]f32,
    half: [2]f32,
    params: [4]f32, // x: corner radius, y: edge softness, z: text flag, w: gradient flag
};

pub const RGBA = [4]f32;

pub fn rgba(hex: u32, a: f32) RGBA {
    return .{
        @as(f32, @floatFromInt((hex >> 16) & 0xFF)) / 255.0,
        @as(f32, @floatFromInt((hex >> 8) & 0xFF)) / 255.0,
        @as(f32, @floatFromInt(hex & 0xFF)) / 255.0,
        a,
    };
}

pub const DrawList = struct {
    verts: [MAX_QUADS * 4]Vertex = undefined,
    vert_count: usize = 0,
    idx: [MAX_QUADS * 6]u32 = undefined,
    idx_count: usize = 0,
    clip_x: f32 = 0,
    clip_y: f32 = 0,
    clip_w: f32 = 1e9,
    clip_h: f32 = 1e9,

    pub fn reset(self: *DrawList) void {
        self.vert_count = 0;
        self.idx_count = 0;
    }

    pub fn quad(self: *DrawList, x: f32, y: f32, w: f32, h: f32, uv: [4]f32, c1: RGBA, c2: RGBA, radius: f32, soft: f32, is_text: f32, grad: f32) void {
        if (self.vert_count + 4 > self.verts.len) return;
        const cx = x + w / 2;
        const cy = y + h / 2;
        const base: u32 = @intCast(self.vert_count);
        const vs = self.verts[base..][0..4];
        const pts = [4][2]f32{
            .{ x, y },
            .{ x + w, y },
            .{ x + w, y + h },
            .{ x, y + h },
        };
        const uvs = [4][2]f32{
            .{ uv[0], uv[1] },
            .{ uv[2], uv[1] },
            .{ uv[2], uv[3] },
            .{ uv[0], uv[3] },
        };
        for (0..4) |i| {
            vs[i] = .{
                .pos = pts[i],
                .uv = uvs[i],
                .color = c1,
                .color2 = c2,
                .center = .{ cx, cy },
                .half = .{ w / 2, h / 2 },
                .params = .{ radius, soft, is_text, grad },
            };
        }
        const idx = self.idx[self.idx_count..][0..6];
        idx[0] = base;
        idx[1] = base + 1;
        idx[2] = base + 2;
        idx[3] = base;
        idx[4] = base + 2;
        idx[5] = base + 3;
        self.vert_count += 4;
        self.idx_count += 6;
    }

    pub fn rect(self: *DrawList, x: f32, y: f32, w: f32, h: f32, r: f32, c: RGBA) void {
        self.quad(x, y, w, h, .{ 0, 0, 0, 0 }, c, c, r, 0.6, 0, 0);
    }

    pub fn rectGradientV(self: *DrawList, x: f32, y: f32, w: f32, h: f32, top: RGBA, bottom: RGBA) void {
        self.quad(x, y, w, h, .{ 0, 0, 0, 0 }, top, bottom, 0, 0.6, 0, 1);
    }

    pub fn circle(self: *DrawList, cx: f32, cy: f32, d: f32, c: RGBA) void {
        self.rect(cx - d / 2, cy - d / 2, d, d, d / 2, c);
    }
    /// One text run, baseline-relative positioning (y = top of ascent box).
    pub fn text(self: *DrawList, atlas: *const font_mod.Atlas, fid: font_mod.FontId, x: f32, y: f32, str: []const u8, c: RGBA) void {
        const f = &atlas.fonts[@intFromEnum(fid)];
        var px = x;
        const top = y;
        for (str) |ch| {
            if (ch >= 128) continue;
            const g = &f.glyphs[ch];
            if (g.w > 0) {
                self.quad(
                    px + g.bearing_x,
                    top + f.ascent - g.bearing_y,
                    g.w,
                    g.h,
                    .{ g.u0, g.v0, g.u1, g.v1 },
                    c,
                    c,
                    0,
                    0.35,
                    1,
                    0,
                );
            }
            px += g.advance;
        }
    }

    pub fn measureText(atlas: *const font_mod.Atlas, fid: font_mod.FontId, str: []const u8) f32 {
        return atlas.measure(fid, str);
    }

    /// Intersect the current clip with a rect (used for popups/pages).
    pub fn pushClip(self: *DrawList, x: f32, y: f32, w: f32, h: f32) void {
        const nx0 = @max(self.clip_x, x);
        const ny0 = @max(self.clip_y, y);
        const nx1 = @min(self.clip_x + self.clip_w, x + w);
        const ny1 = @min(self.clip_y + self.clip_h, y + h);
        self.clip_x = nx0;
        self.clip_y = ny0;
        self.clip_w = nx1 - nx0;
        self.clip_h = ny1 - ny0;
    }

    pub fn popClip(self: *DrawList) void {
        self.clip_w = 1e9;
        self.clip_h = 1e9;
    }
};
