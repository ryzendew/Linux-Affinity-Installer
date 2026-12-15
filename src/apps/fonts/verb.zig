//! Core-font/Tahoma font verbs: direct downloads, cab extraction, and registration.

const std = @import("std");
const Io = std.Io;
const task_mod = @import("../../core/task.zig");
const provision = @import("../../wine/provision.zig");
const winetricks_mod = @import("../../wine/winetricks.zig");
const fetch = @import("../../net/fetch.zig");
const pins = @import("../../platform/pins.zig");
const log = @import("../../core/applog.zig");
const registry = @import("registry.zig");
const parse = @import("parse.zig");

const RunCtx = provision.RunCtx;
const Clock = std.Io.Clock;
const Pair = registry.Pair;
const Add = registry.Add;
const Removal = registry.Removal;
const Plan = registry.Plan;
const font_keys_64 = parse.font_keys_64;
const external_fonts_key = parse.external_fonts_key;
const font_file_suffixes = parse.font_file_suffixes;
const planFontRegistryRepair = registry.planFontRegistryRepair;
const fontRegistryPatch = registry.fontRegistryPatch;
const writeUtf16RegPatch = registry.writeUtf16RegPatch;
const prefixTempDir = registry.prefixTempDir;
const esc = registry.esc;

const corefonts_url = "https://github.com/pushcx/corefonts/raw/master/";


pub const FontPair = struct { file: []const u8, name: []const u8 };
pub const Package = struct {
    subdir: []const u8,
    file_name: []const u8,
    url: []const u8,
    sha256: []const u8,
    pattern: []const u8,
    fonts: []const FontPair,
};
pub const VerbDef = struct {
    /// the lines `winetricks.log` gets so winetricks sees them installed
    log_lines: []const []const u8,
    packages: []const Package,
};

