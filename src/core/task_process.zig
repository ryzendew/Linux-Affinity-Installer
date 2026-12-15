//! Subprocess execution, streaming output, sudo handling, and command capture.

const std = @import("std");
const log = @import("applog.zig");
const process_mod = @import("../platform/process.zig");
const task_mod = @import("task.zig");
const Io = std.Io;
const Clock = std.Io.Clock;
const monoNs = @import("task_util.zig").monoNs;
const PromptView = task_mod.PromptView;
const PromptAnswer = task_mod.PromptAnswer;

pub fn runCommand(
        t: anytype,
        argv: []const []const u8,
        stall: Clock.Duration,
    ) !void {
        return t.runCommandEnv(argv, stall, null, null);
    }

const LineStream = struct {
    t: *task_mod.Task,
    pending: std.ArrayList(u8) = .empty,

    fn emitLine(self: *LineStream, raw: []const u8) void {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) return;
        self.t.logLine(line);
    }

    fn onBytes(opaque_ctx: ?*anyopaque, bytes: []const u8) void {
        const self: *LineStream = @ptrCast(@alignCast(opaque_ctx.?));
        self.pending.appendSlice(self.t.alloc, bytes) catch return;
        while (std.mem.indexOfScalar(u8, self.pending.items, '\n')) |nl| {
            const line = self.pending.items[0..nl];
            // copy? logLine dupes it, and orderedRemove compacts after.
            self.emitLine(line);
            const rest_len = self.pending.items.len - (nl + 1);
            if (rest_len > 0) std.mem.copyForwards(u8, self.pending.items[0..rest_len], self.pending.items[nl + 1 ..]);
            self.pending.items.len = rest_len;
        }
        if (self.pending.items.len > 8192) {
            self.emitLine(self.pending.items);
            self.pending.clearRetainingCapacity();
        }
    }

    fn flush(self: *LineStream) void {
        if (self.pending.items.len > 0) self.emitLine(self.pending.items);
        self.pending.clearRetainingCapacity();
        self.pending.deinit(self.t.alloc);
    }
};

/// Inherit the process environment (libc environ) into a map that can be
/// modified for the child. Python's run_command always builds a copy of the
/// host env and adds noninteractive/Wine vars even when no map is supplied.
fn baseEnvMap(alloc: std.mem.Allocator, env: ?*const std.process.Environ.Map) !std.process.Environ.Map {
    if (env) |e| return try e.clone(alloc);
    var m = std.process.Environ.Map.init(alloc);
    errdefer m.deinit();
    var i: usize = 0;
    while (std.c.environ[i]) |entryz| : (i += 1) {
        const s = std.mem.span(entryz);
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
        if (eq == 0) continue;
        try m.put(s[0..eq], s[eq + 1 ..]);
    }
    return m;
}

fn appendCapture(alloc: std.mem.Allocator, capture_out: ?*std.ArrayList(u8), bytes: []const u8) void {
    if (capture_out) |cap| cap.appendSlice(alloc, bytes) catch {};
}

pub fn taskLogLine(opaque_ctx: ?*anyopaque, line: []const u8) void {
    const task: *task_mod.Task = @ptrCast(@alignCast(opaque_ctx.?));
    task.logLine(line);
}

pub fn runCommandEnv(
    t: anytype,
    argv: []const []const u8,
    stall: Clock.Duration,
    env: ?*const std.process.Environ.Map,
    cwd: ?[]const u8,
) !void {
    return runCommandEnvInternal(t, argv, stall, env, cwd, null, null);
}

pub fn runCommandEnvMonitored(
    t: anytype,
    argv: []const []const u8,
    stall: Clock.Duration,
    env: ?*const std.process.Environ.Map,
    cwd: ?[]const u8,
    monitor: process_mod.StreamMonitor,
) !void {
    return runCommandEnvInternal(t, argv, stall, env, cwd, null, monitor);
}

/// Same execution path as runCommandEnv, also returning the complete captured
/// child output (used by the installer heuristics: version mismatch / error
/// markers). The output is still logged live like every other command.
pub fn runCommandEnvCapture(
    t: anytype,
    argv: []const []const u8,
    stall: Clock.Duration,
    env: ?*const std.process.Environ.Map,
    cwd: ?[]const u8,
    capture_out: *std.ArrayList(u8),
) !void {
    return runCommandEnvInternal(t, argv, stall, env, cwd, capture_out, null);
}

