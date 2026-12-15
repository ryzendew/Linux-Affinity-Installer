//! Automatic crash/error/activity log — appended to `aol.log` next to the
//! executable, with `wine.log` and `winetricks.log` beside it.
//!
//! Backed by libc stdio so it works from the panic handler, fatal signal
//! handlers and engine threads (no `Io`, no allocator, no futexes). Every
//! line is flushed immediately so a SIGKILL or segfault never loses it.
//! If the binary directory is read-only the log falls back to the working
//! directory, then `$HOME`, then `/tmp` — a log is always produced without
//! any command-line flags.

const std = @import("std");
const app_version = @import("../version.zig");

extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*FILE;
extern "c" fn fwrite(ptr: [*]const u8, size: usize, nmemb: usize, stream: *FILE) usize;
extern "c" fn fflush(stream: ?*FILE) c_int;
extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, size: usize) isize;
extern "c" fn clock_gettime(clk_id: c_int, tp: *Timespec) c_int;
extern "c" fn getpid() c_int;
extern "c" fn getcwd(buf: [*]u8, size: usize) ?[*:0]u8;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn signal(sig: c_int, handler: ?*const fn (c_int) callconv(.c) void) ?*const fn (c_int) callconv(.c) void;
extern "c" fn raise(sig: c_int) c_int;
extern "c" fn _exit(status: c_int) noreturn;
extern "c" fn fileno(stream: *FILE) c_int;
extern "c" fn backtrace(buffer: [*]?*anyopaque, size: c_int) c_int;
extern "c" fn backtrace_symbols_fd(buffer: [*]const ?*anyopaque, size: c_int, fd: c_int) void;

const FILE = opaque {};
const Timespec = extern struct { sec: isize, nsec: isize };
const CLOCK_REALTIME: c_int = 0;

var log_file: ?*FILE = null;
// dedicated channels: wine + winetricks activity, each its own file next to
// the binary so wine-level problems are triageable without the app noise
var ch_wine: ?*FILE = null;
var ch_wt: ?*FILE = null;
var ch_wine_path: [512]u8 = undefined;
var ch_wt_path: [512]u8 = undefined;
var log_path_buf: [512]u8 = undefined;
var log_path_len: usize = 0;
var log_dir_buf: [512]u8 = undefined;
var log_dir_len: usize = 0;
var exe_path_buf: [512]u8 = undefined;
var exe_path_len: usize = 0;
// std.Thread.Mutex is gone in 0.18 (std.Io.Mutex needs an Io) — the engine
// polls with a spinlock already, so do the same here
var lock = std.atomic.Value(bool).init(false);

fn acquire() void {
    while (lock.swap(true, .acq_rel)) std.atomic.spinLoopHint();
}
fn release() void {
    lock.store(false, .release);
}

fn openAt(dir: []const u8, name: []const u8, store: []u8, store_len: *usize) ?*FILE {
    if (dir.len + 1 + name.len + 1 > store.len) return null;
    @memcpy(store[0..dir.len], dir);
    store[dir.len] = '/';
    @memcpy(store[dir.len + 1 ..][0..name.len], name);
    const total = dir.len + 1 + name.len;
    store[total] = 0;
    const zpath: [*:0]const u8 = @ptrCast(store[0..total :0].ptr);
    const f = fopen(zpath, "a");
    if (f != null) store_len.* = total;
    return f;
}

