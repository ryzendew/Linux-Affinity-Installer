//! Engine steps for manager actions that operate on a managed prefix from
//! the UI task plans: Make Default, menu entry add/remove, Forget, Delete
//! (itemised removal), Find Installs. Uses the selected prefix from the run
//! context (`manager_name` / `manager_prefix`), falling back to the
//! single-install path.

const std = @import("std");
const task_mod = @import("../core/task.zig");
const provision = @import("../wine/provision.zig");
const manager_ctx = @import("../manager/ctx.zig");
const registry = @import("../manager/registry.zig");
const removal = @import("../manager/removal.zig");
const defaultentry = @import("../manager/defaultentry.zig");
const discover = @import("../manager/discover.zig");
const maintenance = @import("../manager/maintenance.zig");
const probe = @import("../manager/probe.zig");
const backups = @import("../manager/backups.zig");
const snapshots = @import("../manager/snapshots.zig");
const prefsseed = @import("../manager/prefsseed.zig");
const renaming = @import("../manager/renaming.zig");
const liveness = @import("../manager/liveness.zig");
const prefixlog = @import("../manager/prefixlog.zig");
const commands_mod = @import("../manager/commands.zig");
const coldstart = @import("../manager/coldstart.zig");
const log = @import("../core/applog.zig");

var clean_items: []maintenance.Item = &.{};
var clean_prefix: []const u8 = "";
var clean_arena: ?*std.heap.ArenaAllocator = null;

const RunCtx = provision.RunCtx;
const Task = task_mod.Task;

var last_removal: ?removal.Plan = null;


const common = @import("manager_ops/common.zig");
const lifecycle = @import("manager_ops/lifecycle.zig");
const maintenance_ops = @import("manager_ops/maintenance_ops.zig");
const backup_ops = @import("manager_ops/backup_ops.zig");
const settings_ops = @import("manager_ops/settings_ops.zig");
const tools_ops = @import("manager_ops/tools_ops.zig");
const rcOf = common.rcOf;
const ctxOf = common.ctxOf;
const targetPath = common.targetPath;
const targetName = common.targetName;
const resolveName = common.resolveName;
const logNotes = common.logNotes;
const makeDefaultStep = lifecycle.makeDefaultStep;
const addMenuStep = lifecycle.addMenuStep;
const removeMenuStep = lifecycle.removeMenuStep;
const forgetStep = lifecycle.forgetStep;
const buildRemovalStep = lifecycle.buildRemovalStep;
const applyRemovalStep = lifecycle.applyRemovalStep;
const findInstallsStep = lifecycle.findInstallsStep;
const cleanScanStep = maintenance_ops.cleanScanStep;
const cleanDeleteStep = maintenance_ops.cleanDeleteStep;
const cloneStep = maintenance_ops.cloneStep;
const cloneRetagStep = maintenance_ops.cloneRetagStep;
const backupStep = backup_ops.backupStep;
const matchBackup = backup_ops.matchBackup;
const openPathDetached = backup_ops.openPathDetached;
const manageBackupsStep = backup_ops.manageBackupsStep;
const matchSnapshot = backup_ops.matchSnapshot;
const snapshotsStep = backup_ops.snapshotsStep;
const copySettingsStep = settings_ops.copySettingsStep;
const renameMoveStep = settings_ops.renameMoveStep;
const commandsStep = tools_ops.commandsStep;
const fetchBranchStep = tools_ops.fetchBranchStep;
const spawnDetachedWithEnv = tools_ops.spawnDetachedWithEnv;
const openToolStep = tools_ops.openToolStep;
const openWineConfigStep = tools_ops.openWineConfigStep;
const openWinetricksStep = tools_ops.openWinetricksStep;
const endLeftoversStep = tools_ops.endLeftoversStep;
const releaseLockStep = tools_ops.releaseLockStep;

