//! Dialog/form data model and static form definitions.

pub const BtnKind = enum { plain, primary, danger, pc };

/// One registered row action; dispatch happens on (label, row) like the mockup.
pub const Action = struct {
    label: []const u8,
    row: []const u8 = "",
};

pub const Hit = struct { x: f64, y: f64, w: f64, h: f64, id: u32 };

// ------------------------------------------------------------- dialog ---
pub const ElemKind = enum { p, radio, checks, text, file, select, slider, buttons, gpu };

pub const Elem = struct {
    kind: ElemKind,
    text: []const u8 = "",
    opts: []const []const u8 = &.{},
};

pub const Form = struct {
    action: []const u8,
    elems: []const Elem,
    /// Continue stays disabled until the "I understand" box is checked.
    danger: bool = false,
    /// Label for the primary confirm button (defaults to "Continue").
    confirm_label: []const u8 = "Continue",
    /// Red destructive confirm button (Uninstall / Delete).
    confirm_danger: bool = false,
    /// Information popup: only the confirm/OK button (no Cancel) and the
    /// primary action just closes the dialog.
    single_action: bool = false,
};

pub fn E(kind: ElemKind, text: []const u8, opts: []const []const u8) Elem {
    return .{ .kind = kind, .text = text, .opts = opts };
}

pub const omarchy_warning_form = Form{
    .action = "Omarchy Warning",
    .confirm_label = "I understand",
    .single_action = true,
    .elems = &[_]Elem{
        E(.p, "Omarchy was detected on this system.\n\n" ++
            "Omarchy is an AI-assisted, heavily scripted Arch-based setup. It changes many Arch defaults, and its installer and configuration are not something this project has tested or can verify. Please expect bugs, broken features, and behavior that does not match a standard Arch installation.\n\n" ++
            "Omarchy is not supported in any way. If something goes wrong here, please reproduce it on a normal Arch-based system or another supported distribution before asking for help.\n\n" ++
            "You can continue at your own risk.", &.{}),
    },
};