fn runCommandEnvInternal(
    t: anytype,
    argv: []const []const u8,
    stall: Clock.Duration,
    env: ?*const std.process.Environ.Map,
    cwd: ?[]const u8,
    capture_out: ?*std.ArrayList(u8),
    monitor: ?process_mod.StreamMonitor,
) !void {
    const task: *task_mod.Task = t;
    task.last_command_stalled = false;
    const chan = log.route(argv[0]);
    var cbuf: [1024]u8 = undefined;
    const cmdline = joinArgv(&cbuf, argv);
    log.info("cmd start: {s}", .{cmdline});
    if (chan != .none) log.chanLine(chan, "$ {s}", .{cmdline});

    // Every streamed command gets the Python streaming-loop notices
    // (half-stall wait, stall/hard-limit errors) even without an activity
    // probe; callers with a prefix (winetricks) add the probe via `monitor`.
    var mon: process_mod.StreamMonitor = monitor orelse .{};
    if (mon.display_cmd.len == 0) mon.display_cmd = cmdline;
    if (mon.log_line == null) {
        mon.log_ctx = @ptrCast(task);
        mon.log_line = &taskLogLine;
    }

    // The child always gets a full environment copy with the Python
    // run_command_streaming defaults; sudo additionally loses SUDO_ASKPASS.
    const is_sudo = argv.len > 0 and std.mem.eql(u8, argv[0], "sudo");
    var norm = baseEnvMap(task.alloc, env) catch return error.OutOfMemory;
    defer norm.deinit();
    norm.put("DEBIAN_FRONTEND", "noninteractive") catch return error.OutOfMemory;
    norm.put("NEEDRESTART_MODE", "a") catch return error.OutOfMemory;
    norm.put("DEBIAN_PRIORITY", "critical") catch return error.OutOfMemory;
    norm.put("APT_LISTCHANGES_FRONTEND", "none") catch return error.OutOfMemory;
    norm.put("LANG", "C") catch return error.OutOfMemory;
    norm.put("LC_ALL", "C") catch return error.OutOfMemory;
    if (norm.get("WINEBOOT_HIDE_DIALOG") == null) {
        norm.put("WINEBOOT_HIDE_DIALOG", "1") catch return error.OutOfMemory;
    }
    if (is_sudo) _ = norm.swapRemove("SUDO_ASKPASS");

    var eff_list: std.ArrayList([]const u8) = .empty;
    defer eff_list.deinit(task.alloc);
    var sudo_input_buf: [256]u8 = undefined;
    var sudo_input: ?[]const u8 = null;

    if (is_sudo) {
        // Graphical sessions: use pkexec so polkit/the desktop shows its
        // own password dialog (the DE's polkit agent). Headless/terminal
        // runs fall back to sudo -S with the engine's password prompt.
        const graphical = blk: {
            if (norm.get("WAYLAND_DISPLAY")) |v| if (v.len > 0) break :blk true;
            if (norm.get("DISPLAY")) |v| if (v.len > 0) break :blk true;
            break :blk false;
        };
        const pkexec_path = if (graphical) task.findExecutable(&norm, "pkexec") else null;
        if (pkexec_path) |pk| {
            // pkexec sanitizes the environment; wrap with env(1) so the
            // noninteractive package-manager variables still reach apt/dnf.
            try eff_list.appendSlice(task.alloc, &.{
                pk,
                "/usr/bin/env",
                "DEBIAN_FRONTEND=noninteractive",
                "NEEDRESTART_MODE=a",
                "DEBIAN_PRIORITY=critical",
                "APT_LISTCHANGES_FRONTEND=none",
                "LANG=C",
                "LC_ALL=C",
            });
            var idx: usize = 1;
            while (idx < argv.len and (std.mem.eql(u8, argv[idx], "-S") or
                std.mem.eql(u8, argv[idx], "-n") or
                std.mem.eql(u8, argv[idx], "-H") or
                std.mem.eql(u8, argv[idx], "-E"))) : (idx += 1) {}
            try eff_list.appendSlice(task.alloc, argv[idx..]);
            task.logLine("   asking for administrator privileges through the desktop (pkexec)…");
            const use_argv_pk: []const []const u8 = eff_list.items;
            var child_pk = process_mod.spawnProcessWithInput(task.io, use_argv_pk, &norm, cwd, null) catch |err| {
                log.err("cmd spawn failed: {s}: {s}", .{ cmdline, @errorName(err) });
                if (chan != .none) log.chanLine(chan, "SPAWN FAILED: {s}", .{@errorName(err)});
                return err;
            };
            var out_pk: std.ArrayList(u8) = .empty;
            defer out_pk.deinit(task.alloc);
            var stream_pk = LineStream{ .t = task };
            const t0_pk = monoNs();
            const term_pk = process_mod.streamOutputMonitored(&child_pk, &out_pk, task.alloc, task.io, task.effectiveStall(stall), &task.cancel_flag, .{ .ctx = &stream_pk, .onBytes = &LineStream.onBytes }, mon) catch |err| {
                if (err == error.Stalled) task.last_command_stalled = true;
                stream_pk.flush();
                appendCapture(task.alloc, capture_out, out_pk.items);
                log.warn("cmd interrupted after {d} ms: {s}: {s}", .{ @divTrunc(monoNs() - t0_pk, std.time.ns_per_ms), @errorName(err), cmdline });
                if (chan != .none) {
                    log.chanRaw(chan, out_pk.items);
                    log.chanLine(chan, "{s} after {d} ms", .{ @errorName(err), @divTrunc(monoNs() - t0_pk, std.time.ns_per_ms) });
                }
                return err;
            };
            stream_pk.flush();
            appendCapture(task.alloc, capture_out, out_pk.items);
            const ms_pk = @divTrunc(monoNs() - t0_pk, std.time.ns_per_ms);
            switch (term_pk) {
                .exited => |code| {
                    if (chan != .none) {
                        log.chanRaw(chan, out_pk.items);
                        log.chanLine(chan, "exit {d} ({d} ms)", .{ code, ms_pk });
                    }
                    if (code != 0) {
                        log.warn("cmd exit {d} ({d} ms): {s}", .{ code, ms_pk, cmdline });
                        if (code == 126) {
                            task.logLine("   administrator authentication cancelled or not authorized");
                            return error.AuthFailed;
                        }
                        if (code == 127) {
                            task.logLine("   pkexec could not run the command");
                        } else {
                            task.logLineFmt("   exit code {d}", .{code});
                        }
                        return error.Failed;
                    }
                    log.info("cmd exit 0 ({d} ms): {s}", .{ ms_pk, cmdline });
                    return;
                },
                else => {
                    if (chan != .none) {
                        log.chanRaw(chan, out_pk.items);
                        log.chanLine(chan, "KILLED BY SIGNAL ({d} ms)", .{ms_pk});
                    }
                    log.warn("cmd killed by signal ({d} ms): {s}", .{ ms_pk, cmdline });
                    task.logLine("   terminated by signal");
                    return error.Failed;
                },
            }
        }
        if (!task.ensureSudoPassword()) {
            task.logLine("   Authentication cancelled");
            return error.AuthFailed;
        }
        try eff_list.appendSlice(task.alloc, argv);
        if (argv.len > 1 and std.mem.eql(u8, argv[1], "-S")) {
            // already there
        } else if (argv.len > 1) {
            try eff_list.insert(task.alloc, 1, "-S");
        } else {
            try eff_list.append(task.alloc, "-S");
        }
        const line = std.fmt.bufPrint(&sudo_input_buf, "{s}\n", .{task.sudo_password_buf[0..task.sudo_password_len]}) catch return error.Failed;
        sudo_input = line;
    }
    const use_argv: []const []const u8 = if (is_sudo) eff_list.items else argv;

    var child = process_mod.spawnProcessWithInput(task.io, use_argv, &norm, cwd, sudo_input) catch |err| {
        log.err("cmd spawn failed: {s}: {s}", .{ cmdline, @errorName(err) });
        if (chan != .none) log.chanLine(chan, "SPAWN FAILED: {s}", .{@errorName(err)});
        return err;
    };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(task.alloc);
    var stream_ctx = LineStream{ .t = task };
    const t0 = monoNs();
    const term = process_mod.streamOutputMonitored(&child, &out, task.alloc, task.io, task.effectiveStall(stall), &task.cancel_flag, .{ .ctx = &stream_ctx, .onBytes = &LineStream.onBytes }, mon) catch |err| {
        if (err == error.Stalled) task.last_command_stalled = true;
        // surface whatever arrived before the failure (already streamed live)
        stream_ctx.flush();
        appendCapture(task.alloc, capture_out, out.items);
        log.warn("cmd interrupted after {d} ms: {s}: {s}", .{ @divTrunc(monoNs() - t0, std.time.ns_per_ms), @errorName(err), cmdline });
        if (chan != .none) {
            log.chanRaw(chan, out.items);
            log.chanLine(chan, "{s} after {d} ms", .{ @errorName(err), @divTrunc(monoNs() - t0, std.time.ns_per_ms) });
        }
        return err;
    };
    stream_ctx.flush();
    appendCapture(task.alloc, capture_out, out.items);
    const ms = @divTrunc(monoNs() - t0, std.time.ns_per_ms);
    switch (term) {
        .exited => |code| {
            if (chan != .none) {
                log.chanRaw(chan, out.items);
                log.chanLine(chan, "exit {d} ({d} ms)", .{ code, ms });
            }
            if (code != 0) {
                log.warn("cmd exit {d} ({d} ms): {s}", .{ code, ms, cmdline });
                task.logLineFmt("   exit code {d}", .{code});
                return error.Failed;
            }
            log.info("cmd exit 0 ({d} ms): {s}", .{ ms, cmdline });
        },
        else => {
            if (chan != .none) {
                log.chanRaw(chan, out.items);
                log.chanLine(chan, "KILLED BY SIGNAL ({d} ms)", .{ms});
            }
            log.warn("cmd killed by signal ({d} ms): {s}", .{ ms, cmdline });
            task.logLine("   terminated by signal");
            return error.Failed;
        },
    }
}
pub fn runBestEffort(
        t: anytype,
        argv: []const []const u8,
        stall: Clock.Duration,
        env: ?*const std.process.Environ.Map,
    ) void {
        t.runCommandEnv(argv, stall, env, null) catch |err| {
            if (err != error.Cancelled) {
                t.logLineFmt("   (continued: {s})", .{@errorName(err)});
            }
        };
    }

