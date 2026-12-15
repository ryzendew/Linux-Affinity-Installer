//! Pinned downloads (§2.2). HTTPS fetch streamed straight to disk with
//! progress + cancellation, then SHA-256 verification against `pins.zig`.
//!
//! A file that does not match its pin is refused, not installed — the tarball
//! that is not the pinned one gets deleted and the task fails.
//!
//! Cancel responsiveness: the cancel flag is checked between 16 KiB chunks,
//! and a small async watchdog (port of the Python installer's concern about a
//! wedged download) shuts the socket down when the peer stops sending for
//! `idle_timeout_secs` (default 120 s) or when cancel is requested while a
//! read is blocked. That turns an indefinite hang into error.Timeout.

const std = @import("std");
const Io = std.Io;
const task_mod = @import("../core/task.zig");
const pins_mod = @import("../platform/pins.zig");
const applog = @import("../core/applog.zig");

pub const Error = std.http.Client.FetchError || error{
    BadUrl,
    UnexpectedStatus,
    NameTooLong,
    EndOfStream,
    Cancelled,
    OutOfMemory,
    WriteFailed,
    Timeout,
};

/// Seconds without a received chunk before a download is aborted (0 = wait
/// for the OS timeout, the old behaviour).
pub var idle_timeout_secs: u64 = 120;

const FetchWatch = struct {
    last_ns: std.atomic.Value(i64),
    fd: std.atomic.Value(i32),
    stop: std.atomic.Value(bool),
    timed_out: std.atomic.Value(bool),
    cancel: ?*const std.atomic.Value(bool),
    timeout_ns: i64,
};

fn watchNowNs() i64 {
    var ts: std.posix.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * std.time.ns_per_s + @as(i64, @intCast(ts.nsec));
}

fn watchSleepMs(ms: u64) void {
    var req: std.posix.timespec = .{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * std.time.ns_per_ms),
    };
    _ = std.c.nanosleep(&req, null);
}

fn shutdownWatched(w: *FetchWatch) void {
    const fd = w.fd.load(.acquire);
    if (fd > 0) _ = std.c.shutdown(@intCast(fd), std.posix.SHUT.RDWR);
}

/// Runs on a plain OS thread, NOT `std.Io.async`: spawning an Io task here
/// disturbed the HTTP client's body reader (downloads stopped at 10 MiB and
/// returned EOF). A thread + libc sleep/shutdown never touches the client Io.
fn watchIdle(w: *FetchWatch) void {
    while (!w.stop.load(.acquire)) {
        var slept_ms: u64 = 0;
        while (slept_ms < 500) : (slept_ms += 100) {
            if (w.stop.load(.acquire)) return;
            watchSleepMs(100);
        }
        if (w.cancel) |c| {
            if (c.load(.acquire)) {
                shutdownWatched(w);
                return;
            }
        }
        if (w.timeout_ns > 0) {
            const idle = watchNowNs() - w.last_ns.load(.acquire);
            if (idle > w.timeout_ns) {
                w.timed_out.store(true, .release);
                shutdownWatched(w);
                return;
            }
        }
    }
}

fn reqFd(req: *const std.http.Client.Request) i32 {
    const conn = req.connection orelse return 0;
    return @intCast(conn.stream_reader.stream.socket.handle);
}

pub const Progress = struct {
    ctx: ?*anyopaque = null,
    /// Called after every chunk; `total` may be null when the server did not
    /// send Content-Length.
    onBytes: ?*const fn (ctx: ?*anyopaque, done: u64, total: ?u64) void = null,
};

const chunk_size = 16 * 1024;

