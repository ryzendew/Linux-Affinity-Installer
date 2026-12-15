//! Carrying preferences, recents and drive letters from one prefix into another.
//!
//! Port of `AffinityManager/affinity_manager/prefsseed.py`. Not everything in
//! an Affinity version folder is configuration: autosaves, the WebView2
//! profile, temp dirs and pid files are volatile and never carried. See
//! `kindOf`.

const std = @import("std");
const ctx_mod = @import("ctx.zig");
const maintenance = @import("maintenance.zig");
const Ctx = ctx_mod.Ctx;

pub const FILL: Mode = .fill;
pub const REPLACE: Mode = .replace;

pub const Mode = enum { fill, replace };

/// `<prefix>/drive_c/users/<user>/AppData/Roaming/Affinity/Affinity/<version>/Settings`
pub const APPDATA_TAIL = [_][]const u8{ "AppData", "Roaming", "Affinity", "Affinity" };

pub const CONFIG: []const u8 = "config";
pub const VOLATILE: []const u8 = "volatile";
pub const UNKNOWN: []const u8 = "unknown";

pub const CONFIG_NAMES = [_][]const u8{
    "Workspaces",         "user",                      "profiles",
    "printing",           "Plugins",                   "LensProfiles",
    "AffinityFonts",      "preferences.dat",           "studios3.dat",
    "home_favourites3.dat", "home_newdocument.dat",    "notificationoptions.dat",
    "mcp.json",
};

pub const VOLATILE_NAMES = [_][]const u8{
    "autosave", "backup", "pid", "EBWebView", "temp", "temp-critical", "CrashReports", "Log.txt",
};
pub const VOLATILE_SUFFIXES = [_][]const u8{".log"};

pub const COMMON_CONFIG_NAMES = [_][]const u8{ "Settings", "user", "modelcache" };
pub const COMMON_VOLATILE_NAMES = [_][]const u8{
    "sp.db", "sp.db-wal", "sp.db-shm", "cs.dat", "cs.json", "ipc.dat", "locks", "clipboard",
};

pub const PROFILE_CONFIG_NAMES = [_][]const u8{ "Favorites", "Links" };

pub const NOT_A_PERSON = [_][]const u8{ "Public", "Default", "All Users", "Default User" };

fn inList(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

fn endsWithVolatileSuffix(name: []const u8) bool {
    for (VOLATILE_SUFFIXES) |suffix| {
        if (name.len >= suffix.len) {
            const tail = name[name.len - suffix.len ..];
            if (std.ascii.eqlIgnoreCase(tail, suffix)) return true;
        }
    }
    return false;
}

pub fn kindOfCommon(name: []const u8) []const u8 {
    if (inList(&COMMON_CONFIG_NAMES, name)) return CONFIG;
    if (inList(&COMMON_VOLATILE_NAMES, name) or endsWithVolatileSuffix(name)) return VOLATILE;
    return UNKNOWN;
}

pub fn kindOf(name: []const u8) []const u8 {
    if (inList(&CONFIG_NAMES, name)) return CONFIG;
    if (inList(&VOLATILE_NAMES, name) or endsWithVolatileSuffix(name)) return VOLATILE;
    return UNKNOWN;
}

pub fn kind_of(name: []const u8) []const u8 {
    return kindOf(name);
}

pub fn kind_of_common(name: []const u8) []const u8 {
    return kindOfCommon(name);
}

pub const Measure = struct {
    files: usize = 0,
    bytes: u64 = 0,
    modified: f64 = 0,
};

fn tsSeconds(ts: std.Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(ts.toMicroseconds())) / 1_000_000.0;
}

fn measureWalk(ctx: *const Ctx, dir_path: []const u8, m: *Measure) !void {
    var dir = maintenance.openDirMaybe(ctx, dir_path) orelse return;
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        const child = try ctx.join(&.{ dir_path, entry.name });
        const st = std.Io.Dir.cwd().statFile(ctx.io, child, .{ .follow_symlinks = false }) catch continue;
        switch (st.kind) {
            .directory => try measureWalk(ctx, child, m),
            .sym_link => {
                // Python's rglob().is_file() follows symlinks to files.
                const target = std.Io.Dir.cwd().statFile(ctx.io, child, .{}) catch continue;
                if (target.kind != .file) continue;
                m.files += 1;
                m.bytes += target.size;
                const mt = tsSeconds(target.mtime);
                if (mt > m.modified) m.modified = mt;
            },
            .file => {
                m.files += 1;
                m.bytes += st.size;
                const mt = tsSeconds(st.mtime);
                if (mt > m.modified) m.modified = mt;
            },
            else => {},
        }
    }
}

