//! Page bodies, one function per navigation page.
//! Kept as free functions over `*App` (via anytype to avoid an import cycle).

const std = @import("std");
const cairo = @import("cairoc");
const theme = @import("theme.zig");
const types = @import("types.zig");
const applog = @import("../core/applog.zig");
const components = @import("components.zig");
const gpu_mod = @import("../platform/gpu.zig");
const manager_ctx = @import("../manager/ctx.zig");
const manager_hoststate = @import("../manager/hoststate.zig");
const manager_prefixlog = @import("../manager/prefixlog.zig");
const helpers = @import("../desktop_shell/shared/cairo_helpers.zig");

const F_REG = theme.F_REG;
const F_REG12 = theme.F_REG12;
const F_REG11 = theme.F_REG11;
const F_BOLD13 = theme.F_BOLD13;
const F_BOLD22 = theme.F_BOLD22;
const F_BOLD18 = theme.F_BOLD18;
const Col = theme.Col;
const pal = theme.pal;
const RowSpec = @import("forms.zig").RowSpec;
const ColCard = @import("forms.zig").ColCard;

fn joinNames(buf: []u8, names: []const []const u8) []const u8 {
    var len: usize = 0;
    for (names, 0..) |n, i| {
        if (i > 0 and len + 2 <= buf.len) {
            buf[len] = ',';
            buf[len + 1] = ' ';
            len += 2;
        }
        if (len >= buf.len) break;
        const take = @min(n.len, buf.len - len);
        @memcpy(buf[len..][0..take], n[0..take]);
        len += take;
    }
    return buf[0..len];
}

fn rendererLabel(raw: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(raw, "vulkan")) return "Vulkan";
    if (std.ascii.eqlIgnoreCase(raw, "gl") or std.ascii.eqlIgnoreCase(raw, "opengl")) return "OpenGL";
    if (std.ascii.eqlIgnoreCase(raw, "gdi")) return "GDI";
    return raw;
}

pub fn pageSetup(app: anytype, cr: ?*cairo.cairo_t, x: f64, y0: f64, w: f64) f64 {
        var y = y0;
        const s = &app.info;
        const comp = &s.components;
        const prefix_ok = s.prefix_exists and s.prefix_is_prefix;
        const title: []const u8 = if (s.has_affinity)
            "Affinity is ready to use"
        else if (s.prefix_exists and s.wine_version.len > 0)
            "Wine is set up — Affinity is not installed"
        else if (s.prefix_exists)
            "Prefix found — Wine is not set up"
        else
            "Not set up yet";
        var sub_buf: [240]u8 = undefined;
        var wine_badge_buf: [64]u8 = undefined;
        const wine_badge: []const u8 = if (s.wine_version.len > 0)
            std.fmt.bufPrint(&wine_badge_buf, "Wine {s}", .{s.wine_version}) catch "Wine detected"
        else
            "Not detected";
        const inst_name = if (s.install_label.len > 0) s.install_label else "Current install";
        const sub: []const u8 = if (!s.prefix_exists)
            std.fmt.bufPrint(&sub_buf, "No Wine prefix at {s} · checked just now", .{if (s.prefix_path.len > 0) s.prefix_path else "~/.AffinityLinux"}) catch "checked just now"
        else if (s.has_affinity and s.affinity_version.len > 0 and s.wine_version.len > 0)
            std.fmt.bufPrint(&sub_buf, "{s} · Affinity {s} · Wine {s}", .{ inst_name, s.affinity_version, s.wine_version }) catch inst_name
        else if (s.has_affinity and s.wine_version.len > 0)
            std.fmt.bufPrint(&sub_buf, "{s} · Affinity installed · Wine {s}", .{ inst_name, s.wine_version }) catch inst_name
        else if (s.has_affinity)
            std.fmt.bufPrint(&sub_buf, "{s} · Affinity installed · no Wine build detected", .{inst_name}) catch inst_name
        else if (s.wine_version.len > 0)
            std.fmt.bufPrint(&sub_buf, "{s} · Wine {s} · Affinity not installed", .{ inst_name, s.wine_version }) catch inst_name
        else
            std.fmt.bufPrint(&sub_buf, "{s} · no Wine build detected", .{inst_name}) catch inst_name;
        y = components.hero(app, cr, x, y, w, "Status", title, sub, &.{ "Check Again", "Open Affinity" });
        var apps_buf: [160]u8 = undefined;
        var apps_len: usize = 0;
        for (s.installed_apps, 0..) |inst_app, i| {
            if (i > 0 and apps_len + 2 < apps_buf.len) {
                apps_buf[apps_len] = ',';
                apps_buf[apps_len + 1] = ' ';
                apps_len += 2;
            }
            const n = @min(inst_app.len, apps_buf.len - apps_len);
            @memcpy(apps_buf[apps_len..][0..n], inst_app[0..n]);
            apps_len += n;
        }
        var apps_badge_buf: [96]u8 = undefined;
        const apps_badge: []const u8 = if (s.installed_apps.len == 0)
            "None detected"
        else if (s.installed_apps.len == 1)
            s.installed_apps[0]
        else
            std.fmt.bufPrint(&apps_badge_buf, "{s} +{d}", .{ s.installed_apps[0], s.installed_apps.len - 1 }) catch "Installed";
        const wine_desc: []const u8 = if (s.wine_build.len > 0)
            "Auto-detected for this install"
        else
            "Not detected in this install";

        var gpu_desc_buf: [192]u8 = undefined;
        const gpu_desc: []const u8 = if (comp.vkd3d and comp.dxvk)
            if (comp.vkd3d_version.len > 0)
                std.fmt.bufPrint(&gpu_desc_buf, "vkd3d-proton {s} · DXVK installed", .{comp.vkd3d_version}) catch "vkd3d-proton and DXVK installed"
            else
                "vkd3d-proton and DXVK installed"
        else if (comp.vkd3d)
            if (comp.vkd3d_version.len > 0)
                std.fmt.bufPrint(&gpu_desc_buf, "vkd3d-proton {s} installed", .{comp.vkd3d_version}) catch "vkd3d-proton installed"
            else
                "vkd3d-proton installed"
        else if (comp.dxvk)
            "DXVK installed · vkd3d-proton missing"
        else
            "vkd3d-proton or DXVK, with OpenCL";
        const gpu_badge: []const u8 = if (!prefix_ok)
            "Not set up"
        else if (comp.vkd3d or comp.dxvk)
            "Installed"
        else
            "Not installed";
        const app_menu_desc: []const u8 = if (!prefix_ok)
            "Menu entry appears after setup"
        else if (comp.desktop_entry)
            "Menu entry for this install found"
        else
            "No menu entry for this install";
        const app_menu_badge: []const u8 = if (comp.desktop_entry) "On" else "Off";
        const opening_desc: []const u8 = if (comp.affinity_handler)
            "Document handler installed"
        else if (!prefix_ok)
            "Available after setup"
        else
            "Double-click Affinity documents";
        const opening_badge: []const u8 = if (comp.affinity_handler) "Ready" else "Not set";
        const signin_ok = comp.url_handler and comp.url_handler_default;
        const signin_desc: []const u8 = if (signin_ok)
            "affinity:// handler is registered"
        else if (!prefix_ok)
            "Registered after setup"
        else
            "affinity:// handler not registered";
        const signin_badge: []const u8 = if (signin_ok) "On" else "Off";
        y = components.cols(app, cr, x, y, w, &[_]ColCard{
            .{ .header = "Graphics", .rows = &[_]RowSpec{
                .{ .title = "Graphics engine", .desc = "Windows 11 is set with your choice", .seg = app.seg_graphics },
                .{ .title = "GPU rendering", .desc = gpu_desc, .badge = gpu_badge, .badge_tone = if (comp.vkd3d or comp.dxvk) .ok else if (prefix_ok) .bad else .neutral, .actions = &.{"Set Up"} },
                .{ .title = "Graphics card", .desc = "For computers with more than one", .actions = &.{"Choose"} },
                .{ .title = "Display size", .desc = "DPI scaling", .actions = &.{"Adjust"} },
            } },
        }, &[_]ColCard{
            .{ .header = "Your computer", .rows = &[_]RowSpec{
                .{ .title = "Wine version", .desc = wine_desc, .badge = wine_badge },
                .{ .title = "Installed apps", .desc = "Auto-detected for this install", .badge = apps_badge },
                .{ .title = "App menu", .desc = app_menu_desc, .badge = app_menu_badge, .badge_tone = if (comp.desktop_entry) .ok else if (prefix_ok) .bad else .neutral },
                .{ .title = "Opening files", .desc = opening_desc, .badge = opening_badge, .badge_tone = if (comp.affinity_handler) .ok else .neutral, .actions = &.{"Repair"} },
                .{ .title = "Sign-in links", .desc = signin_desc, .badge = signin_badge, .badge_tone = if (signin_ok) .ok else if (prefix_ok) .bad else .neutral },
            } },
        });
        return y;
    }

