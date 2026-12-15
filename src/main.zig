//! aol — Affinity on Linux, native (Zig).
//! Commands:
//!   aol doctor                  scan the machine (real reads only)
//!   aol pins                    list pinned download assets
//!   aol verify-pin <pin> <file> refuse a file that is not the pinned one
//!   aol gui [--bench|--shot]    cairo/pango vector UI (no GTK, no Qt)

const std = @import("std");
const Clock = std.Io.Clock;
const distro_mod = @import("platform/distro.zig");
const gpu_mod = @import("platform/gpu.zig");
const pins_mod = @import("platform/pins.zig");
const paths_mod = @import("platform/paths.zig");
const provision = @import("wine/provision.zig");
const fetch = @import("net/fetch.zig");
const task_mod = @import("core/task.zig");
const plans_mod = @import("core/plans.zig");
const app_mod = @import("ui/app.zig");
const x11 = @import("ui/x11sw.zig");
const wlsw = @import("ui/wlsw.zig");
const applog = @import("core/applog.zig");
const reg_mod = @import("wine/reg.zig");
const winetricks_mod = @import("wine/winetricks.zig");
const manager_ctx = @import("manager/ctx.zig");
const manager_registry = @import("manager/registry.zig");
const manager_probe = @import("manager/probe.zig");
const manager_prefixstate = @import("manager/prefixstate.zig");
const manager_commands = @import("manager/commands.zig");
const manager_release = @import("manager/release.zig");
const manager_renderer = @import("manager/renderer.zig");
const manager_discover = @import("manager/discover.zig");
const manager_singleinstance = @import("manager/singleinstance.zig");
const manager_coldstart = @import("manager/coldstart.zig");
const cli = @import("cli.zig");
const gui_session = @import("gui_session.zig");

/// Panics (safety checks, @panic, segfault stubs) land in aol.log next to
/// the binary before the process aborts.
pub const panic = std.debug.FullPanic(logPanic);
fn logPanic(msg: []const u8, addr: ?usize) noreturn {
    applog.crash(msg, addr);
    std.process.abort();
}

/// Route Zig's own std.log messages into aol.log too; our fatal-signal
/// handler writes the crash + backtrace itself.
pub const std_options: std.Options = .{
    .logFn = stdLogFn,
    .enable_segfault_handler = false,
};
fn stdLogFn(
    comptime message_level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    var buf: [1800]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, format, args) catch "format error";
    const scope_text: []const u8 = if (scope == .default) "" else @tagName(scope);
    applog.stdLine(@tagName(message_level), scope_text, msg);
}

pub fn main(init: std.process.Init) !void {
    applog.init();
    run(init) catch |e| {
        // fatal error escaping a command — record it before the exit code
        applog.err("fatal: {s}", .{@errorName(e)});
        applog.stack();
        return e;
    };
}

