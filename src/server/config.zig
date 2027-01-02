//! Defines server configuration defaults and loads values from a Zig Object Notation file.

const std = @import("std");
const fs = @import("fs");
const runtime_io = @import("runtime_io");
const utils = @import("utils.zig");
const Address = @import("network/address.zig").Address;
const Logger = @import("logger.zig");

pub const NetworkConfig = struct {
    idle_timeout_ms: u32 = 0,

    /// Time to receive a request completely after its first bytes, and to finish a TLS
    /// handshake. A client could otherwise keep the memory of its unfinished request
    /// forever. Zero disables it.
    request_timeout_ms: u32 = 30_000,

    /// Time to send one batch of replies. A client that does not read them would
    /// otherwise keep its connection and their memory forever. Zero disables it.
    write_timeout_ms: u32 = 30_000,

    /// Connections the kernel queues until the server accepts them.
    accept_backlog: u31 = 1024,

    /// Maximum complete commands processed before flushing a pipeline batch.
    /// Zero disables the command-count boundary.
    max_pipeline_commands: usize = 256,

    /// Flush pending replies after this many bytes. Zero disables batching by size.
    max_pending_response_bytes: usize = 1024 * 1024,

    /// Maximum encoded size of one response. Zero disables the per-response limit.
    max_response_bytes: usize = 8 * 1024 * 1024,
};

const RawNetworkConfig = struct {
    idle_timeout_ms: u32 = 0,
    request_timeout_ms: u32 = (NetworkConfig{}).request_timeout_ms,
    write_timeout_ms: u32 = (NetworkConfig{}).write_timeout_ms,
    accept_backlog: u31 = 1024,
    max_pipeline_commands: usize = 256,
    max_pending_response_bytes: std.zig.Zoir.Node.Index = .root,
    max_response_bytes: std.zig.Zoir.Node.Index = .root,
};

pub const SnapshotConfig = struct {
    path: ?[]const u8 = null,
    interval_secs: u32 = 0,

    /// Newest snapshots to keep after a save. Zero keeps all, so that clients that may
    /// use SAVE can fill the disk.
    keep_last: usize = 5,
};

pub const LogLevel = enum { debug, info, warning, @"error" };

pub const LogConfig = struct {
    level: LogLevel = .info,
    path: ?[]const u8 = null,
    stdout: bool = false,
    flush_interval_ms: u32 = 1000,
    buffer_size: usize = 4096,
    batch_size: usize = 64 * 1024,
    max_buffer_size: usize = 256 * 1024,
};

const RawLogConfig = struct {
    level: LogLevel = .info,
    path: ?[]const u8 = null,
    stdout: bool = false,
    flush_interval_ms: u32 = 1000,
    buffer_size: std.zig.Zoir.Node.Index = .root,
    batch_size: std.zig.Zoir.Node.Index = .root,
    max_buffer_size: std.zig.Zoir.Node.Index = .root,
};

pub const MaintenanceConfig = struct {
    expired_key_purge_interval_ms: u32 = 1000,

    /// Time after which shutdown abandons a snapshot that the AOF makes redundant; 0 never does.
    shutdown_timeout_ms: u32 = 10000,
    save_on_shutdown: bool = true,
    flush_aof_on_shutdown: bool = true,
};

pub const DaemonConfig = struct {
    enabled: bool = false,
    pid_path: ?[]const u8 = null,

    /// Directory the daemon runs in; relative paths in this file resolve against it.
    working_directory: ?[]const u8 = null,
};

pub const AuthConfig = struct {
    enabled: bool = false,
    path: ?[]const u8 = null,
    timeout_ms: u32 = 5000,
    max_attempts: u16 = 5,
    rate_window_ms: u32 = 60_000,
    rate_block_ms: u32 = 60_000,
};

/// Largest accepted `client_buffer`; every connection reserves two of them.
pub const MAX_CLIENT_BUFFER: usize = 16 * 1024 * 1024;

/// Default path used when no configuration file is supplied.
pub const DEFAULT_PATH: []const u8 = "./zcached.conf.zon";

/// Server settings, including defaults and allocator-owned parsed values.
const Config = @This();

