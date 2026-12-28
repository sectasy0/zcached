//! Supervises worker threads and serves framed client requests over TCP.
const std = @import("std");
const runtime_io = @import("runtime_io");
const build_options = @import("build_options");
const access = @import("../middleware/access.zig");
const Connection = @import("connection.zig");
const StreamServer = @import("stream_server.zig");
const Context = @import("../context.zig");
const Processor = @import("../processing/requests.zig").Processor;

/// Current server type, used by lifecycle and worker methods.
const Server = @This();

/// Listening transport, including its listener and optional TLS context.
transport: StreamServer,
/// Shared application configuration, resources, and shutdown state.
context: Context,
/// Allocator used for workers, connections, and request processors.
allocator: std.mem.Allocator,
/// Global client admission budget owned by the main acceptor.
admission: std.Io.Semaphore,
failed: std.atomic.Value(bool) = .init(false),

const WorkerInbound = struct {
    allocator: std.mem.Allocator,
    capacity: usize,
    storage: []StreamServer.Connection,
    head: std.atomic.Value(usize) = .init(0),
    tail: std.atomic.Value(usize) = .init(0),
    available: std.Io.Semaphore = .{},

    fn init(allocator: std.mem.Allocator, capacity: usize) !WorkerInbound {
        return .{
            .allocator = allocator,
            .capacity = capacity,
            .storage = try allocator.alloc(StreamServer.Connection, capacity),
        };
    }

    fn deinit(self: *WorkerInbound) void {
        self.allocator.free(self.storage);
    }

    fn tryPush(self: *WorkerInbound, connection: StreamServer.Connection, io: std.Io) bool {
        const head = self.head.load(.acquire);
        const tail = self.tail.load(.acquire);
        const next = if (head + 1 == self.capacity) 0 else head + 1;
        if (next == tail) return false;
        self.storage[head] = connection;
        self.head.store(next, .release);
        self.available.post(io);
        return true;
    }

    fn pop(self: *WorkerInbound) ?StreamServer.Connection {
        const tail = self.tail.load(.acquire);
        const head = self.head.load(.acquire);
        if (tail == head) return null;
        const result = self.storage[tail];
        self.tail.store(if (tail + 1 == self.capacity) 0 else tail + 1, .release);
        return result;
    }
};

/// Validates worker limits and initializes the TCP/TLS transport.
pub fn init(allocator: std.mem.Allocator, io: std.Io, context: Context) !Server {
    if (context.config.workers == 0 or context.config.max_clients == 0) return error.InvalidWorkerConfig;

    if (context.config.tls.enabled and build_options.tls_enabled) {
        context.resources.logger.info("# zcached is running with TLS enabled", .{});
    }

    return .{
        .transport = try StreamServer.init(io, .{
            .reuse_address = true,
            .kernel_backlog = context.config.network.accept_backlog,
            .tls = context.config.tls,
        }),
        .context = context,
        .allocator = allocator,
        .admission = .{ .permits = context.config.max_clients },
    };
}

/// Starts the listener and worker runtimes, then joins started workers on shutdown.
pub fn run(self: *Server, io: std.Io) !void {
    self.context.resources.logger.info("# starting zcached server on tcp://{any} | workers={}", .{
        self.context.config.address,
        self.context.config.workers,
    });
    self.transport.listen(self.context.config.getAddress()) catch |err| {
        self.context.resources.logger.err(
            "# startup failed: listener on tcp://{any}: {any}",
            .{ self.context.config.address, err },
        );
        return err;
    };

    const workers = self.allocator.alloc(runtime_io.Worker, self.context.config.workers) catch |err| {
        self.context.resources.logger.err("# failed to allocate server workers: {any}", .{err});
        return error.OutOfMemory;
    };
    defer self.allocator.free(workers);
    const queues = self.allocator.alloc(WorkerInbound, workers.len) catch |err| {
        self.context.resources.logger.err("# failed to allocate worker inboxes: {any}", .{err});
        return error.OutOfMemory;
    };
    defer self.allocator.free(queues);
    var initialized: usize = 0;
    defer for (queues[0..initialized]) |*queue| queue.deinit();
    const queue_capacity = std.math.divCeil(usize, self.context.config.max_clients, workers.len) catch unreachable;
    for (queues) |*queue| {
        const capacity = std.math.add(usize, queue_capacity, 1) catch {
            self.context.resources.logger.err("# worker inbox capacity overflow", .{});
            return error.CapacityOverflow;
        };
        queue.* = WorkerInbound.init(self.allocator, capacity) catch |err| {
            self.context.resources.logger.err("# failed to initialize worker inbox: {any}", .{err});
            return err;
        };
        initialized += 1;
    }
    var started: usize = 0;
    defer {
        self.context.running.store(false, .seq_cst);
        for (workers[0..started]) |*worker| worker.join();
    }

    for (workers, 0..) |*worker, worker_index| {
        worker.* = .{};
        worker.start(
            io,
            self.allocator,
            self.context.config.io.fiber_stack_pool_capacity,
            self.context.config.io.fiber_stack_size,
            runWorker,
            .{ self, &queues[worker_index] },
        ) catch |err| {
            self.context.resources.logger.err(
                "# startup failed: worker {}/{} runtime: {any}",
                .{ started + 1, self.context.config.workers, err },
            );
            return err;
        };
        started += 1;
    }
    self.context.resources.logger.info(
        "# zcached is ready on tcp://{any} | workers={} | tls={}",
        .{
            self.context.config.address,
            started,
            self.context.config.tls.enabled,
        },
    );

    self.acceptAndDispatch(io, queues);
    for (queues) |*queue| queue.available.post(io);
    for (workers[0..started]) |*worker| worker.join();
    started = 0;
    for (queues) |*queue| {
        while (queue.pop()) |connection| {
            var stream = connection.stream;
            stream.close();
            self.admission.post(io);
        }
    }

    self.context.resources.logger.info("# zcached shutting down; stopping network workers", .{});
    if (self.failed.load(.acquire)) return error.WorkerFailed;
}