fn run(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.gpa;
    // one-shot commands run in an arena — nothing to free individually
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();
    // collect argv (0.18: init.args)
    var args_list: std.ArrayList([]const u8) = .empty;
    var it = try std.process.Args.iterateAllocator(init.minimal.args, aa);
    while (it.next()) |a| try args_list.append(aa, a);
    var args = args_list.items;
    {
        const EnvOverride = struct { name: []const u8, value: []const u8 };
        var overrides: std.ArrayList(EnvOverride) = .empty;
        var clean: std.ArrayList([]const u8) = .empty;
        try clean.append(aa, args[0]);
        var saw_command = false;
        var ai: usize = 1;
        while (ai < args.len) : (ai += 1) {
            const arg = args[ai];
            const flag_name: ?[]const u8 = blk: {
                if (std.mem.eql(u8, arg, "--install-dir") or std.mem.startsWith(u8, arg, "--install-dir=")) break :blk "--install-dir";
                if (std.mem.eql(u8, arg, "--installer-file") or std.mem.startsWith(u8, arg, "--installer-file=")) break :blk "--installer-file";
                break :blk null;
            };
            if (flag_name) |fnm| {
                const env_name = if (std.mem.eql(u8, fnm, "--install-dir")) "AFFINITY_INSTALL_DIR" else "AFFINITY_INSTALLER_FILE";
                var value: []const u8 = "";
                if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
                    value = arg[eq + 1 ..];
                } else {
                    if (ai + 1 >= args.len) {
                        std.debug.print("{s} needs a value\n", .{fnm});
                        std.process.exit(2);
                    }
                    ai += 1;
                    value = args[ai];
                }
                try overrides.append(aa, .{ .name = env_name, .value = value });
                continue;
            }
            if (!saw_command and (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h"))) {
                return cli.printHelp();
            }
            if (!saw_command and std.mem.startsWith(u8, arg, "--")) {
                std.debug.print("unknown option {s}\nrun with --help for the options this accepts\n", .{arg});
                std.process.exit(2);
            }
            try clean.append(aa, arg);
            if (!saw_command and arg.len > 0 and arg[0] != '-') saw_command = true;
        }
        args = clean.items;
        var environ = init.minimal.environ;
        if (overrides.items.len > 0) {
            // Posix environ block: replace the overridden keys in a fresh
            // null-terminated slice owned by this arena.
            const base = init.minimal.environ.block.view().slice;
            var ptrs: std.ArrayList(?[*:0]const u8) = .empty;
            for (base) |entryz| {
                const s = std.mem.span(entryz);
                var skip = false;
                for (overrides.items) |ov| {
                    if (std.mem.startsWith(u8, s, ov.name) and s.len > ov.name.len and s[ov.name.len] == '=') {
                        skip = true;
                        break;
                    }
                }
                if (!skip) try ptrs.append(aa, @as(?[*:0]const u8, entryz));
            }
            for (overrides.items) |ov| {
                const z = try std.fmt.allocPrintSentinel(aa, "{s}={s}", .{ ov.name, ov.value }, 0);
                try ptrs.append(aa, @as(?[*:0]const u8, z.ptr));
            }
            const arr = try aa.alloc(?[*:0]const u8, ptrs.items.len + 1);
            @memcpy(arr[0..ptrs.items.len], ptrs.items);
            arr[ptrs.items.len] = null;
            environ = .{ .block = .{ .slice = arr[0..ptrs.items.len :null] } };
        }
        return dispatch(alloc, aa, io, environ, args);
    }
}

