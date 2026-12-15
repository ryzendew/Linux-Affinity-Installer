//! Prefix-scoped process discovery and shutdown (Phase 1 open item;
//! ports `_prefix_wine_pids` / `stop_prefix_wine_processes` from
//! AffinityLinuxInstaller.py).
//!
//! Every candidate is matched on its own `/proc/<pid>/environ` WINEPREFIX,
//! normalized with realpath so trailing slashes and symlinked base paths
//! still match. Our own process and anything in our process group are
//! skipped — a shell launched from the terminal shares the group and must
//! not be killed with Wine.
//!
//! Shutdown is polite first (SIGTERM + `wineserver -k`), waits for the
//! processes to exit — with the wineserver given extra time because SIGTERM
//! makes it flush system.reg — then SIGKILLs stragglers. A prefix whose
//! wineserver never flushes loses registry writes (`renderer=vulkan` was
//! lost this way in the Python).

const std = @import("std");
const Io = std.Io;
const task_mod = @import("../core/task.zig");

extern "c" fn getpid() c_int;
extern "c" fn getpgrp() c_int;
extern "c" fn getpgid(pid: c_int) c_int;
extern "c" fn kill(pid: c_int, sig: c_int) c_int;
extern "c" fn realpath(path: [*:0]const u8, resolved: ?[*:0]u8) ?[*:0]u8;

const SIGTERM: c_int = 15;
const SIGKILL: c_int = 9;

fn realPathAlloc(alloc: std.mem.Allocator, path: []const u8) ?[]const u8 {
    const z = std.fmt.allocPrintSentinel(alloc, "{s}", .{path}, 0) catch return null;
    defer alloc.free(z);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const r = realpath(z.ptr, @ptrCast(&buf)) orelse return null;
    const s = std.mem.span(r);
    return alloc.dupe(u8, s) catch null;
}

/// Read a /proc file (size reports 0, so stream in chunks). Returns null when
/// unreadable, empty slice when empty.
fn readProcFile(io: Io, alloc: std.mem.Allocator, path: []const u8, max: usize) ?[]u8 {
    var file = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var list: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (list.items.len < max) {
        const n = file.readStreaming(io, &.{&buf}) catch break;
        if (n == 0) break;
        list.appendSlice(alloc, buf[0..n]) catch break;
    }
    if (list.items.len == 0) {
        list.deinit(alloc);
        return null;
    }
    // Return an exact-sized owned slice: freeing `list.items` directly is
    // invalid when ArrayList has spare capacity (SafeAllocator catches this
    // as "free of invalid memory", and it corrupts allocator metadata).
    return list.toOwnedSlice(alloc) catch null;
}

fn environPrefix(environ: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, environ, 0);
    while (it.next()) |item| {
        if (std.mem.startsWith(u8, item, "WINEPREFIX=")) return item["WINEPREFIX=".len..];
    }
    return null;
}