/// Runs the per-worker accept task and supervises it until shutdown.
fn runWorker(io: std.Io, self: *Server, inbound: *WorkerInbound) void {
    var listener: std.Io.Group = .init;
    defer listener.cancel(io);
    listener.concurrent(io, consumeConnections, .{ self, io, inbound }) catch |err| {
        self.context.resources.logger.err("# failed to start worker consumer: {any}", .{err});
        self.context.running.store(false, .seq_cst);
        self.failed.store(true, .release);
        return;
    };
    while (self.context.running.load(.seq_cst)) {
        io.sleep(.fromMilliseconds(100), .awake) catch |err| {
            self.context.resources.logger.err("# worker supervisor sleep failed: {any}", .{err});
            self.context.running.store(false, .seq_cst);
            self.failed.store(true, .release);
            return;
        };
    }
}

fn acceptAndDispatch(self: *Server, io: std.Io, queues: []WorkerInbound) void {
    defer self.context.running.store(false, .seq_cst);
    const Result = union(enum) {
        accepted: std.Io.net.Server.AcceptError!StreamServer.Connection,
        tick: std.Io.Cancelable!void,
    };
    var next_worker: usize = 0;
    while (self.context.running.load(.seq_cst)) {
        self.admission.wait(io) catch |err| {
            if (err == error.Canceled) return;
            self.context.resources.logger.err("# admission wait failed: {any}", .{err});
            self.context.running.store(false, .seq_cst);
            self.failed.store(true, .release);
            return;
        };
        var results: [2]Result = undefined;
        var select = std.Io.Select(Result).init(io, &results);
        defer select.cancelDiscard();
        select.concurrent(.accepted, StreamServer.accept, .{ &self.transport, io }) catch |err| {
            self.admission.post(io);
            self.context.resources.logger.err("# failed to schedule accept: {any}", .{err});
            self.context.running.store(false, .seq_cst);
            self.failed.store(true, .release);
            return;
        };
        select.concurrent(.tick, std.Io.sleep, .{ io, .fromMilliseconds(100), .awake }) catch |err| {
            self.admission.post(io);
            self.context.resources.logger.err("# failed to schedule accept timeout: {any}", .{err});
            self.context.running.store(false, .seq_cst);
            self.failed.store(true, .release);
            return;
        };
        const event = select.await() catch |err| {
            self.admission.post(io);
            self.context.resources.logger.err("# acceptor wait failed: {any}", .{err});
            self.context.running.store(false, .seq_cst);
            self.failed.store(true, .release);
            return;
        };
        const connection = switch (event) {
            .accepted => |result| result catch |err| {
                self.admission.post(io);
                if (err == error.Canceled) return;
                if (err == error.ConnectionAborted) continue;
                self.context.resources.logger.err("# accept failed: {any}", .{err});
                self.context.running.store(false, .seq_cst);
                self.failed.store(true, .release);
                return;
            },
            .tick => |result| {
                self.admission.post(io);
                result catch |err| {
                    if (err == error.Canceled) return;
                };
                continue;
            },
        };
        var dispatched = false;
        for (0..queues.len) |_| {
            if (queues[next_worker].tryPush(connection, io)) {
                dispatched = true;
                next_worker = (next_worker + 1) % queues.len;
                break;
            }
            next_worker = (next_worker + 1) % queues.len;
        }
        if (!dispatched) {
            var stream = connection.stream;
            stream.close();
            self.admission.post(io);
            self.context.resources.logger.warn("# accepted connection dropped: all worker inboxes are full", .{});
        }
    }
}

fn consumeConnections(self: *Server, io: std.Io, inbound: *WorkerInbound) std.Io.Cancelable!void {
    var connections: std.Io.Group = .init;
    defer connections.cancel(io);
    while (self.context.running.load(.seq_cst)) {
        try inbound.available.wait(io);
        if (!self.context.running.load(.seq_cst)) break;
        const connection = inbound.pop() orelse continue;
        var accepted = connection;
        accepted.stream.io = io;
        connections.concurrent(io, serve, .{ self, io, accepted }) catch |err| {
            var stream = accepted.stream;
            stream.close();
            self.admission.post(io);
            if (err == error.Canceled) return error.Canceled;
            self.context.resources.logger.err("# failed to start connection task: {any}", .{err});
        };
    }
}