pub fn measure(ctx: *const Ctx, path: []const u8) !Measure {
    var m = Measure{};
    try measureWalk(ctx, path, &m);
    return m;
}

pub fn _measure(ctx: *const Ctx, path: []const u8) !Measure {
    return measure(ctx, path);
}

pub const LeftBehind = struct {
    path: []const u8,
    name: []const u8,
    kind: []const u8,
};

pub const DriveCount = struct {
    letter: u8,
    count: usize,
};

pub const Settings = struct {
    prefix: []const u8,
    path: []const u8,
    version: []const u8,
    files: usize,
    bytes: u64,
    modified: f64,

    pub fn hasRecents(self: *const Settings, ctx: *const Ctx) bool {
        const p = ctx.join(&.{ self.path, "RecentFiles.xml" }) catch return false;
        return ctx.fileExists(p);
    }

    pub fn has_recents(self: *const Settings, ctx: *const Ctx) bool {
        return self.hasRecents(ctx);
    }

    fn beside(self: *const Settings, ctx: *const Ctx) ![][]const u8 {
        const version_dir = std.fs.path.dirname(self.path) orelse return &.{};
        var out: std.ArrayList([]const u8) = .empty;
        const names = try maintenance.listDirSorted(ctx, version_dir);
        for (names) |name| {
            if (std.mem.eql(u8, name, "Settings")) continue;
            try out.append(ctx.alloc, try ctx.join(&.{ version_dir, name }));
        }
        return out.toOwnedSlice(ctx.alloc);
    }

    pub fn extras(self: *const Settings, ctx: *const Ctx) ![][]const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (try self.beside(ctx)) |p| {
            if (std.mem.eql(u8, kindOf(std.fs.path.basename(p)), CONFIG)) {
                try out.append(ctx.alloc, p);
            }
        }
        return out.toOwnedSlice(ctx.alloc);
    }

    pub fn leftBehind(self: *const Settings, ctx: *const Ctx) ![]LeftBehind {
        var out: std.ArrayList(LeftBehind) = .empty;
        for (try self.beside(ctx)) |p| {
            const name = std.fs.path.basename(p);
            const kind = kindOf(name);
            if (!std.mem.eql(u8, kind, CONFIG)) {
                try out.append(ctx.alloc, .{ .path = p, .name = name, .kind = kind });
            }
        }
        return out.toOwnedSlice(ctx.alloc);
    }

    pub fn left_behind(self: *const Settings, ctx: *const Ctx) ![]LeftBehind {
        return self.leftBehind(ctx);
    }

    pub fn commonDir(self: *const Settings, ctx: *const Ctx) ![]const u8 {
        const version_dir = std.fs.path.dirname(self.path) orelse self.path;
        const aff_root = std.fs.path.dirname(version_dir) orelse version_dir;
        const roaming = std.fs.path.dirname(aff_root) orelse aff_root;
        return ctx.join(&.{ roaming, "Common", std.fs.path.basename(version_dir) });
    }

    pub fn common_dir(self: *const Settings, ctx: *const Ctx) ![]const u8 {
        return self.commonDir(ctx);
    }

    fn commonEntries(self: *const Settings, ctx: *const Ctx) ![][]const u8 {
        const common = try self.commonDir(ctx);
        if (!ctx.dirExists(common)) return &.{};
        var out: std.ArrayList([]const u8) = .empty;
        for (try maintenance.listDirSorted(ctx, common)) |name| {
            try out.append(ctx.alloc, try ctx.join(&.{ common, name }));
        }
        return out.toOwnedSlice(ctx.alloc);
    }

    pub fn commonExtras(self: *const Settings, ctx: *const Ctx) ![][]const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (try self.commonEntries(ctx)) |p| {
            if (std.mem.eql(u8, kindOfCommon(std.fs.path.basename(p)), CONFIG)) {
                try out.append(ctx.alloc, p);
            }
        }
        return out.toOwnedSlice(ctx.alloc);
    }

    pub fn common_left_behind(self: *const Settings, ctx: *const Ctx) ![]LeftBehind {
        var out: std.ArrayList(LeftBehind) = .empty;
        for (try self.commonEntries(ctx)) |p| {
            const name = std.fs.path.basename(p);
            const kind = kindOfCommon(name);
            if (!std.mem.eql(u8, kind, CONFIG)) {
                try out.append(ctx.alloc, .{ .path = p, .name = name, .kind = kind });
            }
        }
        return out.toOwnedSlice(ctx.alloc);
    }

    pub fn profileDir(self: *const Settings, ctx: *const Ctx) ![]const u8 {
        var p = self.path;
        var i: usize = 0;
        while (i < 6) : (i += 1) {
            p = std.fs.path.dirname(p) orelse break;
        }
        return ctx.alloc.dupe(u8, p);
    }

    pub fn profile_dir(self: *const Settings, ctx: *const Ctx) ![]const u8 {
        return self.profileDir(ctx);
    }

    pub fn profileExtras(self: *const Settings, ctx: *const Ctx) ![][]const u8 {
        const profile = try self.profileDir(ctx);
        var out: std.ArrayList([]const u8) = .empty;
        for (PROFILE_CONFIG_NAMES) |name| {
            const p = try ctx.join(&.{ profile, name });
            if (ctx.dirExists(p) and !ctx.isSymlink(p) and maintenance.dirHasEntries(ctx, p)) {
                try out.append(ctx.alloc, p);
            }
        }
        return out.toOwnedSlice(ctx.alloc);
    }

    pub fn profile_extras(self: *const Settings, ctx: *const Ctx) ![][]const u8 {
        return self.profileExtras(ctx);
    }

    pub fn recentsByDrive(self: *const Settings, ctx: *const Ctx) ![]DriveCount {
        const p = try ctx.join(&.{ self.path, "RecentFiles.xml" });
        const text = ctx.readFileOrNull(p, 64 * 1024 * 1024) orelse return &.{};
        var counts: [26]usize = @splat(0);
        var i: usize = 0;
        while (i + 2 < text.len) : (i += 1) {
            const c = text[i];
            if (!std.ascii.isAlphabetic(c)) continue;
            if (i > 0 and ctx_mod.isAlnum(text[i - 1])) continue;
            if (text[i + 1] != ':' or text[i + 2] != '\\') continue;
            const upper = std.ascii.toUpper(c);
            counts[upper - 'A'] += 1;
        }
        var out: std.ArrayList(DriveCount) = .empty;
        for (counts, 0..) |cnt, idx| {
            if (cnt > 0) try out.append(ctx.alloc, .{ .letter = @as(u8, 'A') + @as(u8, @intCast(idx)), .count = cnt });
        }
        return out.toOwnedSlice(ctx.alloc);
    }

    pub fn recents_by_drive(self: *const Settings, ctx: *const Ctx) ![]DriveCount {
        return self.recentsByDrive(ctx);
    }
};

