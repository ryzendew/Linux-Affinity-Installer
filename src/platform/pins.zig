//! Pinned download assets — single source of truth, transcribed from the
//! Python installer (app.md §2.2). A file that is not this one is refused.
//! These are the real pinned constants, comments and all.

const std = @import("std");

pub const Pin = struct {
    name: []const u8,
    sha256: [64]u8,
    note: []const u8,
};

fn hex(comptime s: []const u8) [64]u8 {
    comptime {
        if (s.len != 64) @compileError("pin hash must be 64 hex chars");
        var out: [64]u8 = undefined;
        @memcpy(&out, s[0..64]);
        return out;
    }
}

// The file-manager handler (AffinityHandler/affinity-on-linux.exe), by content:
// a piped install fetches it from a branch that may be older than this code.
pub const handler = Pin{ .name = "affinity-on-linux.exe", .sha256 = hex("5bd31facbe433a884afab9dd6861d5094726055f3c1706a4d001a800e30ed97a"), .note = "file-manager handler; Exec= target" };

// The patched Wine builds (Kron4ek Wine-Builds tarballs), pinned by content.
// The 11.16 release once shipped without eight fixes the local builds had and
// nothing noticed; a tarball that is not this one is refused, not installed.
pub const wine_11_18 = Pin{ .name = "wine-11.18", .sha256 = hex("c325bf804407abcf8070d02066b5be00680b0339e796a6583b4a1d2dae934853"), .note = "same patch set on 11.18" };
pub const wine_11_19 = Pin{ .name = "wine-11.19", .sha256 = hex("637a0ec5ed8f225dd96c30796f9227f6f5a68ccc8e394a549391be7a6e9a626e"), .note = "no longer offered, still installable" };
pub const wine_11_20 = Pin{ .name = "wine-11.20", .sha256 = hex("e582d4897781dcb5a4631c81c82b54205b294eb66f74eb17c07e39b3d3fd5675"), .note = "still installable, no longer offered" };
pub const wine_11_21 = Pin{ .name = "wine-11.21", .sha256 = hex("4f74e8676b4f40d4e4fc24e610187c2a6bb16a135b9cf538edf1b4f5de9523e3"), .note = "stable fallback build" };
pub const wine_12_0 = Pin{ .name = "wine-12.0", .sha256 = hex("45d79286226a9e8ef57b8247071e9070875dd028abd0190bfdd29e07a4b75cc2"), .note = "Wine 12.0-rc1 default build" };

// vkd3d-proton (Affinity's D3D12). The installer used to take the newest
// GitHub release; new installs got untested builds the day they came out.
pub const vkd3d_proton_3_1 = Pin{ .name = "vkd3d-proton-3.1", .sha256 = hex("b85ea8219b71093a3924913dd7aae6172333dc0c069983ed510816d67f02120b"), .note = "Affinity's D3D12 translation layer" };

// The plugin loader. Upstream's latest release (v0.3.0, April) predates Canva
// sign-in, the command-line open fix and the runtime Direct2D patches, all of
// which sit unreleased on its dev branch. This build is that dev branch plus
// fixes -- libplugins.dll kept loaded (random crashes), launch arguments quoted
// (paths with spaces), the color picker under Wine, the empty Leading dropdown in
// the text context toolbar (Affinity 3.3), the sub-tool panel's columns after
// a studio switch -- released on a fork until
// upstream publishes one. Each asset is pinned, like the Wine build.
// POC SOURCE -- repoint at an upstream release that carries these.
pub const apl_release_repo = "jfacemyer/AffinityPluginLoader";
pub const apl_release_tag = "wine-fixes-4";
pub const apl_plugin_loader = Pin{ .name = "affinitypluginloader-v0.3.0.zip", .sha256 = hex("5f254cda839a589ff8f17347c693bd4296e8e06079dc76a7d64f6a3b1ba1ca4a"), .note = "the pinned AffinityPluginLoader build (fork of the dev branch)" };
pub const apl_winefix = Pin{ .name = "winefix-v0.3.0.zip", .sha256 = hex("40297d01f5b15f39dea9872563293989058285a8ac9aa6eca2e0f2a65f960d02"), .note = "WineFix:runtime Direct2D patches" };

// Inline-pinned runtime pieces the Python keeps as string constants: the
// .NET 4.8 offline installer and the two WinRT facade DLLs extracted from it.
pub const dotnet48_installer = Pin{ .name = "ndp48-x86-x64-allos-enu.exe", .sha256 = hex("95889d6de3f2070c07790ad6cf2000d33d9a1bdfc6a381725ab82ab1c314fd53"), .note = ".NET Framework 4.8 offline installer" };
pub const winrt_windowsruntime = Pin{ .name = "System.Runtime.WindowsRuntime.dll", .sha256 = hex("1e1e6b4ac4e758fe1066e315f7928c393e1216dbe55c318803dd107123e1a8e3"), .note = "WinRT facade (extracted from dotnet48 cab)" };
pub const winrt_xaml = Pin{ .name = "System.Runtime.WindowsRuntime.UI.Xaml.dll", .sha256 = hex("8e035a8667213e5a87b69757251a00c7c5f72c5b1b8f7578ec20688629b189e1"), .note = "WinRT XAML facade" };

pub const all = [_]*const Pin{ &handler, &wine_11_18, &wine_11_19, &wine_11_20, &wine_11_21, &wine_12_0, &vkd3d_proton_3_1, &apl_plugin_loader, &apl_winefix, &dotnet48_installer, &winrt_windowsruntime, &winrt_xaml };

pub fn byName(name: []const u8) ?*const Pin {
    for (&all) |p| if (std.mem.eql(u8, p.name, name)) return p;
    return null;
}

/// Compute sha256 of a file and compare against a pin. Refuses on mismatch.
/// SHA-256 of a file as a raw 32-byte digest (for ad-hoc pins the Python
/// keeps as string constants: the dotnet48 offline installer, the WinRT
/// facade dlls).
pub fn sha256File(path: []const u8, alloc: std.mem.Allocator, io: std.Io) ![32]u8 {
    _ = alloc;
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return error.FileNotFound;
    defer file.close(io);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 align(4) = undefined;
    var end: u64 = 0;
    while (true) {
        const n = try file.readPositional(io, &.{&buf}, end);
        if (n == 0) break;
        hasher.update(buf[0..n]);
        end += n;
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

pub fn verifyFile(pin: *const Pin, path: []const u8, alloc: std.mem.Allocator, io: std.Io) !Outcome {
    const digest = sha256File(path, alloc, io) catch return .file_not_found;
    var got: [64]u8 = undefined;
    _ = std.fmt.bufPrint(&got, "{x}", .{&digest}) catch unreachable;
    if (std.mem.eql(u8, &got, &pin.sha256)) return .match;
    return .mismatch;
}

pub const Outcome = enum { match, mismatch, file_not_found };
