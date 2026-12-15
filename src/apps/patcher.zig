//! Affinity v3 (Unified) settings + the Serif.Affinity.dll patch:
//! `install_affinity_settings` / `_install_affinity_settings_thread` /
//! `_seed_settings` / `ensure_patcher_files` / `ensure_return_colors_files`
//! / `build_affinity_patcher` / `run_affinity_patcher` / `patch_affinity_dll`
//! (AffinityLinuxInstaller.py).
//!
//! The settings step exists because a fresh prefix needs the seed files
//! before Affinity v3 saves settings at all — and because the same
//! AppData/Roaming/Affinity directory holds the user's own preferences and
//! RecentFiles.xml, the stock tree is **seeded, not copied over**: only
//! missing files are added (`_seed_settings`). Every install or update that
//! replaced the whole tree wiped preferences and the recent list.
//!
//! The settings-saving patch is a C# patcher built with the host .NET SDK
//! (`dotnet build`) and run on Serif.Affinity.dll; the sources come from the
//! checkout's `Patch/AffinityPatcherSettings` or the source branch. A
//! missing .NET SDK is a skip-with-instructions, not an install abort.

const std = @import("std");
const task_mod = @import("../core/task.zig");
const provision = @import("../wine/provision.zig");
const winetricks = @import("../wine/winetricks.zig");
const fetch = @import("../net/fetch.zig");
const log = @import("../core/applog.zig");
const dotnet_mod = @import("../core/dotnet.zig");

const RunCtx = provision.RunCtx;
const Task = task_mod.Task;
const Io = std.Io;

fn rcOf(t: *Task) *const RunCtx {
    return @ptrCast(@alignCast(t.run_ctx.?));
}

fn homeDir(t: *Task, rc: *const RunCtx) []const u8 {
    if (rc.home.len > 0) return rc.home;
    return @import("../platform/paths.zig").envValue(t.alloc, rc.environ_entries, "HOME") orelse "";
}

/// The Windows username whose AppData gets the settings: an existing user
/// directory first (Public/Default/… excluded), else "Public".
fn windowsUsername(t: *Task, rc: *const RunCtx) ![]const u8 {
    const alloc = t.alloc;
    const users_dir = try std.fmt.allocPrint(alloc, "{s}/drive_c/users", .{rc.prefix_path});
    var d = Io.Dir.openDirAbsolute(t.io, users_dir, .{ .iterate = true }) catch {
        Io.Dir.cwd().createDirPath(t.io, users_dir) catch {};
        return "Public";
    };
    defer d.close(t.io);
    var it = d.iterate();
    while (it.next(t.io) catch null) |e| {
        if (e.kind != .directory) continue;
        const reserved = [_][]const u8{ "Public", "Default", "All Users", "Default User" };
        var is_reserved = false;
        for (reserved) |r| if (std.mem.eql(u8, e.name, r)) {
            is_reserved = true;
        };
        if (!is_reserved) {
            t.logLineFmt("   using existing Windows user: {s}", .{e.name});
            return alloc.dupe(u8, e.name) catch "Public";
        }
    }
    return "Public";
}

/// `_seed_settings`: copy `src_root`'s tree into `dst_root` without
/// overwriting anything that exists. Returns (added, kept) counts.
fn seedSettings(t: *Task, src_root: []const u8, dst_root: []const u8) !struct { added: usize, kept: usize } {
    var added: usize = 0;
    var kept: usize = 0;

    // Walk the source recursively (sorted like the Python's rglob for stable
    // logs: plain walk order is fine, the plan only counts).
    const Walker = struct {
        t: *Task,
        src_root: []const u8,
        dst_root: []const u8,
        added: *usize,
        kept: *usize,

        fn walk(self: @This(), dir_path: []const u8) !void {
            var d = try Io.Dir.openDirAbsolute(self.t.io, dir_path, .{ .iterate = true });
            defer d.close(self.t.io);
            var it = d.iterate();
            while (it.next(self.t.io) catch null) |e| {
                const src = try std.fmt.allocPrint(self.t.alloc, "{s}/{s}", .{ dir_path, e.name });
                const rel = src[self.src_root.len + 1 ..];
                const dst = try std.fmt.allocPrint(self.t.alloc, "{s}/{s}", .{ self.dst_root, rel });
                if (e.kind == .directory) {
                    Io.Dir.cwd().createDirPath(self.t.io, dst) catch {};
                    try self.walk(src);
                    continue;
                }
                if (Io.Dir.cwd().statFile(self.t.io, dst, .{})) |_| {
                    self.kept.* += 1;
                    continue;
                } else |_| {}
                if (std.fs.path.dirname(dst)) |parent| Io.Dir.cwd().createDirPath(self.t.io, parent) catch {};
                Io.Dir.copyFileAbsolute(src, dst, self.t.io, .{}) catch continue;
                if (Io.Dir.cwd().openFile(self.t.io, dst, .{})) |file_const| {
                    var file = file_const;
                    defer file.close(self.t.io);
                    file.setPermissions(self.t.io, .fromMode(0o644)) catch {};
                } else |_| {}
                self.added.* += 1;
            }
        }
    };
    const walker = Walker{ .t = t, .src_root = src_root, .dst_root = dst_root, .added = &added, .kept = &kept };
    try walker.walk(src_root);
    return .{ .added = added, .kept = kept };
}

