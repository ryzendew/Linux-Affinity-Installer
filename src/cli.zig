const std = @import("std");
const distro_mod = @import("platform/distro.zig");
const gpu_mod = @import("platform/gpu.zig");
const pins_mod = @import("platform/pins.zig");
const paths_mod = @import("platform/paths.zig");
const provision = @import("wine/provision.zig");
const fetch = @import("net/fetch.zig");
const task_mod = @import("core/task.zig");
const plans_mod = @import("core/plans.zig");
const applog = @import("core/applog.zig");
const reg_mod = @import("wine/reg.zig");
const winetricks_mod = @import("wine/winetricks.zig");
const manager_ctx = @import("manager/ctx.zig");
const manager_registry = @import("manager/registry.zig");
const manager_probe = @import("manager/probe.zig");
const manager_prefixstate = @import("manager/prefixstate.zig");
const manager_commands = @import("manager/commands.zig");
const manager_release = @import("manager/release.zig");
const manager_renderer = @import("manager/renderer.zig");
const manager_discover = @import("manager/discover.zig");
const health = @import("health.zig");

pub fn homeOf(alloc: std.mem.Allocator, environ: std.process.Environ) []const u8 {
    // scan the raw POSIX environment for HOME=
    for (environ.block.view().slice) |entry| {
        const s = std.mem.span(entry);
        if (std.mem.startsWith(u8, s, "HOME=")) return alloc.dupe(u8, s[5..]) catch "~";
    }
    return "~";
}

pub fn printHelp() !void {
    std.debug.print(
        \\aol — Affinity on Linux (native)
        \\  --install-dir DIR        install into DIR instead of ~/.AffinityLinux (or $AFFINITY_INSTALL_DIR)
        \\  --installer-file EXE     install from EXE instead of downloading (or $AFFINITY_INSTALLER_FILE)
        \\  (no command)             launch the GUI (default)
        \\  doctor                   scan distro / gpus / opencl / prefix (real reads)
        \\  pins                     list pinned download assets (sha256)
        \\  plans                    list the task plans an action runs
        \\  task <plan>              run a task plan headless (JSON event stream)
        \\  manager <cmd> [...]      multi-prefix engine (list, add, forget, probe, commands, version, renderer)
        \\  verify-pin <pin> <file>  verify a file against a pin; refuse on mismatch
        \\  crypt32                 force builtin crypt32 in the prefix (debug)
        \\  fetch <url> <dest>      download a URL to a file (debug; sha256 printed)
        \\  gui [--bench|--shot <page>] gui variants for timing / review
        \\
    , .{});
}