pub const corefonts_def = VerbDef{
    .log_lines = &.{
        "andale", "arial", "comicsans", "courier", "georgia", "impact", "times", "trebuchet", "verdana", "webdings", "corefonts",
    },
    .packages = &.{
        .{ .subdir = "corefonts", .file_name = "andale32.exe", .url = corefonts_url ++ "andale32.exe", .sha256 = "0524fe42951adc3a7eb870e32f0920313c71f170c859b5f770d82b4ee111e970", .pattern = "AndaleMo.TTF", .fonts = &.{
            .{ .file = "andalemo.ttf", .name = "Andale Mono" },
        } },
        .{ .subdir = "corefonts", .file_name = "arial32.exe", .url = corefonts_url ++ "arial32.exe", .sha256 = "85297a4d146e9c87ac6f74822734bdee5f4b2a722d7eaa584b7f2cbf76f478f6", .pattern = "Arial*.TTF", .fonts = &.{
            .{ .file = "arialbd.ttf", .name = "Arial Bold" },
            .{ .file = "arialbi.ttf", .name = "Arial Bold Italic" },
            .{ .file = "ariali.ttf", .name = "Arial Italic" },
            .{ .file = "arial.ttf", .name = "Arial" },
        } },
        .{ .subdir = "corefonts", .file_name = "arialb32.exe", .url = corefonts_url ++ "arialb32.exe", .sha256 = "a425f0ffb6a1a5ede5b979ed6177f4f4f4fdef6ae7c302a7b7720ef332fec0a8", .pattern = "AriBlk.TTF", .fonts = &.{
            .{ .file = "ariblk.ttf", .name = "Arial Black" },
        } },
        .{ .subdir = "corefonts", .file_name = "comic32.exe", .url = corefonts_url ++ "comic32.exe", .sha256 = "9c6df3feefde26d4e41d4a4fe5db2a89f9123a772594d7f59afd062625cd204e", .pattern = "Comic*.TTF", .fonts = &.{
            .{ .file = "comicbd.ttf", .name = "Comic Sans MS Bold" },
            .{ .file = "comic.ttf", .name = "Comic Sans MS" },
        } },
        .{ .subdir = "corefonts", .file_name = "courie32.exe", .url = corefonts_url ++ "courie32.exe", .sha256 = "bb511d861655dde879ae552eb86b134d6fae67cb58502e6ff73ec5d9151f3384", .pattern = "cour*.ttf", .fonts = &.{
            .{ .file = "courbd.ttf", .name = "Courier New Bold" },
            .{ .file = "courbi.ttf", .name = "Courier New Bold Italic" },
            .{ .file = "couri.ttf", .name = "Courier New Italic" },
            .{ .file = "cour.ttf", .name = "Courier New" },
        } },
        .{ .subdir = "corefonts", .file_name = "georgi32.exe", .url = corefonts_url ++ "georgi32.exe", .sha256 = "2c2c7dcda6606ea5cf08918fb7cd3f3359e9e84338dc690013f20cd42e930301", .pattern = "Georgia*.TTF", .fonts = &.{
            .{ .file = "georgiab.ttf", .name = "Georgia Bold" },
            .{ .file = "georgiai.ttf", .name = "Georgia Italic" },
            .{ .file = "georgia.ttf", .name = "Georgia" },
            .{ .file = "georgiaz.ttf", .name = "Georgia Bold Italic" },
        } },
        .{ .subdir = "corefonts", .file_name = "impact32.exe", .url = corefonts_url ++ "impact32.exe", .sha256 = "6061ef3b7401d9642f5dfdb5f2b376aa14663f6275e60a51207ad4facf2fccfb", .pattern = "Impact.TTF", .fonts = &.{
            .{ .file = "impact.ttf", .name = "Impact" },
        } },
        .{ .subdir = "corefonts", .file_name = "times32.exe", .url = corefonts_url ++ "times32.exe", .sha256 = "db56595ec6ef5d3de5c24994f001f03b2a13e37cee27bc25c58f6f43e8f807ab", .pattern = "Times*.TTF", .fonts = &.{
            .{ .file = "timesbd.ttf", .name = "Times New Roman Bold" },
            .{ .file = "timesbi.ttf", .name = "Times New Roman Bold Italic" },
            .{ .file = "timesi.ttf", .name = "Times New Roman Italic" },
            .{ .file = "times.ttf", .name = "Times New Roman" },
        } },
        .{ .subdir = "corefonts", .file_name = "trebuc32.exe", .url = corefonts_url ++ "trebuc32.exe", .sha256 = "5a690d9bb8510be1b8b4fe49f1f2319651fe51bbe54775ddddd8ef0bd07fdac9", .pattern = "trebuc*.ttf", .fonts = &.{
            .{ .file = "trebucbd.ttf", .name = "Trebuchet MS Bold" },
            .{ .file = "trebucbi.ttf", .name = "Trebuchet MS Bold Italic" },
            .{ .file = "trebucit.ttf", .name = "Trebuchet MS Italic" },
            .{ .file = "trebuc.ttf", .name = "Trebuchet MS" },
        } },
        .{ .subdir = "corefonts", .file_name = "verdan32.exe", .url = corefonts_url ++ "verdan32.exe", .sha256 = "c1cb61255e363166794e47664e2f21af8e3a26cb6346eb8d2ae2fa85dd5aad96", .pattern = "Verdana*.TTF", .fonts = &.{
            .{ .file = "verdanab.ttf", .name = "Verdana Bold" },
            .{ .file = "verdanai.ttf", .name = "Verdana Italic" },
            .{ .file = "verdana.ttf", .name = "Verdana" },
            .{ .file = "verdanaz.ttf", .name = "Verdana Bold Italic" },
        } },
        .{ .subdir = "corefonts", .file_name = "webdin32.exe", .url = corefonts_url ++ "webdin32.exe", .sha256 = "64595b5abc1080fba8610c5c34fab5863408e806aafe84653ca8575bed17d75a", .pattern = "Webdings.TTF", .fonts = &.{
            .{ .file = "webdings.ttf", .name = "Webdings" },
        } },
    },
};
pub const tahoma_def = VerbDef{
    .log_lines = &.{"tahoma"},
    .packages = &.{
        .{ .subdir = "tahoma", .file_name = "IELPKTH.CAB", .url = "https://downloads.sourceforge.net/corefonts/OldFiles/IELPKTH.CAB", .sha256 = "c1be3fb8f0042570be76ec6daa03a99142c88367c1bc810240b85827c715961a", .pattern = "*.TTF", .fonts = &.{
            .{ .file = "tahoma.ttf", .name = "Tahoma" },
            .{ .file = "tahomabd.ttf", .name = "Tahoma Bold" },
        } },
    },
};

pub fn defsFor(verb: []const u8) ?*const VerbDef {
    if (std.mem.eql(u8, verb, "corefonts")) return &corefonts_def;
    if (std.mem.eql(u8, verb, "tahoma")) return &tahoma_def;
    return null;
}


