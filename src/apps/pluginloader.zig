//! AffinityPluginLoader + WineFix (§2.11 `install_affinity_plugin_loader`
//! and friends, AffinityLinuxInstaller.py): the pinned fork release of the
//! plugin loader, its WineFix companion, the `AffinityHook.exe` check, the
//! WineFix bezier-split-guard setting, and the desktop entry rewrite that
//! makes Affinity start through the hook.
//!
//! The plugin loader is what makes DLL plugins load inside Affinity; WineFix
//! patches Wine's runtime Direct2D behaviour so the loader's hooks hold. Both
//! ship as release assets on the pinned fork tag, each pinned by content like
//! the Wine builds — a release re-uploaded or renamed under the same tag is
//! refused, not installed.
//!
//! Steps are separated on disk: the fetch step leaves the two extracted
//! trees under `<prefix>/.plugin-loader/`, the install step copies from
//! there into the app dir and cleans up. Nothing is carried in memory
//! between steps (each step is a standalone run function).

const std = @import("std");
const task_mod = @import("../core/task.zig");
const provision = @import("../wine/provision.zig");
const winetricks = @import("../wine/winetricks.zig");
const fetch = @import("../net/fetch.zig");
const pins = @import("../platform/pins.zig");
const paths = @import("../platform/paths.zig");
const desktop = @import("desktop.zig");

const RunCtx = provision.RunCtx;
const Task = task_mod.Task;
const Io = std.Io;

pub const release_repo = pins.apl_release_repo;
pub const release_tag = pins.apl_release_tag;

fn rcOf(t: *Task) *const RunCtx {
    return @ptrCast(@alignCast(t.run_ctx.?));
}

/// `apl_release_api_url`: GitHub's API, or the Forgejo/Gitea one on the
/// host AFFINITY_RELEASES_FROM name (owner/repo). Empty env → GitHub.
pub fn releaseApiUrl(alloc: std.mem.Allocator, environ: []const [*:0]const u8) ![]const u8 {
    const from = paths.envValue(alloc, environ, "AFFINITY_RELEASES_FROM") orelse "";
    const alt = std.mem.trim(u8, from, " \t");
    const repo_name = blk: {
        const slash = std.mem.indexOfScalar(u8, release_repo, '/') orelse break :blk release_repo;
        break :blk release_repo[slash + 1 ..];
    };
    if (alt.len == 0) {
        return try std.fmt.allocPrint(alloc, "https://api.github.com/repos/{s}/releases/tags/{s}", .{ release_repo, release_tag });
    }
    // <host>/<owner> — the Python's alt.rsplit("/", 1)
    const slash = std.mem.lastIndexOfScalar(u8, alt, '/') orelse return error.BadUrl;
    return try std.fmt.allocPrint(alloc, "{s}/api/v1/repos/{s}/{s}/releases/tags/{s}", .{ alt[0..slash], alt[slash + 1 ..], repo_name, release_tag });
}

/// Where the fetch step leaves the extracted trees.
fn tempPath(rc: *const RunCtx, buf: []u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/.plugin-loader", .{rc.prefix_path}) catch null;
}

fn fetchProgress(opaque_ctx: ?*anyopaque, done: u64, total_opt: ?u64) void {
    const t: *Task = @ptrCast(@alignCast(opaque_ctx.?));
    if (total_opt) |total| if (total > 0) t.stepProgress(@as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(total)));
}

/// One release asset (name + download url), found by prefix like the
/// Python's next(...): the plugin loader zip starts with
/// "affinitypluginloader"; the WineFix zip starts with "winefix" or
/// "apl-winefix" (released as apl-winefix-*.zip up to v0.2.x). Both .zip.
pub const Asset = struct {
    name: []const u8,
    url: []const u8,
};

fn assetIsLoader(name_lower: []const u8) bool {
    return std.mem.startsWith(u8, name_lower, "affinitypluginloader") and std.mem.endsWith(u8, name_lower, ".zip");
}

fn assetIsWinefix(name_lower: []const u8) bool {
    return std.mem.endsWith(u8, name_lower, ".zip") and
        (std.mem.startsWith(u8, name_lower, "winefix") or std.mem.startsWith(u8, name_lower, "apl-winefix"));
}