pub const Memory = struct {
    /// Number of memory shards; must be positive.
    shard_count: usize = 16,

    /// Initial entry capacity per shard.
    default_capacity: usize = 64,

    /// Fixed allocator pool size reserved independently for each shard.
    allocator_pool_size: usize = 512 * 1024,

    /// Additional buddy-pool chunk allocated when a shard pool is exhausted.
    pool_growth_chunk: usize = 128 * 1024,

    /// Pool utilization below which an empty growth chunk may be reclaimed.
    pool_shrink_threshold: f64 = 0.25,

    /// Maximum fraction of pool capacity removed by one shrink pass.
    pool_shrink_factor: f64 = 0.5,

    /// Cooldown and minimum interval between shrink attempts in milliseconds.
    pool_shrink_interval: u64 = 30_000,

    /// Requests transparent huge pages for shard pool chunks where supported.
    huge_pages: bool = false,

    /// Global requested-byte limit; zero falls back to `max_memory`.
    limit: usize = 0,

    const Fields = enum {
        shard_count,
        default_capacity,
        allocator_pool_size,
        pool_growth_chunk,
        pool_shrink_threshold,
        pool_shrink_factor,
        pool_shrink_interval,
        huge_pages,
        limit,
    };
};

const RawMemory = struct {
    shard_count: usize = 16,
    default_capacity: usize = 64,
    allocator_pool_size: std.zig.Zoir.Node.Index = .root,
    pool_growth_chunk: std.zig.Zoir.Node.Index = .root,
    pool_shrink_threshold: f64 = 0.25,
    pool_shrink_factor: f64 = 0.5,
    pool_shrink_interval: u64 = 30_000,
    huge_pages: bool = false,
    limit: std.zig.Zoir.Node.Index = .root,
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

    /// Size of the chunks in which records wait to be written. With `.everysec`, a full
    /// chunk is written immediately.
    buffer_size: usize = 256 * 1024,

    /// Memory for chunks that is kept for reuse after they were written.
    buffer_max_size: usize = 1024 * 1024,

    /// Minimum buffered bytes that trigger an automatic flush.
    auto_flush_threshold: usize = 4 * 1024,

    /// Configuration keys recognized inside the AOF section.
    const Fields = enum {
        flush_strategy,
        path,
        rewrite_percentage,
        rewrite_min_size,
        buffer_size,
        buffer_max_size,
        auto_flush_threshold,
    };
};