/// The v3 Settings seed: repo zip → Auxiliary/Settings → the version folder
/// under AppData/Roaming/Affinity/Affinity. Re-running keeps the user's files.
pub fn installAffinitySettings(t: *Task, rc: *const RunCtx) !void {
    const alloc = t.alloc;
    const io = t.io;

    const username = try windowsUsername(t, rc);
    const temp_dir = try std.fmt.allocPrint(alloc, "{s}/.temp_settings", .{rc.prefix_path});
    Io.Dir.cwd().deleteTree(io, temp_dir) catch {};
    try Io.Dir.cwd().createDirPath(io, temp_dir);

    errdefer Io.Dir.cwd().deleteTree(io, temp_dir) catch {};

    t.logLine("   downloading the settings repository…");
    const repo_zip = try std.fmt.allocPrint(alloc, "{s}/AffinityOnLinux.zip", .{temp_dir});
    const repo_url = "https://github.com/seapear/AffinityOnLinux/archive/refs/heads/main.zip";
    try fetch.download(alloc, io, repo_url, repo_zip, &t.cancel_flag, .{ .ctx = @ptrCast(t), .onBytes = &fetchProgress });

    t.logLine("   extracting…");
    const xargv = [_][]const u8{ "unzip", "-q", "-o", repo_zip, "-d", temp_dir };
    t.runCommand(&xargv, .{ .raw = .fromSeconds(180), .clock = .awake }) catch {
        // 7z fallback (the Python's order is the reverse; unzip is in the dep set)
        const out_arg = try std.fmt.allocPrint(alloc, "-o{s}", .{temp_dir});
        const zargv = [_][]const u8{ "7z", "x", "-y", repo_zip, out_arg };
        try t.runCommand(&zargv, .{ .raw = .fromSeconds(180), .clock = .awake });
    };

    // the extracted repo directory (AffinityOnLinux-main or -<ref>)
    var extracted: ?[]const u8 = null;
    {
        var d = try Io.Dir.openDirAbsolute(io, temp_dir, .{ .iterate = true });
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind == .directory and std.mem.startsWith(u8, e.name, "AffinityOnLinux-")) {
                extracted = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ temp_dir, e.name });
                break;
            }
        }
    }
    const repo_dir = extracted orelse {
        t.logLine("   could not find the extracted repository directory");
        return error.Failed;
    };

    // candidate source paths, in the Python's order
    const candidates = [_][]const u8{
        "Auxiliary/Settings/Affinity/3.0/Settings",
        "Auxiliary/Settings/Affinity/Settings",
        "Auxiliary/Settings/Unified/3.0/Settings",
        "Auxiliary/Settings/Unified/Settings",
    };
    var settings_source: ?[]const u8 = null;
    for (candidates) |rel| {
        const p = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ repo_dir, rel });
        if (Io.Dir.cwd().statFile(io, p, .{})) |_| {
            settings_source = p;
            t.logLineFmt("   settings found at {s}", .{rel});
            break;
        } else |_| {}
    }
    const source = settings_source orelse {
        t.logLine("   settings directory not found in the repository");
        return error.Failed;
    };

    // the version folder already in the prefix, else 3.0
    const affinity_appdata = try std.fmt.allocPrint(alloc, "{s}/drive_c/users/{s}/AppData/Roaming/Affinity", .{ rc.prefix_path, username });
    const affinity_dir = try std.fmt.allocPrint(alloc, "{s}/Affinity", .{affinity_appdata});
    var version_folder: []const u8 = "3.0";
    if (Io.Dir.openDirAbsolute(io, affinity_dir, .{ .iterate = true })) |*dir_const| {
        var d = dir_const.*;
        defer d.close(io);
        var it = d.iterate();
        var found: ?[]const u8 = null;
        while (it.next(io) catch null) |e| {
            if (e.kind != .directory) continue;
            if (std.mem.eql(u8, e.name, "3.0")) {
                found = "3.0";
                break;
            }
            if (std.mem.eql(u8, e.name, "2.0")) found = "2.0";
        }
        if (found) |v| version_folder = v;
    } else |_| {}
    t.logLineFmt("   version folder: {s}", .{version_folder});

    const target_dir = try std.fmt.allocPrint(alloc, "{s}/Affinity/{s}/Settings", .{ affinity_dir, version_folder });
    try Io.Dir.cwd().createDirPath(io, target_dir);
    t.logLine("   installing stock settings, keeping any you already have…");
    const counts = try seedSettings(t, source, target_dir);
    if (counts.kept > 0) {
        t.logLineFmt("   kept {d} existing settings file(s) untouched (your preferences and RecentFiles.xml are among them)", .{counts.kept});
    }
    t.logLineFmt("   added {d} missing settings file(s)", .{counts.added});

    Io.Dir.cwd().deleteTree(io, temp_dir) catch {};
}

