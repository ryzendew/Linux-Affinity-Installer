//! GPU + OpenCL detection — real data from /sys/class/drm and /etc/OpenCL/vendors.
//! Port of the installer's detect_gpus() / opencl_drivers() (app.md §2.8).

const std = @import("std");

pub const Gpu = struct {
    drm_node: []const u8, // e.g. "card0"
    vendor_id: []const u8, // raw sysfs string, e.g. "0x1002"
    vendor: Vendor,
    driver: []const u8, // bound kernel driver, e.g. "amdgpu"
};

pub const Vendor = enum { amd, nvidia, intel, other, unknown };

pub fn vendorFromId(id: []const u8) Vendor {
    if (std.mem.eql(u8, id, "0x1002")) return .amd;
    if (std.mem.eql(u8, id, "0x10de")) return .nvidia;
    if (std.mem.eql(u8, id, "0x8086")) return .intel;
    if (std.mem.startsWith(u8, id, "0x")) return .other;
    return .unknown;
}

pub fn vendorName(v: Vendor) []const u8 {
    return switch (v) {
        .amd => "AMD",
        .nvidia => "NVIDIA",
        .intel => "Intel",
        .other => "Other",
        .unknown => "Unknown",
    };
}

/// Scan /sys/class/drm for card* devices (skips cardN-outputs etc.).
pub fn scan(alloc: std.mem.Allocator, io: std.Io) ![]Gpu {
    var list: std.ArrayList(Gpu) = .empty;
    var dir = std.Io.Dir.openDirAbsolute(io, "/sys/class/drm", .{ .iterate = true }) catch
        return list.toOwnedSlice(alloc);
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "card")) continue;
        if (std.mem.indexOfScalar(u8, entry.name, '-') != null) continue; // card0-VGA-1
        var dev = dir.openDir(io, entry.name, .{}) catch continue;
        defer dev.close(io);
        const vendor = readTrim(alloc, io, &dev, "device/vendor") catch "";
        const driver = driverOf(alloc, io, &dev) catch "";
        try list.append(alloc, .{
            .drm_node = try alloc.dupe(u8, entry.name),
            .vendor_id = vendor,
            .vendor = vendorFromId(vendor),
            .driver = driver,
        });
    }
    const out = try list.toOwnedSlice(alloc);
    // lowest card index first
    std.mem.sort(Gpu, out, {}, struct {
        fn lt(_: void, a: Gpu, b: Gpu) bool {
            return std.mem.lessThan(u8, a.drm_node, b.drm_node);
        }
    }.lt);
    return out;
}

fn driverOf(alloc: std.mem.Allocator, io: std.Io, dev: *std.Io.Dir) ![]const u8 {
    var buf: [4096]u8 = undefined;
    const n = dev.readLink(io, "device/driver", &buf) catch return "";
    const base = std.fs.path.basename(buf[0..n]);
    return alloc.dupe(u8, base);
}

fn readTrim(alloc: std.mem.Allocator, io: std.Io, dir: *std.Io.Dir, path: []const u8) ![]const u8 {
    const text = try dir.readFileAlloc(io, path, alloc, .limited(256));
    return std.mem.trim(u8, text, " \t\r\n");
}

/// /etc/OpenCL/vendors — the installer's opencl_drivers(): sorted .icd
/// files whose library exists (an absolute path that is there, or a bare name
/// left to the linker), returned by stem (e.g. "nvidia" for nvidia.icd).
pub fn openclVendorsIn(alloc: std.mem.Allocator, io: std.Io, vendors_dir: []const u8) ![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var dir = std.Io.Dir.openDirAbsolute(io, vendors_dir, .{ .iterate = true }) catch
        return list.toOwnedSlice(alloc);
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".icd")) continue;
        const text = dir.readFileAlloc(io, entry.name, alloc, .limited(4096)) catch continue;
        const lib = std.mem.trim(u8, text, " \t\r\n");
        if (lib.len == 0) continue;
        if (lib[0] == '/') {
            std.Io.Dir.cwd().access(io, lib, .{}) catch continue;
        }
        const stem = entry.name[0 .. entry.name.len - 4];
        try list.append(alloc, try alloc.dupe(u8, stem));
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return list.toOwnedSlice(alloc);
}

pub fn openclVendors(alloc: std.mem.Allocator, io: std.Io) ![][]const u8 {
    return openclVendorsIn(alloc, io, "/etc/OpenCL/vendors");
}

pub const OpenclPackage = struct { intel: ?[]const u8 = null, amd: ?[]const u8 = null, nvidia: ?[]const u8 = null };

