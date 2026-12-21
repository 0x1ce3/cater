//! Layer 2 address API. Boot, HAL and memory management share the same
//! typed addresses and the one HHDM offset initialized by the BSP.

const addr = @import("../lib/addr.zig");

/// Base hardware page size.
pub const page_size = addr.page_size;
/// Bit shift for page numbers.
pub const page_shift = addr.page_shift;
/// Publish the boot-time direct map offset.
pub const setHhdmOffset = addr.setHhdmOffset;
/// Read the active direct map offset.
pub const hhdmOffset = addr.hhdmOffset;
/// Physical byte address.
pub const PhysAddr = addr.PhysAddr;
/// Virtual byte address.
pub const VirtAddr = addr.VirtAddr;
