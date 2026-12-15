//! Tests split out from src/apps/desktop.zig.

const std = @import("std");
const testing = std.testing;
const mod = @import("desktop.zig");

const task_mod = @import("../core/task.zig");
const provision = @import("../wine/provision.zig");
const winetricks = @import("../wine/winetricks.zig");
const paths = @import("../platform/paths.zig");
const fetch = @import("../net/fetch.zig");
const pins = @import("../platform/pins.zig");
const gpucfg = @import("gpucfg.zig");
const winmeta = @import("winmeta.zig");
const log = @import("../core/applog.zig");
const snapshot_mod = @import("snapshot.zig");
const assets = @import("desktop/assets.zig");
const mime = @import("desktop/mime.zig");
const entry = @import("desktop/entry.zig");
const lowerShort = mod.lowerShort;
const checkout_hint = mod.checkout_hint;
const app_icon_urls = mod.app_icon_urls;
const rcOf = mod.rcOf;
const homeDir = mod.homeDir;
const checkoutRoot = mod.checkoutRoot;
const fetchAsset = mod.fetchAsset;
const fetchProgress = mod.fetchProgress;
const installAppIcons = mod.installAppIcons;
const vulkanRuntimeEnvVars = mod.vulkanRuntimeEnvVars;
const rendererSetting = mod.rendererSetting;
const desktopLaunchEnvParts = mod.desktopLaunchEnvParts;
const appendEnvAssignment = mod.appendEnvAssignment;
const appByShort = mod.appByShort;
const url_handler_file = mod.url_handler_file;
const registerDocumentTypes = mod.registerDocumentTypes;
const defaultUrlHandler = mod.defaultUrlHandler;
const mimeappsDefault = mod.mimeappsDefault;
const writeMimeappsDefault = mod.writeMimeappsDefault;
const apps = mod.apps;
const AppInfo = mod.AppInfo;
const handlerUsable = mod.handlerUsable;
const createDesktopEntry = mod.createDesktopEntry;
const createAffinityUrlHandler = mod.createAffinityUrlHandler;
const urlHandlerExec = mod.urlHandlerExec;
const removeAffinityUrlHandler = mod.removeAffinityUrlHandler;
const entryServesThisPrefix = mod.entryServesThisPrefix;
const affinityExecLine = mod.affinityExecLine;
const patchAffinityDesktopForHook = mod.patchAffinityDesktopForHook;
const repairUrlProtocolCommand = mod.repairUrlProtocolCommand;
const installFileManagerHandler = mod.installFileManagerHandler;
const snapshotApplies = mod.snapshotApplies;
const desktopStepFn = mod.desktopStepFn;
const extractAffinityCallbackUrl = mod.extractAffinityCallbackUrl;
const percentDecode = mod.percentDecode;
const injectCallbackStep = mod.injectCallbackStep;
const canvaHandlerStepFn = mod.canvaHandlerStepFn;
const registerTypesStepFn = mod.registerTypesStepFn;
const steps = mod.steps;
const RunCtx = provision.RunCtx;
const Task = task_mod.Task;
const Io = std.Io;



test "AppInfo table carries the four installs" {
    try testing.expectEqual(apps.len, 4);
    const suite = appByShort("Affinity").?;
    try testing.expectEqualStrings("Affinity.desktop", suite.file_name);
    try testing.expect(std.mem.indexOf(u8, suite.mime, "application/af;") != null);
    const photo = appByShort("Photo").?;
    try testing.expectEqualStrings("application/afphoto;", photo.mime);
}

test "Canva callback URL extraction (inject_canva_sign_in_callback)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // the raw link passes through untouched
    try testing.expectEqualStrings(
        "affinity://sign-in?code=abc-and-more",
        extractAffinityCallbackUrl(a, "affinity://sign-in?code=abc-and-more").?,
    );
    // full page address with the url= parameter, percent-decoded
    try testing.expectEqualStrings(
        "affinity://sign-in?code=abc",
        extractAffinityCallbackUrl(a, "https://login.canva.com/return?x=1&url=affinity%3A%2F%2Fsign-in%3Fcode%3Dabc").?,
    );
    // whitespace tolerated, fragment ignored, '+' means space
    try testing.expectEqualStrings(
        "affinity://open?name=My file",
        extractAffinityCallbackUrl(a, "  https://a.b/c?url=affinity%3A%2F%2Fopen%3Fname%3DMy+file#frag ").?,
    );
    // refusals: no url param, wrong scheme, degenerate length, empty
    try testing.expect(extractAffinityCallbackUrl(a, "https://a.b/c?other=1") == null);
    try testing.expect(extractAffinityCallbackUrl(a, "https://a.b/c?url=https://evil.example") == null);
    try testing.expect(extractAffinityCallbackUrl(a, "https://a.b/c?url=affinity://short") == null);
    try testing.expect(extractAffinityCallbackUrl(a, "affinity://x") == null);
    try testing.expect(extractAffinityCallbackUrl(a, "") == null);
    // absurdly long → refused
    var big = std.ArrayList(u8).empty;
    try big.appendSlice(a, "affinity://s?code=");
    try big.appendNTimes(a, 'a', 8200);
    try testing.expect(extractAffinityCallbackUrl(a, big.items) == null);
}

