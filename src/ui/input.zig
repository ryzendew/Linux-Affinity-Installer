//! Input handling: mouse/keyboard dispatch, hit testing, and action ID routing.

const std = @import("std");
const x11 = @import("x11sw.zig");
const theme = @import("theme.zig");
const types = @import("types.zig");
const forms = @import("forms.zig");
const dialogs = @import("dialogs.zig");
const task_mod = @import("../core/task.zig");
const plans_mod = @import("../core/plans.zig");
const manager_commands = @import("../manager/commands.zig");
const manager_oplock = @import("../manager/oplock.zig");
const platform_actions = @import("platform_actions.zig");

const Action = forms.Action;
const Form = forms.Form;
const Elem = forms.Elem;
const ElemKind = forms.ElemKind;
const RowSpec = forms.RowSpec;
const donate_form = forms.donate_form;
const first_run_form = forms.first_run_form;
const manager_settings_mod = @import("../manager/settings.zig");
const ColCard = forms.ColCard;
const Page = types.Page;
const PAGE_NAMES = types.PAGE_NAMES;
const rgb = theme.rgb;
const pal = theme.pal;
const F_REG = theme.F_REG;
const F_BOLD13 = theme.F_BOLD13;

const ID_PAGE0 = @import("ids.zig").ID_PAGE0;
const ID_DONATE = @import("ids.zig").ID_DONATE;
const ID_NEW_INSTALL = @import("ids.zig").ID_NEW_INSTALL;
const ID_ONE_CLICK = @import("ids.zig").ID_ONE_CLICK;
const ID_ACTION0 = @import("ids.zig").ID_ACTION0;
const ID_SEG0 = @import("ids.zig").ID_SEG0;
const ID_CHECK0 = @import("ids.zig").ID_CHECK0;
const ID_DLG_ELEM0 = @import("ids.zig").ID_DLG_ELEM0;
const ID_DLG_CANCEL = @import("ids.zig").ID_DLG_CANCEL;
const ID_DLG_OK = @import("ids.zig").ID_DLG_OK;
const ID_TXT_PLUS = @import("ids.zig").ID_TXT_PLUS;
const ID_TXT_RESET = @import("ids.zig").ID_TXT_RESET;
const ID_TXT_MINUS = @import("ids.zig").ID_TXT_MINUS;
const ID_DLG_OB0 = @import("ids.zig").ID_DLG_OB0;
const ID_DLG_BROWSE0 = @import("ids.zig").ID_DLG_BROWSE0;
const ID_DLG_SLIDER0 = @import("ids.zig").ID_DLG_SLIDER0;
const ID_DLG_TEXT0 = @import("ids.zig").ID_DLG_TEXT0;
const ID_INST0 = @import("ids.zig").ID_INST0;
const ID_THEME_SEL = @import("ids.zig").ID_THEME_SEL;
const ID_THEME_OPT0 = @import("ids.zig").ID_THEME_OPT0;
const ID_CLOSE_WIN = @import("ids.zig").ID_CLOSE_WIN;
const ID_MIN_WIN = @import("ids.zig").ID_MIN_WIN;
const ID_MAX_WIN = @import("ids.zig").ID_MAX_WIN;
const ID_PROMPT0 = @import("ids.zig").ID_PROMPT0;
const ID_PROMPT_OK = @import("ids.zig").ID_PROMPT_OK;
const ID_PROMPT_CANCEL = @import("ids.zig").ID_PROMPT_CANCEL;

