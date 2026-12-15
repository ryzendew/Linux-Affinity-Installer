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
const widgets = @import("widgets.zig");
const dialog_actions = @import("dialog_actions.zig");
const platform_actions = @import("platform_actions.zig");
const flows = @import("flows.zig");
const actions = @import("actions.zig");
const scan_mod = @import("scan.zig");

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


pub const App = struct {
    pub const Install = types.Install;
    pub const installs_default = [_]Install{
        .{ .name = "Working install", .desc = "Default · Wine 12.0 · Ready" },
        .{ .name = "Wine 11.20 test", .desc = "Running" },
        .{ .name = "Staging", .desc = "Setup was interrupted" },
    };

    alloc: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,

    home: ?[]const u8 = null,
    info: Scan = .{},
    frame_stats: struct { cpu_ns: u64 = 0, fps: f32 = 0 } = .{},

    // cairo target (owns a buffer in shot mode; paints into the XImage live)
    surf: ?*cairo.cairo_surface_t = null,
    cr: ?*cairo.cairo_t = null,
    owns_buf: bool = false,
    pix: []u8 = &.{},
    stride: usize = 0,
    surf_w: usize = 0,
    surf_h: usize = 0,
    surf_alloc: ?std.mem.Allocator = null,
    /// True when drawing into an opaque external buffer (X11 BGRX): the
    /// transparent rounded-shell corners are a Wayland ARGB feature only.
    opaque_surface: bool = false,

    installs: []const Install = &App.installs_default,
    /// Parallel to `installs`: managed prefix names/paths (empty when the
    /// demo defaults are shown because no registry exists yet).
    prefix_names: []const []const u8 = &.{},
    prefix_paths: []const []const u8 = &.{},

    // ui state
    page: Page = .setup,
    scroll: [9]f64 = @splat(0),
    extents: [9]f64 = @splat(0),
    sel_install: usize = 0,
    seg_graphics: usize = 0, // Vulkan / OpenGL / GDI
    omarchy_warning_shown: bool = false,
    toggles: [8]bool = .{ true, false, true, false, false, false, false, false },
    protection: bool = false,
    log: std.ArrayList(u8) = .empty,
    text_size: u32 = 11,
    status: []const u8 = "Ready",
    quit: bool = false,
    window_cmd: WindowCmd = .none,

    // current task (the engine abstraction both CLI and GUI consume)
    task: ?*task_mod.Task = null,
    /// Arena owning the last built plan (steps + run context); lives as long
    /// as the task does, since steps read the context on the runner thread.
    task_arena: ?*std.heap.ArenaAllocator = null,
    task_steps: ?[]task_mod.Step = null,
    /// The install dir (AFFINITY_INSTALL_DIR or ~/.AffinityLinux), set at
    /// startup; real steps get it through the plan's run context.
    install_dir: []const u8 = "",
    /// Raw environment (kept by value); winetricks steps build their child
    /// env from PATH/DISPLAY/WINEDLLOVERRIDES out of it.
    environ: std.process.Environ = .empty,
    task_log_cursor: usize = 0,
    run_active: bool = false,
    run_name: [96]u8 = undefined,
    run_name_len: usize = 0,
    status_buf: [128]u8 = undefined,
    run_progress: f32 = 0, // overall %
    run_step_frac: f32 = 0, // current step fraction
    run_step_label: [128]u8 = undefined,
    run_step_label_len: usize = 0,
    run_waiting: bool = false, // current step waits in another window
    run_elapsed: f64 = 0,

    // theme dropdown
    sel_menu_open: bool = false,
    sel_menu_x: f64 = 0,
    sel_menu_y: f64 = 0,

    // dialog
    dlg_form: ?*const Form = null,
    dlg_title_buf: [128]u8 = undefined,
    dlg_title_len: usize = 0,
    dlg_sel: [8]usize = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
    dlg_checks: [64]bool = @splat(false),
    dlg_ob_labels: [16][]const u8 = undefined,
    dlg_ob_count: usize = 0,
    /// Per-dialog text/file values (indexed by elem index). Filled by the
    /// Browse button (zenity) today; keyboard editing comes later.
    dlg_texts: [8][8192]u8 = undefined,
    dlg_text_lens: [8]usize = @splat(0),
    /// Per-dialog slider values (DPI: 96..480, step 12).
    dlg_sliders: [8]u32 = @splat(96),
    dlg_slider_x: [8]f64 = @splat(0),
    dlg_slider_w: [8]f64 = @splat(0),
    /// Which text/file element currently has keyboard focus (-1 = none).
    dlg_focus_text: i32 = -1,
    /// Vertical scroll offset for tall dialogs + the last measured maximum.
    dlg_scroll: f64 = 0,
    dlg_scroll_max: f64 = 0,
    /// Blinking text caret state (shared by dialog fields and engine prompts).
    caret_blink_on: bool = true,
    caret_blink_start_ns: i64 = 0,
    /// Dialog text values handed to the next task (name / installer file).
    pending_name: []const u8 = "",
    pending_file: []const u8 = "",
    /// Row title of the app being installed from its own "Install" button
    /// ("Affinity Photo", ...), so the source dialog runs "Install <app>".
    pending_install_app: []const u8 = "",
    pending_text2: []const u8 = "",
    pending_switch: u8 = 0,
    pending_renderer: ?u8 = null,
    pending_select: u8 = 0,
    pending_checks: u64 = 0,
    pending_checks_valid: bool = false,
    pending_adopt_path: []const u8 = "",
    clean_form: Form = .{ .action = "Clean", .elems = &[_]Elem{} },
    clean_elems: [2]Elem = undefined,
    clean_opt_buf: [16][110]u8 = undefined,
    clean_opt_str: [16][]const u8 = undefined,
    clean_safe_mask: u64 = 0,
    clean_default_mask: u64 = 0,
    clean_paths: [16][]const u8 = undefined,
    clean_count: usize = 0,
    active_op_name: [80]u8 = undefined,
    active_op_len: usize = 0,
    op_lock: manager_oplock.OperationLock = .{},
    op_lock_prefix_buf: [240]u8 = undefined,
    op_lock_prefix_len: usize = 0,
    op_lock_label_buf: [120]u8 = undefined,
    op_lock_label_len: usize = 0,
    op_history: [8][200]u8 = undefined,
    op_history_lens: [8]usize = @splat(0),
    op_history_head: usize = 0,
    op_history_count: usize = 0,
    log_show_prefix: bool = false,
    prefix_log: std.ArrayList(u8) = .empty,
    host_artifacts: []const manager_hoststate.Artifact = &.{},
    host_loaded: bool = false,
    copy_form: Form = .{ .action = "Copy Settings", .elems = &[_]Elem{} },
    copy_elems: [4]Elem = undefined,
    copy_source_buf: [8][120]u8 = undefined,
    copy_source_str: [8][]const u8 = undefined,
    copy_sources: [8]manager_prefsseed.Settings = undefined,
    copy_source_count: usize = 0,
    copy_check_buf: [9][140]u8 = undefined,
    copy_check_str: [9][]const u8 = undefined,
    copy_letters: [8]manager_prefsseed.DriveLetter = undefined,
    copy_letter_count: usize = 0,
    pending_letters_buf: [40]u8 = undefined,
    uninstall_form: Form = .{ .action = "Uninstall", .elems = &[_]Elem{} },
    uninstall_elems: [2]Elem = undefined,
    uninstall_summary_buf: [1400]u8 = undefined,
    uninstall_target_buf: [std.fs.max_path_bytes]u8 = undefined,
    uninstall_target_len: usize = 0,
    uninstall_target_name_buf: [120]u8 = undefined,
    uninstall_target_name_len: usize = 0,
    uninstall_done_form: Form = .{ .action = "Uninstall Complete", .single_action = true, .elems = &[_]Elem{} },
    uninstall_done_elems: [1]Elem = undefined,
    uninstall_done_buf: [1400]u8 = undefined,
    choose_form: Form = .{ .action = "Choose", .elems = &[_]Elem{} },
    choose_elems: [1]Elem = undefined,
    choose_opt_buf: [8][88]u8 = undefined,
    choose_opt_str: [8][]const u8 = undefined,
    kept_form: Form = .{ .action = "Kept Installer", .elems = &[_]Elem{} },
    kept_elems: [2]Elem = undefined,
    kept_opt_buf: [12][128]u8 = undefined,
    kept_opt_str: [12][]const u8 = undefined,
    kept_paths: [12][]const u8 = undefined,
    kept_count: usize = 0,
    kept_for_oneclick: bool = false,
    clone_form: Form = .{ .action = "Clone", .elems = &[_]Elem{} },
    clone_elems: [4]Elem = undefined,
    clone_opt_buf: [8][200]u8 = undefined,
    clone_opt_str: [8][]const u8 = undefined,
    clone_builds: [8][]const u8 = undefined,
    clone_count: usize = 0,
    first_pick_form: Form = .{ .action = "First Run Pick", .elems = &[_]Elem{} },
    first_pick_elems: [1]Elem = undefined,
    first_pick_buf: [16][220]u8 = undefined,
    first_pick_str: [16][]const u8 = undefined,
    first_pick_paths: [16][]const u8 = undefined,
    first_pick_names: [16][]const u8 = undefined,
    first_pick_count: usize = 0,
    commands_form: Form = .{ .action = "Commands", .elems = &[_]Elem{} },
    commands_elems: [5]Elem = undefined,
    commands_group_buf: [16][200]u8 = undefined,
    commands_group_str: [16][]const u8 = undefined,
    commands_group_names: [16][]const u8 = undefined,
    commands_group_count: usize = 0,
    commands_all: [96]manager_commands.Command = undefined,
    commands_all_count: usize = 0,
    commands_opt_buf: [16][200]u8 = undefined,
    commands_opt_str: [16][]const u8 = undefined,
    commands_cmds: [16]manager_commands.Command = undefined,
    commands_in_menu: [16]bool = @splat(false),
    commands_count: usize = 0,
    commands_total: usize = 0,
    commands_btn_labels: [4][]const u8 = .{ "Copy", "Run", "Add to menu", "Remove from menu" },
    commands_confirm_form: Form = .{ .action = "Commands Run", .elems = &[_]Elem{} },
    commands_confirm_elems: [1]Elem = undefined,
    commands_confirm_text: [320]u8 = undefined,
    commands_pending_index: usize = 0,
    find_form: Form = .{ .action = "Find Installs", .elems = &[_]Elem{} },
    find_elems: [2]Elem = undefined,
    find_opt_buf: [16][280]u8 = undefined,
    find_opt_str: [16][]const u8 = undefined,
    find_paths: [16][]const u8 = undefined,
    find_names: [16][]const u8 = undefined,
    find_managed: [16]bool = @splat(false),
    find_count: usize = 0,
    new_install_form: Form = .{ .action = "New Install", .elems = &[_]Elem{} },
    new_install_elems: [8]Elem = undefined,
    new_install_info_buf: [520]u8 = undefined,
    new_install_info_str: []const u8 = "",
    cancel_confirm_form: Form = .{ .action = "Cancel Task Confirm", .elems = &[_]Elem{} },
    cancel_confirm_elems: [1]Elem = undefined,
    cancel_confirm_text: [520]u8 = undefined,
    /// DPI chosen in the Adjust dialog, handed to the next task.
    pending_dpi: u32 = 96,
    /// Wine build chosen in the Switch dialog, handed to the next task.
    pending_wine_version: []const u8 = "12.0",
    /// One-Click wizard choices (collected across the sequential popups).
    oc_gpu_enabled: bool = true,
    oc_backend: []const u8 = "vkd3d",
    oc_choose_gpu: bool = false,
    /// Log pane scrollback: lines shown above the tail (0 = follow).
    log_scroll: usize = 0,
    log_rect: [4]f64 = @splat(0),
    /// Auto-detected GPU summary, shown by the .gpu elem in install dialogs.
    gpu_info: [160]u8 = undefined,
    gpu_info_len: usize = 0,

    // engine prompt request (question / text / password from a running task)
    prompt_active: bool = false,
    prompt_kind: task_mod.PromptView.Kind = .question,
    prompt_title_buf: [120]u8 = undefined,
    prompt_title_len: usize = 0,
    prompt_msg_buf: [600]u8 = undefined,
    prompt_msg_len: usize = 0,
    prompt_choices: [4][48]u8 = undefined,
    prompt_choice_lens: [4]usize = .{ 0, 0, 0, 0 },
    prompt_n_choices: usize = 0,
    prompt_default: u8 = 0,
    prompt_sel: u8 = 0,
    prompt_input: [8192]u8 = undefined,
    prompt_input_len: usize = 0,

    // interaction plumbing
    hits: [512]Hit = undefined,
    hit_count: usize = 0,
    actions: [128]Action = undefined,
    action_count: usize = 0,
    mouse_x: f64 = 0,
    mouse_y: f64 = 0,
    mouse_down: bool = false,
    current_row: []const u8 = "",

    pub const Scan = types.Scan;


    pub fn init(alloc: std.mem.Allocator, io: std.Io) !*App {
        theme.registerInterFont();
        const app = try alloc.create(App);
        app.* = .{ .alloc = alloc, .io = io, .arena = std.heap.ArenaAllocator.init(alloc) };
        app.logLine("Ready.");
        return app;
    }

    pub fn deinit(self: *App) void {
        if (self.task) |t| {
            t.cancel();
            if (!t.finished()) t.join();
            t.deinit();
            self.task = null;
        }
        self.dropTaskArena();
        self.markOperationEnd("cancelled");
        self.destroySurface();
        self.arena.deinit();
        self.log.deinit(self.alloc);
        self.prefix_log.deinit(self.alloc);
        self.alloc.destroy(self);
    }

    /// Free the per-run plan arena (steps + run context built for a task).
    pub fn dropTaskArena(self: *App) void {
        if (self.task_arena) |a| {
            a.deinit();
            self.alloc.destroy(a);
            self.task_arena = null;
            self.task_steps = null;
        }
    }

    // ------------------------------------------------- surface plumbing --
    pub fn destroySurface(self: *App) void {
        if (self.cr) |cr| cairo.cairo_destroy(cr);
        if (self.surf) |s| cairo.cairo_surface_destroy(s);
        if (self.owns_buf and self.pix.len > 0) {
            if (self.surf_alloc) |a| a.free(self.pix);
        }
        self.surf = null;
        self.cr = null;
        self.pix = &.{};
        self.owns_buf = false;
        self.surf_w = 0;
        self.surf_h = 0;
    }

    /// Paint target: external buffer (live window, zero-copy) or own ARGB32.
    pub fn ensureSurface(self: *App, w: usize, h: usize, ext: ?[]u8, ext_stride: usize) !void {
        if (self.surf != null and self.surf_w == w and self.surf_h == h) return;
        self.destroySurface();
        const wI: c_int = @intCast(w);
        const hI: c_int = @intCast(h);
        if (ext) |buf| {
            self.surf = cairo.cairo_image_surface_create_for_data(buf.ptr, cairo.CAIRO_FORMAT_ARGB32, wI, hI, @intCast(ext_stride));
            self.pix = buf;
            self.stride = ext_stride;
            self.owns_buf = false;
            self.opaque_surface = true;
        } else {
            self.surf = cairo.cairo_image_surface_create(cairo.CAIRO_FORMAT_ARGB32, wI, hI);
            if (self.surf == null) return error.CairoSurface;
            self.stride = @intCast(cairo.cairo_image_surface_get_stride(self.surf.?));
            const data = cairo.cairo_image_surface_get_data(self.surf.?);
            self.pix = data[0..self.stride * h];
            self.owns_buf = true;
            self.opaque_surface = false;
        }
        if (self.surf == null) return error.CairoSurface;
        self.cr = cairo.cairo_create(self.surf.?);
        self.surf_w = w;
        self.surf_h = h;
    }

    pub fn pixels(self: *App) []u8 {
        return self.pix;
    }

    /// Flush cairo's software pipeline into the pixel buffer.
    pub fn flush(self: *App) void {
        if (self.surf) |s| _ = cairo.cairo_surface_flush(s);
    }

    fn nowNs(self: *App) i64 {
        return @intCast(std.Io.Timestamp.now(self.io, .awake).nanoseconds);
    }

    /// True when a text input in a modal is focused and should blink.
    pub fn caretBlinkActive(self: *const App) bool {
        if (self.prompt_active) {
            return self.prompt_kind == .text or self.prompt_kind == .password;
        }
        const form = self.dlg_form orelse return false;
        if (self.dlg_focus_text < 0) return false;
        const fi: usize = @intCast(self.dlg_focus_text);
        if (fi >= form.elems.len) return false;
        const kind = form.elems[fi].kind;
        return kind == .text or kind == .file;
    }

    /// Make the caret visible again after typing, clicking or focusing a field.
    pub fn resetCaretBlink(self: *App) void {
        self.caret_blink_start_ns = self.nowNs();
        self.caret_blink_on = true;
    }

    /// True while a task runs or a text caret needs blinking (drives poll timeouts).
    pub fn needsTicks(self: *App) bool {
        return self.run_active or self.caretBlinkActive();
    }

    /// Poll the engine for a pending prompt request and make it the modal.
    pub fn pollPrompt(self: *App, t: *task_mod.Task) void {
        if (self.prompt_active) return;
        var scratch: task_mod.PromptScratch = .{};
        const p = t.pendingPrompt(&scratch) orelse return;
        self.prompt_kind = p.kind;
        self.prompt_title_len = @min(p.title().len, self.prompt_title_buf.len);
        @memcpy(self.prompt_title_buf[0..self.prompt_title_len], p.title()[0..self.prompt_title_len]);
        self.prompt_msg_len = @min(p.message().len, self.prompt_msg_buf.len);
        @memcpy(self.prompt_msg_buf[0..self.prompt_msg_len], p.message()[0..self.prompt_msg_len]);
        self.prompt_n_choices = p.n_choices;
        for (0..p.n_choices) |i| {
            const ch = p.choice(i);
            self.prompt_choice_lens[i] = @min(ch.len, self.prompt_choices[i].len);
            @memcpy(self.prompt_choices[i][0..self.prompt_choice_lens[i]], ch[0..self.prompt_choice_lens[i]]);
        }
        self.prompt_default = p.default;
        self.prompt_sel = if (p.default < p.n_choices) p.default else 0;
        self.prompt_input_len = 0;
        self.prompt_active = true;
        self.resetCaretBlink();
    }

    pub fn submitPrompt(self: *App, answer: []const u8) void {
        if (self.task) |t| _ = t.answerPrompt(answer);
        self.prompt_active = false;
    }

    pub fn cancelPrompt(self: *App) void {
        if (self.task) |t| t.cancel();
        self.prompt_active = false;
        self.logLine("prompt cancelled");
    }

    /// Consume the running task's progress + log lines into UI state.
    pub fn tick(self: *App, dt_s: f32) void {
        _ = dt_s;
        if (self.caretBlinkActive()) {
            const now = self.nowNs();
            if (self.caret_blink_start_ns == 0) self.caret_blink_start_ns = now;
            const period_ns: i64 = 530 * std.time.ns_per_ms;
            const elapsed = @max(@as(i64, 0), now - self.caret_blink_start_ns);
            self.caret_blink_on = @mod(@divFloor(elapsed, period_ns), 2) == 0;
        } else {
            self.caret_blink_on = true;
            self.caret_blink_start_ns = 0;
        }
        const t = self.task orelse return;
        self.pollPrompt(t);
        var dst: [2048]u8 = undefined;
        var sizes: [16]usize = undefined;
        while (true) {
            const n = t.drainLines(&self.task_log_cursor, &dst, &sizes);
            var off: usize = 0;
            for (sizes[0..n]) |sz| {
                // Task.logLine already persisted these lines to aol.log.
                self.appendLog(dst[off..][0..sz]);
                off += sz;
            }
            if (n < sizes.len) break;
        }
        self.run_progress = @floatCast(t.overall() * 100.0);
        self.run_step_frac = @floatCast(t.stepFrac() * 100.0);
        self.run_elapsed = t.elapsedSeconds();
        self.run_waiting = t.isWaiting();
        var sb: [128]u8 = undefined;
        const sn = t.currentStepName(&sb);
        const cpy = @min(sn.len, self.run_step_label.len);
        @memcpy(self.run_step_label[0..cpy], sn[0..cpy]);
        self.run_step_label_len = cpy;

        if (t.finished()) {
            const st = t.stateOf();
            self.task = null;
            self.run_active = false;
            self.prompt_active = false;
            t.join();
            t.deinit();
            self.dropTaskArena();
            var buf: [128]u8 = undefined;
            const msg = switch (st) {
                .done => std.fmt.bufPrint(&buf, "{s} finished", .{self.runName()}) catch "finished",
                .cancelled => std.fmt.bufPrint(&buf, "{s} cancelled", .{self.runName()}) catch "cancelled",
                else => std.fmt.bufPrint(&buf, "{s} failed", .{self.runName()}) catch "failed",
            };
            const outcome: []const u8 = switch (st) {
                .done => "finished",
                .cancelled => "cancelled",
                else => "failed",
            };
            const was_uninstall = std.mem.eql(u8, self.runName(), "Uninstall");
            self.markOperationEnd(outcome);
            self.status = self.copyStatus(msg);
            self.logLine(msg);
            // Python uninstall resets self.directory to ~/.AffinityLinux (the
            // saved custom location is cleared too); do the same before the
            // doctor rescan so the UI does not keep pointing at the deleted folder.
            if (was_uninstall and st == .done) {
                if (self.home) |h| {
                    if (std.fmt.allocPrint(self.alloc, "{s}/.AffinityLinux", .{h})) |def| self.install_dir = def else |_| {}
                }
            }
            // Refresh the install list and detected state so the result is
            // visible immediately (e.g. the uninstalled prefix disappears).
            self.doctor() catch {};
            if (st == .done and !was_uninstall) flows.maybeAfterDone(self);
            if (was_uninstall) {
                if (st == .done) {
                    self.status = self.copyStatus("Affinity uninstalled");
                    self.logLine("Uninstall complete: prefix, host entries and managed-list entry removed.");
                    self.openUninstallCompleteDialog();
                } else if (st != .cancelled) {
                    self.status = self.copyStatus("Uninstall failed — see the log");
                }
            }
        }
    }

    pub fn copyStatus(self: *App, msg: []const u8) []const u8 {
        const n = @min(msg.len, self.status_buf.len);
        @memcpy(self.status_buf[0..n], msg[0..n]);
        return self.status_buf[0..n];
    }

    pub fn runName(self: *App) []const u8 {
        return self.run_name[0..self.run_name_len];
    }

    // ------------------------------------------------------- doctor scan --
    /// /proc files report size 0, which truncates the streaming reader's
    /// size hint — read them by streaming loop instead (meminfo, cpuinfo).
    pub fn readProcAll(self: *App, path: []const u8, alloc: std.mem.Allocator, max: usize) ?[]u8 {
        return scan_mod.readProcAll(self, path, alloc, max);
    }

    /// Load the managed prefix registry into the Installs page rows. With no
    /// registry yet the design-mockup rows stay as placeholders.
    pub fn loadPrefixes(self: *App, a: std.mem.Allocator) void {
        return scan_mod.loadPrefixes(self, a);
    }

    pub fn selectedPrefixPath(self: *App) []const u8 {
        return scan_mod.selectedPrefixPath(self);
    }

    pub fn selectedPrefixName(self: *App) []const u8 {
        return scan_mod.selectedPrefixName(self);
    }

    pub fn uiCtx(self: *App) manager_ctx.Ctx {
        return scan_mod.uiCtx(self);
    }

    pub fn markOperationStart(self: *App, name: []const u8, operation: []const u8) void {
        return scan_mod.markOperationStart(self, name, operation);
    }

    pub fn markOperationEnd(self: *App, outcome: []const u8) void {
        return scan_mod.markOperationEnd(self, outcome);
    }

    pub fn reloadPrefixLog(self: *App) void {
        return scan_mod.reloadPrefixLog(self);
    }

    pub fn activeLogText(self: *App) []const u8 {
        return scan_mod.activeLogText(self);
    }

    /// Load persisted appearance prefs (font scale + theme) from the
    /// manager settings file under the base directory.
    pub fn loadUiPrefs(self: *App) void {
        return scan_mod.loadUiPrefs(self);
    }

    pub fn saveUiPrefs(self: *App) void {
        return scan_mod.saveUiPrefs(self);
    }

    /// One-line GPU summary for the install dialogs: vendor(s), the bound
    /// driver and the OpenCL state — the "auto detect for amd or nvidia" the
    /// Python does before choosing vkd3d/DXVK.
    pub fn summarizeGpus(self: *App, gpus: []gpu_mod.Gpu, opencl: [][]const u8) void {
        return scan_mod.summarizeGpus(self, gpus, opencl);
    }

    pub fn doctor(self: *App) !void {
        return scan_mod.doctor(self);
    }

    /// Auto-detect the current prefix's install state and the Wine build it
    /// actually uses (running process first, then the ElementalWarriorWine
    /// symlink / build directory) so the UI shows real data instead of
    /// mockup rows.
    pub fn detectCurrentInstall(self: *App, a: std.mem.Allocator, s: *Scan) void {
        return scan_mod.detectCurrentInstall(self, a, s);
    }

    pub fn appendLog(self: *App, msg: []const u8) void {
        self.log.appendSlice(self.alloc, msg) catch return;
        self.log.append(self.alloc, '\n') catch return;
        // bounded: keep the last 4 KB in the on-screen pane (the full log is
        // written to aol.log next to the binary)
        if (self.log.items.len > 8 * 1024) {
            const keep = self.log.items[self.log.items.len - 4096 ..];
            std.mem.copyForwards(u8, self.log.items[0..keep.len], keep);
            self.log.shrinkRetainingCapacity(keep.len);
        }
    }

    pub fn logLine(self: *App, msg: []const u8) void {
        self.appendLog(msg);
        applog.uiLine(msg);
    }

    // ---------------------------------------------------------- drawing ---
    pub fn cornerRadius(r: f64) f64 {
        return widgets.cornerRadius(r);
    }

    pub fn fillRound(self: *App, cr: ?*cairo.cairo_t, x: f64, y: f64, w: f64, h: f64, r: f64, c: Col) void {
        return widgets.fillRound(self, cr, x, y, w, h, r, c);
    }

    pub fn strokeRound(self: *App, cr: ?*cairo.cairo_t, x: f64, y: f64, w: f64, h: f64, r: f64, c: Col, width: f64) void {
        return widgets.strokeRound(self, cr, x, y, w, h, r, c, width);
    }

    pub fn hline(self: *App, cr: ?*cairo.cairo_t, x: f64, y: f64, w: f64, c: Col) void {
        return widgets.hline(self, cr, x, y, w, c);
    }

    pub fn text(self: *App, cr: ?*cairo.cairo_t, x: f64, y: f64, font: []const u8, s: []const u8, c: Col) void {
        return widgets.text(self, cr, x, y, font, s, c);
    }

    /// Single-line text truncated with an ellipsis when wider than max_w,
    /// so card rows never spill past their rounded edge.
    pub fn textElided(self: *App, cr: ?*cairo.cairo_t, x: f64, y: f64, font: []const u8, s: []const u8, c: Col, max_w: f64) void {
        return widgets.textElided(self, cr, x, y, font, s, c, max_w);
    }

    pub fn textSize(self: *App, cr: ?*cairo.cairo_t, font: []const u8, s: []const u8) widgets.Size {
        return widgets.textSize(self, cr, font, s);
    }

    pub fn icon(self: *App, cr: ?*cairo.cairo_t, name: []const u8, cx: f64, cy: f64, px: f64, c: Col) void {
        return widgets.icon(self, cr, name, cx, cy, px, c);
    }

    /// dialog p: wrapped to the dialog width (mockup line-height 1.5). Returns height.
    pub fn textWrap(self: *App, cr: ?*cairo.cairo_t, x: f64, y: f64, w: f64, font: []const u8, s: []const u8, c: Col) f64 {
        return widgets.textWrap(self, cr, x, y, w, font, s, c);
    }

    /// dialog p height when wrapped at w.
    pub fn textWrapH(self: *App, cr: ?*cairo.cairo_t, w: f64, font: []const u8, s: []const u8) f64 {
        return widgets.textWrapH(self, cr, w, font, s);
    }

    /// Nav icon from the vendored Lucide SVG bank, tinted to the rail colour.
    pub fn navIcon(self: *App, cr: ?*cairo.cairo_t, icon_key: []const u8, cx: f64, cy: f64, px: f64, c: Col) void {
        return widgets.navIcon(self, cr, icon_key, cx, cy, px, c);
    }

    // ---- widgets --------------------------------------------------------

    /// Pill button (edge hairline ring, cyan hover ring; gold when primary).
    pub fn button(self: *App, cr: ?*cairo.cairo_t, x: f64, y: f64, label: []const u8, kind: BtnKind, id: u32) f64 {
        return widgets.button(self, cr, x, y, label, kind, id);
    }

    /// Mockup toggle: 38x22 track, 18px knob; checked = cyan.
    pub fn toggle(self: *App, cr: ?*cairo.cairo_t, x: f64, y: f64, on: bool, id: u32) void {
        return widgets.toggle(self, cr, x, y, on, id);
    }

    /// Mockup seg: track + gold checked pill.
    pub fn seg(self: *App, cr: ?*cairo.cairo_t, x: f64, y: f64, opts: []const []const u8, sel_idx: usize, base_id: u32) f64 {
        return widgets.seg(self, cr, x, y, opts, sel_idx, base_id);
    }

    pub fn register(self: *App, x: f64, y: f64, w: f64, h: f64, id: u32) void {
        return widgets.register(self, x, y, w, h, id);
    }

    pub fn inRect(self: *App, x: f64, y: f64, w: f64, h: f64) bool {
        return widgets.inRect(self, x, y, w, h);
    }

    // ---- frame ----------------------------------------------------------

    /// Render one frame.
    pub fn render(self: *App, w: f32, h: f32, input: *const x11.Input) void {
        const cr = self.cr orelse return;
        self.mouse_x = input.mouse_x;
        self.mouse_y = input.mouse_y;
        self.mouse_down = input.mouse_down;
        self.hit_count = 0;
        self.action_count = 0;
        self.dlg_ob_count = 0;

        const fw: f64 = w;
        const fh: f64 = h;

        // On Wayland (ARGB wl_shm), clear to transparent and clip to the
        // rounded outer shell so the desktop shows through the four corners.
        // X11 uses an opaque BGRX buffer, so it keeps the square shell.
        const rounded = !self.opaque_surface;
        if (rounded) {
            cairo.cairo_save(cr);
            cairo.cairo_set_operator(cr, cairo.CAIRO_OPERATOR_CLEAR);
            cairo.cairo_paint(cr);
            cairo.cairo_set_operator(cr, cairo.CAIRO_OPERATOR_OVER);
            helpers.roundedRect(cr, 0, 0, fw, fh, WINDOW_RADIUS);
            cairo.cairo_clip(cr);
        }
        cairo.cairo_set_source_rgb(cr, pal().bar.r, pal().bar.g, pal().bar.b);
        cairo.cairo_paint(cr);

        chrome.drawContent(self, cr, fw, fh);
        if (self.page == .setup) chrome.drawFooter(self, cr, fw, fh);
        chrome.drawRail(self, cr, fh);
        chrome.drawHeader(self, cr, fw);
        // window edge highlight following the rounded shell
        if (rounded) {
            helpers.roundedRect(cr, 0.5, 0.5, fw - 1, fh - 1, WINDOW_RADIUS);
            cairo.cairo_set_source_rgba(cr, 1, 1, 1, 0.19);
            cairo.cairo_set_line_width(cr, 1);
            cairo.cairo_stroke(cr);
        } else {
            self.strokeRound(cr, 0.5, 0.5, fw - 1, fh - 1, 0, rgb.alpha(rgb.hex(0xFFFFFF), 0.19), 1);
        }
        if (self.dlg_form != null) dialogs.drawDialog(self, cr, fw, fh);
        if (self.prompt_active) overlays.drawPrompt(self, cr, fw, fh);
        if (self.sel_menu_open and self.dlg_form == null and !self.prompt_active) {
            overlays.drawSelMenu(self, cr, fw, fh);
        }
        if (rounded) cairo.cairo_restore(cr);
    }

    /// Modal for an engine prompt request (`askPrompt`): a question with
    /// fixed choices, or free text / a password the step needs to continue.
    // ---- pages -----------------------------------------------------------



    pub fn applyWheel(self: *App, visible: f64) void {
        const pi = @intFromEnum(self.page);
        const max = @max(0, self.extents[pi] - visible);
        const target = std.math.clamp(self.scroll[pi], 0, max);
        self.scroll[pi] = target;
    }

    // ---------------------------------------------------------- dialog ----

    // --------------------------------------------------------- input ------

    /// Returns true when anything visible changed.
    pub fn processInput(self: *App, input: *const x11.Input) bool {
        return input_mod.processInput(self, input);
    }

    /// Persist the Protection toggle on the selected managed prefix.
    pub fn saveProtection(self: *App, value: bool) void {
        return dialog_actions.saveProtection(self, value);
    }

    /// Instant explicit confirmation popup before uninstalling (no host scan
    /// blocking the click, no checkbox gate — Cancel or the red Uninstall
    /// button is the whole decision; the task log lists every item removed).
    pub fn openUninstallDialog(self: *App) void {
        return dialog_actions.openUninstallDialog(self);
    }

    pub fn openUninstallCompleteDialog(self: *App) void {
        return dialog_actions.openUninstallCompleteDialog(self);
    }

    /// Build the Clean dialog from the real cleanable items of the selected
    /// prefix (largest first, safe items ticked by default as in the Python).
    pub fn openCleanDialog(self: *App) void {
        return dialog_actions.openCleanDialog(self);
    }

    pub fn rebuildCopyChecks(self: *App, source_index: usize) void {
        return dialog_actions.rebuildCopyChecks(self, source_index);
    }

    pub fn rebuildCopyChecksForPath(self: *App, path: []const u8) void {
        return dialog_actions.rebuildCopyChecksForPath(self, path);
    }

    pub fn openCarrySettingsDialog(self: *App, source: []const u8) void {
        return dialog_actions.openCarrySettingsDialog(self, source);
    }

    pub fn syncSelectionState(self: *App) void {
        return scan_mod.syncSelectionState(self);
    }

    /// Build the Copy Settings dialog from the real settings sources and the
    /// drive letters each one has (per-letter checkboxes as in CarrySettings).
    pub fn openCopySettingsDialog(self: *App) void {
        return dialog_actions.openCopySettingsDialog(self);
    }

    pub fn openChooseDialog(self: *App) void {
        return dialog_actions.openChooseDialog(self);
    }

    /// Kept installers, newest version first, each with its download date.
    pub fn openKeptInstallerDialog(self: *App, for_oneclick: bool) void {
        return dialog_actions.openKeptInstallerDialog(self, for_oneclick);
    }

    /// Clone dialog: real Wine builds of the selected prefix with sizes/notes,
    /// suggested builds ticked, plus the new prefix name.
    pub fn openCloneDialog(self: *App) void {
        return dialog_actions.openCloneDialog(self);
    }

    /// Save the GPU picker's selection to `<prefix>/.gpu_config`. Option 0 is
    /// Auto; option N is the detected GPU at index N-1, written as the
    /// installer's vendor_index id (nvidia_0, amd_0, intel_0...).
    pub fn applyGpuChoice(self: *App) void {
        return dialog_actions.applyGpuChoice(self);
    }

    /// Best-effort clipboard copy: wl-copy on Wayland, xclip/xsel on X11.
    pub fn copyTextToClipboard(self: *App, content: []const u8) bool {
        return platform_actions.copyTextToClipboard(self, content);
    }

    pub fn copyLogToClipboard(self: *App) void {
        return platform_actions.copyLogToClipboard(self);
    }

    pub fn openFolderPath(self: *App, path: []const u8) void {
        return platform_actions.openFolderPath(self, path);
    }

    pub fn openExternalUrl(self: *App, url: []const u8, label: []const u8) void {
        return platform_actions.openExternalUrl(self, url, label);
    }

    pub fn selectedManagerCommand(self: *App) ?manager_commands.Command {
        return platform_actions.selectedManagerCommand(self);
    }

    pub fn openCommandsDialog(self: *App) void {
        return dialog_actions.openCommandsDialog(self);
    }

    pub fn rebuildCommandsList(self: *App, group_idx: usize, prefill_name: bool) void {
        return dialog_actions.rebuildCommandsList(self, group_idx, prefill_name);
    }

    pub fn refreshCommandsSelection(self: *App, cmd_idx: usize, prefill_name: bool) void {
        return dialog_actions.refreshCommandsSelection(self, cmd_idx, prefill_name);
    }

    pub fn openFindDialog(self: *App) void {
        return dialog_actions.openFindDialog(self);
    }

    pub fn openNewInstallDialog(self: *App) void {
        return dialog_actions.openNewInstallDialog(self);
    }

    pub fn refreshNewInstallInfo(self: *App) void {
        return dialog_actions.refreshNewInstallInfo(self);
    }

    pub fn requestCancelTask(self: *App) void {
        return flows.requestCancelTask(self);
    }

    pub fn doCancelTask(self: *App) void {
        return flows.doCancelTask(self);
    }

    pub fn submitFindInstalls(self: *App, move: bool) void {
        return dialog_actions.submitFindInstalls(self, move);
    }

    pub fn handleCommandsButton(self: *App, label: []const u8) void {
        return platform_actions.handleCommandsButton(self, label);
    }

    /// Newest .exe/.msi in `<selected prefix>/Installer/`, if any.
    pub fn findKeptInstaller(self: *App) ?[]const u8 {
        return platform_actions.findKeptInstaller(self);
    }

    pub fn browsePath(self: *App, directory: bool) ?[]const u8 {
        return platform_actions.browsePath(self, directory);
    }

    /// Offer to adopt a pre-existing Affinity install on first run.
    pub fn offerFirstRun(self: *App, install_path: []const u8, suggested_name: []const u8) void {
        return flows.offerFirstRun(self, install_path, suggested_name);
    }

    pub fn offerFirstRunList(self: *App, installs: anytype) void {
        return flows.offerFirstRunList(self, installs);
    }

    pub fn submitFirstRun(self: *App) void {
        return flows.submitFirstRun(self);
    }

    /// Open a form dialog by action name (used by --shot too).
    pub fn openForm(self: *App, action: []const u8) void {
        return flows.openForm(self, action);
    }

    pub fn startOneClickWizard(self: *App) void {
        return flows.startOneClickWizard(self);
    }

    pub fn handleOneClickStep(self: *App, form: *const Form) void {
        return flows.handleOneClickStep(self, form);
    }

    pub fn submitNewInstall(self: *App, form: *const Form) void {
        return flows.submitNewInstall(self, form);
    }

    pub fn writePrefixPref(self: *App, name: []const u8, content: []const u8) void {
        return flows.writePrefixPref(self, name, content);
    }

    pub fn finishOneClickWizard(self: *App) void {
        return flows.finishOneClickWizard(self);
    }

    pub fn continueOneClickAfterGpu(self: *App) void {
        return flows.continueOneClickAfterGpu(self);
    }

    pub fn openDialog(self: *App, title: []const u8, form: *const Form) void {
        return flows.openDialog(self, title, form);
    }

    pub fn maybeShowOmarchyWarning(self: *App) bool {
        return flows.maybeShowOmarchyWarning(self);
    }

    pub fn openOmarchyWarning(self: *App) void {
        return flows.openOmarchyWarning(self);
    }

    pub fn findForm(self: *App, action: []const u8) ?*const Form {
        return flows.findForm(self, action);
    }

    pub fn runNamed(self: *App, name: []const u8) void {
        return flows.runNamed(self, name);
    }

    pub fn stopRun(self: *App, msg: []const u8) void {
        return flows.stopRun(self, msg);
    }

    pub fn handleAction(self: *App, label: []const u8, row_title: []const u8) void {
        return actions.handleAction(self, label, row_title);
    }

};