pub fn findExecutable(alloc: std.mem.Allocator, io: Io, rc: *const RunCtx, name: []const u8) ?[]const u8 {
    const needle = "PATH=";
    var path_env: ?[]const u8 = null;
    for (rc.environ_entries) |entry_raw| {
        const entry = std.mem.span(entry_raw);
        if (std.mem.startsWith(u8, entry, needle)) {
            path_env = entry[needle.len..];
            break;
        }
    }
    const path_str = path_env orelse "/usr/local/bin:/usr/bin:/bin";
    var it = std.mem.splitScalar(u8, path_str, ':');
    while (it.next()) |dirpath| {
        if (dirpath.len == 0) continue;
        const candidate = std.fmt.allocPrint(alloc, "{s}/{s}", .{ dirpath, name }) catch return null;
        if (Io.Dir.cwd().access(io, candidate, .{})) |_| {
            return candidate;
        } else |_| {
            alloc.free(candidate);
        }
    }
    return null;
}


pub fn installFontVerb(t: *task_mod.Task, rc: *const RunCtx, wine_bin: []const u8, verb: []const u8) bool {
    const def = defsFor(verb) orelse return false;
    const cabextract = findExecutable(t.alloc, t.io, rc, "cabextract") orelse {
        t.logLine("   cabextract not found; installing the fonts through winetricks");
        return false;
    };
    return doInstallFontVerb(t, rc, wine_bin, verb, def, cabextract) catch |e| {
        t.logLineFmt("   Could not install {s} directly: {s}", .{ verb, @errorName(e) });
        log.warn("direct font install '{s}' failed: {s}", .{ verb, @errorName(e) });
        return false;
    };
}