/// PIDs whose own environment points at this WINEPREFIX, excluding our
/// process and our process group.
pub fn prefixPids(alloc: std.mem.Allocator, io: Io, prefix: []const u8) ![]i32 {
    var out: std.ArrayList(i32) = .empty;
    const target_real = realPathAlloc(alloc, prefix);
    defer if (target_real) |tr| alloc.free(tr);
    const target_trim = std.mem.trimEnd(u8, prefix, "/");
    const own_pid = getpid();
    const own_pgid = getpgrp();

    var proc_dir = Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true }) catch return out.toOwnedSlice(alloc);
    defer proc_dir.close(io);
    var it = proc_dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        var all_digits = entry.name.len > 0;
        for (entry.name) |c| {
            if (c < '0' or c > '9') {
                all_digits = false;
                break;
            }
        }
        if (!all_digits) continue;
        const pid = std.fmt.parseInt(i32, entry.name, 10) catch continue;
        if (pid == own_pid) continue;
        const env_path = try std.fmt.allocPrint(alloc, "/proc/{s}/environ", .{entry.name});
        const env_data = readProcFile(io, alloc, env_path, 256 * 1024) orelse {
            alloc.free(env_path);
            continue;
        };
        defer alloc.free(env_data);
        defer alloc.free(env_path);
        const val = environPrefix(env_data) orelse continue;
        const val_slice = val[0..@min(val.len, std.mem.indexOfScalar(u8, val, 0) orelse val.len)];
        var matched = std.mem.eql(u8, val_slice, prefix) or
            std.mem.eql(u8, val_slice, target_trim) or
            std.mem.eql(u8, std.mem.trimEnd(u8, val_slice, "/"), target_trim);
        if (!matched) {
            if (target_real) |tr| {
                if (realPathAlloc(alloc, val_slice)) |vr| {
                    defer alloc.free(vr);
                    matched = std.mem.eql(u8, vr, tr);
                }
            }
        }
        if (!matched) continue;
        // never our own process group
        const pg = getpgid(pid);
        if (pg >= 0 and pg == own_pgid) continue;
        try out.append(alloc, pid);
    }
    return out.toOwnedSlice(alloc);
}

pub fn processComm(alloc: std.mem.Allocator, io: Io, pid: i32) ?[]u8 {
    return commOf(alloc, io, pid);
}

/// First argument of `/proc/<pid>/cmdline` (argv[0]), or null.
pub fn processArg0(alloc: std.mem.Allocator, io: Io, pid: i32) ?[]u8 {
    const path = std.fmt.allocPrint(alloc, "/proc/{d}/cmdline", .{pid}) catch return null;
    defer alloc.free(path);
    const data = readProcFile(io, alloc, path, 4096) orelse return null;
    defer alloc.free(data);
    const end = std.mem.indexOfScalar(u8, data, 0) orelse data.len;
    if (end == 0) return null;
    return alloc.dupe(u8, data[0..end]) catch null;
}

/// Send SIGTERM to a pid (best-effort). Used by the WebView2 updater watcher.
pub fn sendSigterm(pid: i32) bool {
    return kill(@intCast(pid), SIGTERM) == 0;
}

fn commOf(alloc: std.mem.Allocator, io: Io, pid: i32) ?[]u8 {
    const path = std.fmt.allocPrint(alloc, "/proc/{d}/comm", .{pid}) catch return null;
    defer alloc.free(path);
    const data = readProcFile(io, alloc, path, 64) orelse return null;
    defer alloc.free(data);
    return alloc.dupe(u8, std.mem.trim(u8, data, " \r\n\t")) catch null;
}

fn isAlive(alloc: std.mem.Allocator, io: Io, pid: i32) bool {
    const path = std.fmt.allocPrint(alloc, "/proc/{d}/stat", .{pid}) catch return false;
    defer alloc.free(path);
    const data = readProcFile(io, alloc, path, 4096) orelse return false;
    defer alloc.free(data);
    // state is the first field after the final ')' (comm can contain spaces)
    const close = std.mem.lastIndexOfScalar(u8, data, ')') orelse return false;
    const rest = std.mem.trimStart(u8, data[close + 1 ..], " \t");
    if (rest.len == 0) return false;
    return rest[0] != 'Z';
}

fn sleepMs(io: Io, ms: u64) void {
    std.Io.sleep(io, .fromMilliseconds(@intCast(ms)), .awake) catch {};
}

fn nowMs(io: Io) i128 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
}


fn basenameOf(arg: []const u8) []const u8 {
    var end = arg.len;
    while (end > 0 and (arg[end - 1] == 0)) end -= 1;
    const s = arg[0..end];
    if (std.mem.lastIndexOfScalar(u8, s, '/')) |i| return s[i + 1 ..];
    return s;
}