pub const FORMS = [_]Form{
    .{ .action = "Install", .elems = &[_]Elem{
        E(.radio, "", &.{ "Download from Affinity Studio (automatic)", "Provide my own installer file (.exe)", "Use a kept installer" }),
        E(.file, "Installer file", &.{}),
    } },
    .{ .action = "Switch", .elems = &[_]Elem{
        E(.radio, "", &.{ "Wine 12.0 (Recommended)", "Wine 11.21" }),
    } },
    .{ .action = "Switch Wine Version", .elems = &[_]Elem{
        E(.p, "This will remove the current Wine installation and install a new version.\n\nYour Wine prefix and installed applications will NOT be affected.\nOnly the Wine binary will be replaced.\n\nDo you want to continue?", &.{}),
    } },
    .{ .action = "Set Windows 11 + Renderer", .elems = &[_]Elem{
        E(.p, "Choose a renderer for troubleshooting:", &.{}),
        E(.radio, "", &.{ "Vulkan (Recommended - OpenCL support)", "OpenGL (Alternative)", "GDI (Fallback)" }),
    } },
    .{ .action = "Set Up Wine", .elems = &[_]Elem{
        E(.p, "Which Wine version should setup install? You can switch versions later.", &.{}),
        E(.radio, "", &.{ "Wine 12.0 (Recommended)", "Wine 11.21" }),
    } },
    .{ .action = "Custom Install", .elems = &[_]Elem{
        E(.p, "Choose a Windows installer (.exe or .msi) to run inside this prefix.", &.{}),
        E(.file, "Installer file", &.{}),
    } },
    .{ .action = "New Install", .elems = &[_]Elem{
        E(.text, "Name", &.{}),
        E(.checks, "", &.{"Install an older version from a kept installer"}),
        E(.file, "Affinity installer", &.{}),
        E(.radio, "Settings", &.{ "Start with stock settings", "Copy from another managed install" }),
        E(.p, "If the folder already exists:", &.{}),
        E(.radio, "", &.{ "Choose a different name", "Use it anyway", "Rename the existing one" }),
    } },
    .{ .action = "Set Up", .elems = &[_]Elem{
        E(.radio, "", &.{ "vkd3d (with OpenCL support)", "DXVK (hardware accelerated, no OpenCL)" }),
    } },
    .{ .action = "Choose", .elems = &[_]Elem{
        E(.radio, "", &.{ "Auto (System Default)", "NVIDIA GPU", "Integrated GPU" }),
    } },
    .{ .action = "Adjust", .elems = &[_]Elem{
        E(.slider, "DPI (96 = 100%, 192 = 200%)", &.{}),
    } },
    .{ .action = "Update", .elems = &[_]Elem{
        E(.checks, "", &.{ "Affinity v3", "Affinity Photo", "Affinity Designer", "Affinity Publisher" }),
    } },
    .{ .action = "Install Packages", .elems = &[_]Elem{
        E(.p, "Installing system packages may ask for administrator permission using the desktop's polkit prompt. In a headless session the password is asked in the task dialog.", &.{}),
    } },
    .{ .action = "Paste Link", .elems = &[_]Elem{
        E(.text, "Sign-in link (Ctrl+V to paste)", &.{}),
    } },
    .{ .action = "Configure", .elems = &[_]Elem{
        E(.p, "What would you like to do for this install?", &.{}),
        E(.radio, "", &.{ "Set up Wine", "Install Windows components", "Install Affinity", "Update Affinity", "Adjust display scaling" }),
    } },
    .{ .action = "Find Installs", .elems = &[_]Elem{
        E(.text, "Folder to manage (empty = discover and list prefixes)", &.{}),
        E(.radio, "Action", &.{ "Just list them", "Manage in place", "Move, then manage" }),
        E(.buttons, "", &.{"Open Folder"}),
    } },
    .{ .action = "Commands", .elems = &[_]Elem{
        E(.radio, "", &.{ "Affinity via AffinityHook", "Affinity direct", "Wine configuration", "Registry editor", "Winetricks" }),
        E(.buttons, "", &.{ "Copy", "Run", "Add to menu", "Remove from menu" }),
    } },
    .{ .action = "Clone", .elems = &[_]Elem{
        E(.text, "New name", &.{}),
        E(.p, "Wine builds to copy", &.{}),
        E(.checks, "", &.{ "Wine 12.0 (in use)", "Wine 11.21" }),
        E(.buttons, "", &.{ "Select all", "Select none" }),
    } },
    .{ .action = "Rename / Move", .elems = &[_]Elem{
        E(.text, "New name", &.{}),
        E(.checks, "", &.{"Also move the folder to match the name"}),
    } },
    .{ .action = "Copy Settings", .elems = &[_]Elem{
        E(.file, "Copy from prefix or Settings folder (empty = newest other install)", &.{}),
        E(.checks, "", &.{ "Replace existing settings", "Also copy drive letters", "Preferences and workspaces", "Shortcuts", "Recent files" }),
    } },
    .{ .action = "Back Up", .elems = &[_]Elem{
        E(.radio, "Where", &.{ "Default backup folder", "Another folder…" }),
        E(.file, "Backup folder (for Another folder…)", &.{}),
        E(.text, "Label (optional)", &.{}),
        E(.checks, "", &.{ "Use this as the default backup folder", "Include desktop files" }),
    } },
    .{ .action = "Manage Backups", .elems = &[_]Elem{
        E(.text, "Backup folder or name (empty = newest for Restore/Verify/Delete)", &.{}),
        E(.radio, "Action", &.{ "Restore", "Verify", "Show folder", "Delete backup", "List backups" }),
        E(.checks, "", &.{ "Restore the prefix", "Restore desktop files" }),
        E(.checks, "", &.{"I understand restoring replaces files and deleting a backup is permanent"}),
    } },
    .{ .action = "Snapshots", .elems = &[_]Elem{
        E(.text, "Label (optional)", &.{}),
        E(.radio, "Action", &.{ "Take a snapshot", "Restore a snapshot", "Delete a snapshot", "List snapshots" }),
        E(.text, "Snapshot folder or name (empty = newest for Restore/Delete)", &.{}),
        E(.checks, "", &.{"I understand restoring replaces the current settings and deleting a snapshot is permanent"}),
    } },
    .{ .action = "Clean", .elems = &[_]Elem{
        E(.checks, "", &.{ "Unused Wine builds · 984 MB", "Downloaded archives · 2.1 GB", "Saved-aside copies · 120 MB", "Temporary files · 60 MB" }),
        E(.buttons, "", &.{ "Select all", "Select none", "Select safe ones" }),
    } },
    .{ .action = "Delete", .danger = true, .elems = &[_]Elem{
        E(.p, "Removes the install and its files. This cannot be undone.", &.{}),
        E(.checks, "", &.{"I understand"}),
    } },
    .{ .action = "Uninstall", .danger = true, .elems = &[_]Elem{
        E(.p, "Uninstalls Affinity from this computer: removes its app, menu entries, document types, icons and the Wine prefix. This cannot be undone.", &.{}),
        E(.checks, "", &.{"I understand"}),
    } },
    .{ .action = "Make Default", .elems = &[_]Elem{
        E(.p, "Moves the menu entry, documents and sign-in to this install.", &.{}),
    } },
    .{ .action = "Forget", .elems = &[_]Elem{
        E(.p, "Removes it from the list only.", &.{}),
    } },
    .{ .action = "End Them", .elems = &[_]Elem{
        E(.p, "Ends the leftover Wine processes in this prefix. Leftovers from earlier sessions are ended by default; ending Affinity itself loses unsaved work.", &.{}),
        E(.checks, "", &.{"Also end Affinity if it is running in this prefix"}),
    } },
    .{ .action = "Release Lock", .elems = &[_]Elem{
        E(.p, "Releasing tells the manager to stop waiting for this operation. It does not undo work already done. Release it only if nothing is still running or the task is stuck.", &.{}),
    } },
    .{ .action = "Unprotect", .confirm_label = "Remove protection", .confirm_danger = true, .elems = &[_]Elem{
        E(.p, "Turn Protection off? This install can then be deleted from this manager.", &.{}),
    } },
    .{ .action = "Install Components", .elems = &[_]Elem{
        E(.p, "Installs .NET 4.8, the Windows core fonts, VC++ 2022, MSXML and Tahoma into this prefix with winetricks. This can take several minutes.", &.{}),
    } },
    .{ .action = "Download", .elems = &[_]Elem{
        E(.p, "Downloads the current Affinity installer from Affinity Studio. Choose where to save it, or keep the default location.", &.{}),
        E(.file, "Save installer to", &.{}),
    } },
    .{ .action = "View Thanks", .confirm_label = "OK", .elems = &[_]Elem{
        E(.p, "Special Thanks\n\nArdishco (github.com/raidenovich)\nDeviaze\nKemal\nJacazimbo <3\nKharoon\nJediclank134", &.{}),
    } },
    .{ .action = "Fetch Branch", .confirm_label = "Fetch Branch", .elems = &[_]Elem{
        E(.p, "Clone or update the AffinityOnLinux installer branch into the manager folder and remember its installer script.", &.{}),
    } },
    .{ .action = "Base Folder", .confirm_label = "Save", .elems = &[_]Elem{
        E(.p, "Where new managed prefixes and the Manager metadata folder are created. Prefixes already managed keep their own paths.", &.{}),
        E(.file, "Base directory", &.{}),
    } },
    .{ .action = "Backup Location", .confirm_label = "Save", .elems = &[_]Elem{
        E(.p, "Where Back Up offers first. Any folder can still be chosen for a single backup.", &.{}),
        E(.file, "Default backup location", &.{}),
    } },
    .{ .action = "Installer Script", .confirm_label = "Save", .elems = &[_]Elem{
        E(.p, "Path to AffinityLinuxInstaller.py for legacy manager flows. The native app runs its built-in engine for installs.", &.{}),
        E(.file, "AffinityLinuxInstaller.py", &.{}),
    } },
    .{ .action = "Exit", .elems = &[_]Elem{
        E(.p, "Close the app?", &.{}),
    } },
    omarchy_warning_form,
};

