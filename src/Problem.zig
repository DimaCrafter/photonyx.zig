//! Body of an error for the client. For example:
//! `pub const not_found = p.Problem{ ... };`, then use `ctx.reject(.not_found, not_found)`

/// Permanent code, clients choose what to do by it
type: []const u8,
/// For developers, may change
message: []const u8,
