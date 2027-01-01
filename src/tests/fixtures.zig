const std = @import("std");
const fs = @import("fs");
const runtime_io = @import("runtime_io");

const Logger = @import("../server/logger.zig");
const Config = @import("../server/config.zig");
const utils = @import("../server/utils.zig");

const server = @import("../server/network/stream_server.zig");
const Stream = @import("../server/network/stream.zig").Stream;

const Connection = @import("../server/network/connection.zig");

const Context = @import("../server/context.zig");
const Agent = @import("../server/background/agent.zig");

const snapshot = @import("../server/storage/snapshot.zig");
const Memory = @import("../server/storage/memory.zig");
const Metrics = @import("../server/metrics.zig");
const Auth = @import("../server/auth.zig");
const ZType = @import("../protocol/types.zig").ZType;

/// Returns a stored value without copying it. It is valid until the key changes, so
/// nothing else may use the storage meanwhile.
pub fn storedValue(fabric: *Memory.Fabric, key: []const u8) !ZType {
    var result: ZType = undefined;
    try fabric.withValue(key, &result, keepValue);

    return result;
}

fn keepValue(result: *ZType, value: ZType) !void {
    result.* = value;
}

pub var running: std.atomic.Value(bool) = .init(true);

pub const DiskFull = struct {
    threadlocal var active: ?*DiskFull = null;

    base: std.Io = undefined,
    vtable: std.Io.VTable = undefined,
    previous: ?std.Io = null,
    remaining: usize,
    fail_sync: bool = false,
    fail_rename: bool = false,
    ignored_file: ?std.Io.File.Handle = null,

    pub fn start(self: *DiskFull) void {
        std.debug.assert(active == null);
        self.previous = runtime_io.thread_runtime;
        self.base = runtime_io.get();
        self.vtable = self.base.vtable.*;
        self.vtable.operate = operate;
        self.vtable.fileSync = sync;

        if (self.fail_rename) {
            self.vtable.dirRename = rename;
        }

        active = self;
        runtime_io.thread_runtime = .{ .userdata = self.base.userdata, .vtable = &self.vtable };
    }

    pub fn stop(self: *DiskFull) void {
        runtime_io.thread_runtime = self.previous;
        active = null;
    }

    fn operate(
        userdata: ?*anyopaque,
        operation: std.Io.Operation,
    ) std.Io.Cancelable!std.Io.Operation.Result {
        const self = active.?;
        if (operation != .file_write_streaming) {
            return self.base.vtable.operate(userdata, operation);
        }

        const write = operation.file_write_streaming;
        if (self.ignored_file != null and write.file.handle == self.ignored_file.?) {
            return self.base.vtable.operate(userdata, operation);
        }

        std.debug.assert(write.header.len == 0 and write.data.len == 1 and write.splat == 1);
        if (self.remaining == 0) return .{ .file_write_streaming = error.NoSpaceLeft };

        const data = write.data[0][0..@min(self.remaining, write.data[0].len)];
        const result = try self.base.vtable.operate(userdata, .{ .file_write_streaming = .{
            .file = write.file,
            .data = &.{data},
        } });

        if (result.file_write_streaming) |written| {
            self.remaining -= written;
        } else |_| {}

        return result;
    }

    fn sync(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
        const self = active.?;
        if (self.ignored_file != null and file.handle == self.ignored_file.?) {
            return self.base.vtable.fileSync(userdata, file);
        }

        if (self.fail_sync) return error.NoSpaceLeft;

        return self.base.vtable.fileSync(userdata, file);
    }

    fn rename(
        _: ?*anyopaque,
        _: std.Io.Dir,
        _: []const u8,
        _: std.Io.Dir,
        _: []const u8,
    ) std.Io.Dir.RenameError!void {
        return error.AccessDenied;
    }
};