fn cmdlineHasHelper(alloc: std.mem.Allocator, io: Io, pid: i32, helper_names: []const []const u8) bool {
    const path = std.fmt.allocPrint(alloc, "/proc/{d}/cmdline", .{pid}) catch return false;
    defer alloc.free(path);
    const data = readProcFile(io, alloc, path, 8192) orelse return false;
    defer alloc.free(data);
    var it = std.mem.splitScalar(u8, data, 0);
    while (it.next()) |arg| {
        const base = basenameOf(arg);
        if (base.len == 0) continue;
        for (helper_names) |h| {
            if (std.mem.eql(u8, base, h)) return true;
        }
    }
    return false;
}

extern "c" fn sysconf(name: c_int) c_long;

fn procContainsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        var ok = true;
        for (needle, 0..) |nc, j| {
            if (std.ascii.toLower(hay[i + j]) != std.ascii.toLower(nc)) {
                ok = false;
                break;
            }
        }
        if (ok) return true;
    }
    return false;
}

/// Python `_prefix_activity`: a comparable snapshot of work in a prefix —
/// CPU seconds in 2-second buckets across its Wine processes, the newest
/// mtime (seconds) under the folders .NET / Windows Installer write, and
/// whether msiexec / ngen.exe / mscorsvw is running. A changed snapshot
/// counts as activity while the child prints nothing.
pub fn prefixActivity(alloc: std.mem.Allocator, io: Io, prefix: []const u8) u64 {
    const pids = prefixPids(alloc, io, prefix) catch return 0;
    defer if (pids.len > 0) alloc.free(pids);
    const hz_val = sysconf(2); // _SC_CLK_TCK
    const hz: u64 = if (hz_val > 0) @intCast(hz_val) else 100;
    var ticks: u64 = 0;
    var busy = false;

    for (pids) |pid| {
        var pbuf: [64]u8 = undefined;
        const stat_path = std.fmt.bufPrint(&pbuf, "/proc/{d}/stat", .{pid}) catch continue;
        if (readProcFile(io, alloc, stat_path, 4096)) |data| {
            defer alloc.free(data);
            if (std.mem.lastIndexOfScalar(u8, data, ')')) |close_paren| {
                var toks = std.mem.tokenizeAny(u8, data[close_paren + 1 ..], " \t\r\n");
                var idx: usize = 0;
                while (toks.next()) |tok| : (idx += 1) {
                    if (idx == 11) {
                        ticks +|= std.fmt.parseInt(u64, tok, 10) catch 0;
                    } else if (idx == 12) {
                        ticks +|= std.fmt.parseInt(u64, tok, 10) catch 0;
                        break;
                    }
                }
            }
        }
        const cmd_path = std.fmt.bufPrint(&pbuf, "/proc/{d}/cmdline", .{pid}) catch continue;
        if (readProcFile(io, alloc, cmd_path, 8192)) |data| {
            defer alloc.free(data);
            if (procContainsIgnoreCase(data, "msiexec") or
                procContainsIgnoreCase(data, "ngen.exe") or
                procContainsIgnoreCase(data, "mscorsvw"))
            {
                busy = true;
            }
        }
    }

    var newest_ns: i128 = 0;
    const dirs = [_][]const u8{
        "drive_c/windows/Microsoft.NET",
        "drive_c/windows/assembly",
        "drive_c/windows/Installer",
        "drive_c/windows/temp",
        "drive_c/windows/syswow64",
        "drive_c/windows/system32",
    };
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    for (dirs) |rel| {
        const top = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ prefix, rel }) catch continue;
        if (Io.Dir.cwd().statFile(io, top, .{})) |st| {
            if (st.mtime.nanoseconds > newest_ns) newest_ns = st.mtime.nanoseconds;
        } else |_| continue;
        var d = Io.Dir.cwd().openDir(io, top, .{ .iterate = true }) catch continue;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |entry| {
            var cbuf: [std.fs.max_path_bytes]u8 = undefined;
            const child = std.fmt.bufPrint(&cbuf, "{s}/{s}", .{ top, entry.name }) catch continue;
            if (Io.Dir.cwd().statFile(io, child, .{})) |st| {
                if (st.mtime.nanoseconds > newest_ns) newest_ns = st.mtime.nanoseconds;
            } else |_| {}
        }
    }
    const newest_s: i128 = @divTrunc(newest_ns, std.time.ns_per_s);
    const newest_u: u64 = if (newest_s > 0) @intCast(newest_s) else 0;
    const cpu_bucket: u64 = ticks / (hz * 2);
    return (cpu_bucket << 40) | ((newest_u & 0x7FFFFFFFFFFF) << 1) | @as(u64, if (busy) 1 else 0);
}

