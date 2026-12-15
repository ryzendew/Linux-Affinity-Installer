//! Distro detection — real data from /etc/os-release and /proc.
//! Port of the installer's detect_distro() family (app.md §2.5/§2.6),
//! Linux-only by design.

const std = @import("std");

pub const Distro = struct {
    pretty_name: []const u8 = "unknown",
    id: []const u8 = "unknown",
    id_like: []const u8 = "",
    version_id: []const u8 = "",
    version_codename: []const u8 = "",
    debian_codename: []const u8 = "",
    ubuntu_codename: []const u8 = "",
    kernel: []const u8 = "",
    /// Omarchy is Arch plus its own installer/defaults; treat it as an
    /// Arch-family system, but flag it for the unsupported-distro warning.
    omarchy: bool = false,

    pub fn family(self: *const Distro) Family {
        // Same families the installer dispatches on in _distro_install_commands().
        const id = self.id;
        const like = self.id_like;
        if (self.omarchy or contains(id, "omarchy") or contains(like, "omarchy")) return .pacman;
        if (contains(id, "fedora") or contains(like, "fedora")) return .rpm;
        if (contains(id, "opensuse") or contains(like, "suse")) return .zypper;
        if (contains(id, "arch") or contains(like, "arch")) return .pacman;
        if (contains(id, "ubuntu") or contains(like, "ubuntu") or
            contains(id, "debian") or contains(like, "debian")) return .apt;
        return .unknown;
    }
};

pub const Family = enum { apt, dnf_rpm, rpm, zypper, pacman, unknown };

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (hay.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        var same = true;
        for (needle, 0..) |ch, j| {
            if (std.ascii.toLower(hay[i + j]) != std.ascii.toLower(ch)) {
                same = false;
                break;
            }
        }
        if (same) return true;
    }
    return false;
}

/// Parse /etc/os-release (also ACCEPTS /etc/os-release-style text for tests).
pub fn parse(alloc: std.mem.Allocator, io: std.Io, text: []const u8) !Distro {
    var d = Distro{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = line[0..eq];
        var val = std.mem.trim(u8, line[eq + 1 ..], " \t\r\"");
        val = try alloc.dupe(u8, val);
        if (std.mem.eql(u8, key, "PRETTY_NAME")) d.pretty_name = val;
        if (std.mem.eql(u8, key, "ID")) d.id = val;
        if (std.mem.eql(u8, key, "ID_LIKE")) d.id_like = val;
        if (std.mem.eql(u8, key, "VERSION_ID")) d.version_id = val;
        if (std.mem.eql(u8, key, "VERSION_CODENAME")) d.version_codename = val;
        if (std.mem.eql(u8, key, "DEBIAN_CODENAME")) d.debian_codename = val;
        if (std.mem.eql(u8, key, "UBUNTU_CODENAME")) d.ubuntu_codename = val;
    }
    if (d.version_codename.len == 0 and d.ubuntu_codename.len > 0) d.version_codename = d.ubuntu_codename;
    d.omarchy = containsIgnoreCase(text, "omarchy");

    // `detect_distro` normalisation: lowercase id; "pika" → "pikaos"; other
    // Ubuntu respins that name an Ubuntu release (UBUNTU_CODENAME) or
    // ID_LIKE=...ubuntu are promoted to ubuntu (except Mint/Zorin/Pop/PikaOS).
    d.id = lowerDup(alloc, d.id);
    if (std.mem.eql(u8, d.id, "pika")) d.id = "pikaos";
    const id_like_lower = lowerDup(alloc, d.id_like);
    const is_named = std.mem.eql(u8, d.id, "ubuntu") or std.mem.eql(u8, d.id, "linuxmint") or
        std.mem.eql(u8, d.id, "zorin") or std.mem.eql(u8, d.id, "pop");
    if (!is_named and (tokenIn(id_like_lower, "ubuntu") or
        (d.ubuntu_codename.len > 0 and !std.mem.eql(u8, d.id, "pikaos"))))
    {
        d.id = "ubuntu";
    }
    d.kernel = kernelRelease(alloc, io);
    return d;
}

