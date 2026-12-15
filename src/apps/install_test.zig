//! Tests split out from src/apps/install.zig.

const std = @import("std");
const testing = std.testing;
const mod = @import("install.zig");

const task_mod = @import("../core/task.zig");
const provision = @import("../wine/provision.zig");
const winetricks = @import("../wine/winetricks.zig");
const reg = @import("../wine/reg.zig");
const applog = @import("../core/applog.zig");
const paths = @import("../platform/paths.zig");
const affinity = @import("affinity.zig");
const fetch = @import("../net/fetch.zig");
const desktop_mod = @import("desktop.zig");
const winmeta_mod = @import("winmeta.zig");
const patcher_mod = @import("patcher.zig");
const render_mod = @import("render.zig");
const pluginloader_mod = @import("pluginloader.zig");
const paths_mod = @import("install/paths.zig");
const staging = @import("install/staging.zig");
const launch = @import("install/launch.zig");
const RunCtx = mod.RunCtx;
const installer_dir_name = mod.installer_dir_name;
const installerPath = mod.installerPath;
const v3ExePath = mod.v3ExePath;
const appExePath = mod.appExePath;
const sanitizeFilename = mod.sanitizeFilename;
const wineInstallerEntryNames = mod.wineInstallerEntryNames;
const detectAppNameFromFilename = mod.detectAppNameFromFilename;
const removeWineInstallerEntries = mod.removeWineInstallerEntries;
const steps = mod.steps;
const Clock = std.Io.Clock;
const Io = std.Io;
const updaterMarkerPath = paths_mod.updaterMarkerPath;
const appLayoutFor = paths_mod.appLayoutFor;
const displayLogName = paths_mod.displayLogName;
const StagedInstaller = staging.StagedInstaller;
const stageInstaller = staging.stageInstaller;
const writeStagedInstaller = staging.writeStagedInstaller;
const readStagedInstaller = staging.readStagedInstaller;
const appInstalled = launch.appInstalled;
const v3Installed = launch.v3Installed;
const rcOf = launch.rcOf;
const firstVersionLine = launch.firstVersionLine;
const systemWineMatchesPrefix = launch.systemWineMatchesPrefix;
const installerActivity = launch.installerActivity;
const pollInstallerActivity = launch.pollInstallerActivity;
const findSetupWindow = launch.findSetupWindow;
const processInPrefix = launch.processInPrefix;
const executableOnPath = launch.executableOnPath;
const bringSetupWindowForward = launch.bringSetupWindowForward;
const runSetupWindow = launch.runSetupWindow;
const runInstallerAndWait = launch.runInstallerAndWait;
const finishLayout = launch.finishLayout;
const toWindowsPath = launch.toWindowsPath;
const zMap = launch.zMap;
const has7z = launch.has7z;
const installFromMsi = launch.installFromMsi;



test "paths" {
    const rc = RunCtx{ .prefix_path = "/tmp/pfx" };
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings("/tmp/pfx/Installer/Affinity-x64.exe", installerPath(&rc, &buf));
    try testing.expectEqualStrings(
        "/tmp/pfx/drive_c/Program Files/Affinity/Affinity/Affinity.exe",
        v3ExePath(&rc, &buf),
    );
}

test "sanitize_filename follows the Python" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("Affinity-x64.exe", try sanitizeFilename(a, "Affinity x64.exe"));
    // every replaced char becomes '-', then doubled dashes fold — the
    // trailing one next to '.exe' stays, exactly like the Python's fold
    try testing.expectEqualStrings("Affinity-3.3-x64-.exe", try sanitizeFilename(a, "Affinity (3.3) [x64].exe"));
    // doubled dashes fold
    try testing.expectEqualStrings("Affinity-3.3-.exe", try sanitizeFilename(a, "Affinity  (3.3).exe"));
}

