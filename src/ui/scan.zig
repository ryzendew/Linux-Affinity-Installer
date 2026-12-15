//! System scan, doctor, prefix loading, UI preferences, and operation markers.

//! Affinity on Linux — native GUI (cairo/pango vector UI, vendored m3 helpers).
//!
//! Design source: mockups/affinity-ux-mockup.html (the "matt" theme):
//! deep purple surfaces, gold primary, cyan positive. Header bar, icon rail,
//! row-card pages, Status & Log footer card, modal dialogs. All CPU rendering
//! (cairo rasterizes into our XImage buffer; XPutImage presents it).

const std = @import("std");
const cairo = @import("cairoc");
const layout = @import("../text/layout.zig");
const svg = @import("../ux/shared/svg_icons.zig");
const helpers = @import("../desktop_shell/shared/cairo_helpers.zig");
const x11 = @import("x11sw.zig");
const distro_mod = @import("../platform/distro.zig");
const gpu_mod = @import("../platform/gpu.zig");
const task_mod = @import("../core/task.zig");
const plans_mod = @import("../core/plans.zig");
const provision = @import("../wine/provision.zig");
const platform_process = @import("../platform/process.zig");
const manager_ctx = @import("../manager/ctx.zig");
const manager_settings = @import("../manager/settings.zig");
const manager_commands = @import("../manager/commands.zig");
const manager_desktopentry = @import("../manager/desktopentry.zig");
const manager_backups = @import("../manager/backups.zig");
const applog = @import("../core/applog.zig");
const manager_oplock = @import("../manager/oplock.zig");
const manager_prefixlog = @import("../manager/prefixlog.zig");
const manager_hoststate = @import("../manager/hoststate.zig");
const manager_prefsseed = @import("../manager/prefsseed.zig");
const health = @import("../health.zig");

const theme = @import("theme.zig");
const types = @import("types.zig");
const forms = @import("forms.zig");

pub const Page = types.Page;
pub const WindowCmd = types.WindowCmd;
pub const PAGE_NAMES = types.PAGE_NAMES;
const PAGE_ICONS = types.PAGE_ICONS;
pub const Palette = theme.Palette;
pub const PALETTES = theme.PALETTES;
const Col = theme.Col;
const rgb = theme.rgb;
const F_REG = theme.F_REG;
const F_REG12 = theme.F_REG12;
const F_REG11 = theme.F_REG11;
const F_BOLD13 = theme.F_BOLD13;
const F_BOLD15 = theme.F_BOLD15;
const F_BOLD22 = theme.F_BOLD22;
const F_BOLD18 = theme.F_BOLD18;
const CORNER_RADIUS = theme.CORNER_RADIUS;
const WINDOW_RADIUS = theme.WINDOW_RADIUS;
const pal = theme.pal;
const isMatt = theme.isMatt;

const BtnKind = forms.BtnKind;
const Action = forms.Action;
const Hit = forms.Hit;
const ElemKind = forms.ElemKind;
const Elem = forms.Elem;
const Form = forms.Form;
const E = forms.E;
const FORMS = forms.FORMS;
const oc_gpu_form = forms.oc_gpu_form;
const oc_backend_form = forms.oc_backend_form;
const oc_wine_form = forms.oc_wine_form;
const oc_installer_form = forms.oc_installer_form;
const oc_file_form = forms.oc_file_form;
const donate_form = forms.donate_form;
const first_run_form = forms.first_run_form;
const RowSpec = forms.RowSpec;
const ColCard = forms.ColCard;
const pages = @import("pages.zig");
const dialogs = @import("dialogs.zig");
const overlays = @import("overlays.zig");
const components = @import("components.zig");
const chrome = @import("shell.zig");
const input_mod = @import("input.zig");
const widgets = @import("widgets.zig");
const dialog_actions = @import("dialog_actions.zig");
const platform_actions = @import("platform_actions.zig");
const flows = @import("flows.zig");
const actions = @import("actions.zig");