pub fn captureCommand(
        t: anytype,
        argv: []const []const u8,
        stall: Clock.Duration,
        env: ?*const std.process.Environ.Map,
    ) ![]u8 {
        var cbuf: [1024]u8 = undefined;
        const cmdline = joinArgv(&cbuf, argv);
        log.info("cmd capture: {s}", .{cmdline});
        var child = process_mod.spawnProcess(t.io, argv, env, null) catch |err| {
            log.err("cmd spawn failed: {s}: {s}", .{ cmdline, @errorName(err) });
            return err;
        };
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(t.alloc);
        const term = process_mod.streamOutput(&child, &out, t.alloc, t.io, t.effectiveStall(stall), &t.cancel_flag) catch |err| {
            log.warn("cmd capture interrupted: {s}: {s}", .{ @errorName(err), cmdline });
            if (out.items.len > 0) {
                var sbuf: [700]u8 = undefined;
                log.warn("cmd output: {s}", .{oneLineSnippet(&sbuf, out.items)});
            }
            return err;
        };
        switch (term) {
            .exited => |code| {
                if (code != 0) {
                    log.warn("cmd exit {d}: {s}", .{ code, cmdline });
                    if (out.items.len > 0) {
                        var sbuf: [700]u8 = undefined;
                        log.warn("cmd output: {s}", .{oneLineSnippet(&sbuf, out.items)});
                    }
                    return error.Failed;
                }
                log.info("cmd exit 0: {s}", .{cmdline});
            },
            else => {
                log.warn("cmd killed by signal: {s}", .{cmdline});
                return error.Failed;
            },
        }
        return out.toOwnedSlice(t.alloc);
    }