// One-Click Install is a guided sequence of small popups (one question per
// popup), mirroring the Python installer's question dialogs instead of one
// giant form.
pub const oc_gpu_form = Form{ .action = "One-Click: Graphics", .elems = &[_]Elem{
    E(.gpu, "Detected graphics", &.{}),
    E(.p, "Affinity draws its canvas with Direct3D 12. Setting up GPU rendering installs vkd3d-proton (or DXVK on some cards). Recommended: Yes. You can change this later.", &.{}),
    E(.radio, "", &.{ "Yes — use my graphics card (recommended)", "No — software rendering" }),
} };
pub const oc_backend_form = Form{ .action = "One-Click: Backend", .elems = &[_]Elem{
    E(.p, "Choose the translation layer for GPU rendering.", &.{}),
    E(.radio, "", &.{ "VKD3D (recommended)", "DXVK (fallback)" }),
} };
pub const oc_wine_form = Form{ .action = "One-Click: Wine", .elems = &[_]Elem{
    E(.p, "Which Wine version would you like to install? You can switch versions later.", &.{}),
    E(.radio, "", &.{ "Wine 12.0 (Recommended)", "Wine 11.21" }),
} };
pub const oc_installer_form = Form{ .action = "One-Click: Installer", .elems = &[_]Elem{
    E(.p, "Which Affinity installer should be used?", &.{}),
    E(.radio, "", &.{ "Download from Affinity Studio (automatic)", "Provide my own installer file (.exe)", "Use a kept installer" }),
} };
pub const default_offer_form = Form{ .action = "Default Offer", .elems = &[_]Elem{
    E(.p, "Make this install the Default? The menu entry, document double-click and affinity:// sign-in will start it instead of another install.", &.{}),
    E(.radio, "", &.{ "Make Default", "Not now" }),
} };
pub const oc_location_form = Form{ .action = "One-Click: Location", .elems = &[_]Elem{
    E(.p, "Where should Affinity be installed? Keep the folder below, or enter/choose another one.", &.{}),
    E(.file, "Install folder", &.{}),
} };
pub const oc_file_form = Form{ .action = "One-Click: File", .elems = &[_]Elem{
    E(.p, "Choose the Affinity installer file (.exe or .msi).", &.{}),
    E(.file, "Installer file", &.{}),
} };

