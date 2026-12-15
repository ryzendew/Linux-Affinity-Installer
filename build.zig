const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseFast });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.linkSystemLibrary("c", .{});
    mod.linkSystemLibrary("X11", .{});
    mod.linkSystemLibrary("wayland-client", .{});
    mod.linkSystemLibrary("xkbcommon", .{});
    // vector UI: cairo (CPU rasterizer), pango (text), librsvg (lucide icons)
    mod.linkSystemLibrary("cairo", .{});
    mod.linkSystemLibrary("pango-1.0", .{});
    mod.linkSystemLibrary("pangocairo-1.0", .{});
    mod.linkSystemLibrary("gobject-2.0", .{});
    mod.linkSystemLibrary("rsvg-2", .{});
    mod.linkSystemLibrary("X11", .{});
    mod.linkSystemLibrary("fontconfig", .{});
    mod.addIncludePath(b.path("vendor"));
    wireCImports(b, mod, target, optimize);

    const exe = b.addExecutable(.{ .name = "aol", .root_module = mod });
    b.installArtifact(exe);

    const run_args = b.option([]const u8, "run-args", "arguments passed to `zig build run`") orelse "";
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    var it = std.mem.tokenizeAny(u8, run_args, " ");
    while (it.next()) |a| run_cmd.addArg(a);
    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.linkSystemLibrary("c", .{});
    test_mod.linkSystemLibrary("X11", .{});
    test_mod.linkSystemLibrary("wayland-client", .{});
    test_mod.linkSystemLibrary("xkbcommon", .{});
    test_mod.linkSystemLibrary("cairo", .{});
    test_mod.linkSystemLibrary("pango-1.0", .{});
    test_mod.linkSystemLibrary("pangocairo-1.0", .{});
    test_mod.linkSystemLibrary("gobject-2.0", .{});
    test_mod.linkSystemLibrary("rsvg-2", .{});
    test_mod.linkSystemLibrary("fontconfig", .{});
    test_mod.addIncludePath(b.path("vendor"));
    wireCImports(b, test_mod, target, optimize);
    const tests = b.addTest(.{ .root_module = test_mod });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

// Zig 0.18: @cImport is gone — C headers become modules via translate-c.
fn wireCImports(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) void {
    inline for (.{ .{ "stbtt", "vendor/stb_decl.h" }, .{ "x11c", "vendor/x11glue.h" }, .{ "cairoc", "vendor/cairoglue.h" }, .{ "wlc", "vendor/wlglue.h" } }) |pair| {
        const tc = b.addTranslateC(.{
            .root_source_file = b.path(pair[1]),
            .target = target,
            .optimize = optimize,
        });
        tc.addIncludePath(b.path("vendor"));
        mod.addImport(pair[0], tc.createModule());
    }
    // stb's implementation uses C statics — compile it natively, not translated.
    mod.addCSourceFile(.{ .file = b.path("vendor/stb_impl.c"), .flags = &.{} });
    // the xdg-shell client protocol's C symbol definitions
    mod.addCSourceFile(.{ .file = b.path("vendor/xdg-shell-protocol.c"), .flags = &.{} });
}
