//! Defines server configuration defaults and loads values from a Zig Object Notation file.

const std = @import("std");
const fs = @import("fs");
const utils = @import("utils.zig");
const Address = @import("network/address.zig").Address;

pub const NetworkConfig = struct {
    idle_timeout_ms: u32 = 0,
    request_timeout_ms: u32 = 0,
    /// Maximum complete commands processed before flushing a pipeline batch.
    /// Zero disables the command-count boundary.
    max_pipeline_commands: usize = 256,
    /// Flush pending replies after this many bytes. Zero disables batching by size.
    max_pending_response_bytes: usize = 1024 * 1024,
    /// Maximum encoded size of one response. Zero disables the per-response limit.
    max_response_bytes: usize = 8 * 1024 * 1024,
};

pub const SnapshotConfig = struct {
    path: ?[]const u8 = null,
    interval_secs: u32 = 0,
    keep_last: usize = 0,
};

pub const LogConfig = struct {
    level: enum { debug, info, warning, @"error" } = .debug,
};

pub const AuthConfig = struct {
    enabled: bool = false,
    path: ?[]const u8 = null,
    timeout_ms: u32 = 5000,
    max_attempts: u16 = 5,
    rate_window_ms: u32 = 60_000,
    rate_block_ms: u32 = 60_000,
};

/// Default path used when no configuration file is supplied.
pub const DEFAULT_PATH: []const u8 = "./zcached.conf.zon";

/// Server settings, including defaults and allocator-owned parsed values.
const Config = @This();

pub const Memory = struct {
    /// Number of memory shards; must be positive.
    shard_count: usize = 16,
    /// Initial entry capacity per shard.
    default_capacity: usize = 64,
    /// Global requested-byte limit; zero falls back to `max_memory`.
    limit: usize = 0,

    const Fields = enum {
        shard_count,
        default_capacity,
        limit,
    };
};

/// Append-only-file persistence and rewrite settings.
pub const AOFConfig = struct {
    /// Policy controlling when append-only data is flushed.
    pub const FlushStrategy = enum {
        /// Flush after each write operation.
        always,
        /// Flush periodically, normally once per second.
        everysec,
        /// Choose flushing behavior automatically.
        auto,
        /// Do not flush automatically.
        no,
    };
    /// Flush strategy for the AOF file.
    /// Options: "always", "everysec", "no", default: "everysec"
    /// - "always" - flush every write operation (not recommended for performance)
    /// - "everysec" - flush every second (default)
    /// - "no" - never flush, only write to the file (not recommended for performance)
    ///   and can lead to data loss in case of a crash
    /// If you want to disable AOF, set `flush_strategy` to `no`.
    flush_strategy: AOFConfig.FlushStrategy = .everysec, // default: "everysec"
    /// Path to the AOF file.
    path: ?[]const u8 = null,
    /// Percentage of the AOF file to rewrite.
    rewrite_percentage: u32 = 100, // 100%
    /// Minimum size of the AOF file to rewrite.
    /// Minimum AOF size that permits a rewrite.
    rewrite_min_size: usize = 64 * 1024 * 1024, // 64MB
    /// Initial buffer capacity used while rewriting the AOF.
    rewrite_buffer_size: usize = 64 * 1024, // 64KB
    /// Maximum buffer capacity used while rewriting the AOF.
    rewrite_buffer_max_size: usize = 256 * 1024, // 256KB

    /// Configuration keys recognized inside the AOF section.
    const Fields = enum {
        flush_strategy,
        path,
        rewrite_percentage,
        rewrite_min_size,
    };
};

/// Initial capacities and retry timing for background-agent queues.
pub const AgentConfig = struct {
    /// Initial capacity of each background worker queue.
    // Default capacity of the background worker queues
    // Queues size are dynamic, this is just the initial capacity
    default_capacity: usize = 64,
    /// Maximum retries when a task cannot be rescheduled.
    // Number of times to retry rescheduling a task if rescheduling fails
    reschedule_retries: usize = 5,
    /// Delay between reschedule retries, in milliseconds.
    // Delay between reschedule retries in milliseconds
    reschedule_retry_delay_ms: u64 = 100,

    /// Configuration keys recognized in the agent section.
    const Fields = enum {
        default_capacity,
        reschedule_retries,
        reschedule_retry_delay_ms,
    };
};