fn assetOf(release: std.json.Value, pred: *const fn ([]const u8) bool) ?Asset {
    if (release != .object) return null;
    const assets_v = release.object.get("assets") orelse return null;
    if (assets_v != .array) return null;
    for (assets_v.array.items) |a| {
        if (a != .object) continue;
        const name_v = a.object.get("name") orelse continue;
        if (name_v != .string) continue;
        const name = name_v.string;
        var lbuf: [256]u8 = undefined;
        if (name.len > lbuf.len) continue;
        const lower = std.ascii.lowerString(lbuf[0..name.len], name);
        if (!pred(lower)) continue;
        const url_v = a.object.get("browser_download_url") orelse continue;
        if (url_v != .string) continue;
        return .{ .name = name, .url = url_v.string };
    }
    return null;
}

/// Fetch and extract both release assets into `<prefix>/.plugin-loader/`.
/// Step 1 of 3: install dir check first — without Affinity there is
/// nothing to install into (the Python aborts with "install Affinity first").
fn fetchAndExtractStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const alloc = t.alloc;
    const io = t.io;

    const install_dir = try std.fmt.allocPrint(alloc, "{s}/drive_c/Program Files/Affinity/Affinity", .{rc.prefix_path});
    _ = Io.Dir.cwd().statFile(io, install_dir, .{}) catch {
        t.logLine("   Affinity installation directory not found — install Affinity first");
        return error.NotInstalled;
    };

    // stale leftovers from a cancelled run
    var tbuf: [std.fs.max_path_bytes]u8 = undefined;
    const temp = tempPath(rc, &tbuf) orelse return error.NameTooLong;
    Io.Dir.cwd().deleteTree(io, temp) catch {};
    try Io.Dir.cwd().createDirPath(io, temp);

    // ── 1. release metadata (15 s, like the Python's urlopen timeout)
    // host AFFINITY_RELEASES_FROM name, as it appears in the task's env block
    const api_url = try releaseApiUrl(alloc, rc.environ_entries);
    t.logLineFmt("   fetching plugin loader release {s}…", .{release_tag});
    const json_path = try std.fmt.allocPrint(alloc, "{s}/release.json", .{temp});
    fetch.download(alloc, io, api_url, json_path, &t.cancel_flag, .{}) catch |err| {
        t.logLineFmt("   could not fetch the release info ({s})", .{@errorName(err)});
        return error.Failed;
    };
    const json_text = Io.Dir.cwd().readFileAlloc(io, json_path, alloc, .limited(4 * 1024 * 1024)) catch return error.Failed;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, json_text, .{}) catch return error.Failed;
    defer parsed.deinit();
    const release = parsed.value;
    if (release != .object) return error.Failed;
    const tag = if (release.object.get("tag_name")) |v| v.string else "unknown";
    t.logLineFmt("   release: {s}", .{tag});

    const apl_asset = assetOf(release, assetIsLoader) orelse {
        t.logLine("   could not find an affinitypluginloader zip in the release assets");
        return error.Failed;
    };
    const winefix_asset = assetOf(release, assetIsWinefix) orelse {
        t.logLine("   could not find a winefix-*.zip or apl-winefix-*.zip in the release assets — an older pinned release installs nothing");
        return error.Failed;
    };
    t.logLineFmt("   found: {s}", .{apl_asset.name});
    t.logLineFmt("   found: {s}", .{winefix_asset.name});

    // ── 2. download + pin-verify + extract each. A release re-uploaded or
    // renamed under the same tag is refused: unknown asset name = no pin.
    const AssetJob = struct { asset: Asset, label: []const u8, into: []const u8 };
    const jobs = [_]AssetJob{
        .{ .asset = apl_asset, .label = "AffinityPluginLoader", .into = try std.fmt.allocPrint(alloc, "{s}/AffinityPluginLoader", .{temp}) },
        .{ .asset = winefix_asset, .label = "WineFix", .into = try std.fmt.allocPrint(alloc, "{s}/WineFix", .{temp}) },
    };
    for (jobs) |job| {
        const pin = pins.byName(job.asset.name) orelse {
            t.logLineFmt("   {s} is not the build this installer pins (no pin for that asset name). Not installing it.", .{job.asset.name});
            return error.Failed;
        };
        const dest_zip = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ temp, job.asset.name });
        t.logLineFmt("   downloading {s} ({s})…", .{ job.label, job.asset.name });
        try fetch.download(alloc, io, job.asset.url, dest_zip, &t.cancel_flag, .{ .ctx = @ptrCast(t), .onBytes = &fetchProgress });
        try fetch.verifyAgainstPin(t, pin, dest_zip);
        t.logLine("   extracted…");
        const xargv = [_][]const u8{ "unzip", "-q", "-o", dest_zip, "-d", job.into };
        t.runCommand(&xargv, .{ .raw = .fromSeconds(180), .clock = .awake }) catch {
            // 7z fallback (the Python used zipfile; unzip/7z are in the dep set)
            const out_arg = try std.fmt.allocPrint(alloc, "-o{s}", .{job.into});
            const zargv = [_][]const u8{ "7z", "x", "-y", dest_zip, out_arg };
            try t.runCommand(&zargv, .{ .raw = .fromSeconds(180), .clock = .awake });
        };
        _ = Io.Dir.cwd().statFile(io, job.into, .{}) catch {
            t.logLineFmt("   downloaded {s} is not a valid zip (extraction produced nothing)", .{job.asset.name});
            return error.Failed;
        };
    }
    t.logLine("   both assets downloaded, verified and extracted");
}

