//! Loads and validates the principal file. The server and `zcached-cli` share this
//! loader, so the administration tool cannot install a file that the server rejects.

const std = @import("std");
const fs = @import("fs");
const AuthTypes = @import("auth_types.zig");
const Permissions = AuthTypes.Permissions;

/// Largest accepted file.
pub const max_file_bytes = 1024 * 1024;

pub const Principal = struct {
    id: []const u8,
    name: []const u8,
    token_hash: [32]u8,
    permissions: Permissions,
};

/// Returns the validated principals stored at `path`. They and their strings are owned by
/// `arena`; `allocator` serves temporary allocations.
pub fn load(allocator: std.mem.Allocator, arena: std.mem.Allocator, path: []const u8) ![]Principal {
    const file = try fs.cwd().openFile(path, .{ .mode = .read_only });
    defer file.close();

    const bytes = try file.readToEndAllocOptions(allocator, max_file_bytes, 0, .@"1", 0);
    defer allocator.free(bytes);

    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const parsed = std.zon.parse.fromSlice(AuthTypes.File, .{
        .gpa = allocator,
        .arena = arena,
        .source = bytes,
        .diagnostics = &diagnostics,
    }) catch |err| {
        if (err == error.ParseZon) {
            std.debug.print("{f}", .{diagnostics.fmt("auth file")});
        }

        return err;
    };

    if (parsed.principals.len == 0) return error.InvalidAuthFile;

    const principals = try arena.alloc(Principal, parsed.principals.len);
    for (parsed.principals, 0..) |entry, index| {
        if (entry.id.len == 0 or
            entry.id.len > 64 or
            entry.name.len == 0 or
            entry.token_sha256.len != 64)
        {
            return error.InvalidPrincipal;
        }

        var token_hash: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&token_hash, entry.token_sha256) catch return error.InvalidPrincipal;
        validatePermissions(entry.permissions) catch return error.InvalidPrincipal;

        for (principals[0..index]) |previous| {
            if (std.mem.eql(u8, previous.id, entry.id) or
                std.mem.eql(u8, previous.name, entry.name) or
                std.crypto.timing_safe.eql([32]u8, previous.token_hash, token_hash))
            {
                return error.InvalidPrincipal;
            }
        }

        principals[index] = .{
            .id = entry.id,
            .name = entry.name,
            .token_hash = token_hash,
            .permissions = entry.permissions,
        };
    }

    return principals;
}

fn validatePermissions(permissions: Permissions) !void {
    for (permissions.allow) |value| {
        if (value.len == 0) return error.InvalidPermissions;
    }

    for (permissions.deny) |value| {
        if (value.len == 0) return error.InvalidPermissions;
    }

    for (permissions.read) |value| {
        if (value.len == 0) return error.InvalidPermissions;
    }

    for (permissions.write) |value| {
        if (value.len == 0) return error.InvalidPermissions;
    }

    for (permissions.delete) |value| {
        if (value.len == 0) return error.InvalidPermissions;
    }
}
