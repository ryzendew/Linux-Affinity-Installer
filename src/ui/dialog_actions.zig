//! Dialog openers and dialog-specific state preparation.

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




pub fn saveProtection(app: anytype, value: bool) void {
        const name = app.selectedPrefixName();
        if (name.len == 0) {
            app.logLine("Select a managed install to change protection");
            return;
        }
        const ctx = app.uiCtx();
        var reg = @import("../manager/registry.zig").Registry.init(&ctx, null) catch return;
        defer reg.deinit();
        _ = reg.setProtected(name, value) catch {
            app.logLine("Could not update protection");
            return;
        };
        app.toggles[7] = value;
        app.protection = value;
        if (value) {
            app.logLine("Protection on: this install cannot be deleted");
        } else {
            app.logLine("Protection off");
        }
    }

pub fn openUninstallDialog(app: anytype) void {
        const path = app.selectedPrefixPath();
        // Remember what is being removed so the completion popup can name it
        // even after the prefix is gone and the doctor rescan changes selection.
        const pn = @min(path.len, app.uninstall_target_buf.len);
        @memcpy(app.uninstall_target_buf[0..pn], path[0..pn]);
        app.uninstall_target_len = pn;
        const nm = app.selectedPrefixName();
        const nn = @min(nm.len, app.uninstall_target_name_buf.len);
        @memcpy(app.uninstall_target_name_buf[0..nn], nm[0..nn]);
        app.uninstall_target_name_len = nn;
        const prefix_label = if (path.len > 0) path else "(no prefix selected)";
        app.uninstall_elems[0] = E(.p, "Uninstalls Affinity from this computer. This cannot be undone.", &.{});
        const summary = std.fmt.bufPrint(&app.uninstall_summary_buf,
            "Removes the Affinity app and its Wine prefix:\n{s}\n\n" ++
                "Also removes: menu entries, desktop shortcuts, icons, document types, the affinity:// sign-in handler and the entry in the managed list.\n\n" ++
                "Kept: backups and settings snapshots.",
            .{prefix_label}) catch "Removes the Affinity app, its Wine prefix, menu entries, document types, icons, the sign-in handler and the managed-list entry.";
        app.uninstall_elems[1] = E(.p, summary, &.{});
        app.uninstall_form = .{
            .action = "Uninstall",
            .confirm_label = "Uninstall",
            .confirm_danger = true,
            .elems = &app.uninstall_elems,
        };
        app.openDialog("Uninstall Affinity", &app.uninstall_form);
        applog.uiLine("Uninstall confirmation shown");
    }

/// Modal confirmation shown while the UI ticks after a successful Uninstall
/// task: the uninstall happened, this is the receipt (no Cancel button).
pub fn openUninstallCompleteDialog(app: anytype) void {
        const path = app.uninstall_target_buf[0..app.uninstall_target_len];
        const name = app.uninstall_target_name_buf[0..app.uninstall_target_name_len];
        var loc_buf: [std.fs.max_path_bytes + 48]u8 = undefined;
        const where = if (path.len > 0)
            (if (name.len > 0)
                std.fmt.bufPrint(&loc_buf, "{s} ({s})", .{ name, path }) catch path
            else
                path)
            else
            "The install";
        const text = std.fmt.bufPrint(&app.uninstall_done_buf,
            "Affinity was uninstalled.\n\n" ++
                "{s} was removed, along with its Wine prefix, menu entries, desktop shortcuts, icons, document types, the affinity:// sign-in handler and its entry in the managed list.\n\n" ++
                "Backups and settings snapshots were kept.",
            .{where}) catch "Affinity was uninstalled. Backups and settings snapshots were kept.";
        app.uninstall_done_elems[0] = E(.p, text, &.{});
        app.uninstall_done_form = .{
            .action = "Uninstall Complete",
            .confirm_label = "OK",
            .single_action = true,
            .elems = &app.uninstall_done_elems,
        };
        app.openDialog("Uninstall complete", &app.uninstall_done_form);
        applog.uiLine("Uninstall completion popup shown");
    }