fn cmpSettingsModified(_: void, a: Settings, b: Settings) bool {
    if (a.modified != b.modified) return a.modified > b.modified;
    return std.mem.lessThan(u8, a.path, b.path);
}

/// Every Affinity Settings directory in a prefix, newest first.
pub fn settingsIn(ctx: *const Ctx, prefix: []const u8) ![]Settings {
    const alloc = ctx.alloc;
    const p = try ctx.expandHome(prefix);
    const users = try ctx.join(&.{ p, "drive_c", "users" });
    var out: std.ArrayList(Settings) = .empty;
    if (!ctx.dirExists(users)) return out.toOwnedSlice(alloc);

    for (try maintenance.listDirSorted(ctx, users)) |user_name| {
        const user = try ctx.join(&.{ users, user_name });
        if (!ctx.dirExists(user)) continue;
        const root = try ctx.join(&.{ user, "AppData", "Roaming", "Affinity", "Affinity" });
        if (!ctx.dirExists(root)) continue;
        for (try maintenance.listDirSorted(ctx, root)) |version_name| {
            const version_dir = try ctx.join(&.{ root, version_name });
            const found = try ctx.join(&.{ version_dir, "Settings" });
            if (!ctx.dirExists(found)) continue;
            const m = try measure(ctx, found);
            if (m.files == 0) continue;
            try out.append(alloc, .{
                .prefix = p,
                .path = found,
                .version = version_name,
                .files = m.files,
                .bytes = m.bytes,
                .modified = m.modified,
            });
        }
    }
    std.mem.sort(Settings, out.items, {}, cmpSettingsModified);
    return out.toOwnedSlice(alloc);
}