fn fetchProgress(opaque_ctx: ?*anyopaque, done: u64, total_opt: ?u64) void {
    const t: *Task = @ptrCast(@alignCast(opaque_ctx.?));
    if (total_opt) |total| if (total > 0) t.stepProgress(@as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(total)));
}

// ------------------------------------------------- the DLL patcher -------


/// `ensure_patcher_files`: AffinityPatcher.cs/.csproj into
/// `<prefix>/Patch/AffinityPatcherSettings` — checkout first, then download.
pub fn ensurePatcherFiles(t: *Task, rc: *const RunCtx) !void {
    const alloc = t.alloc;
    const io = t.io;
    const dest_dir = try std.fmt.allocPrint(alloc, "{s}/Patch/AffinityPatcherSettings", .{rc.prefix_path});
    try Io.Dir.cwd().createDirPath(io, dest_dir);

    const files = [_][]const u8{ "AffinityPatcher.cs", "AffinityPatcher.csproj" };
    // checkout root: the binary lives at <root>/zig-out/bin/aol
    const root = checkoutRoot(t);
    for (files) |name| {
        const dest = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dest_dir, name });
        if (Io.Dir.cwd().statFile(io, dest, .{})) |_| continue else |_| {}
        if (root) |r| {
            const src = try std.fmt.allocPrint(alloc, "{s}/Patch/AffinityPatcherSettings/{s}", .{ r, name });
            if (Io.Dir.cwd().statFile(io, src, .{})) |_| {
                try Io.Dir.copyFileAbsolute(src, dest, io, .{});
                t.logLineFmt("   {s} from the checkout", .{name});
                continue;
            } else |_| {}
        }
        const url = try std.fmt.allocPrint(alloc, "https://raw.githubusercontent.com/ryzendew/AffinityOnLinux/main/Patch/AffinityPatcherSettings/{s}", .{name});
        t.logLineFmt("   downloading {s}…", .{name});
        try fetch.download(alloc, io, url, dest, &t.cancel_flag, .{ .ctx = @ptrCast(t), .onBytes = &fetchProgress });
    }
}