/// Resolve the executable's directory and open `<dir>/aol.log` for appending
/// (with automatic fallbacks). Never fatal: if everything fails the log
/// functions just no-op.
pub fn init() void {
    if (log_file != null) return;
    var exe_buf: [512]u8 = undefined;
    var exe_opt: ?[]const u8 = null;
    if (getenv("AOL_APPIMAGE_EXE")) |z| {
        const p = std.mem.span(z);
        if (p.len > 0 and p.len < exe_buf.len) {
            @memcpy(exe_buf[0..p.len], p);
            exe_opt = exe_buf[0..p.len];
        }
    }
    if (exe_opt == null) {
        const n = readlink("/proc/self/exe", &exe_buf, exe_buf.len);
        if (n > 0 and n < exe_buf.len) exe_opt = exe_buf[0..@intCast(n)];
    }
    if (exe_opt) |exe| {
        exe_path_len = @min(exe.len, exe_path_buf.len);
        @memcpy(exe_path_buf[0..exe_path_len], exe[0..exe_path_len]);
        if (std.fs.path.dirname(exe)) |dir| {
            if (openAt(dir, "aol.log", &log_path_buf, &log_path_len)) |f| {
                log_file = f;
                log_dir_len = @min(dir.len, log_dir_buf.len);
                @memcpy(log_dir_buf[0..log_dir_len], dir[0..log_dir_len]);
            }
        }
    }
    // fallbacks: cwd, HOME, /tmp
    if (log_file == null) {
        var cwd_buf: [512]u8 = undefined;
        if (getcwd(&cwd_buf, cwd_buf.len)) |cwd_z| {
            const cwd = std.mem.span(cwd_z);
            if (openAt(cwd, "aol.log", &log_path_buf, &log_path_len)) |f| {
                log_file = f;
                log_dir_len = @min(cwd.len, log_dir_buf.len);
                @memcpy(log_dir_buf[0..log_dir_len], cwd[0..log_dir_len]);
            }
        }
    }
    if (log_file == null) {
        if (getenv("HOME")) |home_z| {
            const home = std.mem.span(home_z);
            if (openAt(home, "aol.log", &log_path_buf, &log_path_len)) |f| {
                log_file = f;
                log_dir_len = @min(home.len, log_dir_buf.len);
                @memcpy(log_dir_buf[0..log_dir_len], home[0..log_dir_len]);
            }
        }
    }
    if (log_file == null) {
        if (openAt("/tmp", "aol.log", &log_path_buf, &log_path_len)) |f| {
            log_file = f;
            log_dir_len = 4;
            @memcpy(log_dir_buf[0..4], "/tmp");
        }
    }
    if (log_file) |f| {
        sessionLine(f);
        var ib: [700]u8 = undefined;
        const msg = std.fmt.bufPrint(&ib, "log file: {s} (exe: {s})", .{
            logPath(),
            if (exe_path_len > 0) exe_path_buf[0..exe_path_len] else "?",
        }) catch "log started";
        writeLineTo(f, "info", msg);
    }
    // the wine + winetricks channels live next to aol.log
    if (log_dir_len > 0) {
        const dir = log_dir_buf[0..log_dir_len];
        var ignored: usize = 0;
        ch_wt = openAt(dir, "winetricks.log", &ch_wt_path, &ignored);
        if (ch_wt) |ff| sessionLine(ff);
        ignored = 0;
        ch_wine = openAt(dir, "wine.log", &ch_wine_path, &ignored);
        if (ch_wine) |ff| sessionLine(ff);
    }
    installSignalHandlers();
}

/// The path the active log is written to (`""` if logging is unavailable).
pub fn logPath() []const u8 {
    return log_path_buf[0..log_path_len];
}

fn sessionLine(f: *FILE) void {
    var pb: [160]u8 = undefined;
    const pm = std.fmt.bufPrint(&pb, "start (pid {d}, version {s})", .{ getpid(), app_version.string }) catch "start";
    writeLineTo(f, "session", pm);
}

fn installSignalHandlers() void {
    // SIGILL, SIGABRT, SIGBUS, SIGFPE, SIGSEGV
    for ([_]c_int{ 4, 6, 7, 8, 11 }) |sig| {
        _ = signal(sig, fatalSignal);
    }
}

/// Fatal signal handler: best-effort log + backtrace (no locks, no heap),
/// then restore the default handler and re-raise so the exit status is real.
fn fatalSignal(sig: c_int) callconv(.c) void {
    if (log_file) |f| {
        var ib: [64]u8 = undefined;
        const msg = std.fmt.bufPrint(&ib, "fatal signal {d}", .{sig}) catch "fatal signal";
        writeLineTo(f, "SIGNAL", msg);
        stackTraceTo(f);
    }
    _ = signal(sig, null);
    _ = raise(sig);
    _exit(128 + sig);
}

fn nowSecs() i64 {
    var ts: Timespec = .{ .sec = 0, .nsec = 0 };
    if (clock_gettime(CLOCK_REALTIME, &ts) == 0) return ts.sec;
    return 0;
}

/// Serialize a formatted line into the file. Caller holds the lock (or the
/// process is crashing and there is nothing else to do).
fn writeLineTo(f: *FILE, level: []const u8, msg: []const u8) void {
    var buf: [8192]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "[{d}] {s}: {s}\n", .{ nowSecs(), level, msg }) catch {
        const fallback = "[?] log line too long\n";
        _ = fwrite(fallback.ptr, 1, fallback.len, f);
        _ = fflush(f);
        return;
    };
    _ = fwrite(line.ptr, 1, line.len, f);
    _ = fflush(f);
}