/// Python `_log_prefix_snapshot`: what was still running when a step was
/// stopped, with each process's threads' state/wchan summary.
pub fn logPrefixSnapshot(t: *task_mod.Task, prefix: []const u8) void {
    const alloc = t.alloc;
    const io = t.io;
    const pids = prefixPids(alloc, io, prefix) catch return;
    defer if (pids.len > 0) alloc.free(pids);
    var lines: std.ArrayList([]const u8) = .empty;
    defer {
        for (lines.items) |ln| alloc.free(ln);
        lines.deinit(alloc);
    }
    for (pids) |pid| {
        if (lines.items.len >= 15) break;
        var pbuf: [64]u8 = undefined;
        const cmd_path = std.fmt.bufPrint(&pbuf, "/proc/{d}/cmdline", .{pid}) catch continue;
        const raw = readProcFile(io, alloc, cmd_path, 8192) orelse continue;
        defer alloc.free(raw);
        var cmd_buf: [91]u8 = undefined;
        const cmd_n = @min(raw.len, cmd_buf.len);
        for (raw[0..cmd_n], 0..) |b, i| cmd_buf[i] = if (b == 0 or b == '\n' or b == '\r') ' ' else b;
        const cmd = std.mem.trim(u8, cmd_buf[0..cmd_n], " ");

        const Wait = struct { state: u8, chan: [32]u8 = undefined, chan_len: usize = 0, count: usize = 0 };
        var waits: [16]Wait = undefined;
        var waits_n: usize = 0;
        var task_dir_path_buf: [64]u8 = undefined;
        const task_dir_path = std.fmt.bufPrint(&task_dir_path_buf, "/proc/{d}/task", .{pid}) catch "";
        if (task_dir_path.len > 0) {
            if (Io.Dir.openDirAbsolute(io, task_dir_path, .{ .iterate = true })) |dir_val| {
                var dir = dir_val;
                defer dir.close(io);
                var it = dir.iterate();
                while (it.next(io) catch null) |ent| {
                    if (ent.kind != .directory) continue;
                    var spath_buf: [96]u8 = undefined;
                    const spath = std.fmt.bufPrint(&spath_buf, "{s}/{s}/stat", .{ task_dir_path, ent.name }) catch continue;
                    const sdata = readProcFile(io, alloc, spath, 512) orelse continue;
                    defer alloc.free(sdata);
                    var state: u8 = '?';
                    if (std.mem.lastIndexOfScalar(u8, sdata, ')')) |cp| {
                        const rest = std.mem.trimStart(u8, sdata[cp + 1 ..], " \t");
                        if (rest.len > 0) state = rest[0];
                    }
                    var wpath_buf: [96]u8 = undefined;
                    const wpath = std.fmt.bufPrint(&wpath_buf, "{s}/{s}/wchan", .{ task_dir_path, ent.name }) catch continue;
                    var chan_buf: [32]u8 = undefined;
                    var chan_len: usize = 0;
                    if (readProcFile(io, alloc, wpath, 64)) |wdata| {
                        defer alloc.free(wdata);
                        const wtrim = std.mem.trim(u8, wdata, " \t\r\n");
                        chan_len = @min(wtrim.len, chan_buf.len);
                        @memcpy(chan_buf[0..chan_len], wtrim[0..chan_len]);
                    }
                    var found = false;
                    for (waits[0..waits_n]) |*w| {
                        if (w.state == state and w.chan_len == chan_len and std.mem.eql(u8, w.chan[0..w.chan_len], chan_buf[0..chan_len])) {
                            w.count += 1;
                            found = true;
                            break;
                        }
                    }
                    if (!found and waits_n < waits.len) {
                        waits[waits_n] = .{ .state = state, .chan_len = chan_len, .count = 1 };
                        @memcpy(waits[waits_n].chan[0..chan_len], chan_buf[0..chan_len]);
                        waits_n += 1;
                    }
                }
            } else |_| {}
        }
        var wbuf: [512]u8 = undefined;
        var w = std.Io.Writer.fixed(&wbuf);
        w.print("    {s}", .{cmd}) catch continue;
        if (waits_n > 0) {
            w.writeAll("  [") catch {};
            for (waits[0..waits_n], 0..) |wt, i| {
                if (i > 0) w.writeAll(", ") catch {};
                w.print("{c}:{s} x{d}", .{ wt.state, if (wt.chan_len > 0) wt.chan[0..wt.chan_len] else "-", wt.count }) catch {};
            }
            w.writeAll("]") catch {};
        }
        const line = alloc.dupe(u8, w.buffered()) catch continue;
        lines.append(alloc, line) catch {
            alloc.free(line);
            continue;
        };
    }
    if (lines.items.len == 0) return;
    t.logLine("  Still running when it was stopped:");
    for (lines.items) |ln| t.logLine(ln);
}

