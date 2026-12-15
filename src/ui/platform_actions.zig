//! Clipboard, folder, command-browser, and file-chooser actions.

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




pub fn copyTextToClipboard(app: anytype, content: []const u8) bool {
        const session = app.info.session;
        const names: []const []const u8 = if (std.ascii.eqlIgnoreCase(session, "wayland"))
            &.{ "wl-copy", "xclip" }
        else
            &.{ "xclip", "xsel", "wl-copy" };
        for (names) |tool| {
            const argv: []const []const u8 = if (std.mem.eql(u8, tool, "xclip"))
                &.{ "xclip", "-selection", "clipboard" }
            else if (std.mem.eql(u8, tool, "xsel"))
                &.{ "xsel", "--clipboard", "--input" }
            else
                &.{tool};
            const opts: std.process.SpawnOptions = .{
                .argv = argv,
                .stdin = .pipe,
                .stdout = .ignore,
                .stderr = .ignore,
            };
            var child = std.process.spawn(app.io, opts) catch continue;
            if (child.stdin) |f| {
                f.writeStreamingAll(app.io, content) catch {};
                f.close(app.io);
                child.stdin = null;
            }
            _ = child.wait(app.io) catch {};
            return true;
        }
        return false;
    }

pub fn copyLogToClipboard(app: anytype) void {
        _ = app.copyTextToClipboard(app.activeLogText());
    }

pub fn openFolderPath(app: anytype, path: []const u8) void {
        if (path.len == 0) return;
        const argv = [_][]const u8{ "setsid", "-f", "--", "xdg-open", path };
        const opts: std.process.SpawnOptions = .{
            .argv = &argv,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        };
        var child = std.process.spawn(app.io, opts) catch {
            var buf: [320]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "folder: {s}", .{path})) |m| app.logLine(m) else |_| {}
            return;
        };
        _ = child.wait(app.io) catch {};
        var buf: [320]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "Opened {s}", .{path})) |m| app.logLine(m) else |_| {}
    }

pub fn openExternalUrl(app: anytype, url: []const u8, label: []const u8) void {
        if (url.len == 0) return;
        const argv = [_][]const u8{ "setsid", "-f", "--", "xdg-open", url };
        const opts: std.process.SpawnOptions = .{
            .argv = &argv,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        };
        var child = std.process.spawn(app.io, opts) catch {
            var buf: [320]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "Could not open your browser. Please visit: {s}", .{url})) |m| app.logLine(m) else |_| {}
            return;
        };
        _ = child.wait(app.io) catch {};
        var buf: [160]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "Opened {s} in the browser", .{label})) |m| app.logLine(m) else |_| {}
    }

pub fn selectedManagerCommand(app: anytype) ?manager_commands.Command {
        // Dynamic Commands dialog: select exactly the highlighted entry; no
        // silent fallback to an Affinity launch command when a tool is missing.
        if (app.commands_count > 0) {
            if (app.dlg_form) |f| {
                if (std.mem.eql(u8, f.action, "Commands") or std.mem.eql(u8, f.action, "Commands Run")) {
                    const idx = @min(app.dlg_sel[1], app.commands_count - 1);
                    return app.commands_cmds[idx];
                }
            }
        }
        const path = app.selectedPrefixPath();
        if (path.len == 0) return null;
        const ctx = app.uiCtx();
        const cmds = manager_commands.forPrefix(&ctx, app.alloc, path) catch return null;
        const wants = [_][]const u8{
            "Affinity, with plugins", "Affinity, no plugins", "Wine configuration", "Registry editor", "Winetricks",
        };
        const pick = @min(app.dlg_sel[0], wants.len - 1);
        for (cmds) |c| {
            if (std.mem.eql(u8, c.label, wants[pick])) return c;
        }
        return null;
    }

