//! High-level UI flows: first run, forms, One-Click wizard, task launch.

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
const oc_location_form = forms.oc_location_form;
const default_offer_form = forms.default_offer_form;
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




fn offerFirstRunSingle(app: anytype, install_path: []const u8, suggested_name: []const u8) void {
        // Mark the offer asked before showing it, like Python: closing with
        // Escape/Cancel must not cause it to ask again on every startup.
        const ctx = app.uiCtx();
        @import("../manager/coldstart.zig").markAsked(&ctx);
        app.pending_adopt_path = app.alloc.dupe(u8, install_path) catch return;
        app.openDialog("Affinity is already installed here", &first_run_form);
        const sn = @min(suggested_name.len, app.dlg_texts[1].len);
        @memcpy(app.dlg_texts[1][0..sn], suggested_name[0..sn]);
        app.dlg_text_lens[1] = sn;
        var buf: [320]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "Found an existing Affinity install at {s}", .{install_path})) |m| app.logLine(m) else |_| {}
    }

pub fn offerFirstRun(app: anytype, install_path: []const u8, suggested_name: []const u8) void {
        offerFirstRunSingle(app, install_path, suggested_name);
    }

/// First-run offer with every discovered install; several become a picker
/// first (Python FirstRunDialog), a single install opens the adopt dialog.
pub fn offerFirstRunList(app: anytype, installs: anytype) void {
        if (installs.len == 0) return;
        if (installs.len == 1) {
            const inst = installs[0];
            const suggested = if (inst.suggested_name.len > 0) inst.suggested_name else std.fs.path.basename(std.mem.trimEnd(u8, inst.path, "/"));
            offerFirstRunSingle(app, inst.path, suggested);
            return;
        }
        const ctx = app.uiCtx();
        @import("../manager/coldstart.zig").markAsked(&ctx);
        const count = @min(installs.len, app.first_pick_str.len);
        for (installs[0..count], 0..) |inst, i| {
            app.first_pick_paths[i] = app.alloc.dupe(u8, inst.path) catch continue;
            const suggested = if (inst.suggested_name.len > 0) inst.suggested_name else std.fs.path.basename(std.mem.trimEnd(u8, inst.path, "/"));
            app.first_pick_names[i] = app.alloc.dupe(u8, suggested) catch continue;
            app.first_pick_str[i] = std.fmt.bufPrint(&app.first_pick_buf[i], "{s} — {s}{s}", .{
                inst.path,
                suggested,
                if (inst.has_affinity) " (Affinity installed)" else "",
            }) catch inst.path;
        }
        app.first_pick_count = count;
        app.first_pick_elems[0] = E(.radio, "Which existing install do you want to manage?", app.first_pick_str[0..count]);
        app.first_pick_form = .{ .action = "First Run Pick", .elems = app.first_pick_elems[0..1] };
        app.openDialog("Affinity installs found", &app.first_pick_form);
    }

pub fn submitFirstRun(app: anytype) void {
        const ctx = app.uiCtx();
        const reg_mod = @import("../manager/registry.zig");
        const coldstart = @import("../manager/coldstart.zig");
        const choice = app.dlg_sel[2];
        if (choice == 2) {
            coldstart.markAsked(&ctx);
            app.dlg_form = null;
            app.dlg_focus_text = -1;
            app.logLine("Decide later — you can still adopt it under Find Installs.");
            return;
        }
        const raw = std.mem.trim(u8, app.dlg_texts[1][0..app.dlg_text_lens[1]], " \t\r\n");
        const name = if (raw.len > 0) raw else "Affinity";
        var reg = reg_mod.Registry.init(&ctx, null) catch {
            app.logLine("Could not open the manager registry.");
            return;
        };
        defer reg.deinit();
        if (choice == 1) {
            const adopted = coldstart.adoptByMoving(&ctx, &reg, app.pending_adopt_path, name, null, false) catch |err| {
                var buf: [200]u8 = undefined;
                if (std.fmt.bufPrint(&buf, "Could not move it: {s}", .{@errorName(err)})) |m| app.logLine(m) else |_| {}
                return;
            };
            coldstart.markAsked(&ctx);
            var buf: [300]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "Moved and managed as {s} at {s}", .{ adopted.entry.name, adopted.entry.path })) |m| app.logLine(m) else |_| {}
            for (adopted.notes) |n| app.logLine(n);
        } else {
            const entry = coldstart.adoptInPlace(&ctx, &reg, app.pending_adopt_path, name) catch |err| {
                var buf: [200]u8 = undefined;
                if (std.fmt.bufPrint(&buf, "Could not manage it: {s}", .{@errorName(err)})) |m| app.logLine(m) else |_| {}
                return;
            };
            coldstart.markAsked(&ctx);
            var buf: [300]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "Managing {s} in place at {s}", .{ entry.name, entry.path })) |m| app.logLine(m) else |_| {}
        }
        app.dlg_form = null;
        app.dlg_focus_text = -1;
        app.doctor() catch {};
    }