pub fn openCleanDialog(app: anytype) void {
        const maintenance = @import("../manager/maintenance.zig");
        const probe_mod = @import("../manager/probe.zig");
        const ctx = app.uiCtx();
        const path = app.selectedPrefixPath();
        if (path.len == 0) {
            app.logLine("Select an install to clean");
            return;
        }
        const items = maintenance.cleanable(&ctx, path) catch |err| {
            var buf: [200]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "Cannot scan this prefix for cleanup: {s}", .{@errorName(err)})) |m| app.logLine(m) else |_| {}
            return;
        };
        if (items.len == 0) {
            app.logLine("Nothing to clean — this prefix has no spare Wine builds, archives or temporary files.");
            app.status = "Nothing to clean";
            return;
        }
        const max_shown = 16;
        const count = @min(items.len, max_shown);
        var safe_mask: u64 = 0;
        var default_mask: u64 = 0;
        for (items[0..count], 0..) |it, i| {
            const human = probe_mod.humanSize(app.alloc, @intCast(it.size)) catch "";
            const label_text = std.fmt.bufPrint(&app.clean_opt_buf[i], "{s} · {s} · {s}", .{
                it.kind,
                std.fs.path.basename(it.path),
                if (human.len > 0) human else "0 B",
            }) catch "item";
            app.clean_opt_str[i] = label_text;
            app.clean_paths[i] = app.alloc.dupe(u8, it.path) catch "";
            const safe = std.mem.eql(u8, it.kind, "archive") or std.mem.eql(u8, it.kind, "temp") or std.mem.eql(u8, it.kind, "backup");
            if (safe) {
                safe_mask |= @as(u64, 1) << @intCast(i);
                default_mask |= @as(u64, 1) << @intCast(i);
            }
        }
        app.clean_count = count;
        app.clean_safe_mask = safe_mask;
        app.clean_default_mask = default_mask;
        app.clean_elems[0] = E(.checks, if (items.len > max_shown) "The first 16 largest items (other items stay; use CLI for the rest)" else "", app.clean_opt_str[0..count]);
        app.clean_elems[1] = E(.buttons, "", &.{ "Select all", "Select none", "Select safe ones" });
        app.clean_form = .{ .action = "Clean", .elems = app.clean_elems[0..2] };
        app.openDialog("Clean up", &app.clean_form);
        if (items.len > max_shown) {
            var buf: [180]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "{d} cleanable items found; showing the {d} largest (run Clean from CLI for all).", .{ items.len, max_shown })) |m| app.logLine(m) else |_| {}
        }
    }

fn populateCopyChecksFromSource(app: anytype, ctx: *const manager_ctx.Ctx, source_opt: ?manager_prefsseed.Settings) void {
    app.copy_check_str[0] = "Replace existing settings";
    app.copy_letter_count = 0;
    if (source_opt) |src| {
        if (manager_prefsseed.prefixOf(ctx, src.path)) |sp| {
            const letters = manager_prefsseed.driveLetters(ctx, sp) catch &.{};
            const max_letters = @min(letters.len, app.copy_letters.len);
            for (letters[0..max_letters], 0..) |l, i| {
                app.copy_letters[i] = l;
                const label = std.fmt.bufPrint(&app.copy_check_buf[i], "Drive {c}: → {s}", .{
                    if (l.letter.len > 0) std.ascii.toUpper(l.letter[0]) else '?',
                    l.target,
                }) catch "Drive letter";
                app.copy_check_str[1 + i] = label;
                app.copy_letter_count = i + 1;
            }
        }
    }
    app.copy_elems[3] = E(.checks, "", app.copy_check_str[0 .. 1 + app.copy_letter_count]);
}

pub fn rebuildCopyChecks(app: anytype, source_index: usize) void {
        const ctx = app.uiCtx();
        const source: ?manager_prefsseed.Settings = if (app.copy_source_count > 0 and source_index < app.copy_source_count)
            app.copy_sources[source_index]
        else
            null;
        populateCopyChecksFromSource(app, &ctx, source);
    }

pub fn rebuildCopyChecksForPath(app: anytype, path: []const u8) void {
        const ctx = app.uiCtx();
        const source = if (path.len > 0) (manager_prefsseed.resolveSource(&ctx, path) catch null) else null;
        populateCopyChecksFromSource(app, &ctx, source);
    }

pub fn openCopySettingsDialog(app: anytype) void {
        const ctx = app.uiCtx();
        const target_path = app.selectedPrefixPath();
        const reg_mod = @import("../manager/registry.zig");
        var paths: std.ArrayList([]const u8) = .empty;
        var reg = reg_mod.Registry.init(&ctx, null) catch null;
        if (reg) |*r| {
            defer r.deinit();
            for (r.entries.items) |e| paths.append(app.alloc, e.path) catch {};
        }
        if (app.home) |h| {
            const def = std.fmt.allocPrint(app.alloc, "{s}/.AffinityLinux", .{h}) catch "";
            if (def.len > 0 and ctx.dirExists(def)) paths.append(app.alloc, def) catch {};
        }
        const found = manager_prefsseed.sources(&ctx, paths.items, target_path) catch &.{};
        const count = @min(found.len, app.copy_sources.len);
        app.copy_source_count = count;
        for (found[0..count], 0..) |s, i| {
            app.copy_sources[i] = s;
            const pname = std.fs.path.basename(std.mem.trimEnd(u8, s.prefix, "/"));
            const label = std.fmt.bufPrint(&app.copy_source_buf[i], "{s} — version {s}, {d} file(s)", .{
                if (pname.len > 0) pname else "install",
                s.version,
                s.files,
            }) catch "settings source";
            app.copy_source_str[i] = label;
        }
        if (count == 0) {
            app.copy_source_buf[0] = undefined;
            app.copy_source_str[0] = "No other install has settings — choose a folder below";
        }
        app.copy_elems[0] = E(.p, "Copies preferences, workspaces, shortcuts and recent files from another prefix (existing settings can be replaced; old ones are kept aside). Pick which drive letters to bring across.", &.{});
        app.copy_elems[1] = E(.radio, "Copy from", app.copy_source_str[0 .. @max(1, count)]);
        app.copy_elems[2] = E(.file, "Or choose a prefix or Settings folder", &.{});
        app.rebuildCopyChecks(0);
        app.copy_form = .{ .action = "Copy Settings", .elems = app.copy_elems[0..4] };
        app.openDialog("Copy settings", &app.copy_form);
        // defaults: replace existing + all listed drive letters
        if (3 * 4 < app.dlg_checks.len) app.dlg_checks[3 * 4 + 0] = true;
        for (0..app.copy_letter_count) |i| {
            if (3 * 4 + 1 + i < app.dlg_checks.len) app.dlg_checks[3 * 4 + 1 + i] = true;
        }
    }

