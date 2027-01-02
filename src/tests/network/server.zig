const std = @import("std");
const runtime_io = @import("runtime_io");
const Logger = @import("../../server/logger.zig");
const fs = @import("fs");
const Address = @import("../../server/network/address.zig").Address;
const Server = @import("../../server/network/server.zig");
const ContextFixture = @import("../fixtures.zig").ContextFixture;

const ping = "*1\r\n$4\r\nPING\r\n\x03";
const pong = "+PONG\r\n\x03";

test "Runtime worker passes native IO and joins after its futures finish" {
    const State = struct {
        failure: ?anyerror = null,
        completed: bool = false,

        fn run(io: std.Io, self: *@This()) void {
            var future = io.concurrent(
                std.Io.sleep,
                .{ io, .fromMilliseconds(1), .awake },
            ) catch |err| {
                self.failure = err;
                return;
            };

            future.await(io) catch |err| {
                self.failure = err;
                return;
            };

            self.completed = true;
        }
    };

    var state: State = .{};
    var worker: runtime_io.Worker = .{};
    try worker.start(
        std.testing.io,
        std.testing.allocator,
        2,
        4 * 1024 * 1024,
        0,
        State.run,
        .{&state},
    );

    worker.join();
    try std.testing.expect(state.failure == null);
    try std.testing.expect(state.completed);
}

fn expectResponse(io: std.Io, client: std.Io.net.Stream, expected: []const u8) !void {
    var reader = client.reader(io, &.{});
    var buffer: [64]u8 = undefined;
    try reader.interface.readSliceAll(buffer[0..expected.len]);
    try std.testing.expectEqualStrings(expected, buffer[0..expected.len]);
}

fn expectResponseTimeout(
    io: std.Io,
    client: std.Io.net.Stream,
    expected: []const u8,
    milliseconds: i64,
) !void {
    const Result = union(enum) {
        response: anyerror!void,
        timeout: std.Io.Cancelable!void,
    };

    var buffer: [2]Result = undefined;
    var select = std.Io.Select(Result).init(io, &buffer);
    defer select.cancelDiscard();

    try select.concurrent(.response, expectResponse, .{ io, client, expected });
    try select.concurrent(.timeout, std.Io.sleep, .{ io, .fromMilliseconds(milliseconds), .awake });

    switch (try select.await()) {
        .response => |result| try result,
        .timeout => |result| {
            try result;
            return error.ResponseTimedOut;
        },
    }
}

test "Server handles fragmented and pipelined requests alongside an idle client" {
    var backend: runtime_io.Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();

    const io = backend.io();
    var fixture = try ContextFixture.init();
    defer fixture.deinit();
    defer fixture.agent.deinit();

    try fixture.create_memory();
    fixture.config.max_clients = 2;
    fixture.config.network.max_pending_response_bytes = pong.len;
    fixture.config.address = Address.initIp4(.{ 127, 0, 0, 1 }, 0);

    var running: std.atomic.Value(bool) = .init(true);
    var context = fixture.context();
    context.running = &running;

    var server = try Server.init(fixture.allocator, io, context);
    defer server.deinit();

    var task = try io.concurrent(Server.run, .{ &server, io });
    try io.sleep(.fromMilliseconds(5), .awake);
    defer task.cancel(io) catch {};

    const idle = try server.transport.listen_address.ip.connect(io, .{ .mode = .stream });
    defer idle.close(io);

    const client = try server.transport.listen_address.ip.connect(io, .{ .mode = .stream });
    defer client.close(io);

    var writer = client.writer(io, &.{});
    try writer.interface.writeAll(ping[0..8]);
    try writer.interface.writeAll(ping[8..] ++ ping);
    try expectResponseTimeout(io, client, pong ++ pong, 3000);

    // Socket reads can finish before the server records the completed write.
    const deadline = std.Io.Clock.awake.now(io).nanoseconds + 3 * std.time.ns_per_s;
    while ((fixture.metrics.connections_accepted.load(.monotonic) < 2 or
        fixture.metrics.commands_total.load(.monotonic) < 2 or
        fixture.metrics.request_bytes_total.load(.monotonic) < ping.len * 2 or
        fixture.metrics.response_bytes_total.load(.monotonic) < pong.len * 2 or
        fixture.metrics.response_batches_total.load(.monotonic) < 2) and
        std.Io.Clock.awake.now(io).nanoseconds < deadline)
    {
        try io.sleep(.fromMilliseconds(1), .awake);
    }

    try std.testing.expectEqual(
        @as(usize, 2),
        fixture.metrics.connections_accepted.load(.monotonic),
    );

    try std.testing.expectEqual(@as(usize, 2), fixture.metrics.commands_total.load(.monotonic));

    try std.testing.expectEqual(
        @as(usize, ping.len * 2),
        fixture.metrics.request_bytes_total.load(.monotonic),
    );

    try std.testing.expectEqual(
        @as(usize, pong.len * 2),
        fixture.metrics.response_bytes_total.load(.monotonic),
    );

    try std.testing.expectEqual(
        @as(usize, 2),
        fixture.metrics.response_batches_total.load(.monotonic),
    );

    // Leave both reads blocked while canceling to verify shutdown releases sockets and buffers.
    task.cancel(io) catch {};
}