// ---------------------------------------------------------------- ids ---
const ID_PAGE0: u32 = 100;
const ID_DONATE: u32 = 110;
const ID_NEW_INSTALL: u32 = 111;
const ID_ONE_CLICK: u32 = 112;
const ID_ACTION0: u32 = 200; // row action buttons (dynamic)
const ID_SEG0: u32 = 1000;
const ID_CHECK0: u32 = 2000;
const ID_DLG_ELEM0: u32 = 3000;
const ID_DLG_CANCEL: u32 = 3900;
const ID_DLG_OK: u32 = 3901;
const ID_TXT_PLUS: u32 = 3910;
const ID_TXT_RESET: u32 = 3911;
const ID_TXT_MINUS: u32 = 3912;
const ID_DLG_OB0: u32 = 3950; // dialog .ob sim buttons
const ID_DLG_BROWSE0: u32 = 3960; // dialog file Browse buttons (elem index)
const ID_DLG_SLIDER0: u32 = 3970; // dialog slider tracks (elem index)
const ID_DLG_TEXT0: u32 = 3990; // dialog text/file boxes (elem index)
const ID_INST0: u32 = 4500; // install radio rows
const ID_THEME_SEL: u32 = 4600; // Settings theme select
const ID_THEME_OPT0: u32 = 4610; // theme dropdown options
const ID_CLOSE_WIN: u32 = 4601; // red traffic light
const ID_MIN_WIN: u32 = 4602; // yellow traffic light
const ID_MAX_WIN: u32 = 4603; // green traffic light
const ID_PROMPT0: u32 = 4700; // engine prompt choice rows
const ID_PROMPT_OK: u32 = 4710;
const ID_PROMPT_CANCEL: u32 = 4711;



const Scan = types.Scan;
const Install = types.Install;

pub fn readProcAll(app: anytype, path: []const u8, alloc: std.mem.Allocator, max: usize) ?[]u8 {
        var file = std.Io.Dir.cwd().openFile(app.io, path, .{}) catch return null;
        defer file.close(app.io);
        var list: std.ArrayList(u8) = .empty;
        var buf: [4096]u8 = undefined;
        const slices = [_][]u8{&buf};
        while (list.items.len < max) {
            const n = file.readStreaming(app.io, &slices) catch break;
            if (n == 0) break;
            list.appendSlice(alloc, buf[0..n]) catch break;
        }
        if (list.items.len == 0) return null;
        return list.items;
    }