pub const ContextFixture = struct {
    allocator: std.mem.Allocator,
    logger: Logger,
    config: Config,
    snapshot: ?snapshot.Handler,
    memory: ?Memory,
    metrics: Metrics,
    auth: Auth,

    agent: Agent,

    pub fn init() !ContextFixture {
        running.store(true, .seq_cst);

        const allocator: std.mem.Allocator = std.testing.allocator;
        var config = try Config.load(allocator, null, null);
        config.tls.enabled = false;

        return ContextFixture{
            .allocator = allocator,
            .logger = try Logger.init(allocator, null, false),
            .config = config,
            .snapshot = null,
            .memory = null,
            .metrics = .{},
            .auth = try Auth.init(allocator, config.auth),
            .agent = try .init(allocator, &running),
        };
    }

    pub fn create_memory(self: *ContextFixture) !void {
        if (self.memory != null) {
            self.memory.?.deinit();
        }

        self.memory = null;

        if (self.snapshot == null) {
            try self.create_snapshot();
        }

        self.memory = try Memory.init(
            self.allocator,
            self.config,
            &self.snapshot.?,
        );
    }

    pub fn create_snapshot(self: *ContextFixture) !void {
        if (self.snapshot != null) {
            self.snapshot.?.deinit();
        }

        self.snapshot = try snapshot.Handler.init(
            self.allocator,
            self.config,
            &self.logger,
            null,
        );
    }

    pub fn context(self: *ContextFixture) Context {
        return .{
            .resources = .{
                .memory = &self.memory.?,
                .logger = &self.logger,
                .agent = &self.agent,
                .metrics = &self.metrics,
                .auth = &self.auth,
            },
            .config = &self.config,
            .running = &running,
        };
    }

    pub fn deinit(self: *ContextFixture) void {
        self.config.deinit();

        if (self.snapshot != null) {
            self.snapshot.?.deinit();
        }

        if (self.memory != null) {
            self.memory.?.deinit();
        }

        self.auth.deinit();
        self.logger.deinit();
    }
};

pub const ConfigFile = struct {
    address: []const u8 = "127.0.0.1",
    port: []const u8 = "7556",
    max_clients: []const u8 = "512",
    max_memory: []const u8 = "0",
    max_request_size: []const u8 = "10485760",
    workers: []const u8 = "4",
    client_buffer: []const u8 = "4096",
    whitelist: std.array_list.Managed([]const u8),

    path: []const u8 = undefined,

    pub fn init(path: []const u8) !ConfigFile {
        var config_file = ConfigFile{
            .whitelist = try std.array_list.Managed([]const u8).initCapacity(
                std.testing.allocator,
                4,
            ),
            .path = path,
        };

        try config_file.whitelist.append("127.0.0.1");
        try config_file.whitelist.append("127.0.0.2");
        try config_file.whitelist.append("127.0.0.3");
        try config_file.whitelist.append("127.0.0.4");

        return config_file;
    }

    pub fn deinit(self: *ConfigFile) void {
        fs.cwd().deleteFile(self.path) catch {};
        self.whitelist.deinit();
    }

    pub fn create(self: *ConfigFile, allocator: std.mem.Allocator, override: ?[]const u8) !void {
        if (override) |content| return try self.write(content);

        const content: []const u8 =
            \\ .{{
            \\     .address = "{s}",
            \\     .port = {s},
            \\     .max_clients = {s},
            \\     .max_memory = {s},
            \\     .max_request_size = {s},
            \\     .workers = {s},
            \\     .client_buffer = {s},
            \\     .whitelist = .{{
            \\         "{s}",
            \\         "{s}",
            \\         "{s}",
            \\         "{s}",
            \\      }},
            \\ }}
        ;

        const result = try std.fmt.allocPrint(allocator, content, .{
            self.address,
            self.port,
            self.max_clients,
            self.max_memory,
            self.max_request_size,
            self.workers,
            self.client_buffer,
            self.whitelist.items[0],
            self.whitelist.items[1],
            self.whitelist.items[2],
            self.whitelist.items[3],
        });
        defer allocator.free(result);

        try self.write(result);
    }

    fn write(self: *ConfigFile, content: []const u8) !void {
        utils.createPath(self.path);

        const file = try fs.cwd().createFile(self.path, .{});
        defer file.close();

        try file.writeAll(content);
    }
};

pub const ConnectionFixture = struct {
    allocator: std.mem.Allocator,

    connection: Connection,

    pub fn init(allocator: std.mem.Allocator) !ConnectionFixture {
        const incoming = server.Connection{
            .stream = Stream{ .io = std.testing.io, .socket = .{ .socket = .{
                .handle = if (@import("builtin").os.tag == .windows) @ptrFromInt(1) else 1,
                .address = .{ .ip4 = .loopback(1234) },
            } } },
            .address = @import("../server/network/address.zig").Address.initIp4(
                .{ 192, 168, 0, 1 },
                1234,
            ),
        };

        return .{
            .allocator = allocator,
            .connection = try .init(allocator, incoming, 4096),
        };
    }
};