pub fn doInstallFontVerb(t: *task_mod.Task, rc: *const RunCtx, wine_bin: []const u8, verb: []const u8, def: *const VerbDef, cabextract: []const u8) !bool {
    const alloc = t.alloc;
    const io = t.io;

    var fbuf: [std.fs.max_path_bytes]u8 = undefined;
    const fonts_dir = std.fmt.bufPrint(&fbuf, "{s}/drive_c/windows/Fonts", .{rc.prefix_path}) catch return false;
    Io.Dir.cwd().createDirPath(io, fonts_dir) catch {};
    const temp_root = try prefixTempDir(alloc, io, rc.prefix_path);

    // one build cache with winetricks, so both share one copy
    const cache_dir = try winetricksCacheDir(alloc, rc);
    var registrations: std.ArrayList([2][]const u8) = .empty; // [registered name, file]
    defer registrations.deinit(alloc);

    const token = std.Io.Timestamp.now(io, .awake);
    const work = try std.fmt.allocPrint(alloc, "{s}/aol-font-{d}", .{ temp_root, token });
    Io.Dir.cwd().deleteTree(io, work) catch {};
    defer Io.Dir.cwd().deleteTree(io, work) catch {};
    try Io.Dir.cwd().createDirPath(io, work);

    for (def.packages) |pkg| {
        const cached = try std.fmt.allocPrint(alloc, "{s}/{s}/{s}", .{ cache_dir, pkg.subdir, pkg.file_name });
        if (!cacheIsGood(alloc, io, cached, pkg.sha256)) {
            if (std.fs.path.dirname(cached)) |parent| Io.Dir.cwd().createDirPath(io, parent) catch {};
            t.logLineFmt("   downloading {s}…", .{pkg.file_name});
            fetch.download(alloc, io, pkg.url, cached, &t.cancel_flag, null) catch {
                t.logLineFmt("   Could not download {s}", .{pkg.file_name});
                log.warn("font cache fetch failed for {s}", .{pkg.file_name});
                return false;
            };
            if (!cacheIsGood(alloc, io, cached, pkg.sha256)) {
                t.logLineFmt("   {s} does not match its checksum", .{pkg.file_name});
                log.warn("font cache checksum mismatch for {s}", .{pkg.file_name});
                Io.Dir.cwd().deleteFile(io, cached) catch {};
                return false;
            }
        }
        // extract into the work dir
        const out = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ work, pkg.file_name });
        try Io.Dir.cwd().createDirPath(io, out);
        const argv_cab = [_][]const u8{ cabextract, "-q", "-d", out, cached };
        const cab_out = t.captureCommand(&argv_cab, .{ .raw = .fromSeconds(120), .clock = .awake }, null) catch {
            t.logLineFmt("   cabextract failed on {s}", .{pkg.file_name});
            log.warn("cabextract failed on {s}", .{pkg.file_name});
            return false;
        };
        t.alloc.free(cab_out);

        // copy the matched files into the prefix's Fonts folder — the
        // destination name lowercased; a same-file different-case copy is
        // replaced (Wine's names are case-insensitive, the filesystem is not)
        var odir = try Io.Dir.openDirAbsolute(io, out, .{ .iterate = true });
        defer odir.close(io);
        var oit = odir.iterate();
        while (oit.next(io) catch null) |entry| {
            if (entry.kind == .directory) continue;
            var namebuf: [512]u8 = undefined;
            if (entry.name.len > namebuf.len) continue;
            const lower = std.ascii.lowerString(&namebuf, entry.name);
            if (!wildcardMatches(pkg.pattern, entry.name)) continue;
            const dest = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ fonts_dir, lower });
            // Remove a differently-cased old copy first: Wine is case-
            // insensitive, the filesystem is not, and two copies disagree.
            if (Io.Dir.openDirAbsolute(io, fonts_dir, .{ .iterate = true })) |fd_const| {
                var fd = fd_const;
                defer fd.close(io);
                var fit = fd.iterate();
                while (fit.next(io) catch null) |fe| {
                    if (fe.kind != .file) continue;
                    if (std.mem.eql(u8, fe.name, lower)) continue;
                    if (!std.ascii.eqlIgnoreCase(fe.name, lower)) continue;
                    const old = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ fonts_dir, fe.name });
                    defer alloc.free(old);
                    Io.Dir.cwd().deleteFile(io, old) catch {};
                }
            } else |_| {}
            const fsrc = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ out, entry.name });
            Io.Dir.cwd().copyFile(fsrc, Io.Dir.cwd(), dest, io, .{}) catch {
                log.warn("could not copy {s} into the prefix Fonts folder", .{entry.name});
            };
        }

        for (pkg.fonts) |fp| {
            const fp_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ fonts_dir, fp.file });
            if (Io.Dir.cwd().access(io, fp_path, .{})) |_| {} else |_| {
                t.logLineFmt("   {s} was not in {s}", .{ fp.file, pkg.file_name });
                log.warn("font {s} missing from {s}", .{ fp.file, pkg.file_name });
                return false;
            }
            const reg_name = try std.fmt.allocPrint(alloc, "{s} (TrueType)", .{fp.name});
            try registrations.append(alloc, .{ reg_name, fp.file });
        }
    }

    // The keys winetricks fills by running regedit in both views: Wine
    // shares the Windows NT key between them and keeps a 32-bit copy of
    // the other under Wow6432Node. One 64-bit regedit run writes all three.
    var patch: std.ArrayList(u8) = .empty;
    try patch.print(alloc, "Windows Registry Editor Version 5.00\r\n\r\n", .{});
    const reg_keys = [_][]const u8{
        "HKEY_LOCAL_MACHINE\\Software\\Microsoft\\Windows NT\\CurrentVersion\\Fonts",
        "HKEY_LOCAL_MACHINE\\Software\\Microsoft\\Windows\\CurrentVersion\\Fonts",
        "HKEY_LOCAL_MACHINE\\Software\\Wow6432Node\\Microsoft\\Windows\\CurrentVersion\\Fonts",
    };
    for (reg_keys) |key| {
        try patch.print(alloc, "[{s}]\r\n", .{key});
        for (registrations.items) |kv| {
            const en = try esc(alloc, kv[0]);
            defer alloc.free(en);
            const ef = try esc(alloc, kv[1]);
            defer alloc.free(ef);
            try patch.print(alloc, "\"{s}\"=\"{s}\"\r\n", .{ en, ef });
        }
        try patch.appendSlice(alloc, "\r\n");
    }
    const patch_name = try std.fmt.allocPrint(alloc, "font-{s}.reg", .{verb});
    const patch_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ temp_root, patch_name });
    try writeUtf16RegPatch(alloc, io, patch_path, patch.items);
    defer Io.Dir.cwd().deleteFile(io, patch_path) catch {}; // the "finally: unlink"

    var env = try provision.baseEnv(alloc, rc);
    defer env.deinit();
    try env.put("WINEDEBUG", "-all");
    var wbuf2: [std.fs.max_path_bytes]u8 = undefined;
    const wine_bin_local = winetricks_mod.prefixWinePath(rc, &wbuf2) orelse wine_bin;
    const win_path = try std.fmt.allocPrint(alloc, "C:\\windows\\temp\\{s}", .{patch_name});
    const argv_re = [_][]const u8{ wine_bin_local, "regedit", "/S", win_path };
    // The Python checks regedit's exit code, not a registry readback: the
    // wineserver rewrites system.reg asynchronously while it shuts down, so
    // a file readback mid-run races it. captureCommand turns a nonzero exit
    // into an error, exactly `result.returncode != 0` in the Python.
    const regedit_ok = blk: {
        const out2 = t.captureCommand(&argv_re, .{ .raw = .fromSeconds(180), .clock = .awake }, &env) catch {
            log.warn("wine regedit failed on {s}", .{patch_name});
            break :blk false;
        };
        alloc.free(out2);
        break :blk true;
    };
    if (!regedit_ok) {
        t.logLineFmt("   Could not register the fonts (regedit exit failed on {s})", .{patch_name});
        log.warn("font registration for '{s}' did not land in the registry", .{verb});
        return false;
    }

    // So winetricks, and anything reading its log, sees them installed.
    appendWinetricksLog(alloc, io, rc.prefix_path, def.log_lines) catch {};
    if (std.mem.eql(u8, verb, "corefonts")) {
        var mb: [std.fs.max_path_bytes]u8 = undefined;
        const marker = std.fmt.bufPrint(&mb, "{s}/corefonts.installed", .{fonts_dir}) catch "";
        if (marker.len > 0) {
            if (Io.Dir.cwd().createFile(io, marker, .{ .truncate = true })) |f| {
                f.close(io);
            } else |_| {}
        }
    }
    t.logLineFmt("   Installed {d} {s} fonts directly", .{ registrations.items.len, verb });
    log.info("direct font install '{s}': {d} fonts registered", .{ verb, registrations.items.len });
    return true;
}