/// TLS activation, certificate paths, and peer-verification policy.
pub const TLSConfig = struct {
    /// Whether TLS is enabled for the server.
    enabled: bool = false,
    /// Path to a PEM server certificate chain file, with the leaf certificate first.
    cert_path: ?[]const u8 = null,
    /// Path to the PEM private key matching the server certificate.
    key_path: ?[]const u8 = null,
    /// Path to a PEM CA bundle used to validate client certificates.
    ca_path: ?[]const u8 = null,
    /// Whether to request and verify client certificates during the TLS handshake.
    verify_mode: TLSConfig.VerifyMode = .none,

    /// Available peer certificate verification modes.
    pub const VerifyMode = enum {
        /// Do not request or verify client certificates.
        none,
        /// Verify a provided client certificate, but allow clients without one.
        peer,
        /// Require and verify a client certificate.
        fail_if_no_peer_cert,
        /// Verify a provided client certificate once; does not require one.
        client_once,
    };

    /// Rejects incomplete or unsafe TLS settings before opening certificate files.
    pub fn validate(self: TLSConfig) !void {
        if (!self.enabled) return;

        const cert_path = self.cert_path orelse return error.InvalidTLSConfig;
        const key_path = self.key_path orelse return error.InvalidTLSConfig;
        if (!validTLSPath(cert_path) or !validTLSPath(key_path)) return error.InvalidTLSConfig;
        if (self.ca_path) |path| {
            if (!validTLSPath(path)) return error.InvalidTLSConfig;
        }
        if (self.verify_mode != .none and self.ca_path == null) return error.InvalidTLSConfig;
    }

    fn validTLSPath(path: []const u8) bool {
        return path.len > 0 and std.mem.indexOfScalar(u8, path, 0) == null;
    }

    /// Configuration keys recognized in the TLS section.
    const Fields = enum {
        enabled,
        cert_path,
        key_path,
        ca_path,
        verify_mode,
    };
};

/// Listening address, including its port.
address: Address = Address.initIp4(.{ 127, 0, 0, 1 }, 7556),

/// Log file path used when initializing the logger.
loger_path: []const u8 = DEFAULT_PATH,

/// Global maximum active client connections admitted by the main acceptor.
max_clients: usize = 512,
/// Legacy fallback for `memory.limit`; zero means unlimited.
max_memory: usize = 0, // 0 means unlimited, value in bytes
/// Initial client buffer size in bytes; it may grow for larger payloads.
client_buffer: usize = 4096, // its resized if more space is requied
/// Number of worker threads.
workers: usize = 4,
/// Whether request and response payloads are included in logs; disabled by default.
log_network_payloads: bool = false,

/// Settings for append-only persistence.
aof: AOFConfig = .{},
/// Settings for secure transport.
tls: TLSConfig = .{},
/// Settings for background task queues.
agent: AgentConfig = .{},
/// Sharding settings; a zero section limit falls back to `max_memory`.
memory: Memory = .{},
network: NetworkConfig = .{},
snapshot: SnapshotConfig = .{},
log: LogConfig = .{},
auth: AuthConfig = .{},

/// IP addresses permitted by the access middleware; storage is owned by this config.
whitelist: std.array_list.Managed(Address) = undefined,
/// Maximum request size in bytes; zero means unlimited.
max_request_size: usize = 10 * 1024 * 1024, // 0 means unlimited, value in bytes

/// Allocator used for whitelist storage and parsed TLS/AOF path strings.
allocator: std.mem.Allocator,

/// Releases the whitelist and parsed paths allocated from `allocator`.
pub fn deinit(config: *const Config) void {
    config.whitelist.deinit();
    if (config.tls.cert_path != null) config.allocator.free(config.tls.cert_path.?);
    if (config.tls.key_path != null) config.allocator.free(config.tls.key_path.?);
    if (config.tls.ca_path != null) config.allocator.free(config.tls.ca_path.?);
    if (config.aof.path != null) config.allocator.free(config.aof.path.?);
    if (config.snapshot.path) |path| config.allocator.free(path);
    if (config.auth.path) |path| config.allocator.free(path);
}

/// Returns the configured listening address by value.
pub fn getAddress(self: *const Config) Address {
    return self.address;
}

/// Loads defaults and applies values from an optional ZON file.
/// A missing file leaves defaults intact; I/O and allocation errors are propagated.
/// Parsed path strings and whitelist storage are owned by the returned config.
const RawConfig = struct {
    address: []const u8 = "127.0.0.1",
    port: u16 = 7556,
    max_clients: usize = 512,
    max_memory: usize = 0,
    max_request_size: usize = 10 * 1024 * 1024,
    workers: usize = 4,
    client_buffer: usize = 4096,
    log_network_payloads: bool = false,
    tls: TLSConfig = .{},
    aof: AOFConfig = .{},
    memory: Memory = .{},
    network: NetworkConfig = .{},
    snapshot: SnapshotConfig = .{},
    log: LogConfig = .{},
    auth: AuthConfig = .{},
    agent: AgentConfig = .{},
    whitelist: []const []const u8 = &.{},
};