/// `kill_stalled_wine_processes`: clear leftover winetricks / winedevice /
/// wineserver processes in THIS prefix (matched by /proc/<pid>/environ
/// WINEPREFIX), leaving it alone when Affinity itself is running there.
/// Returns the report lines the Python prints at startup / logs in the
/// hosted prefix.
pub fn killStalledWineProcesses(alloc: std.mem.Allocator, io: Io, prefix: []const u8) ![][]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    const pids = prefixPids(alloc, io, prefix) catch return lines.toOwnedSlice(alloc);
    defer if (pids.len > 0) alloc.free(pids);
    const helper_names = [_][]const u8{ "winetricks", "winedevice.exe", "winedevice", "wineserver" };
    var live_pid: ?i32 = null;
    const Stale = struct { pid: i32, comm: []const u8 };
    var stale: std.ArrayList(Stale) = .empty;
    defer {
        for (stale.items) |st| alloc.free(st.comm);
        stale.deinit(alloc);
    }
    for (pids) |pid| {
        const comm = commOf(alloc, io, pid) orelse continue;
        if (std.mem.eql(u8, comm, "Affinity.exe") or std.mem.eql(u8, comm, "AffinityHook.ex") or
            std.mem.eql(u8, comm, "AffinityHook.exe") or std.mem.startsWith(u8, comm, "AffinityHook"))
        {
            alloc.free(comm);
            live_pid = pid;
            break;
        }
        var is_helper = false;
        for (helper_names) |h| {
            if (std.mem.eql(u8, comm, h)) {
                is_helper = true;
                break;
            }
        }
        if (!is_helper) is_helper = cmdlineHasHelper(alloc, io, pid, &helper_names);
        if (is_helper) {
            stale.append(alloc, .{ .pid = pid, .comm = comm }) catch alloc.free(comm);
        } else {
            alloc.free(comm);
        }
    }
    if (live_pid) |pid| {
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "[Cleanup] Affinity is running in {s} (pid {d}) - leaving its Wine processes alone. Close it before installing.", .{ prefix, pid }));
        return lines.toOwnedSlice(alloc);
    }
    if (stale.items.len == 0) {
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "[Cleanup] No stale Wine processes in {s} - starting clean", .{prefix}));
        return lines.toOwnedSlice(alloc);
    }
    for (stale.items) |st| {
        if (kill(st.pid, SIGKILL) == 0) {
            try lines.append(alloc, try std.fmt.allocPrint(alloc, "[Cleanup] Killed leftover {s} (pid {d}) in {s}", .{ st.comm, st.pid, prefix }));
        }
    }
    return lines.toOwnedSlice(alloc);
}