pub fn runManagerCommand(app: anytype, cmd: manager_commands.Command) void {
        const path = app.selectedPrefixPath();
        var env = std.process.Environ.Map.init(app.alloc);
        defer env.deinit();
        env.putPosixBlock(.{ .slice = app.environ.block.view().slice }) catch return;
        env.put("WINEPREFIX", path) catch return;
        for (cmd.env) |v| env.put(v.name, v.value) catch {};
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(app.alloc);
        full.appendSlice(app.alloc, &.{ "setsid", "-f", "--" }) catch return;
        full.appendSlice(app.alloc, cmd.argv) catch return;
        const opts: std.process.SpawnOptions = .{
            .argv = full.items,
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        };
        var child = std.process.spawn(app.io, opts) catch |err| {
            var buf: [200]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "Could not run the command: {s}", .{@errorName(err)})) |m| app.logLine(m) else |_| {}
            return;
        };
        _ = child.wait(app.io) catch {};
        var buf: [240]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "Started: {s}", .{cmd.label})) |m| app.logLine(m) else |_| {}
    }

pub fn confirmRiskyCommand(app: anytype, cmd: manager_commands.Command) void {
        const text = std.fmt.bufPrint(&app.commands_confirm_text,
            "Run \"{s}\"?\n\n{s}\n\nThis command can close or change programs running in this prefix; unsaved work may be lost.",
            .{ cmd.label, cmd.detail }) catch "Run this command?";
        app.commands_confirm_elems[0] = E(.p, text, &.{});
        app.commands_confirm_form = .{
            .action = "Commands Run",
            .confirm_label = "Run",
            .confirm_danger = true,
            .elems = &app.commands_confirm_elems,
        };
        app.openDialog("Run command?", &app.commands_confirm_form);
    }

pub fn handleCommandsButton(app: anytype, label: []const u8) void {
        const cmd = app.selectedManagerCommand() orelse {
            app.logLine("No such command is available for this prefix.");
            return;
        };
        const ctx = app.uiCtx();
        const path = app.selectedPrefixPath();
        var pname = app.selectedPrefixName();
        if (pname.len == 0) pname = std.fs.path.basename(std.mem.trimEnd(u8, path, "/"));
        if (std.mem.eql(u8, label, "Copy")) {
            const shell = cmd.shell(app.alloc) catch return;
            if (app.copyTextToClipboard(shell)) {
                app.logLine("Copied the command to the clipboard.");
            } else {
                app.logLine("No clipboard tool found (wl-copy / xclip / xsel).");
            }
            return;
        }
        if (std.mem.eql(u8, label, "Add to menu") or std.mem.eql(u8, label, "Edit menu entry")) {
            const raw_name = if (app.dlg_texts[1].len > 0) std.mem.trim(u8, app.dlg_texts[1][0..app.dlg_text_lens[1]], " \t\r\n") else "";
            const fallback_name = std.fmt.allocPrint(app.alloc, "{s} ({s})", .{ cmd.label, pname }) catch "";
            const custom_name: ?[]const u8 = if (raw_name.len > 0) raw_name else if (fallback_name.len > 0) fallback_name else null;
            const written = manager_desktopentry.write(&ctx, pname, &cmd, custom_name, null, null) catch |err| {
                var buf: [200]u8 = undefined;
                if (std.fmt.bufPrint(&buf, "Could not add the menu entry: {s}", .{@errorName(err)})) |m| app.logLine(m) else |_| {}
                return;
            };
            var buf: [320]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "Menu entry added: {s}", .{written})) |m| app.logLine(m) else |_| {}
            return;
        }
        if (std.mem.eql(u8, label, "Remove from menu")) {
            const removed = manager_desktopentry.remove(&ctx, pname, &cmd) catch |err| {
                var buf: [200]u8 = undefined;
                if (std.fmt.bufPrint(&buf, "Could not remove the menu entry: {s}", .{@errorName(err)})) |m| app.logLine(m) else |_| {}
                return;
            };
            app.logLine(if (removed) "Menu entry removed." else "No menu entry to remove.");
            return;
        }
        if (std.mem.eql(u8, label, "Run")) {
            if (app.run_active or app.op_lock.current() != null) {
                app.logLine("Another operation is running — wait for it to finish or release the lock first.");
                return;
            }
            // Refuse launching Affinity / tools while Affinity is already
            // running in this prefix for the destructive ones; Python checks
            // the risky commands and running Affinity before running.
            if (cmd.risky) {
                app.commands_pending_index = @min(app.dlg_sel[1], if (app.commands_count > 0) app.commands_count - 1 else 0);
                confirmRiskyCommand(app, cmd);
                return;
            }
            if (std.mem.indexOf(u8, cmd.group, "Affinity") != null) {
                const lctx = app.uiCtx();
                if (@import("../manager/liveness.zig").scan(&lctx, path, "/proc")) |act| {
                    if (std.mem.eql(u8, act.state(), @import("../manager/liveness.zig").RUNNING)) {
                        var buf: [220]u8 = undefined;
                        if (std.fmt.bufPrint(&buf, "Affinity is already running in this prefix — a second instance would kill the first, so it was not started.", .{})) |m| app.logLine(m) else |_| {}
                        return;
                    }
                } else |_| {}
            }
            runManagerCommand(app, cmd);
            return;
        }
    }