pub fn maybeShowOmarchyWarning(app: anytype) bool {
        if (app.omarchy_warning_shown) return false;
        if (!app.info.distro.omarchy) return false;
        if (app.dlg_form != null) return false;
        app.omarchy_warning_shown = true;
        app.openDialog("Omarchy is not supported", &forms.omarchy_warning_form);
        app.logLine("Warning: Omarchy detected — this distribution is not supported. Expect bugs and unsupported behavior.");
        app.status = app.copyStatus("Omarchy is not supported");
        return true;
    }

pub fn openOmarchyWarning(app: anytype) void {
        app.omarchy_warning_shown = true;
        app.openDialog("Omarchy is not supported", &forms.omarchy_warning_form);
    }

pub fn openForm(app: anytype, action: []const u8) void {
        if (std.mem.eql(u8, action, "Donate")) {
            app.openDialog("Support This Project", &donate_form);
            return;
        }
        if (std.mem.eql(u8, action, "One-Click Install")) {
            app.startOneClickWizard();
            return;
        }
        if (std.mem.eql(u8, action, "Choose")) {
            app.openChooseDialog();
            return;
        }
        if (std.mem.eql(u8, action, "Clean")) {
            app.openCleanDialog();
            return;
        }
        if (std.mem.eql(u8, action, "Copy Settings")) {
            app.openCopySettingsDialog();
            return;
        }
        if (std.mem.eql(u8, action, "Uninstall")) {
            app.openUninstallDialog();
            return;
        }
        if (std.mem.eql(u8, action, "Install")) app.pending_install_app = "";
        if (std.mem.eql(u8, action, "New Install")) {
            app.openNewInstallDialog();
            return;
        }
        if (app.findForm(action)) |f| app.openDialog(action, f);
    }

fn hasManagedPrefix(app: anytype) bool {
        const ctx = app.uiCtx();
        var reg = @import("../manager/registry.zig").Registry.init(&ctx, null) catch return false;
        defer reg.deinit();
        return reg.entries.items.len > 0;
    }

fn readPrefixPref(app: anytype, name: []const u8) ?[]const u8 {
        const pfx = app.selectedPrefixPath();
        if (pfx.len == 0) return null;
        const path = std.fmt.allocPrint(app.alloc, "{s}/{s}", .{ pfx, name }) catch return null;
        defer app.alloc.free(path);
        const data = std.Io.Dir.cwd().readFileAlloc(app.io, path, app.alloc, .limited(128)) catch return null;
        const trimmed = std.mem.trim(u8, data, " \t\r\n");
        if (trimmed.len == 0) return null;
        return app.alloc.dupe(u8, trimmed) catch null;
    }

pub fn continueOneClickAfterGpu(app: anytype) void {
        openOneClickNextAfterLocation(app);
    }

fn openOneClickNextAfterLocation(app: anytype) void {
        if (readPrefixPref(app, ".opencl_enabled")) |pref| {
            app.oc_gpu_enabled = std.mem.eql(u8, pref, "1");
            if (app.oc_gpu_enabled) {
                if (readPrefixPref(app, ".dxvk_vkd3d_preference")) |b| {
                    if (b.len > 0) app.oc_backend = b;
                }
            }
            app.openDialog("Choose Wine Version", &oc_wine_form);
            return;
        }
        // Python one-click asks which GPU to use when there are more than two
        // GPUs and no .gpu_config yet.
        if (app.info.gpus.len > 2) {
            const pfx = app.selectedPrefixPath();
            var has_cfg = false;
            if (pfx.len > 0) {
                const cfg = std.fmt.allocPrint(app.alloc, "{s}/.gpu_config", .{pfx}) catch null;
                if (cfg) |cp| {
                    defer app.alloc.free(cp);
                    if (std.Io.Dir.cwd().statFile(app.io, cp, .{})) |_| has_cfg = true else |_| {}
                }
            }
            if (!has_cfg) {
                app.oc_choose_gpu = true;
                app.openChooseDialog();
                return;
            }
        }
        app.openDialog("Use your graphics card?", &oc_gpu_form);
    }

pub fn startOneClickWizard(app: anytype) void {
        app.pending_wine_version = "12.0";
        app.pending_file = "";
        app.oc_gpu_enabled = true;
        app.oc_backend = "vkd3d";
        app.oc_choose_gpu = false;
        const paths_mod = @import("../platform/paths.zig");
        const forced = paths_mod.envValue(app.alloc, app.environ.block.view().slice, "AFFINITY_INSTALL_DIR");
        const show_location = (forced == null or forced.?.len == 0) and !hasManagedPrefix(app);
        if (show_location) {
            app.openDialog("Install location", &oc_location_form);
        } else {
            openOneClickNextAfterLocation(app);
        }
    }