fn dispatch(alloc: std.mem.Allocator, aa: std.mem.Allocator, io: std.Io, environ: std.process.Environ, args: []const []const u8) !void {
    {
        var cmdline: std.ArrayList(u8) = .empty;
        for (args, 0..) |a, i| {
            if (i > 0) cmdline.append(aa, ' ') catch break;
            cmdline.appendSlice(aa, a) catch break;
        }
        if (cmdline.items.len > 0) applog.info("argv: {s}", .{cmdline.items});
    }

    // no command → launch the GUI (the product face)
    if (args.len < 2) return gui_session.cmdGui(alloc, io, environ, false, null, null);
    const cmd = args[1];

    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help")) {
        return cli.printHelp();
    } else if (std.mem.eql(u8, cmd, "doctor")) {
        return cli.cmdDoctor(aa, io, environ);
    } else if (std.mem.eql(u8, cmd, "pins")) {
        return cli.cmdPins();
    } else if (std.mem.eql(u8, cmd, "plans")) {
        return cli.cmdPlans();
    } else if (std.mem.eql(u8, cmd, "manager")) {
        const rest: []const []const u8 = if (args.len > 2) args[2..] else &.{};
        return cli.cmdManager(aa, io, environ, rest);
    } else if (std.mem.eql(u8, cmd, "task")) {
        if (args.len < 3) return cli.printHelp();
        return cli.cmdTask(aa, io, environ, args[2]);
    } else if (std.mem.eql(u8, cmd, "regget")) {
        // debug: read a value straight from the prefix's reg files
        // aol regget <HKLM|HKCU> <key\path> <value>
        if (args.len < 5) return cli.printHelp();
        const home = cli.homeOf(aa, environ);
        const prefix = paths_mod.installDirIo(aa, io, environ.block.view().slice, home) catch return error.InstallDir;
        const v = reg_mod.readValue(aa, io, prefix, args[2], args[3], args[4]) orelse {
            try std.Io.File.stdout().writeStreamingAll(io, "(not found)\n");
            return;
        };
        var ob: [512]u8 = undefined;
        const msg = switch (v) {
            .dword => |d| try std.fmt.bufPrint(&ob, "dword {d} (0x{x})\n", .{ d, d }),
            .str => |s| try std.fmt.bufPrint(&ob, "str \"{s}\"\n", .{s}),
            .raw => |r| try std.fmt.bufPrint(&ob, "raw \"{s}\"\n", .{r}),
        };
        try std.Io.File.stdout().writeStreamingAll(io, msg);
    } else if (std.mem.eql(u8, cmd, "verify-pin")) {
        if (args.len < 4) return cli.printHelp();
        return cli.cmdVerifyPin(aa, io, args[2], args[3]);
    } else if (std.mem.eql(u8, cmd, "crypt32")) {
        // debug: the repair_crypt32_override step alone, on the live prefix
        return cli.cmdCrypt32(aa, io, environ);
    } else if (std.mem.eql(u8, cmd, "fetch")) {
        if (args.len < 4) return cli.printHelp();
        return cli.cmdFetch(aa, io, args[2], args[3]);
    } else if (std.mem.eql(u8, cmd, "gui")) {
        var bench = false;
        var shot: ?[]const u8 = null;
        var run_action: ?[]const u8 = null;
        var ai: usize = 2;
        while (ai < args.len) : (ai += 1) {
            if (std.mem.eql(u8, args[ai], "--bench")) bench = true;
            if (std.mem.eql(u8, args[ai], "--shot")) {
                shot = "";
                if (ai + 1 < args.len and !std.mem.startsWith(u8, args[ai + 1], "-")) {
                    ai += 1;
                    shot = args[ai];
                }
            }
            if (std.mem.eql(u8, args[ai], "--run")) {
                if (ai + 1 < args.len) {
                    ai += 1;
                    run_action = args[ai];
                }
            }
        }
        return gui_session.cmdGui(alloc, io, environ, bench, shot, run_action);
    } else {
        std.debug.print("unknown command: {s}\n", .{cmd});
        applog.warn("unknown command: {s}", .{cmd});
        return cli.printHelp();
    }
}

fn homeOf(alloc: std.mem.Allocator, environ: std.process.Environ) []const u8 {
    // scan the raw POSIX environment for HOME=
    for (environ.block.view().slice) |entry| {
        const s = std.mem.span(entry);
        if (std.mem.startsWith(u8, s, "HOME=")) return alloc.dupe(u8, s[5..]) catch "~";
    }
    return "~";
}

// pull in every module's test blocks so `zig build test` runs them all
test {
    _ = @import("core/task.zig");
    _ = @import("wine/reg.zig");
    _ = @import("core/pkgs.zig");
    _ = @import("core/plans.zig");
    _ = @import("core/goldens.zig");
    _ = @import("platform/distro.zig");
    _ = @import("platform/gpu.zig");
    _ = @import("platform/pins.zig");
    _ = @import("platform/process.zig");
    _ = @import("platform/proc.zig");
    _ = @import("health.zig");
    _ = @import("apps/gpucfg.zig");
    _ = @import("apps/fonts.zig");
    _ = @import("apps/install.zig");
    _ = @import("apps/winmeta.zig");
    _ = @import("apps/render_test.zig");
    _ = @import("apps/install_test.zig");
    _ = @import("apps/fonts_test.zig");
    _ = @import("apps/desktop_test.zig");
    _ = @import("core/task_test.zig");
    _ = @import("manager/liveness_test.zig");
    _ = @import("manager/snapshots_test.zig");
    _ = @import("manager/installer_test.zig");
    _ = @import("manager/registry_test.zig");
    _ = @import("manager/prefsseed_test.zig");
    _ = @import("manager/backups_test.zig");
    _ = @import("manager/maintenance_test.zig");
}