pub fn cmdDoctor(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ) !void {
    var w: std.ArrayList(u8) = .empty;
    defer w.deinit(alloc);

    const home = homeOf(alloc, environ);
    const entries = environ.block.view().slice;
    var d = distro_mod.detect(alloc, io) catch distro_mod.Distro{};
    if (!d.omarchy) d.omarchy = distro_mod.detectOmarchy(io, home, entries);
    w.appendSlice(alloc, "== distro ==\n") catch {};
    w.print(alloc, "pretty_name : {s}\nid          : {s}\nversion_id  : {s}\nfamily      : {s}\nkernel      : {s}\nomarchy     : {}\n", .{ d.pretty_name, d.id, d.version_id, @tagName(d.family()), d.kernel, d.omarchy }) catch {};
    if (d.omarchy) w.appendSlice(alloc, "warning     : Omarchy is not supported; expect bugs and unsupported behavior\n") catch {};

    const gpus = gpu_mod.scan(alloc, io) catch &.{};
    w.appendSlice(alloc, "== gpu ==\n") catch {};
    if (gpus.len == 0) {
        w.appendSlice(alloc, "none found under /sys/class/drm\n") catch {};
    } else for (gpus) |g| {
        w.print(alloc, "{s}: vendor {s} ({s}) driver {s}\n", .{ g.drm_node, g.vendor_id, gpu_mod.vendorName(g.vendor), g.driver }) catch {};
    }

    const ocl = gpu_mod.openclVendors(alloc, io) catch &.{};
    w.appendSlice(alloc, "== opencl ==\n") catch {};
    if (ocl.len == 0) {
        w.appendSlice(alloc, "no ICDs in /etc/OpenCL/vendors\n") catch {};
    } else for (ocl) |icd| {
        w.print(alloc, "icd: {s}\n", .{icd}) catch {};
    }

    const pfx = paths_mod.installDirIo(alloc, io, environ.block.view().slice, home) catch try std.fmt.allocPrint(alloc, "{s}/.AffinityLinux", .{home});
    w.appendSlice(alloc, "== prefix ==\n") catch {};
    w.print(alloc, "path : {s}\n", .{pfx}) catch {};
    var exists = false;
    var is_pfx = false;
    if (std.Io.Dir.cwd().openDir(io, pfx, .{})) |dd| {
        var dir = dd;
        defer dir.close(io);
        exists = true;
        if (dir.access(io, "drive_c", .{})) |_| {
            is_pfx = true;
        } else |_| {}
    } else |_| {}
    w.print(alloc, "exists: {} | drive_c: {}\n", .{ exists, is_pfx }) catch {};

    const comps = health.detect(alloc, io, home, entries, pfx);
    w.appendSlice(alloc, "== components ==\n") catch {};
    w.print(alloc, "webview2      : {s}\n", .{if (comps.webview2) "installed" else "not installed"}) catch {};
    w.print(alloc, "dotnet48      : {s}\n", .{if (comps.dotnet48) "installed" else "not installed"}) catch {};
    w.print(alloc, "corefonts     : {s}\n", .{if (comps.corefonts) "installed" else "not installed"}) catch {};
    w.print(alloc, "tahoma        : {s}\n", .{if (comps.tahoma) "installed" else "not installed"}) catch {};
    w.print(alloc, "vcrun2022     : {s}\n", .{if (comps.vcrun2022) "installed" else "not installed"}) catch {};
    w.print(alloc, "msxml3        : {s}\n", .{if (comps.msxml3) "installed" else "not installed"}) catch {};
    w.print(alloc, "msxml6        : {s}\n", .{if (comps.msxml6) "installed" else "not installed"}) catch {};
    w.print(alloc, "winmetadata   : {s}\n", .{if (comps.winmetadata) "installed" else "not installed"}) catch {};
    w.print(alloc, "winrt_facades : {s}\n", .{if (comps.winrt_facades) "installed" else "not installed"}) catch {};
    w.print(alloc, "vkd3d         : {s}{s}{s}\n", .{ if (comps.vkd3d) "installed" else "not installed", if (comps.vkd3d and comps.vkd3d_version.len > 0) " " else "", comps.vkd3d_version }) catch {};
    w.print(alloc, "dxvk          : {s}\n", .{if (comps.dxvk) "installed" else "not installed"}) catch {};
    w.print(alloc, "renderer      : {s}\n", .{if (comps.renderer_configured) comps.renderer else "not set"}) catch {};
    if (comps.backend_preference.len > 0) w.print(alloc, "gpu preference: {s}\n", .{comps.backend_preference}) catch {};
    w.print(alloc, "opencl_pref   : {}\n", .{comps.opencl_enabled}) catch {};
    w.print(alloc, "plugin_loader : {} | winefix: {}\n", .{ comps.plugin_loader, comps.winefix }) catch {};
    w.print(alloc, "handler       : {} | app_menu: {} | sign_in_links: {}\n", .{ comps.affinity_handler, comps.desktop_entry, comps.url_handler and comps.url_handler_default }) catch {};

    const deps = health.detectSystemDeps(alloc, io, home, entries);
    w.appendSlice(alloc, "== system deps ==\n") catch {};
    w.print(alloc, "wine={} winetricks={} wget={} curl={} tar={} jq={} archive={s} zstd={s} xz={s} dotnet_sdk={}\n", .{
        deps.wine, deps.winetricks, deps.wget, deps.curl, deps.tar, deps.jq,
        if (deps.archive_tool.len > 0) deps.archive_tool else "none",
        if (deps.zstd_tool.len > 0) deps.zstd_tool else "none",
        if (deps.xz_tool.len > 0) deps.xz_tool else "none",
        deps.dotnet_sdk,
    }) catch {};
    if (deps.missing_required.len > 0) {
        w.appendSlice(alloc, "missing required:") catch {};
        for (deps.missing_required) |m| w.print(alloc, " {s}", .{m}) catch {};
        w.append(alloc, '\n') catch {};
    } else {
        w.appendSlice(alloc, "missing required: none\n") catch {};
    }
    if (deps.missing_optional.len > 0) {
        w.appendSlice(alloc, "missing optional:") catch {};
        for (deps.missing_optional) |m| w.print(alloc, " {s}", .{m}) catch {};
        w.append(alloc, '\n') catch {};
    } else {
        w.appendSlice(alloc, "missing optional: none\n") catch {};
    }

    try std.Io.File.stdout().writeStreamingAll(io, w.items);
}