pub fn loadPrefixes(app: anytype, a: std.mem.Allocator) void {
        app.prefix_names = &.{};
        app.prefix_paths = &.{};
        if (app.home == null or app.home.?.len == 0) return;
        const ctx = manager_ctx.Ctx{
            .alloc = a,
            .io = app.io,
            .home = app.home orelse "",
            .environ = app.environ.block.view().slice,
        };
        var reg = @import("../manager/registry.zig").Registry.init(&ctx, null) catch return;
        defer reg.deinit();
        if (reg.entries.items.len == 0) {
            // No manager registry yet: auto-detect the conventional/current
            // prefix instead of showing mockup placeholder installs.
            const s = &app.info;
            var rows: std.ArrayList(Install) = .empty;
            var names: std.ArrayList([]const u8) = .empty;
            var paths: std.ArrayList([]const u8) = .empty;
            if (s.prefix_exists and s.prefix_path.len > 0) {
                const name = if (s.install_label.len > 0) s.install_label else std.fs.path.basename(std.mem.trimEnd(u8, s.prefix_path, "/"));
                var parts: std.ArrayList(u8) = .empty;
                if (s.has_affinity) {
                    if (s.affinity_version.len > 0) {
                        parts.appendSlice(a, std.fmt.allocPrint(a, "Affinity {s}", .{s.affinity_version}) catch "") catch {};
                    } else {
                        parts.appendSlice(a, "Affinity installed") catch {};
                    }
                } else if (s.wine_version.len > 0) {
                    parts.appendSlice(a, "Wine installed · Affinity not installed") catch {};
                } else if (s.prefix_is_prefix) {
                    parts.appendSlice(a, "Wine prefix · no Wine build detected") catch {};
                } else {
                    parts.appendSlice(a, "Folder found · not a Wine prefix") catch {};
                }
                if (s.wine_version.len > 0 and s.has_affinity) {
                    parts.appendSlice(a, std.fmt.allocPrint(a, " · Wine {s}", .{s.wine_version}) catch "") catch {};
                }
                rows.append(a, .{ .name = name, .desc = parts.items }) catch {};
                names.append(a, name) catch {};
                paths.append(a, s.prefix_path) catch {};
            } else {
                rows.append(a, .{ .name = "No installs yet", .desc = "Use One-Click Install to set up a Wine prefix" }) catch {};
                names.append(a, "") catch {};
                paths.append(a, s.prefix_path) catch {};
            }
            app.installs = rows.items;
            app.prefix_names = names.items;
            app.prefix_paths = paths.items;
            app.sel_install = 0;
            syncSelectionState(app);
            return;
        }
        const probe_mod = @import("../manager/probe.zig");
        const prefixstate = @import("../manager/prefixstate.zig");
        const renderer_mod = @import("../manager/renderer.zig");
        const prefixlog_mod = @import("../manager/prefixlog.zig");
        var rows: std.ArrayList(Install) = .empty;
        var names: std.ArrayList([]const u8) = .empty;
        var paths: std.ArrayList([]const u8) = .empty;
        var restored_names: [16][]const u8 = undefined;
        var restored_count: usize = 0;
        for (reg.entries.items) |*e| {
            const facts = probe_mod.describe(&ctx, e.path) catch probe_mod.Facts{};
            // Python ProbeThread: a prefix that lost renderer=vulkan stays on
            // OpenGL; put it back while nothing runs in it.
            if (renderer_mod.restoreVulkan(&ctx, e.path) catch false) {
                prefixlog_mod.write(&ctx, e.name, "Wine's renderer setting was missing (OpenGL); set it to Vulkan again", true);
                if (restored_count < restored_names.len) {
                    restored_names[restored_count] = e.name;
                    restored_count += 1;
                }
            }
            const st = prefixstate.classify(&ctx, e.path, e.info(), facts) catch prefixstate.State{
                .name = "unknown",
                .label = "Unknown",
                .detail = "",
            };
            const desc = if (std.mem.eql(u8, st.name, prefixstate.READY))
                std.fmt.allocPrint(a, "{s} · {s}", .{ st.label, st.detail }) catch st.detail
            else
                std.fmt.allocPrint(a, "{s} · {s}", .{ st.label, st.detail }) catch st.label;
            rows.append(a, .{ .name = e.name, .desc = desc }) catch {};
            names.append(a, e.name) catch {};
            paths.append(a, e.path) catch {};
        }
        app.installs = rows.items;
        app.prefix_names = names.items;
        app.prefix_paths = paths.items;
        if (app.sel_install >= app.installs.len) app.sel_install = 0;
        syncSelectionState(app);
        if (restored_count > 0) {
            var msg: [480]u8 = undefined;
            var len: usize = 0;
            const head = "Wine's renderer was set back to Vulkan in ";
            @memcpy(msg[0..head.len], head);
            len = head.len;
            for (restored_names[0..restored_count], 0..) |n, i| {
                if (i > 0 and len + 2 < msg.len) {
                    msg[len] = ',';
                    msg[len + 1] = ' ';
                    len += 2;
                }
                const take = @min(n.len, msg.len - len - 2);
                @memcpy(msg[len..][0..take], n[0..take]);
                len += take;
            }
            const tail = ": the setting was missing, so Affinity drew with OpenGL.";
            const t_take = @min(tail.len, msg.len - len);
            @memcpy(msg[len..][0..t_take], tail[0..t_take]);
            len += t_take;
            app.logLine(msg[0..len]);
            app.status = app.copyStatus(msg[0..len]);
        }
    }

