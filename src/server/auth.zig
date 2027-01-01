//! Token authentication and command/key authorization backed by an external ZON file.

const std = @import("std");
const runtime_io = @import("runtime_io");
const sync = @import("sync");
const Config = @import("config.zig");
const ZType = @import("../protocol/types.zig").ZType;
const AuthTypes = @import("auth_types.zig");
const auth_file = @import("auth_file.zig");
const registry = @import("registry.zig");
const expiry = @import("expiry.zig");
const auth_limiter = @import("auth_limiter.zig");
const Address = @import("network/address.zig").Address;
const LogLimiter = @import("network/log_limiter.zig");

pub const CommandGroup = AuthTypes.CommandGroup;
pub const Permissions = AuthTypes.Permissions;
pub const PrincipalConfig = AuthTypes.PrincipalConfig;
pub const File = AuthTypes.File;

pub const Principal = auth_file.Principal;

const Store = @This();

pub const Session = struct {
    principal_id: [64]u8 = @splat(0),
    principal_id_len: usize = 0,
    credential_hash: [32]u8 = @splat(0),
    failures: auth_limiter.Failures = .{},

    /// Address whose failures are counted across connections.
    source: ?Address = null,

    pub fn isAuthenticated(self: *const Session) bool {
        return self.principal_id_len != 0;
    }

    pub fn clear(self: *Session) void {
        self.principal_id_len = 0;
        self.credential_hash = @splat(0);
    }
};

allocator: std.mem.Allocator,
enabled: bool,
mutex: sync.Mutex = .{},
generation: std.atomic.Value(usize) = .init(0),
arena: std.heap.ArenaAllocator,
principals: []Principal = &.{},

/// Failures per source address, guarded by `mutex`; null when authentication is off.
sources: ?*auth_limiter.Sources = null,
failure_log: LogLimiter = .{},

pub fn init(allocator: std.mem.Allocator, config: Config.AuthConfig) !Store {
    if (!config.enabled) {
        return .{ .allocator = allocator, .enabled = false, .arena = .init(allocator) };
    }

    const loaded = try load(allocator, config);
    errdefer loaded.arena.deinit();

    const sources = try allocator.create(auth_limiter.Sources);
    sources.* = .{};

    return .{
        .allocator = allocator,
        .enabled = true,
        .arena = loaded.arena,
        .principals = loaded.principals,
        .sources = sources,
    };
}

/// Principals and the arena that owns them.
const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    principals: []Principal,
};

/// Reads and validates the principals file.
fn load(allocator: std.mem.Allocator, config: Config.AuthConfig) !Loaded {
    const path = config.path orelse return error.MissingAuthPath;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();

    const principals = try auth_file.load(allocator, arena.allocator(), path);

    return .{ .arena = arena, .principals = principals };
}

pub fn initPath(allocator: std.mem.Allocator, path: []const u8) !Store {
    return init(allocator, .{
        .enabled = true,
        .path = path,
    });
}

pub fn deinit(self: *Store) void {
    if (self.sources) |sources| {
        self.allocator.destroy(sources);
    }

    self.arena.deinit();
}

/// Binds the session to the principal that owns `token`. Failures count against
/// both the session and its source address; either one can block further attempts.
pub fn authenticate(
    self: *Store,
    session: *Session,
    token: []const u8,
    policy: Config.AuthConfig,
) error{ InvalidCredentials, AuthRateLimited }!void {
    self.mutex.lock();
    defer self.mutex.unlock();

    const now = std.Io.Clock.awake.now(runtime_io.get()).toMilliseconds();
    if (session.failures.isBlocked(now)) return error.AuthRateLimited;

    if (self.sources) |sources| {
        if (session.source) |source| {
            if (sources.isBlocked(source, now)) return error.AuthRateLimited;
        }
    }

    if (self.findPrincipal(token)) |principal_index| {
        const selected = self.principals[principal_index];
        @memcpy(session.principal_id[0..selected.id.len], selected.id);
        session.principal_id_len = selected.id.len;
        session.credential_hash = selected.token_hash;
        session.failures = .{};

        return;
    }

    // A success does not clear the source: a client with one valid token must
    // not be able to keep guessing others.
    session.failures.record(now, policy);

    if (self.sources) |sources| {
        if (session.source) |source| {
            sources.record(source, now, policy);
        }
    }

    return error.InvalidCredentials;
}

fn findPrincipal(self: *const Store, token: []const u8) ?usize {
    if (!self.enabled) return null;

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(token, &digest, .{});

    var matched: ?usize = null;
    for (self.principals, 0..) |entry, index| {
        if (std.crypto.timing_safe.eql([32]u8, digest, entry.token_hash)) {
            matched = index;
        }
    }

    return matched;
}

fn principalById(self: *Store, id: []const u8) ?*Principal {
    for (self.principals) |*entry| {
        if (std.mem.eql(u8, entry.id, id)) return entry;
    }

    return null;
}

fn validateSessionLocked(self: *Store, session: *Session) ?*Principal {
    if (!session.isAuthenticated()) return null;

    const selected = self.principalById(session.principal_id[0..session.principal_id_len]) orelse {
        session.clear();
        return null;
    };

    if (!std.crypto.timing_safe.eql([32]u8, session.credential_hash, selected.token_hash)) {
        session.clear();
        return null;
    }

    return selected;
}