/// Download `url` to `dest` (atomically: write `dest.part`, rename on
/// success, delete the partial file on failure). The in-process HTTP client
/// is tried first; if the server rejects/fails it, fall back to the system
/// `curl` (already a required dependency) so a bad HTTP response does not
/// wedge an install.
pub fn download(
    alloc: std.mem.Allocator,
    io: Io,
    url: []const u8,
    dest: []const u8,
    cancel: ?*const std.atomic.Value(bool),
    progress: ?Progress,
) Error!void {
    downloadHttp(alloc, io, url, dest, cancel, progress) catch |err| {
        if (err == error.Cancelled or err == error.Timeout or err == error.OutOfMemory) return err;
        if (cancel) |c| if (c.load(.acquire)) return error.Cancelled;
        applog.warn("download {s} failed ({s}); falling back to curl", .{ url, @errorName(err) });
        downloadWithCurl(alloc, io, url, dest, cancel, progress) catch |curl_err| {
            applog.warn("download {s} curl fallback failed: {s}", .{ url, @errorName(curl_err) });
            return err;
        };
        applog.info("download {s} succeeded via curl fallback", .{url});
    };
}

fn downloadWithCurl(
    alloc: std.mem.Allocator,
    io: Io,
    url: []const u8,
    dest: []const u8,
    cancel: ?*const std.atomic.Value(bool),
    progress: ?Progress,
) Error!void {
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (dest.len + 5 > name_buf.len) return error.NameTooLong;
    @memcpy(name_buf[0..dest.len], dest);
    @memcpy(name_buf[dest.len..][0..5], ".part");
    const tmp = name_buf[0 .. dest.len + 5];
    const dir = Io.Dir.cwd();
    dir.deleteFile(io, tmp) catch {};
    errdefer dir.deleteFile(io, tmp) catch {};

    const argv = [_][]const u8{
        "curl", "-fL", "-sS", "--connect-timeout", "30", "--retry", "2", "--retry-delay", "1", "--retry-all-errors", "-o", tmp, url,
    };
    const res = std.process.run(alloc, io, .{
        .argv = &argv,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(1800), .clock = .awake } },
    }) catch |err| {
        applog.warn("curl download {s} failed to run: {s}", .{ url, @errorName(err) });
        return error.Unexpected;
    };
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);
    if (cancel) |c| if (c.load(.acquire)) return error.Cancelled;
    const ok = switch (res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        const msg = std.mem.trim(u8, res.stderr, " \r\n\t");
        applog.warn("curl download {s} failed: {s}", .{ url, if (msg.len > 0) msg[0..@min(msg.len, 512)] else "non-zero exit" });
        return error.Unexpected;
    }
    const st = dir.statFile(io, tmp, .{}) catch return error.WriteFailed;
    if (progress) |p| if (p.onBytes) |f| f(p.ctx, st.size, st.size);
    dir.rename(tmp, dir, dest, io) catch return error.WriteFailed;
}