pub fn selectedPrefixPath(app: anytype) []const u8 {
        if (app.prefix_paths.len == 0) return app.install_dir;
        if (app.sel_install < app.prefix_paths.len) return app.prefix_paths[app.sel_install];
        return app.prefix_paths[0];
    }

pub fn selectedPrefixName(app: anytype) []const u8 {
        if (app.prefix_names.len == 0) return "";
        if (app.sel_install < app.prefix_names.len) return app.prefix_names[app.sel_install];
        return app.prefix_names[0];
    }

pub fn uiCtx(app: anytype) manager_ctx.Ctx {
        return .{
            .alloc = app.alloc,
            .io = app.io,
            .home = app.home orelse "",
            .environ = app.environ.block.view().slice,
        };
    }

/// Keep selection-derived UI state in sync: the Protection toggle mirrors
/// the registry row, and the graphics segment shows the prefix's current
/// renderer (Vulkan/OpenGL/GDI).
pub fn syncSelectionState(app: anytype) void {
    app.toggles[7] = false;
    app.seg_graphics = 0;
    const name = selectedPrefixName(app);
    if (name.len > 0) {
        const ctx = app.uiCtx();
        const reg_mod = @import("../manager/registry.zig");
        if (reg_mod.Registry.init(&ctx, null)) |reg_val| {
            var reg = reg_val;
            defer reg.deinit();
            if (reg.byName(name)) |entry| app.toggles[7] = entry.protected;
        } else |_| {}
    }
    const pfx = selectedPrefixPath(app);
    if (pfx.len > 0) {
        const ctx = app.uiCtx();
        if (manager_commands.rendererSetting(&ctx, pfx)) |r| {
            if (std.ascii.eqlIgnoreCase(r, "vulkan")) {
                app.seg_graphics = 0;
            } else if (std.ascii.eqlIgnoreCase(r, "gl") or std.ascii.eqlIgnoreCase(r, "opengl")) {
                app.seg_graphics = 1;
            } else if (std.ascii.eqlIgnoreCase(r, "gdi")) {
                app.seg_graphics = 2;
            }
        }
    }
}

pub fn markOperationStart(app: anytype, name: []const u8, operation: []const u8) void {
        if (name.len == 0 or name.len > app.active_op_name.len) return;
        const ctx = app.uiCtx();
        const reg_mod = @import("../manager/registry.zig");
        var reg = reg_mod.Registry.init(&ctx, null) catch return;
        defer reg.deinit();
        if (reg.byName(name) == null) return;
        const prefixlog = @import("../manager/prefixlog.zig");
        const off = prefixlog.begin(&ctx, name, operation);
        _ = reg.setWorking(name, operation, @intCast(off)) catch return;
        @memcpy(app.active_op_name[0..name.len], name);
        app.active_op_len = name.len;
    }

pub fn markOperationEnd(app: anytype, outcome: []const u8) void {
        _ = app.op_lock.release(null);
        if (app.active_op_len == 0) return;
        const name = app.active_op_name[0..app.active_op_len];
        app.active_op_len = 0;
        const ctx = app.uiCtx();
        const reg_mod = @import("../manager/registry.zig");
        var reg = reg_mod.Registry.init(&ctx, null) catch return;
        defer reg.deinit();
        _ = reg.clearState(name, false) catch {};
        const prefixlog = @import("../manager/prefixlog.zig");
        prefixlog.write(&ctx, name, outcome, true);
        // record the finished operation in the Activity page history
        const idx = (app.op_history_head + app.op_history_count) % app.op_history.len;
        if (app.op_history_count >= app.op_history.len) {
            app.op_history_head = (app.op_history_head + 1) % app.op_history.len;
        } else {
            app.op_history_count += 1;
        }
        var line_buf: [240]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "{s} — {s}", .{ app.runName(), outcome }) catch outcome;
        const n = @min(line.len, app.op_history[idx].len);
        @memcpy(app.op_history[idx][0..n], line[0..n]);
        app.op_history_lens[idx] = n;
        if (app.log_show_prefix) app.reloadPrefixLog();
    }

