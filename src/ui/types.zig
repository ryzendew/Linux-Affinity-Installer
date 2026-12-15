//! Shared UI enums and navigation tables.

pub const Page = enum(u4) { setup, apps, installs, troubleshoot, activity, specs, log, host, settings };

/// Request from the header traffic lights to the window backend.
pub const WindowCmd = enum { none, minimize, toggle_maximize, close };

pub const PAGE_NAMES = [_][]const u8{ "Setup", "Apps", "Installs", "Troubleshoot", "Activity", "Specs", "Log", "Host", "Settings" };

// Every nav icon is drawn from the vendored Lucide SVG bank (svg_icons.zig);
// these are the material keys mapping to Lucide house/layout-grid/monitor-down/
// monitor-cog/activity/monitor/terminal/layers/settings.
pub const PAGE_ICONS = [_][]const u8{
    "home", "apps", "install_desktop", "display_settings",
    "monitoring", "computer", "terminal", "layers", "settings",
};

const distro_mod = @import("../platform/distro.zig");
const gpu_mod = @import("../platform/gpu.zig");
const health = @import("../health.zig");

pub const Scan = struct {
    distro: distro_mod.Distro = .{},
    gpus: []gpu_mod.Gpu = &.{},
    opencl: [][]const u8 = &.{},
    prefix_path: []const u8 = "",
    prefix_exists: bool = false,
    prefix_is_prefix: bool = false,
    kernel: []const u8 = "",
    mem_total_gb: f32 = 0,
    cpu_model: []const u8 = "",
    session: []const u8 = "", // XDG_SESSION_TYPE
    arch: []const u8 = "", // uname machine
    has_vulkan: bool = false, // /usr/share/vulkan/icd.d exists
    wine_ready: bool = false, // `wine --version` runs
    // auto-detected current install + Wine build in use
    install_label: []const u8 = "",
    affinity_version: []const u8 = "",
    wine_version: []const u8 = "",
    wine_build: []const u8 = "",
    has_affinity: bool = false,
    installed_apps: []const []const u8 = &.{},
    // detected Windows components and host integration for the current prefix
    components: health.Components = .{},
    system_deps: health.SystemDeps = .{},
};

pub const Install = struct { name: []const u8, desc: []const u8 };