pub fn pageApps(app: anytype, cr: ?*cairo.cairo_t, x: f64, y0: f64, w: f64) f64 {
        var y = y0;
        y = components.hero(app, cr, x, y, w, "Recommended", "Affinity v3", "All-in-one app", &.{"Install"});
        y = components.cols(app, cr, x, y, w, &[_]ColCard{
            .{ .header = "Individual apps", .rows = &[_]RowSpec{
                .{ .title = "Affinity Photo", .desc = "Image editing", .actions = &.{"Install"} },
                .{ .title = "Affinity Designer", .desc = "Vector graphics", .actions = &.{"Install"} },
                .{ .title = "Affinity Publisher", .desc = "Page layout", .actions = &.{"Install"} },
            } },
            .{ .header = "Installed", .rows = &[_]RowSpec{
                .{ .title = "Installed apps", .desc = "Choose which to update", .actions = &.{"Update"} },
            } },
        }, &[_]ColCard{
            .{ .header = "Installers", .rows = &[_]RowSpec{
                .{ .title = "Official installer", .desc = "Download only", .actions = &.{"Download"} },
                .{ .title = "Other Windows app", .desc = "Install from a .exe file", .actions = &.{"Choose File"} },
            } },
            .{ .header = "Alternative launch", .rows = &[_]RowSpec{
                .{ .title = "Ubuntu snapshot runtime", .desc = "Ubuntu, KDE Wayland and NVIDIA", .actions = &.{"Snapshot Launch"} },
            } },
        });
        return y;
    }