pub fn settings_in(ctx: *const Ctx, prefix: []const u8) ![]Settings {
    return settingsIn(ctx, prefix);
}

/// Settings worth offering as a source, across several prefixes.
pub fn sources(ctx: *const Ctx, prefixes: []const []const u8, exclude: ?[]const u8) ![]Settings {
    const alloc = ctx.alloc;
    const skip: ?[]const u8 = if (exclude) |ex| resolvePathOrNull(ctx, ex) else null;
    var out: std.ArrayList(Settings) = .empty;
    for (prefixes) |prefix| {
        const p = try ctx.expandHome(prefix);
        if (skip) |sk| {
            const resolved = resolvePathOrNull(ctx, p) orelse continue;
            if (std.mem.eql(u8, resolved, sk)) continue;
        }
        const found = try settingsIn(ctx, p);
        try out.appendSlice(alloc, found);
    }
    std.mem.sort(Settings, out.items, {}, cmpSettingsModified);
    return out.toOwnedSlice(alloc);
}

fn resolvePathOrNull(ctx: *const Ctx, p: []const u8) ?[]const u8 {
    return maintenance.resolvePath(ctx, p) catch null;
}

/// Make sense of a path the user typed or browsed to: a prefix, the Settings
/// directory itself, or the version directory above it.
pub fn resolveSource(ctx: *const Ctx, path: []const u8) !?Settings {
    const p = try ctx.expandHome(path);
    if (!ctx.dirExists(p)) return null;
    const base = std.fs.path.basename(p);
    if (std.mem.eql(u8, base, "Settings")) {
        const m = try measure(ctx, p);
        if (m.files == 0) return null;
        return Settings{
            .prefix = p,
            .path = p,
            .version = try ctx.alloc.dupe(u8, std.fs.path.basename(std.fs.path.dirname(p) orelse p)),
            .files = m.files,
            .bytes = m.bytes,
            .modified = m.modified,
        };
    }
    const nested = try ctx.join(&.{ p, "Settings" });
    if (ctx.dirExists(nested)) return resolveSource(ctx, nested);
    const found = try settingsIn(ctx, p);
    if (found.len == 0) return null;
    return found[0];
}

pub fn resolve_source(ctx: *const Ctx, path: []const u8) !?Settings {
    return resolveSource(ctx, path);
}

/// The current login name (getpass.getuser(): LOGNAME, USER, LNAME, USERNAME).
pub fn loginUser(ctx: *const Ctx) []const u8 {
    const keys = [_][]const u8{ "LOGNAME", "USER", "LNAME", "USERNAME" };
    for (keys) |k| {
        if (ctx.getenv(k)) |v| return v;
    }
    return "user";
}

/// Where settings go in a prefix that may not have any yet.
pub fn destinationFor(ctx: *const Ctx, prefix: []const u8, version: ?[]const u8) ![]const u8 {
    const p = try ctx.expandHome(prefix);
    const existing = try settingsIn(ctx, p);
    if (existing.len > 0) {
        if (version) |ver| {
            for (existing) |s| {
                if (std.mem.eql(u8, s.version, ver)) return s.path;
            }
        }
        return existing[0].path;
    }

    const users = try ctx.join(&.{ p, "drive_c", "users" });
    var user_path: ?[]const u8 = null;
    const me = loginUser(ctx);
    if (ctx.dirExists(users)) {
        var names: std.ArrayList([]const u8) = .empty;
        for (try maintenance.listDirSorted(ctx, users)) |name| {
            if (inList(&NOT_A_PERSON, name)) continue;
            const d = try ctx.join(&.{ users, name });
            if (ctx.dirExists(d)) try names.append(ctx.alloc, name);
        }
        for (names.items) |name| {
            if (std.mem.eql(u8, name, me)) {
                user_path = try ctx.join(&.{ users, name });
                break;
            }
        }
        if (user_path == null and names.items.len > 0) {
            user_path = try ctx.join(&.{ users, names.items[0] });
        }
    }
    if (user_path == null) user_path = try ctx.join(&.{ users, me });
    const ver = version orelse "3.0";
    return ctx.join(&.{ user_path.?, "AppData", "Roaming", "Affinity", "Affinity", ver, "Settings" });
}