pub fn handleOneClickStep(app: anytype, form: *const Form) void {
        if (std.mem.eql(u8, form.action, "One-Click: Location")) {
            const raw = if (app.dlg_text_lens.len > 1) app.dlg_texts[1][0..app.dlg_text_lens[1]] else "";
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len > 0) {
                var chosen = std.mem.trimEnd(u8, trimmed, "/");
                // Python one-click appends a dedicated .AffinityLinux folder to
                // the chosen location; keep an already-named prefix as-is.
                if (chosen.len > 0 and !std.mem.eql(u8, chosen, app.install_dir) and
                    !std.mem.eql(u8, std.fs.path.basename(chosen), ".AffinityLinux"))
                {
                    chosen = std.fmt.allocPrint(app.alloc, "{s}/.AffinityLinux", .{chosen}) catch chosen;
                }
                if (chosen.len > 0 and !std.mem.eql(u8, chosen, app.install_dir)) {
                    app.install_dir = app.alloc.dupe(u8, chosen) catch return;
                    if (app.home) |h| {
                        const paths_mod = @import("../platform/paths.zig");
                        paths_mod.saveInstallLocation(app.alloc, app.io, h, app.install_dir) catch |err| {
                            var wbuf: [220]u8 = undefined;
                            if (std.fmt.bufPrint(&wbuf, "warning: could not save install location preference ({s})", .{@errorName(err)})) |m| app.logLine(m) else |_| {}
                        };
                    }
                    var lbuf: [300]u8 = undefined;
                    if (std.fmt.bufPrint(&lbuf, "Installing into {s}", .{app.install_dir})) |m| app.logLine(m) else |_| {}
                    app.doctor() catch {};
                }
            }
            app.dlg_form = null;
            app.dlg_focus_text = -1;
            openOneClickNextAfterLocation(app);
            return;
        }
        if (std.mem.eql(u8, form.action, "One-Click: Graphics")) {
            app.oc_gpu_enabled = app.dlg_sel[2] == 0;
            app.dlg_form = null;
            app.dlg_focus_text = -1;
            if (app.oc_gpu_enabled) {
                app.openDialog("GPU rendering backend", &oc_backend_form);
            } else {
                app.openDialog("Choose Wine Version", &oc_wine_form);
            }
            return;
        }
        if (std.mem.eql(u8, form.action, "One-Click: Backend")) {
            app.oc_backend = if (app.dlg_sel[1] == 1) "dxvk" else "vkd3d";
            app.dlg_form = null;
            app.dlg_focus_text = -1;
            app.openDialog("Choose Wine Version", &oc_wine_form);
            return;
        }
        if (std.mem.eql(u8, form.action, "One-Click: Wine")) {
            app.pending_wine_version = if (app.dlg_sel[1] == 1) "11.21" else "12.0";
            app.dlg_form = null;
            app.dlg_focus_text = -1;
            app.openDialog("Choose Affinity installer", &oc_installer_form);
            return;
        }
        if (std.mem.eql(u8, form.action, "One-Click: Installer")) {
            const source = app.dlg_sel[1];
            if (source == 2) {
                app.dlg_form = null;
                app.dlg_focus_text = -1;
                app.openKeptInstallerDialog(true);
                return;
            }
            app.dlg_form = null;
            app.dlg_focus_text = -1;
            if (source == 1) {
                app.openDialog("Choose the installer file", &oc_file_form);
            } else {
                app.pending_file = "";
                app.finishOneClickWizard();
            }
            return;
        }
        if (std.mem.eql(u8, form.action, "One-Click: File")) {
            const ti: usize = 1;
            if (ti >= app.dlg_text_lens.len or app.dlg_text_lens[ti] == 0) {
                app.logLine("Choose an installer file first.");
                return;
            }
            const val = app.dlg_texts[ti][0..app.dlg_text_lens[ti]];
            app.pending_file = app.alloc.dupe(u8, val) catch return;
            app.dlg_form = null;
            app.dlg_focus_text = -1;
            app.finishOneClickWizard();
            return;
        }
    }