/// `_maybe_offer_carry`: open the Copy Settings dialog for the remembered
/// carry source with Replace + every drive letter ticked (Python's
/// CarrySettingsDialog defaults), instead of silently doing a FILL copy.
pub fn openCarrySettingsDialog(app: anytype, source_path: []const u8) void {
        openCopySettingsDialog(app);
        if (app.dlg_form == null) return;
        // Prefer the explicit resolved source path; if it is not in the radio
        // list, use the custom-path field (which feed copySettingsStep).
        var chosen_idx: ?usize = null;
        for (0..app.copy_source_count) |i| {
            if (std.mem.eql(u8, app.copy_sources[i].path, source_path)) {
                chosen_idx = i;
                break;
            }
        }
        if (chosen_idx) |idx| {
            app.dlg_sel[1] = idx;
            rebuildCopyChecks(app, idx);
        } else {
            const tn = @min(source_path.len, app.dlg_texts[2].len);
            @memcpy(app.dlg_texts[2][0..tn], source_path[0..tn]);
            app.dlg_text_lens[2] = tn;
            rebuildCopyChecksForPath(app, source_path);
        }
        app.dlg_checks = @splat(false);
        if (3 * 4 < app.dlg_checks.len) app.dlg_checks[3 * 4 + 0] = true; // replace existing
        for (0..app.copy_letter_count) |i| {
            if (3 * 4 + 1 + i < app.dlg_checks.len) app.dlg_checks[3 * 4 + 1 + i] = true;
        }
        app.logLine("Carry Settings — check Replace, which drive letters to copy, and Continue.");
    }


fn keptDate(alloc: std.mem.Allocator, modified_ns: i128) []const u8 {
    const secs_i = @divFloor(modified_ns, std.time.ns_per_s);
    if (secs_i < 0) return "unknown";
    const secs: u64 = @intCast(secs_i);
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    return std.fmt.allocPrint(alloc, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        yd.year, md.month.numeric(), md.day_index + 1,
    }) catch "unknown";
}

pub fn openKeptInstallerDialog(app: anytype, for_oneclick: bool) void {
    const paths_mod = @import("../apps/install/paths.zig");
    const home = app.home orelse "";
    const entries = app.environ.block.view().slice;
    const list = paths_mod.scanKeptInstallersDetailed(app.alloc, app.io, home, entries) catch &.{};
    if (list.len == 0) {
        app.logLine("No kept installer was found in the shared installer cache.");
        return;
    }
    const count = @min(list.len, app.kept_opt_str.len);
    for (list[0..count], 0..) |k, i| {
        app.kept_paths[i] = k.path;
        const date = keptDate(app.alloc, k.modified_ns);
        app.kept_opt_str[i] = std.fmt.bufPrint(&app.kept_opt_buf[i], "Use the Affinity {s} installer, downloaded {s}", .{ k.version, date }) catch "Use this kept installer";
    }
    if (list.len > count) app.logLine("Only the newest 12 kept installers are listed.");
    app.kept_count = count;
    app.kept_for_oneclick = for_oneclick;
    app.kept_elems[0] = E(.p, "Earlier installs kept their Affinity installer here. Newest version first; the newest is selected by default.", &.{});
    app.kept_elems[1] = E(.radio, "", app.kept_opt_str[0..count]);
    app.kept_form = .{ .action = "Kept Installer", .elems = app.kept_elems[0..2] };
    app.openDialog("Choose a kept installer", &app.kept_form);
}


