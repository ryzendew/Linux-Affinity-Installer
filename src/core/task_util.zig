//! Time/progress helpers for the task runner (io-free, poll-safe).

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

pub fn monoNs() i96 {
    if (builtin.link_libc) {
        var ts: posix.timespec = undefined;
        if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
        return @as(i96, ts.sec) * std.time.ns_per_s + ts.nsec;
    } else {
        var ts: posix.timespec = undefined;
        const rc = posix.system.clock_gettime(posix.CLOCK.MONOTONIC, &ts);
        switch (posix.errno(rc)) {
            .SUCCESS => return @as(i96, @intCast(ts.sec)) * std.time.ns_per_s + @as(i96, @intCast(ts.nsec)),
            else => return 0,
        }
    }
}


pub fn creep(elapsed_s: f64, expected_s: f64) f64 {
    if (expected_s <= 0) return 0.95;
    return 0.95 * (1.0 - @exp(-elapsed_s / expected_s));
}


pub fn simulatedSeconds(expected_s: f64) f64 {
    return @min(4.0, @max(0.5, expected_s / 60.0));
}