pub fn submitNewInstall(app: anytype, form: *const Form) void {
        var name_val: []const u8 = "";
        var file_val: []const u8 = "";
        var use_old = false;
        var collision: usize = 0;
        var carry_pick: usize = 0;
        var file_idx: usize = 2;
        for (form.elems, 0..) |el, ei| {
            switch (el.kind) {
                .text => {
                    if (name_val.len == 0 and ei < app.dlg_texts.len) {
                        name_val = app.dlg_texts[ei][0..app.dlg_text_lens[ei]];
                    }
                },
                .file => {
                    file_idx = ei;
                    if (ei < app.dlg_texts.len) file_val = app.dlg_texts[ei][0..app.dlg_text_lens[ei]];
                },
                .checks => {
                    if (ei * 4 < app.dlg_checks.len) use_old = app.dlg_checks[ei * 4];
                },
                .radio => {
                    if (std.mem.eql(u8, el.text, "Settings")) {
                        carry_pick = app.dlg_sel[@min(ei, app.dlg_sel.len - 1)];
                    } else {
                        collision = app.dlg_sel[@min(ei, app.dlg_sel.len - 1)];
                    }
                },
                else => {},
            }
        }
        const ctx = app.uiCtx();
        const reg_mod = @import("../manager/registry.zig");
        var reg = reg_mod.Registry.init(&ctx, null) catch {
            app.logLine("Could not open the manager registry.");
            return;
        };
        defer reg.deinit();
        const raw_name = std.mem.trim(u8, name_val, " \t\r\n");
        if (raw_name.len == 0) {
            app.logLine("Give the prefix a name.");
            return;
        }
        const valid = reg_mod.validateName(raw_name) catch {
            app.logLine(reg_mod.whyNotName(app.alloc, raw_name));
            return;
        };
        // The file field is gated behind the older-version checkbox, like
        // Python's NewPrefixDialog: without the pin it is ignored outright.
        if (!use_old) file_val = "";
        if (use_old and file_val.len == 0) {
            app.logLine("Choose the kept installer file, or untick the older-version option.");
            return;
        }
        if (use_old) {
            const trimmed_file = std.mem.trim(u8, file_val, " \t\r\n");
            file_val = trimmed_file;
            const fst = std.Io.Dir.cwd().statFile(app.io, file_val, .{}) catch null;
            if (fst == null or fst.?.kind != .file) {
                app.logLine("The chosen installer file does not exist.");
                return;
            }
        }
        const path = reg_mod.pathFor(&ctx, valid, null) catch return;
        if (reg.byPath(path) catch null) |existing| {
            var buf: [260]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "{s} is already managed as {s}.", .{ path, existing.name })) |m| app.logLine(m) else |_| {}
            return;
        }
        if (ctx.exists(path)) {
            if (collision == 0) {
                var buf: [300]u8 = undefined;
                if (std.fmt.bufPrint(&buf, "{s} already exists — pick another name, use it anyway, or rename the existing one.", .{path})) |m| app.logLine(m) else |_| {}
                return;
            } else if (collision == 2) {
                const moved = reg_mod.renameAside(&ctx, path) catch |err| {
                    var buf: [200]u8 = undefined;
                    if (std.fmt.bufPrint(&buf, "Could not move the existing folder aside: {s}", .{@errorName(err)})) |m| app.logLine(m) else |_| {}
                    return;
                };
                var buf: [300]u8 = undefined;
                if (std.fmt.bufPrint(&buf, "Existing folder renamed aside to {s}", .{moved})) |m| app.logLine(m) else |_| {}
            }
        }
        const entry = reg.add(valid, path, .{
            .installer_file = if (file_val.len > 0) file_val else null,
        }) catch |err| {
            var buf: [200]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "Could not create the install: {s}", .{@errorName(err)})) |m| app.logLine(m) else |_| {}
            return;
        };
        var created_buf: [300]u8 = undefined;
        if (std.fmt.bufPrint(&created_buf, "Created {s} at {s}", .{ entry.name, entry.path })) |m| app.logLine(m) else |_| {}
        if (carry_pick == 1) {
            var paths: std.ArrayList([]const u8) = .empty;
            for (reg.entries.items) |re| {
                if (std.mem.eql(u8, re.name, entry.name)) continue;
                paths.append(app.alloc, re.path) catch {};
            }
            const found = manager_prefsseed.sources(&ctx, paths.items, entry.path) catch &.{};
            if (found.len > 0) {
                _ = reg.setCarry(entry.name, found[0].path) catch null;
                var cbuf: [360]u8 = undefined;
                if (std.fmt.bufPrint(&cbuf, "Settings will be copied from {s} after the install finishes", .{found[0].path})) |m| app.logLine(m) else |_| {}
            } else {
                app.logLine("No other managed install has settings to copy yet — starting with stock settings.");
            }
        }
        app.pending_file = if (use_old) app.dlg_texts[file_idx][0..app.dlg_text_lens[file_idx]] else "";
        app.pending_name = entry.name;
        app.pending_wine_version = "12.0";
        app.oc_gpu_enabled = true;
        app.oc_backend = "vkd3d";
        app.dlg_form = null;
        app.dlg_focus_text = -1;
        app.doctor() catch {};
        for (app.prefix_names, 0..) |pn, idx| {
            if (std.mem.eql(u8, pn, entry.name)) {
                app.sel_install = idx;
                break;
            }
        }
        app.writePrefixPref(".opencl_enabled", "1");
        app.writePrefixPref(".dxvk_vkd3d_preference", "vkd3d");
        app.runNamed("One-Click Install");
    }

