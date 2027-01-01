//! Authentication file types, loader, and command registry shared with the server.

const Auth = @import("server/auth_types.zig");

pub const CommandGroup = Auth.CommandGroup;
pub const Permissions = Auth.Permissions;
pub const PrincipalConfig = Auth.PrincipalConfig;
pub const File = Auth.File;

/// The server's own loader, which decides whether a file is acceptable.
pub const loader = @import("server/auth_file.zig");
pub const registry = @import("server/registry.zig");