fn openclPackages(family: ?[]const u8) OpenclPackage {
    const f = family orelse return .{};
    if (std.mem.eql(u8, f, "arch")) return .{
        .intel = "intel-compute-runtime",
        .amd = "rocm-opencl-runtime (or opencl-mesa)",
        .nvidia = "opencl-nvidia",
    };
    if (std.mem.eql(u8, f, "debian")) return .{
        .intel = "intel-opencl-icd",
        .amd = "mesa-opencl-icd (or ROCm's OpenCL)",
        .nvidia = "the nvidia-opencl-icd package matching your NVIDIA driver",
    };
    if (std.mem.eql(u8, f, "fedora")) return .{
        .intel = "intel-compute-runtime",
        .amd = "mesa-libOpenCL (or rocm-opencl)",
        .nvidia = "xorg-x11-drv-nvidia-cuda (RPM Fusion)",
    };
    if (std.mem.eql(u8, f, "suse")) return .{
        .intel = "intel-opencl",
        .amd = "Mesa-libOpenCL",
        .nvidia = "nvidia-compute-G06",
    };
    return .{};
}

fn openclFamily(d: *const @import("distro.zig").Distro) ?[]const u8 {
    const id = d.id;
    if (std.mem.eql(u8, id, "arch") or std.mem.eql(u8, id, "artix") or std.mem.eql(u8, id, "cachyos") or
        std.mem.eql(u8, id, "endeavouros") or std.mem.eql(u8, id, "xerolinux") or std.mem.eql(u8, id, "omarchy") or
        std.mem.eql(u8, id, "manjaro") or std.mem.eql(u8, id, "garuda")) return "arch";
    if (std.mem.eql(u8, id, "fedora") or std.mem.eql(u8, id, "nobara") or std.mem.indexOf(u8, id, "fedora") != null) return "fedora";
    if (std.mem.indexOf(u8, id, "opensuse") != null or std.mem.indexOf(u8, id, "suse") != null) return "suse";
    if (std.mem.eql(u8, id, "ubuntu") or std.mem.eql(u8, id, "linuxmint") or std.mem.eql(u8, id, "zorin") or
        std.mem.eql(u8, id, "pop") or std.mem.eql(u8, id, "pikaos") or std.mem.eql(u8, id, "debian")) return "debian";
    if (std.mem.indexOf(u8, d.id_like, "ubuntu") != null or std.mem.indexOf(u8, d.id_like, "debian") != null) return "debian";
    return null;
}

/// GPU vendors present ("intel", "amd", "nvidia") in card order, unique.
pub fn gpuVendors(alloc: std.mem.Allocator, io: std.Io) ![][]const u8 {
    const gpus = try scan(alloc, io);
    var list: std.ArrayList([]const u8) = .empty;
    for (gpus) |g| {
        const name: ?[]const u8 = switch (g.vendor) {
            .amd => "amd",
            .nvidia => "nvidia",
            .intel => "intel",
            else => null,
        };
        const n = name orelse continue;
        var exists = false;
        for (list.items) |x| if (std.mem.eql(u8, x, n)) {
            exists = true;
            break;
        };
        if (!exists) try list.append(alloc, n);
    }
    return list.toOwnedSlice(alloc);
}

/// `opencl_advice`: null when an OpenCL driver is installed (or no GPU is
/// recognised); otherwise the Python sentence naming the package for this
/// GPU and distro family.
pub fn openclAdvice(alloc: std.mem.Allocator, io: std.Io, d: *const @import("distro.zig").Distro) !?[]const u8 {
    const drivers = try openclVendors(alloc, io);
    if (drivers.len > 0) return null;
    const vendors = try gpuVendors(alloc, io);
    if (vendors.len == 0) return null;
    const packages = openclPackages(openclFamily(d));
    var named: std.ArrayList(u8) = .empty;
    for (vendors) |v| {
        const pkg: ?[]const u8 = if (std.mem.eql(u8, v, "amd"))
            packages.amd
        else if (std.mem.eql(u8, v, "intel"))
            packages.intel
        else if (std.mem.eql(u8, v, "nvidia"))
            packages.nvidia
        else
            null;
        const p = pkg orelse continue;
        if (named.items.len > 0) try named.appendSlice(alloc, "; ");
        const label: []const u8 = if (std.mem.eql(u8, v, "amd"))
            "AMD"
        else if (std.mem.eql(u8, v, "intel"))
            "Intel"
        else
            "Nvidia";
        const part = try std.fmt.allocPrint(alloc, "{s}: {s}", .{ label, p });
        try named.appendSlice(alloc, part);
    }
    var what: []const u8 = named.items;
    if (what.len == 0) {
        var generic: std.ArrayList(u8) = .empty;
        try generic.appendSlice(alloc, "your distribution's OpenCL driver for ");
        for (vendors, 0..) |v, i| {
            if (i > 0) try generic.appendSlice(alloc, ", ");
            try generic.appendSlice(alloc, v);
        }
        what = generic.items;
    }
    return try std.fmt.allocPrint(alloc,
        "No OpenCL driver is installed, so Affinity will run without OpenCL (slower filters and effects). To enable it, install — {s}. Then `clinfo -l` should list your GPU.",
        .{what});
}