pub fn writePrefixPref(app: anytype, name: []const u8, content: []const u8) void {
        const target_prefix = app.selectedPrefixPath();
        if (target_prefix.len == 0) return;
        const path = std.fmt.allocPrint(app.alloc, "{s}/{s}", .{ target_prefix, name }) catch return;
        defer app.alloc.free(path);
        if (std.fs.path.dirname(path)) |dir| std.Io.Dir.cwd().createDirPath(app.io, dir) catch {};
        const f = std.Io.Dir.cwd().createFile(app.io, path, .{ .truncate = true }) catch return;
        defer f.close(app.io);
        f.writeStreamingAll(app.io, content) catch {};
    }

pub fn finishOneClickWizard(app: anytype) void {
        // Persist the GPU/OpenCL answers the same way the Python installer
        // does (.opencl_enabled / .dxvk_vkd3d_preference), then run the plan.
        app.writePrefixPref(".opencl_enabled", if (app.oc_gpu_enabled) "1" else "0");
        if (app.oc_gpu_enabled) app.writePrefixPref(".dxvk_vkd3d_preference", app.oc_backend);
        var lbuf: [160]u8 = undefined;
        if (std.fmt.bufPrint(&lbuf, "One-Click: GPU rendering {s}{s}, Wine {s}{s}", .{
            if (app.oc_gpu_enabled) "on" else "off",
            if (app.oc_gpu_enabled) (if (std.mem.eql(u8, app.oc_backend, "dxvk")) " (DXVK)" else " (vkd3d)") else "",
            app.pending_wine_version,
            if (app.pending_file.len > 0) " · custom installer file" else "",
        })) |m| app.logLine(m) else |_| {}
        app.runNamed("One-Click Install");
    }

pub fn openDialog(app: anytype, title: []const u8, form: *const Form) void {
        const n = @min(title.len, app.dlg_title_buf.len - 1);
        @memcpy(app.dlg_title_buf[0..n], title[0..n]);
        app.dlg_title_len = n;
        app.dlg_sel = .{ 0, 0, 0, 0, 0, 0, 0, 0 };
        app.dlg_checks = @splat(false);
        app.dlg_text_lens = @splat(0);
        app.dlg_sliders = @splat(96);
        app.dlg_focus_text = -1;
        app.dlg_scroll = 0;
        app.dlg_scroll_max = 0;
        // A new dialog starts with fresh pending values; stale values from an
        // earlier Custom Install / kept-file run must not leak into the next task.
        app.pending_name = "";
        app.pending_file = "";
        app.pending_text2 = "";
        app.pending_checks = 0;
        app.pending_checks_valid = false;
        app.pending_select = 0;
        app.pending_switch = 0;
        app.dlg_form = form;
        if (std.mem.eql(u8, form.action, "Adjust")) {
            // Python reads the current LogPixels from the registry first so the
            // slider starts at the prefix's actual DPI.
            const pfx = app.selectedPrefixPath();
            if (pfx.len > 0) {
                const reg_mod = @import("../wine/reg.zig");
                if (reg_mod.readValue(app.alloc, app.io, pfx, "HKCU", "Control Panel\\Desktop", "LogPixels")) |v| {
                    switch (v) {
                        .dword => |d| if (d >= 96 and d <= 480) {
                            app.dlg_sliders[0] = d;
                        },
                        else => {},
                    }
                }
            }
        }
        if (std.mem.eql(u8, form.action, "Base Folder")) {
            const ctx = app.uiCtx();
            const base = @import("../manager/registry.zig").baseDir(&ctx) catch "";
            const tn = @min(base.len, app.dlg_texts[1].len);
            @memcpy(app.dlg_texts[1][0..tn], base[0..tn]);
            app.dlg_text_lens[1] = tn;
        } else if (std.mem.eql(u8, form.action, "Backup Location")) {
            const ctx = app.uiCtx();
            const loc = manager_backups.defaultLocation(&ctx) catch "";
            const tn = @min(loc.len, app.dlg_texts[1].len);
            @memcpy(app.dlg_texts[1][0..tn], loc[0..tn]);
            app.dlg_text_lens[1] = tn;
        } else if (std.mem.eql(u8, form.action, "Installer Script")) {
            const ctx = app.uiCtx();
            var cur: []const u8 = manager_settings.getString(&ctx, "installer_script") orelse "";
            if (cur.len == 0) {
                const info = @import("../manager/installer.zig").describe(&ctx, null) catch null;
                if (info) |i| cur = if (i.found and i.script.len > 0) i.script else "";
            }
            const tn = @min(cur.len, app.dlg_texts[1].len);
            @memcpy(app.dlg_texts[1][0..tn], cur[0..tn]);
            app.dlg_text_lens[1] = tn;
        } else if (std.mem.eql(u8, form.action, "Back Up")) {
            app.dlg_checks[3 * 4 + 1] = true; // include desktop files by default
        } else if (std.mem.eql(u8, form.action, "Manage Backups")) {
            app.dlg_checks[2 * 4 + 0] = true; // restore prefix
            app.dlg_checks[2 * 4 + 1] = true; // restore desktop files
        } else if (std.mem.eql(u8, form.action, "Rename / Move")) {
            const cur = app.selectedPrefixName();
            const tn = @min(cur.len, app.dlg_texts[0].len);
            @memcpy(app.dlg_texts[0][0..tn], cur[0..tn]);
            app.dlg_text_lens[0] = tn;
        } else if (std.mem.eql(u8, form.action, "Clean")) {
            for (0..@min(app.clean_count, app.dlg_checks.len)) |ci| {
                if ((app.clean_default_mask & (@as(u64, 1) << @intCast(ci))) != 0) app.dlg_checks[ci] = true;
            }
        } else if (std.mem.eql(u8, form.action, "One-Click: Location")) {
            const cur = app.install_dir;
            const tn2 = @min(cur.len, app.dlg_texts[1].len);
            @memcpy(app.dlg_texts[1][0..tn2], cur[0..tn2]);
            app.dlg_text_lens[1] = tn2;
        } else if (std.mem.eql(u8, form.action, "One-Click: Installer") or
            (std.mem.eql(u8, form.action, "Install") and app.pending_install_app.len == 0))
        {
            // Python defaults to the newest kept installer when one exists.
            const paths_mod = @import("../apps/install/paths.zig");
            const home = app.home orelse "";
            if (paths_mod.scanKeptInstallers(app.alloc, app.io, home, app.environ.block.view().slice)) |list| {
                if (list.len > 0) {
                    if (std.mem.eql(u8, form.action, "One-Click: Installer")) app.dlg_sel[1] = 2 else app.dlg_sel[0] = 2;
                }
            } else |_| {}
        }
        // Start with the first text/file field focused so typing and
        // Ctrl+V paste work immediately (notably Paste Link).
        for (form.elems, 0..) |el, ei| {
            if (el.kind == .text or el.kind == .file) {
                app.dlg_focus_text = @intCast(ei);
                break;
            }
        }
        app.resetCaretBlink();
    }