pub fn destination_for(ctx: *const Ctx, prefix: []const u8, version: ?[]const u8) ![]const u8 {
    return destinationFor(ctx, prefix, version);
}

/// The per-user Affinity roaming data directory (`.../Affinity/Affinity/3.0`)
/// inside a prefix, with the installer's USER/LOGNAME/"user" fallback.
pub fn getAffinityV3UserDataDir(ctx: *const Ctx, prefix: []const u8, version: ?[]const u8) ![]const u8 {
    const p = try ctx.expandHome(prefix);
    const username = ctx.getenv("USER") orelse ctx.getenv("LOGNAME") orelse "user";
    return ctx.join(&.{
        p, "drive_c", "users", username, "AppData", "Roaming", "Affinity", "Affinity",
        version orelse "3.0",
    });
}

pub fn get_affinity_v3_user_data_dir(ctx: *const Ctx, prefix: []const u8, version: ?[]const u8) ![]const u8 {
    return getAffinityV3UserDataDir(ctx, prefix, version);
}

pub const SeedResult = struct {
    added: [][]const u8 = &.{},
    replaced: [][]const u8 = &.{},
    kept: [][]const u8 = &.{},
    saved_aside: ?[]const u8 = null,
    extras: [][]const u8 = &.{},
};

const TreeEntry = struct {
    rel: []const u8,
    full: []const u8,
    is_dir: bool,
};

fn collectTree(ctx: *const Ctx, root: []const u8) ![]TreeEntry {
    var out: std.ArrayList(TreeEntry) = .empty;
    try collectTreeRec(ctx, root, "", &out);
    std.mem.sort(TreeEntry, out.items, {}, struct {
        fn lt(_: void, a: TreeEntry, b: TreeEntry) bool {
            return std.mem.lessThan(u8, a.rel, b.rel);
        }
    }.lt);
    return out.toOwnedSlice(ctx.alloc);
}

fn collectTreeRec(ctx: *const Ctx, dir_path: []const u8, rel_prefix: []const u8, out: *std.ArrayList(TreeEntry)) !void {
    const names = try maintenance.listDirSorted(ctx, dir_path);
    for (names) |name| {
        const full = try ctx.join(&.{ dir_path, name });
        const rel = if (rel_prefix.len == 0)
            try ctx.alloc.dupe(u8, name)
        else
            try std.fmt.allocPrint(ctx.alloc, "{s}/{s}", .{ rel_prefix, name });
        const st = std.Io.Dir.cwd().statFile(ctx.io, full, .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .directory) {
            try out.append(ctx.alloc, .{ .rel = rel, .full = full, .is_dir = true });
            try collectTreeRec(ctx, full, rel, out);
        } else {
            try out.append(ctx.alloc, .{ .rel = rel, .full = full, .is_dir = false });
        }
    }
}

/// What the user will end up with. Writes nothing.
pub fn plan(ctx: *const Ctx, source: Settings, destination: []const u8) !SeedResult {
    const alloc = ctx.alloc;
    const dest = try ctx.expandHome(destination);
    var added: std.ArrayList([]const u8) = .empty;
    var replaced: std.ArrayList([]const u8) = .empty;
    for (try collectTree(ctx, source.path)) |entry| {
        if (entry.is_dir) continue;
        const target = try ctx.join(&.{ dest, entry.rel });
        if (ctx.exists(target)) {
            try replaced.append(alloc, entry.rel);
        } else {
            try added.append(alloc, entry.rel);
        }
    }
    var extras: std.ArrayList([]const u8) = .empty;
    for (try source.extras(ctx)) |e| try extras.append(alloc, try alloc.dupe(u8, std.fs.path.basename(e)));
    for (try source.commonExtras(ctx)) |e| {
        try extras.append(alloc, try std.fmt.allocPrint(alloc, "Common/{s}", .{std.fs.path.basename(e)}));
    }
    for (try source.profileExtras(ctx)) |e| try extras.append(alloc, try alloc.dupe(u8, std.fs.path.basename(e)));
    return .{
        .added = try added.toOwnedSlice(alloc),
        .replaced = try replaced.toOwnedSlice(alloc),
        .kept = &.{},
        .saved_aside = null,
        .extras = try extras.toOwnedSlice(alloc),
    };
}