pub const steps = struct {
    pub const make_default = task_mod.Step{
        .name = "Make this install the Default",
        .kind = .real,
        .expected_s = 10,
        .run = &makeDefaultStep,
    };
    pub const add_menu = task_mod.Step{
        .name = "Add a menu entry",
        .kind = .real,
        .expected_s = 5,
        .run = &addMenuStep,
    };
    pub const remove_menu = task_mod.Step{
        .name = "Remove the menu entry",
        .kind = .real,
        .expected_s = 5,
        .run = &removeMenuStep,
    };
    pub const forget = task_mod.Step{
        .name = "Forget this install",
        .kind = .real,
        .expected_s = 5,
        .run = &forgetStep,
    };
    pub const build_removal = task_mod.Step{
        .name = "Build the removal plan",
        .kind = .real,
        .expected_s = 15,
        .run = &buildRemovalStep,
    };
    pub const apply_removal = task_mod.Step{
        .name = "Remove the selected items",
        .kind = .real,
        .expected_s = 30,
        .run = &applyRemovalStep,
    };
    pub const find_installs = task_mod.Step{
        .name = "Find installs",
        .kind = .real,
        .expected_s = 20,
        .run = &findInstallsStep,
    };
    pub const clean_scan = task_mod.Step{
        .name = "Size up cached Wine builds, archives, kept installers",
        .kind = .real,
        .expected_s = 20,
        .run = &cleanScanStep,
    };
    pub const clean_delete = task_mod.Step{
        .name = "Delete the selected items",
        .kind = .real,
        .expected_s = 30,
        .run = &cleanDeleteStep,
    };
    pub const clone_copy = task_mod.Step{
        .name = "Copy the prefix and its Wine builds",
        .kind = .real,
        .expected_s = 300,
        .run = &cloneStep,
    };
    pub const clone_retag = task_mod.Step{
        .name = "Retag the copy's desktop files",
        .kind = .real,
        .expected_s = 10,
        .run = &cloneRetagStep,
    };
    pub const backup = task_mod.Step{
        .name = "Back up the prefix and desktop files",
        .kind = .real,
        .expected_s = 600,
        .run = &backupStep,
    };
    pub const manage_backups = task_mod.Step{
        .name = "Restore, verify or manage a backup",
        .kind = .real,
        .expected_s = 300,
        .run = &manageBackupsStep,
    };
    pub const snapshots = task_mod.Step{
        .name = "Take, restore, delete or list snapshots",
        .kind = .real,
        .expected_s = 60,
        .run = &snapshotsStep,
    };
    pub const copy_settings = task_mod.Step{
        .name = "Copy settings between installs",
        .kind = .real,
        .expected_s = 60,
        .run = &copySettingsStep,
    };
    pub const rename_move = task_mod.Step{
        .name = "Rename or move the install",
        .kind = .real,
        .expected_s = 60,
        .run = &renameMoveStep,
    };
    pub const commands = task_mod.Step{
        .name = "List commands for this prefix",
        .kind = .real,
        .expected_s = 5,
        .run = &commandsStep,
    };
    pub const fetch_branch = task_mod.Step{
        .name = "Clone or update the installer branch",
        .kind = .real,
        .expected_s = 60,
        .run = &fetchBranchStep,
    };
    pub const open_winecfg = task_mod.Step{
        .name = "Open Wine configuration",
        .kind = .real,
        .expected_s = 5,
        .run = &openWineConfigStep,
    };
    pub const open_winetricks = task_mod.Step{
        .name = "Open Winetricks",
        .kind = .real,
        .expected_s = 5,
        .run = &openWinetricksStep,
    };
    pub const end_leftovers = task_mod.Step{
        .name = "End leftover processes",
        .kind = .real,
        .expected_s = 15,
        .run = &endLeftoversStep,
    };
    pub const release_lock = task_mod.Step{
        .name = "Release the stale manager lock",
        .kind = .real,
        .expected_s = 5,
        .run = &releaseLockStep,
    };
};
