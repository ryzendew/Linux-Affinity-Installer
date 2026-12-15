//! Glyph atlas — real TTF rasterization via vendored stb_truetype.
//! Fonts are loaded from the system at runtime; nothing is baked in.

const std = @import("std");
const stb = @import("stbtt");

pub const FontId = enum(u2) { reg14, bold14, bold20 };

/// Extra typographic glyphs (slots 128+) and the codepoints they serve.
pub const EXTRA_CPS = [_]u32{ 0x2713, 0x2714, 0x25B8, 0x00B7, 0x2014, 0x2022, 0x2304 };

pub fn cpSlot(cp: u32) u32 {
    if (cp < 128) return cp;
    for (EXTRA_CPS, 0..) |e, i| {
        if (e == cp) return 128 + @as(u32, @intCast(i));
    }
    return 0xFFFF;
}

pub const ATLAS_W = 1024;
pub const ATLAS_H = 512;

pub const Glyph = struct {
    u0: f32 = 0,
    v0: f32 = 0,
    u1: f32 = 0,
    v1: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    bearing_x: f32 = 0,
    bearing_y: f32 = 0,
    advance: f32 = 0,
};

pub const FontData = struct {
    scale: f32,
    ascent: f32,
    descent: f32,
    line_gap: f32,
    glyphs: [128 + 8]Glyph, // ASCII + extra typographic slots
    kern: stb.stbtt_kerningentry = undefined, // unused for now
};

pub const Atlas = struct {
    pixels: []u8, // 1 byte per pixel, GL_R8
    fonts: [3]FontData,
    info: stb.stbtt_fontinfo = undefined,

    pub fn measure(self: *const Atlas, font: FontId, text: []const u8) f32 {
        var x: f32 = 0;
        var i: usize = 0;
        while (i < text.len) {
            const b0 = text[i];
            var cp: u32 = b0;
            var n: usize = 1;
            if (b0 & 0xE0 == 0xC0 and i + 1 < text.len) {
                cp = (@as(u32, b0 & 0x1F) << 6) | (text[i + 1] & 0x3F);
                n = 2;
            } else if (b0 & 0xF0 == 0xE0 and i + 2 < text.len) {
                cp = (@as(u32, b0 & 0x0F) << 12) | (@as(u32, text[i + 1] & 0x3F) << 6) | (text[i + 2] & 0x3F);
                n = 3;
            }
            i += n;
            const slot = cpSlot(cp);
            if (slot == 0xFFFF) {
                x += self.fonts[@intFromEnum(font)].glyphs[' '].advance;
                continue;
            }
            x += self.fonts[@intFromEnum(font)].glyphs[slot].advance;
        }
        return x;
    }

    pub fn lineHeight(self: *const Atlas, font: FontId) f32 {
        const f = &self.fonts[@intFromEnum(font)];
        return f.ascent - f.descent + f.line_gap;
    }
};

const FontSource = struct { path: []const u8, id: FontId };

// Liberation Sans ships with essentially every desktop distro; list candidates
// in priority order and take the first that exists. Fail loudly if none do.
const SOURCES = [_]FontSource{
    .{ .path = "/usr/share/fonts/liberation-sans-fonts/LiberationSans-Regular.ttf", .id = .reg14 },
    .{ .path = "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf", .id = .reg14 },
    .{ .path = "/usr/share/fonts/liberation-fonts/LiberationSans-Regular.ttf", .id = .reg14 },
};
const BOLD_SOURCES = [_]FontSource{
    .{ .path = "/usr/share/fonts/liberation-sans-fonts/LiberationSans-Bold.ttf", .id = .bold14 },
    .{ .path = "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf", .id = .bold14 },
    .{ .path = "/usr/share/fonts/liberation-fonts/LiberationSans-Bold.ttf", .id = .bold14 },
};

fn loadFontFile(alloc: std.mem.Allocator, io: std.Io, sources: []const FontSource) ![]u8 {
    for (sources) |s| {
        const data = std.Io.Dir.cwd().readFileAlloc(io, s.path, alloc, .limited(16 * 1024 * 1024)) catch continue;
        return data;
    }
    return error.FontNotFound;
}