test "Server sends large values while they are replaced and clients disconnect" {
    var backend: runtime_io.Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();

    const io = backend.io();
    var fixture = try ContextFixture.init();
    defer fixture.deinit();
    defer fixture.agent.deinit();

    try fixture.create_memory();
    fixture.config.address = Address.initIp4(.{ 127, 0, 0, 1 }, 0);

    const memory = &fixture.memory.?;

    // Larger than the socket buffers, so that every reply takes several writes.
    const text = try std.testing.allocator.alloc(u8, 8 * 1024 * 1024 - 64);
    defer std.testing.allocator.free(text);

    @memset(text, 'a');
    try memory.put("key", .{ .str = text });

    const used = memory.fabric.memoryUsed();

    var running: std.atomic.Value(bool) = .init(true);
    var context = fixture.context();
    context.running = &running;

    var server = try Server.init(fixture.allocator, io, context);
    defer server.deinit();

    var task = try io.concurrent(Server.run, .{ &server, io });
    try io.sleep(.fromMilliseconds(5), .awake);
    defer task.cancel(io) catch {};

    const get = "*2\r\n$3\r\nGET\r\n$3\r\nkey\r\n\x03";
    const reader = try server.transport.listen_address.ip.connect(io, .{ .mode = .stream });
    defer reader.close(io);

    const leaver = try server.transport.listen_address.ip.connect(io, .{ .mode = .stream });
    var output = reader.writer(io, &.{});
    try output.interface.writeAll(get);

    var leaver_output = leaver.writer(io, &.{});
    try leaver_output.interface.writeAll(get ++ get);

    // Neither client reads yet, so the first reply to each waits for the socket, except
    // on Windows, where the system may take over a reply of any size at once.
    var header: [10]u8 = undefined;
    var buffer: [64 * 1024]u8 = undefined;
    var input = reader.reader(io, &.{});
    try input.interface.readSliceAll(&header);
    try std.testing.expectEqualStrings("$8388544\r\n", &header);
    try io.sleep(.fromMilliseconds(20), .awake);
    @memset(text, 'b');
    try memory.put("key", .{ .str = text });
    leaver.close(io);

    // Sent only now, because the server may have finished the first reply already and
    // would then answer this request with the old value.
    try output.interface.writeAll(get);

    for ("ab", 0..) |expected, index| {
        if (index != 0) {
            try input.interface.readSliceAll(&header);
        }

        var remaining = text.len;
        while (remaining != 0) {
            const chunk = buffer[0..@min(remaining, buffer.len)];
            try input.interface.readSliceAll(chunk);
            try std.testing.expect(std.mem.allEqual(u8, chunk, expected));
            remaining -= chunk.len;
        }

        try input.interface.readSliceAll(buffer[0..3]);
        try std.testing.expectEqualStrings("\r\n\x03", buffer[0..3]);
    }

    // The replaced value is freed after its last reply was sent or given up.
    const deadline = std.Io.Clock.awake.now(io).nanoseconds + 3 * std.time.ns_per_s;
    while (memory.fabric.memoryUsed() != used and
        std.Io.Clock.awake.now(io).nanoseconds < deadline)
    {
        try io.sleep(.fromMilliseconds(1), .awake);
    }

    try std.testing.expectEqual(used, memory.fabric.memoryUsed());
}

