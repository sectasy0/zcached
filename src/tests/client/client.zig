const std = @import("std");
const zcached = @import("client");
const Evented = @import("runtime_io").Evented;

const Io = std.Io;
const ping_request = "*1\r\n$4\r\nPING\r\n\x03";
const pong_response = "+PONG\r\n\x03";

const Pair = struct {
    client: zcached.Client,
    peer: Io.net.Stream,
};

fn listen(io: Io) !Io.net.Server {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    return address.listen(io, .{ .reuse_address = true });
}

fn connectPair(io: Io, listener: *Io.net.Server) !Pair {
    var accepted = try io.concurrent(Io.net.Server.accept, .{ listener, io });
    errdefer if (accepted.cancel(io)) |stream| stream.close(io) else |_| {};

    var client = try zcached.Client.connect(
        std.testing.allocator,
        io,
        "127.0.0.1",
        listener.socket.address.ip4.port,
        null,
        .{ .reconnect_attempts = 0 },
    );
    errdefer client.deinit();

    return .{
        .client = client,
        .peer = try accepted.await(io),
    };
}

fn reply(io: Io, stream: Io.net.Stream, delay_ms: u32) !void {
    defer stream.close(io);

    var read_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const request = try reader.interface.takeDelimiterInclusive('\x03');
    try std.testing.expectEqualStrings(ping_request, request);
    try io.sleep(.fromMilliseconds(delay_ms), .awake);

    var writer = stream.writer(io, &.{});
    try writer.interface.writeAll(pong_response);
}

fn expectPing(io: Io, client: *zcached.Client) !void {
    _ = io;

    var response = try client.ping();
    defer response.deinit();

    try std.testing.expectEqualStrings("PONG", (try response.expectValue()).sstr);
}

fn expectOk(response: zcached.Response) !void {
    var owned = response;
    defer owned.deinit();

    try std.testing.expectEqualStrings("OK", (try owned.expectValue()).sstr);
}

fn replyCommands(io: Io, stream: Io.net.Stream, requests: []const []const u8) !void {
    defer stream.close(io);

    var read_buffer: [8192]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var writer = stream.writer(io, &.{});
    for (requests) |expected| {
        const request = try reader.interface.takeDelimiterInclusive('\x03');
        try std.testing.expectEqualStrings(expected, request);
        try writer.interface.writeAll("+OK\r\n\x03");
    }
}

test "separate clients execute concurrently on the evented loop" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();

    const io = backend.io();
    var listener = try listen(io);
    defer listener.deinit(io);

    var first = try connectPair(io, &listener);
    defer first.client.deinit();

    var second = try connectPair(io, &listener);
    defer second.client.deinit();

    var first_server = try io.concurrent(reply, .{ io, first.peer, 15 });
    defer first_server.cancel(io) catch {};

    var second_server = try io.concurrent(reply, .{ io, second.peer, 5 });
    defer second_server.cancel(io) catch {};

    var first_ping = try io.concurrent(expectPing, .{ io, &first.client });
    defer first_ping.cancel(io) catch {};

    var second_ping = try io.concurrent(expectPing, .{ io, &second.client });
    defer second_ping.cancel(io) catch {};

    try first_ping.await(io);
    try second_ping.await(io);
    try first_server.await(io);
    try second_server.await(io);
}

fn replyPipeline(io: Io, stream: Io.net.Stream) !void {
    defer stream.close(io);

    var read_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);

    const requests = [_][]const u8{
        "*3\r\n$3\r\nSET\r\n$6\r\nanswer\r\n:42\r\n\x03",
        "*2\r\n$3\r\nGET\r\n$6\r\nanswer\r\n\x03",
    };

    const responses = [_][]const u8{
        "+OK\r\n\x03",
        "$5\r\nvalue\r\n\x03",
    };

    var writer = stream.writer(io, &.{});
    for (requests, responses) |request, response| {
        const received = try reader.interface.takeDelimiterInclusive('\x03');
        try std.testing.expectEqualStrings(request, received);
        try io.sleep(.fromMilliseconds(2), .awake);
        try writer.interface.writeAll(response);
    }
}

test "pipeline preserves request and response order on the evented loop" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();

    const io = backend.io();
    var listener = try listen(io);
    defer listener.deinit(io);

    var pair = try connectPair(io, &listener);
    defer pair.client.deinit();

    var server = try io.concurrent(replyPipeline, .{ io, pair.peer });
    defer server.cancel(io) catch {};

    const responses = try pair.client.pipeline(&.{
        .{ .command = "SET", .arguments = &.{ .{ .str = "answer" }, .{ .int = 42 } } },
        .{ .command = "GET", .arguments = &.{.{ .str = "answer" }} },
    });
    defer {
        for (responses) |*response| {
            response.deinit();
        }

        std.testing.allocator.free(responses);
    }

    try std.testing.expectEqualStrings("OK", (try responses[0].expectValue()).sstr);
    try std.testing.expectEqualStrings("value", (try responses[1].expectValue()).str);
    try server.await(io);
}