pub fn reloadPrefixLog(app: anytype) void {
        app.prefix_log.clearRetainingCapacity();
        const name = app.selectedPrefixName();
        if (name.len == 0) return;
        const ctx = app.uiCtx();
        const tail_text = manager_prefixlog.tail(&ctx, name, 400);
        if (tail_text.len > 0) {
            app.prefix_log.appendSlice(app.alloc, tail_text) catch return;
            app.prefix_log.append(app.alloc, '\n') catch {};
        }
    }

pub fn activeLogText(app: anytype) []const u8 {
        return if (app.log_show_prefix) app.prefix_log.items else app.log.items;
    }

pub fn loadUiPrefs(app: anytype) void {
        if (app.home == null or app.home.?.len == 0) return;
        const ctx = app.uiCtx();
        if (manager_settings.getInt(&ctx, "text_size")) |n| {
            app.text_size = std.math.clamp(@as(u32, @intCast(@max(0, n))), 8, 20);
        }
        if (manager_settings.getString(&ctx, "theme")) |raw| {
            if (std.ascii.eqlIgnoreCase(raw, "dark")) theme.setTheme(0) else if (std.ascii.eqlIgnoreCase(raw, "light")) theme.setTheme(1) else if (std.ascii.eqlIgnoreCase(raw, "matt") or std.ascii.eqlIgnoreCase(raw, "mattscreative")) theme.setTheme(2);
        }
    }

pub fn saveUiPrefs(app: anytype) void {
        if (app.home == null or app.home.?.len == 0) return;
        const ctx = app.uiCtx();
        manager_settings.setInt(&ctx, "text_size", @intCast(app.text_size)) catch {};
        const theme_name: []const u8 = switch (theme.themeIndex()) {
            0 => "dark",
            1 => "light",
            else => "mattscreative",
        };
        manager_settings.setString(&ctx, "theme", theme_name) catch {};
    }

pub fn summarizeGpus(app: anytype, gpus: []gpu_mod.Gpu, opencl: [][]const u8) void {
        var fbs: std.ArrayList(u8) = .initBuffer(&app.gpu_info);
        if (gpus.len == 0) {
            fbs.appendSliceAssumeCapacity("No graphics card detected");
        } else {
            for (gpus, 0..) |g, i| {
                if (i > 0) fbs.appendSliceAssumeCapacity(" + ");
                fbs.appendSliceAssumeCapacity(gpu_mod.vendorName(g.vendor));
                fbs.appendSliceAssumeCapacity(" GPU");
                if (g.driver.len > 0 and !std.ascii.eqlIgnoreCase(g.driver, gpu_mod.vendorName(g.vendor))) {
                    fbs.appendSliceAssumeCapacity(" · driver ");
                    fbs.appendSliceAssumeCapacity(g.driver);
                }
            }
            if (opencl.len > 0) {
                fbs.appendSliceAssumeCapacity(" · OpenCL: ");
                for (opencl, 0..) |o, i| {
                    if (i > 0) fbs.appendSliceAssumeCapacity(", ");
                    fbs.appendSliceAssumeCapacity(o);
                }
            } else {
                fbs.appendSliceAssumeCapacity(" · OpenCL: none found");
            }
        }
        app.gpu_info_len = fbs.items.len;
    }