test "Server expires idle clients and enforces a deadline across request fragments" {
    const Check = struct {
        result: anyerror!void = undefined,

        fn run(io: std.Io, state: *@This()) void {
            state.result = check(io) catch |err| {
                if (@errorReturnTrace()) |trace| {
                    std.debug.dumpErrorReturnTrace(trace);
                }

                state.result = err;

                return;
            };
        }

        fn check(io: std.Io) !void {
            var fixture = try ContextFixture.init();
            defer fixture.deinit();
            defer fixture.agent.deinit();

            try fixture.create_memory();
            fixture.config.log_network_payloads = false;
            fixture.config.network.idle_timeout_ms = 250;
            fixture.config.network.request_timeout_ms = 90;
            fixture.config.address = Address.initIp4(.{ 127, 0, 0, 1 }, 0);

            var server = try Server.init(fixture.allocator, io, fixture.context());
            defer server.deinit();

            var task = try io.concurrent(Server.run, .{ &server, io });
            try io.sleep(.fromMilliseconds(5), .awake);
            defer task.cancel(io) catch {};

            const addr = server.transport.listen_address.ip;
            const idle = try addr.connect(io, .{ .mode = .stream });
            defer idle.close(io);

            const slow = try addr.connect(io, .{ .mode = .stream });
            defer slow.close(io);

            var writer = slow.writer(io, &.{});
            try writer.interface.writeAll(ping);
            try expectResponseTimeout(io, slow, pong, 2000);
            try writer.interface.writeAll(ping[0..1]);
            try io.sleep(.fromMilliseconds(55), .awake);
            try writer.interface.writeAll(ping[1..2]);

            // This read expires after the original request deadline, but before
            // a new 90 ms timer started on the second fragment would expire.
            try expectClosed(io, slow, 70);
            try expectClosed(io, idle, 2000);
        }
    };

    var check: Check = .{};
    var worker: runtime_io.Worker = .{};
    try worker.start(
        std.testing.io,
        std.testing.allocator,
        2,
        4 * 1024 * 1024,
        0,
        Check.run,
        .{&check},
    );

    worker.join();
    try check.result;
}

test "Server closes a connection that does not authenticate before its deadline" {
    var backend: runtime_io.Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();

    const io = backend.io();
    var fixture = try ContextFixture.init();
    defer fixture.deinit();
    defer fixture.agent.deinit();

    try fixture.create_memory();
    fixture.config.auth.enabled = true;
    fixture.config.auth.timeout_ms = 200;
    fixture.config.network.idle_timeout_ms = 0;
    fixture.config.address = Address.initIp4(.{ 127, 0, 0, 1 }, 0);

    var server = try Server.init(fixture.allocator, io, fixture.context());
    defer server.deinit();

    var task = try io.concurrent(Server.run, .{ &server, io });
    try io.sleep(.fromMilliseconds(5), .awake);
    defer task.cancel(io) catch {};

    const client = try server.transport.listen_address.ip.connect(io, .{ .mode = .stream });
    defer client.close(io);

    try expectResponseTimeout(io, client, "-AUTH_TIMEOUT\r\n\x03", 1000);
    try expectClosed(io, client, 1000);
}

fn expectClosed(io: std.Io, stream: std.Io.net.Stream, ms: i64) !void {
    var byte: [1]u8 = undefined;
    var buffers = [_][]u8{&byte};
    const result = try io.operateTimeout(
        .{ .net_read = .{
            .socket_handle = stream.socket.handle,
            .data = &buffers,
        } },
        .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } },
    );

    const read = result.net_read catch |err| switch (err) {
        error.ConnectionResetByPeer => return,
        else => return err,
    };

    try std.testing.expectEqual(@as(usize, 0), read.data_len);
}