pub fn findForm(app: anytype, action: []const u8) ?*const Form {
        _ = app;
        for (&FORMS) |*f| {
            if (std.mem.eql(u8, f.action, action)) return f;
        }
        return null;
    }


fn shouldClearStalled(action: []const u8) bool {
    const actions = [_][]const u8{
        "One-Click Install", "New Install", "Install Packages", "Set Up Wine",
        "Install Components", "Install", "Update", "Custom Install",
        "Reinstall", "Repair",
    };
    for (actions) |a| {
        if (std.mem.eql(u8, action, a)) return true;
    }
    return false;
}

pub fn runNamed(app: anytype, name: []const u8) void {
        if (app.run_active) {
            app.logLine("Wait for the current task to finish, or cancel it.");
            return;
        }
        const n = @min(name.len, app.run_name.len);
        @memcpy(app.run_name[0..n], name[0..n]);
        app.run_name_len = n;
        app.run_progress = 0;
        app.run_step_frac = 0;
        app.run_elapsed = 0;
        app.run_waiting = false;
        app.task_log_cursor = 0;
        app.log_scroll = 0;
        app.prompt_active = false;
        // Build the plan for this run: real steps need a run context (where
        // to install, which Wine build), owned by a per-run arena.
        app.dropTaskArena();
        const arena = app.alloc.create(std.heap.ArenaAllocator) catch {
            app.logLine("could not start the task");
            return;
        };
        arena.* = std.heap.ArenaAllocator.init(app.alloc);
        const a = arena.allocator();
        const rc = a.create(provision.RunCtx) catch {
            arena.deinit();
            app.alloc.destroy(arena);
            app.logLine("could not start the task");
            return;
        };
        const dup = struct {
            fn s(alloc: std.mem.Allocator, v: []const u8) []const u8 {
                return alloc.dupe(u8, v) catch "";
            }
        };
        // Only an entry in the manager registry owns the host entries; an
        // auto-detected unmanaged prefix (e.g. ~/.AffinityLinux with no
        // registry yet) is still a standalone install and writes its own.
        const selected_path = app.selectedPrefixPath();
        const selected_managed = blk: {
            const sel_ctx = app.uiCtx();
            var sel_reg = @import("../manager/registry.zig").Registry.init(&sel_ctx, null) catch break :blk false;
            defer sel_reg.deinit();
            if (sel_reg.byPath(selected_path) catch null) |_| break :blk true;
            break :blk false;
        };
        rc.* = .{
            .prefix_path = dup.s(a, selected_path),
            .home = dup.s(a, app.home orelse ""),
            .dpi = app.pending_dpi,
            .wine_version = dup.s(a, app.pending_wine_version),
            .dialog_name = dup.s(a, app.pending_name),
            .dialog_file = dup.s(a, app.pending_file),
            .dialog_text2 = dup.s(a, app.pending_text2),
            .dialog_option = app.pending_switch,
            .dialog_select = app.pending_select,
            .renderer_override = app.pending_renderer,
            .dialog_checks = app.pending_checks,
            .dialog_checks_valid = app.pending_checks_valid,
            .manager_name = dup.s(a, app.selectedPrefixName()),
            .manager_prefix = dup.s(a, app.selectedPrefixPath()),
            // A manager-managed prefix leaves the fixed host entries to the
            // manager's Default/Menu actions (Python hosted manages_host_entries).
            .write_host_entries = !selected_managed,
            .environ_entries = app.environ.block.view().slice,
        };
        // "Install Photo" / "Update Publisher" — the plan runs for that app
        const split = plans_mod.splitActionApp(name);
        rc.app_code = split.app_code;
        rc.retry_all_components = std.mem.eql(u8, split.action, "Install Components");
        app.pending_renderer = null;
        // Hosted installer `_clear_stalled_wine` for operations that can be
        // blocked by a wedged helper in the target prefix (never for tool
        // openers/launchers, which would disturb a running session).
        if (shouldClearStalled(split.action)) {
            const proc_mod = @import("../platform/proc.zig");
            const target = app.selectedPrefixPath();
            if (target.len > 0) {
                if (proc_mod.killStalledWineProcesses(app.alloc, app.io, target)) |lines| {
                    for (lines) |ln| app.logLine(ln);
                } else |_| {}
            }
        }
        const built: ?[]task_mod.Step = plans_mod.build(a, split.action, rc) catch null;
        const steps: []const task_mod.Step = built orelse plans_mod.forActionOrDefault(split.action);
        const t = task_mod.Task.init(app.alloc, app.io, name, steps) catch {
            app.logLine("could not start the task");
            return;
        };
        if (@import("../platform/paths.zig").envValue(a, app.environ.block.view().slice, "AFFINITY_STALL_TIMEOUT")) |raw| {
            if (std.fmt.parseInt(u32, std.mem.trim(u8, raw, " \t\r\n"), 10)) |secs| {
                if (secs > 0) t.stall_override_secs = secs;
            } else |_| {}
        }
        // In-process operation lock (port of oplock.py): one operation at a
        // time across prefixes, released when the task ends or the app quits.
        {
            const tp = app.selectedPrefixPath();
            app.op_lock_prefix_len = @min(tp.len, app.op_lock_prefix_buf.len);
            @memcpy(app.op_lock_prefix_buf[0..app.op_lock_prefix_len], tp[0..app.op_lock_prefix_len]);
            const ln = @min(name.len, app.op_lock_label_buf.len);
            @memcpy(app.op_lock_label_buf[0..ln], name[0..ln]);
            app.op_lock_label_len = ln;
            _ = app.op_lock.hold(
                app.op_lock_prefix_buf[0..app.op_lock_prefix_len],
                app.op_lock_label_buf[0..app.op_lock_label_len],
                "manager",
                null,
                null,
            ) catch {
                t.deinit();
                app.dropTaskArena();
                app.logLine("Another operation is already running — wait for it or release the lock.");
                return;
            };
        }
        app.task = t;
        t.spawn() catch {
            _ = app.op_lock.release(null);
            app.task = null;
            t.deinit();
            app.dropTaskArena();
            app.logLine("could not start the task");
            return;
        };
        app.task_arena = arena;
        app.task_steps = built;
        t.run_ctx = rc;
        app.run_active = true;
        app.markOperationStart(app.selectedPrefixName(), name);
        var buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "{s} started", .{name}) catch "started";
        app.logLine(msg);
        var sbuf: [120]u8 = undefined;
        app.status = app.copyStatus(std.fmt.bufPrint(&sbuf, "{s}…", .{name}) catch name);
    }