pub fn pageInstalls(app: anytype, cr: ?*cairo.cairo_t, x: f64, y0: f64, w: f64) f64 {
        var y = y0;
        y = components.ih(app, cr, x, y, w, "Your installs", &.{ "Find Installs", "Refresh" });
        y = components.ipick(app, cr, x, y, w);
        y = components.shStrip(app, cr, x, y, w, &.{ "Commands", "Launch" });
        y = components.cols(app, cr, x, y, w, &[_]ColCard{
            .{ .header = "Setup", .rows = &[_]RowSpec{
                .{ .title = "Configure", .desc = "Resume or change this install", .actions = &.{"Configure"} },
                .{ .title = "Default", .desc = "Used by menu, documents and sign-in", .actions = &.{"Make Default"} },
                .{ .title = "Menu entry", .desc = "Its own app menu item", .actions = &.{ "Add to Menu", "Remove from Menu" } },
            } },
            .{ .header = "Manage", .rows = &[_]RowSpec{
                .{ .title = "Clone", .desc = "A second copy to experiment with", .actions = &.{"Clone"} },
                .{ .title = "Name and location", .desc = "", .actions = &.{"Rename / Move"} },
                .{ .title = "Copy settings", .desc = "Preferences, shortcuts and drives", .actions = &.{"Copy Settings"} },
                .{ .title = "Protection", .desc = "Prevent deletion", .toggle = app.toggles[7], .toggle_slot = 7 },
            } },
        }, &[_]ColCard{
            .{ .header = "Backups", .rows = &[_]RowSpec{
                .{ .title = "Full backup", .desc = "Everything in this install", .actions = &.{ "Back Up", "Manage Backups" } },
                .{ .title = "Restore points", .desc = "Settings only", .actions = &.{"Snapshots"} },
            } },
            .{ .header = "Remove", .danger = true, .rows = &[_]RowSpec{
                .{ .title = "Clean up", .desc = "Reclaim disk space", .actions = &.{"Clean"} },
                .{ .title = "Stop managing", .desc = "Files are left alone", .actions = &.{"Forget"} },
                .{ .title = "Uninstall Affinity", .desc = "Removes the app, menu entries and prefix", .actions = &.{"Uninstall"} },
            } },
        });
        return y;
    }

