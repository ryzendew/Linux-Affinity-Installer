//! Row action dispatch (replaces the former inline handleAction in app.zig).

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




pub fn handleAction(app: anytype, label: []const u8, row_title: []const u8) void {
        // special local actions
        if (std.mem.eql(u8, label, "Donate")) {
            app.openDialog("Support This Project", &donate_form);
            return;
        }
        if (std.mem.eql(u8, label, "Check Again")) {
            app.doctor() catch {};
            app.logLine("Check Again finished");
            app.status = "Checked just now";
            return;
        }
        if (std.mem.eql(u8, label, "Detect Again")) {
            app.doctor() catch {};
            app.logLine("Detect Again finished");
            var gbuf: [200]u8 = undefined;
            if (std.fmt.bufPrint(&gbuf, "   {s}", .{app.gpu_info[0..app.gpu_info_len]})) |g| app.logLine(g) else |_| {}
            app.status = "Checked just now";
            return;
        }
        if (std.mem.eql(u8, label, "Copy Report")) {
            app.logLine("== system report ==");
            var b1: [128]u8 = undefined;
            if (std.fmt.bufPrint(&b1, "   distro: {s}", .{app.info.distro.pretty_name})) |m| app.logLine(m) else |_| {}
            var b2: [160]u8 = undefined;
            if (std.fmt.bufPrint(&b2, "   kernel: {s} · session: {s}", .{ app.info.kernel, app.info.session })) |m| app.logLine(m) else |_| {}
            var b3: [200]u8 = undefined;
            if (std.fmt.bufPrint(&b3, "   gpu: {s}", .{app.gpu_info[0..app.gpu_info_len]})) |m| app.logLine(m) else |_| {}
            app.logLine("   (full report in the log)");
            return;
        }
        if (std.mem.eql(u8, label, "Smaller")) {
            if (app.text_size > 8) app.text_size -= 1;
            app.saveUiPrefs();
            return;
        }
        if (std.mem.eql(u8, label, "Larger")) {
            if (app.text_size < 20) app.text_size += 1;
            app.saveUiPrefs();
            return;
        }
        if (std.mem.eql(u8, label, "Reset Text")) {
            app.text_size = 11;
            app.saveUiPrefs();
            return;
        }
        if (std.mem.eql(u8, label, "View Host")) {
            pages.refreshHostArtifacts(app);
            app.page = .host;
            return;
        }
        if (std.mem.eql(u8, label, "Refresh Host")) {
            app.doctor() catch {};
            pages.refreshHostArtifacts(app);
            app.logLine("Host files refreshed");
            app.status = "Host files refreshed";
            return;
        }
        if (std.mem.eql(u8, label, "Open Applications")) {
            const ctx = app.uiCtx();
            if (manager_hoststate.applicationsDir(&ctx)) |dir| app.openFolderPath(dir) else |_| {}
            return;
        }
        if (app.page == .host and (std.mem.eql(u8, label, "Open") or std.mem.eql(u8, label, "Open Folder") or std.mem.eql(u8, label, "Delete"))) {
            var found: ?manager_hoststate.Artifact = null;
            for (app.host_artifacts) |art| {
                if (std.mem.eql(u8, art.detail, row_title)) {
                    found = art;
                    break;
                }
            }
            const art = found orelse {
                app.logLine("That host file is no longer in the list.");
                return;
            };
            const art_path = art.path orelse {
                app.logLine("This item is not a file on disk.");
                return;
            };
            if (std.mem.eql(u8, label, "Delete")) {
                const ctx = app.uiCtx();
                const force = art.owner != .ours;
                const kept = manager_hoststate.delete(&ctx, &art, force) catch |err| {
                    var buf: [200]u8 = undefined;
                    if (std.fmt.bufPrint(&buf, "Could not remove {s}: {s}", .{ art_path, @errorName(err) })) |m| app.logLine(m) else |_| {}
                    return;
                };
                if (kept) |k| {
                    var buf: [400]u8 = undefined;
                    if (std.fmt.bufPrint(&buf, "Removed {s} (kept a copy at {s})", .{ art_path, k })) |m| app.logLine(m) else |_| {}
                } else {
                    var buf: [320]u8 = undefined;
                    if (std.fmt.bufPrint(&buf, "{s} was already gone", .{art_path})) |m| app.logLine(m) else |_| {}
                }
                app.doctor() catch {};
                return;
            }
            if (std.mem.eql(u8, label, "Open Folder")) {
                app.openFolderPath(std.fs.path.dirname(art_path) orelse art_path);
            } else {
                app.openFolderPath(art_path);
            }
            return;
        }
        if (std.mem.eql(u8, label, "Refresh")) {
            app.doctor() catch {};
            app.logLine("Refreshed the prefix list");
            app.status = "Refreshed";
            return;
        }
        if (std.mem.eql(u8, label, "Choose")) {
            app.openChooseDialog();
            return;
        }
        if (std.mem.eql(u8, label, "Commands")) {
            app.openCommandsDialog();
            return;
        }
        if (std.mem.eql(u8, label, "Find Installs")) {
            app.openFindDialog();
            return;
        }
        if (std.mem.eql(u8, label, "Check Fonts")) {
            // Manager refuses font repair unless nothing is running in the
            // prefix: Wine reads fonts at startup and a second Wine against a
            // live prefix can disagree with the one already serving it.
            const pfx = app.selectedPrefixPath();
            if (pfx.len > 0) {
                const ctx = app.uiCtx();
                if (@import("../manager/liveness.zig").scan(&ctx, pfx, "/proc")) |act| {
                    if (!std.mem.eql(u8, act.state(), @import("../manager/liveness.zig").QUIET)) {
                        if (act.summary(app.alloc)) |msg| {
                            var buf: [520]u8 = undefined;
                            if (std.fmt.bufPrint(&buf, "{s} Close Affinity and end leftovers before checking fonts.", .{msg})) |m| app.logLine(m) else |_| {}
                        } else |_| {}
                        app.status = app.copyStatus("Close Affinity first");
                        return;
                    }
                } else |_| {}
            }
        }
        if (std.mem.eql(u8, label, "Clone")) {
            app.openCloneDialog();
            return;
        }
        if (std.mem.eql(u8, label, "Clean")) {
            app.openCleanDialog();
            return;
        }
        if (std.mem.eql(u8, label, "Copy Settings")) {
            app.openCopySettingsDialog();
            return;
        }
        if (std.mem.eql(u8, label, "Uninstall")) {
            app.openUninstallDialog();
            return;
        }
        if (std.mem.eql(u8, label, "Browse Base")) {
            if (app.findForm("Base Folder")) |f| app.openDialog("Settings — Base folder", f);
            return;
        }
        if (std.mem.eql(u8, label, "Browse Backups")) {
            if (app.findForm("Backup Location")) |f| app.openDialog("Settings — Backup location", f);
            return;
        }
        if (std.mem.eql(u8, label, "Browse Installer")) {
            if (app.findForm("Installer Script")) |f| app.openDialog("Settings — Installer script", f);
            return;
        }
        if (std.mem.eql(u8, label, "View Thanks")) {
            app.openDialog("Special Thanks", app.findForm("View Thanks") orelse &donate_form);
            return;
        }
        if (std.mem.eql(u8, label, "Show")) {
            app.page = .activity;
            if (app.run_active) {
                var buf: [160]u8 = undefined;
                if (std.fmt.bufPrint(&buf, "Running now: {s}", .{app.runName()})) |m| app.logLine(m) else |_| {}
            } else {
                app.logLine("No operation is running.");
            }
            return;
        }
        if (std.mem.eql(u8, label, "Prefix Log")) {
            app.log_show_prefix = true;
            app.reloadPrefixLog();
            if (app.prefix_log.items.len == 0) {
                app.logLine("No operations have been recorded for this prefix yet.");
            }
            return;
        }
        if (std.mem.eql(u8, label, "App Log")) {
            app.log_show_prefix = false;
            return;
        }
        if (std.mem.eql(u8, label, "Cancel Task")) {
            app.requestCancelTask();
            return;
        }
        if (std.mem.eql(u8, label, "Copy Log")) {
            app.copyLogToClipboard();
            app.logLine("Log copied to the clipboard");
            app.status = "Log copied";
            return;
        }
        if (std.mem.eql(u8, label, "Clear Log")) {
            if (app.log_show_prefix) {
                app.prefix_log.clearRetainingCapacity();
                app.logLine("Prefix log view cleared (the file is kept).");
            } else {
                app.log.clearRetainingCapacity();
                app.logLine("Log cleared.");
            }
            app.status = "Log cleared";
            return;
        }
        if (std.mem.eql(u8, label, "Exit")) {
            app.openDialog("Exit", app.findForm("Exit") orelse &donate_form);
            return;
        }
        // Update on "Installed apps" row becomes the Update apps dialog
        if (std.mem.eql(u8, label, "Update") and std.mem.eql(u8, row_title, "Installed apps")) {
            app.openDialog("Update apps", app.findForm("Update") orelse &donate_form);
            return;
        }
        if (std.mem.eql(u8, label, "New Install")) {
            app.openNewInstallDialog();
            return;
        }
        if (std.mem.eql(u8, label, "Choose File")) {
            app.openDialog("Install from a file", app.findForm("Custom Install") orelse &donate_form);
            return;
        }
        if (std.mem.eql(u8, label, "One-Click Install")) {
            app.startOneClickWizard();
            return;
        }
        // "Update Wine Version" in Troubleshooting uses switch_wine_version
        // with fixes, i.e. the same Switch plan (not Update Affinity apps).
        if (std.mem.eql(u8, label, "Update") and std.mem.eql(u8, row_title, "Wine version")) {
            if (app.findForm("Switch Wine Version")) |f| app.openDialog("Update Wine Version", f);
            return;
        }
        if (std.mem.eql(u8, label, "Switch")) {
            if (app.findForm("Switch Wine Version")) |f| app.openDialog("Switch Wine Version", f);
            return;
        }
        if (std.mem.eql(u8, label, "Set Windows 11 + Renderer")) {
            if (app.findForm(label)) |f| app.openDialog("Select Renderer", f);
            return;
        }
        // per-app installs open the same source dialog (Download / own file /
        // kept installer) as the hero, then run "Install <app>" so the plan
        // targets that app's exe and desktop entry.
        if (std.mem.eql(u8, label, "Install") and row_title.len > 0 and
            !std.mem.eql(u8, row_title, "Affinity v3"))
        {
            if (@import("../core/plans.zig").appCodeFromLabel(row_title)) |code| {
                if (!std.mem.eql(u8, code, "Add")) {
                    app.pending_install_app = app.alloc.dupe(u8, row_title) catch row_title;
                    if (app.findForm("Install")) |f| {
                        var buf: [128]u8 = undefined;
                        const title = std.fmt.bufPrint(&buf, "Install: {s}", .{row_title}) catch "Install";
                        app.openDialog(title, f);
                    }
                    return;
                }
            }
        }
        if (std.mem.eql(u8, label, "Install")) app.pending_install_app = "";
        if (app.findForm(label)) |f| {
            var buf: [128]u8 = undefined;
            const title = if (std.mem.eql(u8, label, "Uninstall") and std.mem.eql(u8, row_title, "Uninstall Affinity"))
                "Uninstall Affinity"
            else if (row_title.len > 0)
                std.fmt.bufPrint(&buf, "{s}: {s}", .{ label, row_title }) catch label
            else
                label;
            app.openDialog(title, f);
            return;
        }
        // Everything else is an action name the plan registry knows (the
        // row title is context for the log, not part of the action name).
        app.runNamed(label);
    }