pub const BadgeTone = enum { neutral, ok, warn, bad };

pub const RowSpec = struct {
    title: []const u8,
    desc: []const u8 = "",
    actions: []const []const u8 = &.{},
    toggle: ?bool = null, // draw a toggle
    toggle_slot: usize = 0, // which state slot the toggle flips
    seg: ?usize = null, // draw the graphics seg
    select: ?[]const []const u8 = null, // draw a select box
    badge: []const u8 = "", // status text (mockup <span>Running</span>)
    badge_tone: BadgeTone = .neutral,
};

pub const ColCard = struct {
    header: []const u8,
    rows: []const RowSpec,
    danger: bool = false, // .dz: red-tinted border
};

pub const donate_form = Form{ .action = "Donate", .elems = &[_]Elem{
    E(.p, "If you want to support this project, donating helps keep this project alive. Here are the links:", &.{}),
    E(.buttons, "", &.{ "Ko-fi", "PayPal" }),
} };

pub const first_run_form = Form{ .action = "First Run", .elems = &[_]Elem{
    E(.p, "An Affinity install already exists on this machine that this manager did not create. Nothing has been changed. Choose what should happen to it; you can also decide later.", &.{}),
    E(.text, "Call it", &.{}),
    E(.radio, "", &.{ "Manage it where it is", "Move it into the manager folder", "Decide later" }),
} };