pub fn pageTroubleshoot(app: anytype, cr: ?*cairo.cairo_t, x: f64, y0: f64, w: f64) f64 {
        var y = y0;
        const s = &app.info;
        const comp = &s.components;
        const deps = &s.system_deps;
        const prefix_ok = s.prefix_exists and s.prefix_is_prefix;
        var wine_desc_buf: [96]u8 = undefined;
        const wine_desc: []const u8 = if (s.wine_version.len > 0)
            std.fmt.bufPrint(&wine_desc_buf, "Using Wine {s}", .{s.wine_version}) catch "Keeps apps and settings"
        else
            "Wine not detected";

        const fonts_badge: []const u8 = if (!prefix_ok) "Not set up" else if (comp.fontsReady()) "Ready" else if (comp.fontCount() > 0) "Partial" else "Missing";
        const fonts_desc: []const u8 = if (!prefix_ok)
            "Set up the Wine prefix first"
        else if (comp.corefonts and comp.tahoma)
            "Core fonts and Tahoma installed"
        else if (comp.corefonts)
            "Core fonts installed · Tahoma missing"
        else if (comp.tahoma)
            "Tahoma installed · Core fonts missing"
        else
            "Core fonts and Tahoma missing";

        var canva_desc_buf: [240]u8 = undefined;
        var canva_miss_buf: [160]u8 = undefined;
        var canva_missing: [3][]const u8 = undefined;
        var canva_missing_n: usize = 0;
        if (!comp.winmetadata) {
            canva_missing[canva_missing_n] = "WinMetadata";
            canva_missing_n += 1;
        }
        if (!comp.winrt_facades) {
            canva_missing[canva_missing_n] = "WinRT facades";
            canva_missing_n += 1;
        }
        if (!(comp.url_handler and comp.url_handler_default)) {
            canva_missing[canva_missing_n] = "affinity:// handler";
            canva_missing_n += 1;
        }
        const canva_ok = prefix_ok and canva_missing_n == 0;
        const canva_desc: []const u8 = if (!prefix_ok)
            "Sign-in does not finish"
        else if (canva_ok)
            "WinMetadata, facades and handler ready"
        else
            std.fmt.bufPrint(&canva_desc_buf, "Missing: {s}", .{joinNames(&canva_miss_buf, canva_missing[0..canva_missing_n])}) catch "Sign-in needs repair";
        const canva_badge: []const u8 = if (canva_ok) "Ready" else if (prefix_ok) "Needs fix" else "Not set up";

        const wm_badge: []const u8 = if (!prefix_ok) "Not set up" else if (comp.winmetadata) "Installed" else "Missing";
        const wm_desc: []const u8 = if (!prefix_ok) "Set up the Wine prefix first" else if (comp.winmetadata) "WinMetadata files installed" else "WinMetadata files missing";
        const wv_badge: []const u8 = if (!prefix_ok) "Not set up" else if (comp.webview2) "Installed" else "Missing";
        const wv_desc: []const u8 = if (!prefix_ok) "Set up the Wine prefix first" else if (comp.webview2) "WebView2 runtime installed" else "WebView2 runtime not installed";
        const loader_ok = comp.plugin_loader and comp.winefix;
        const loader_desc: []const u8 = if (loader_ok)
            "Plugin loader and WineFix installed"
        else if (comp.plugin_loader)
            "Plugin loader installed · WineFix missing"
        else
            "Plugin loader and WineFix not installed";
        const loader_badge: []const u8 = if (!prefix_ok) "Not set up" else if (loader_ok) "Installed" else if (comp.plugin_loader or comp.winefix) "Partial" else "Missing";

        var dep_desc_buf: [256]u8 = undefined;
        var dep_missing_buf: [180]u8 = undefined;
        var dep_opt_buf: [120]u8 = undefined;
        const deps_ok = deps.requiredPresent();
        const dep_desc: []const u8 = if (!deps_ok)
            std.fmt.bufPrint(&dep_desc_buf, "Missing: {s}", .{joinNames(&dep_missing_buf, deps.missing_required)}) catch "Required tools missing"
        else if (deps.missing_optional.len > 0)
            std.fmt.bufPrint(&dep_desc_buf, "All required found · optional: {s}", .{joinNames(&dep_opt_buf, deps.missing_optional)}) catch "All required tools found"
        else
            "All system tools found";
        var dep_badge_buf: [48]u8 = undefined;
        const dep_badge: []const u8 = if (deps_ok) "Installed" else std.fmt.bufPrint(&dep_badge_buf, "Missing {d}", .{deps.missingRequiredCount()}) catch "Missing";

        const wc_count = comp.winetricksCount();
        var wc_desc_buf: [256]u8 = undefined;
        var wc_missing_buf: [160]u8 = undefined;
        var wc_missing: [6][]const u8 = undefined;
        var wc_missing_n: usize = 0;
        if (!comp.dotnet48) {
            wc_missing[wc_missing_n] = ".NET 4.8";
            wc_missing_n += 1;
        }
        if (!comp.corefonts) {
            wc_missing[wc_missing_n] = "Core fonts";
            wc_missing_n += 1;
        }
        if (!comp.vcrun2022) {
            wc_missing[wc_missing_n] = "VC++ 2022";
            wc_missing_n += 1;
        }
        if (!comp.msxml3) {
            wc_missing[wc_missing_n] = "MSXML 3";
            wc_missing_n += 1;
        }
        if (!comp.msxml6) {
            wc_missing[wc_missing_n] = "MSXML 6";
            wc_missing_n += 1;
        }
        if (!comp.tahoma) {
            wc_missing[wc_missing_n] = "Tahoma";
            wc_missing_n += 1;
        }
        const wc_desc: []const u8 = if (!prefix_ok)
            ".NET, fonts and runtimes"
        else if (wc_count == 6)
            "All Windows components installed"
        else
            std.fmt.bufPrint(&wc_desc_buf, "Missing: {s}", .{joinNames(&wc_missing_buf, wc_missing[0..wc_missing_n])}) catch ".NET and fonts";
        var wc_badge_buf: [48]u8 = undefined;
        const wc_badge: []const u8 = if (!prefix_ok)
            "Not set up"
        else if (wc_count == 6)
            "Installed"
        else
            std.fmt.bufPrint(&wc_badge_buf, "{d}/6", .{wc_count}) catch "Partial";

        var renderer_desc_buf: [160]u8 = undefined;
        const renderer_desc: []const u8 = if (!prefix_ok)
            "Windows 11 with Vulkan or OpenGL"
        else if (comp.renderer_configured)
            std.fmt.bufPrint(&renderer_desc_buf, "Windows 11 · {s} renderer", .{rendererLabel(comp.renderer)}) catch "Windows 11 renderer configured"
        else
            "Windows 11 · renderer not set";

        var backend_desc_buf: [224]u8 = undefined;
        const backend_desc: []const u8 = if (!prefix_ok)
            "Switch between VKD3D and DXVK"
        else if (comp.vkd3d and comp.dxvk)
            if (comp.vkd3d_version.len > 0)
                std.fmt.bufPrint(&backend_desc_buf, "vkd3d-proton {s} · DXVK installed", .{comp.vkd3d_version}) catch "vkd3d-proton and DXVK installed"
            else
                "vkd3d-proton and DXVK installed"
        else if (comp.vkd3d)
            if (comp.vkd3d_version.len > 0)
                std.fmt.bufPrint(&backend_desc_buf, "vkd3d-proton {s} installed", .{comp.vkd3d_version}) catch "vkd3d-proton installed"
            else
                "vkd3d-proton installed"
        else if (comp.dxvk)
            "DXVK installed · vkd3d-proton missing"
        else
            "No GPU runtime installed";

        y = components.cols(app, cr, x, y, w, &[_]ColCard{
            .{ .header = "Common fixes", .rows = &[_]RowSpec{
                .{ .title = "Fonts", .desc = fonts_desc, .badge = fonts_badge, .badge_tone = if (!prefix_ok) .neutral else if (comp.fontsReady()) .ok else if (comp.fontCount() > 0) .warn else .bad, .actions = &.{"Check Fonts"} },
                .{ .title = "Canva sign-in", .desc = canva_desc, .badge = canva_badge, .badge_tone = if (canva_ok) .ok else if (prefix_ok) .bad else .neutral, .actions = &.{ "Fix", "Paste Link" } },
                .{ .title = "Saving preferences", .desc = "Settings are forgotten", .actions = &.{"Fix Settings"} },
                .{ .title = "Windows metadata", .desc = wm_desc, .badge = wm_badge, .badge_tone = if (!prefix_ok) .neutral else if (comp.winmetadata) .ok else .bad, .actions = &.{"Reinstall"} },
            } },
            .{ .header = "Patches", .rows = &[_]RowSpec{
                .{ .title = "Help system", .desc = wv_desc, .badge = wv_badge, .badge_tone = if (!prefix_ok) .neutral else if (comp.webview2) .ok else .bad, .actions = &.{"Install WebView2"} },
                .{ .title = "Colored icons", .desc = "Bring back v2 colors", .actions = &.{"Apply"} },
                .{ .title = "Plugin loader and WineFix", .desc = loader_desc, .badge = loader_badge, .badge_tone = if (!prefix_ok) .neutral else if (loader_ok) .ok else if (comp.plugin_loader or comp.winefix) .warn else .bad, .actions = &.{"Install Loader"} },
            } },
        }, &[_]ColCard{
            .{ .header = "Setup steps", .rows = &[_]RowSpec{
                .{ .title = "Wine", .desc = wine_desc, .badge = if (s.wine_version.len > 0) "Ready" else "Missing", .badge_tone = if (s.wine_version.len > 0) .ok else if (prefix_ok) .bad else .neutral, .actions = &.{"Set Up Wine"} },
                .{ .title = "System packages", .desc = dep_desc, .badge = dep_badge, .badge_tone = if (deps_ok) .ok else .bad, .actions = &.{"Install Packages"} },
                .{ .title = "Windows components", .desc = wc_desc, .badge = wc_badge, .badge_tone = if (!prefix_ok) .neutral else if (wc_count == 6) .ok else .warn, .actions = &.{"Install Components"} },
            } },
            .{ .header = "Wine tools", .rows = &[_]RowSpec{
                .{ .title = "Wine version", .desc = wine_desc, .actions = &.{ "Switch", "Update" } },
                .{ .title = "Windows version and renderer", .desc = renderer_desc, .actions = &.{"Set Windows 11 + Renderer"} },
                .{ .title = "Rendering backend", .desc = backend_desc, .actions = &.{ "Switch to VKD3D", "Switch to DXVK" } },
                .{ .title = "Wine configuration", .desc = "Windows version and libraries", .actions = &.{"Open"} },
                .{ .title = "Winetricks", .desc = "Extra components", .actions = &.{"Open Winetricks"} },
            } },
            .{ .header = "Remove", .danger = true, .rows = &[_]RowSpec{
                .{ .title = "Uninstall Affinity", .desc = "Removes the installation", .actions = &.{"Uninstall"} },
            } },
        });
        return y;
    }