pub fn load(allocator: std.mem.Allocator, file_path: ?[]const u8, log_path: ?[]const u8) !Config {
    var path: []const u8 = DEFAULT_PATH;
    if (file_path != null) path = file_path.?;

    var config = Config{
        .allocator = allocator,
        .whitelist = std.array_list.Managed(Address).init(allocator),
    };
    errdefer config.deinit();
    if (log_path != null) config.loger_path = log_path.?;

    var timestamp: [40]u8 = undefined;
    const t_size = utils.timestampf(&timestamp);

    std.debug.print(
        "INFO [{s}] * loading config file from: {s}\n",
        .{ timestamp[0..t_size], path },
    );

    utils.createPath(path);

    const file = fs.cwd().openFile(path, .{ .mode = .read_only }) catch |err| {
        // if the file doesn't exist, just return the default config
        if (err == error.FileNotFound) return config;
        return err;
    };
    defer file.close();

    const file_size = (try file.stat()).size;
    const config_bytes = try file.readToEndAllocOptions(
        allocator,
        file_size,
        0,
        .@"1",
        0,
    );
    defer allocator.free(config_bytes);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const source = try scratch.allocator().dupeSentinel(u8, config_bytes, 0);
    var ast = try std.zig.Ast.parse(allocator, source, .{ .mode = .zon });
    defer ast.deinit(allocator);
    if (ast.errors.len != 0) return error.ParseZon;
    var zoir = std.zig.ZonGen.generate(allocator, ast, .{ .parse_str_lits = false }) catch |err| {
        if (err != error.OutOfMemory) return error.ParseZon;
        return err;
    };
    defer zoir.deinit(allocator);
    if (whitelistNode(&zoir)) |node| switch (node.get(&zoir)) {
        .array_literal => {},
        else => return error.ParseZon,
    };
    const raw = std.zon.parse.fromZoir(RawConfig, .{
        .arena = scratch.allocator(),
        .ast = &ast,
        .zoir = &zoir,
        .diagnostics = &diagnostics,
    }) catch |err| {
        if (err == error.ParseZon) std.debug.print("{f}", .{diagnostics.fmt(@typeName(RawConfig))});
        return err;
    };
    config.address = try Address.parseIp(raw.address, raw.port);
    config.max_clients = raw.max_clients;
    config.max_memory = raw.max_memory;
    config.max_request_size = raw.max_request_size;
    config.workers = raw.workers;
    config.client_buffer = raw.client_buffer;
    config.log_network_payloads = raw.log_network_payloads;
    config.memory = raw.memory;
    config.network = raw.network;
    config.log = raw.log;
    config.tls = raw.tls;
    config.tls.cert_path = null;
    config.tls.key_path = null;
    config.tls.ca_path = null;
    config.tls.cert_path = try duplicateOptionalPath(allocator, raw.tls.cert_path);
    config.tls.key_path = try duplicateOptionalPath(allocator, raw.tls.key_path);
    config.tls.ca_path = try duplicateOptionalPath(allocator, raw.tls.ca_path);
    config.aof = raw.aof;
    config.aof.path = null;
    config.aof.path = try duplicateOptionalPath(allocator, raw.aof.path);
    config.snapshot = raw.snapshot;
    config.snapshot.path = null;
    config.snapshot.path = duplicateOptionalPath(allocator, raw.snapshot.path) catch |err| {
        if (err == error.InvalidPath) return error.InvalidSnapshotPath;
        return err;
    };
    config.auth = raw.auth;
    config.auth.path = null;
    config.auth.path = duplicateOptionalPath(allocator, raw.auth.path) catch |err| {
        if (err == error.InvalidPath) return error.InvalidAuthPath;
        return err;
    };
    config.agent = raw.agent;
    for (raw.whitelist) |address| try config.whitelist.append(try Address.parseIp(address, raw.port));
    try config.validate();

    return config;
}

fn whitelistNode(zoir: *const std.zig.Zoir) ?std.zig.Zoir.Node.Index {
    const root = @as(std.zig.Zoir.Node.Index, .root).get(zoir);
    if (root != .struct_literal) return null;
    const start = @backingInt(root.struct_literal.vals.start);
    for (root.struct_literal.names, 0..) |name, offset| {
        if (std.mem.eql(u8, name.get(zoir), "whitelist")) return @fromBackingInt(start + @as(u32, @intCast(offset)));
    }
    return null;
}

fn duplicateOptionalPath(allocator: std.mem.Allocator, path: ?[]const u8) !?[]const u8 {
    const value = path orelse return null;
    if (value.len == 0 or std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidPath;
    return try allocator.dupe(u8, value);
}

fn validate(config: Config) !void {
    if (config.workers == 0) return error.InvalidWorkerCount;
    if (config.max_clients == 0) return error.InvalidClientLimit;
    if (config.client_buffer == 0) return error.InvalidClientBuffer;
    if (config.memory.shard_count == 0) return error.InvalidShardCount;
    try config.tls.validate();
}