pub fn processInput(app: anytype, input: *const x11.Input) bool {
        var changed = input.wheel != 0 or input.clicked or input.resized or input.text_len > 0 or input.key_backspace or input.key_enter;
        if (app.prompt_active) {
            changed = true;
            if (input.key_escape) {
                app.cancelPrompt();
            } else if (app.prompt_kind == .question) {
                if (input.text_len > 0) {
                    const ch = input.text_buf[0];
                    if (ch >= '1' and ch < '1' + app.prompt_n_choices) app.prompt_sel = ch - '1';
                }
                if (input.key_enter and app.prompt_n_choices > 0) {
                    const idx: usize = if (app.prompt_sel < app.prompt_n_choices) app.prompt_sel else 0;
                    const ans = app.prompt_choices[idx][0..app.prompt_choice_lens[idx]];
                    app.submitPrompt(ans);
                }
            } else {
                var edited = false;
                if (input.key_backspace) {
                    app.prompt_input_len -|= 1;
                    edited = true;
                }
                if (input.text_len > 0 and app.prompt_input_len < app.prompt_input.len) {
                    const n = @min(input.text_len, app.prompt_input.len - app.prompt_input_len);
                    if (n > 0) {
                        @memcpy(app.prompt_input[app.prompt_input_len..][0..n], input.text_buf[0..n]);
                        app.prompt_input_len += n;
                        edited = true;
                    }
                }
                if (edited) app.resetCaretBlink();
                if (input.key_enter) app.submitPrompt(app.prompt_input[0..app.prompt_input_len]);
            }
        } else if (input.key_escape and app.dlg_form != null) {
            app.dlg_form = null;
            app.dlg_focus_text = -1;
            changed = true;
        } else if (app.dlg_form != null and app.dlg_focus_text >= 0) {
            const ti: usize = @intCast(app.dlg_focus_text);
            if (ti < app.dlg_texts.len) {
                var edited = false;
                if (input.key_backspace and app.dlg_text_lens[ti] > 0) {
                    app.dlg_text_lens[ti] -= 1;
                    while (app.dlg_text_lens[ti] > 0 and (app.dlg_texts[ti][app.dlg_text_lens[ti]] & 0xc0) == 0x80) app.dlg_text_lens[ti] -= 1;
                    edited = true;
                }
                if (input.text_len > 0 and app.dlg_text_lens[ti] < app.dlg_texts[ti].len) {
                    const n = @min(input.text_len, app.dlg_texts[ti].len - app.dlg_text_lens[ti]);
                    if (n > 0) {
                        @memcpy(app.dlg_texts[ti][app.dlg_text_lens[ti]..][0..n], input.text_buf[0..n]);
                        app.dlg_text_lens[ti] += n;
                        edited = true;
                    }
                }
                if (edited) app.resetCaretBlink();
                if (std.mem.eql(u8, app.dlg_form.?.action, "New Install")) app.refreshNewInstallInfo();
                if (input.key_enter) activate(app, ID_DLG_OK);
            }
            changed = true;
        }
        if (input.wheel != 0) {
            if (app.dlg_form != null) {
                // tall modal: wheel scrolls the dialog body (positive = up)
                const step: f64 = 48.0;
                app.dlg_scroll = std.math.clamp(app.dlg_scroll - @as(f64, @floatCast(input.wheel)) * step, 0, app.dlg_scroll_max);
            } else if (app.inRect(app.log_rect[0], app.log_rect[1], app.log_rect[2], app.log_rect[3])) {
                // over the log pane: read back into history; at 0 it follows
                // the tail again
                const step: usize = 3;
                if (input.wheel > 0) {
                    app.log_scroll += step;
                } else {
                    app.log_scroll -|= step;
                }
            } else if (!app.prompt_active) {
                // over the page: scroll the card content (positive wheel = up)
                const pi = @intFromEnum(app.page);
                app.scroll[pi] = @max(0, app.scroll[pi] - input.wheel * 64.0);
            }
            changed = true;
        }
        if (input.clicked) {
            // clicks land on release; require the press to have started inside too
            const mx = input.mouse_x;
            const my = input.mouse_y;
            const px = input.press_x;
            const py = input.press_y;
            var i: usize = app.hit_count;
            while (i > 0) {
                i -= 1;
                const h = app.hits[i];
                if (app.prompt_active and h.id < ID_PROMPT0) continue;
                if (mx >= h.x and mx <= h.x + h.w and my >= h.y and my <= h.y + h.h and
                    px >= h.x and px <= h.x + h.w and py >= h.y and py <= h.y + h.h)
                {
                    activate(app, h.id);
                    changed = true;
                    break;
                }
            }
        }
        app.hit_count = 0;
        return changed;
    }

pub fn actionAt(app: anytype, id: u32) ?Action {
        if (id >= ID_ACTION0 and id < ID_SEG0) {
            const idx = id - ID_ACTION0;
            if (idx < app.action_count) return app.actions[idx];
        }
        return null;
    }