pub fn openCloneDialog(app: anytype) void {
    const maintenance = @import("../manager/maintenance.zig");
    const probe_mod = @import("../manager/probe.zig");
    const reg_mod = @import("../manager/registry.zig");
    const ctx = app.uiCtx();
    const path = app.selectedPrefixPath();
    if (path.len == 0) {
        app.logLine("Select a managed install to clone");
        return;
    }
    const builds = maintenance.describeBuilds(&ctx, path) catch &.{};
    const count = @min(builds.len, app.clone_builds.len);
    if (builds.len > count) app.logLine("Showing the first 8 Wine builds.");
    for (builds[0..count], 0..) |b, i| {
        app.clone_builds[i] = b.name;
        const human = probe_mod.humanSize(app.alloc, @intCast(b.size)) catch "";
        app.clone_opt_str[i] = std.fmt.bufPrint(&app.clone_opt_buf[i], "{s}   {s}   --  {s}", .{
            b.name, if (human.len > 0) human else "0 B", b.note,
        }) catch "Wine build";
    }
    app.clone_count = count;
    app.clone_elems[0] = E(.p, "Which Wine builds should the copy get? A prefix only needs the one it runs, and each is roughly 800 MB. Suggested builds are ticked from the running prefix / symlink / launchers.", &.{});
    app.clone_elems[1] = E(.text, "New name", &.{});
    if (count > 0) {
        app.clone_elems[2] = E(.checks, "", app.clone_opt_str[0..count]);
        app.clone_elems[3] = E(.buttons, "", &.{ "Select all", "Select none" });
        app.clone_form = .{ .action = "Clone", .elems = app.clone_elems[0..4] };
    } else {
        app.clone_elems[2] = E(.p, "No extra Wine builds found — the copy carries the prefix as it is.", &.{});
        app.clone_form = .{ .action = "Clone", .elems = app.clone_elems[0..3] };
    }
    var reg = reg_mod.Registry.init(&ctx, null) catch null;
    var suggested: []const u8 = "";
    if (reg) |*r| {
        defer r.deinit();
        suggested = r.suggestName(null, null) catch "";
    }
    app.openDialog("Clone prefix", &app.clone_form);
    if (suggested.len > 0) {
        const tn = @min(suggested.len, app.dlg_texts[1].len);
        @memcpy(app.dlg_texts[1][0..tn], suggested[0..tn]);
        app.dlg_text_lens[1] = tn;
    }
    // suggested builds ticked (checks elem index 2 → gi = 2*4 + i)
    for (builds[0..count], 0..) |b, i| {
        if (b.suggested and 2 * 4 + i < app.dlg_checks.len) app.dlg_checks[2 * 4 + i] = true;
    }
}
pub fn openChooseDialog(app: anytype) void {
        app.choose_opt_str[0] = "Auto (System Default)";
        var count: usize = 1;
        const max_gpus = @min(app.info.gpus.len, app.choose_opt_str.len - 1);
        for (app.info.gpus[0..max_gpus]) |g| {
            const label_text = std.fmt.bufPrint(&app.choose_opt_buf[count], "{s} {s} · driver {s} ({s})", .{
                gpu_mod.vendorName(g.vendor), g.drm_node, if (g.driver.len > 0) g.driver else "unknown", g.vendor_id,
            }) catch continue;
            app.choose_opt_str[count] = label_text;
            count += 1;
        }
        app.choose_elems[0] = E(.radio, "Graphics card to use for Affinity", app.choose_opt_str[0..count]);
        app.choose_form = .{ .action = "Choose", .elems = app.choose_elems[0..1] };
        app.openDialog("Graphics card", &app.choose_form);
        // Preselect the saved .gpu_config selection, if it matches a GPU.
        const pfx = app.selectedPrefixPath();
        if (pfx.len > 0) {
            const cfg_path = std.fmt.allocPrint(app.alloc, "{s}/.gpu_config", .{pfx}) catch null;
            if (cfg_path) |cp| {
                defer app.alloc.free(cp);
                if (std.Io.Dir.cwd().readFileAlloc(app.io, cp, app.alloc, .limited(64))) |raw| {
                    const saved = std.mem.trim(u8, raw, " \t\r\n");
                    if (saved.len > 0 and !std.mem.eql(u8, saved, "auto")) {
                        const us = std.mem.indexOfScalar(u8, saved, '_') orelse saved.len;
                        const vendor = saved[0..us];
                        const index = if (us < saved.len) std.fmt.parseInt(usize, saved[us + 1 ..], 10) catch 0 else 0;
                        var seen: usize = 0;
                        for (app.info.gpus, 0..) |g, gi| {
                            const gv: []const u8 = switch (g.vendor) {
                                .nvidia => "nvidia",
                                .amd => "amd",
                                .intel => "intel",
                                else => "",
                            };
                            if (!std.ascii.eqlIgnoreCase(gv, vendor)) continue;
                            if (seen == index) {
                                app.dlg_sel[0] = gi + 1;
                                break;
                            }
                            seen += 1;
                        }
                    }
                } else |_| {}
            }
        }
    }