/// Copy one archive's files into the app dir, preserving relative
/// sub-directory structure (e.g. apl/d2d1.dll). Returns the file count.
fn copyTree(t: *Task, src_root: []const u8, dst_root: []const u8) !usize {
    const alloc = t.alloc;
    const io = t.io;
    var count: usize = 0;
    var dir = try Io.Dir.openDirAbsolute(io, src_root, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const src = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ src_root, entry.name });
        const dst = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dst_root, entry.name });
        switch (entry.kind) {
            .file => {
                try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(dst) orelse dst_root);
                Io.Dir.copyFileAbsolute(src, dst, io, .{}) catch continue;
                count += 1;
            },
            .directory => count += try copyTree(t, src, dst),
            else => {},
        }
    }
    return count;
}

/// `winefix_disable_bezier_split_guard`'s file transform: turn the guard
/// off wherever it is set, or write the default line under [patches].
/// Returns null when the file would not change (already off).
pub fn patchWinefixConfig(alloc: std.mem.Allocator, text: []const u8) ?[]const u8 {
    const line = "bezier_split_guard = false";

    // First pass: replace every guard assignment in place, preserving the
    // original line ending (the Python opens with newline="" and re.subn
    // keeps `\r?$` outside the replacement).
    var out: std.ArrayList(u8) = .empty;
    var any_replaced = false;
    var pos: usize = 0;
    while (pos < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n');
        const raw_end = nl orelse text.len;
        var content_end = raw_end;
        if (content_end > pos and text[content_end - 1] == '\r') content_end -= 1;
        const ending: []const u8 = if (nl == null)
            ""
        else if (content_end < raw_end)
            "\r\n"
        else
            "\n";
        if (isGuardAssignment(text[pos..content_end])) {
            out.appendSlice(alloc, line) catch return null;
            out.appendSlice(alloc, ending) catch return null;
            any_replaced = true;
        } else {
            out.appendSlice(alloc, text[pos..raw_end]) catch return null;
            if (nl != null) out.append(alloc, '\n') catch return null;
        }
        pos = if (nl) |i| i + 1 else text.len;
    }
    if (any_replaced) {
        if (std.mem.eql(u8, out.items, text)) return null;
        return out.items;
    }
    if (text.len == 0) {
        return std.fmt.allocPrint(alloc, "[patches]\n{s}\n", .{line}) catch null;
    }

    // No guard line: insert after the first ^\[patches\][ \t]*\r?$ line,
    // preserving that header's CRLF/LF (or no newline at EOF).
    var with: std.ArrayList(u8) = .empty;
    var done = false;
    var p2: usize = 0;
    while (p2 < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, p2, '\n');
        const raw_end = nl orelse text.len;
        var content_end = raw_end;
        if (content_end > p2 and text[content_end - 1] == '\r') content_end -= 1;
        const ending: []const u8 = if (nl == null)
            ""
        else if (content_end < raw_end)
            "\r\n"
        else
            "\n";
        if (!done and isSectionPatches(text[p2..content_end])) {
            with.appendSlice(alloc, text[p2..content_end]) catch return null;
            with.appendSlice(alloc, ending) catch return null;
            with.appendSlice(alloc, line) catch return null;
            with.appendSlice(alloc, ending) catch return null;
            done = true;
        } else {
            with.appendSlice(alloc, text[p2..raw_end]) catch return null;
            if (nl != null) with.append(alloc, '\n') catch return null;
        }
        p2 = if (nl) |i| i + 1 else text.len;
    }
    if (!done) {
        with = .empty;
        with.appendSlice(alloc, text) catch return null;
        if (with.items.len > 0 and with.items[with.items.len - 1] != '\n') {
            with.append(alloc, '\n') catch return null;
        }
        with.appendSlice(alloc, "[patches]\n") catch return null;
        with.appendSlice(alloc, line) catch return null;
        with.append(alloc, '\n') catch return null;
    }
    if (std.mem.eql(u8, with.items, text)) return null;
    return with.items;
}
fn isSectionPatches(l: []const u8) bool {
    // ^\[patches\][ \t]*\r?$
    const s = std.mem.trim(u8, l, " \t\r");
    return std.mem.eql(u8, s, "[patches]");
}

