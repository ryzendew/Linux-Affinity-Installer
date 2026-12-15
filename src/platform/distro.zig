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

    pub fn family(self: *const Distro) Family {
        // Same families the installer dispatches on in _distro_install_commands().
        const id = self.id;
        const like = self.id_like;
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
