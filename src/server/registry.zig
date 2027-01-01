//! Single registry of every server command.
//!
//! Dispatch, journaling, authorization, result ownership, and `COMMAND` all read
//! this registry. `spec` switches over `Command` without an `else`, so a command
//! cannot be added without stating how each of them must treat it.

const std = @import("std");
const CommandGroup = @import("auth_types.zig").CommandGroup;

/// Commands recognized by the server; names are matched case-insensitively.
pub const Command = enum {
    /// Return the server's liveness response.
    PING,

    /// Authenticate the connection or reload credentials.
    AUTH,

    /// Return a copy of the value stored at a key.
    GET,

    /// Return a string and optionally update its expiry.
    GETEX,

    /// Store a value at a key.
    SET,

    /// Return the value stored at a key, storing a fallback if it is absent.
    GSET,

    /// Set the expiration time for a key.
    /// Returns 1 if the timeout was set, 0 if the key does not exist.
    EXPIRE,

    /// Return the remaining lifetime of a key.
    TTL,

    /// Remove the expiration time of a key.
    PERSIST,

    /// Set an absolute deadline; exists only as a journal record.
    PEXPIREAT,

    /// Remove a key from storage.
    DELETE,

    /// Remove all stored entries.
    FLUSH,

    /// Return values for multiple keys, using null for absent keys.
    MGET,

    /// Store multiple key/value pairs.
    MSET,

    /// Store multiple key/value pairs only when all keys are absent.
    MSETNX,

    /// Increment an integer-compatible value.
    INCR,

    /// Decrement an integer-compatible value.
    DECR,

    /// Append bytes to a string value.
    APPEND,

    /// Return the number of stored keys.
    DBSIZE,

    /// Persist the current in-memory state.
    SAVE,

    /// Queue persistence of the current in-memory state.
    ASAVE,

    /// Return a snapshot of all keys.
    KEYS,

    /// Return the timestamp of the last persistence save.
    LASTSAVE,

    /// Return the encoded size of a stored value.
    SIZEOF,

    /// Move a value from one key to another.
    RENAME,

    /// Return the supplied string unchanged.
    ECHO,

    /// Copy a value to another key, optionally replacing its contents.
    COPY,

    /// Return server metadata in Redis-style text sections.
    INFO,

    /// Describe supported commands or return command counts.
    COMMAND,

    /// Return basic client connection metadata.
    CLIENT,
};

/// Key scopes a principal needs for one key argument.
pub const Access = struct {
    read: bool = false,
    write: bool = false,
    delete: bool = false,
};

/// Which arguments are keys, and the access each one requires.
pub const Keys = union(enum) {
    /// The command does not address keys.
    none,

    /// One entry per leading argument after the command name.
    leading: []const Access,

    /// Every argument is a key.
    every: Access,

    /// Arguments alternate between keys and values.
    pairs: Access,

    /// The command exposes the whole keyspace and needs a wildcard scope.
    keyspace: Access,
};

/// Memory owned by a successful result.
pub const Ownership = enum {
    /// Static text, scalars, or memory borrowed from the request.
    none,

    /// The result value and everything nested in it.
    value,

    /// Map values only; the map borrows its keys from the request.
    map_values,
};

pub const Spec = struct {
    /// Always changes stored data on success, so it must reach the journal.
    mutates: bool,

    /// May append to the journal, so it is refused once a journal failure or a
    /// shutdown stopped the server. True for every mutating command and for reads
    /// that can change expiry.
    ordered: bool,

    /// Listed by `COMMAND` and accepted from clients.
    public: bool = true,

    /// Requires an administrator in addition to group and key permissions.
    admin: bool = false,
    groups: []const CommandGroup,
    keys: Keys,
    result: Ownership = .none,
};

const read: Access = .{ .read = true };
const write: Access = .{ .write = true };

/// For commands that change a key and whose reply depends on what it held.
const read_write: Access = .{ .read = true, .write = true };

pub fn spec(command: Command) Spec {
    return switch (command) {
        .PING => query(&.{ .read_only, .basic, .diagnostic }, .none, .none),
        .AUTH => query(&.{.maintenance}, .none, .none),
        .GET => query(&.{ .read_only, .basic }, .{ .leading = &.{read} }, .value),
        .GETEX => .{
            .mutates = false,
            .ordered = true,
            .groups = &.{.basic},
            .keys = .{ .leading = &.{read_write} },
            .result = .value,
        },
        .SET => mutation(.{ .leading = &.{write} }, .none),
        // Returns the stored value on a hit, so writing alone is not enough.
        .GSET => mutation(.{ .leading = &.{read_write} }, .value),
        // The replies reveal the old value, its length, or whether the key exists.
        .INCR, .DECR, .APPEND, .EXPIRE, .PERSIST => mutation(.{ .leading = &.{read_write} }, .none),
        .TTL, .SIZEOF => query(&.{ .read_only, .basic }, .{ .leading = &.{read} }, .none),
        .PEXPIREAT => .{
            .mutates = true,
            .ordered = true,
            .public = false,
            .groups = &.{},
            .keys = .{ .leading = &.{write} },
        },
        .DELETE => mutation(.{ .leading = &.{.{ .delete = true }} }, .none),
        .FLUSH => .{
            .mutates = true,
            .ordered = true,
            .admin = true,
            .groups = &.{.maintenance},
            .keys = .none,
        },
        .MGET => query(&.{ .read_only, .basic }, .{ .every = read }, .map_values),
        .MSET => mutation(.{ .pairs = write }, .none),
        // Reports whether any of the keys exists.
        .MSETNX => mutation(.{ .pairs = read_write }, .none),
        .DBSIZE => query(&.{ .read_only, .diagnostic }, .none, .none),
        .SAVE, .ASAVE => query(&.{.maintenance}, .none, .none),
        .KEYS => query(&.{}, .{ .keyspace = read }, .value),
        .LASTSAVE => query(&.{.diagnostic}, .none, .none),
        .RENAME => mutation(.{ .leading = &.{ .{ .read = true, .delete = true }, write } }, .none),
        .ECHO => query(&.{.basic}, .none, .none),
        // Fails if the destination exists; see `copy_replace_keys` for REPLACE.
        .COPY => mutation(.{ .leading = &.{ read, read_write } }, .none),
        .INFO, .COMMAND, .CLIENT => query(&.{.diagnostic}, .none, .value),
    };
}

/// Access for `COPY` with `REPLACE`, whose reply does not depend on the destination.
pub const copy_replace_keys: Keys = .{ .leading = &.{ read, write } };

/// Reports whether an argument is the `REPLACE` modifier of `COPY`.
pub fn isReplace(argument: []const u8) bool {
    return std.ascii.eqlIgnoreCase(argument, "REPLACE");
}

fn query(groups: []const CommandGroup, keys: Keys, result: Ownership) Spec {
    return .{
        .mutates = false,
        .ordered = false,
        .groups = groups,
        .keys = keys,
        .result = result,
    };
}

fn mutation(keys: Keys, result: Ownership) Spec {
    return .{
        .mutates = true,
        .ordered = true,
        .groups = &.{.basic},
        .keys = keys,
        .result = result,
    };
}

/// Resolves a command name without regard to letter case.
pub fn parse(name: []const u8) ?Command {
    return @import("utils.zig").enumTypeFromStr(Command, name);
}

/// Names of all public commands in declaration order.
pub const public_names: []const []const u8 = blk: {
    var names: []const []const u8 = &.{};
    for (std.enums.values(Command)) |command| {
        if (spec(command).public) {
            names = names ++ [_][]const u8{@tagName(command)};
        }
    }

    break :blk names;
};