pub fn pageActivity(app: anytype, cr: ?*cairo.cairo_t, x: f64, y0: f64, w: f64) f64 {
        var y = y0;
        const sel_name = if (app.selectedPrefixName().len > 0) app.selectedPrefixName() else "Current install";
        var hero_sub_buf: [240]u8 = undefined;
        var op_desc_buf: [240]u8 = undefined;
        var current_desc_buf: [240]u8 = undefined;
        var proc_title_buf: [120]u8 = undefined;
        const proc_title = std.fmt.bufPrint(&proc_title_buf, "Processes in {s}", .{sel_name}) catch "Processes";
        const lock_op = app.op_lock.current();
        var hero_label: []const u8 = "Idle";
        var hero_title: []const u8 = "Nothing is running";
        var hero_sub: []const u8 = "Only one operation runs at a time";
        var hero_actions: []const []const u8 = &.{};
        if (app.run_active) {
            hero_label = "Running now";
            hero_title = app.runName();
            hero_sub = std.fmt.bufPrint(&hero_sub_buf, "{s} · {d}% · {d} s · {s}", .{
                sel_name,
                @as(u32, @intFromFloat(app.run_progress)),
                @as(u32, @intFromFloat(app.run_elapsed)),
                app.run_step_label[0..app.run_step_label_len],
            }) catch sel_name;
            hero_actions = &.{"Cancel Task"};
        } else if (lock_op) |op| {
            hero_label = "Operation held";
            hero_title = op.label;
            if (op.describe(app.alloc)) |d| {
                const n = @min(d.len, op_desc_buf.len);
                @memcpy(op_desc_buf[0..n], d[0..n]);
                hero_sub = op_desc_buf[0..n];
            } else |_| {}
        }
        y = components.hero(app, cr, x, y, w, hero_label, hero_title, hero_sub, hero_actions);

        var current_desc: []const u8 = "No operation is running";
        if (app.run_active) {
            current_desc = std.fmt.bufPrint(&current_desc_buf, "{s} — {d}% · {d} s", .{
                app.runName(),
                @as(u32, @intFromFloat(app.run_progress)),
                @as(u32, @intFromFloat(app.run_elapsed)),
            }) catch "Running";
        }

        var history_rows: [8]RowSpec = undefined;
        var history_n: usize = 0;
        if (app.op_history_count > 0) {
            var i: usize = 0;
            while (i < app.op_history_count and history_n < history_rows.len) : (i += 1) {
                const idx = (app.op_history_head + app.op_history_count - 1 - i) % app.op_history.len;
                history_rows[history_n] = .{ .title = app.op_history[idx][0..app.op_history_lens[idx]] };
                history_n += 1;
            }
        } else {
            history_rows[0] = .{ .title = "No operations yet", .desc = "Start any action to see it recorded here" };
            history_n = 1;
        }

        var proc_desc_buf: [300]u8 = undefined;
        var proc_desc: []const u8 = "Close Affinity, or end leftover Wine processes";
        const proc_path = app.selectedPrefixPath();
        if (proc_path.len > 0) {
            const lctx = app.uiCtx();
            if (@import("../manager/liveness.zig").scan(&lctx, proc_path, "/proc")) |act| {
                if (act.summary(app.alloc)) |summary| {
                    proc_desc = std.fmt.bufPrint(&proc_desc_buf, "{s}", .{summary}) catch proc_desc;
                } else |_| {}
            } else |_| {}
        }
        y = components.cols(app, cr, x, y, w, &[_]ColCard{
            .{ .header = "Processes", .rows = &[_]RowSpec{
                .{ .title = proc_title, .desc = proc_desc, .actions = &.{"End Them"} },
            } },
        }, &[_]ColCard{
            .{ .header = "Operations", .rows = &[_]RowSpec{
                .{ .title = "Current operation", .desc = current_desc, .actions = &.{ "Show", "Cancel Task", "Release Lock" } },
            } },
        });
        y = components.card(app, cr, x, y, w, "Recent operations", history_rows[0..history_n]);
        return y;
    }

    /// Host artifacts are scanned on demand (xdg-mime queries are slow);
    /// startup does not pay for them.