pub fn feedOutput(t: anytype, bytes: []const u8) void {
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |ln| {
            if (ln.len == 0) continue;
            t.logLine(ln);
        }
    }

pub fn findExecutable(t: anytype, env: ?*const std.process.Environ.Map, name: []const u8) ?[]const u8 {
        const path_env = if (env) |e| e.get("PATH") else null;
        const paths = path_env orelse "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
        var it = std.mem.splitScalar(u8, paths, ':');
        while (it.next()) |dir| {
            if (dir.len == 0) continue;
            const candidate = std.fmt.allocPrint(t.alloc, "{s}/{s}", .{ dir, name }) catch continue;
            const st = std.Io.Dir.cwd().statFile(t.io, candidate, .{}) catch continue;
            if (st.kind != .file) continue;
            if ((st.permissions.toMode() & 0o111) == 0) continue;
            return candidate;
        }
        return null;
    }

pub fn validateSudoPassword(t: anytype, password: []const u8) bool {
        var ibuf: [220]u8 = undefined;
        const input = std.fmt.bufPrint(&ibuf, "{s}\n", .{password}) catch return false;
        const argv = [_][]const u8{ "sudo", "-S", "true" };
        var venv = baseEnvMap(t.alloc, null) catch return false;
        defer venv.deinit();
        venv.put("LANG", "C") catch {};
        venv.put("LC_ALL", "C") catch {};
        _ = venv.swapRemove("SUDO_ASKPASS");
        var child = process_mod.spawnProcessWithInput(t.io, &argv, &venv, null, input) catch |err| {
            t.logLineFmt("   Password validation failed: {s}", .{@errorName(err)});
            return false;
        };
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(t.alloc);
        const term = process_mod.streamOutput(&child, &out, t.alloc, t.io, .{ .raw = .fromSeconds(15), .clock = .awake }, &t.cancel_flag) catch return false;
        const ok = switch (term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (ok) return true;
        const trimmed = std.mem.trim(u8, out.items, " \r\n\t");
        var lower_buf: [512]u8 = undefined;
        const n = @min(trimmed.len, lower_buf.len);
        const lower = std.ascii.lowerString(lower_buf[0..n], trimmed[0..n]);
        if (std.mem.indexOf(u8, lower, "incorrect password") != null or
            std.mem.indexOf(u8, lower, "sorry, try again") != null)
        {
            t.logLine("   Incorrect password");
        } else if (std.mem.indexOf(u8, lower, "terminal") != null or std.mem.indexOf(u8, lower, "tty") != null) {
            t.logLine("   Password rejected by sudo because a terminal is required on this system");
        } else if (std.mem.indexOf(u8, lower, "no askpass") != null or std.mem.indexOf(u8, lower, "no password") != null) {
            t.logLine("   Sudo could not authenticate without a password prompt helper");
        } else if (trimmed.len > 0) {
            t.logLineFmt("   Password validation failed: {s}", .{trimmed[0..@min(trimmed.len, 200)]});
        } else {
            t.logLine("   Password validation failed");
        }
        return false;
    }

pub fn ensureSudoPassword(t: anytype) bool {
        if (t.sudo_validated and t.sudo_password_len > 0) return true;
        var attempt: usize = 0;
        while (attempt < 3) : (attempt += 1) {
            const a = t.askPrompt(
                .password,
                "Administrator password",
                "This operation requires administrator privileges. Enter your password to continue.",
                &.{},
                0,
            );
            if (a.kind == .cancelled) return false;
            if (a.text.len == 0 or a.text.len > t.sudo_password_buf.len) {
                t.logLine("   Password validation failed");
                continue;
            }
            @memcpy(t.sudo_password_buf[0..a.text.len], a.text);
            t.sudo_password_len = a.text.len;
            if (t.validateSudoPassword(t.sudo_password_buf[0..t.sudo_password_len])) {
                t.sudo_validated = true;
                t.logLine("   Authentication successful");
                return true;
            }
            t.sudo_password_len = 0;
            t.sudo_validated = false;
            t.logLine("   Authentication failed. Please try again.");
        }
        return false;
    }

pub fn joinArgv(buf: []u8, argv: []const []const u8) []const u8 {
        var fbs = std.Io.Writer.fixed(buf);
        for (argv, 0..) |a, i| {
            if (i > 0) fbs.writeByte(' ') catch break;
            fbs.writeAll(a) catch break;
        }
        return fbs.buffered();
    }

pub fn oneLineSnippet(buf: []u8, text: []const u8) []const u8 {
        var n: usize = 0;
        for (text) |c| {
            if (n >= buf.len) break;
            buf[n] = if (c == '\n' or c == '\r' or c == '\t') ' ' else c;
            n += 1;
        }
        return buf[0..n];
    }