/// `ensure_return_colors_files` (silent form; the Apply feature builds it later).
/// Python prefers the 12 MB ZIP (about 2 s) and only falls back to a git
/// clone when the ZIP did not produce ReturnColors/ReturnColors.csproj.
pub fn ensureReturnColorsFiles(t: *Task, rc: *const RunCtx) !void {
    const alloc = t.alloc;
    const io = t.io;
    const dest = try std.fmt.allocPrint(alloc, "{s}/Patch/return-affinity-colors", .{rc.prefix_path});
    // present and complete?
    const csproj = try std.fmt.allocPrint(alloc, "{s}/ReturnColors/ReturnColors.csproj", .{dest});
    if (Io.Dir.cwd().statFile(io, csproj, .{})) |_| return else |_| {}
    if (std.fs.path.dirname(dest)) |parent| Io.Dir.cwd().createDirPath(io, parent) catch {};

    const temp_dir = try std.fmt.allocPrint(alloc, "{s}/.temp_returncolors", .{rc.prefix_path});
    Io.Dir.cwd().deleteTree(io, temp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, temp_dir) catch {};
    Io.Dir.cwd().createDirPath(io, temp_dir) catch {};
    const zip_path = try std.fmt.allocPrint(alloc, "{s}/return-affinity-colors.zip", .{temp_dir});

    var ready = false;
    t.logLine("   downloading ReturnColors ZIP…");
    if (fetch.download(alloc, io, "https://github.com/ShawnTheBeachy/return-affinity-colors/archive/refs/heads/main.zip", zip_path, &t.cancel_flag, .{ .ctx = @ptrCast(t), .onBytes = &fetchProgress })) |_| {
        const xargv = [_][]const u8{ "unzip", "-q", "-o", zip_path, "-d", temp_dir };
        t.runCommand(&xargv, .{ .raw = .fromSeconds(120), .clock = .awake }) catch {};
        const extracted = try std.fmt.allocPrint(alloc, "{s}/return-affinity-colors-main", .{temp_dir});
        const extracted_proj = try std.fmt.allocPrint(alloc, "{s}/ReturnColors/ReturnColors.csproj", .{extracted});
        if (Io.Dir.cwd().statFile(io, extracted_proj, .{})) |_| {
            Io.Dir.cwd().deleteTree(io, dest) catch {};
            Io.Dir.cwd().rename(extracted, Io.Dir.cwd(), dest, io) catch {};
            if (Io.Dir.cwd().statFile(io, csproj, .{})) |_| ready = true else |_| {}
        } else |_| {}
    } else |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: ReturnColors ZIP download failed ({s})", .{@errorName(err)});
    }

    if (!ready) {
        // fallback: git clone (only when git is available)
        if (t.captureCommand(&.{ "bash", "-c", "command -v git" }, .{ .raw = .fromSeconds(5), .clock = .awake }, null)) |_| {
            t.logLine("   ZIP did not produce the project — cloning ReturnColors with git…");
            Io.Dir.cwd().deleteTree(io, dest) catch {};
            if (t.captureCommand(&.{
                "git", "clone", "--depth", "1",
                "https://github.com/ShawnTheBeachy/return-affinity-colors.git",
                dest,
            }, .{ .raw = .fromSeconds(300), .clock = .awake }, null)) |_| {} else |_| {}
            if (Io.Dir.cwd().statFile(io, csproj, .{})) |_| ready = true else |_| {}
        } else |_| {}
    }
    if (!ready) return error.Failed;
}
/// `build_affinity_patcher` + `run_affinity_patcher` + `patch_affinity_dll`:
/// dotnet build → run on Serif.Affinity.dll. Returns when the DLL is patched,
/// skipped-not-failed when the SDK or the DLL is absent (the Python's
/// patch_affinity_dll returns False for "not applicable" and logs a warning
/// for "SDK missing" — both are non-fatal in the update flow).
pub fn patchAffinityDll(t: *Task, rc: *const RunCtx) !void {
    const alloc = t.alloc;
    const io = t.io;

    const dll_path = try std.fmt.allocPrint(alloc, "{s}/drive_c/Program Files/Affinity/Affinity/Serif.Affinity.dll", .{rc.prefix_path});
    _ = Io.Dir.cwd().statFile(io, dll_path, .{}) catch {
        t.logLine("   Serif.Affinity.dll is not installed yet — patching skipped");
        return error.NotInstalled;
    };

    const dotnet = dotnet_mod.ensureDotnetSdk(t, rc) orelse {
        t.logLine("   .NET SDK not found — settings patching skipped");
        t.logLine("   install it manually:  sudo apt install dotnet-sdk-10.0");
        return error.NoSdk;
    };

    try ensurePatcherFiles(t, rc);

    const patch_dir = try std.fmt.allocPrint(alloc, "{s}/Patch/AffinityPatcherSettings", .{rc.prefix_path});
    const csproj = try std.fmt.allocPrint(alloc, "{s}/AffinityPatcher.csproj", .{patch_dir});
    _ = Io.Dir.cwd().statFile(io, csproj, .{}) catch {
        t.logLine("   AffinityPatcher.csproj not found");
        return error.Failed;
    };

    const output_dir = try std.fmt.allocPrint(alloc, "{s}/bin/Release", .{patch_dir});
    Io.Dir.cwd().deleteTree(io, output_dir) catch {};
    t.logLine("   building AffinityPatcher…");
    const bargv = [_][]const u8{
        dotnet, "build", csproj, "-c", "Release", "-o", output_dir,
        "--no-incremental", "-p:BuildProjectReferences=false",
        "/p:DisableImplicitNuGetFallbackFolder=true",
    };
    t.runCommand(&bargv, .{ .raw = .fromSeconds(300), .clock = .awake }) catch {
        t.logLine("   AffinityPatcher build failed");
        return error.Failed;
    };

    // the built patcher: native exe, dll, or exe
    var patcher: ?[]const u8 = null;
    for ([_][]const u8{ "AffinityPatcher", "AffinityPatcher.dll", "AffinityPatcher.exe" }) |name| {
        const cand = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ output_dir, name });
        if (Io.Dir.cwd().statFile(io, cand, .{})) |_| {
            patcher = cand;
            break;
        } else |_| {}
    }
    const exe_path = patcher orelse {
        t.logLine("   built patcher not found at the expected location");
        return error.Failed;
    };

    t.logLine("   running AffinityPatcher on Serif.Affinity.dll…");
    const is_dll = std.mem.endsWith(u8, exe_path, ".dll");
    const run_argv = if (is_dll)
        try alloc.dupe([]const u8, &[_][]const u8{ "dotnet", exe_path, dll_path })
    else
        try alloc.dupe([]const u8, &[_][]const u8{ exe_path, dll_path });
    t.runCommand(run_argv, .{ .raw = .fromSeconds(300), .clock = .awake }) catch {
        t.logLine("   AffinityPatcher failed");
        return error.Failed;
    };
    t.logLine("   Serif.Affinity.dll patched (settings fix)");
    log.info("prefix {s}: Serif.Affinity.dll settings patch applied", .{rc.prefix_path});
}