test "client methods encode every supported public command" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();

    const io = backend.io();
    var listener = try listen(io);
    defer listener.deinit(io);

    var pair = try connectPair(io, &listener);
    defer pair.client.deinit();

    const requests = [_][]const u8{
        "*1\r\n$4\r\nPING\r\n\x03",
        "*2\r\n$4\r\nAUTH\r\n$6\r\nsecret\r\n\x03",
        "*2\r\n$4\r\nAUTH\r\n$6\r\nRELOAD\r\n\x03",
        "*1\r\n$4\r\nINFO\r\n\x03",
        "*1\r\n$7\r\nCOMMAND\r\n\x03",
        "*2\r\n$7\r\nCOMMAND\r\n$5\r\nCOUNT\r\n\x03",
        "*2\r\n$6\r\nCLIENT\r\n$4\r\nLIST\r\n\x03",
        "*2\r\n$6\r\nCLIENT\r\n$2\r\nID\r\n\x03",
        "*2\r\n$3\r\nGET\r\n$3\r\nkey\r\n\x03",
        "*2\r\n$5\r\nGETEX\r\n$3\r\nkey\r\n\x03",
        "*3\r\n$5\r\nGETEX\r\n$3\r\nkey\r\n$7\r\nPERSIST\r\n\x03",
        "*4\r\n$5\r\nGETEX\r\n$3\r\nkey\r\n$2\r\nEX\r\n:10\r\n\x03",
        "*4\r\n$5\r\nGETEX\r\n$3\r\nkey\r\n$2\r\nPX\r\n:1000\r\n\x03",
        "*4\r\n$5\r\nGETEX\r\n$3\r\nkey\r\n$4\r\nEXAT\r\n:123\r\n\x03",
        "*4\r\n$5\r\nGETEX\r\n$3\r\nkey\r\n$4\r\nPXAT\r\n:123000\r\n\x03",
        "*3\r\n$3\r\nSET\r\n$3\r\nkey\r\n:1\r\n\x03",
        "*5\r\n$3\r\nSET\r\n$3\r\nkey\r\n$5\r\nvalue\r\n$2\r\nEX\r\n:10\r\n\x03",
        "*5\r\n$3\r\nSET\r\n$3\r\nkey\r\n$5\r\nvalue\r\n$2\r\nPX\r\n:1000\r\n\x03",
        "*3\r\n$4\r\nGSET\r\n$3\r\nkey\r\n$5\r\nvalue\r\n\x03",
        "*3\r\n$6\r\nEXPIRE\r\n$3\r\nkey\r\n:30\r\n\x03",
        "*2\r\n$3\r\nTTL\r\n$3\r\nkey\r\n\x03",
        "*2\r\n$7\r\nPERSIST\r\n$3\r\nkey\r\n\x03",
        "*2\r\n$6\r\nDELETE\r\n$3\r\nkey\r\n\x03",
        "*1\r\n$5\r\nFLUSH\r\n\x03",
        "*3\r\n$4\r\nMGET\r\n$1\r\na\r\n$1\r\nb\r\n\x03",
        "*5\r\n$4\r\nMSET\r\n$1\r\na\r\n:1\r\n$1\r\nb\r\n$3\r\ntwo\r\n\x03",
        "*5\r\n$6\r\nMSETNX\r\n$1\r\na\r\n:1\r\n$1\r\nb\r\n$3\r\ntwo\r\n\x03",
        "*2\r\n$4\r\nINCR\r\n$7\r\ncounter\r\n\x03",
        "*2\r\n$4\r\nDECR\r\n$7\r\ncounter\r\n\x03",
        "*3\r\n$6\r\nAPPEND\r\n$3\r\nkey\r\n$6\r\nsuffix\r\n\x03",
        "*1\r\n$6\r\nDBSIZE\r\n\x03",
        "*1\r\n$4\r\nSAVE\r\n\x03",
        "*1\r\n$5\r\nASAVE\r\n\x03",
        "*1\r\n$4\r\nKEYS\r\n\x03",
        "*1\r\n$8\r\nLASTSAVE\r\n\x03",
        "*2\r\n$6\r\nSIZEOF\r\n$3\r\nkey\r\n\x03",
        "*3\r\n$6\r\nRENAME\r\n$3\r\nold\r\n$3\r\nnew\r\n\x03",
        "*2\r\n$4\r\nECHO\r\n$7\r\nmessage\r\n\x03",
        "*3\r\n$4\r\nCOPY\r\n$3\r\nold\r\n$3\r\nnew\r\n\x03",
        "*4\r\n$4\r\nCOPY\r\n$3\r\nold\r\n$3\r\nnew\r\n$7\r\nREPLACE\r\n\x03",
    };

    var server = try io.concurrent(replyCommands, .{ io, pair.peer, &requests });
    defer server.cancel(io) catch {};

    try expectOk(try pair.client.ping());
    try expectOk(try pair.client.auth("secret"));
    try expectOk(try pair.client.authReload());
    try expectOk(try pair.client.info());
    try expectOk(try pair.client.commands());
    try expectOk(try pair.client.commandCount());
    try expectOk(try pair.client.clientList());
    try expectOk(try pair.client.clientId());
    try expectOk(try pair.client.get("key"));
    try expectOk(try pair.client.getEx("key", .none));
    try expectOk(try pair.client.getEx("key", .persist));
    try expectOk(try pair.client.getEx("key", .{ .ex = 10 }));
    try expectOk(try pair.client.getEx("key", .{ .px = 1000 }));
    try expectOk(try pair.client.getEx("key", .{ .exat = 123 }));
    try expectOk(try pair.client.getEx("key", .{ .pxat = 123000 }));
    try expectOk(try pair.client.set("key", .{ .int = 1 }));
    try expectOk(try pair.client.setEx("key", .{ .str = "value" }, 10));
    try expectOk(try pair.client.setPx("key", .{ .str = "value" }, 1000));
    try expectOk(try pair.client.gset("key", .{ .str = "value" }));
    try expectOk(try pair.client.expire("key", 30));
    try expectOk(try pair.client.ttl("key"));
    try expectOk(try pair.client.persist("key"));
    try expectOk(try pair.client.delete("key"));
    try expectOk(try pair.client.flush());
    try expectOk(try pair.client.mget(&.{ "a", "b" }));

    const pairs = [_]zcached.KeyValue{
        .{ .key = "a", .value = .{ .int = 1 } },
        .{ .key = "b", .value = .{ .str = "two" } },
    };

    try expectOk(try pair.client.mset(&pairs));
    try expectOk(try pair.client.msetnx(&pairs));
    try expectOk(try pair.client.incr("counter"));
    try expectOk(try pair.client.decr("counter"));
    try expectOk(try pair.client.append("key", "suffix"));
    try expectOk(try pair.client.dbsize());
    try expectOk(try pair.client.save());
    try expectOk(try pair.client.asave());
    try expectOk(try pair.client.keys());
    try expectOk(try pair.client.lastsave());
    try expectOk(try pair.client.sizeof("key"));
    try expectOk(try pair.client.rename("old", "new"));
    try expectOk(try pair.client.echo("message"));
    try expectOk(try pair.client.copy("old", "new", false));
    try expectOk(try pair.client.copy("old", "new", true));
    try server.await(io);
}