test "custom installer filename detection follows install_from_file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("Photo", detectAppNameFromFilename(a, "Affinity-Photo-2.exe") orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("Designer", detectAppNameFromFilename(a, "affinity_designer_x64.exe") orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("Publisher", detectAppNameFromFilename(a, "releasepublisher.exe") orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("Add", detectAppNameFromFilename(a, "Affinity x64.exe") orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("Add", detectAppNameFromFilename(a, "AffinityX64.exe") orelse return error.TestUnexpectedResult);
    // photo wins over the unified pattern even with affinity+x64 present
    try testing.expectEqualStrings("Photo", detectAppNameFromFilename(a, "affinity photo x64.exe") orelse return error.TestUnexpectedResult);
    try testing.expect(detectAppNameFromFilename(a, "notepad.exe") == null);
    try testing.expect(detectAppNameFromFilename(a, "setup.exe") == null);
}

test "app layout and display names cover the four codes" {
    const add = appLayoutFor("Add").?;
    try testing.expectEqualStrings("Affinity", add.dir_name);
    try testing.expectEqualStrings("Affinity.exe", add.exe);
    try testing.expectEqualStrings("Photo 2", appLayoutFor("Photo").?.dir_name);
    try testing.expectEqualStrings("Affinity Publisher", displayLogName("Publisher"));
    try testing.expectEqualStrings("Application", displayLogName("-"));
    try testing.expect(appLayoutFor("Zed") == null);
}

test "app exe paths follow the run's app code" {
    try testing.expectEqualStrings(
        "/tmp/pfx/drive_c/Program Files/Affinity/Photo 2/Photo.exe",
        appExePath(&RunCtx{ .prefix_path = "/tmp/pfx", .app_code = "Photo" }, &app_exe_buf),
    );
    try testing.expectEqualStrings(
        "/tmp/pfx/drive_c/Program Files/Affinity/Affinity/Affinity.exe",
        appExePath(&RunCtx{ .prefix_path = "/tmp/pfx" }, &app_exe_buf), // default Add
    );
}

var app_exe_buf: [std.fs.max_path_bytes]u8 = undefined;

test "wine installer entry names per display name" {
    // run_update's mapping literally: only "Suite" (or the exact suite name)
    // maps to Affinity.desktop — the Unified app's name matches neither, so
    // the update removes nothing for it
    try testing.expectEqual(@as(usize, 0), wineInstallerEntryNames("Affinity (Unified)").len);
    try testing.expectEqualStrings("Affinity.desktop", wineInstallerEntryNames("Affinity Suite")[0]);
    const photo = wineInstallerEntryNames("Affinity Photo");
    try testing.expectEqual(@as(usize, 2), photo.len);
    try testing.expectEqualStrings("Affinity Photo 2.desktop", photo[0]);
    // the generic entry is removed only when the name is not the Unified app
    try testing.expect(std.mem.indexOf(u8, "Affinity (Unified)", "Unified") != null);
    try testing.expectEqual(@as(usize, 0), wineInstallerEntryNames("Something else").len);
}


test "installerActivity searches the whole ps table, not just 8 KiB" {
    // A busy desktop's `ps -eo pid,command` is tens of KiB; the Wine setup
    // process can sit near the end of the table.
    var buf: [16384]u8 = undefined;
    @memset(&buf, ' ');
    const junk = "/usr/bin/something other";
    var pos: usize = 0;
    while (pos + junk.len <= 12000) : (pos += junk.len) {
        @memcpy(buf[pos..][0..junk.len], junk);
    }
    const line = "/home/user/.AffinityLinux/ElementalWarriorWine/bin/wine C:\\Users\\x\\Affinity-x64.exe";
    @memcpy(buf[pos..][0..line.len], line);
    const text = std.ascii.lowerString(buf[0..pos + line.len], buf[0..pos + line.len]);
    try testing.expect(launch.psTextHasInstallerActivity(text, "affinity-x64.exe"));
    try testing.expect(!launch.psTextHasInstallerActivity("systemd kthreadd nothing here", "affinity-x64.exe"));
    // A benign Mesa warning in the stream must not decide anything here —
    // the activity helper only looks at processes.
}