pub fn doctor(app: anytype) !void {
        const io = app.io;
        _ = app.arena.reset(.retain_capacity);
        app.host_artifacts = &.{};
        app.host_loaded = false;
        const a = app.arena.allocator();
        var s = Scan{};
        s.distro = distro_mod.detect(a, io) catch .{};
        if (!s.distro.omarchy) {
            s.distro.omarchy = distro_mod.detectOmarchy(io, app.home orelse "", app.environ.block.view().slice);
        }
        s.gpus = gpu_mod.scan(a, io) catch &.{};
        s.opencl = gpu_mod.openclVendors(a, io) catch &.{};
        app.summarizeGpus(s.gpus, s.opencl);
        app.loadUiPrefs();

        // session from the environment (XDG_SESSION_TYPE)
        {
            const entries = app.environ.block.view().slice;
            for (entries) |kvptr| {
                const kv = std.mem.span(kvptr);
                if (kv.len > 18 and std.mem.startsWith(u8, kv, "XDG_SESSION_TYPE=")) {
                    s.session = kv[17..];
                    break;
                }
            }
        }
        // architecture from uname
        {
            // dupe: the uname struct is a stack local — a slice into it would
            // dangle and render stack garbage later
            const uts = std.posix.uname();
            s.arch = a.dupe(u8, std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&uts.machine)), 0)) catch "";
        }
        // Vulkan loader ICDs on disk
        s.has_vulkan = blk: {
            const d = std.Io.Dir.cwd().openDir(io, "/usr/share/vulkan/icd.d", .{}) catch break :blk false;
            d.close(io);
            break :blk true;
        };
        // `wine --version` runs (fast, no wineserver contact)
        s.wine_ready = blk: {
            var child = platform_process.spawnProcess(io, &.{ "wine", "--version" }, null, null) catch break :blk false;
            var out: std.ArrayList(u8) = .empty;
            const term = platform_process.streamOutput(&child, &out, a, io, .{ .raw = .fromSeconds(10), .clock = .awake }, null) catch break :blk false;
            switch (term) {
                .exited => |code| break :blk code == 0,
                else => break :blk false,
            }
        };
        s.kernel = s.distro.kernel;

        blk: {
            const mi = app.readProcAll("/proc/meminfo", a, 4096) orelse break :blk;
            const idx = std.mem.indexOf(u8, mi, "MemTotal:") orelse break :blk;
            const end = std.mem.indexOfPos(u8, mi, idx, "\n") orelse mi.len;
            var toks = std.mem.tokenizeAny(u8, mi[idx + 9 .. end], " \t");
            const kb = toks.next() orelse break :blk;
            s.mem_total_gb = std.fmt.parseFloat(f32, kb) catch 0;
            s.mem_total_gb /= 1024 * 1024;
        }
        blk: {
            const ci = app.readProcAll("/proc/cpuinfo", a, 128 * 1024) orelse break :blk;
            var lines = std.mem.splitScalar(u8, ci, '\n');
            while (lines.next()) |l| {
                if (std.mem.startsWith(u8, l, "model name")) {
                    const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
                    s.cpu_model = std.mem.trim(u8, l[colon + 1 ..], " \t");
                    break;
                }
            }
        }
        if (app.install_dir.len > 0) {
            s.prefix_path = a.dupe(u8, app.install_dir) catch "";
        } else if (app.home) |home| {
            s.prefix_path = std.fmt.allocPrint(a, "{s}/.AffinityLinux", .{home}) catch "";
        }
        app.detectCurrentInstall(a, &s);
        const environ_entries = app.environ.block.view().slice;
        s.components = health.detect(a, io, app.home orelse "", environ_entries, s.prefix_path);
        s.system_deps = health.detectSystemDeps(a, io, app.home orelse "", environ_entries);
        app.info = s;
        app.loadPrefixes(a);
        applog.info("system: distro={s} id={s} omarchy={} kernel={s} session={s} arch={s} gpus={d} opencl={d} prefix={s} exists={} is_prefix={} affinity={} wine={s} apps={d}", .{
            s.distro.pretty_name,
            s.distro.id,
            s.distro.omarchy,
            s.kernel,
            if (s.session.len > 0) s.session else "unknown",
            s.arch,
            s.gpus.len,
            s.opencl.len,
            s.prefix_path,
            s.prefix_exists,
            s.prefix_is_prefix,
            s.has_affinity,
            if (s.wine_version.len > 0) s.wine_version else "none",
            s.installed_apps.len,
        });
        if (s.distro.omarchy) applog.warn("distribution: Omarchy detected — not supported; expect bugs", .{});
        const comp = &s.components;
        const deps = &s.system_deps;
        applog.info("components: webview2={} dotnet48={} corefonts={} tahoma={} vcrun2022={} msxml3={} msxml6={} winmetadata={} winrt_facades={} handler={} vkd3d={} ({s}) dxvk={} renderer={s} configured={} backend_pref={s} opencl_enabled={} plugin_loader={} winefix={} app_menu={} sign_in_links={}", .{
            comp.webview2, comp.dotnet48, comp.corefonts, comp.tahoma, comp.vcrun2022,
            comp.msxml3, comp.msxml6, comp.winmetadata, comp.winrt_facades, comp.affinity_handler,
            comp.vkd3d, comp.vkd3d_version, comp.dxvk, comp.renderer, comp.renderer_configured,
            comp.backend_preference, comp.opencl_enabled, comp.plugin_loader, comp.winefix,
            comp.desktop_entry, comp.url_handler and comp.url_handler_default,
        });
        applog.info("system deps: wine={} winetricks={} wget={} curl={} tar={} jq={} archive={s} zstd={s} xz={s} dotnet_sdk={} missing_required={d} missing_optional={d}", .{
            deps.wine, deps.winetricks, deps.wget, deps.curl, deps.tar, deps.jq,
            deps.archive_tool, deps.zstd_tool, deps.xz_tool, deps.dotnet_sdk,
            deps.missing_required.len, deps.missing_optional.len,
        });
        const state = struct {
            fn f(b: bool) []const u8 {
                return if (b) "ok" else "missing";
            }
        }.f;
        var log_buf: [720]u8 = undefined;
        if (std.fmt.bufPrint(&log_buf, "Checked: WebView2 {s} · .NET 4.8 {s} · Fonts {s} · WinMetadata {s} · WinRT facades {s} · vkd3d {s} · DXVK {s} · Renderer {s} · App menu {s} · Sign-in links {s} · System packages {s}", .{
            state(comp.webview2),
            state(comp.dotnet48),
            if (comp.fontsReady()) "ready" else if (comp.fontCount() > 0) "partial" else "missing",
            state(comp.winmetadata),
            state(comp.winrt_facades),
            state(comp.vkd3d),
            state(comp.dxvk),
            if (comp.renderer_configured) comp.renderer else "not set",
            state(comp.desktop_entry),
            state(comp.url_handler and comp.url_handler_default),
            if (deps.requiredPresent()) "ok" else "missing",
        })) |line| {
            app.logLine(line);
        } else |_| {}
    }