test "app icon url table row count" {
    try testing.expectEqual(app_icon_urls.len, 4);
    for (app_icon_urls) |ic| try testing.expect(std.mem.startsWith(u8, ic.url, "https://"));
}

test "mimeapps default write, replace and remove" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dir = "/tmp/aol-desk-home";
    std.Io.Dir.cwd().deleteTree(testing.io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(testing.io, dir ++ "/.config");
    const list = dir ++ "/.config/mimeapps.list";
    {
        const f = try std.Io.Dir.cwd().createFile(testing.io, list, .{ .truncate = true });
        defer f.close(testing.io);
        var wbuf: [128]u8 = undefined;
        var w = f.writer(testing.io, &wbuf);
        try w.interface.writeAll(
            \\[Added Associations]
            \\x-scheme-handler/http=firefox.desktop;
            \\
            \\[Default Applications]
            \\x-scheme-handler/https=firefox.desktop;
            \\x-scheme-handler/affinity=old-handler.desktop;
            \\
        );
        try w.interface.flush();
    }

    const t = try task_mod.Task.init(a, testing.io, "mime-test", &.{});
    defer a.destroy(t);
    const rc = RunCtx{ .prefix_path = "/tmp/nowhere", .home = dir };
    const env = [_][*:0]const u8{ "PATH=/usr/bin", "HOME=" ++ dir[0..] };
    _ = env;

    // add ours in front; the rest must survive
    try testing.expect(writeMimeappsDefault(t, &rc, url_handler_file, null));
    {
        const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, list, a, .limited(4096));
        try testing.expect(std.mem.indexOf(u8, text, "x-scheme-handler/affinity=affinity-url-handler.desktop;old-handler.desktop;") != null);
        try testing.expect(std.mem.indexOf(u8, text, "[Added Associations]") != null);
        try testing.expect(std.mem.indexOf(u8, text, "x-scheme-handler/https=firefox.desktop;") != null);
    }
    // replace ours first again (deduped)
    try testing.expect(writeMimeappsDefault(t, &rc, url_handler_file, null));
    {
        const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, list, a, .limited(4096));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "affinity-url-handler.desktop;old-handler.desktop;"));
    }
    // remove it from the default entry — old handler keeps the type
    try testing.expect(writeMimeappsDefault(t, &rc, null, url_handler_file));
    {
        const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, list, a, .limited(4096));
        try testing.expect(std.mem.indexOf(u8, text, "x-scheme-handler/affinity=old-handler.desktop;") != null);
        try testing.expect(std.mem.indexOf(u8, text, "affinity-url-handler.desktop") == null);
    }
    // dropping from a file that no longer lists us is a no-op success
    try testing.expect(writeMimeappsDefault(t, &rc, null, url_handler_file));
    std.Io.Dir.cwd().deleteTree(testing.io, dir) catch {};
}

test "mimeapps default on a missing file creates the entry" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dir = "/tmp/aol-desk-home2";
    std.Io.Dir.cwd().deleteTree(testing.io, dir) catch {};
    const t = try task_mod.Task.init(a, testing.io, "mime-test2", &.{});
    defer a.destroy(t);
    const rc = RunCtx{ .prefix_path = "/tmp/nowhere", .home = dir };
    try testing.expect(writeMimeappsDefault(t, &rc, url_handler_file, null));
    const list = dir ++ "/.config/mimeapps.list";
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, list, a, .limited(4096));
    try testing.expect(std.mem.indexOf(u8, text, "[Default Applications]") != null);
    try testing.expect(std.mem.indexOf(u8, text, "x-scheme-handler/affinity=affinity-url-handler.desktop;") != null);
    // entryServesThisPrefix recognizes our own prefix
    const rc2 = RunCtx{ .prefix_path = "/tmp/nowhere", .home = dir };
    try testing.expect(entryServesThisPrefix(t, &rc2, list) == false); // the file has no Exec line at all
    std.Io.Dir.cwd().deleteTree(testing.io, dir) catch {};
}