pub fn refreshHostArtifacts(app: anytype) void {
        const a = app.arena.allocator();
        const hctx = manager_ctx.Ctx{ .alloc = a, .io = app.io, .home = app.home orelse "", .environ = app.environ.block.view().slice };
        app.host_artifacts = manager_hoststate.allArtifacts(&hctx, a, app.prefix_names) catch &.{};
        app.host_loaded = true;
    }

    /// Host-side files: what this application wrote, what is foreign, and
    /// the shared document defaults (hoststate.json attribution in the UI).
pub fn pageHost(app: anytype, cr: ?*cairo.cairo_t, x: f64, y0: f64, w: f64) f64 {
        if (!app.host_loaded) refreshHostArtifacts(app);
        var y = y0;
        const actions = [_][]const u8{ "Refresh Host", "Open Applications" };
        y = components.ih(app, cr, x, y, w, "Host files", &actions);
        if (app.host_artifacts.len == 0) {
            return components.card(app, cr, x, y, w, "Host files", &[_]RowSpec{
                .{ .title = "No Affinity host files found", .desc = "Menu entries, MIME packages, icons and document defaults appear here after an install.", .actions = &.{"Refresh Host"} },
            });
        }
        const file_actions = [_][]const u8{ "Open", "Open Folder", "Delete" };
        const groups = [_]struct { owner: manager_hoststate.Owner, header: []const u8 }{
            .{ .owner = .ours, .header = "Managed by this application (ours)" },
            .{ .owner = .foreign, .header = "Foreign / not written by this application" },
            .{ .owner = .shared, .header = "Shared document defaults" },
        };
        for (groups) |grp| {
            var rows: [64]RowSpec = undefined;
            var desc_bufs: [64][300]u8 = undefined;
            var n: usize = 0;
            for (app.host_artifacts) |art| {
                if (art.owner != grp.owner) continue;
                if (n >= rows.len) break;
                const path = art.path orelse "(not a file)";
                const prefix_part = if (art.prefix) |pn| pn else "-";
                const desc = std.fmt.bufPrint(&desc_bufs[n], "{s} · {s} · prefix {s}{s}", .{
                    path,
                    art.kind,
                    prefix_part,
                    if (art.size > 0) " · file present" else "",
                }) catch path;
                rows[n] = .{
                    .title = art.detail,
                    .desc = desc,
                    .actions = if (art.path != null) &file_actions else &.{},
                };
                n += 1;
            }
            if (n > 0) y = components.card(app, cr, x, y, w, grp.header, rows[0..n]);
        }
        return y;
    }

pub fn pageSettings(app: anytype, cr: ?*cairo.cairo_t, x: f64, y0: f64, w: f64) f64 {
        var y = y0;
        var base_buf: [360]u8 = undefined;
        var backup_buf: [360]u8 = undefined;
        var script_buf: [360]u8 = undefined;
        const ctx = app.uiCtx();
        const base = @import("../manager/registry.zig").baseDir(&ctx) catch "";
        const base_desc = std.fmt.bufPrint(&base_buf, "{s}", .{if (base.len > 0) base else "~/.AffinityLinuxManager"}) catch "~/.AffinityLinuxManager";
        const backup_loc = @import("../manager/backups.zig").defaultLocation(&ctx) catch "";
        const backup_desc = std.fmt.bufPrint(&backup_buf, "{s}", .{if (backup_loc.len > 0) backup_loc else "Not set"}) catch "Not set";
        const script_set = @import("../manager/settings.zig").getString(&ctx, "installer_script") orelse "";
        const script_desc = std.fmt.bufPrint(&script_buf, "{s}", .{if (script_set.len > 0) script_set else "Built-in engine (no legacy script configured)"}) catch "Built-in engine";
        y = components.card(app, cr, x, y, w, "Appearance", &[_]RowSpec{
            .{ .title = "Theme", .desc = "", .select = &.{ "Dark", "Light", "Mattscreative" } },
            .{ .title = "Text size", .desc = "Font scale for the interface, saved between runs", .actions = &.{ "Smaller", "Larger", "Reset Text" } },
        });
        y = components.card(app, cr, x, y, w, "Folders", &[_]RowSpec{
            .{ .title = "Base folder", .desc = base_desc, .actions = &.{"Browse Base"} },
            .{ .title = "Backup location", .desc = backup_desc, .actions = &.{"Browse Backups"} },
            .{ .title = "Installer script", .desc = script_desc, .actions = &.{ "Browse Installer", "Fetch Branch" } },
            .{ .title = "Host files", .desc = "Menu entries, MIME types, icons and document defaults", .actions = &.{"View Host"} },
        });
        y = components.card(app, cr, x, y, w, "About", &[_]RowSpec{
            .{ .title = "Special thanks", .desc = "", .actions = &.{"View Thanks"} },
            .{ .title = "Quit", .desc = "", .actions = &.{"Exit"} },
        });
        return y;
    }

    /// Spec sheets: every value is a real read from the machine (doctor scan).