fn dashStamp(alloc: std.mem.Allocator, secs: i64) ![]const u8 {
    if (secs < 0) return alloc.dupe(u8, "1970-01-01-000000");
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(secs) };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(alloc, "{d:0>4}-{d:0>2}-{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    });
}

fn stampNow(ctx: *const Ctx) ![]const u8 {
    return dashStamp(ctx.alloc, ctx.nowSecs());
}

/// The most recent `.before-copy-` directory beside this Settings folder.
pub fn asideOf(ctx: *const Ctx, destination: []const u8) ?[]const u8 {
    const dest = ctx.expandHome(destination) catch return null;
    const parent = std.fs.path.dirname(dest) orelse return null;
    const base = std.fs.path.basename(dest);
    const prefix = std.fmt.allocPrint(ctx.alloc, "{s}.before-copy-", .{base}) catch return null;
    const names = maintenance.listDirSorted(ctx, parent) catch return null;
    var best: ?[]const u8 = null;
    for (names) |name| {
        if (!std.mem.startsWith(u8, name, prefix)) continue;
        if (best == null or std.mem.lessThan(u8, best.?, name)) best = name;
    }
    if (best) |b| return ctx.join(&.{ parent, b }) catch null;
    return null;
}

pub fn aside_of(ctx: *const Ctx, destination: []const u8) ?[]const u8 {
    return asideOf(ctx, destination);
}

fn copyFileFollow(ctx: *const Ctx, src: []const u8, dst: []const u8) !void {
    const st = std.Io.Dir.cwd().statFile(ctx.io, src, .{}) catch return error.FileNotFound;
    if (std.fs.path.dirname(dst)) |d| try ctx.makeDir(d);
    try std.Io.Dir.cwd().copyFile(src, std.Io.Dir.cwd(), dst, ctx.io, .{
        .permissions = st.permissions,
        .replace = true,
    });
    std.Io.Dir.cwd().setTimestamps(ctx.io, dst, .{
        .access_timestamp = .init(st.atime),
        .modify_timestamp = .init(st.mtime),
    }) catch {};
}

fn ancestor(path: []const u8, n: usize) []const u8 {
    var p = path;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        p = std.fs.path.dirname(p) orelse break;
    }
    return p;
}

const ExtraTask = struct { entry: []const u8, into: []const u8, label: []const u8 };