/// The checkout root when the binary is a build product of one
/// (`<root>/zig-out/bin/aol`) and the tree carries the patch sources.
fn checkoutRoot(t: *Task) ?[]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = @import("../platform/paths.zig").executablePath(t.io, &buf) catch return null;
    const alloc = t.alloc;
    const exe = buf[0..n];
    const exe_dir = std.fs.path.dirname(exe) orelse return null;
    var dir: ?[]const u8 = exe_dir;
    var depth: usize = 0;
    while (dir) |d| : (depth += 1) {
        if (depth > 6) break;
        const probe = std.fmt.allocPrint(alloc, "{s}/Patch/AffinityPatcherSettings", .{d}) catch null;
        if (probe) |pr| {
            if (Io.Dir.cwd().statFile(t.io, pr, .{})) |_| return alloc.dupe(u8, d) catch null else |_| {}
        }
        const shared = std.fmt.allocPrint(alloc, "{s}/share/aol", .{d}) catch null;
        if (shared) |sd| {
            const sp = std.fmt.allocPrint(alloc, "{s}/Patch/AffinityPatcherSettings", .{sd}) catch null;
            if (sp) |pr| {
                if (Io.Dir.cwd().statFile(t.io, pr, .{})) |_| return sd else |_| {}
            }
        }
        dir = std.fs.path.dirname(d);
    }
    return null;
}

// ------------------------------------------------------------- steps -----

/// The "Fix Settings" plan: settings seed, then the DLL patch. Both halves
/// log-and-continue like the Python (a missing SDK or DLL is a warning).
fn fixSettingsStepFn(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    installAffinitySettings(t, rc) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: settings install failed ({s})", .{@errorName(err)});
    };
    patchAffinityDll(t, rc) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: settings patch skipped or failed ({s})", .{@errorName(err)});
    };
}

/// The install flow's "Patch the app binary" row — v3 only; other apps
/// return success (the Python's app_name guard; the plan is only reached
/// with the suite installed).
fn patchBinaryStepFn(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    patchAffinityDll(t, rcOf(t)) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: app binary patch skipped ({s})", .{@errorName(err)});
    };
}

fn installSettingsStepFn(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    installAffinitySettings(t, rcOf(t)) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   warning: settings install failed ({s})", .{@errorName(err)});
    };
}