/// `^bezier_split_guard\s*=\s*\w+[ \t]*$` — name, '=', a bare word, nothing
/// else on the line.
fn isGuardAssignment(l: []const u8) bool {
    if (!std.mem.startsWith(u8, l, "bezier_split_guard")) return false;
    var s = l["bezier_split_guard".len..];
    s = std.mem.trimStart(u8, s, " \t");
    if (!std.mem.startsWith(u8, s, "=")) return false;
    s = std.mem.trimStart(u8, s[1..], " \t");
    const word_end = for (s, 0..) |c, i| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) break i;
    } else s.len;
    if (word_end == 0) return false;
    for (s[word_end..]) |c| {
        if (c != ' ' and c != '\t') return false;
    }
    return true;
}

/// Create the config with the guard off when WineFix has not written one
/// yet; otherwise patch the existing text in place. True when changed.
fn disableBezierSplitGuard(t: *Task, install_dir: []const u8) !bool {
    const alloc = t.alloc;
    const io = t.io;
    const config = try std.fmt.allocPrint(alloc, "{s}/apl/config/winefix.toml", .{install_dir});
    const text = Io.Dir.cwd().readFileAlloc(io, config, alloc, .limited(1024 * 1024)) catch |err| blk: {
        if (err != error.FileNotFound) return error.Failed;
        break :blk null;
    };
    const new_text = patchWinefixConfig(alloc, text orelse "") orelse return false;
    Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(config).?) catch return error.Failed;
    const f = try Io.Dir.cwd().createFile(io, config, .{ .truncate = true });
    defer f.close(io);
    var wbuf: [256]u8 = undefined;
    var w = f.writer(io, &wbuf);
    try w.interface.writeAll(new_text);
    try w.interface.flush();
    return true;
}