test "Server resumes accepting after its client limit is released" {
    var backend: runtime_io.Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();

    const io = backend.io();
    var fixture = try ContextFixture.init();
    defer fixture.deinit();
    defer fixture.agent.deinit();

    try fixture.create_memory();
    fixture.config.max_clients = 1;
    fixture.config.address = Address.initIp4(.{ 127, 0, 0, 1 }, 0);

    var running: std.atomic.Value(bool) = .init(true);
    var context = fixture.context();
    context.running = &running;

    var server = try Server.init(fixture.allocator, io, context);
    defer server.deinit();

    var task = try io.concurrent(Server.run, .{ &server, io });
    try io.sleep(.fromMilliseconds(5), .awake);
    defer task.cancel(io) catch {};

    const first = try server.transport.listen_address.ip.connect(io, .{ .mode = .stream });
    var first_open = true;
    defer if (first_open) first.close(io);

    var first_writer = first.writer(io, &.{});
    try first_writer.interface.writeAll(ping);
    try expectResponseTimeout(io, first, pong, 3000);

    // Two clients: the first is rejected after a pause, the next ones at once.
    for (1..3) |rejections| {
        const rejected = try server.transport.listen_address.ip.connect(io, .{ .mode = .stream });
        defer rejected.close(io);

        try expectResponseTimeout(io, rejected, "-MAX_CLIENTS_REACHED\r\n\x03", 3000);
        try expectClosed(io, rejected, 1000);

        try std.testing.expectEqual(
            rejections,
            fixture.metrics.connections_rejected.load(.monotonic),
        );
    }

    first.close(io);
    first_open = false;

    // The server needs a moment to notice that the first client has left.
    const deadline = std.Io.Clock.awake.now(io).nanoseconds + 3 * std.time.ns_per_s;
    while (fixture.metrics.connections_active.load(.monotonic) != 0 and
        std.Io.Clock.awake.now(io).nanoseconds < deadline)
    {
        try io.sleep(.fromMilliseconds(1), .awake);
    }

    try io.sleep(.fromMilliseconds(20), .awake);

    const second = try server.transport.listen_address.ip.connect(io, .{ .mode = .stream });
    defer second.close(io);

    var second_writer = second.writer(io, &.{});
    try second_writer.interface.writeAll(ping);
    try expectResponseTimeout(io, second, pong, 3000);
}

/// A server on its own evented runtime.
const RunningServer = struct {
    backend: runtime_io.Evented,
    fixture: ContextFixture,
    server: Server,
    task: std.Io.Future(@typeInfo(@TypeOf(Server.run)).@"fn".return_type.?),

    /// Prepares the runtime and configuration; the caller may change them before `start`.
    fn init(self: *RunningServer) !void {
        try self.backend.init(std.testing.allocator);
        self.fixture = try .init();
        try self.fixture.create_memory();

        const config = &self.fixture.config;
        config.log_network_payloads = false;
        config.network.idle_timeout_ms = 0;
        config.network.request_timeout_ms = 0;
        config.network.write_timeout_ms = 0;
        config.address = Address.initIp4(.{ 127, 0, 0, 1 }, 0);
    }

    fn start(self: *RunningServer, io: std.Io) !void {
        self.server = try .init(self.fixture.allocator, io, self.fixture.context());
        self.task = try io.concurrent(Server.run, .{ &self.server, io });

        while (self.server.transport.listener == null) {
            try io.sleep(.fromMilliseconds(1), .awake);
        }
    }

    fn deinit(self: *RunningServer, io: std.Io) void {
        self.task.cancel(io) catch {};
        self.server.deinit();
        self.fixture.agent.deinit();
        self.fixture.deinit();
        self.backend.deinit();
    }

    fn connect(self: *RunningServer, io: std.Io) !std.Io.net.Stream {
        return self.server.transport.listen_address.ip.connect(io, .{ .mode = .stream });
    }
};