fn returnColorsDir(t: *Task, rc: *const RunCtx) ?[]const u8 {
    const candidates = [_][]const u8{
        "/Patch/return-affinity-colors/ReturnColors",
        "/Patch/ReturnColors",
    };
    for (candidates) |suffix| {
        const dir = std.fmt.allocPrint(t.alloc, "{s}{s}", .{ rc.prefix_path, suffix }) catch continue;
        const csproj = std.fmt.allocPrint(t.alloc, "{s}/ReturnColors.csproj", .{dir}) catch continue;
        if (Io.Dir.cwd().statFile(t.io, csproj, .{})) |_| return dir else |_| {}
    }
    return null;
}

fn returnColorsExe(t: *Task, dir: []const u8) ?[]const u8 {
    const out_dir = std.fmt.allocPrint(t.alloc, "{s}/bin/Release", .{dir}) catch return null;
    for ([_][]const u8{ "ReturnColors", "ReturnColors.dll", "ReturnColors.exe" }) |name| {
        const cand = std.fmt.allocPrint(t.alloc, "{s}/{s}", .{ out_dir, name }) catch continue;
        if (Io.Dir.cwd().statFile(t.io, cand, .{})) |_| return cand else |_| {}
    }
    return null;
}

fn fetchReturnColorsStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    t.logLine("   checking the Return Colors sources…");
    ensureReturnColorsFiles(t, rc) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   could not fetch Return Colors: {s}", .{@errorName(err)});
        return error.Failed;
    };
    if (returnColorsDir(t, rc) == null) {
        t.logLine("   ReturnColors.csproj is not present after fetching");
        return error.Failed;
    }
    t.logLine("   Return Colors sources are ready");
}

fn buildReturnColorsStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    ensureReturnColorsFiles(t, rc) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   could not fetch Return Colors: {s}", .{@errorName(err)});
        return error.Failed;
    };
    const dir = returnColorsDir(t, rc) orelse {
        t.logLine("   ReturnColors project not found");
        return error.Failed;
    };
    const dotnet = dotnet_mod.ensureDotnetSdk(t, rc) orelse {
        t.logLine("   .NET SDK 10.0+ is required to build ReturnColors");
        t.logLine("   install it manually:  sudo apt install dotnet-sdk-10.0  (or pacman -S dotnet-sdk-10.0)");
        return error.NoSdk;
    };
    const csproj = try std.fmt.allocPrint(t.alloc, "{s}/ReturnColors.csproj", .{dir});
    const out_dir = try std.fmt.allocPrint(t.alloc, "{s}/bin/Release", .{dir});
    Io.Dir.cwd().deleteTree(t.io, out_dir) catch {};
    t.logLineFmt("   building ReturnColors from {s}…", .{dir});
    const argv = [_][]const u8{ dotnet, "build", csproj, "-c", "Release", "-o", out_dir };
    t.runCommand(&argv, .{ .raw = .fromSeconds(600), .clock = .awake }) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   ReturnColors build failed: {s}", .{@errorName(err)});
        return error.Failed;
    };
    const exe = returnColorsExe(t, dir) orelse {
        t.logLineFmt("   built ReturnColors not found at {s}", .{out_dir});
        return error.Failed;
    };
    t.logLineFmt("   built {s}", .{exe});
}

fn applyReturnColorsStep(t: *Task, ctx: ?*const anyopaque) anyerror!void {
    _ = ctx;
    const rc = rcOf(t);
    const affinity_dir = try std.fmt.allocPrint(t.alloc, "{s}/drive_c/Program Files/Affinity/Affinity", .{rc.prefix_path});
    const dll_path = try std.fmt.allocPrint(t.alloc, "{s}/Serif.Affinity.dll", .{affinity_dir});
    if (Io.Dir.cwd().statFile(t.io, dll_path, .{})) |_| {} else |_| {
        t.logLine("   Affinity v3 (Unified) is not installed — Serif.Affinity.dll not found");
        return error.NotInstalled;
    }
    const dir = returnColorsDir(t, rc) orelse {
        t.logLine("   ReturnColors project not found — run the build step first");
        return error.Failed;
    };
    const exe = returnColorsExe(t, dir) orelse {
        t.logLine("   built ReturnColors not found — run the build step first");
        return error.Failed;
    };
    t.logLine("   running ReturnColors colorize…");
    const is_dll = std.mem.endsWith(u8, exe, ".dll");
    var argv_list: std.ArrayList([]const u8) = .empty;
    try argv_list.appendSlice(t.alloc, if (is_dll) &.{ "dotnet", exe } else &.{exe});
    try argv_list.append(t.alloc, "colorize");
    try argv_list.append(t.alloc, affinity_dir);
    t.runCommand(argv_list.items, .{ .raw = .fromSeconds(300), .clock = .awake }) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        t.logLineFmt("   ReturnColors colorize failed: {s}", .{@errorName(err)});
        return error.Failed;
    };
    t.logLine("   Affinity v3 icons restored to their colored versions");
    t.logLine("   restart Affinity v3 to see the change");
    log.info("prefix {s}: ReturnColors colored icons applied", .{rc.prefix_path});
}