test "canceling a pending client read releases the fiber and connection" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();

    const io = backend.io();
    var listener = try listen(io);
    defer listener.deinit(io);

    var pair = try connectPair(io, &listener);
    defer pair.client.deinit();

    var pending = try io.concurrent(expectPing, .{ io, &pair.client });
    try io.sleep(.fromMilliseconds(5), .awake);
    try std.testing.expectError(error.Canceled, pending.cancel(io));
    pair.peer.close(io);
    try io.sleep(.fromMilliseconds(1), .awake);
}

test "connect failures use exponential reconnect backoff" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();

    const Mock = struct {
        threadlocal var attempts: usize = 0;
        threadlocal var timestamps: [3]Io.Timestamp = undefined;
        threadlocal var io: Io = undefined;

        fn connect(
            _: ?*anyopaque,
            _: *const Io.net.IpAddress,
            _: Io.net.IpAddress.ConnectOptions,
        ) Io.net.IpAddress.ConnectError!Io.net.Socket {
            if (attempts < timestamps.len) {
                timestamps[attempts] = .now(io, .awake);
            }

            attempts += 1;

            return error.ConnectionRefused;
        }
    };

    Mock.attempts = 0;

    const base = backend.io();
    Mock.io = base;

    var vtable = base.vtable.*;
    vtable.netConnectIp = Mock.connect;

    const io: Io = .{ .userdata = base.userdata, .vtable = &vtable };

    const started = Io.Clock.awake.now(io);

    try std.testing.expectError(
        error.ConnectionRefused,
        zcached.Client.connect(
            std.testing.allocator,
            io,
            "127.0.0.1",
            7556,
            null,
            .{
                .connect_timeout_ms = 100,
                .reconnect_attempts = 2,
                .reconnect_initial_delay_ms = 10,
                .reconnect_max_delay_ms = 20,
            },
        ),
    );

    try std.testing.expectEqual(@as(usize, 3), Mock.attempts);

    try std.testing.expect(
        Mock.timestamps[1].nanoseconds - Mock.timestamps[0].nanoseconds >= 10 * std.time.ns_per_ms,
    );

    try std.testing.expect(
        Mock.timestamps[2].nanoseconds - Mock.timestamps[1].nanoseconds >= 20 * std.time.ns_per_ms,
    );

    try std.testing.expect(started.untilNow(io, .awake).toMilliseconds() >= 30);
}