test "Server waits for a port that is about to be released" {
    var running: RunningServer = undefined;
    try running.init();

    const io = running.backend.io();
    var holder = try running.fixture.config.address.ip.listen(io, .{});
    var held = true;
    running.fixture.config.address = Address.fromIp(holder.socket.address);

    running.server = try .init(running.fixture.allocator, io, running.fixture.context());
    running.task = try io.concurrent(Server.run, .{ &running.server, io });
    defer running.deinit(io);
    defer if (held) holder.deinit(io);

    try io.sleep(.fromMilliseconds(50), .awake);
    try std.testing.expect(running.server.transport.listener == null);
    holder.deinit(io);
    held = false;

    for (0..3000) |_| {
        if (running.server.transport.listener != null) break;

        try io.sleep(.fromMilliseconds(1), .awake);
    } else {
        return error.ServerDidNotListen;
    }

    const client = try running.connect(io);
    defer client.close(io);

    var writer = client.writer(io, &.{});
    try writer.interface.writeAll(ping);
    try expectResponseTimeout(io, client, pong, 3000);
}

test "Server refuses connections as soon as its listener is closed" {
    var running: RunningServer = undefined;
    try running.init();

    const io = running.backend.io();
    var active: std.atomic.Value(bool) = .init(true);
    var context = running.fixture.context();
    context.running = &active;
    running.server = try .init(running.fixture.allocator, io, context);
    running.task = try io.concurrent(Server.run, .{ &running.server, io });
    defer running.deinit(io);

    while (running.server.transport.listener == null) {
        try io.sleep(.fromMilliseconds(1), .awake);
    }

    const address = running.server.transport.listen_address;

    // Let the acceptor wait for a connection.
    try io.sleep(.fromMilliseconds(20), .awake);

    active.store(false, .seq_cst);
    try running.task.await(io);
    running.server.transport.close();

    // The other backend connects without giving the server's reactor a chance to run.
    if (address.ip.connect(std.testing.io, .{ .mode = .stream })) |client| {
        client.close(std.testing.io);
        return error.ConnectionAccepted;
    } else |err| {
        try std.testing.expectEqual(error.ConnectionRefused, err);
    }
}

test "Server reports a port that stays in use" {
    var running: RunningServer = undefined;
    try running.init();

    const io = running.backend.io();
    var holder = try running.fixture.config.address.ip.listen(io, .{});
    running.fixture.config.address = Address.fromIp(holder.socket.address);

    running.server = try .init(running.fixture.allocator, io, running.fixture.context());
    running.task = try io.concurrent(Server.run, .{ &running.server, io });
    defer running.deinit(io);

    // Before the backend that owns it.
    defer holder.deinit(io);

    try std.testing.expectError(error.AddressInUse, running.task.await(io));
}

test "Server answers another protocol once and closes the connection" {
    var running: RunningServer = undefined;
    try running.init();

    const io = running.backend.io();
    try running.start(io);
    defer running.deinit(io);

    const requests = [_][]const u8{
        // A browser can be made to send a body with commands in it.
        "POST / HTTP/1.1\r\nHost: cache\r\n\r\n\x03" ++ ping,
        // Without a terminator the server must not wait for one.
        "GET / HTTP/1.1\r\nHost: cache\r\n\r\n",
    };

    for (requests) |request| {
        const client = try running.connect(io);
        defer client.close(io);

        var writer = client.writer(io, &.{});
        try writer.interface.writeAll(request);
        try expectResponseTimeout(io, client, "-UNPROCESSABLE\r\n\x03", 2000);
        try expectClosed(io, client, 2000);
    }

    try std.testing.expectEqual(
        @as(usize, 0),
        running.fixture.metrics.commands_total.load(.monotonic),
    );

    // Other malformed frames, such as one with a stray line break, keep the connection open.
    const client = try running.connect(io);
    defer client.close(io);

    var writer = client.writer(io, &.{});
    try writer.interface.writeAll("\n" ++ ping ++ ping);
    try expectResponseTimeout(io, client, "-UNPROCESSABLE\r\n\x03" ++ pong, 2000);
}

