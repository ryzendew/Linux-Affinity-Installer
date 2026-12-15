//! Font registrations (§ "Font registrations"): direct font installs and
//! the registry repair.
//!
//! Found 2026-10-01, after a fresh prefix drew Affinity's bold UI text in
//! Arial Narrow and Microsoft Yahei. The core fonts winetricks installs
//! (Tahoma Bold, Arial, Verdana...) were on disk in windows\Fonts, but their
//! registrations had gone from the 64-bit Fonts keys — the ones a 64-bit
//! Affinity reads. winetricks wrote them correctly; a later Wine startup's
//! font re-sync dropped them. And Microsoft Yahei was registered from
//! *another* Wine's font folder — wine-tkg's or the distro Wine's — because
//! winetricks runs under wine-tkg, which looks for its fonts there.
//!
//! Rather than chase every way registrations can drift, the result is
//! checked at the end of an install and put right:
//!   - every font file in the prefix's windows\Fonts is registered;
//!   - registrations pointing into some other Wine's share/wine/fonts are
//!     removed. Host fonts (/usr/share/fonts, ~/.fonts) are Wine's normal
//!     integration and are left alone.
//!
//! Also here: `installFontVerb` — the winetricks corefonts/tahoma verbs
//! installed without winetricks (same files, checksums and registrations).
//! winetricks waits for Wine to shut down after each font family and starts
//! it again for every registry value (two regedit runs per name): about
//! 90 s for corefonts and 15 s for tahoma. Here it is two regedit runs in
//! all.

const std = @import("std");
const Io = std.Io;
const task_mod = @import("../core/task.zig");
const reg_mod = @import("../wine/reg.zig");
const provision = @import("../wine/provision.zig");
const winetricks_mod = @import("../wine/winetricks.zig");
const fetch = @import("../net/fetch.zig");
const pins = @import("../platform/pins.zig");
const log = @import("../core/applog.zig");

const RunCtx = provision.RunCtx;
const Clock = std.Io.Clock;

const parse = @import("fonts/parse.zig");
pub const resolvePath = parse.resolvePath;
pub const decodeMacRoman = parse.decodeMacRoman;
pub const appendCp = parse.appendCp;
pub const decodeUtf16Be = parse.decodeUtf16Be;
pub const be32 = parse.be32;
pub const be16 = parse.be16;
pub const font_keys_64 = parse.font_keys_64;
pub const external_fonts_key = parse.external_fonts_key;
pub const font_file_suffixes = parse.font_file_suffixes;
pub const fontFullName = parse.fontFullName;
pub const foreignWineFont = parse.foreignWineFont;
const registry = @import("fonts/registry.zig");
pub const esc = registry.esc;
pub const sortStrings = registry.sortStrings;
pub const hasFontSuffix = registry.hasFontSuffix;
pub const baseName = registry.baseName;
pub const lowerName = registry.lowerName;
pub const finishRemovals = registry.finishRemovals;
pub const Pair = registry.Pair;
pub const Add = registry.Add;
pub const Removal = registry.Removal;
pub const Plan = registry.Plan;
pub const planFontRegistryRepair = registry.planFontRegistryRepair;
pub const fontRegistryPatch = registry.fontRegistryPatch;
pub const writeUtf16RegPatch = registry.writeUtf16RegPatch;
pub const prefixTempDir = registry.prefixTempDir;
const verb_mod = @import("fonts/verb.zig");
pub const appendWinetricksLog = verb_mod.appendWinetricksLog;
pub const winetricksCacheDir = verb_mod.winetricksCacheDir;
pub const cacheIsGood = verb_mod.cacheIsGood;
pub const doInstallFontVerb = verb_mod.doInstallFontVerb;
pub const findExecutable = verb_mod.findExecutable;
pub const FontPair = verb_mod.FontPair;
pub const Package = verb_mod.Package;
pub const VerbDef = verb_mod.VerbDef;
pub const corefonts_def = verb_mod.corefonts_def;
pub const tahoma_def = verb_mod.tahoma_def;
pub const defsFor = verb_mod.defsFor;
pub const installFontVerb = verb_mod.installFontVerb;
pub const wildcardMatches = verb_mod.wildcardMatches;
const repair = @import("fonts/repair.zig");
pub const repairInner = repair.repairInner;
pub const repairStepFn = repair.repairStepFn;
pub const repairFontRegistrations = repair.repairFontRegistrations;
pub const verbsLogged = repair.verbsLogged;



// ------------------------------------------------- font_full_name -------

/// The full name (name ID 4) from a TrueType/OpenType file, or null.
///
/// That is the name Windows registers a font under — "Tahoma Bold",
/// "Arial Bold Italic" — with " (TrueType)" after it.
/// UTF-16BE → UTF-8, invalid sequences replaced with U+FFFD (the Python's
/// `"replace"`).
/// Mac OS Roman 0x80–0xEF (fonts almost always carry platform-3 names; this
/// path only runs for legacy files whose name strings are Mac-encoded —
/// the Python decodes with the `mac_roman` codec, this is its hand copy).



/// (cache subdir, file, url, sha256, glob, [(file in Fonts, registered name)])


/// Look `name` up on the task environment's PATH; null when missing.
/// `install_font_verb`: install one of the direct font packages into the
/// prefix without winetricks. Returns false (having changed nothing in the
/// registry) when the files can't be fetched, extracted or applied — the
/// caller falls back to winetricks. Never raises.
/// ~/.cache/winetricks (or XDG_CACHE_HOME) — where winetricks keeps its
/// downloads, so both share one copy.
/// The tiny fnmatch subset the font package patterns use: `*` and literals,
/// case-insensitive. Patterns are short; brute force with a backtrack var.
// ------------------------------------------ repair_font_registrations ----

/// `repair_font_registrations`: check the prefix's font registrations and
/// put them right, through the prefix's own Wine. Returns one line per
/// change; empty when nothing was needed. Never raises: a font check must
/// not fail an install.
/// The repair step, run at the end of an install (`repair_fonts`): a font
/// check must not fail an install, so failures are warnings.
pub const steps = struct {
    /// "And the fonts, last of all: winetricks registers them under
    /// wine-tkg, and a later Wine startup can drop them again."
    pub const repair = task_mod.Step{
        .name = "Font registrations",
        .kind = .real,
        .expected_s = 20,
        .run = &repairStepFn,
    };
};