fn downloadHttp(
    alloc: std.mem.Allocator,
    io: Io,
    url: []const u8,
    dest: []const u8,
    cancel: ?*const std.atomic.Value(bool),
    progress: ?Progress,
) Error!void {
    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();

    const uri = std.Uri.parse(url) catch return error.BadUrl;
    // Python download_file's headers: GitHub API and some release hosts
    // require a User-Agent, and Accept: */* is the stdlib default.
    const headers = [_]std.http.Header{
        .{ .name = "User-Agent", .value = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/91.0.4472.124 Safari/537.36" },
        .{ .name = "Accept", .value = "*/*" },
    };
    var req = client.request(.GET, uri, .{
        // GitHub releases redirect; follow a few hops.
        .redirect_behavior = @enumFromInt(5),
        .keep_alive = false,
        .extra_headers = &headers,
    }) catch |err| {
        applog.warn("download {s} failed to start: {s}", .{ url, @errorName(err) });
        return error.Unexpected;
    };
    defer req.deinit();

    var watch = FetchWatch{
        .last_ns = .init(watchNowNs()),
        .fd = .init(reqFd(&req)),
        .stop = .init(false),
        .timed_out = .init(false),
        .cancel = cancel,
        .timeout_ns = if (idle_timeout_secs > 0) @intCast(@as(i128, idle_timeout_secs) * std.time.ns_per_s) else 0,
    };
    var watcher = std.Thread.spawn(.{}, watchIdle, .{&watch}) catch null;
    defer if (watcher) |th| {
        watch.stop.store(true, .release);
        th.join();
    };

    req.sendBodiless() catch |err| {
        if (watch.timed_out.load(.acquire)) return error.Timeout;
        if (cancel) |c| if (c.load(.acquire)) return error.Cancelled;
        applog.warn("download {s} send failed: {s}", .{ url, @errorName(err) });
        return error.Unexpected;
    };

    watch.last_ns.store(watchNowNs(), .release);
    watch.fd.store(reqFd(&req), .release);
    var redirect_buffer: [8192]u8 = undefined;
    var response = req.receiveHead(&redirect_buffer) catch |err| {
        if (watch.timed_out.load(.acquire)) return error.Timeout;
        if (cancel) |c| if (c.load(.acquire)) return error.Cancelled;
        applog.warn("download {s} response failed: {s}", .{ url, @errorName(err) });
        return error.Unexpected;
    };
    watch.last_ns.store(watchNowNs(), .release);
    watch.fd.store(reqFd(&req), .release);
    if (response.head.status != .ok) {
        const code = @intFromEnum(response.head.status);
        var reason_buf: [96]u8 = undefined;
        const rsrc = response.head.reason;
        const rn = @min(rsrc.len, reason_buf.len);
        @memcpy(reason_buf[0..rn], rsrc[0..rn]);
        var reader_buf: [4096]u8 = undefined;
        var raw: [512]u8 = undefined;
        const r = response.reader(&reader_buf);
        const got = r.readSliceShort(&raw) catch 0;
        var clean: [512]u8 = undefined;
        var cn: usize = 0;
        for (raw[0..got]) |ch| {
            if (cn >= clean.len) break;
            clean[cn] = if (ch == '\r' or ch == '\n' or ch == '\t') ' ' else if (ch < 0x20 or ch == 0x7f) '?' else ch;
            cn += 1;
        }
        applog.warn("download {s} failed: HTTP {d} ({s}) body: {s}", .{ url, code, reason_buf[0..rn], std.mem.trim(u8, clean[0..cn], " ") });
        return error.UnexpectedStatus;
    }
    const total = response.head.content_length;

    // scratch dest path: dest ++ ".part"
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (dest.len + 5 > name_buf.len) return error.NameTooLong;
    @memcpy(name_buf[0..dest.len], dest);
    @memcpy(name_buf[dest.len..][0..5], ".part");
    const tmp = name_buf[0 .. dest.len + 5];

    const dir = Io.Dir.cwd();
    var file = dir.createFile(io, tmp, .{ .truncate = true }) catch return error.WriteFailed;
    var closed = false;
    defer if (!closed) file.close(io);
    errdefer {
        dir.deleteFile(io, tmp) catch {};
    }

    var wbuf: [64 * 1024]u8 = undefined;
    var fw = file.writerStreaming(io, &wbuf);

    var rbuf: [chunk_size]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    var reader = response.readerDecompressing(&rbuf, &decompress, &.{});

    var done: u64 = 0;
    while (true) {
        if (cancel) |c| if (c.load(.acquire)) return error.Cancelled;
        // n == 0 is not EOF here: the TLS reader returns 0 while a full
        // record is not buffered yet (retry); true EOF surfaces as
        // error.EndOfStream from the body reader.
        const n = reader.stream(&fw.interface, .unlimited) catch |err| switch (err) {
            error.EndOfStream => {
                if (watch.timed_out.load(.acquire)) return error.Timeout;
                if (cancel) |c| if (c.load(.acquire)) return error.Cancelled;
                break;
            },
            error.ReadFailed => {
                if (watch.timed_out.load(.acquire)) return error.Timeout;
                if (cancel) |c| if (c.load(.acquire)) return error.Cancelled;
                return response.bodyErr().?;
            },
            else => |e| {
                if (watch.timed_out.load(.acquire)) return error.Timeout;
                if (cancel) |c| if (c.load(.acquire)) return error.Cancelled;
                return e;
            },
        };
        watch.last_ns.store(watchNowNs(), .release);
        done += n;
        fw.interface.flush() catch return error.WriteFailed;
        if (progress) |p| {
            if (p.onBytes) |f| f(p.ctx, done, total);
        }
    }
    if (watcher) |th| {
        watch.stop.store(true, .release);
        th.join();
        watcher = null;
    }
    fw.interface.flush() catch return error.WriteFailed;
    file.close(io);
    closed = true;

    dir.rename(tmp, dir, dest, io) catch return error.WriteFailed;
}

/// Verify a downloaded file against its pin; refuse on mismatch.
pub fn verifyAgainstPin(
    t: *task_mod.Task,
    pin: *const pins_mod.Pin,
    path: []const u8,
) !void {
    t.logLineFmt("   sha256 ({s})…", .{pin.name});
    const outcome = pins_mod.verifyFile(pin, path, t.alloc, t.io) catch return error.Failed;
    switch (outcome) {
        .match => t.logLineFmt("   matches the pinned SHA-256", .{}),
        .mismatch => {
            t.logLineFmt("   REFUSED: does not match the pinned SHA-256 for {s}", .{pin.name});
            return error.Failed;
        },
        .file_not_found => {
            t.logLineFmt("   the downloaded file is gone ({s})", .{path});
            return error.Failed;
        },
    }
}

/// Reusable progress hook: drives the step bar and logs every 10% (or once
/// at the end for small files). Own nothing — stack-allocate per download.
pub const MilestoneWatch = struct {
    t: *task_mod.Task,
    next_report: u64 = 0,

    pub fn onBytes(opaque_ctx: ?*anyopaque, done: u64, total_opt: ?u64) void {
        const self: *MilestoneWatch = @ptrCast(@alignCast(opaque_ctx.?));
        const total = total_opt orelse {
            self.t.stepProgress(@min(0.95, @as(f64, @floatFromInt(done)) / (250.0 * 1024.0 * 1024.0)));
            return;
        };
        if (total == 0) return;
        const frac = @as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(total));
        self.t.stepProgress(frac);
        const tenth = total / 10;
        if (done >= self.next_report or done == total) {
            self.next_report = @min(total, done + @max(tenth, 1));
            self.t.logLineFmt("   {d}% ({d:.1} MiB of {d:.1} MiB)", .{
                @as(u64, @intFromFloat(frac * 100.0)),
                @as(f64, @floatFromInt(done)) / (1024.0 * 1024.0),
                @as(f64, @floatFromInt(total)) / (1024.0 * 1024.0),
            });
        }
    }
};

