//! Supervises worker threads and serves framed client requests over TCP.

const std = @import("std");
const runtime_io = @import("runtime_io");
const build_options = @import("build_options");
const access = @import("../middleware/access.zig");
const Connection = @import("connection.zig");
const StreamServer = @import("stream_server.zig");
const Context = @import("../context.zig");
const Processor = @import("../processing/requests.zig").Processor;
const Clients = @import("clients.zig");
const LogLimiter = @import("log_limiter.zig");
const consts = @import("consts.zig");
const descriptors = @import("descriptors.zig");
const socket = @import("socket.zig");
const deadline = socket.deadline;
const earlier = socket.earlier;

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
clients: Clients = .{},
accept_log: LogLimiter = .{ .burst = 1, .interval_seconds = 10 },
handshake_log: LogLimiter = .{},
rejection_log: LogLimiter = .{ .burst = 1, .interval_seconds = 10 },

/// Called once the listener and every worker are running.
on_ready: ?*const fn () void = null,

/// Called when shutdown begins, before waiting for commands that still run.
on_stopping: ?struct { context: *anyopaque, call: *const fn (*anyopaque) void } = null,

/// Pause after a failed accept; it doubles with every failure up to the maximum.
const min_backoff_ms = 10;
const max_backoff_ms = 1000;

/// Time allowed for a server that has just been killed to give up the port. Linux
/// releases its sockets asynchronously, some time after the process is gone.
const port_release_ms = 2000;
const port_retry_ms = 10;

/// Time allowed for the last reply before a connection is closed.
const final_reply_ms = 1000;

/// Time allowed for a client to leave before a new one is rejected. Clients that replace
/// their connection would otherwise fail while the server still closes the old one.
const admission_wait_ms = 100;

/// Time allowed for the reply to a rejected client. It fits into an empty send buffer.
const rejection_ms = 10;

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

        self.tail.store(
            if (tail + 1 == self.capacity) 0 else tail + 1,
            .release,
        );

        return result;
    }
};