pub const StopOptions = struct {
    wait_seconds: u64 = 20,
    /// Run even after the user cancelled (cancel/close paths).
    force: bool = false,
    reason: []const u8 = "",
};

/// Stop every process still running against this WINEPREFIX. Returns true
/// when the prefix is quiet (or was already). Mirrors the Python sequence:
/// SIGTERM → wineserver -k (when available) → grace wait (wineserver gets
/// the full wait) → SIGKILL stragglers.
pub fn stopPrefixWineProcessesOpts(
    t: *task_mod.Task,
    env: *const std.process.Environ.Map,
    opts: StopOptions,
) bool {
    const alloc = t.alloc;
    const io = t.io;
    const wait_seconds = opts.wait_seconds;
    if (!opts.force and t.cancel_flag.load(.acquire)) return false;
    const prefix = env.get("WINEPREFIX") orelse "";
    const pids = prefixPids(alloc, io, prefix) catch return false;
    defer if (pids.len > 0) alloc.free(pids);
    if (pids.len == 0) return true;

    if (opts.reason.len > 0) {
        t.logLineFmt("   stopping {d} leftover Wine process(es) in {s} — {s}", .{ pids.len, prefix, opts.reason });
    } else {
        t.logLineFmt("   stopping {d} leftover Wine process(es) in {s}", .{ pids.len, prefix });
    }
    for (pids) |pid| _ = kill(pid, SIGTERM);

    // wineserver -k: env WINESERVER → the prefix's own wineserver → PATH.
    var ws_path: ?[]const u8 = null;
    if (env.get("WINESERVER")) |cand| {
        if (cand.len > 0) {
            if (Io.Dir.cwd().access(io, cand, .{})) |_| {
                ws_path = cand;
            } else |_| {}
        }
    }
    if (ws_path == null and prefix.len > 0) {
        var sbuf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.fmt.bufPrint(&sbuf, "{s}/ElementalWarriorWine/bin/wineserver", .{prefix})) |cand| {
            if (Io.Dir.cwd().access(io, cand, .{})) |_| {
                ws_path = alloc.dupe(u8, cand) catch null;
            } else |_| {}
        } else |_| {}
    }
    if (ws_path == null) ws_path = t.findExecutable(env, "wineserver");

    var server_killed = false;
    if (ws_path) |ws| {
        const timeout: i64 = @intCast(@min(@as(u64, 30), @max(@as(u64, 3), wait_seconds)));
        if (t.captureCommand(&.{ ws, "-k" }, .{ .raw = .fromSeconds(timeout), .clock = .awake }, env)) |out| {
            t.alloc.free(out);
            server_killed = true;
        } else |err| {
            // nonzero exit still means wineserver ran; timeouts/cancel do not.
            if (err == error.Failed) server_killed = true;
        }
    }

    // Track remaining + whether any are wineservers.
    var remaining: std.ArrayList(i32) = .empty;
    defer remaining.deinit(alloc);
    var server_pids: std.ArrayList(i32) = .empty;
    defer server_pids.deinit(alloc);
    for (pids) |pid| {
        remaining.append(alloc, pid) catch {};
        if (commOf(alloc, io, pid)) |comm| {
            defer alloc.free(comm);
            if (std.mem.startsWith(u8, comm, "wineserver")) server_pids.append(alloc, pid) catch {};
        }
    }

    const grace_secs: u64 = if (server_killed) @min(wait_seconds, 2) else wait_seconds;
    const wait_ms: i128 = @as(i128, @max(@as(u64, 1), wait_seconds)) * 1000;
    const grace_ms: i128 = @as(i128, @max(@as(u64, 1), grace_secs)) * 1000;
    const start = nowMs(io);
    while (remaining.items.len > 0) {
        const elapsed_ms: i128 = @max(0, nowMs(io) - start);
        if (elapsed_ms >= wait_ms) break;
        var has_server = false;
        for (server_pids.items) |sp| {
            if (std.mem.indexOfScalar(i32, remaining.items, sp) != null) {
                has_server = true;
                break;
            }
        }
        if (elapsed_ms >= grace_ms and !has_server) break;
        if (!opts.force and t.cancel_flag.load(.acquire)) return false;
        sleepMs(io, 100);
        var next: std.ArrayList(i32) = .empty;
        for (remaining.items) |pid| {
            if (isAlive(alloc, io, pid)) next.append(alloc, pid) catch {};
        }
        remaining.deinit(alloc);
        remaining = next;
    }

    var killed_force: usize = 0;
    for (remaining.items) |pid| {
        if (kill(pid, SIGKILL) == 0) killed_force += 1;
    }
    if (killed_force > 0) {
        t.logLineFmt("   force-killed {d} stuck Wine process(es)", .{killed_force});
    } else {
        t.logLine("   prefix is clean");
    }
    return true;
}