/// Applies access and TLS checks, then processes framed requests until the client closes.
fn serve(self: *Server, io: std.Io, incoming: StreamServer.Connection) std.Io.Cancelable!void {
    const deadline = @import("socket.zig").deadline;
    const network = self.context.config.network;
    defer self.admission.post(io);
    var accepted = incoming;
    defer accepted.stream.close();

    access.verify(self.context.config, self.context.resources.logger, accepted.address) catch return;

    self.transport.upgrade(&accepted.stream, deadline(io, network.idle_timeout_ms)) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        self.context.resources.logger.err("# TLS handshake failed: {any}", .{err});
        return;
    };

    var connection = Connection.init(self.allocator, accepted) catch |err| {
        self.context.resources.logger.err("# failed to initialize connection: {any}", .{err});
        return;
    };
    defer connection.deinit();
    var processor = Processor.init(self.allocator, self.context) catch |err| {
        self.context.resources.logger.err("# failed to initialize request processor: {any}", .{err});
        return;
    };
    defer processor.deinit();
    self.context.resources.metrics.connectionOpened();
    defer self.context.resources.metrics.connectionClosed();

    self.context.resources.logger.info("# new connection from: {any}", .{accepted.address});
    defer self.context.resources.logger.info("# connection with client closed: {any}", .{accepted.address});

    var request_deadline: std.Io.Timeout = .none;
    var auth_deadline = if (self.context.config.auth.enabled)
        deadline(io, self.context.config.auth.timeout_ms)
    else
        .none;
    while (self.context.running.load(.seq_cst)) {
        const idle_deadline = deadline(io, network.idle_timeout_ms);
        var read_deadline = if (request_deadline == .none) idle_deadline else if (idle_deadline == .none or
            request_deadline.deadline.raw.nanoseconds <= idle_deadline.deadline.raw.nanoseconds) request_deadline else idle_deadline;
        if (!connection.auth.isAuthenticated() and auth_deadline != .none and
            (read_deadline == .none or auth_deadline.deadline.raw.nanoseconds < read_deadline.deadline.raw.nanoseconds))
            read_deadline = auth_deadline;
        const max_size = self.context.config.max_request_size;
        connection.readPendingTimed(if (max_size == 0) std.math.maxInt(usize) else max_size, read_deadline) catch |err| {
            self.context.resources.metrics.requestBytes(connection.last_read_bytes);
            switch (err) {
                error.IncompleteMessage => {
                    if (request_deadline == .none) request_deadline = deadline(io, network.request_timeout_ms);
                    continue;
                },
                error.Canceled => return error.Canceled,
                error.Timeout => {
                    self.context.resources.metrics.readTimeout();
                    if (self.context.config.auth.enabled and !connection.auth.isAuthenticated()) {
                        self.context.resources.metrics.authTimeout();
                        processor.sendConnectionError(&connection, error.AuthTimeout);
                        connection.writePendingTimed(deadline(io, network.write_timeout_ms)) catch |write_err|
                            self.context.resources.logger.debug("# failed to send auth timeout: {any}", .{write_err});
                    }
                    return;
                },
                error.ConnectionClosed, error.ConnectionResetByPeer, error.SocketUnconnected => return,
                error.MessageTooLarge => {
                    self.context.resources.metrics.requestLimitRejected();
                    self.context.resources.logger.warn("# request rejected: input size limit exceeded", .{});
                    return;
                },
                else => {
                    self.context.resources.logger.err("# failed to read request: {any}", .{err});
                    return;
                },
            }
        };
        self.context.resources.metrics.requestBytes(connection.last_read_bytes);
        // A completed frame starts a new deadline only if this read also began the next frame.
        const ends_in_frame = connection.accumulator.items[connection.accumulator.items.len - 1] == @import("consts.zig").EXT_CHAR;
        request_deadline = if (ends_in_frame) .none else deadline(io, network.request_timeout_ms);
        while (true) {
            processor.deframe(&connection);
            if (connection.auth.isAuthenticated()) auth_deadline = .none;
            if (connection.tx_accumulator.items.len == 0) break;
            const batch_bytes = connection.tx_accumulator.items.len;
            connection.writePendingTimed(deadline(io, network.write_timeout_ms)) catch |err| {
                if (err == error.Canceled) return error.Canceled;
                self.context.resources.metrics.writeFailed();
                self.context.resources.logger.err("# failed to write response: {any}", .{err});
                return;
            };
            self.context.resources.metrics.responseBatch(batch_bytes);
            if (!connection.hasPendingFrame()) break;
        }
    }
}

/// Closes the listener and releases any transport-owned TLS context.
pub fn deinit(self: *Server) void {
    self.transport.deinit();
}