pub fn applyGpuChoice(app: anytype) void {
        const sel = app.dlg_sel[0];
        var id_buf: [32]u8 = undefined;
        var chosen: []const u8 = "auto";
        var gpu_label_buf: [96]u8 = undefined;
        var gpu_label: []const u8 = "Auto (System Default)";
        if (sel > 0 and sel <= app.info.gpus.len) {
            const g = app.info.gpus[sel - 1];
            var same_index: usize = 0;
            for (app.info.gpus[0 .. sel - 1]) |other| {
                if (other.vendor == g.vendor) same_index += 1;
            }
            const prefix: []const u8 = switch (g.vendor) {
                .nvidia => "nvidia",
                .amd => "amd",
                .intel => "intel",
                else => "",
            };
            if (prefix.len == 0) {
                app.logLine("That graphics card has no selectable vendor ID — using Auto");
                chosen = "auto";
            } else {
                chosen = std.fmt.bufPrint(&id_buf, "{s}_{d}", .{ prefix, same_index }) catch "auto";
                gpu_label = std.fmt.bufPrint(&gpu_label_buf, "{s} {s} ({s})", .{
                    gpu_mod.vendorName(g.vendor), g.drm_node, if (g.driver.len > 0) g.driver else "unknown",
                }) catch gpu_mod.vendorName(g.vendor);
            }
        }
        const target_prefix = app.selectedPrefixPath();
        const cfg_path = std.fmt.allocPrint(app.alloc, "{s}/.gpu_config", .{target_prefix}) catch return;
        defer app.alloc.free(cfg_path);
        if (std.fs.path.dirname(cfg_path)) |dir| std.Io.Dir.cwd().createDirPath(app.io, dir) catch {};
        const f = std.Io.Dir.cwd().createFile(app.io, cfg_path, .{ .truncate = true }) catch {
            app.logLine("Could not save the GPU selection");
            return;
        };
        defer f.close(app.io);
        f.writeStreamingAll(app.io, chosen) catch {};
        var msg: [160]u8 = undefined;
        if (std.fmt.bufPrint(&msg, "GPU selection saved: {s} ({s})", .{ gpu_label, chosen })) |m| app.logLine(m) else |_| {}
        // Update existing desktop entries with the new GPU configuration.
        {
            const desktop_mod = @import("../apps/desktop.zig");
            var arena = std.heap.ArenaAllocator.init(app.alloc);
            defer arena.deinit();
            const a = arena.allocator();
            if (task_mod.Task.init(a, app.io, "update-desktop", &.{})) |t| {
                defer t.deinit();
                var managed = false;
                const gctx = app.uiCtx();
                if (@import("../manager/registry.zig").Registry.init(&gctx, null)) |reg_val| {
                    var greg = reg_val;
                    defer greg.deinit();
                    if (greg.byPath(target_prefix) catch null) |_| managed = true;
                } else |_| {}
                const rc = provision.RunCtx{
                    .prefix_path = a.dupe(u8, target_prefix) catch "",
                    .home = a.dupe(u8, app.home orelse "") catch "",
                    .environ_entries = app.environ.block.view().slice,
                    .write_host_entries = !managed,
                };
                desktop_mod.updateExistingDesktopEntries(t, &rc) catch {};
            } else |_| {}
        }
        app.status = "GPU selection saved";
    }


/// Commands dialog: every command for this prefix, grouped by Wine build /
/// tool set, with Copy/Run/Add to menu/Edit menu entry/Remove from menu and
/// a menu-name field prefilled from an existing entry (or the suggested name).
pub fn openCommandsDialog(app: anytype) void {
    const ctx = app.uiCtx();
    const path = app.selectedPrefixPath();
    if (path.len == 0) {
        app.logLine("Select an install first.");
        return;
    }
    // Python CommandsDialog is unavailable while another operation holds the
    // manager lock.
    if (app.run_active or app.op_lock.current() != null) {
        app.logLine("Another operation is running — wait for it to finish or release the lock first.");
        return;
    }
    const all = manager_commands.forPrefix(&ctx, app.alloc, path) catch |err| {
        var buf: [200]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "Cannot build commands: {s}", .{@errorName(err)})) |m| app.logLine(m) else |_| {}
        return;
    };
    if (all.len == 0) {
        app.logLine("No commands are available for this prefix.");
        return;
    }
    app.commands_all_count = @min(all.len, app.commands_all.len);
    for (all[0..app.commands_all_count], 0..) |c, i| app.commands_all[i] = c;
    app.commands_total = all.len;

    // Unique groups in the order commands.zig emits them.
    app.commands_group_count = 0;
    for (all[0..app.commands_all_count]) |c| {
        var seen = false;
        for (app.commands_group_names[0..app.commands_group_count]) |g| {
            if (std.mem.eql(u8, g, c.group)) {
                seen = true;
                break;
            }
        }
        if (seen or app.commands_group_count >= app.commands_group_names.len) continue;
        const gi = app.commands_group_count;
        app.commands_group_names[gi] = c.group;
        app.commands_group_str[gi] = std.fmt.bufPrint(&app.commands_group_buf[gi], "{s}", .{c.group}) catch c.group;
        app.commands_group_count += 1;
    }

    // Default to the active build's Affinity group, like the Python (which
    // selects nothing but lists the active build first).
    var active_build: []const u8 = "";
    const link = std.fmt.allocPrint(app.alloc, "{s}/ElementalWarriorWine", .{path}) catch "";
    if (link.len > 0 and ctx.isSymlink(link)) {
        if (ctx.readLink(link)) |target| {
            active_build = std.fs.path.basename(std.mem.trimEnd(u8, target, "/"));
        } else |_| {}
    }
    var default_group: usize = 0;
    if (active_build.len > 0) {
        const want = std.fmt.allocPrint(app.alloc, "Affinity ({s})", .{active_build}) catch "";
        for (app.commands_group_names[0..app.commands_group_count], 0..) |g, gi| {
            if (std.mem.eql(u8, g, want)) {
                default_group = gi;
                break;
            }
        }
    }

    app.commands_btn_labels = .{ "Copy", "Run", "Add to menu", "Remove from menu" };
    app.commands_elems[0] = E(.radio, "Wine builds and tools", app.commands_group_str[0..app.commands_group_count]);
    app.commands_elems[1] = E(.radio, "Commands", &.{});
    app.commands_elems[2] = E(.p, "", &.{});
    app.commands_elems[3] = E(.text, "Menu entry name (optional; Add to menu / Edit menu entry)", &.{});
    app.commands_elems[4] = E(.buttons, "", app.commands_btn_labels[0..4]);
    app.commands_form = .{ .action = "Commands", .elems = app.commands_elems[0..5] };
    app.openDialog("Commands", &app.commands_form);
    app.dlg_sel[0] = default_group;
    app.dlg_sel[1] = 0;
    rebuildCommandsList(app, default_group, true);
    var sbuf: [240]u8 = undefined;
    if (std.fmt.bufPrint(&sbuf, "{d} command(s) across {d} group(s). Select a Wine build/tool set, then a command.", .{ app.commands_all_count, app.commands_group_count })) |m| app.logLine(m) else |_| {}
}