pub fn activate(app: anytype, id: u32) void {
        if (id >= ID_DLG_TEXT0 and id < ID_DLG_TEXT0 + 8) {
            const ti: usize = id - ID_DLG_TEXT0;
            if (app.dlg_form) |f| {
                if (std.mem.eql(u8, f.action, "New Install") and ti == 4 and
                    !(app.dlg_checks.len > 3 * 4 and app.dlg_checks[3 * 4 + 0]))
                {
                    app.logLine("Tick 'Install an older version of Affinity, from an installer you kept' first.");
                    return;
                }
            }
            app.dlg_focus_text = @intCast(id - ID_DLG_TEXT0);
            app.resetCaretBlink();
            return;
        }
        if (id >= ID_PROMPT0 and id < ID_PROMPT0 + 4) {
            const i: u8 = @intCast(id - ID_PROMPT0);
            if (i < app.prompt_n_choices) app.prompt_sel = i;
            return;
        }
        if (id == ID_PROMPT_OK) {
            if (app.prompt_kind == .question) {
                const idx: usize = if (app.prompt_sel < app.prompt_n_choices) app.prompt_sel else 0;
                if (app.prompt_n_choices == 0) return;
                const ans = app.prompt_choices[idx][0..app.prompt_choice_lens[idx]];
                app.submitPrompt(ans);
            } else {
                app.submitPrompt(app.prompt_input[0..app.prompt_input_len]);
            }
            return;
        }
        if (id == ID_PROMPT_CANCEL) {
            app.cancelPrompt();
            return;
        }
        if (id >= ID_PAGE0 and id < ID_PAGE0 + PAGE_NAMES.len) {
            app.page = @enumFromInt(@as(u4, @intCast(id - ID_PAGE0)));
            return;
        }
        switch (id) {
            ID_DONATE => {
                app.openDialog("Support This Project", &donate_form);
                return;
            },
            ID_CLOSE_WIN => {
                // Closing during a running task asks first (Python closeEvent).
                if (app.run_active and app.dlg_form == null) {
                    if (app.findForm("Exit")) |f| app.openDialog("Exit", f);
                    return;
                }
                app.window_cmd = .close;
                app.quit = true;
                return;
            },
            ID_MIN_WIN => {
                app.window_cmd = .minimize;
                return;
            },
            ID_MAX_WIN => {
                app.window_cmd = .toggle_maximize;
                return;
            },
            ID_NEW_INSTALL => {
                app.openNewInstallDialog();
                return;
            },
            ID_ONE_CLICK => {
                app.startOneClickWizard();
                return;
            },
            ID_TXT_MINUS => {
                if (app.text_size > 8) app.text_size -= 1;
                app.saveUiPrefs();
                return;
            },
            ID_TXT_RESET => {
                app.text_size = 11;
                app.saveUiPrefs();
                return;
            },
            ID_TXT_PLUS => {
                if (app.text_size < 20) app.text_size += 1;
                app.saveUiPrefs();
                return;
            },
            ID_DLG_CANCEL => {
                if (app.dlg_form) |f| {
                    if (std.mem.eql(u8, f.action, "Install") or std.mem.eql(u8, f.action, "Kept Installer")) app.pending_install_app = "";
                    app.dlg_form = null;
                } else if (app.run_active) {
                    // the footer's Cancel button: confirm before cancelling
                    app.requestCancelTask();
                }
                return;
            },
            ID_DLG_OK => {
                const form = app.dlg_form orelse return;
                if (form.danger) {
                    const base = dialogs.firstCheckBase(app, form);
                    if (!app.dlg_checks[@min(base, app.dlg_checks.len - 1)]) return;
                }
                if (form.single_action) {
                    app.dlg_form = null;
                    app.dlg_focus_text = -1;
                    return;
                }
                if (std.mem.eql(u8, form.action, "Manage Backups")) {
                    const act = app.dlg_sel[1];
                    if ((act == 0 or act == 3) and !(3 * 4 < app.dlg_checks.len and app.dlg_checks[3 * 4])) {
                        app.logLine("Tick the confirmation box to restore or delete a backup.");
                        return;
                    }
                }
                if (std.mem.eql(u8, form.action, "Snapshots")) {
                    const act = app.dlg_sel[1];
                    if ((act == 1 or act == 2) and !(3 * 4 < app.dlg_checks.len and app.dlg_checks[3 * 4])) {
                        app.logLine("Tick the confirmation box to restore or delete a snapshot.");
                        return;
                    }
                }
                if (std.mem.eql(u8, form.action, "Exit")) {
                    app.quit = true;
                    return;
                }
                if (std.mem.eql(u8, form.action, "New Install")) {
                    app.submitNewInstall(form);
                    return;
                }
                if (std.mem.eql(u8, form.action, "Cancel Task Confirm")) {
                    app.dlg_form = null;
                    app.dlg_focus_text = -1;
                    app.doCancelTask();
                    return;
                }
                if (std.mem.eql(u8, form.action, "Switch Wine Version")) {
                    app.dlg_form = null;
                    app.dlg_focus_text = -1;
                    if (app.findForm("Switch")) |f| app.openDialog("Choose Wine Version", f);
                    return;
                }
                if (std.mem.eql(u8, form.action, "Set Windows 11 + Renderer")) {
                    var radix: usize = 1;
                    for (form.elems, 0..) |el, ei| {
                        if (el.kind == .radio) {
                            radix = ei;
                            break;
                        }
                    }
                    const choice = @min(app.dlg_sel[@min(radix, app.dlg_sel.len - 1)], 2);
                    app.pending_renderer = @intCast(choice);
                    app.seg_graphics = choice;
                    app.dlg_form = null;
                    app.dlg_focus_text = -1;
                    app.runNamed("Set Windows 11 + Renderer");
                    return;
                }
                if (std.mem.eql(u8, form.action, "First Run")) {
                    app.submitFirstRun();
                    return;
                }
                if (std.mem.eql(u8, form.action, "First Run Pick")) {
                    if (app.first_pick_count == 0) return;
                    const idx = @min(app.dlg_sel[0], app.first_pick_count - 1);
                    const picked_path = app.first_pick_paths[idx];
                    const picked_name = app.first_pick_names[idx];
                    app.dlg_form = null;
                    app.dlg_focus_text = -1;
                    // Open the adopt dialog for the picked install.
                    app.pending_adopt_path = picked_path;
                    if (app.findForm("First Run")) |rf| app.openDialog("Affinity is already installed here", rf);
                    const sn = @min(picked_name.len, app.dlg_texts[1].len);
                    @memcpy(app.dlg_texts[1][0..sn], picked_name[0..sn]);
                    app.dlg_text_lens[1] = sn;
                    return;
                }
                if (std.mem.eql(u8, form.action, "View Thanks") or std.mem.eql(u8, form.action, "Donate")) {
                    app.dlg_form = null;
                    app.dlg_focus_text = -1;
                    return;
                }
                if (std.mem.eql(u8, form.action, "Unprotect")) {
                    app.saveProtection(false);
                    app.dlg_form = null;
                    app.dlg_focus_text = -1;
                    return;
                }
                if (std.mem.eql(u8, form.action, "Find Installs")) {
                    app.submitFindInstalls(false);
                    return;
                }
                if (std.mem.eql(u8, form.action, "Commands Run")) {
                    const idx = app.commands_pending_index;
                    app.dlg_form = null;
                    app.dlg_focus_text = -1;
                    if (app.commands_count > 0 and idx < app.commands_count) {
                        platform_actions.runManagerCommand(app, app.commands_cmds[idx]);
                    }
                    return;
                }
                if (std.mem.eql(u8, form.action, "Release Lock")) {
                    const name = app.selectedPrefixName();
                    if (name.len > 0) {
                        const ctx = app.uiCtx();
                        if (@import("../manager/registry.zig").Registry.init(&ctx, null)) |reg_val| {
                            var r = reg_val;
                            defer r.deinit();
                            if (r.byName(name)) |entry| {
                                if (entry.state) |st| {
                                    if (std.mem.eql(u8, st, "working")) {
                                        const op = if (entry.operation) |o| o else "operation";
                                        _ = r.clearState(name, false) catch {};
                                        @import("../manager/prefixlog.zig").write(&ctx, name, std.fmt.allocPrint(app.alloc, "{s} released by hand", .{op}) catch "operation released by hand", true);
                                        var buf: [260]u8 = undefined;
                                        if (std.fmt.bufPrint(&buf, "Released {s} on {s}", .{ op, name })) |m| app.logLine(m) else |_| {}
                                    } else app.logLine("No operation is recorded as running.");
                                } else app.logLine("No operation is recorded as running.");
                            } else app.logLine("No managed install is selected.");
                        } else |_| {}
                    }
                    _ = app.op_lock.release(null);
                    app.op_lock_label_len = 0;
                    if (app.run_active) {
                        if (app.task) |t| t.cancel();
                        app.logLine("The running task was cancelled to release the lock.");
                    }
                    app.status = app.copyStatus("Lock released");
                    app.dlg_form = null;
                    app.dlg_focus_text = -1;
                    return;
                }
                if (std.mem.eql(u8, form.action, "Base Folder")) {
                    const raw = std.mem.trim(u8, app.dlg_texts[1][0..app.dlg_text_lens[1]], " \t\r\n");
                    if (raw.len == 0) {
                        app.logLine("Choose a base folder.");
                        return;
                    }
                    const ctx = app.uiCtx();
                    const registry = @import("../manager/registry.zig");
                    const resolved = registry.setBaseDir(&ctx, raw) catch |err| {
                        var buf: [260]u8 = undefined;
                        if (std.fmt.bufPrint(&buf, "Cannot use this base directory: {s}", .{@errorName(err)})) |m| app.logLine(m) else |_| {}
                        return;
                    };
                    const md = std.fmt.allocPrint(app.alloc, "{s}/Manager", .{resolved}) catch {
                        app.logLine("Cannot use this base directory.");
                        return;
                    };
                    std.Io.Dir.cwd().createDirPath(app.io, md) catch |err| {
                        var buf: [260]u8 = undefined;
                        if (std.fmt.bufPrint(&buf, "Cannot use this base directory: {s}", .{@errorName(err)})) |m| app.logLine(m) else |_| {}
                        return;
                    };
                    app.dlg_form = null;
                    app.dlg_focus_text = -1;
                    var buf: [360]u8 = undefined;
                    if (std.fmt.bufPrint(&buf, "Base folder set to {s} — existing prefixes keep their paths", .{resolved})) |m| app.logLine(m) else |_| {}
                    app.doctor() catch {};
                    return;
                }
                if (std.mem.eql(u8, form.action, "Backup Location")) {
                    const raw = std.mem.trim(u8, app.dlg_texts[1][0..app.dlg_text_lens[1]], " \t\r\n");
                    if (raw.len == 0) {
                        app.logLine("Choose a default backup folder.");
                        return;
                    }
                    const ctx = app.uiCtx();
                    const expanded = ctx.expandHome(raw) catch raw;
                    @import("../manager/backups.zig").setDefaultLocation(&ctx, expanded) catch |err| {
                        var buf: [260]u8 = undefined;
                        if (std.fmt.bufPrint(&buf, "Could not save the backup location: {s}", .{@errorName(err)})) |m| app.logLine(m) else |_| {}
                        return;
                    };
                    app.dlg_form = null;
                    app.dlg_focus_text = -1;
                    var buf: [360]u8 = undefined;
                    if (std.fmt.bufPrint(&buf, "Default backup location set to {s}", .{expanded})) |m| app.logLine(m) else |_| {}
                    return;
                }
                if (std.mem.eql(u8, form.action, "Installer Script")) {
                    const raw = std.mem.trim(u8, app.dlg_texts[1][0..app.dlg_text_lens[1]], " \t\r\n");
                    if (raw.len == 0) {
                        app.logLine("Choose an installer script.");
                        return;
                    }
                    const ctx = app.uiCtx();
                    const expanded = ctx.expandHome(raw) catch raw;
                    if (!ctx.fileExists(expanded)) {
                        var buf: [300]u8 = undefined;
                        if (std.fmt.bufPrint(&buf, "Installer not found: {s}", .{expanded})) |m| app.logLine(m) else |_| {}
                        return;
                    }
                    manager_settings_mod.setString(&ctx, "installer_script", expanded) catch |err| {
                        var buf: [260]u8 = undefined;
                        if (std.fmt.bufPrint(&buf, "Could not save the installer script: {s}", .{@errorName(err)})) |m| app.logLine(m) else |_| {}
                        return;
                    };
                    app.dlg_form = null;
                    app.dlg_focus_text = -1;
                    var buf: [360]u8 = undefined;
                    if (std.fmt.bufPrint(&buf, "Installer script set to {s}", .{expanded})) |m| app.logLine(m) else |_| {}
                    return;
                }
                // the Update-apps dialog: run the ticked app's update. More
                // than one goes one at a time — each opens its own setup
                // window (§ update_application).
                if (std.mem.eql(u8, form.action, "Update") and
                    std.mem.eql(u8, dialogs.dlgTitle(app), "Update apps"))
                {
                    const app_labels = [_][]const u8{ "Affinity (Unified)", "Affinity Photo", "Affinity Designer", "Affinity Publisher" };
                    var picked: ?usize = null;
                    var count: usize = 0;
                    for (app_labels, 0..) |_, i| {
                        if (app.dlg_checks[i]) {
                            count += 1;
                            if (picked == null) picked = i;
                        }
                    }
                    app.dlg_form = null;
                    if (picked == null) {
                        app.logLine("Tick at least one app to update.");
                        return;
                    }
                    if (count > 1) {
                        app.logLine("Update the apps one at a time — each opens its own setup window.");
                        return;
                    }
                    const l = app_labels[picked.?];
                    const title = if (std.mem.eql(u8, l, "Affinity (Unified)"))
                        app.alloc.dupe(u8, "Update") catch return
                    else
                        std.fmt.allocPrint(app.alloc, "Update {s}", .{l}) catch return;
                    app.runNamed(title);
                    app.alloc.free(title);
                    return;
                }
                // One-Click guided popups: one question per modal.
                if (std.mem.startsWith(u8, form.action, "One-Click:")) {
                    app.handleOneClickStep(form);
                    return;
                }
                // Install: resolve the installer source radio before running.
                if (std.mem.eql(u8, form.action, "Install")) {
                    const src = app.dlg_sel[0];
                    app.pending_file = "";
                    if (src == 1) {
                        const val = if (app.dlg_texts[1].len > 0) app.dlg_texts[1][0..app.dlg_text_lens[1]] else "";
                        const trimmed = std.mem.trim(u8, val, " \t\r\n");
                        if (trimmed.len == 0) {
                            app.logLine("Choose an installer file first.");
                            return;
                        }
                        app.pending_file = app.alloc.dupe(u8, trimmed) catch return;
                    } else if (src == 2) {
                        if (app.pending_install_app.len > 0) {
                            app.logLine("Kept installers are for Affinity v3; choose download or provide your own file for an individual app.");
                            return;
                        }
                        app.dlg_form = null;
                        app.dlg_focus_text = -1;
                        app.openKeptInstallerDialog(false);
                        return;
                    }
                    app.pending_select = 0;
                    app.pending_checks = 0;
                    app.dlg_form = null;
                    app.dlg_focus_text = -1;
                    if (app.pending_install_app.len > 0) {
                        const aname = std.fmt.allocPrint(app.alloc, "Install {s}", .{app.pending_install_app}) catch "Install";
                        app.pending_install_app = "";
                        app.runNamed(aname);
                    } else {
                        app.runNamed("Install");
                    }
                    return;
                }
                // Kept installer chooser: run Install or finish One-Click.
                if (std.mem.eql(u8, form.action, "Kept Installer")) {
                    if (app.kept_count == 0) return;
                    const si = @min(app.dlg_sel[1], app.kept_count - 1);
                    app.pending_file = app.kept_paths[si];
                    app.dlg_form = null;
                    app.dlg_focus_text = -1;
                    if (app.kept_for_oneclick) {
                        app.finishOneClickWizard();
                    } else {
                        app.pending_select = 0;
                        app.pending_checks = 0;
                        if (app.pending_install_app.len > 0) {
                            const aname = std.fmt.allocPrint(app.alloc, "Install {s}", .{app.pending_install_app}) catch "Install";
                            app.pending_install_app = "";
                            app.runNamed(aname);
                        } else {
                            app.runNamed("Install");
                        }
                    }
                    return;
                }
                // Hosted post-install offer: make this prefix the Default.
                if (std.mem.eql(u8, form.action, "Default Offer")) {
                    const pick_default = app.dlg_sel[1] == 0;
                    app.dlg_form = null;
                    app.dlg_focus_text = -1;
                    if (pick_default) app.runNamed("Make Default");
                    return;
                }
                // Set Up Wine: ask which pinned Wine version to provision.
                if (std.mem.eql(u8, form.action, "Set Up Wine")) {
                    app.pending_wine_version = if (app.dlg_sel[1] == 1) "11.21" else "12.0";
                    app.dlg_form = null;
                    app.dlg_focus_text = -1;
                    app.runNamed("Set Up Wine");
                    return;
                }
                // Choose GPU: save the selection to .gpu_config, no task run.
                if (std.mem.eql(u8, form.action, "Choose")) {
                    app.applyGpuChoice();
                    app.dlg_form = null;
                    app.dlg_focus_text = -1;
                    if (app.oc_choose_gpu) {
                        app.oc_choose_gpu = false;
                        app.continueOneClickAfterGpu();
                    }
                    return;
                }
                // Adjust DPI: hand the slider value to the display task.
                if (std.mem.eql(u8, form.action, "Adjust")) {
                    app.pending_dpi = app.dlg_sliders[0];
                    app.dlg_form = null;
                    app.runNamed("Adjust");
                    return;
                }
                // GPU rendering: persist the OpenCL/backend preference and
                // run the real GPU-rendering plan (was falling into the
                // default planned stand-in).
                if (std.mem.eql(u8, form.action, "Set Up")) {
                    app.writePrefixPref(".opencl_enabled", "1");
                    app.writePrefixPref(".dxvk_vkd3d_preference", if (app.dlg_sel[0] == 1) "dxvk" else "vkd3d");
                    app.dlg_form = null;
                    app.dlg_focus_text = -1;
                    app.runNamed("Set Up");
                    return;
                }
                // Switch Wine: radio 0 = Wine 12.0, radio 1 = Wine 11.21.
                if (std.mem.eql(u8, form.action, "Switch")) {
                    app.pending_wine_version = if (app.dlg_sel[0] == 1) "11.21" else "12.0";
                    app.dlg_form = null;
                    app.runNamed("Switch");
                    return;
                }
                // Configure: dispatch to each action's own dialog (Python's
                // Configure is the hosted installer; every operation has its
                // own source / options / confirmation dialog).
                if (std.mem.eql(u8, form.action, "Configure")) {
                    const pick = @min(app.dlg_sel[1], 4);
                    app.dlg_form = null;
                    app.dlg_focus_text = -1;
                    switch (pick) {
                        0 => if (app.findForm("Set Up Wine")) |f| app.openDialog("Set Up Wine", f),
                        1 => if (app.findForm("Install Components")) |f| app.openDialog("Install Components", f),
                        2 => {
                            app.pending_install_app = "";
                            if (app.findForm("Install")) |f| app.openDialog("Install Affinity", f);
                        },
                        3 => if (app.findForm("Update")) |f| app.openDialog("Update apps", f),
                        else => if (app.findForm("Adjust")) |f| app.openDialog("Adjust display scaling", f),
                    }
                    return;
                }
                // Collect dialog text values for the action before closing.
                app.pending_name = "";
                app.pending_file = "";
                app.pending_text2 = "";
                app.pending_checks = 0;
                app.pending_checks_valid = true;
                var seen_text: usize = 0;
                var seen_check: usize = 0;
                var radio_idx: usize = 0;
                var have_radio = false;
                for (form.elems, 0..) |el, ei| {
                    const val: []const u8 = if (ei < app.dlg_texts.len) app.dlg_texts[ei][0..app.dlg_text_lens[ei]] else "";
                    if (el.kind == .file and ei < app.dlg_texts.len and val.len > 0) app.pending_file = val;
                    if (el.kind == .text and ei < app.dlg_texts.len) {
                        if (seen_text == 0) app.pending_name = val else if (seen_text == 1) app.pending_text2 = val;
                        seen_text += 1;
                    }
                    if (el.kind == .radio and !have_radio) {
                        radio_idx = ei;
                        have_radio = true;
                    }
                    if (el.kind == .checks) {
                        for (0..el.opts.len) |ci| {
                            const gi = ei * 4 + ci;
                            if (gi < app.dlg_checks.len and app.dlg_checks[gi]) {
                                if (seen_check < 64) app.pending_checks |= @as(u64, 1) << @intCast(seen_check);
                            }
                            seen_check += 1;
                        }
                    }
                }
                // Clone: carry the ticked Wine build names in dialog_text2.
                if (std.mem.eql(u8, form.action, "Clone") and app.clone_count > 0) {
                    var list: [512]u8 = undefined;
                    var ll: usize = 0;
                    for (0..app.clone_count) |i| {
                        const gi = 2 * 4 + i;
                        if (gi < app.dlg_checks.len and app.dlg_checks[gi]) {
                            const nm = app.clone_builds[i];
                            if (ll + nm.len + 1 < list.len) {
                                if (ll > 0) {
                                    list[ll] = ',';
                                    ll += 1;
                                }
                                @memcpy(list[ll..][0..nm.len], nm);
                                ll += nm.len;
                            }
                        }
                    }
                    app.pending_text2 = app.alloc.dupe(u8, list[0..ll]) catch "";
                }
                // Copy Settings: resolve source + selected drive letters from
                // the dynamic dialog before the task is built.
                if (std.mem.eql(u8, form.action, "Copy Settings")) {
                    app.pending_file = "";
                    const custom = std.mem.trim(u8, app.dlg_texts[2][0..app.dlg_text_lens[2]], " \t\r\n");
                    if (custom.len > 0) {
                        app.pending_file = custom;
                    } else if (app.copy_source_count > 0) {
                        const si = @min(app.dlg_sel[1], app.copy_source_count - 1);
                        app.pending_file = app.copy_sources[si].path;
                    }
                    var ll: usize = 0;
                    for (0..app.copy_letter_count) |i| {
                        if (3 * 4 + 1 + i < app.dlg_checks.len and app.dlg_checks[3 * 4 + 1 + i]) {
                            if (i < app.copy_letters.len and app.copy_letters[i].letter.len > 0 and ll + 1 < app.pending_letters_buf.len) {
                                app.pending_letters_buf[ll] = app.copy_letters[i].letter[0];
                                ll += 1;
                                app.pending_letters_buf[ll] = ',';
                                ll += 1;
                            }
                        }
                    }
                    if (ll > 0 and app.pending_letters_buf[ll - 1] == ',') ll -= 1;
                    app.pending_text2 = app.pending_letters_buf[0..ll];
                }
                // Clean: pass the exact paths the user saw checked, so a
                // rescan inside the task cannot shift indices onto other items.
                if (std.mem.eql(u8, form.action, "Clean")) {
                    var plist: std.ArrayList(u8) = .empty;
                    for (0..app.clean_count) |ci| {
                        const gi = ci; // Clean's checks element is elem 0
                        if (gi < app.dlg_checks.len and app.dlg_checks[gi]) {
                            plist.appendSlice(app.alloc, app.clean_paths[ci]) catch {};
                            plist.append(app.alloc, '\n') catch {};
                        }
                    }
                    app.pending_text2 = app.alloc.dupe(u8, plist.items) catch "";
                }
                const sel_val = app.dlg_sel[@min(radio_idx, app.dlg_sel.len - 1)];
                app.pending_switch = @intCast(sel_val);
                app.pending_select = @intCast(sel_val);
                // Use the action name, not the title ("Set Up: GPU rendering"
                // carries a row suffix the plan lookup does not know).
                const action = app.alloc.dupe(u8, form.action) catch return;
                app.dlg_form = null;
                app.dlg_focus_text = -1;
                app.runNamed(action);
                app.alloc.free(action);
                return;
            },
            else => {},
        }
        if (id == ID_THEME_SEL - 1) {
            app.sel_menu_open = false;
            return;
        }
        if (id == ID_THEME_SEL) {
            app.sel_menu_open = !app.sel_menu_open;
            return;
        }
        if (id >= ID_THEME_OPT0 and id < ID_THEME_OPT0 + 3) {
            theme.setTheme(id - ID_THEME_OPT0);
            app.sel_menu_open = false;
            app.saveUiPrefs();
            return;
        }
        if (id >= ID_INST0 and id < ID_INST0 + 16) {
            const i: usize = id - ID_INST0;
            if (i < app.installs.len) {
                app.sel_install = i;
                app.syncSelectionState();
            }
            return;
        }
        if (id >= ID_DLG_SLIDER0 and id < ID_DLG_SLIDER0 + 8) {
            const si: usize = id - ID_DLG_SLIDER0;
            if (si < app.dlg_sliders.len and app.dlg_slider_w[si] > 0) {
                const frac = std.math.clamp((app.mouse_x - app.dlg_slider_x[si]) / app.dlg_slider_w[si], 0.0, 1.0);
                const steps: f64 = @round(frac * 32.0); // 96..480 in steps of 12
                app.dlg_sliders[si] = 96 + @as(u32, @intFromFloat(steps)) * 12;
            }
            return;
        }
        if (id >= ID_DLG_BROWSE0 and id < ID_DLG_BROWSE0 + 8) {
            // Browse: folders for backup/copy-settings, installer files for
            // install dialogs; the result lands in the elem's text value.
            const ti: usize = id - ID_DLG_BROWSE0;
            if (app.dlg_form) |f| {
                if (std.mem.eql(u8, f.action, "New Install") and ti == 4 and
                    !(app.dlg_checks.len > 3 * 4 and app.dlg_checks[3 * 4 + 0]))
                {
                    app.logLine("Tick 'Install an older version of Affinity, from an installer you kept' first.");
                    return;
                }
            }
            if (ti < app.dlg_text_lens.len) {
                const want_dir = if (app.dlg_form) |f|
                    std.mem.eql(u8, f.action, "Back Up") or std.mem.eql(u8, f.action, "Copy Settings") or std.mem.eql(u8, f.action, "Manage Backups") or std.mem.eql(u8, f.action, "One-Click: Location") or std.mem.eql(u8, f.action, "Base Folder") or std.mem.eql(u8, f.action, "Backup Location")
                else
                    false;
                if (app.browsePath(want_dir)) |path| {
                    const n = @min(path.len, app.dlg_texts[ti].len);
                    @memcpy(app.dlg_texts[ti][0..n], path[0..n]);
                    app.dlg_text_lens[ti] = n;
                    var msg: [320]u8 = undefined;
                    if (std.fmt.bufPrint(&msg, "{s}: {s}", .{ if (want_dir) "Folder" else "Installer file", path })) |m| {
                        app.logLine(m);
                    } else |_| {}
                    if (app.dlg_form) |f| {
                        if (std.mem.eql(u8, f.action, "New Install")) app.refreshNewInstallInfo();
                    }
                    const is_copy = if (app.dlg_form) |f| std.mem.eql(u8, f.action, "Copy Settings") else false;
                    if (is_copy and ti == 2) {
                        app.rebuildCopyChecksForPath(path);
                        app.dlg_checks = @splat(false);
                        if (3 * 4 < app.dlg_checks.len) app.dlg_checks[3 * 4 + 0] = true;
                        for (0..app.copy_letter_count) |i| {
                            if (3 * 4 + 1 + i < app.dlg_checks.len) app.dlg_checks[3 * 4 + 1 + i] = true;
                        }
                    }
                }
            }
            return;
        }
        if (id >= ID_DLG_OB0 and id < ID_DLG_OB0 + 16) {
            const li = id - ID_DLG_OB0;
            if (li < app.dlg_ob_count) {
                const label = app.dlg_ob_labels[li];
                if (std.mem.eql(u8, label, "Select all")) {
                    app.dlg_checks = @splat(false);
                    const is_clean = if (app.dlg_form) |f| std.mem.eql(u8, f.action, "Clean") else false;
                    const n = if (is_clean) app.clean_count else app.dlg_checks.len;
                    for (0..@min(n, app.dlg_checks.len)) |ci| app.dlg_checks[ci] = true;
                } else if (std.mem.eql(u8, label, "Select none")) {
                    app.dlg_checks = @splat(false);
                } else if (std.mem.eql(u8, label, "Select safe ones")) {
                    app.dlg_checks = @splat(false);
                    const is_clean = if (app.dlg_form) |f| std.mem.eql(u8, f.action, "Clean") else false;
                    if (is_clean) {
                        for (0..@min(app.clean_count, app.dlg_checks.len)) |ci| {
                            if ((app.clean_safe_mask & (@as(u64, 1) << @intCast(ci))) != 0) app.dlg_checks[ci] = true;
                        }
                    } else {
                        app.dlg_checks[1] = true;
                        app.dlg_checks[2] = true;
                        app.dlg_checks[3] = true;
                    }
                } else if (app.dlg_form) |form| {
                    if (std.mem.eql(u8, form.action, "Donate")) {
                        if (std.mem.eql(u8, label, "Ko-fi")) {
                            app.openExternalUrl("https://ko-fi.com/tlv", "Ko-fi");
                        } else if (std.mem.eql(u8, label, "PayPal")) {
                            app.openExternalUrl("https://paypal.me/gamedev1909", "PayPal");
                        }
                    } else if (std.mem.eql(u8, form.action, "Commands")) {
                        app.handleCommandsButton(label);
                    } else if (std.mem.eql(u8, form.action, "Find Installs")) {
                        if (std.mem.eql(u8, label, "Open Folder")) {
                            var target: []const u8 = "";
                            for (0..app.find_count) |fi| {
                                if (fi < app.dlg_checks.len and app.dlg_checks[fi]) {
                                    target = app.find_paths[fi];
                                    break;
                                }
                            }
                            if (target.len == 0 and app.find_count > 0) target = app.find_paths[0];
                            app.openFolderPath(target);
                        } else if (std.mem.eql(u8, label, "Manage ticked")) {
                            app.submitFindInstalls(false);
                        } else if (std.mem.eql(u8, label, "Move ticked")) {
                            app.submitFindInstalls(true);
                        }
                    } else {
                        var buf: [96]u8 = undefined;
                        const msg = std.fmt.bufPrint(&buf, "{s} (not available here)", .{label}) catch label;
                        app.logLine(msg);
                    }
                }
            }
            return;
        }
        if (id >= ID_DLG_ELEM0 + 256 and id < ID_DLG_ELEM0 + 256 + 64) {
            // dialog checkbox
            const gi = id - (ID_DLG_ELEM0 + 256);
            if (gi < app.dlg_checks.len) app.dlg_checks[gi] = !app.dlg_checks[gi];
            if (app.dlg_form) |f| {
                if (std.mem.eql(u8, f.action, "New Install") and gi == 3 * 4) app.refreshNewInstallInfo();
            }
            return;
        }
        if (id >= ID_DLG_ELEM0 and id < ID_DLG_ELEM0 + 256) {
            // dialog radio: elem index ei, option oi
            const v = id - ID_DLG_ELEM0;
            const ei = v / 16;
            const oi = v % 16;
            if (ei < app.dlg_sel.len) app.dlg_sel[ei] = oi;
            if (app.dlg_form) |form| {
                if (std.mem.eql(u8, form.action, "Commands")) {
                    if (ei == 0) {
                        app.dlg_sel[1] = 0;
                        app.rebuildCommandsList(oi, true);
                    } else if (ei == 1) {
                        app.refreshCommandsSelection(oi, true);
                    }
                    return;
                }
                if (std.mem.eql(u8, form.action, "Copy Settings") and ei == 1 and oi < app.copy_source_count) {
                    app.rebuildCopyChecks(oi);
                    app.dlg_checks = @splat(false);
                    if (3 * 4 < app.dlg_checks.len) app.dlg_checks[3 * 4 + 0] = true;
                    for (0..app.copy_letter_count) |i| {
                        if (3 * 4 + 1 + i < app.dlg_checks.len) app.dlg_checks[3 * 4 + 1 + i] = true;
                    }
                }
            }
            return;
        }
        if (id >= ID_SEG0 and id < ID_CHECK0) {
            // graphics seg: Vulkan/OpenGL/GDI — choose in the Select Renderer
            // dialog (Python `set_windows11_renderer`), which applies it.
            const oi = @min(id - ID_SEG0, 2);
            if (!app.run_active) {
                if (app.findForm("Set Windows 11 + Renderer")) |f| {
                    app.openDialog("Select Renderer", f);
                    app.dlg_sel[1] = oi;
                    for (app.dlg_form.?.elems, 0..) |el, ei| {
                        if (el.kind == .radio) {
                            app.dlg_sel[ei] = oi;
                            break;
                        }
                    }
                }
            } else {
                app.logLine("Wait for the current task to finish before changing the renderer.");
            }
            return;
        }
        if (id >= ID_CHECK0 and id < ID_DLG_ELEM0) {
            // card toggles: slot 0 = App menu, 2 = Sign-in links, 7 = Protection
            const slot = id - ID_CHECK0;
            if (slot < app.toggles.len) {
                if (slot == 7) {
                    if (app.toggles[7]) {
                        // Unprotecting asks for confirmation first.
                        if (app.findForm("Unprotect")) |f| app.openDialog("Remove protection", f);
                    } else {
                        app.saveProtection(true);
                    }
                    return;
                }
                app.toggles[slot] = !app.toggles[slot];
            }
            return;
        }
        if (actionAt(app, id)) |act| {
            app.handleAction(act.label, act.row);
        }
    }