test "TLS and reconnect options are validated before connecting" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();

    const io = backend.io();

    try std.testing.expectError(
        error.TLSCACertificateRequired,
        zcached.Client.connect(std.testing.allocator, io, "127.0.0.1", 7556, null, .{
            .tls = .{ .enabled = true },
        }),
    );

    try std.testing.expectError(
        error.InvalidConfiguration,
        zcached.Client.connect(std.testing.allocator, io, "127.0.0.1", 7556, null, .{
            .reconnect_initial_delay_ms = 20,
            .reconnect_max_delay_ms = 10,
        }),
    );
}

test "delimiter bytes inside values do not split requests or replies" {
    const payload = "a\x03*1\r\n$5\r\nFLUSH\r\n\x03z";
    const encoded = std.fmt.comptimePrint("${d}\r\n{s}\r\n", .{ payload.len, payload });

    const request = try zcached.encodeRequest(std.testing.allocator, .{
        .command = "SET",
        .arguments = &.{ .{ .str = "k" }, .{ .str = payload }, .{ .sstr = "x\r\n+y" } },
    });
    defer std.testing.allocator.free(request);

    try std.testing.expectEqualStrings(
        "*4\r\n$3\r\nSET\r\n$1\r\nk\r\n" ++ encoded ++ "$5\r\nx\r\n+y\r\n\x03",
        request,
    );

    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();

    const io = backend.io();
    var listener = try listen(io);
    defer listener.deinit(io);

    var pair = try connectPair(io, &listener);
    defer pair.client.deinit();
    defer pair.peer.close(io);

    var writer = pair.peer.writer(io, &.{});
    try writer.interface.writeAll(encoded ++ "\x03" ++ pong_response);

    var value = try pair.client.get("k");
    defer value.deinit();

    try std.testing.expectEqualStrings(payload, (try value.expectValue()).str);

    var pong = try pair.client.ping();
    defer pong.deinit();

    try std.testing.expectEqualStrings("PONG", (try pong.expectValue()).sstr);
}

test "a malformed reply closes the connection instead of shifting later replies" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();

    const io = backend.io();
    var listener = try listen(io);
    defer listener.deinit(io);

    var pair = try connectPair(io, &listener);
    defer pair.client.deinit();
    defer pair.peer.close(io);

    var writer = pair.peer.writer(io, &.{});
    try writer.interface.writeAll("?\r\n\x03" ++ "$5\r\nstale\r\n\x03");

    if (pair.client.pipeline(&.{ .{ .command = "PING" }, .{ .command = "PING" } })) |_| {
        return error.MalformedReplyAccepted;
    } else |_| {}

    try std.testing.expect(pair.client.socket == null);
    try std.testing.expectEqual(@as(usize, 0), pair.client.incoming.items.len);
}

const large_reply = "$4096\r\n" ++ @as([4096]u8, @splat('v')) ++ "\r\n\x03";

/// Answers every request before reading the next one, like the server does.
fn replyLarge(io: Io, stream: Io.net.Stream, count: usize) !void {
    var read_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var writer = stream.writer(io, &.{});
    for (0..count) |_| {
        _ = try reader.interface.takeDelimiterInclusive('\x03');
        try writer.interface.writeAll(large_reply);
    }
}