/// Rebuild the command list for the selected group radio. Called both when
/// opening the dialog and when the group selection changes.
pub fn rebuildCommandsList(app: anytype, group_idx: usize, prefill_name: bool) void {
    if (app.commands_group_count == 0) return;
    const ctx = app.uiCtx();
    const path = app.selectedPrefixPath();
    var pname = app.selectedPrefixName();
    if (pname.len == 0) pname = std.fs.path.basename(std.mem.trimEnd(u8, path, "/"));
    const gi = @min(group_idx, app.commands_group_count - 1);
    app.dlg_sel[0] = gi;
    const group = app.commands_group_names[gi];
    app.commands_count = 0;
    for (app.commands_all[0..app.commands_all_count]) |c| {
        if (!std.mem.eql(u8, c.group, group)) continue;
        if (app.commands_count >= app.commands_cmds.len) break;
        const i = app.commands_count;
        app.commands_cmds[i] = c;
        const in_menu = manager_desktopentry.exists(&ctx, pname, &c);
        app.commands_in_menu[i] = in_menu;
        app.commands_opt_str[i] = std.fmt.bufPrint(&app.commands_opt_buf[i], "{s}{s}{s}", .{
            c.label,
            if (c.risky) "   (careful)" else "",
            if (in_menu) "   — in menu" else "",
        }) catch c.label;
        app.commands_count += 1;
    }
    if (app.commands_count == 0) {
        app.dlg_sel[1] = 0;
        app.commands_elems[1] = E(.radio, "No commands in this group.", &.{});
        app.commands_elems[2] = E(.p, "", &.{});
        app.commands_btn_labels[2] = "Add to menu";
        app.commands_elems[4] = E(.buttons, "", app.commands_btn_labels[0..4]);
        if (prefill_name) app.dlg_text_lens[1] = 0;
        return;
    }
    const idx = @min(app.dlg_sel[1], app.commands_count - 1);
    app.commands_elems[1] = E(.radio, "Commands", app.commands_opt_str[0..app.commands_count]);
    refreshCommandsSelection(app, idx, prefill_name);
}

/// Update the detail paragraph, menu-entry button label ("Edit menu entry"
/// when the selected command is already in the menu) and the name field.
pub fn refreshCommandsSelection(app: anytype, cmd_idx: usize, prefill_name: bool) void {
    if (app.commands_count == 0) return;
    const idx = @min(cmd_idx, app.commands_count - 1);
    app.dlg_sel[1] = idx;
    const c = &app.commands_cmds[idx];
    const in_menu = app.commands_in_menu[idx];
    app.commands_btn_labels[2] = if (in_menu) "Edit menu entry" else "Add to menu";
    app.commands_elems[4] = E(.buttons, "", app.commands_btn_labels[0..4]);
    app.commands_elems[2] = E(.p, c.detail, &.{});
    if (!prefill_name) return;
    const ctx = app.uiCtx();
    const path = app.selectedPrefixPath();
    var pname = app.selectedPrefixName();
    if (pname.len == 0) pname = std.fs.path.basename(std.mem.trimEnd(u8, path, "/"));
    var name: []const u8 = "";
    if (in_menu) {
        if (manager_desktopentry.readName(&ctx, pname, c)) |n| {
            name = n;
        }
    }
    var suggested_buf: [280]u8 = undefined;
    if (name.len == 0) {
        name = std.fmt.bufPrint(&suggested_buf, "{s} ({s})", .{ c.label, pname }) catch c.label;
    }
    const n = @min(name.len, app.dlg_texts[1].len);
    @memcpy(app.dlg_texts[1][0..n], name[0..n]);
    app.dlg_text_lens[1] = n;
}

