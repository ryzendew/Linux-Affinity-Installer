const std = @import("std");
const x11 = @import("x11sw.zig");
const sw = @import("sw.zig");

pub fn main() !void {
    var gpa = std.heap.smp_allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var win = try x11.Window.init(io);
    defer win.deinit();
    // draw pure red surface
    const w: usize = @intFromFloat(win.width);
    const h: usize = @intFromFloat(win.height);
    const px = try gpa.alloc(u8, w * h * 4);
    var i: usize = 0;
    while (i < px.len) : (i += 4) {
        px[i] = 0xF2; // R
        px[i + 1] = 0xA4; // G
        px[i + 2] = 0x5C; // B
        px[i + 3] = 0xFF;
    }
    win.present(px);
    // read back
    const img = win.ximg.?;
    const bpl: usize = @intCast(img.*.bytes_per_line);
    const dst = @as([*]u8, @ptrCast(img.*.data))[0 .. bpl * h];
    const mid = (h / 2) * bpl + (w / 2) * win.bytes_per_pixel;
    std.debug.print("pixel BGR? {x} {x} {x} (want mem B=5C G=A4 R=F2)\n", .{ dst[mid], dst[mid + 1], dst[mid + 2] });
}
