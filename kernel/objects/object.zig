//! Layer 2 object API. Aliases preserve a single type namespace and the
//! same atomic object ID sequence for threads, resources and handles.

const header = @import("../core/object_header.zig");

/// Validation cookie checked before dispatch.
pub const object_magic = header.object_magic;
/// Discriminator for handles and checked downcasts.
pub const ObjectType = header.ObjectType;
/// Destruction callback for a concrete object.
pub const ObjectVTable = header.ObjectVTable;
/// Intrusive reference count and object identity.
pub const ObjectHeader = header.ObjectHeader;