pub fn pageSpecs(app: anytype, cr: ?*cairo.cairo_t, x: f64, y0: f64, w: f64) f64 {
        var y = y0;
        const s = &app.info;
        var sub_buf: [160]u8 = undefined;
        const sub = std.fmt.bufPrint(&sub_buf, "{s} · {s} session · checked just now", .{
            if (s.distro.id_like.len > 0) s.distro.id_like else s.distro.id,
            if (s.session.len > 0) s.session else "unknown",
        }) catch "checked just now";
        var gpu_buf: [80]u8 = undefined;
        const gpu_txt: []const u8 = if (s.gpus.len > 0) blk: {
            const g = s.gpus[0];
            break :blk std.fmt.bufPrint(&gpu_buf, "{s} · driver {s}", .{ gpu_mod.vendorName(g.vendor), g.driver }) catch gpu_mod.vendorName(g.vendor);
        } else "none detected";
        var mem_buf: [32]u8 = undefined;
        const mem_txt = std.fmt.bufPrint(&mem_buf, "{d:.0} GB", .{s.mem_total_gb}) catch "";
        var wine_badge_buf: [64]u8 = undefined;
        const wine_badge: []const u8 = if (s.wine_version.len > 0)
            std.fmt.bufPrint(&wine_badge_buf, "Wine {s}", .{s.wine_version}) catch "Detected"
        else if (s.wine_ready)
            "System Wine only"
        else
            "Not found";
        var apps_buf: [160]u8 = undefined;
        var apps_len: usize = 0;
        for (s.installed_apps, 0..) |inst_app, i| {
            if (i > 0 and apps_len + 2 < apps_buf.len) {
                apps_buf[apps_len] = ',';
                apps_buf[apps_len + 1] = ' ';
                apps_len += 2;
            }
            const n = @min(inst_app.len, apps_buf.len - apps_len);
            @memcpy(apps_buf[apps_len..][0..n], inst_app[0..n]);
            apps_len += n;
        }
        var apps_summary_buf: [64]u8 = undefined;
        const apps_badge: []const u8 = if (s.installed_apps.len == 0)
            "None"
        else if (s.installed_apps.len == 1)
            s.installed_apps[0]
        else
            std.fmt.bufPrint(&apps_summary_buf, "{s} +{d}", .{ s.installed_apps[0], s.installed_apps.len - 1 }) catch "Installed";
        var sys_badge_buf: [48]u8 = undefined;
        const sys_badge: []const u8 = if (s.system_deps.requiredPresent())
            "All installed"
        else
            std.fmt.bufPrint(&sys_badge_buf, "Missing {d}", .{s.system_deps.missingRequiredCount()}) catch "Missing";
        var wc_spec_badge_buf: [48]u8 = undefined;
        const wc_spec_badge: []const u8 = std.fmt.bufPrint(&wc_spec_badge_buf, "{d}/6 installed", .{s.components.winetricksCount()}) catch "Not checked";
        var renderer_spec_buf: [48]u8 = undefined;
        const renderer_spec_badge: []const u8 = if (s.components.renderer_configured)
            std.fmt.bufPrint(&renderer_spec_buf, "{s}", .{rendererLabel(s.components.renderer)}) catch "Configured"
        else
            "Not set";
        var vkd3d_spec_buf: [40]u8 = undefined;
        const vkd3d_spec_badge: []const u8 = if (s.components.vkd3d)
            if (s.components.vkd3d_version.len > 0)
                std.fmt.bufPrint(&vkd3d_spec_buf, "{s}", .{s.components.vkd3d_version}) catch "Installed"
            else
                "Installed"
        else
            "Not installed";
        y = components.hero(app, cr, x, y, w, "Detected system", s.distro.pretty_name, sub, &.{ "Detect Again", "Copy Report" });
        return components.cols(app, cr, x, y, w, &[_]ColCard{
            .{ .header = "Distribution", .rows = &[_]RowSpec{
                .{ .title = "Distribution", .badge = s.distro.pretty_name },
                .{ .title = "Based on", .badge = if (s.distro.id_like.len > 0) s.distro.id_like else s.distro.id },
                .{ .title = "Kernel", .badge = if (s.kernel.len > 0) s.kernel else "unknown" },
                .{ .title = "Session", .badge = if (s.session.len > 0) s.session else "unknown" },
                .{ .title = "Package manager", .badge = switch (s.distro.family()) {
                    .pacman => "pacman",
                    .dnf_rpm, .rpm => "dnf",
                    .zypper => "zypper",
                    .apt => "apt",
                    .unknown => "unknown",
                } },
                .{ .title = "Current install", .badge = if (s.prefix_path.len > 0) s.prefix_path else "Not set" },
            } },
            .{ .header = "Hardware", .rows = &[_]RowSpec{
                .{ .title = "Graphics card", .badge = gpu_txt },
                .{ .title = "Memory", .badge = if (mem_txt.len > 0) mem_txt else "unknown" },
                .{ .title = "CPU", .badge = if (s.cpu_model.len > 0) s.cpu_model else "unknown" },
                .{ .title = "Architecture", .badge = if (s.arch.len == 0) "unknown" else if (std.mem.indexOf(u8, s.arch, "64") != null) "64-bit" else if (std.mem.eql(u8, s.arch, "i686") or std.mem.eql(u8, s.arch, "i386")) "32-bit" else s.arch },
            } },
        }, &[_]ColCard{
            .{ .header = "Compatibility", .rows = &[_]RowSpec{
                .{ .title = "Wine", .badge = wine_badge },
                .{ .title = "Affinity apps", .badge = apps_badge },
                .{ .title = "Prefix", .badge = if (s.prefix_is_prefix) "Ready" else if (s.prefix_exists) "Found" else "Not set up" },
                .{ .title = "System packages", .badge = sys_badge, .badge_tone = if (s.system_deps.requiredPresent()) .ok else .bad },
                .{ .title = "Windows components", .badge = wc_spec_badge, .badge_tone = if (s.components.winetricksCount() == 6) .ok else .bad },
                .{ .title = "WebView2 runtime", .desc = "Affinity v3 Help pages", .badge = if (s.components.webview2) "Installed" else "Not installed", .badge_tone = if (s.components.webview2) .ok else .warn },
                .{ .title = "Renderer", .badge = renderer_spec_badge, .badge_tone = if (s.components.renderer_configured) .ok else .warn },
            } },
            .{ .header = "Graphics support", .rows = &[_]RowSpec{
                .{ .title = "Vulkan", .desc = "Needed for vkd3d and DXVK", .badge = if (s.has_vulkan) "Available" else "Not found" },
                .{ .title = "OpenCL", .desc = "Needed for GPU acceleration", .badge = if (s.opencl.len > 0) "Available" else "Not found" },
                .{ .title = "vkd3d-proton", .desc = "Direct3D 12 translation", .badge = vkd3d_spec_badge, .badge_tone = if (s.components.vkd3d) .ok else .warn },
                .{ .title = "DXVK", .desc = "Direct3D 9/10/11 translation", .badge = if (s.components.dxvk) "Installed" else "Not installed", .badge_tone = if (s.components.dxvk) .ok else .warn },
                .{ .title = "Recommended engine", .desc = "Based on this system", .badge = if (s.has_vulkan) "Vulkan" else "GDI" },
            } },
        });
    }

    /// Full-page log viewer: every line captured from engine tasks and the
    /// app's own log, monospaced, scrollable with the wheel, with text-size
    /// controls mirrored from Settings. A copy button copies the log.
