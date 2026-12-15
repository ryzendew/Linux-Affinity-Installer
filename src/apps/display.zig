//! Display-related runtime configuration: DPI scaling
//! (§ `set_dpi_scaling`). Writes `HKCU\Control Panel\Desktop\LogPixels`
//! through the prefix's own Wine — higher values make Affinity's UI larger.

const std = @import("std");
const task_mod = @import("../core/task.zig");
const provision = @import("../wine/provision.zig");
const winetricks = @import("../wine/winetricks.zig");
const log = @import("../core/applog.zig");

const RunCtx = provision.RunCtx;
const Task = task_mod.Task;

fn rcOf(t: *const Task) *const RunCtx {
    return @ptrCast(@alignCast(t.run_ctx.?));
}

fn setDpiStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const dpi: u32 = if (rc.dpi >= 96 and rc.dpi <= 480) rc.dpi else 96;
    const pct = (dpi * 100) / 96;
    t.logLineFmt("   setting DPI scaling to {d} ({d}%)…", .{ dpi, pct });

    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse {
        t.logLine("   Wine is not set up yet — run Set Up Wine first");
        return error.NoWine;
    };
    if (std.Io.Dir.cwd().statFile(t.io, wine_bin, .{})) |_| {} else |_| {
        t.logLineFmt("   Wine not found: {s}", .{wine_bin});
        return error.NoWine;
    }
    var env = try winetricks.buildEnvMap(t.alloc, rc, wine_bin);
    defer env.deinit();
    const value = try std.fmt.allocPrint(t.alloc, "{d}", .{dpi});
    const argv = [_][]const u8{
        wine_bin,
        "reg",
        "add",
        "HKEY_CURRENT_USER\\Control Panel\\Desktop",
        "/v",
        "LogPixels",
        "/t",
        "REG_DWORD",
        "/d",
        value,
        "/f",
    };
    t.runCommandEnv(&argv, .{ .raw = .fromSeconds(60), .clock = .awake }, &env, null) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLine("   failed to set DPI scaling");
        return error.Failed;
    };
    t.logLineFmt("   DPI scaling set to {d} ({d}%)", .{ dpi, pct });
    t.logLine("   restart Affinity applications for the change to take effect");
    log.info("prefix {s}: DPI scaling set to {d} ({d}%)", .{ rc.prefix_path, dpi, pct });
}


/// `_apply_auto_dpi_on_main_thread` (one-click): derive a DPI from the host
/// display resolution/scale and write LogPixels. Best-effort: no display
/// probe → skip with a log line, never fail the install.
fn envFloat(entries: []const [*:0]const u8, key: []const u8) ?f64 {
    for (entries) |entry| {
        const e = std.mem.span(entry);
        if (std.mem.startsWith(u8, e, key) and e.len > key.len and e[key.len] == '=') {
            const v = std.mem.trim(u8, e[key.len + 1 ..], " \t\r\n");
            if (v.len == 0) return null;
            return std.fmt.parseFloat(f64, v) catch null;
        }
    }
    return null;
}

fn detectScaleFactor(t: *Task, rc: *const RunCtx) f64 {
    if (envFloat(rc.environ_entries, "GDK_SCALE")) |v| if (v > 0) return v;
    if (envFloat(rc.environ_entries, "QT_SCALE_FACTOR")) |v| if (v > 0) return v;
    if (envFloat(rc.environ_entries, "WAYLAND_SCALE_FACTOR")) |v| if (v > 0) return v;
    // Xft.dpi is the closest X11 source; Qt's devicePixelRatio on X11/Wayland
    // is typically 1.0 under XWayland, so this is only a fallback hint.
    if (t.captureCommand(&.{ "xrdb", "-query" }, .{ .raw = .fromSeconds(5), .clock = .awake }, null)) |out| {
        var it = std.mem.splitScalar(u8, out, '\n');
        while (it.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (!std.mem.startsWith(u8, trimmed, "Xft.dpi:")) continue;
            const v = std.mem.trim(u8, trimmed["Xft.dpi:".len..], " \t\r");
            if (std.fmt.parseFloat(f64, v) catch null) |dpi| {
                if (dpi > 0) return dpi / 96.0;
            }
        }
    } else |_| {}
    return 1.0;
}