pub fn cacheIsGood(alloc: std.mem.Allocator, io: Io, path: []const u8, want: []const u8) bool {
    if (Io.Dir.cwd().access(io, path, .{})) |_| {} else |_| return false;
    const digest = pins.sha256File(path, alloc, io) catch return false;
    const got = std.fmt.bytesToHex(digest, .lower);
    return std.ascii.eqlIgnoreCase(&got, want);
}


pub fn winetricksCacheDir(alloc: std.mem.Allocator, rc: *const RunCtx) ![]const u8 {
    var xdg: ?[]const u8 = null;
    var home: ?[]const u8 = null;
    for (rc.environ_entries) |entry_raw| {
        const entry = std.mem.span(entry_raw);
        if (std.mem.startsWith(u8, entry, "XDG_CACHE_HOME=")) xdg = std.mem.trim(u8, entry["XDG_CACHE_HOME=".len..], " \t\r\n");
        if (std.mem.startsWith(u8, entry, "HOME=")) home = std.mem.trim(u8, entry["HOME=".len..], " \t\r\n");
    }
    if (xdg) |x| if (x.len > 0) return std.fmt.allocPrint(alloc, "{s}/winetricks", .{std.mem.trimEnd(u8, x, "/")});
    const h = home orelse return error.NoHome;
    if (h.len == 0) return error.NoHome;
    return std.fmt.allocPrint(alloc, "{s}/.cache/winetricks", .{h});
}


pub fn appendWinetricksLog(alloc: std.mem.Allocator, io: Io, prefix: []const u8, lines: []const []const u8) !void {
    const path = try std.fmt.allocPrint(alloc, "{s}/winetricks.log", .{prefix});
    const f = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
    defer f.close(io);
    const end = f.length(io) catch 0;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(alloc);
    for (lines) |l| {
        try payload.print(alloc, "{s}\n", .{l});
    }
    try f.writePositionalAll(io, payload.items, end);
}


pub fn wildcardMatches(comptime_pattern: []const u8, name: []const u8) bool {
    var pattern_buf: [64]u8 = undefined;
    var name_buf: [512]u8 = undefined;
    if (comptime_pattern.len > pattern_buf.len or name.len > name_buf.len) return false;
    const pattern = std.ascii.lowerString(&pattern_buf, comptime_pattern);
    const nm = std.ascii.lowerString(&name_buf, name);
    var p: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var star_n: usize = 0;
    while (n < nm.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            p += 1;
            star_n = n;
        } else if (p < pattern.len and pattern[p] == nm[n]) {
            p += 1;
            n += 1;
        } else if (star) |sp| {
            p = sp + 1;
            star_n += 1;
            n = star_n;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

