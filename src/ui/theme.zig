//! UI theme tokens: palette, fonts, corner radii, font registration.

const std = @import("std");

extern fn FcConfigAppFontAddFile(config: ?*anyopaque, file: [*:0]const u8) c_int;

/// Register the vendored Inter variable font so pango resolves "Inter".
pub fn registerInterFont() void {
    const path = "assets/fonts/InterVariable.ttf";
    const pathz = std.fmt.allocPrintSentinel(std.heap.page_allocator, "{s}", .{path}, 0) catch return;
    defer std.heap.page_allocator.free(pathz);
    _ = FcConfigAppFontAddFile(null, pathz.ptr);
}

/// The mockup's font stack: Inter with a system-sans fallback.
pub const F_REG = "Inter Variable 13";
pub const F_REG12 = "Inter Variable 12";
pub const F_REG11 = "Inter Variable 11";
pub const F_BOLD13 = "Inter Variable Bold 13";
pub const F_BOLD15 = "Inter Variable Bold 15";
pub const F_BOLD22 = "Inter Variable Bold 22";
pub const F_BOLD18 = "Inter Variable Bold 18";

/// Global corner radius: the semi-rounded 8px look for cards, dialogs,
/// buttons, inputs and nav items (pill radii are clamped to this).
pub const CORNER_RADIUS: f64 = 8.0;
/// Outer shell radius for the main window on Wayland (the corners are
/// transparent so the desktop shows through around them).
pub const WINDOW_RADIUS: f64 = 14.0;

pub const Col = struct { r: f64, g: f64, b: f64, a: f64 = 1 };

pub const rgb = struct {
    pub fn hex(v: u32) Col {
        return .{
            .r = @as(f64, @floatFromInt((v >> 16) & 0xFF)) / 255.0,
            .g = @as(f64, @floatFromInt((v >> 8) & 0xFF)) / 255.0,
            .b = @as(f64, @floatFromInt(v & 0xFF)) / 255.0,
        };
    }
    pub fn alpha(c: Col, a: f64) Col {
        return .{ .r = c.r, .g = c.g, .b = c.b, .a = a };
    }
};

/// The mockup's three themes; "Mattscreative" is the default (html class="matt").
pub const Palette = struct {
    bg: Col, // main panel + log bg
    bar: Col, // header + rail
    card: Col,
    tx: Col,
    dim: Col,
    line: Col, // row separators
    edge: Col, // --edge hairline
    btn: Col,
    ac: Col, // gold (primary)
    on_ac: Col, // text on primary
    ok: Col,
    bad: Col,
};

pub const PALETTES = [3]Palette{
    .{ // Dark
        .bg = rgb.hex(0x1E1E20), .bar = rgb.hex(0x252528), .card = rgb.hex(0x29292C),
        .tx = rgb.hex(0xF5F5F7), .dim = rgb.hex(0x98989F),
        .line = rgb.alpha(rgb.hex(0xFFFFFF), 0.071), .edge = rgb.alpha(rgb.hex(0xFFFFFF), 0.078),
        .btn = rgb.alpha(rgb.hex(0xFFFFFF), 0.078), .ac = rgb.hex(0xF2A45C), .on_ac = rgb.hex(0x241307),
        .ok = rgb.hex(0x32D74B), .bad = rgb.hex(0xFF6961),
    },
    .{ // Light
        .bg = rgb.hex(0xF5F5F7), .bar = rgb.hex(0xE9E9EC), .card = rgb.hex(0xFFFFFF),
        .tx = rgb.hex(0x1D1D1F), .dim = rgb.hex(0x66666D),
        .line = rgb.alpha(rgb.hex(0x000000), 0.078), .edge = rgb.alpha(rgb.hex(0x000000), 0.078),
        .btn = rgb.alpha(rgb.hex(0x000000), 0.059), .ac = rgb.hex(0xF2A45C), .on_ac = rgb.hex(0x241307),
        .ok = rgb.hex(0x32D74B), .bad = rgb.hex(0xFF6961),
    },
    .{ // Mattscreative
        .bg = rgb.hex(0x120B1F), .bar = rgb.hex(0x1A0A2E), .card = rgb.hex(0x161022),
        .tx = rgb.hex(0xE6E0EE), .dim = rgb.hex(0xB8A9C9),
        .line = rgb.hex(0x2A1C3F), .edge = rgb.alpha(rgb.hex(0xFFFFFF), 0.078),
        .btn = rgb.hex(0x241238), .ac = rgb.hex(0xFDB513), .on_ac = rgb.hex(0x120B1F),
        .ok = rgb.hex(0x04BEEF), .bad = rgb.hex(0xFF6961),
    },
};

var g_theme: usize = 2; // Dark / Light / Mattscreative

pub fn themeIndex() usize {
    return g_theme;
}

pub fn setTheme(idx: usize) void {
    g_theme = idx % PALETTES.len;
}

pub fn pal() *const Palette {
    return &PALETTES[g_theme];
}

/// matt-only: buttons get a cyan hover ring; nav active is cyan. Elsewhere gold.
pub fn isMatt() bool {
    return g_theme == 2;
}