fn testStalledServer(server: *std.Io.net.Server, io: Io) void {
    const conn = server.accept(io) catch return;
    _ = conn;
    // Hold the connection open without responding for several seconds; the
    // download's watchdog should shut the socket down first.
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        std.Io.sleep(io, .fromMilliseconds(100), .awake) catch return;
    }
}

test "fetch timeout aborts a server that never responds" {
    var server = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(std.testing.io, .{});
    defer server.deinit(std.testing.io);
    const port = server.socket.address.getPort();
    var holder = std.Io.async(std.testing.io, testStalledServer, .{ &server, std.testing.io });
    var holder_joined = false;
    defer if (!holder_joined) {
        _ = holder.cancel(std.testing.io);
        holder.await(std.testing.io);
    };
    const old_timeout = idle_timeout_secs;
    idle_timeout_secs = 1;
    defer idle_timeout_secs = old_timeout;
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/stall", .{port});
    const dest = "/tmp/aol-fetch-timeout-test.bin";
    const res = download(std.testing.allocator, std.testing.io, url, dest, null, null);
    try std.testing.expectError(error.Timeout, res);
    _ = holder.cancel(std.testing.io);
    holder.await(std.testing.io);
    holder_joined = true;
    std.Io.Dir.cwd().deleteFile(std.testing.io, dest) catch {};
}