pub fn authorize(
    self: *Store,
    session: *Session,
    command_set: []const ZType,
) error{ NoAuth, NoPermission }!void {
    self.mutex.lock();
    defer self.mutex.unlock();

    const selected = self.validateSessionLocked(session) orelse return error.NoAuth;
    if (!authorizePrincipal(selected, command_set)) return error.NoPermission;
}

fn authorizePrincipal(selected: *const Principal, command_set: []const ZType) bool {
    if (command_set.len == 0 or command_set[0] != .str) return false;

    const name = command_set[0].str;
    const permissions = selected.permissions;
    const command = registry.parse(name);
    const spec = if (command) |known| registry.spec(known) else null;

    if (nameListed(permissions.deny, "*") or nameListed(permissions.deny, name)) return false;

    if (!nameListed(permissions.allow, "*") and !nameListed(permissions.allow, name) and
        !groupsAllow(permissions.groups, spec))
    {
        return false;
    }

    // Unknown names address no keys; the dispatcher rejects them.
    const known = spec orelse return true;
    if (known.admin and !permissions.admin) return false;

    const args = command_set[1..];
    if (expiry.expiresAtOnce(command.?, args, unixMillis()) and
        !keyAllowed(permissions, .{ .delete = true }, args[0]))
    {
        return false;
    }

    return keysAllowed(permissions, keysOf(command.?, args), args);
}

/// Returns the key access that one invocation needs.
fn keysOf(command: registry.Command, args: []const ZType) registry.Keys {
    if (command == .COPY and
        args.len == 3 and
        args[2] == .str and
        registry.isReplace(args[2].str))
    {
        return registry.copy_replace_keys;
    }

    return registry.spec(command).keys;
}

fn unixMillis() i64 {
    return std.Io.Clock.real.now(runtime_io.get()).toMilliseconds();
}

/// Replaces the principals with those in the configured file. Only an authorized
/// administrator can cause the file to be read.
pub fn reload(self: *Store, session: *Session, config: Config.AuthConfig) !void {
    {
        self.mutex.lock();
        defer self.mutex.unlock();

        try self.authorizeReloadLocked(session);
    }

    const replacement = try load(self.allocator, config);
    var discarded = replacement.arena;
    defer discarded.deinit();

    self.mutex.lock();
    defer self.mutex.unlock();

    // Another reload may have revoked this administrator while the file was read.
    try self.authorizeReloadLocked(session);
    discarded = self.arena;
    self.arena = replacement.arena;
    self.principals = replacement.principals;
    _ = self.generation.fetchAdd(1, .monotonic);
}

fn authorizeReloadLocked(self: *Store, session: *Session) error{NoPermission}!void {
    const selected = self.validateSessionLocked(session) orelse return error.NoPermission;
    const request = [_]ZType{ .{ .str = "AUTH" }, .{ .str = "RELOAD" } };
    if (!selected.permissions.admin or !authorizePrincipal(selected, &request)) {
        return error.NoPermission;
    }
}

pub fn currentGeneration(self: *const Store) usize {
    return self.generation.load(.monotonic);
}

fn nameListed(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| {
        if (std.ascii.eqlIgnoreCase(candidate, name)) return true;
    }

    return false;
}

fn groupsAllow(granted: []const CommandGroup, spec: ?registry.Spec) bool {
    for (granted) |group| {
        if (group == .all) return true;

        if (spec) |known| {
            if (std.mem.indexOfScalar(CommandGroup, known.groups, group) != null) return true;
        }
    }

    return false;
}

fn keysAllowed(permissions: Permissions, keys: registry.Keys, args: []const ZType) bool {
    switch (keys) {
        .none => return true,
        .leading => |required| for (required, 0..) |access, index| {
            // A missing argument is not a key, so it is never in scope.
            if (index >= args.len or !keyAllowed(permissions, access, args[index])) return false;
        },
        .every => |access| for (args) |key| {
            if (!keyAllowed(permissions, access, key)) return false;
        },
        .pairs => |access| {
            var index: usize = 0;
            while (index < args.len) : (index += 2) {
                if (!keyAllowed(permissions, access, args[index])) return false;
            }
        },
        .keyspace => |access| return (!access.read or hasWildcard(permissions.read)) and
            (!access.write or hasWildcard(permissions.write)) and
            (!access.delete or hasWildcard(permissions.delete)),
    }

    return true;
}

fn keyAllowed(permissions: Permissions, access: registry.Access, key: ZType) bool {
    if (key != .str) return false;

    return (!access.read or prefixAllowed(permissions.read, key.str)) and
        (!access.write or prefixAllowed(permissions.write, key.str)) and
        (!access.delete or prefixAllowed(permissions.delete, key.str));
}

fn prefixAllowed(prefixes: []const []const u8, key: []const u8) bool {
    for (prefixes) |prefix| {
        if (std.mem.eql(u8, prefix, "*") or std.mem.startsWith(u8, key, prefix)) return true;
    }

    return false;
}

fn hasWildcard(prefixes: []const []const u8) bool {
    for (prefixes) |prefix| {
        if (std.mem.eql(u8, prefix, "*")) return true;
    }

    return false;
}