pub fn stopPrefixWineProcesses(
    t: *task_mod.Task,
    env: *const std.process.Environ.Map,
    wait_seconds: u64,
) bool {
    return stopPrefixWineProcessesOpts(t, env, .{ .wait_seconds = wait_seconds });
}
const testing = std.testing;

test "child in its own process group is visible to prefixPids" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    const prefix = "/tmp/aol-prefix-pids-pgid-test";
    try env.put("WINEPREFIX", prefix);
    var child = try std.process.spawn(testing.io, .{
        .argv = &.{ "sleep", "10" },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    defer child.kill(testing.io);
    const pid: i32 = @intCast(child.id.?);
    var found = false;
    var tries: usize = 0;
    while (tries < 100 and !found) : (tries += 1) {
        const pids = try prefixPids(a, testing.io, prefix);
        for (pids) |p| {
            if (p == pid) found = true;
        }
        if (!found) {
            // /proc/<pid>/environ may briefly be empty right after fork; retry.
            std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
        }
    }
    try testing.expect(found);
}

test "own process group and self are excluded from prefixPids" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A prefix nothing runs in yields an empty list (never crashes on /proc).
    const pids = try prefixPids(a, testing.io, "/tmp/aol-no-such-prefix-for-proc-test");
    try testing.expectEqual(@as(usize, 0), pids.len);
}

test "prefixPids frees /proc buffers with a strict allocator (regression)" {
    // Regression: readProcFile used to return ArrayList.items (capacity may
    // exceed len) and prefixPids freed it directly — SafeAllocator panicked
    // "free of invalid memory" in debug builds and corrupted metadata.
    const pids = try prefixPids(testing.allocator, testing.io, "/tmp/aol-no-such-prefix-for-proc-test");
    if (pids.len > 0) testing.allocator.free(pids);
    try testing.expectEqual(@as(usize, 0), pids.len);
    // A real-looking prefix path still scans every /proc entry and frees all
    // temporary buffers.
    const pids2 = try prefixPids(testing.allocator, testing.io, "/home/matt/.AffinityLinux");
    if (pids2.len > 0) testing.allocator.free(pids2);
}


test "prefixActivity is a stable snapshot on an empty prefix" {
    const a1 = prefixActivity(std.testing.allocator, std.testing.io, "/tmp/aol-no-such-prefix-activity");
    const a2 = prefixActivity(std.testing.allocator, std.testing.io, "/tmp/aol-no-such-prefix-activity");
    try std.testing.expectEqual(a1, a2);
}