pub fn detectCurrentInstall(app: anytype, a: std.mem.Allocator, s: *Scan) void {
        if (s.prefix_path.len == 0) return;
        const ctx = manager_ctx.Ctx{
            .alloc = a,
            .io = app.io,
            .home = app.home orelse "",
            .environ = app.environ.block.view().slice,
        };
        const probe_mod = @import("../manager/probe.zig");
        const commands_mod = @import("../manager/commands.zig");
        const facts = probe_mod.describe(&ctx, s.prefix_path) catch probe_mod.Facts{};
        s.prefix_exists = facts.exists;
        s.prefix_is_prefix = facts.is_prefix;
        s.has_affinity = facts.has_affinity;
        if (facts.affinity_version) |v| s.affinity_version = v;

        if (facts.exists) {
            var label: ?[]const u8 = null;
            if (@import("../manager/registry.zig").Registry.init(&ctx, null)) |reg_val| {
                var reg = reg_val;
                defer reg.deinit();
                const want = std.mem.trimEnd(u8, s.prefix_path, "/");
                for (reg.entries.items) |*e| {
                    const ep = std.mem.trimEnd(u8, e.path, "/");
                    if (std.mem.eql(u8, ep, want)) {
                        label = a.dupe(u8, e.name) catch null;
                        break;
                    }
                }
            } else |_| {}
            if (label == null) {
                if (@import("../manager/discover.zig").suggestNameFor(a, s.prefix_path)) |n| {
                    label = n;
                } else |_| {}
            }
            s.install_label = label orelse std.fs.path.basename(std.mem.trimEnd(u8, s.prefix_path, "/"));
        } else {
            s.install_label = "Not set up";
        }

        // Which Wine build this prefix uses: active_wine checks running
        // processes, then the ElementalWarriorWine link, then newest build.
        const active: []const u8 = if (facts.wine) |w| w else if (facts.wine_builds.len > 0) facts.wine_builds[facts.wine_builds.len - 1] else "";
        if (active.len > 0) {
            s.wine_build = active;
            if (commands_mod.wineBuildVersion(active)) |ver| {
                s.wine_version = std.fmt.allocPrint(a, "{d}.{d}", .{ ver[0], ver[1] }) catch "";
            } else {
                const clean = if (std.mem.endsWith(u8, active, " (link)")) active[0 .. active.len - 7] else active;
                s.wine_version = a.dupe(u8, clean) catch "";
            }
            // Fallback: ask the prefix's own wine binary when the directory
            // name does not carry a wine-X.Y version.
            if (s.wine_version.len == 0 or std.mem.indexOfScalar(u8, s.wine_version, '.') == null) {
                const clean = if (std.mem.endsWith(u8, active, " (link)")) active[0 .. active.len - 7] else active;
                const wine_path = if (clean.len > 0 and clean[0] != '(')
                    std.fmt.allocPrint(a, "{s}/{s}/bin/wine", .{ s.prefix_path, clean }) catch ""
                else
                    std.fmt.allocPrint(a, "{s}/ElementalWarriorWine/bin/wine", .{s.prefix_path}) catch "";
                if (wine_path.len > 0 and ctx.fileExists(wine_path)) {
                    if (platform_process.spawnProcess(app.io, &.{ wine_path, "--version" }, null, null)) |child_opt| {
                        var child = child_opt;
                        var out: std.ArrayList(u8) = .empty;
                        if (platform_process.streamOutput(&child, &out, a, app.io, .{ .raw = .fromSeconds(5), .clock = .awake }, null)) |term| {
                            _ = term;
                            const txt = out.items;
                            if (std.mem.indexOf(u8, txt, "wine-")) |at| {
                                var end = at + 5;
                                while (end < txt.len and ((txt[end] >= '0' and txt[end] <= '9') or txt[end] == '.')) end += 1;
                                if (end > at + 5) s.wine_version = a.dupe(u8, txt[at + 5 .. end]) catch s.wine_version;
                            }
                        } else |_| {}
                    } else |_| {}
                }
            }
        }

        // Installed Affinity apps (and a version from whichever exe has one).
        const app_defs = [_]struct { label: []const u8, dir: []const u8, exe: []const u8 }{
            .{ .label = "Affinity v3", .dir = "Affinity", .exe = "Affinity.exe" },
            .{ .label = "Affinity Photo", .dir = "Photo 2", .exe = "Photo.exe" },
            .{ .label = "Affinity Designer", .dir = "Designer 2", .exe = "Designer.exe" },
            .{ .label = "Affinity Publisher", .dir = "Publisher 2", .exe = "Publisher.exe" },
        };
        var apps_list: std.ArrayList([]const u8) = .empty;
        for (app_defs) |ad| {
            const exe_path = std.fmt.allocPrint(a, "{s}/drive_c/Program Files/Affinity/{s}/{s}", .{ s.prefix_path, ad.dir, ad.exe }) catch continue;
            if (!ctx.fileExists(exe_path)) continue;
            apps_list.append(a, ad.label) catch {};
            if (s.affinity_version.len == 0) {
                if (probe_mod.peProductVersion(&ctx, exe_path)) |v| s.affinity_version = v;
            }
        }
        s.installed_apps = apps_list.items;
        if (!s.has_affinity and apps_list.items.len > 0) s.has_affinity = true;
    }