/// Python `cancel_operation`: confirm before cancelling a running task, since
/// it may leave an install half done.
pub fn requestCancelTask(app: anytype) void {
    if (!app.run_active) {
        app.logLine("No task is running.");
        return;
    }
    const op = app.runName();
    const text = std.fmt.bufPrint(&app.cancel_confirm_text,
        "Are you sure you want to cancel the current operation?\n\nOperation: {s}\n\nNote: This may leave the installation in an incomplete state.",
        .{op}) catch "Are you sure you want to cancel the current operation?";
    app.cancel_confirm_elems[0] = E(.p, text, &.{});
    app.cancel_confirm_form = .{
        .action = "Cancel Task Confirm",
        .confirm_label = "Yes, cancel",
        .confirm_danger = true,
        .elems = &app.cancel_confirm_elems,
    };
    app.openDialog("Cancel Operation", &app.cancel_confirm_form);
}

pub fn doCancelTask(app: anytype) void {
    if (app.task) |t| t.cancel();
    app.logLine("cancelling…");
    app.status = app.copyStatus("Cancelling…");
}

pub fn stopRun(app: anytype, msg: []const u8) void {
        app.run_active = false;
        app.status = msg;
        app.logLine(msg);
    }

/// After a task completes on a manager-managed prefix: copy remembered
/// settings (`carry_from`, Python `_maybe_offer_carry`), and make the prefix
/// the Default when no fixed menu entry exists yet (`_default_if_none`).
pub fn maybeAfterDone(app: anytype) void {
    const name = app.selectedPrefixName();
    if (name.len == 0) return;
    const ctx = app.uiCtx();
    const reg_mod = @import("../manager/registry.zig");
    var reg = reg_mod.Registry.init(&ctx, null) catch return;
    defer reg.deinit();
    const entry = reg.byName(name) orelse return;
    if (entry.carry_from) |src| {
        const prefsseed = @import("../manager/prefsseed.zig");
        const probe = @import("../manager/probe.zig");
        if (app.run_active) return;
        if (!prefsseed.isInitialised(&ctx, entry.path)) {
            var wbuf: [360]u8 = undefined;
            if (std.fmt.bufPrint(&wbuf, "Settings copy from {s}: waiting for Wine to set the prefix up", .{src})) |m| app.logLine(m) else |_| {}
            return;
        }
        const exe = std.fmt.allocPrint(app.alloc, "{s}/drive_c/Program Files/Affinity/Affinity/Affinity.exe", .{entry.path}) catch return;
        defer app.alloc.free(exe);
        if (std.Io.Dir.cwd().access(app.io, exe, .{})) |_| {} else |_| {
            var wbuf: [360]u8 = undefined;
            if (std.fmt.bufPrint(&wbuf, "Settings copy from {s}: waiting for Affinity to be installed", .{src})) |m| app.logLine(m) else |_| {}
            return;
        }
        if (probe.runningPids(&ctx, entry.path)) |pids| {
            defer if (pids.len > 0) ctx.alloc.free(pids);
            if (pids.len > 0) {
                var wbuf: [360]u8 = undefined;
                if (std.fmt.bufPrint(&wbuf, "Settings copy from {s}: waiting for Affinity to be closed there", .{src})) |m| app.logLine(m) else |_| {}
                return;
            }
        } else |_| {}
        const dup = app.alloc.dupe(u8, src) catch return;
        // Python opens CarrySettingsDialog with the remembered source
        // preselected and Replace checked, plus per-drive-letter choices.
        app.openCarrySettingsDialog(dup);
        var buf: [360]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "Settings are ready to copy from {s}", .{src})) |m| app.logLine(m) else |_| {}
        return;
    }
    // _default_if_none: only when no fixed Affinity menu entry exists at all
    const home = app.home orelse return;
    const main = std.fmt.allocPrint(app.alloc, "{s}/.local/share/applications/Affinity.desktop", .{home}) catch return;
    defer app.alloc.free(main);
    const aff = std.fmt.allocPrint(app.alloc, "{s}/drive_c/Program Files/Affinity/Affinity/Affinity.exe", .{entry.path}) catch return;
    defer app.alloc.free(aff);
    if (std.Io.Dir.cwd().access(app.io, main, .{})) |_| {} else |_| {
        if (std.Io.Dir.cwd().access(app.io, aff, .{})) |_| {} else |_| return;
        app.logLine("No Default menu entry exists yet — making this install the Default");
        app.runNamed("Make Default");
        return;
    }
    // hosted _offer_default: after an install on a managed prefix that is not
    // the Default yet, offer to make it one.
    const rn = app.runName();
    const installed = std.mem.eql(u8, rn, "Install") or std.mem.startsWith(u8, rn, "Install ") or
        std.mem.eql(u8, rn, "One-Click Install") or std.mem.eql(u8, rn, "New Install") or
        std.mem.eql(u8, rn, "Custom Install");
    if (!installed) return;
    const defaultentry = @import("../manager/defaultentry.zig");
    const cur = defaultentry.current(&ctx);
    if (cur) |c| {
        if (std.mem.eql(u8, c, name)) return;
    }
    _ = defaultentry.plan(&ctx, name, entry.path) catch return;
    app.openDialog("Make Default?", &default_offer_form);
}