fn expectLargePipeline(io: Io) !void {
    var listener = try listen(io);
    defer listener.deinit(io);

    var pair = try connectPair(io, &listener);
    defer pair.client.deinit();
    defer pair.peer.close(io);

    pair.client.options.write_timeout_ms = 3_000;

    // Both directions exceed what the socket buffers hold.
    const key: [1024]u8 = @splat('k');
    const requests: [8_000]zcached.Request = @splat(.{
        .command = "GET",
        .arguments = &.{.{ .str = &key }},
    });

    var server = try io.concurrent(replyLarge, .{ io, pair.peer, requests.len + 1 });
    defer server.cancel(io) catch {};

    const responses = try pair.client.pipeline(&requests);
    defer {
        for (responses) |*response| {
            response.deinit();
        }

        std.testing.allocator.free(responses);
    }

    for (responses) |response| {
        try std.testing.expectEqual(@as(usize, 4096), (try response.expectValue()).str.len);
    }

    // The connection is still aligned with the requests.
    var next = try pair.client.get("k");
    defer next.deinit();

    try std.testing.expectEqual(@as(usize, 4096), (try next.expectValue()).str.len);
    try std.testing.expectEqual(pair.client.incoming.items.len, pair.client.consumed);
    try server.await(io);
}

/// Sends one endless reply and never reads a request.
fn sendEndlessReply(io: Io, stream: Io.net.Stream) !void {
    var writer = stream.writer(io, &.{});
    try writer.interface.writeAll("$1000000000\r\n");

    const part: [16 * 1024]u8 = @splat('v');
    while (true) {
        try writer.interface.writeAll(&part);
    }
}

fn expectLimitWhileSending(io: Io) !void {
    var listener = try listen(io);
    defer listener.deinit(io);

    var pair = try connectPair(io, &listener);
    defer pair.client.deinit();
    defer pair.peer.close(io);

    // Only the failed reply can end the blocked write.
    pair.client.options.write_timeout_ms = 0;
    pair.client.options.max_response_bytes = 256 * 1024;

    // One request exceeds what the socket buffers hold, so its write never completes.
    const value = try std.testing.allocator.alloc(u8, 16 * 1024 * 1024);
    defer std.testing.allocator.free(value);

    @memset(value, 'v');

    const requests: [2]zcached.Request = @splat(.{
        .command = "SET",
        .arguments = &.{ .{ .str = "key" }, .{ .str = value } },
    });

    var server = try io.concurrent(sendEndlessReply, .{ io, pair.peer });
    defer server.cancel(io) catch {};

    try std.testing.expectError(error.ResponseTooLarge, pair.client.pipeline(&requests));
    try std.testing.expect(pair.client.socket == null);
}

test "the reply limit applies while a pipeline cannot be sent on the evented loop" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();

    try expectLimitWhileSending(backend.io());
}

test "the reply limit applies while a pipeline cannot be sent on threads" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    try expectLimitWhileSending(std.testing.io);
}

test "a pipeline larger than the socket buffers completes on the evented loop" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();

    try expectLargePipeline(backend.io());
}

test "a pipeline larger than the socket buffers completes on threads" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    try expectLargePipeline(std.testing.io);
}

test "a connection established together with the deadline is closed" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();

    const Mock = struct {
        threadlocal var base: Io = undefined;
        threadlocal var opened: usize = 0;
        threadlocal var closed: usize = 0;

        fn connect(
            userdata: ?*anyopaque,
            address: *const Io.net.IpAddress,
            options: Io.net.IpAddress.ConnectOptions,
        ) Io.net.IpAddress.ConnectError!Io.net.Socket {
            const socket = try base.vtable.netConnectIp(userdata, address, options);
            opened += 1;

            const previous = base.swapCancelProtection(.blocked);
            defer _ = base.swapCancelProtection(previous);

            base.sleep(.fromMilliseconds(30), .awake) catch unreachable;

            return socket;
        }

        fn close(userdata: ?*anyopaque, sockets: []const Io.net.Socket) void {
            closed += sockets.len;
            base.vtable.netClose(userdata, sockets);
        }
    };

    Mock.base = backend.io();
    Mock.opened = 0;
    Mock.closed = 0;

    var listener = try listen(Mock.base);
    defer listener.deinit(Mock.base);

    var vtable = Mock.base.vtable.*;
    vtable.netConnectIp = Mock.connect;
    vtable.netClose = Mock.close;

    try std.testing.expectError(error.Timeout, zcached.Client.connect(
        std.testing.allocator,
        .{ .userdata = Mock.base.userdata, .vtable = &vtable },
        "127.0.0.1",
        listener.socket.address.ip4.port,
        null,
        .{ .connect_timeout_ms = 5, .reconnect_attempts = 0 },
    ));

    try std.testing.expectEqual(@as(usize, 1), Mock.opened);
    try std.testing.expectEqual(@as(usize, 1), Mock.closed);
}