fn lowerDup(alloc: std.mem.Allocator, s: []const u8) []const u8 {
    const out = alloc.alloc(u8, s.len) catch return s;
    for (s, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

fn tokenIn(hay: []const u8, needle: []const u8) bool {
    var i: usize = 0;
    while (i < hay.len) {
        while (i < hay.len and (hay[i] == ' ' or hay[i] == '\t' or hay[i] == ',')) i += 1;
        const start = i;
        while (i < hay.len and hay[i] != ' ' and hay[i] != '\t' and hay[i] != ',') i += 1;
        if (i > start and std.mem.eql(u8, hay[start..i], needle)) return true;
    }
    return false;
}

pub fn detect(alloc: std.mem.Allocator, io: std.Io) !Distro {
    const text = try std.Io.Dir.cwd().readFileAlloc(io, "/etc/os-release", alloc, .limited(64 * 1024));
    return parse(alloc, io, text);
}

fn pathPresent(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// Look for Omarchy even though its os-release usually still says Arch Linux:
/// it installs its own tree under the home directory and provides omarchy-*
/// commands and environment markers. Also checks /etc/os-release text in case
/// an Omarchy image names itself explicitly.
pub fn detectOmarchy(io: std.Io, home: []const u8, environ: []const [*:0]const u8) bool {
    for (environ) |entry| {
        const s = std.mem.span(entry);
        if (std.mem.startsWith(u8, s, "OMARCHY_PATH=") or std.mem.startsWith(u8, s, "OMARCHY_INSTALL=")) {
            const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
            if (std.mem.trim(u8, s[eq + 1 ..], " \t\r\n").len > 0) return true;
        }
    }
    const fixed = [_][]const u8{
        "/etc/omarchy-release",
        "/etc/omarchy",
        "/usr/share/omarchy",
        "/usr/local/share/omarchy",
        "/opt/omarchy",
        "/var/lib/omarchy",
        "/usr/bin/omarchy",
        "/usr/local/bin/omarchy",
        "/usr/bin/omarchy-menu",
        "/usr/local/bin/omarchy-menu",
        "/usr/bin/omarchy-update",
        "/usr/local/bin/omarchy-update",
    };
    for (fixed) |p| if (pathPresent(io, p)) return true;
    if (home.len > 0) {
        const home_markers = [_][]const u8{
            "/.local/share/omarchy",
            "/.config/omarchy",
            "/.omarchy",
            "/.local/bin/omarchy",
            "/.local/bin/omarchy-menu",
        };
        for (home_markers) |tail| {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const p = std.fmt.bufPrint(&buf, "{s}{s}", .{ std.mem.trimEnd(u8, home, "/"), tail }) catch continue;
            if (pathPresent(io, p)) return true;
        }
    }
    if (std.Io.Dir.cwd().readFileAlloc(io, "/etc/os-release", std.heap.page_allocator, .limited(64 * 1024))) |text| {
        defer std.heap.page_allocator.free(text);
        if (containsIgnoreCase(text, "omarchy")) return true;
    } else |_| {}
    return false;
}

pub fn kernelRelease(alloc: std.mem.Allocator, io: std.Io) []const u8 {
    // /proc files stat as zero-length, so size-based readers see nothing;
    // read with a fixed buffer instead.
    var buf: [128]u8 = undefined;
    var f = std.Io.Dir.cwd().openFile(io, "/proc/sys/kernel/osrelease", .{}) catch return "";
    defer f.close(io);
    const n = f.readStreaming(io, &.{&buf}) catch return "";
    return alloc.dupe(u8, std.mem.trim(u8, buf[0..n], " \t\r\n")) catch "";
}

test "parse os-release" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const text =
        \\NAME="Fedora Linux"
        \\PRETTY_NAME="Fedora Linux 42"
        \\ID=fedora
        \\ID_LIKE="rhel fedora"
        \\VERSION_ID="42"
        \\
    ;
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const d = try parse(arena.allocator(), threaded.io(), text);
    try std.testing.expectEqualStrings("fedora", d.id);
    try std.testing.expectEqual(.rpm, d.family());
}


test "detect_distro normalisation: pika and ubuntu respins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const pika = try parse(a, threaded.io(),
        "ID=pika\nVERSION_ID=3\n");
    try std.testing.expectEqualStrings("pikaos", pika.id);
    const anduin = try parse(a, threaded.io(),
        "ID=anduinos\nID_LIKE=debian\nUBUNTU_CODENAME=noble\nVERSION_ID=2.0\n");
    try std.testing.expectEqualStrings("ubuntu", anduin.id);
    const mint = try parse(a, threaded.io(),
        "ID=linuxmint\nID_LIKE=ubuntu\nUBUNTU_CODENAME=noble\nVERSION_ID=22\n");
    try std.testing.expectEqualStrings("linuxmint", mint.id);
}

test "omarchy is handled as Arch family and flagged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const d = try parse(a, io,
        "PRETTY_NAME=\"Omarchy\"\nID=omarchy\nID_LIKE=arch\n");
    try std.testing.expect(d.omarchy);
    try std.testing.expectEqual(Family.pacman, d.family());

    const root = "/tmp/aol-omarchy-test";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/.local/share/omarchy");
    try std.testing.expect(detectOmarchy(io, root, &.{}));
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
}
