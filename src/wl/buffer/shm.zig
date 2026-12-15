//! Shim for the vendored m3 toolkit: m3 modules reach cairo through
//! `@import("../../../wl/buffer/shm.zig").cairo` in Event-Horizon's tree.
//! Here that resolves to our translate-c'd cairo module.
pub const cairo = @import("cairoc");