/// Sends requests without reading the replies until the server closes the connection.
fn sendWithoutReading(running: *RunningServer, io: std.Io) !void {
    // Accepted sockets inherit the small buffer, so few replies block the server.
    const size = std.mem.toBytes(@as(c_int, 4096));
    try std.posix.setsockopt(
        running.server.transport.listener.?.socket.handle,
        std.posix.SOL.SOCKET,
        std.posix.SO.SNDBUF,
        &size,
    );

    const client = try running.connect(io);
    defer client.close(io);

    try std.posix.setsockopt(
        client.socket.handle,
        std.posix.SOL.SOCKET,
        std.posix.SO.RCVBUF,
        &size,
    );

    // Keep sending while the server reads, without ever reading the replies: each
    // empty frame is one byte and its reply has 17. The server stops reading only
    // when a write blocks, so a pause of either side cannot be mistaken for that.
    // Waiting for the last burst keeps unread input below its limit.
    const metrics = &running.fixture.metrics;
    const burst: [8 * 1024]u8 = @splat('\x03');
    var writer = client.writer(io, &.{});
    var sent: usize = 0;
    const stop = std.Io.Clock.awake.now(io).toMilliseconds() + 10_000;
    while (metrics.connections_closed.load(.monotonic) == 0 and
        std.Io.Clock.awake.now(io).toMilliseconds() < stop)
    {
        if (metrics.request_bytes_total.load(.monotonic) < sent or
            metrics.connections_active.load(.monotonic) == 0)
        {
            try io.sleep(.fromMilliseconds(1), .awake);
            continue;
        }

        try writer.interface.writeAll(&burst);
        sent += burst.len;
    }

    try std.testing.expectEqual(@as(usize, 1), metrics.connections_closed.load(.monotonic));
}

test "Server applies the authentication deadline to clients that do not read replies" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var running: RunningServer = undefined;
    try running.init();

    const io = running.backend.io();
    running.fixture.logger.level = .Error;
    running.fixture.config.auth.enabled = true;
    running.fixture.config.auth.timeout_ms = 2000;
    try running.start(io);
    defer running.deinit(io);

    try sendWithoutReading(&running, io);

    // The deadline ended a write, not a read.
    const metrics = &running.fixture.metrics;
    try std.testing.expectEqual(@as(usize, 1), metrics.write_errors_total.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), metrics.auth_timeouts_total.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), metrics.read_timeouts_total.load(.monotonic));
}

test "Server disconnects clients that do not read replies after the write timeout" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var running: RunningServer = undefined;
    try running.init();

    const io = running.backend.io();
    running.fixture.logger.level = .Error;
    running.fixture.config.network.write_timeout_ms = 200;
    try running.start(io);
    defer running.deinit(io);

    try sendWithoutReading(&running, io);

    const metrics = &running.fixture.metrics;
    try std.testing.expectEqual(@as(usize, 1), metrics.write_errors_total.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), metrics.auth_timeouts_total.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), metrics.read_timeouts_total.load(.monotonic));
}

test "Server accepts only small requests before authentication" {
    var running: RunningServer = undefined;
    try running.init();

    const io = running.backend.io();
    running.fixture.config.auth.enabled = true;
    running.fixture.config.auth.timeout_ms = 60_000;
    try running.start(io);
    defer running.deinit(io);

    const client = try running.connect(io);
    defer client.close(io);

    var writer = client.writer(io, &.{});
    const start: [20 * 1024]u8 = @splat('x');
    try writer.interface.writeAll("*2\r\n$4\r\nAUTH\r\n$100000\r\n");
    writer.interface.writeAll(&start) catch {};
    try expectClosed(io, client, 2000);

    try std.testing.expectEqual(
        @as(usize, 1),
        running.fixture.metrics.request_limit_rejections_total.load(.monotonic),
    );
}