/// `_apply_auto_dpi_on_main_thread` (one-click): derive a DPI from the host
/// display resolution and scale factor and write LogPixels. Best-effort: no
/// display probe → skip with a log line, never fail the install.
fn autoDpiStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    var phys_w: u32 = 0;
    var phys_h: u32 = 0;
    if (t.captureCommand(&.{ "xrandr", "--current" }, .{ .raw = .fromSeconds(10), .clock = .awake }, null)) |out| {
        // first connected mode line: "  1920x1080     60.00*+"
        var it = std.mem.splitScalar(u8, out, '\n');
        while (it.next()) |line| {
            const x = std.mem.indexOfScalar(u8, line, 'x') orelse continue;
            if (x == 0) continue;
            var a = x;
            while (a > 0 and line[a - 1] >= '0' and line[a - 1] <= '9') a -= 1;
            var b = x + 1;
            while (b < line.len and line[b] >= '0' and line[b] <= '9') b += 1;
            if (a == x or b == x + 1) continue;
            if (std.mem.indexOfScalar(u8, line[b..], '*') == null) continue;
            phys_w = std.fmt.parseInt(u32, line[a..x], 10) catch continue;
            phys_h = std.fmt.parseInt(u32, line[x + 1 .. b], 10) catch continue;
            break;
        }
    } else |_| {}
    if (phys_w == 0 or phys_h == 0) {
        t.logLine("   Could not detect primary display; skipping auto DPI");
        return;
    }
    const dpr = detectScaleFactor(t, rc);
    const res_dpi: u32 = if (phys_w >= 3840 or phys_h >= 2160) 192 else if (phys_w >= 2560 or phys_h >= 1440) 144 else 96;
    var scale_dpi: u32 = @intFromFloat(@round((96.0 * dpr) / 12.0) * 12.0);
    if (scale_dpi < 96) scale_dpi = 96;
    if (scale_dpi > 480) scale_dpi = 480;
    const dpi: u32 = @max(res_dpi, scale_dpi);
    const percentage: u32 = @intFromFloat(@round((@as(f64, @floatFromInt(dpi)) / 96.0) * 100.0));
    t.logLineFmt("   Auto DPI detected: {d}x{d} at {d:.2}x scale -> DPI {d} ({d}%)", .{ phys_w, phys_h, dpr, dpi, percentage });

    var wbuf: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin = winetricks.prefixWinePath(rc, &wbuf) orelse {
        t.logLine("   Wine not available; skipping auto DPI");
        return;
    };
    var env = try winetricks.buildEnvMap(t.alloc, rc, wine_bin);
    defer env.deinit();
    const value = try std.fmt.allocPrint(t.alloc, "{d}", .{dpi});
    const argv = [_][]const u8{
        wine_bin, "reg", "add", "HKEY_CURRENT_USER\\Control Panel\\Desktop",
        "/v", "LogPixels", "/t", "REG_DWORD", "/d", value, "/f",
    };
    t.runCommandEnv(&argv, .{ .raw = .fromSeconds(60), .clock = .awake }, &env, null) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: Failed to write auto DPI ({s})", .{@errorName(err)});
        return;
    };
    t.logLineFmt("   Auto DPI set to {d} ({d}%); restart Affinity apps to apply", .{ dpi, percentage });
}
pub const steps = struct {
    pub const set_dpi = task_mod.Step{
        .name = "Set DPI scaling",
        .kind = .real,
        .expected_s = 5,
        .run = &setDpiStep,
    };
    pub const auto_dpi = task_mod.Step{
        .name = "Auto-configure DPI scaling",
        .kind = .real,
        .expected_s = 10,
        .run = &autoDpiStep,
    };
};