pub const steps = struct {
    pub const fetch_return_colors = task_mod.Step{
        .name = "Fetch the Return Colors sources",
        .kind = .real,
        .expected_s = 30,
        .run = &fetchReturnColorsStep,
    };
    pub const build_return_colors = task_mod.Step{
        .name = "Build with the .NET SDK",
        .kind = .real,
        .expected_s = 60,
        .run = &buildReturnColorsStep,
    };
    pub const apply_return_colors = task_mod.Step{
        .name = "Apply colored icons",
        .kind = .real,
        .expected_s = 30,
        .run = &applyReturnColorsStep,
    };
    pub const fix_settings = task_mod.Step{
        .name = "Patch the settings-saving DLL",
        .kind = .real,
        .expected_s = 30,
        .run = &fixSettingsStepFn,
    };
    pub const patch_binary = task_mod.Step{
        .name = "Patch the app binary",
        .kind = .real,
        .expected_s = 60,
        .run = &patchBinaryStepFn,
    };
    pub const install_settings = task_mod.Step{
        .name = "Install Affinity settings",
        .kind = .real,
        .expected_s = 30,
        .run = &installSettingsStepFn,
    };
};

// ------------------------------------------------------------- tests -----

const testing = std.testing;

test "seedSettings adds missing and keeps existing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    const root = "/tmp/aol-patcher-test";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const src = root ++ "/src";
    const dst = root ++ "/dst";
    try std.Io.Dir.cwd().createDirPath(io, src ++ "/sub");
    try std.Io.Dir.cwd().createDirPath(io, dst);

    // source: one file, one in a subdir
    for ([_][]const u8{ src ++ "/Settings.xml", src ++ "/sub/RecentFiles.xml" }) |p| {
        const f = try std.Io.Dir.cwd().createFile(io, p, .{ .truncate = true });
        defer f.close(io);
        var wbuf: [64]u8 = undefined;
        var w = f.writer(io, &wbuf);
        try w.interface.writeAll("stock\n");
        try w.interface.flush();
    }
    // destination already has one of them, with different content
    {
        const f = try std.Io.Dir.cwd().createFile(io, dst ++ "/Settings.xml", .{ .truncate = true });
        defer f.close(io);
        var wbuf: [64]u8 = undefined;
        var w = f.writer(io, &wbuf);
        try w.interface.writeAll("user's own\n");
        try w.interface.flush();
    }

    const t = try task_mod.Task.init(a, io, "seed-test", &.{});
    defer a.destroy(t);
    const counts = try seedSettings(t, src, dst);
    try testing.expectEqual(@as(usize, 1), counts.added);
    try testing.expectEqual(@as(usize, 1), counts.kept);

    // kept means kept: the user's content survived
    const text = try std.Io.Dir.cwd().readFileAlloc(io, dst ++ "/Settings.xml", a, .limited(1024));
    try testing.expectEqualStrings("user's own\n", text);
    // added means added: the missing one is there
    const text2 = try std.Io.Dir.cwd().readFileAlloc(io, dst ++ "/sub/RecentFiles.xml", a, .limited(1024));
    try testing.expectEqualStrings("stock\n", text2);
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
}

test "windowsUsername skips reserved dirs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const root = "/tmp/aol-patcher-users";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    // a prefix-shaped dir: users/Public + users/Default only → "Public"
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/drive_c/users/Public");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/drive_c/users/Default");
    const t = try task_mod.Task.init(a, io, "user-test", &.{});
    defer a.destroy(t);
    const rc = RunCtx{ .prefix_path = root, .home = "/tmp" };
    const u = try windowsUsername(t, &rc);
    try testing.expectEqualStrings("Public", u);
    // a real user wins over Public
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/drive_c/users/matt");
    const user2 = try windowsUsername(t, &rc);
    try testing.expectEqualStrings("matt", user2);
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
}