test "Server keeps accepting after the process ran out of descriptors" {
    const Failing = struct {
        var remaining: std.atomic.Value(usize) = .init(3);
        var original: *const std.Io.VTable = undefined;

        fn accept(
            userdata: ?*anyopaque,
            listener: std.Io.net.Socket.Handle,
            options: std.Io.net.Server.AcceptOptions,
        ) std.Io.net.Server.AcceptError!std.Io.net.Socket {
            if (remaining.load(.monotonic) != 0) {
                _ = remaining.fetchSub(1, .monotonic);
                return error.ProcessFdQuotaExceeded;
            }

            return original.netAccept(userdata, listener, options);
        }
    };

    var running: RunningServer = undefined;
    try running.init();

    const io = running.backend.io();
    Failing.original = io.vtable;

    var vtable = io.vtable.*;
    vtable.netAccept = Failing.accept;
    try running.start(.{ .userdata = io.userdata, .vtable = &vtable });
    defer running.deinit(io);

    const client = try running.connect(io);
    defer client.close(io);

    var writer = client.writer(io, &.{});
    try writer.interface.writeAll(ping);
    try expectResponseTimeout(io, client, pong, 3000);
    try std.testing.expectEqual(@as(usize, 0), Failing.remaining.load(.monotonic));
}

test "a connection accepted while the wait ends is not lost" {
    const StreamServer = @import("../../server/network/stream_server.zig");
    var backend: runtime_io.Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();

    const io = backend.io();
    var listener = try StreamServer.init(io, .{});
    defer listener.deinit();

    try listener.listen(Address.initIp4(.{ 127, 0, 0, 1 }, 0));

    var buffer: [2]Server.AcceptEvent = undefined;
    var select = std.Io.Select(Server.AcceptEvent).init(io, &buffer);
    try select.concurrent(.accepted, StreamServer.accept, .{ &listener, io });

    const client = try listener.listen_address.ip.connect(io, .{ .mode = .stream });
    defer client.close(io);

    try io.sleep(.fromMilliseconds(50), .awake);

    // The timer is reported first although the accept has finished too.
    const accepted = try Server.collectAccept(&select, .{ .tick = {} });
    var stream = (accepted orelse return error.ConnectionLost).stream;
    stream.close();
}

test "a client may replace its connection at the client limit" {
    var running: RunningServer = undefined;
    try running.init();

    const io = running.backend.io();
    running.fixture.config.max_clients = 1;
    try running.start(io);
    defer running.deinit(io);

    // A computer under load can take longer to close the old connection than the server
    // waits, so one success is enough.
    for (0..10) |_| {
        if (replaceConnection(&running, io)) |_| return else |_| {}

        try io.sleep(.fromMilliseconds(50), .awake);
    }

    return error.ReplacementRejected;
}

/// Opens a connection before closing the one that uses the only permit.
fn replaceConnection(running: *RunningServer, io: std.Io) !void {
    const new = connection: {
        const old = try running.connect(io);
        defer old.close(io);

        var writer = old.writer(io, &.{});
        try writer.interface.writeAll(ping);
        try expectResponseTimeout(io, old, pong, 3000);

        const new = try running.connect(io);
        try io.sleep(.fromMilliseconds(10), .awake);

        break :connection new;
    };

    defer new.close(io);

    var writer = new.writer(io, &.{});
    try writer.interface.writeAll(ping);
    try expectResponseTimeout(io, new, pong, 3000);
}

test "connections are logged only at debug level" {
    const path = "./tmp/connections.log";
    fs.cwd().deleteFile(path) catch {};
    defer fs.cwd().deleteFile(path) catch {};

    var running: RunningServer = undefined;
    try running.init();

    const io = running.backend.io();
    running.fixture.logger.deinit();
    running.fixture.logger = try Logger.init(std.testing.allocator, path, false);
    try running.start(io);
    defer running.deinit(io);

    const client = try running.connect(io);
    defer client.close(io);

    var writer = client.writer(io, &.{});
    try writer.interface.writeAll(ping);
    try expectResponseTimeout(io, client, pong, 3000);

    // The server writes that it is ready, perhaps only after the first reply.
    for (0..3000) |_| {
        const file = try fs.cwd().openFile(path, .{});
        defer file.close();

        const log = try file.readToEndAllocOptions(
            std.testing.allocator,
            64 * 1024,
            null,
            .of(u8),
            0,
        );
        defer std.testing.allocator.free(log);

        try std.testing.expectEqual(null, std.mem.indexOf(u8, log, "connection"));
        if (std.mem.indexOf(u8, log, "zcached is ready") != null) return;

        try io.sleep(.fromMilliseconds(1), .awake);
    }

    return error.ServerNotReady;
}