pub fn findKeptInstaller(app: anytype) ?[]const u8 {
        const paths_mod = @import("../apps/install/paths.zig");
        const home = app.home orelse "";
        const entries = app.environ.block.view().slice;
        if (paths_mod.scanKeptInstallers(app.alloc, app.io, home, entries)) |list| {
            if (list.len > 0) return list[0];
        } else |_| {}
        const base = app.selectedPrefixPath();
        if (base.len == 0) return null;
        const dir = std.fmt.allocPrint(app.alloc, "{s}/Installer", .{base}) catch return null;
        defer app.alloc.free(dir);
        var d = std.Io.Dir.cwd().openDir(app.io, dir, .{ .iterate = true }) catch return null;
        defer d.close(app.io);
        var best: ?[]const u8 = null;
        var best_mtime: i128 = -1;
        var it = d.iterate();
        while (it.next(app.io) catch null) |e| {
            if (e.kind != .file and e.kind != .sym_link) continue;
            const lower_ok = std.ascii.endsWithIgnoreCase(e.name, ".exe") or std.ascii.endsWithIgnoreCase(e.name, ".msi");
            if (!lower_ok) continue;
            const full = std.fmt.allocPrint(app.alloc, "{s}/{s}", .{ dir, e.name }) catch continue;
            const st = std.Io.Dir.cwd().statFile(app.io, full, .{}) catch {
                app.alloc.free(full);
                continue;
            };
            const mt = st.mtime.nanoseconds;
            if (mt > best_mtime) {
                if (best) |b| app.alloc.free(b);
                best = full;
                best_mtime = mt;
            } else {
                app.alloc.free(full);
            }
        }
        return best;
    }

pub fn browsePath(app: anytype, directory: bool) ?[]const u8 {
        const action = if (app.dlg_form) |f| f.action else "";
        const installer_script = std.mem.eql(u8, action, "Installer Script");
        const download_save = std.mem.eql(u8, action, "Download");
        const argv = if (directory)
            &[_][]const u8{
                "zenity", "--file-selection", "--directory", "--title=Choose a folder",
            }
        else if (installer_script)
            &[_][]const u8{
                "zenity", "--file-selection", "--title=Choose AffinityLinuxInstaller.py",
                "--file-filter=Python scripts (*.py) | *.py PY",
                "--file-filter=All files | *",
            }
        else if (download_save)
            &[_][]const u8{
                "zenity", "--file-selection", "--save", "--confirm-overwrite",
                "--title=Save the Affinity installer",
                "--filename=Affinity-x64.exe",
                "--file-filter=Executable files (*.exe) | *.exe EXE",
                "--file-filter=All files | *",
            }
        else
            &[_][]const u8{
                "zenity", "--file-selection", "--title=Choose the Affinity installer (.exe or .msi)",
                "--file-filter=Installer files (*.exe, *.msi) | *.exe *.msi EXE MSI",
                "--file-filter=All files | *",
            };
        var child = platform_process.spawnProcess(app.io, argv, null, null) catch {
            app.logLine("could not open a file chooser (zenity not found?) — type the path instead");
            return null;
        };
        var out: std.ArrayList(u8) = .empty;
        _ = platform_process.streamOutput(&child, &out, app.alloc, app.io, .{ .raw = .fromSeconds(3600), .clock = .awake }, null) catch {
            app.logLine("the file chooser failed");
            return null;
        };
        const trimmed = std.mem.trim(u8, out.items, " \r\n\t");
        if (trimmed.len == 0) return null; // cancelled
        const dup = app.alloc.dupe(u8, trimmed) catch return null;
        return dup;
    }