pub fn cmdPlans() !void {
    for (plans_mod.plan_names) |n| {
        const steps = plans_mod.forAction(n) orelse continue;
        var buf: [128]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{d:3} steps  {s}", .{ steps.len, n }) catch n;
        std.debug.print("{s}\n", .{line});
    }
}

pub fn cmdManager(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, args: []const []const u8) !void {
    const home = homeOf(alloc, environ);
    const entries = environ.block.view().slice;
    const ctx = manager_ctx.Ctx{ .alloc = alloc, .io = io, .home = home, .environ = entries };
    const sub = if (args.len > 0) args[0] else "list";
    if (std.mem.eql(u8, sub, "help") or std.mem.eql(u8, sub, "--help")) {
        std.debug.print(
            \\aol manager <command>
            \\  list                        list managed prefixes with state
            \\  add <name> <path>           manage an existing prefix
            \\  forget <name>               stop managing (directory untouched)
            \\  probe <name|path>           filesystem facts about a prefix
            \\  commands <prefix-path>      launch/tool commands + copyable shell lines
            \\  version <installer.exe>     read the Affinity version from a PE resource
            \\  renderer <prefix-path>      restore renderer=vulkan if it is missing
            \\  find                        discover Wine prefixes worth managing
            \\
        , .{});
        return;
    }
    if (std.mem.eql(u8, sub, "find")) {
        const found = manager_discover.findInstallations(&ctx, &.{}) catch |err| {
            std.debug.print("discovery failed: {s}\n", .{@errorName(err)});
            return;
        };
        if (found.len == 0) {
            std.debug.print("no Wine prefixes found\n", .{});
            return;
        }
        for (found) |i| {
            std.debug.print("{s}{s}  affinity={}  {s}  (manage as {s})\n", .{
                i.path, if (i.managed_as != null) " [managed]" else "",
                i.has_affinity, i.wine orelse "-", i.suggested_name,
            });
        }
        return;
    }
    if (std.mem.eql(u8, sub, "version")) {
        if (args.len < 2) return printHelp();
        const rel = manager_release.ofFile(alloc, io, args[1]) catch {
            std.debug.print("could not read the version from {s}\n", .{args[1]});
            return;
        };
        std.debug.print("Affinity {s} ({d} bytes)\n", .{ rel.version, rel.size });
        return;
    }
    if (std.mem.eql(u8, sub, "commands")) {
        if (args.len < 2) return printHelp();
        const prefix = ctx.expandHome(args[1]) catch return;
        const cmds = try manager_commands.forPrefix(&ctx, alloc, prefix);
        for (cmds) |c| {
            std.debug.print("[{s}] {s}\n  {s}\n", .{ c.group, c.label, try c.shell(alloc) });
        }
        return;
    }
    if (std.mem.eql(u8, sub, "renderer")) {
        if (args.len < 2) return printHelp();
        const changed = manager_renderer.restoreVulkan(&ctx, args[1]) catch |err| {
            std.debug.print("renderer check failed: {s}\n", .{@errorName(err)});
            return;
        };
        std.debug.print("{s}\n", .{if (changed) "renderer=vulkan restored" else "no change needed"});
        return;
    }
    if (std.mem.eql(u8, sub, "probe")) {
        if (args.len < 2) return printHelp();
        const facts = try manager_probe.describe(&ctx, args[1]);
        std.debug.print("path: {s}\nexists: {}\nis_prefix: {}\nhas_affinity: {}\naffinity_version: {s}\nwine: {s}\nrunning: {}\n", .{
            facts.path, facts.exists, facts.is_prefix, facts.has_affinity,
            facts.affinity_version orelse "-", facts.wine orelse "-", facts.running,
        });
        return;
    }
    var reg = manager_registry.Registry.init(&ctx, null) catch |err| {
        std.debug.print("cannot load registry: {s}\n", .{@errorName(err)});
        return;
    };
    defer reg.deinit();
    if (std.mem.eql(u8, sub, "list")) {
        if (reg.entries.items.len == 0) {
            std.debug.print("no managed prefixes (base: {s})\n", .{try manager_registry.baseDir(&ctx)});
            return;
        }
        for (reg.entries.items) |*e| {
            const facts = manager_probe.describe(&ctx, e.path) catch manager_probe.Facts{};
            const st = manager_prefixstate.classify(&ctx, e.path, e.info(), facts) catch manager_prefixstate.State{ .name = "unknown", .label = "Unknown", .detail = "" };
            std.debug.print("{s:24} {s:18} {s} — {s}\n", .{ e.name, st.label, e.path, st.detail });
        }
        return;
    }
    if (std.mem.eql(u8, sub, "add")) {
        if (args.len < 3) return printHelp();
        const entry = reg.add(args[1], args[2], .{}) catch |err| {
            std.debug.print("could not add: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        std.debug.print("added {s} → {s}\n", .{ entry.name, entry.path });
        return;
    }
    if (std.mem.eql(u8, sub, "forget")) {
        if (args.len < 2) return printHelp();
        _ = reg.forget(args[1]) catch |err| {
            std.debug.print("could not forget: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        std.debug.print("forgot {s} (directory left alone)\n", .{args[1]});
        return;
    }
    if (std.mem.eql(u8, sub, "recover")) {
        const changed = reg.recover() catch |err| {
            std.debug.print("recover failed: {s}\n", .{@errorName(err)});
            return;
        };
        std.debug.print("recovered {d} interrupted operation(s)\n", .{changed.len});
        return;
    }
    std.debug.print("unknown manager command: {s}\n", .{sub});
}

pub fn printEvent(ctx: ?*anyopaque, event: []const u8) void {
    _ = ctx;
    std.debug.print("{s}\n", .{event});
}

/// The CLI's prompt responder: `runBlocking` has no second thread, so the
/// engine calls this synchronously from inside `askPrompt`. Reads stdin.
/// The io the CLI reads prompt answers through (set by cmdTask).
var cli_io: std.Io = undefined;

/// Static answer storage: the prompt callback returns slices that the task
/// copies immediately, so it must not point at a stack frame that has ended.
var cli_answer_buf: [8192]u8 = undefined;

pub fn cliPrompt(ctx: ?*anyopaque, p: *const task_mod.PromptView) ?[]const u8 {
    _ = ctx;
    const out = &cli_answer_buf;
    const w = std.debug.print;
    if (p.kind == .password) {
        w("\n{s}\n{s}\npassword: ", .{ p.title, p.message });
    } else {
        w("\n{s}\n{s}", .{ p.title, p.message });
        const texts = p.choiceTexts();
        for (texts[0..p.choice_lens.len], 0..) |c, i| {
            const mark: []const u8 = if (i == p.default) " (default)" else "";
            w("\n  [{d}] {s}{s}", .{ i + 1, c, mark });
        }
        w("\nchoice: ", .{});
    }
    var buf: [8192]u8 = undefined;
    var reader = std.Io.File.stdin().reader(cli_io, &buf);
    var r: *std.Io.Reader = &reader.interface;
    const line = r.takeDelimiterExclusive('\n') catch return null;
    if (line.len > out.len) return null;
    if (line.len == 0) {
        // Blank answer picks the default choice for question prompts.
        if (p.kind == .question and p.choice_lens.len > 0 and p.default < p.choice_lens.len) {
            const cbuf = out[0..48];
            const len = p.choice_lens[p.default];
            if (len <= cbuf.len) {
                @memcpy(cbuf[0..len], p.choices[p.default][0..len]);
                return cbuf[0..len];
            }
        }
        return null;
    }
    // the line lives in the reader's buffer, which dies with this frame —
    // copy into the caller-owned buffer before returning
    const answer = out[0..line.len];
    @memcpy(answer, line);
    if (p.kind == .question) {
        const idx = std.fmt.parseInt(u8, answer, 10) catch {
            // accept the choice text itself
            for (p.choice_lens, 0..) |len, i| {
                if (std.mem.eql(u8, answer, p.choices[i][0..len])) {
                    return answer;
                }
            }
            return null;
        };
        if (idx == 0 or idx > p.choice_lens.len) return null;
        const cbuf = out[0..48];
        @memcpy(cbuf[0..p.choice_lens[idx - 1]], p.choices[idx - 1][0..p.choice_lens[idx - 1]]);
        return cbuf[0..p.choice_lens[idx - 1]];
    }
    return answer;
}

fn ensurePrefixPref(alloc: std.mem.Allocator, io: std.Io, prefix: []const u8, name: []const u8, content: []const u8) void {
    const path = std.fmt.allocPrint(alloc, "{s}/{s}", .{ prefix, name }) catch return;
    if (std.Io.Dir.cwd().access(io, path, .{})) |_| return else |_| {}
    std.Io.Dir.cwd().createDirPath(io, prefix) catch {};
    const f = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true }) catch return;
    defer f.close(io);
    f.writeStreamingAll(io, content) catch {};
}

pub fn cmdTask(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, name: []const u8) !void {
    // real steps need a run context: where to install, which Wine build, and
    // the env triple winetricks builds its child environment from
    const home = homeOf(alloc, environ);
    const entries = environ.block.view().slice;
    const rc = try alloc.create(provision.RunCtx);
    rc.* = .{
        .prefix_path = paths_mod.installDirIo(alloc, io, entries, home) catch try std.fmt.allocPrint(alloc, "{s}/.AffinityLinux", .{home}),
        .home = home,
        .environ_entries = entries,
    };
    // "Install Photo" / "Update Publisher" — the plan runs for that app
    const split = plans_mod.splitActionApp(name);
    // Python's Set Up / One-Click own the OpenCL/backend preference files;
    // headless CLI runs must seed the defaults the GUI wizard would write.
    if (std.mem.eql(u8, split.action, "Set Up") or std.mem.eql(u8, split.action, "One-Click Install")) {
        ensurePrefixPref(alloc, io, rc.prefix_path, ".opencl_enabled", "1");
        ensurePrefixPref(alloc, io, rc.prefix_path, ".dxvk_vkd3d_preference", "vkd3d");
    }
    rc.app_code = split.app_code;
    rc.retry_all_components = std.mem.eql(u8, split.action, "Install Components");
    const built = plans_mod.build(alloc, split.action, rc) catch null;
    const steps: []const task_mod.Step = built orelse plans_mod.forActionOrDefault(split.action);
    const t = try task_mod.Task.init(alloc, io, name, steps);
    defer t.deinit();
    if (paths_mod.envValue(alloc, entries, "AFFINITY_STALL_TIMEOUT")) |raw| {
        if (std.fmt.parseInt(u32, std.mem.trim(u8, raw, " \t\r\n"), 10)) |secs| {
            if (secs > 0) t.stall_override_secs = secs;
        } else |_| {}
    }
    cli_io = io;
    t.emit_fn = &printEvent;
    t.prompt_fn = &cliPrompt;
    t.run_ctx = rc;
    t.runBlocking();
    std.debug.print("# {s}: {s}\n", .{ name, @tagName(t.stateOf()) });
    std.process.exit(switch (t.stateOf()) {
        .done => 0,
        .cancelled => 130,
        else => 1,
    });
}

pub fn cmdCrypt32(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ) !void {
    const home = homeOf(alloc, environ);
    const entries = environ.block.view().slice;
    const rc = try alloc.create(provision.RunCtx);
    rc.* = .{
        .prefix_path = paths_mod.installDirIo(alloc, io, entries, home) catch try std.fmt.allocPrint(alloc, "{s}/.AffinityLinux", .{home}),
        .home = home,
        .environ_entries = entries,
    };
    var t = try task_mod.Task.init(alloc, io, "crypt32", &.{winetricks_mod.steps.crypt32_step});
    defer t.deinit();
    t.run_ctx = rc;
    t.emit_fn = &printEvent;
    t.runBlocking();
    std.debug.print("# crypt32: {s}\n", .{@tagName(t.stateOf())});
}

pub fn cmdFetch(alloc: std.mem.Allocator, io: std.Io, url: []const u8, dest: []const u8) !void {
    var t = try task_mod.Task.init(alloc, io, "fetch", &.{});
    defer t.deinit();
    fetch.download(alloc, io, url, dest, null, .{
        .ctx = @ptrCast(&t),
        .onBytes = &fetchWatch,
    }) catch |err| {
        std.debug.print("fetch failed: {s}\n", .{@errorName(err)});
        applog.err("fetch {s} failed: {s}", .{ url, @errorName(err) });
        std.process.exit(1);
    };
    std.debug.print("downloaded {s}\n", .{dest});
}

pub fn fetchWatch(opaque_ctx: ?*anyopaque, done: u64, total: ?u64) void {
    _ = opaque_ctx;
    _ = done;
    _ = total;
}

pub fn cmdPins() !void {
    for (pins_mod.all) |p| {
        std.debug.print("{s:22} {s}  ({s})\n", .{ p.name, &p.sha256, p.note });
    }
}

pub fn cmdVerifyPin(alloc: std.mem.Allocator, io: std.Io, name: []const u8, path: []const u8) !void {
    const pin = pins_mod.byName(name) orelse {
        std.debug.print("no such pin: {s}\nknown pins:\n", .{name});
        return cmdPins();
    };
    const outcome = pins_mod.verifyFile(pin, path, alloc, io) catch {
        std.debug.print("cannot read: {s}\n", .{path});
        std.process.exit(2);
    };
    switch (outcome) {
        .match => {
            std.debug.print("OK    {s} matches pin {s}\n", .{ path, pin.name });
            applog.info("pin '{s}' verified for {s}", .{ pin.name, path });
        },
        .mismatch => {
            std.debug.print("REFUSED {s} is not {s} — not installing it\n", .{ path, pin.name });
            applog.err("PIN REFUSAL: {s} is not '{s}' — not installing it", .{ path, pin.name });
            std.process.exit(1);
        },
        .file_not_found => {
            std.debug.print("cannot read: {s}\n", .{path});
            applog.warn("pin verify: cannot read {s}", .{path});
            std.process.exit(2);
        },
    }
}