/// Find existing installations: discover Wine prefixes (full discover roots),
/// list what each is, tick complete unmanaged installs by default, and let
/// the user Manage ticked / Move ticked / Open Folder.
pub fn openFindDialog(app: anytype) void {
    const discover = @import("../manager/discover.zig");
    const ctx = app.uiCtx();
    const found = discover.findInstallations(&ctx, &.{}) catch |err| {
        var buf: [200]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "Discovery failed: {s}", .{@errorName(err)})) |m| app.logLine(m) else |_| {}
        return;
    };
    if (found.len == 0) {
        app.logLine("No Wine prefixes found.");
        app.status = app.copyStatus("No prefixes found");
        return;
    }
    const count = @min(found.len, app.find_opt_str.len);
    for (found[0..count], 0..) |item, i| {
        app.find_paths[i] = app.alloc.dupe(u8, item.path) catch "";
        const nm = if (item.managed_as) |m| m else if (item.suggested_name.len > 0) item.suggested_name else std.fs.path.basename(std.mem.trimEnd(u8, item.path, "/"));
        app.find_names[i] = app.alloc.dupe(u8, nm) catch "";
        app.find_managed[i] = item.managed_as != null;
        const what: []const u8 = if (item.managed_as != null)
            "already managed"
        else if (item.has_affinity)
            (if (item.affinity_version) |av| (if (av.len > 0) av else "Affinity installed") else "Affinity installed")
        else if (item.wine != null)
            "Wine, no Affinity yet"
        else
            "empty prefix";
        app.find_opt_str[i] = std.fmt.bufPrint(&app.find_opt_buf[i], "{s} — {s} ({s})", .{
            nm, item.path, what,
        }) catch item.path;
    }
    app.find_count = count;
    app.find_elems[0] = E(.checks, if (found.len > count) "The first 16 prefixes found — tick the ones to add" else "Prefixes found — tick the ones to add (complete installs are ticked by default)", app.find_opt_str[0..count]);
    app.find_elems[1] = E(.buttons, "", &.{ "Manage ticked", "Move ticked", "Open Folder" });
    app.find_form = .{ .action = "Find Installs", .elems = app.find_elems[0..2] };
    app.openDialog("Find existing installations", &app.find_form);
    for (found[0..count], 0..) |item, i| {
        if (item.managed_as == null and item.has_affinity) {
            if (i < app.dlg_checks.len) app.dlg_checks[i] = true;
        }
    }
    var sbuf: [240]u8 = undefined;
    if (std.fmt.bufPrint(&sbuf, "{d} prefix(es) found, {d} not yet managed. Ticked entries are added to the list; nothing is moved unless you choose Move ticked.", .{ found.len, countOfUnmanaged(found) })) |m| app.logLine(m) else |_| {}
}

fn countOfUnmanaged(found: anytype) usize {
    var n: usize = 0;
    for (found) |item| if (item.managed_as == null) {
        n += 1;
    };
    return n;
}

pub fn submitFindInstalls(app: anytype, move: bool) void {
    if (app.find_count == 0) {
        app.logLine("No prefixes are listed.");
        return;
    }
    var list: std.ArrayList(u8) = .empty;
    var chosen: usize = 0;
    for (0..app.find_count) |i| {
        if (app.find_managed[i]) continue;
        if (i >= app.dlg_checks.len or !app.dlg_checks[i]) continue;
        list.appendSlice(app.alloc, app.find_names[i]) catch return;
        list.append(app.alloc, '\t') catch return;
        list.appendSlice(app.alloc, app.find_paths[i]) catch return;
        list.append(app.alloc, '\n') catch return;
        chosen += 1;
    }
    if (chosen == 0) {
        app.logLine("Tick at least one unmanaged prefix first.");
        return;
    }
    app.pending_text2 = app.alloc.dupe(u8, list.items) catch "";
    app.pending_name = "";
    app.pending_file = "";
    app.pending_select = if (move) 2 else 1;
    app.pending_checks = 0;
    app.pending_checks_valid = false;
    app.dlg_form = null;
    app.dlg_focus_text = -1;
    var buf: [200]u8 = undefined;
    if (std.fmt.bufPrint(&buf, "{s} {d} prefix(es)…", .{ if (move) "Moving" else "Managing", chosen })) |m| app.logLine(m) else |_| {}
    app.runNamed("Find Installs");
}