/// Copy one Settings directory into another prefix.
pub fn seed(ctx: *const Ctx, source: Settings, destination: []const u8, mode: Mode) !SeedResult {
    const alloc = ctx.alloc;
    const dest = try ctx.expandHome(destination);
    var saved_aside: ?[]const u8 = null;

    if (mode == .replace and ctx.dirExists(dest) and maintenance.dirHasEntries(ctx, dest)) {
        saved_aside = try std.fmt.allocPrint(alloc, "{s}.before-copy-{s}", .{ dest, try stampNow(ctx) });
        try ctx.rename(dest, saved_aside.?);
    }
    try ctx.makeDir(dest);

    var added: std.ArrayList([]const u8) = .empty;
    var replaced: std.ArrayList([]const u8) = .empty;
    var kept: std.ArrayList([]const u8) = .empty;

    for (try collectTree(ctx, source.path)) |entry| {
        const target = try ctx.join(&.{ dest, entry.rel });
        if (entry.is_dir) {
            try ctx.makeDir(target);
            continue;
        }
        if (ctx.exists(target)) {
            if (mode == .fill) {
                try kept.append(alloc, entry.rel);
                continue;
            }
            try replaced.append(alloc, entry.rel);
        } else {
            try added.append(alloc, entry.rel);
        }
        if (std.fs.path.dirname(target)) |parent| try ctx.makeDir(parent);
        try copyFileFollow(ctx, entry.full, target);
    }

    const version_dir = std.fs.path.dirname(dest) orelse dest;
    const common_dir = try ctx.join(&.{
        std.fs.path.dirname(std.fs.path.dirname(version_dir) orelse version_dir) orelse version_dir,
        "Common",
        std.fs.path.basename(version_dir),
    });
    const profile_dir = ancestor(version_dir, 5);
    const stamp = try stampNow(ctx);

    var tasks: std.ArrayList(ExtraTask) = .empty;
    for (try source.extras(ctx)) |e| {
        try tasks.append(alloc, .{ .entry = e, .into = version_dir, .label = try alloc.dupe(u8, std.fs.path.basename(e)) });
    }
    for (try source.commonExtras(ctx)) |e| {
        try tasks.append(alloc, .{
            .entry = e,
            .into = common_dir,
            .label = try std.fmt.allocPrint(alloc, "Common/{s}", .{std.fs.path.basename(e)}),
        });
    }
    for (try source.profileExtras(ctx)) |e| {
        try tasks.append(alloc, .{ .entry = e, .into = profile_dir, .label = try alloc.dupe(u8, std.fs.path.basename(e)) });
    }

    var extras: std.ArrayList([]const u8) = .empty;
    for (tasks.items) |task| {
        const name = std.fs.path.basename(task.entry);
        const target = try ctx.join(&.{ task.into, name });
        if (ctx.exists(target) or ctx.isSymlink(target)) {
            if (mode == .fill) {
                try kept.append(alloc, try std.fmt.allocPrint(alloc, "../{s}", .{task.label}));
                continue;
            }
            const aside = try std.fmt.allocPrint(alloc, "{s}.before-copy-{s}", .{ target, stamp });
            try ctx.rename(target, aside);
        }
        try ctx.makeDir(task.into);
        const st = std.Io.Dir.cwd().statFile(ctx.io, task.entry, .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .directory) {
            try maintenance.copyTree(ctx, task.entry, target, .{});
        } else {
            try maintenance.copyEntry(ctx, task.entry, target);
        }
        try extras.append(alloc, task.label);
    }

    return .{
        .added = try added.toOwnedSlice(alloc),
        .replaced = try replaced.toOwnedSlice(alloc),
        .kept = try kept.toOwnedSlice(alloc),
        .saved_aside = saved_aside,
        .extras = try extras.toOwnedSlice(alloc),
    };
}

// ── drive letters ────────────────────────────────────────────────────────────

pub const PrefixNotReady = error{PrefixNotReady};

pub const DriveLetter = struct {
    letter: []const u8, // lower case, no colon: "w"
    target: []const u8, // where it points: "/mnt/work"

    pub fn label(self: *const DriveLetter, alloc: std.mem.Allocator) ![]const u8 {
        const up = if (self.letter.len > 0) std.ascii.toUpper(self.letter[0]) else '?';
        return std.fmt.allocPrint(alloc, "{c}:", .{up});
    }

    pub fn available(self: *const DriveLetter, ctx: *const Ctx) bool {
        return ctx.dirExists(self.target);
    }
};

fn isWineOwned(letter: []const u8) bool {
    return letter.len >= 1 and (std.ascii.toLower(letter[0]) == 'c' or std.ascii.toLower(letter[0]) == 'z');
}

/// The user's drive designations in a prefix (only single-colon symlinks,
/// skipping Wine's own C:/Z: and relative targets).
pub fn driveLetters(ctx: *const Ctx, prefix: []const u8) ![]DriveLetter {
    const alloc = ctx.alloc;
    const root = try ctx.expandHome(prefix);
    const dosdevices = try ctx.join(&.{ root, "dosdevices" });
    var out: std.ArrayList(DriveLetter) = .empty;
    const names = maintenance.listDirSorted(ctx, dosdevices) catch return out.toOwnedSlice(alloc);
    for (names) |name| {
        if (name.len != 2 or name[1] != ':' or !std.ascii.isAlphabetic(name[0])) continue;
        const letter = try std.fmt.allocPrint(alloc, "{c}", .{std.ascii.toLower(name[0])});
        if (isWineOwned(letter)) continue;
        const entry = try ctx.join(&.{ dosdevices, name });
        if (!ctx.isSymlink(entry)) continue;
        const target = ctx.readLink(entry) catch continue;
        if (!std.fs.path.isAbsolute(target)) continue;
        try out.append(alloc, .{ .letter = letter, .target = target });
    }
    return out.toOwnedSlice(alloc);
}

