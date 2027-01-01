//! Permission types shared by the auth file and the access checks.

pub const CommandGroup = enum {
    read_only,
    basic,
    diagnostic,
    maintenance,
    all,
};

pub const Permissions = struct {
    groups: []const CommandGroup = &.{},
    allow: []const []const u8 = &.{},
    deny: []const []const u8 = &.{},
    read: []const []const u8 = &.{},
    write: []const []const u8 = &.{},
    delete: []const []const u8 = &.{},
    admin: bool = false,
};

pub const PrincipalConfig = struct {
    id: []const u8,
    name: []const u8,
    token_sha256: []const u8,
    permissions: Permissions,
};

pub const File = struct {
    principals: []const PrincipalConfig = &.{},
};