/// New Install / New managed prefix dialog. Replaces the static form so the
/// "Will install" and target-directory lines track the chosen installer and
/// typed name, and the file field is gated behind the older-version checkbox
/// like Python's NewPrefixDialog.
pub fn openNewInstallDialog(app: anytype) void {
    const ctx = app.uiCtx();
    var suggested: []const u8 = "Affinity";
    if (@import("../manager/registry.zig").Registry.init(&ctx, null)) |reg_val| {
        var reg = reg_val;
        defer reg.deinit();
        suggested = reg.suggestName(null, null) catch "Affinity";
    } else |_| {}
    app.new_install_elems[0] = E(.text, "Name", &.{});
    app.new_install_elems[1] = E(.p, "Allowed: letters A-Z a-z, digits 0-9, space, dot ( . ), underscore ( _ ) and hyphen ( - ). Up to 64 characters, starting with a letter or digit. Spaces become underscores in the folder name.", &.{});
    app.new_install_elems[2] = E(.p, "", &.{});
    app.new_install_elems[3] = E(.checks, "", &.{"Install an older version of Affinity, from an installer you kept, instead of the current release"});
    app.new_install_elems[4] = E(.file, "Affinity installer (tick the older-version option first)", &.{});
    app.new_install_elems[5] = E(.radio, "Settings", &.{ "Start with Affinity's stock settings", "Copy from another managed install" });
    app.new_install_elems[6] = E(.p, "If the folder already exists:", &.{});
    app.new_install_elems[7] = E(.radio, "", &.{ "Choose a different name", "Use it anyway", "Rename the existing one" });
    app.new_install_form = .{ .action = "New Install", .elems = app.new_install_elems[0..8], .confirm_label = "Create and install" };
    app.openDialog("New Install", &app.new_install_form);
    const n = @min(suggested.len, app.dlg_texts[0].len);
    @memcpy(app.dlg_texts[0][0..n], suggested[0..n]);
    app.dlg_text_lens[0] = n;
    refreshNewInstallInfo(app);
}

pub fn refreshNewInstallInfo(app: anytype) void {
    const ctx = app.uiCtx();
    const reg_mod = @import("../manager/registry.zig");
    var reg_opt = reg_mod.Registry.init(&ctx, null) catch null;
    defer if (reg_opt) |*r| r.deinit();

    const raw_name = std.mem.trim(u8, app.dlg_texts[0][0..app.dlg_text_lens[0]], " \t\r\n");
    var dir_note: []const u8 = "";
    var dir_buf: [300]u8 = undefined;
    if (raw_name.len == 0) {
        dir_note = "Give the prefix a name.";
    } else if (reg_mod.validateName(raw_name)) |valid| {
        if (reg_mod.pathFor(&ctx, valid, null)) |path| {
            const managed = if (reg_opt) |*r| r.byPath(path) catch null else null;
            if (managed) |ex| {
                dir_note = std.fmt.bufPrint(&dir_buf, "Directory: {s} — already managed as {s}. Pick a different name.", .{ path, ex.name }) catch path;
            } else if (ctx.exists(path)) {
                dir_note = std.fmt.bufPrint(&dir_buf, "Directory: {s} — a folder with this name already exists.", .{path}) catch path;
            } else {
                dir_note = std.fmt.bufPrint(&dir_buf, "Directory: {s}", .{path}) catch path;
            }
        } else |_| {
            dir_note = "Could not work out the directory for that name.";
        }
    } else |_| {
        dir_note = reg_mod.whyNotName(app.alloc, raw_name);
    }

    const pinned = app.dlg_checks.len > 3 * 4 and app.dlg_checks[3 * 4 + 0];
    var ver_buf: [360]u8 = undefined;
    var ver_line: []const u8 = "";
    if (!pinned) {
        ver_line = "Will install: the current Affinity release — downloaded in Configure.";
    } else {
        const file = std.mem.trim(u8, app.dlg_texts[4][0..app.dlg_text_lens[4]], " \t\r\n");
        if (file.len == 0) {
            ver_line = "Will install: choose the Affinity installer to use.";
        } else {
            const fst = std.Io.Dir.cwd().statFile(app.io, file, .{}) catch null;
            if (fst == null or fst.?.kind != .file) {
                ver_line = std.fmt.bufPrint(&ver_buf, "Will install: installer not found — {s} does not exist.", .{file}) catch "Will install: installer not found.";
            } else if (@import("../manager/release.zig").ofFile(app.alloc, app.io, file)) |rel| {
                ver_line = std.fmt.bufPrint(&ver_buf, "Will install: Affinity {s} — from the installer you chose.", .{rel.version}) catch "Will install: from the installer you chose.";
            } else |err| {
                ver_line = std.fmt.bufPrint(&ver_buf, "Unknown version — {s} (not a recognised Affinity installer).", .{@errorName(err)}) catch "Unknown version.";
            }
        }
    }
    app.new_install_info_str = std.fmt.bufPrint(&app.new_install_info_buf, "{s}\n{s}", .{ ver_line, dir_note }) catch ver_line;
    app.new_install_elems[2] = E(.p, app.new_install_info_str, &.{});
}