const RawAOFConfig = struct {
    flush_strategy: AOFConfig.FlushStrategy = .everysec,
    path: ?[]const u8 = null,
    rewrite_percentage: u32 = 100,
    rewrite_min_size: std.zig.Zoir.Node.Index = .root,
    rewrite_buffer_size: std.zig.Zoir.Node.Index = .root,
    rewrite_buffer_max_size: std.zig.Zoir.Node.Index = .root,
    buffer_size: std.zig.Zoir.Node.Index = .root,
    buffer_max_size: std.zig.Zoir.Node.Index = .root,
    auto_flush_threshold: std.zig.Zoir.Node.Index = .root,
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

pub const IOConfig = struct {
    /// Maximum number of completed fiber stacks pooled per evented backend.
    fiber_stack_pool_capacity: usize = 2,

    /// Guarded stack size in bytes for newly allocated fibers.
    fiber_stack_size: usize = 4 * 1024 * 1024,

    /// Microseconds that a worker polls for events before its thread sleeps.
    /// Zero lets it sleep at once.
    busy_poll_us: u32 = 0,
};

const RawIOConfig = struct {
    fiber_stack_pool_capacity: usize = 2,
    fiber_stack_size: std.zig.Zoir.Node.Index = .root,
    busy_poll_us: u32 = 0,
};

/// Listening address, including its port.
address: Address = Address.initIp4(.{ 127, 0, 0, 1 }, 7556),

/// Log file path used when initializing the logger.
loger_path: []const u8 = DEFAULT_PATH,

/// Global maximum active client connections admitted by the main acceptor.
max_clients: usize = 512,

/// Legacy fallback for `memory.limit`; zero means unlimited.
max_memory: usize = 0, // 0 means unlimited, value in bytes

/// Initial size of the receive and send buffer of each connection; both grow on demand.
client_buffer: usize = 4096,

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

/// Settings for maintenance and graceful shutdown behavior.
maintenance: MaintenanceConfig = .{},

/// Optional daemon process settings.
daemon: DaemonConfig = .{},

/// I/O configuration settings.
io: IOConfig = .{},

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

/// Most elements that the arrays, maps, and sets of one request may have together; zero
/// means unlimited. An element of three bytes takes more than 64 bytes once it is parsed.
max_request_elements: usize = 1024 * 1024,

/// Whether the implicit default file was missing, so that every setting is a default.
missing_file: bool = false,

/// Allocator used for whitelist storage and parsed TLS/AOF path strings.
allocator: std.mem.Allocator,

/// Releases the whitelist and parsed paths allocated from `allocator`.
pub fn deinit(config: *const Config) void {
    config.whitelist.deinit();

    if (config.tls.cert_path != null) {
        config.allocator.free(config.tls.cert_path.?);
    }

    if (config.tls.key_path != null) {
        config.allocator.free(config.tls.key_path.?);
    }

    if (config.tls.ca_path != null) {
        config.allocator.free(config.tls.ca_path.?);
    }

    if (config.aof.path != null) {
        config.allocator.free(config.aof.path.?);
    }

    if (config.snapshot.path) |path| {
        config.allocator.free(path);
    }

    if (config.auth.path) |path| {
        config.allocator.free(path);
    }

    if (config.log.path) |path| {
        config.allocator.free(path);
    }

    if (config.daemon.pid_path) |path| {
        config.allocator.free(path);
    }

    if (config.daemon.working_directory) |path| {
        config.allocator.free(path);
    }
}

/// Returns the configured listening address by value.
pub fn getAddress(self: *const Config) Address {
    return self.address;
}

const RawConfig = struct {
    address: []const u8 = "127.0.0.1",
    port: u16 = 7556,
    max_clients: usize = 512,
    max_memory: std.zig.Zoir.Node.Index = .root,
    max_request_size: std.zig.Zoir.Node.Index = .root,
    max_request_elements: usize = 1024 * 1024,
    workers: usize = 4,
    client_buffer: std.zig.Zoir.Node.Index = .root,
    log_network_payloads: bool = false,
    tls: TLSConfig = .{},
    aof: RawAOFConfig = .{},
    io: RawIOConfig = .{},
    memory: RawMemory = .{},
    network: RawNetworkConfig = .{},
    snapshot: SnapshotConfig = .{},
    log: RawLogConfig = .{},
    auth: AuthConfig = .{},
    agent: AgentConfig = .{},
    maintenance: MaintenanceConfig = .{},
    daemon: DaemonConfig = .{},
    whitelist: []const []const u8 = &.{},
};

fn parseByteSize(
    node: std.zig.Zoir.Node.Index,
    default: usize,
    zoir: *const std.zig.Zoir,
    ast: *const std.zig.Ast,
    arena: std.mem.Allocator,
) error{ ParseZon, OutOfMemory }!usize {
    if (node == .root) return default;

    switch (node.get(zoir)) {
        .int_literal => |literal| switch (literal) {
            .small => |value| return std.math.cast(usize, value) orelse error.ParseZon,
            .big => |value| return value.toInt(usize) catch error.ParseZon,
        },
        .string_literal => {
            var diagnostics: std.zon.parse.Diagnostics = undefined;
            const value = try std.zon.parse.fromZoir([]const u8, .{
                .arena = arena,
                .ast = ast,
                .zoir = zoir,
                .node = node,
                .diagnostics = &diagnostics,
            });

            const text = std.mem.trim(u8, value, " \t");
            var digit_count: usize = 0;
            while (digit_count < text.len and
                std.ascii.isDigit(text[digit_count])) : (digit_count += 1)
            {}

            if (digit_count == 0) return error.ParseZon;

            const number = std.fmt.parseInt(
                usize,
                text[0..digit_count],
                10,
            ) catch return error.ParseZon;

            const unit = std.mem.trim(u8, text[digit_count..], " \t");
            const multiplier: usize = if (std.mem.eql(u8, unit, "") or std.mem.eql(u8, unit, "B"))
                1
            else if (std.mem.eql(u8, unit, "KiB"))
                1024
            else if (std.mem.eql(u8, unit, "MiB"))
                1024 * 1024
            else if (std.mem.eql(u8, unit, "GiB"))
                1024 * 1024 * 1024
            else if (std.mem.eql(u8, unit, "TiB"))
                1024 * 1024 * 1024 * 1024
            else
                return error.ParseZon;

            return std.math.mul(usize, number, multiplier) catch error.ParseZon;
        },
        else => return error.ParseZon,
    }
}

/// Loads defaults and applies values from a ZON file.
/// Without `file_path` the default file is optional; a named file must exist.
/// Parsed path strings and whitelist storage are owned by the returned config.
pub fn load(allocator: std.mem.Allocator, file_path: ?[]const u8, log_path: ?[]const u8) !Config {
    var path: []const u8 = DEFAULT_PATH;
    if (file_path != null) {
        path = file_path.?;
    }

    var config = Config{
        .allocator = allocator,
        .whitelist = std.array_list.Managed(Address).init(allocator),
    };
    errdefer config.deinit();

    if (log_path != null) {
        config.loger_path = log_path.?;
    }

    var timestamp: [40]u8 = undefined;
    const t_size = utils.timestampf(&timestamp);

    std.debug.print(
        "INFO [{s}] * loading config file from: {s}\n",
        .{ timestamp[0..t_size], path },
    );

    const file = fs.cwd().openFile(path, .{ .mode = .read_only }) catch |err| {
        if (err != error.FileNotFound or file_path != null) return err;

        config.missing_file = true;

        return config;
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

    var zoir = std.zig.ZonGen.generate(
        allocator,
        ast,
        .{ .parse_str_lits = false },
    ) catch |err| {
        if (err != error.OutOfMemory) return error.ParseZon;

        return err;
    };
    defer zoir.deinit(allocator);

    // Without a valid tree there are no nodes to look at; `fromZoir` reports the errors.
    if (!zoir.hasCompileErrors()) {
        if (whitelistNode(&zoir)) |node| {
            switch (node.get(&zoir)) {
                .array_literal => {},
                else => return error.ParseZon,
            }
        }
    }

    const raw = std.zon.parse.fromZoir(RawConfig, .{
        .arena = scratch.allocator(),
        .ast = &ast,
        .zoir = &zoir,
        .diagnostics = &diagnostics,
    }) catch |err| {
        if (err == error.ParseZon) {
            std.debug.print("{f}\n", .{diagnostics.fmt(path)});
        }

        return err;
    };

    config.address = try Address.parseIp(raw.address, raw.port);
    config.max_clients = raw.max_clients;

    config.max_memory = try parseByteSize(
        raw.max_memory,
        0,
        &zoir,
        &ast,
        scratch.allocator(),
    );

    config.max_request_size = try parseByteSize(
        raw.max_request_size,
        10 * 1024 * 1024,
        &zoir,
        &ast,
        scratch.allocator(),
    );

    config.max_request_elements = raw.max_request_elements;
    config.workers = raw.workers;

    config.io = .{
        .fiber_stack_pool_capacity = raw.io.fiber_stack_pool_capacity,
        .fiber_stack_size = try parseByteSize(
            raw.io.fiber_stack_size,
            4 * 1024 * 1024,
            &zoir,
            &ast,
            scratch.allocator(),
        ),
        .busy_poll_us = raw.io.busy_poll_us,
    };

    config.client_buffer = try parseByteSize(
        raw.client_buffer,
        4096,
        &zoir,
        &ast,
        scratch.allocator(),
    );

    config.log_network_payloads = raw.log_network_payloads;

    config.memory = .{
        .shard_count = raw.memory.shard_count,
        .default_capacity = raw.memory.default_capacity,
        .allocator_pool_size = try parseByteSize(
            raw.memory.allocator_pool_size,
            512 * 1024,
            &zoir,
            &ast,
            scratch.allocator(),
        ),
        .pool_growth_chunk = try parseByteSize(
            raw.memory.pool_growth_chunk,
            128 * 1024,
            &zoir,
            &ast,
            scratch.allocator(),
        ),
        .pool_shrink_threshold = raw.memory.pool_shrink_threshold,
        .pool_shrink_factor = raw.memory.pool_shrink_factor,
        .pool_shrink_interval = raw.memory.pool_shrink_interval,
        .huge_pages = raw.memory.huge_pages,
        .limit = try parseByteSize(
            raw.memory.limit,
            0,
            &zoir,
            &ast,
            scratch.allocator(),
        ),
    };

    config.network = .{
        .idle_timeout_ms = raw.network.idle_timeout_ms,
        .request_timeout_ms = raw.network.request_timeout_ms,
        .write_timeout_ms = raw.network.write_timeout_ms,
        .accept_backlog = raw.network.accept_backlog,
        .max_pipeline_commands = raw.network.max_pipeline_commands,
        .max_pending_response_bytes = try parseByteSize(
            raw.network.max_pending_response_bytes,
            1024 * 1024,
            &zoir,
            &ast,
            scratch.allocator(),
        ),
        .max_response_bytes = try parseByteSize(
            raw.network.max_response_bytes,
            8 * 1024 * 1024,
            &zoir,
            &ast,
            scratch.allocator(),
        ),
    };

    config.log = .{
        .level = raw.log.level,
        .path = null,
        .stdout = raw.log.stdout,
        .flush_interval_ms = raw.log.flush_interval_ms,
        .buffer_size = try parseByteSize(
            raw.log.buffer_size,
            4096,
            &zoir,
            &ast,
            scratch.allocator(),
        ),
        .batch_size = try parseByteSize(
            raw.log.batch_size,
            64 * 1024,
            &zoir,
            &ast,
            scratch.allocator(),
        ),
        .max_buffer_size = try parseByteSize(
            raw.log.max_buffer_size,
            256 * 1024,
            &zoir,
            &ast,
            scratch.allocator(),
        ),
    };

    config.log.path = try duplicateOptionalPath(allocator, raw.log.path);
    config.tls = raw.tls;
    config.tls.cert_path = null;
    config.tls.key_path = null;
    config.tls.ca_path = null;
    config.tls.cert_path = try duplicateOptionalPath(allocator, raw.tls.cert_path);
    config.tls.key_path = try duplicateOptionalPath(allocator, raw.tls.key_path);
    config.tls.ca_path = try duplicateOptionalPath(allocator, raw.tls.ca_path);

    config.aof = .{
        .flush_strategy = raw.aof.flush_strategy,
        .path = null,
        .rewrite_percentage = raw.aof.rewrite_percentage,
        .rewrite_min_size = try parseByteSize(
            raw.aof.rewrite_min_size,
            64 * 1024 * 1024,
            &zoir,
            &ast,
            scratch.allocator(),
        ),
        .rewrite_buffer_size = try parseByteSize(
            raw.aof.rewrite_buffer_size,
            64 * 1024,
            &zoir,
            &ast,
            scratch.allocator(),
        ),
        .rewrite_buffer_max_size = try parseByteSize(
            raw.aof.rewrite_buffer_max_size,
            256 * 1024,
            &zoir,
            &ast,
            scratch.allocator(),
        ),
        .buffer_size = try parseByteSize(
            raw.aof.buffer_size,
            256 * 1024,
            &zoir,
            &ast,
            scratch.allocator(),
        ),
        .buffer_max_size = try parseByteSize(
            raw.aof.buffer_max_size,
            1024 * 1024,
            &zoir,
            &ast,
            scratch.allocator(),
        ),
        .auto_flush_threshold = try parseByteSize(
            raw.aof.auto_flush_threshold,
            4 * 1024,
            &zoir,
            &ast,
            scratch.allocator(),
        ),
    };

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
    config.maintenance = raw.maintenance;

    config.daemon = .{
        .enabled = raw.daemon.enabled,
        .pid_path = try duplicateOptionalPath(allocator, raw.daemon.pid_path),
        .working_directory = try duplicateOptionalPath(allocator, raw.daemon.working_directory),
    };

    for (raw.whitelist) |address| {
        try config.whitelist.append(try Address.parseIp(address, raw.port));
    }

    try config.validate();

    return config;
}

/// Logs settings that are missing or unsafe.
pub fn logWarnings(config: *const Config, logger: *Logger) void {
    if (config.missing_file) {
        logger.warn(
            "event=config_missing path={s}; using built-in defaults without authentication, TLS, whitelist, or memory limit",
            .{DEFAULT_PATH},
        );
    }

    if (@import("builtin").os.tag == .windows or !config.auth.enabled) return;

    const path = config.auth.path orelse return;
    const stat = fs.cwd().statFile(path) catch return;
    const mode = stat.permissions.toMode() & 0o777;
    if (mode & 0o077 != 0) {
        logger.warn(
            "event=auth_file_exposed path={s} mode={o}; other local users can access it, use mode 600",
            .{ path, mode },
        );
    }
}

fn whitelistNode(zoir: *const std.zig.Zoir) ?std.zig.Zoir.Node.Index {
    const root = @as(std.zig.Zoir.Node.Index, .root).get(zoir);
    if (root != .struct_literal) return null;

    const start = @backingInt(root.struct_literal.vals.start);
    for (root.struct_literal.names, 0..) |name, offset| {
        if (std.mem.eql(u8, name.get(zoir), "whitelist")) {
            return @fromBackingInt(start + @as(u32, @intCast(offset)));
        }
    }

    return null;
}

fn duplicateOptionalPath(allocator: std.mem.Allocator, path: ?[]const u8) !?[]const u8 {
    const value = path orelse return null;
    if (value.len == 0 or std.mem.indexOfScalar(u8, value, 0) != null) {
        return error.InvalidPath;
    }

    return try allocator.dupe(u8, value);
}

fn validate(config: Config) !void {
    if (config.workers == 0) return error.InvalidWorkerCount;
    if (config.max_clients == 0) return error.InvalidClientLimit;

    if (config.client_buffer == 0 or config.client_buffer > MAX_CLIENT_BUFFER) {
        return error.InvalidClientBuffer;
    }

    if (config.network.accept_backlog == 0) return error.InvalidAcceptBacklog;

    if (config.log.buffer_size == 0 or
        config.log.batch_size == 0 or
        config.log.max_buffer_size == 0)
    {
        return error.InvalidLogBufferSettings;
    }

    if (config.maintenance.expired_key_purge_interval_ms == 0) {
        return error.InvalidMaintenanceSettings;
    }

    if (config.aof.buffer_size == 0 or
        config.aof.buffer_max_size == 0 or
        config.aof.rewrite_buffer_size == 0 or
        config.aof.auto_flush_threshold == 0)
    {
        return error.InvalidAOFBufferSettings;
    }

    if (config.memory.shard_count == 0) return error.InvalidShardCount;

    if (config.memory.allocator_pool_size != 0 and
        (config.memory.allocator_pool_size < 64 or
            !std.math.isPowerOfTwo(config.memory.allocator_pool_size)))
    {
        return error.InvalidAllocatorPoolSize;
    }

    if (config.memory.pool_growth_chunk != 0 and
        (config.memory.pool_growth_chunk < 64 or
            !std.math.isPowerOfTwo(config.memory.pool_growth_chunk)))
    {
        return error.InvalidPoolGrowthChunk;
    }

    if (!std.math.isFinite(config.memory.pool_shrink_threshold) or
        config.memory.pool_shrink_threshold < 0 or
        config.memory.pool_shrink_threshold > 1 or
        !std.math.isFinite(config.memory.pool_shrink_factor) or
        config.memory.pool_shrink_factor < 0 or
        config.memory.pool_shrink_factor > 1)
    {
        return error.InvalidPoolShrinkSettings;
    }

    if (config.memory.pool_shrink_threshold > 0 and
        (config.memory.pool_shrink_factor == 0 or config.memory.pool_shrink_interval == 0))
    {
        return error.InvalidPoolShrinkSettings;
    }

    if (config.memory.huge_pages) {
        const huge_page_size = 2 * 1024 * 1024;
        if (config.memory.allocator_pool_size == 0 or
            config.memory.allocator_pool_size % huge_page_size != 0 or
            (config.memory.pool_growth_chunk != 0 and
                config.memory.pool_growth_chunk % huge_page_size != 0))
        {
            return error.InvalidHugePageConfiguration;
        }
    }

    try config.tls.validate();
}