/// Build the atlas: rasterize ASCII + a few typographic chars for both faces
/// at the sizes the UI uses. Shelf packing, 1px padding.
pub fn build(alloc: std.mem.Allocator, io: std.Io) !Atlas {
    const reg = try loadFontFile(alloc, io, &SOURCES);
    const bold = try loadFontFile(alloc, io, &BOLD_SOURCES);

    var atlas = Atlas{
        .pixels = try alloc.alloc(u8, ATLAS_W * ATLAS_H),
        .fonts = undefined,
    };
    @memset(atlas.pixels, 0);

    const Specs = struct { data: []const u8, sizes: [3]?f32 };
    // size per FontId slot: reg14, bold14, bold20
    const specs = [_]Specs{
        .{ .data = reg, .sizes = .{ 14.0, null, null } },
        .{ .data = bold, .sizes = .{ null, 14.0, 20.0 } },
    };

    var pen_x: u32 = 1;
    var pen_y: u32 = 1;
    var row_h: u32 = 0;

    for (specs) |spec| {
        var fi: stb.stbtt_fontinfo = undefined;
        const ok = stb.stbtt_InitFont(&fi, spec.data.ptr, 0);
        if (ok == 0) return error.BadFont;
        for (spec.sizes, 0..) |maybe_px, slot| {
            const px = maybe_px orelse continue;
            var fd = &atlas.fonts[slot];
            const scale = stb.stbtt_ScaleForPixelHeight(&fi, px);
            fd.scale = scale;
            var ascent: c_int = 0;
            var descent: c_int = 0;
            var gap: c_int = 0;
            stb.stbtt_GetFontVMetrics(&fi, &ascent, &descent, &gap);
            fd.ascent = @as(f32, @floatFromInt(ascent)) * scale;
            fd.descent = @as(f32, @floatFromInt(descent)) * scale;
            fd.line_gap = @as(f32, @floatFromInt(gap)) * scale;

            const EXTRA = &EXTRA_CPS;
            var eidx: usize = 0;
            var cp: u32 = 32;
            while (true) {
                if (cp >= 128) {
                    if (eidx >= EXTRA.len) break;
                    cp = EXTRA[eidx];
                    eidx += 1;
                }
                const gi = stb.stbtt_FindGlyphIndex(&fi, @intCast(cp));
                if (gi == 0) {
                    if (cp >= 128) {
                        if (eidx >= EXTRA.len) break;
                        cp = EXTRA[eidx];
                        eidx += 1;
                    } else {
                        cp += 1;
                    }
                    continue;
                }
                var w: c_int = 0;
                var h: c_int = 0;
                var ox: c_int = 0;
                var oy: c_int = 0;
                const bmp: [*c]u8 = stb.stbtt_GetCodepointBitmap(&fi, 0, scale, @intCast(cp), &w, &h, &ox, &oy);
                defer if (bmp != null) stb.stbtt_FreeBitmap(bmp, null);

                var advance: c_int = 0;
                var lsb: c_int = 0;
                stb.stbtt_GetCodepointHMetrics(&fi, @intCast(cp), &advance, &lsb);

                if (w > 0 and h > 0) {
                    if (pen_x + @as(u32, @intCast(w)) + 1 >= ATLAS_W) {
                        pen_x = 1;
                        pen_y += row_h + 1;
                        row_h = 0;
                    }
                    if (pen_y + @as(u32, @intCast(h)) + 1 >= ATLAS_H) return error.AtlasFull;
                    var y: u32 = 0;
                    while (y < @as(u32, @intCast(h))) : (y += 1) {
                        var x: u32 = 0;
                        while (x < @as(u32, @intCast(w))) : (x += 1) {
                            atlas.pixels[(pen_y + y) * ATLAS_W + pen_x + x] =
                                bmp[@as(usize, @intCast(y)) * @as(usize, @intCast(w)) + x];
                        }
                    }
                    const g = &fd.glyphs[cpSlot(cp)];
                    g.u0 = @as(f32, @floatFromInt(pen_x)) / ATLAS_W;
                    g.v0 = @as(f32, @floatFromInt(pen_y)) / ATLAS_H;
                    g.u1 = @as(f32, @floatFromInt(pen_x + @as(u32, @intCast(w)))) / ATLAS_W;
                    g.v1 = @as(f32, @floatFromInt(pen_y + @as(u32, @intCast(h)))) / ATLAS_H;
                    g.w = @floatFromInt(w);
                    g.h = @floatFromInt(h);
                    g.bearing_x = @floatFromInt(ox);
                    g.bearing_y = @floatFromInt(oy);
                    g.advance = @as(f32, @floatFromInt(advance)) * scale;
                    pen_x += @intCast(w + 1);
                    if (@as(u32, @intCast(h)) + 1 > row_h) row_h = @intCast(h + 1);
                } else {
                    // blank glyph (space): advance only
                    const g = &fd.glyphs[cpSlot(cp)];
                    g.advance = @as(f32, @floatFromInt(advance)) * scale;
                }
                if (cp >= 128) {
                    if (eidx >= EXTRA.len) break;
                    cp = EXTRA[eidx];
                    eidx += 1;
                } else {
                    cp += 1;
                }
            }
        }
    }
    return atlas;
}