pub fn pageLog(app: anytype, cr: ?*cairo.cairo_t, x: f64, y0: f64, w: f64) f64 {
        var y = y0;
        const toggle_label: []const u8 = if (app.log_show_prefix) "App Log" else "Prefix Log";
        const actions = [_][]const u8{ toggle_label, "Copy Log", "Clear Log" };
        y = components.ih(app, cr, x, y, w, if (app.log_show_prefix) "Prefix Log" else "Log", &actions);
        var path_buf: [520]u8 = undefined;
        var ptxt: []const u8 = "";
        if (app.log_show_prefix) {
            const pname = if (app.selectedPrefixName().len > 0) app.selectedPrefixName() else "(no install selected)";
            const ctx = app.uiCtx();
            const ppath: []const u8 = manager_prefixlog.pathFor(&ctx, pname) catch "";
            ptxt = std.fmt.bufPrint(&path_buf, "Per-prefix log for {s}: {s}", .{ pname, ppath }) catch "";
            if (app.prefix_log.items.len == 0) {
                app.reloadPrefixLog();
                app.prefix_log.appendSlice(app.alloc, "") catch {};
            }
        } else {
            const lp = applog.logPath();
            if (lp.len > 0) {
                ptxt = std.fmt.bufPrint(&path_buf, "Full log is written automatically to {s} (with wine.log and winetricks.log beside it).", .{lp}) catch "";
            }
        }
        if (ptxt.len > 0) {
            // textWrap returns the drawn block's height, not its bottom y.
            y += app.textWrap(cr, x + 4, y, w - 8, F_REG12, ptxt, pal().dim) + 6;
        }
        const view_text = app.activeLogText();
        const card_top = y;
        const card_w = w;
        var font_buf: [32]u8 = undefined;
        const font_s: []const u8 = std.fmt.bufPrint(&font_buf, "Monospace {d}", .{app.text_size}) catch "Monospace 11";
        const pad_x: f64 = 14;
        const text_w = @max(40, card_w - pad_x * 2);
        const base_h: f64 = @max(12, @as(f64, @floatFromInt(app.text_size)) + 5);
        // Measure every wrapped line so the card height follows the whole log.
        var total_h: f64 = 0;
        var count: usize = 0;
        var it = std.mem.splitScalar(u8, view_text, '\n');
        while (it.next()) |ln| {
            if (ln.len == 0 and it.peek() == null) break;
            count += 1;
            total_h += @max(base_h, app.textWrapH(cr, text_w, font_s, ln)) + 2;
        }
        if (count == 0) total_h = base_h;
        const body_h: f64 = total_h + 24;
        app.fillRound(cr, x, card_top, card_w, body_h, 12, pal().card);
        app.strokeRound(cr, x + 0.5, card_top + 0.5, card_w - 1, body_h - 1, 12, pal().edge, 1);
        cairo.cairo_save(cr);
        cairo.cairo_new_path(cr);
        helpers.roundedRect(cr, x, card_top, card_w, body_h, 12);
        cairo.cairo_clip(cr);
        var yy = card_top + 12;
        var it2 = std.mem.splitScalar(u8, view_text, '\n');
        while (it2.next()) |ln| {
            if (ln.len == 0 and it2.peek() == null) break;
            const h = app.textWrap(cr, x + pad_x, yy, text_w, font_s, ln, pal().dim);
            yy += @max(base_h, h) + 2;
        }
        cairo.cairo_restore(cr);
        y = card_top + body_h + 12;
        return y;
    }