pub fn drive_letters(ctx: *const Ctx, prefix: []const u8) ![]DriveLetter {
    return driveLetters(ctx, prefix);
}

/// The prefix a Settings folder lives in, or null for a copy out of any prefix.
pub fn prefixOf(ctx: *const Ctx, path: []const u8) ?[]const u8 {
    const resolved = maintenance.resolvePath(ctx, path) catch return null;
    var parent = std.fs.path.dirname(resolved) orelse return null;
    while (true) {
        const dosdevices = ctx.join(&.{ parent, "dosdevices" }) catch return null;
        const drive_c = ctx.join(&.{ parent, "drive_c" }) catch return null;
        if (ctx.dirExists(dosdevices) and ctx.dirExists(drive_c)) {
            return ctx.alloc.dupe(u8, parent) catch null;
        }
        const next = std.fs.path.dirname(parent) orelse return null;
        if (std.mem.eql(u8, next, parent)) return null;
        parent = next;
    }
}

pub fn prefix_of(ctx: *const Ctx, path: []const u8) ?[]const u8 {
    return prefixOf(ctx, path);
}

/// Has Wine created this prefix's drives? The safe test is dosdevices/c:.
pub fn isInitialised(ctx: *const Ctx, prefix: []const u8) bool {
    const p = ctx.expandHome(prefix) catch return false;
    const link = ctx.join(&.{ p, "dosdevices", "c:" }) catch return false;
    return ctx.isSymlink(link);
}

pub fn is_initialised(ctx: *const Ctx, prefix: []const u8) bool {
    return isInitialised(ctx, prefix);
}

/// Create these drive letters in an initialised prefix. Never overwrites.
pub fn importDriveLetters(ctx: *const Ctx, prefix: []const u8, letters: []const DriveLetter) ![][]const u8 {
    const alloc = ctx.alloc;
    const root = try ctx.expandHome(prefix);
    if (!isInitialised(ctx, root)) return error.PrefixNotReady;
    const dosdevices = try ctx.join(&.{ root, "dosdevices" });
    var notes: std.ArrayList([]const u8) = .empty;

    for (letters) |d| {
        const letter = if (d.letter.len > 0) try std.fmt.allocPrint(alloc, "{c}", .{std.ascii.toLower(d.letter[0])}) else "";
        const label = try d.label(alloc);
        if (isWineOwned(letter)) {
            try notes.append(alloc, try std.fmt.allocPrint(alloc, "{s} belongs to Wine; left alone", .{label}));
            continue;
        }
        const link = try std.fmt.allocPrint(alloc, "{s}/{s}:", .{ dosdevices, letter });
        if (ctx.isSymlink(link) or ctx.exists(link)) {
            const current: ?[]const u8 = ctx.readLink(link) catch null;
            if (current != null and std.mem.eql(u8, current.?, d.target)) {
                try notes.append(alloc, try std.fmt.allocPrint(alloc, "{s} is already {s}", .{ label, d.target }));
            } else {
                try notes.append(alloc, try std.fmt.allocPrint(alloc, "{s} is already {s}; left alone rather than pointed at {s}", .{
                    label, current orelse "something else", d.target,
                }));
            }
            continue;
        }
        const available = ctx.dirExists(d.target);
        std.Io.Dir.cwd().symLink(ctx.io, d.target, link, .{ .is_directory = available }) catch |err| {
            try notes.append(alloc, try std.fmt.allocPrint(alloc, "could not create {s}: {s}", .{ label, @errorName(err) }));
            continue;
        };
        try notes.append(alloc, try std.fmt.allocPrint(alloc, "{s} -> {s}{s}", .{
            label,
            d.target,
            if (available) "" else "  (not mounted right now)",
        }));
    }
    return notes.toOwnedSlice(alloc);
}

pub fn import_drive_letters(ctx: *const Ctx, prefix: []const u8, letters: []const DriveLetter) ![][]const u8 {
    return importDriveLetters(ctx, prefix, letters);
}