/// Step 2 of 3: install both trees into the app dir, the WineFix d2d1
/// handling, the bezier guard.
fn installFilesStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    const rc = rcOf(t);
    const alloc = t.alloc;
    const io = t.io;

    const install_dir = try std.fmt.allocPrint(alloc, "{s}/drive_c/Program Files/Affinity/Affinity", .{rc.prefix_path});
    var tbuf: [std.fs.max_path_bytes]u8 = undefined;
    const temp = tempPath(rc, &tbuf) orelse return error.NameTooLong;
    const already_downloaded = blk: {
        for ([_][]const u8{ temp, try std.fmt.allocPrint(alloc, "{s}/AffinityPluginLoader", .{temp}), try std.fmt.allocPrint(alloc, "{s}/WineFix", .{temp}) }) |dir| {
            _ = Io.Dir.cwd().statFile(io, dir, .{}) catch break :blk false;
        }
        break :blk true;
    };
    if (!already_downloaded) {
        // The One-Click / Install plans run this row without the separate
        // "Download the pinned release" row (the Python's unified install
        // fetches and installs inside one step), so fetch on demand here.
        t.logLine("   downloading the pinned release first…");
        try fetchAndExtractStep(t, ctx);
    }
    _ = Io.Dir.cwd().statFile(io, temp, .{}) catch {
        t.logLine("   nothing downloaded — the previous step did not run");
        return error.Failed;
    };

    for ([_][]const u8{ "AffinityPluginLoader", "WineFix" }) |label| {
        const extract_dir = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ temp, label });
        _ = Io.Dir.cwd().statFile(io, extract_dir, .{}) catch continue;
        t.logLineFmt("   installing {s} files into the Affinity directory…", .{label});
        _ = Io.Dir.cwd().statFile(io, install_dir, .{}) catch {
            t.logLine("   Affinity installation directory went away — install Affinity first");
            return error.NotInstalled;
        };
        const installed = try copyTree(t, extract_dir, install_dir);
        if (installed == 0) {
            t.logLineFmt("   warning: no files were installed from {s} — archive may be empty or structured unexpectedly", .{label});
        } else {
            t.logLineFmt("   {s}: {d} file(s) installed", .{ label, installed });
        }

        // WineFix's d2d1.dll ships under apl/ in the zip, and the copy above
        // preserves that. It has to end up BESIDE Affinity.exe: Wine resolves
        // a DLL through the executable's own directory, which is how this
        // copy shadows Wine's d2d1 at all. Left under apl/ it is never loaded
        // and WineFix silently does nothing.
        //
        // Newer WineFix ships no d2d1.dll at all: its Direct2D fixes are
        // runtime patches applied to the d2d1 Wine provides. A copy left
        // beside Affinity.exe by an older WineFix -- built from Wine 10.18 --
        // would go on shadowing Wine's, so it is renamed aside rather than
        // left to win.
        if (std.mem.eql(u8, label, "WineFix")) {
            const beside = try std.fmt.allocPrint(alloc, "{s}/d2d1.dll", .{install_dir});
            const found = findD2d1(t, extract_dir);
            const had_beside = blk: {
                _ = Io.Dir.cwd().statFile(io, beside, .{}) catch break :blk false;
                break :blk true;
            };
            if (found) |src| {
                if (!had_beside) {
                    try Io.Dir.cwd().createDirPath(io, install_dir);
                    Io.Dir.copyFileAbsolute(src, beside, io, .{}) catch return error.Failed;
                    t.logLineFmt("   moved d2d1.dll up from {s} so Affinity.exe can find it", .{src[temp.len + 1 ..]});
                }
                t.logLine("   d2d1.dll is beside Affinity.exe");
            } else if (had_beside) {
                const aside = try std.fmt.allocPrint(alloc, "{s}/d2d1.dll.winefix-old", .{install_dir});
                Io.Dir.cwd().rename(beside, Io.Dir.cwd(), aside, io) catch {};
                t.logLine("   this WineFix patches Wine's own d2d1 at runtime; the old copy beside Affinity.exe is now d2d1.dll.winefix-old");
            } else {
                t.logLine("   WineFix patches Wine's own d2d1 at runtime");
            }
            const guard_changed = disableBezierSplitGuard(t, install_dir) catch {
                t.logLine("   warning: could not turn off WineFix's bezier split guard");
                continue;
            };
            if (guard_changed) {
                t.logLine("   WineFix's bezier split guard is off: it hooks the wrong function in these Wine builds");
            } else {
                t.logLine("   WineFix's bezier split guard is already off");
            }
        }
    }
    // the workspace is the install's own record now
    Io.Dir.cwd().deleteTree(io, temp) catch {};

    // ── 5. the hook must be there for the desktop rewrite to mean anything
    const hook_exe = try std.fmt.allocPrint(alloc, "{s}/AffinityHook.exe", .{install_dir});
    _ = Io.Dir.cwd().statFile(io, hook_exe, .{}) catch {
        t.logLine("   warning: AffinityHook.exe not found after installation — the desktop entry will NOT be patched");
        t.logLine("   the plugin files were installed but the launcher hook is missing");
        return;
    };
    t.logLine("   AffinityHook.exe confirmed present");
}

/// The first d2d1.dll in the extraction tree, or null.
fn findD2d1(t: *Task, root: []const u8) ?[]const u8 {
    const alloc = t.alloc;
    const io = t.io;
    var dir = Io.Dir.openDirAbsolute(io, root, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const full = std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, entry.name }) catch continue;
        switch (entry.kind) {
            .file => if (std.mem.eql(u8, entry.name, "d2d1.dll")) return full,
            .directory => if (findD2d1(t, full)) |found| return found,
            else => {},
        }
    }
    return null;
}

/// Step 3 of 3: rewrite Affinity.desktop's Exec= through the hook
/// (`_patch_affinity_desktop_for_hook` lives in desktop.zig beside the
/// exec-line builder).
fn hookStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    t.logLine("   patching Affinity.desktop to use AffinityHook.exe…");
    try desktop.patchAffinityDesktopForHook(t, rc);
}

fn fetchReleaseStepSafe(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    fetchAndExtractStep(t, ctx) catch |err| {
        if (err == error.Cancelled) return err;
        t.logLineFmt("   warning: could not download the plugin loader release ({s})", .{@errorName(err)});
        return;
    };
}

fn installFilesStepSafe(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    installFilesStep(t, ctx) catch |err| {
        if (err == error.Cancelled) return err;
        t.logLineFmt("   warning: AffinityPluginLoader + WineFix were not installed ({s})", .{@errorName(err)});
        return;
    };
}

