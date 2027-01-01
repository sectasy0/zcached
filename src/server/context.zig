//! Bundles server resources and the shared runtime state passed to request handlers.

const std = @import("std");
const Config = @import("config.zig");
const Logger = @import("logger.zig");
const Agent = @import("background/agent.zig");
const Memory = @import("storage/memory.zig");
const Metrics = @import("metrics.zig");
const Auth = @import("auth.zig");

/// Type-erased adapter for recording commands in the append-only persistence log.
pub const AOFWriter = struct {
    /// Opaque state expected by `append_bytes`; its owner must outlive this adapter.
    ptr: *anyopaque,

    /// Records one command. Without `commit`, it must also make the record durable.
    append_bytes: *const fn (ptr: *anyopaque, bytes: []const u8) anyerror!void,

    /// Waits until recorded commands are as durable as the configuration requires.
    commit: ?*const fn (ptr: *anyopaque) anyerror!void = null,

    pub fn appendBytes(self: AOFWriter, bytes: []const u8) anyerror!void {
        try self.append_bytes(self.ptr, bytes);
    }
};

/// Non-owning references to the core services used while processing a request.
pub const Resources = struct {
    /// In-memory key-value storage.
    memory: *Memory,

    /// Optional adapter for persisting commands to an append-only file.
    aof: ?AOFWriter = null,

    /// Server logger.
    logger: *Logger,

    /// Background task scheduler.
    agent: *Agent,

    /// Runs snapshots, which may take long enough to delay AOF flushes on `agent`.
    /// Null shares `agent`.
    snapshot_agent: ?*Agent = null,

    /// Process-wide runtime counters.
    metrics: *Metrics,
    auth: *Auth,
};

/// Services and configuration shared with request-processing code.
resources: Resources,

/// Configuration remains owned by the server and must outlive this context.
config: *Config,

/// Atomic server lifecycle flag shared with workers.
running: *std.atomic.Value(bool),