/// Validates worker limits and initializes the TCP/TLS transport.
pub fn init(allocator: std.mem.Allocator, io: std.Io, context: Context) !Server {
    if (context.config.workers == 0 or context.config.max_clients == 0) {
        return error.InvalidWorkerConfig;
    }

    if (context.config.tls.enabled and build_options.tls_enabled) {
        context.resources.logger.info(
            "# zcached is running with TLS enabled",
            .{},
        );
    }

    descriptors.reserve(
        context.resources.logger,
        context.config.max_clients,
        context.config.workers,
    );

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
    self.context.resources.logger.info(
        "# starting zcached server on tcp://{f} | workers={}",
        .{
            self.context.config.address,
            self.context.config.workers,
        },
    );

    self.listen(io) catch |err| {
        // Shutdown was requested before the port became free.
        if (err == error.Canceled) return;

        self.context.resources.logger.err(
            "# startup failed: listener on tcp://{f}: {any}",
            .{ self.context.config.address, err },
        );

        return err;
    };

    const workers = self.allocator.alloc(
        runtime_io.Worker,
        self.context.config.workers,
    ) catch |err| {
        self.context.resources.logger.err(
            "# failed to allocate server workers: {any}",
            .{err},
        );

        return error.OutOfMemory;
    };
    defer self.allocator.free(workers);

    const queues = self.allocator.alloc(WorkerInbound, workers.len) catch |err| {
        self.context.resources.logger.err(
            "# failed to allocate worker inboxes: {any}",
            .{err},
        );

        return error.OutOfMemory;
    };
    defer self.allocator.free(queues);

    var initialized: usize = 0;
    defer for (queues[0..initialized]) |*queue| queue.deinit();

    const queue_capacity = std.math.divCeil(
        usize,
        self.context.config.max_clients,
        workers.len,
    ) catch unreachable;

    for (queues) |*queue| {
        const capacity = std.math.add(usize, queue_capacity, 1) catch {
            self.context.resources.logger.err(
                "# worker inbox capacity overflow",
                .{},
            );

            return error.CapacityOverflow;
        };

        queue.* = WorkerInbound.init(self.allocator, capacity) catch |err| {
            self.context.resources.logger.err(
                "# failed to initialize worker inbox: {any}",
                .{err},
            );

            return err;
        };

        initialized += 1;
    }

    var started: usize = 0;
    defer {
        self.context.running.store(false, .seq_cst);

        for (workers[0..started]) |*worker| {
            worker.join();
        }
    }

    for (workers, 0..) |*worker, worker_index| {
        worker.* = .{};

        worker.start(
            io,
            self.allocator,
            self.context.config.io.fiber_stack_pool_capacity,
            self.context.config.io.fiber_stack_size,
            @as(u64, self.context.config.io.busy_poll_us) * std.time.ns_per_us,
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
        "# zcached is ready on tcp://{f} | workers={} | tls={}",
        .{
            self.context.config.address,
            started,
            self.context.config.tls.enabled,
        },
    );

    if (self.on_ready) |onReady| {
        onReady();
    }

    self.acceptAndDispatch(io, queues);

    if (self.on_stopping) |hook| {
        hook.call(hook.context);
    }

    for (queues) |*queue| {
        queue.available.post(io);
    }

    for (workers[0..started]) |*worker| {
        worker.join();
    }

    started = 0;

    for (queues) |*queue| {
        while (queue.pop()) |connection| {
            var stream = connection.stream;
            stream.close();
            self.admission.post(io);
        }
    }

    self.context.resources.logger.info(
        "# zcached shutting down; stopping network workers",
        .{},
    );

    if (self.failed.load(.acquire)) return error.WorkerFailed;
}

/// Binds the configured address, waiting briefly while another socket still holds it.
fn listen(self: *Server, io: std.Io) !void {
    const address = self.context.config.getAddress();
    const give_up = std.Io.Clock.awake.now(io).nanoseconds + port_release_ms * std.time.ns_per_ms;
    var waiting = false;
    while (true) {
        self.transport.listen(address) catch |err| {
            if (err != error.AddressInUse or std.Io.Clock.awake.now(io).nanoseconds >= give_up) {
                return err;
            }

            if (!waiting) {
                self.context.resources.logger.warn(
                    "# tcp://{f} is in use; waiting up to {d} ms for it",
                    .{ address, port_release_ms },
                );
            }

            waiting = true;

            try io.sleep(.fromMilliseconds(port_retry_ms), .awake);

            if (!self.context.running.load(.seq_cst)) {
                return error.Canceled;
            }

            continue;
        };

        return;
    }
}

/// Runs the per-worker accept task and supervises it until shutdown.
fn runWorker(io: std.Io, self: *Server, inbound: *WorkerInbound) void {
    var listener: std.Io.Group = .init;
    defer listener.cancel(io);

    listener.concurrent(
        io,
        consumeConnections,
        .{ self, io, inbound },
    ) catch |err| {
        self.context.resources.logger.err(
            "# failed to start worker consumer: {any}",
            .{err},
        );

        self.context.running.store(false, .seq_cst);
        self.failed.store(true, .release);

        return;
    };

    while (self.context.running.load(.seq_cst)) {
        io.sleep(.fromMilliseconds(100), .awake) catch |err| {
            self.context.resources.logger.err(
                "# worker supervisor sleep failed: {any}",
                .{err},
            );

            self.context.running.store(false, .seq_cst);
            self.failed.store(true, .release);

            return;
        };
    }
}

fn acceptAndDispatch(self: *Server, io: std.Io, queues: []WorkerInbound) void {
    defer self.context.running.store(false, .seq_cst);

    var next_worker: usize = 0;
    var backoff_ms: i64 = min_backoff_ms;
    var full = false;
    while (self.context.running.load(.seq_cst)) {
        const accepted = acceptNext(&self.transport, io) catch |err| switch (err) {
            error.Canceled => return,
            error.ConnectionAborted => continue,
            error.SocketNotListening => {
                self.context.resources.logger.err("# accept failed: {any}", .{err});
                self.failed.store(true, .release);

                return;
            },
            // Usually a shortage of descriptors or memory, which passes when clients leave.
            else => {
                if (self.accept_log.admit()) |suppressed| {
                    self.context.resources.logger.err(
                        "# accept failed, retrying: {s} (suppressed={d})",
                        .{ @errorName(err), suppressed },
                    );
                }

                io.sleep(.fromMilliseconds(backoff_ms), .awake) catch return;
                backoff_ms = @min(backoff_ms * 2, max_backoff_ms);

                continue;
            },
        };

        const connection = accepted orelse continue;
        backoff_ms = min_backoff_ms;

        // Once a wait was in vain, others are not worth it until a client has left.
        const wait_ms: i64 = if (full) 0 else admission_wait_ms;
        self.admission.waitTimeout(io, .{ .duration = .{
            .raw = .fromMilliseconds(wait_ms),
            .clock = .awake,
        } }) catch |err| {
            if (err == error.Canceled) {
                var stream = connection.stream;
                stream.close();

                return;
            }

            full = true;
            self.reject(io, connection);

            continue;
        };

        full = false;
        self.dispatch(
            io,
            queues,
            &next_worker,
            connection,
        );
    }
}

/// Gives a connection that has a permit to the next worker with room for it.
fn dispatch(
    self: *Server,
    io: std.Io,
    queues: []WorkerInbound,
    next_worker: *usize,
    connection: StreamServer.Connection,
) void {
    for (0..queues.len) |_| {
        const queue = &queues[next_worker.*];
        next_worker.* = (next_worker.* + 1) % queues.len;

        if (queue.tryPush(connection, io)) return;
    }

    var stream = connection.stream;
    stream.close();
    self.admission.post(io);

    self.context.resources.logger.warn(
        "# accepted connection dropped: all worker inboxes are full",
        .{},
    );
}

/// Closes a connection above the client limit. Tells the client why, unless it expects TLS.
fn reject(self: *Server, io: std.Io, connection: StreamServer.Connection) void {
    var stream = connection.stream;
    defer stream.close();

    self.context.resources.metrics.connectionRejected();
    if (self.rejection_log.admit()) |suppressed| {
        self.context.resources.logger.warn(
            "# client rejected: max_clients={d} reached (suppressed={d})",
            .{ self.context.config.max_clients, suppressed },
        );
    }

    if (self.context.config.tls.enabled) return;

    const reply = "-MAX_CLIENTS_REACHED\r\n" ++ [_]u8{consts.EXT_CHAR};
    _ = stream.writeTimed(reply, deadline(io, rejection_ms)) catch return;
}

/// Outcome of one of the tasks that `acceptNext` waits for.
pub const AcceptEvent = union(enum) {
    accepted: std.Io.net.Server.AcceptError!StreamServer.Connection,
    tick: std.Io.Cancelable!void,
};

/// Accepts one connection, or returns null after a short wait so that the caller can
/// notice shutdown.
fn acceptNext(transport: *StreamServer, io: std.Io) !?StreamServer.Connection {
    var buffer: [2]AcceptEvent = undefined;
    var select = std.Io.Select(AcceptEvent).init(io, &buffer);
    errdefer if (collectAccept(&select, null)) |accepted| {
        if (accepted) |connection| {
            var stream = connection.stream;
            stream.close();
        }
    } else |_| {};

    try select.concurrent(.accepted, StreamServer.accept, .{ transport, io });
    try select.concurrent(.tick, std.Io.sleep, .{ io, .fromMilliseconds(100), .awake });

    const first = try select.await();

    return collectAccept(&select, first);
}

/// Ends the remaining tasks and returns the accepted connection, even if it
/// arrived while the accept was being cancelled.
pub fn collectAccept(
    select: *std.Io.Select(AcceptEvent),
    first: ?AcceptEvent,
) std.Io.net.Server.AcceptError!?StreamServer.Connection {
    var outcome: std.Io.net.Server.AcceptError!?StreamServer.Connection = null;
    var next = first orelse select.cancel();
    while (next) |event| : (next = select.cancel()) {
        switch (event) {
            .accepted => |result| if (result) |connection| {
                outcome = connection;
            } else |err| if (err != error.Canceled) {
                outcome = err;
            },
            .tick => {},
        }
    }

    return outcome;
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
/// With authentication on, one deadline covers everything up to a successful AUTH.
fn serve(self: *Server, io: std.Io, incoming: StreamServer.Connection) std.Io.Cancelable!void {
    const config = self.context.config;
    const network = config.network;
    const logger = self.context.resources.logger;
    const metrics = self.context.resources.metrics;
    defer self.admission.post(io);

    var accepted = incoming;
    defer accepted.stream.close();

    access.verify(config, logger, accepted.address) catch return;

    var auth_deadline: std.Io.Timeout = if (config.auth.enabled)
        deadline(io, config.auth.timeout_ms)
    else
        .none;

    self.transport.upgrade(
        &accepted.stream,
        earlier(
            earlier(
                deadline(io, network.idle_timeout_ms),
                deadline(io, network.request_timeout_ms),
            ),
            auth_deadline,
        ),
    ) catch |err| {
        if (err == error.Canceled) return error.Canceled;

        if (socket.expired(io, auth_deadline)) {
            metrics.authTimeout();
        }

        if (self.handshake_log.admit()) |suppressed| {
            logger.err(
                "# TLS handshake failed: address={f} error={s} suppressed={d}",
                .{ accepted.address, @errorName(err), suppressed },
            );
        }

        return;
    };

    var connection = Connection.init(
        self.allocator,
        accepted,
        config.client_buffer,
    ) catch |err| {
        logger.err("# failed to initialize connection: {any}", .{err});
        return;
    };
    defer connection.deinit();

    var processor = Processor.init(self.allocator, self.context) catch |err| {
        logger.err("# failed to initialize request processor: {any}", .{err});
        return;
    };
    defer processor.deinit();

    var client: Clients.Client = undefined;
    self.clients.add(&client, accepted.address);
    defer self.clients.remove(&client);

    processor.cmd_handler.client = &client;
    metrics.connectionOpened();
    defer metrics.connectionClosed();

    logger.debug("# new connection from: {f}", .{accepted.address});
    defer logger.debug("# connection with client closed: {f}", .{accepted.address});

    var request_deadline: std.Io.Timeout = .none;
    while (self.context.running.load(.seq_cst)) {
        const read_deadline = earlier(
            request_deadline,
            earlier(deadline(io, network.idle_timeout_ms), auth_deadline),
        );

        connection.readPendingQuiet(
            self.requestLimit(&connection),
            read_deadline,
        ) catch |err| switch (err) {
            // Other protocols may never send a frame terminator, so they are answered at once.
            error.IncompleteMessage => if (!connection.hasForeignInput()) {
                metrics.requestBytes(connection.last_read_bytes);

                if (request_deadline == .none) {
                    request_deadline = deadline(io, network.request_timeout_ms);
                }

                continue;
            },
            else => {
                metrics.requestBytes(connection.last_read_bytes);

                switch (err) {
                    error.Canceled => return error.Canceled,
                    error.Timeout => {
                        metrics.readTimeout();

                        if (config.auth.enabled and !connection.auth.isAuthenticated()) {
                            metrics.authTimeout();
                            processor.sendConnectionError(&connection, error.AuthTimeout);

                            // The deadline has passed; this only lets the reply leave the server.
                            connection.writePendingTimed(earlier(
                                deadline(io, network.write_timeout_ms),
                                deadline(io, final_reply_ms),
                            )) catch |write_err| {
                                logger.debug("# failed to send auth timeout: {any}", .{write_err});
                            };
                        }

                        return;
                    },
                    error.ConnectionClosed,
                    error.ConnectionResetByPeer,
                    error.SocketUnconnected,
                    => return,
                    error.MessageTooLarge => {
                        metrics.requestLimitRejected();
                        logger.warn("# request rejected: input size limit exceeded", .{});

                        return;
                    },
                    else => {
                        logger.err("# failed to read request: {any}", .{err});
                        return;
                    },
                }
            },
        };

        metrics.requestBytes(connection.last_read_bytes);

        // Bytes left after the complete frames belong to a request begun by this read.
        const next_request_deadline = deadline(io, network.request_timeout_ms);

        while (true) {
            processor.deframe(&connection);

            if (connection.auth.isAuthenticated()) {
                auth_deadline = .none;
            }

            if (connection.tx_accumulator.items.len == 0) break;

            const batch_bytes = connection.pendingOutput();
            const write_deadline = deadline(io, network.write_timeout_ms);
            connection.writePendingTimed(earlier(write_deadline, auth_deadline)) catch |err| {
                if (err == error.Canceled) return error.Canceled;

                if (err == error.Timeout and socket.expired(io, auth_deadline)) {
                    metrics.authTimeout();
                }

                metrics.writeFailed();
                logger.err("# failed to write response: {any}", .{err});

                return;
            };

            metrics.responseBatch(batch_bytes);
            if (connection.closing) return;
            if (!connection.hasPendingFrame()) break;
        }

        request_deadline = if (connection.hasUnread()) next_request_deadline else .none;
    }
}

/// Unread request bytes this connection may buffer; clients that still have to
/// authenticate get only what an AUTH command needs.
fn requestLimit(self: *const Server, connection: *const Connection) usize {
    const configured = self.context.config.max_request_size;
    const limit = if (configured == 0) std.math.maxInt(usize) else configured;
    if (!self.context.config.auth.enabled or connection.auth.isAuthenticated()) return limit;

    return @min(limit, consts.UNAUTHENTICATED_REQUEST_SIZE);
}

/// Closes the listener and releases any transport-owned TLS context.
pub fn deinit(self: *Server) void {
    self.transport.deinit();
}