fn hookStepSafe(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    hookStep(t, ctx) catch |err| {
        if (err == error.Cancelled) return err;
        t.logLineFmt("   warning: the desktop entry could not be re-pointed at the hook ({s})", .{@errorName(err)});
        return;
    };
}

pub const steps = struct {
    pub const fetch_release = task_mod.Step{
        .name = "Download the pinned release",
        .kind = .real,
        .expected_s = 30,
        .run = &fetchReleaseStepSafe,
    };
    pub const install_files = task_mod.Step{
        .name = "Install AffinityPluginLoader and WineFix",
        .kind = .real,
        .expected_s = 30,
        .run = &installFilesStepSafe,
    };
    pub const desktop_hook = task_mod.Step{
        .name = "Rewrite the desktop entry through the hook",
        .kind = .real,
        .expected_s = 5,
        .run = &hookStepSafe,
    };
};

// ------------------------------------------------------------- tests -----

const testing = std.testing;

test "asset matchers follow the Python's prefixes" {
    try testing.expect(assetIsLoader("affinitypluginloader-v0.3.0.zip"));
    try testing.expect(!assetIsLoader("winefix-v0.3.0.zip"));
    try testing.expect(assetIsWinefix("winefix-v0.3.0.zip"));
    try testing.expect(assetIsWinefix("apl-winefix-v0.2.0.zip"));
    try testing.expect(!assetIsWinefix("affinitypluginloader-v0.3.0.zip"));
    try testing.expect(!assetIsWinefix("source.zip"));
}

test "release api url honors AFFINITY_RELEASES_FROM" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const github = try releaseApiUrl(a.allocator(), &.{});
    try testing.expect(std.mem.indexOf(u8, github, "api.github.com/repos/jfacemyer/AffinityPluginLoader/releases/tags/wine-fixes-4") != null);
}

test "winefix config: sets the guard off in every form" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // missing → created
    try testing.expectEqualStrings("[patches]\nbezier_split_guard = false\n", patchWinefixConfig(a, "").?);

    // already set → unchanged
    try testing.expect(patchWinefixConfig(a, "[patches]\nbezier_split_guard = false\n") == null);

    // set true → replaced in place
    try testing.expectEqualStrings(
        "[patches]\nbezier_split_guard = false\nother = 1\n",
        patchWinefixConfig(a, "[patches]\nbezier_split_guard = true\nother = 1\n").?,
    );
    // CRLF preserved on every line, guard line spared its trailing spaces
    try testing.expectEqualStrings(
        "x = 0\r\nbezier_split_guard = false\r\n",
        patchWinefixConfig(a, "x = 0\r\nbezier_split_guard = true  \r\n").?,
    );
    // already off in a CRLF file → unchanged
    try testing.expect(patchWinefixConfig(a, "[patches]\r\nbezier_split_guard = false\r\n") == null);
    // [patches] header in a CRLF file keeps CRLF when inserting
    try testing.expectEqualStrings(
        "[patches]\r\nbezier_split_guard = false\r\nfoo = 2\r\n",
        patchWinefixConfig(a, "[patches]\r\nfoo = 2\r\n").?,
    );

    // no guard line, [patches] exists → inserted after it
    try testing.expectEqualStrings(
        "[patches]\nbezier_split_guard = false\nfoo = 2\n",
        patchWinefixConfig(a, "[patches]\nfoo = 2\n").?,
    );

    // no [patches] section → appended, newline-normalised
    try testing.expectEqualStrings(
        "foo = 2\n[patches]\nbezier_split_guard = false\n",
        patchWinefixConfig(a, "foo = 2").?,
    );

    // an unsetting value like `false` kept as an assignment line is replaced too
    try testing.expectEqualStrings("bezier_split_guard = false\n", patchWinefixConfig(a, "bezier_split_guard=false\n").?);

    // a similarly named setting is left alone but the section is still added
    // (the Python falls through to the append branch the same way)
    try testing.expectEqualStrings(
        "bezier_split_guard_max = 4\n[patches]\nbezier_split_guard = false\n",
        patchWinefixConfig(a, "bezier_split_guard_max = 4\n").?,
    );
    // a value line with junk after the word is not a guard assignment
    try testing.expectEqualStrings(
        "bezier_split_guard = true # note\n[patches]\nbezier_split_guard = false\n",
        patchWinefixConfig(a, "bezier_split_guard = true # note\n").?,
    );
}
