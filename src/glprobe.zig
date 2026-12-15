const std = @import("std");
pub extern "gl" fn glCreateShader(t: c_uint) callconv(.c) c_uint;
pub extern "gl" fn glGetError() callconv(.c) c_uint;
pub extern "gl" fn glGetString(k: c_uint) [*c]const u8;
extern "c" fn glXGetProcAddress(name: [*:0]const u8) ?*const anyopaque;
extern "c" fn glXGetProcAddressARB(name: [*:0]const u8) ?*const anyopaque;

pub fn main() !void {
    const via_arb: *const fn (t: c_uint) callconv(.c) c_uint = @ptrCast(glXGetProcAddressARB("glCreateShader").?);
    std.debug.print("glCreateShader via glXGetProcAddressARB(0x8B35) = {d} err=0x{x:0>4}\n", .{ via_arb(0x8B35), glGetError() });
    std.debug.print("glCreateShader direct(0x8B35) = {d} err=0x{x:0>4}\n", .{ glCreateShader(0x8B35), glGetError() });
    std.debug.print("glCreateShader direct(0x8B31) = {d} err=0x{x:0>4}\n", .{ glCreateShader(0x8B31), glGetError() });
}