fn stackTraceTo(f: *FILE) void {
    var frames: [64]?*anyopaque = undefined;
    const n = backtrace(@ptrCast(&frames), @intCast(frames.len));
    if (n <= 0) return;
    const hdr = "--- backtrace ---\n";
    _ = fwrite(hdr.ptr, 1, hdr.len, f);
    _ = fflush(f);
    backtrace_symbols_fd(@ptrCast(&frames), n, fileno(f));
    _ = fflush(f);
}

/// Append a stack trace to the active log (called from fatal error paths).
pub fn stack() void {
    if (log_file == null) return;
    acquire();
    defer release();
    stackTraceTo(log_file.?);
}

pub fn info(comptime fmt: []const u8, args: anytype) void {
    if (log_file == null) return;
    var buf: [7000]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch "format error";
    acquire();
    defer release();
    writeLineTo(log_file.?, "info", msg);
}

pub fn warn(comptime fmt: []const u8, args: anytype) void {
    if (log_file == null) return;
    var buf: [7000]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch "format error";
    acquire();
    defer release();
    writeLineTo(log_file.?, "warn", msg);
}

pub fn err(comptime fmt: []const u8, args: anytype) void {
    if (log_file == null) return;
    var buf: [7000]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch "format error";
    acquire();
    defer release();
    writeLineTo(log_file.?, "err", msg);
}

/// Every engine task log line, persisted with the task name.
pub fn taskLine(task_name: []const u8, msg: []const u8) void {
    if (log_file == null) return;
    var buf: [7000]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "[{s}] {s}", .{ task_name, msg }) catch msg;
    acquire();
    defer release();
    writeLineTo(log_file.?, "task", line);
}

/// Every GUI/UI message (including action failures), persisted as well as
/// shown in the in-app log pane.
pub fn uiLine(msg: []const u8) void {
    if (log_file == null) return;
    acquire();
    defer release();
    writeLineTo(log_file.?, "ui", msg);
}

/// Messages routed through `std.log` by Zig's stdlib or dependencies.
pub fn stdLine(level: []const u8, scope: []const u8, msg: []const u8) void {
    if (log_file == null) return;
    var lbuf: [64]u8 = undefined;
    const lvl = if (scope.len > 0)
        (std.fmt.bufPrint(&lbuf, "std/{s}({s})", .{ level, scope }) catch "std")
    else
        (std.fmt.bufPrint(&lbuf, "std/{s}", .{level}) catch "std");
    acquire();
    defer release();
    writeLineTo(log_file.?, lvl, msg);
}

// ------------------------------------------------- wine/winetricks -----

pub const Chan = enum { none, wine, winetricks };

/// Which channel log a command's output belongs to, from argv[0].
/// wine/wineserver/winecfg/winepath/msiexec → wine; winetricks → winetricks;
/// everything else (tar, 7z, curl…) stays out of these files (and is logged
/// in aol.log through the task log).
pub fn route(argv0: []const u8) Chan {
    const base = std.fs.path.basename(argv0);
    if (std.mem.indexOf(u8, base, "winetricks") != null) return .winetricks;
    if (std.mem.indexOf(u8, base, "wine") != null or std.mem.eql(u8, base, "msiexec")) return .wine;
    return .none;
}

/// Timestamped line into a channel log.
pub fn chanLine(ch: Chan, comptime fmt: []const u8, args: anytype) void {
    const f = switch (ch) {
        .wine => ch_wine,
        .winetricks => ch_wt,
        .none => return,
    } orelse return;
    var buf: [7000]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch "format error";
    acquire();
    defer release();
    writeLineTo(f, "info", msg);
}

/// Verbatim child output into a channel log (no timestamps — it is the
/// program's own stderr/stdout, the part that actually diagnoses problems).
pub fn chanRaw(ch: Chan, text: []const u8) void {
    const f = switch (ch) {
        .wine => ch_wine,
        .winetricks => ch_wt,
        .none => return,
    } orelse return;
    if (text.len == 0) return;
    acquire();
    defer release();
    _ = fwrite(text.ptr, 1, text.len, f);
    if (text[text.len - 1] != '\n') _ = fwrite("\n", 1, 1, f);
    _ = fflush(f);
}

/// Panic handler hook: record the crash with the failing address + backtrace,
/// then abort (the caller decides). Must stay allocation-free and must not
/// deadlock if the panic happened while the log lock was held.
pub fn crash(msg: []const u8, addr: ?usize) void {
    const f = log_file orelse return;
    if (addr) |a| {
        var buf: [256]u8 = undefined;
        const loc = std.fmt.bufPrint(&buf, "{s} (at 0x{x})", .{ msg, a }) catch msg;
        writeLineTo(f, "CRASH", loc);
    } else {
        writeLineTo(f, "CRASH", msg);
    }
    stackTraceTo(f);
}
