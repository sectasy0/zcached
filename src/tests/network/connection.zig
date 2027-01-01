const std = @import("std");
const runtime_io = @import("runtime_io");
const Address = @import("../../server/network/address.zig").Address;
const Connection = @import("../../server/network/connection.zig");
const StreamServer = @import("../../server/network/stream_server.zig");
const fixtures = @import("../fixtures.zig");

const ReadProbe = struct {
    input: []const u8 = "",
    requested: usize = 0,

    fn operate(
        userdata: ?*anyopaque,
        operation: std.Io.Operation,
    ) std.Io.Cancelable!std.Io.Operation.Result {
        const self: *@This() = @ptrCast(@alignCast(userdata.?));
        switch (operation) {
            .net_read => |read| {
                const buffer = read.data[0];
                self.requested = buffer.len;

                const count = @min(buffer.len, self.input.len);
                @memcpy(buffer[0..count], self.input[0..count]);
                self.input = self.input[count..];

                return .{ .net_read = .{ .data_len = count } };
            },
            else => unreachable,
        }
    }
};

test "Connection grows full reads from 4 KiB to 64 KiB and reuses the larger chunk" {
    var fixture = try fixtures.ConnectionFixture.init(std.testing.allocator);
    defer fixture.connection.deinit();

    const connection = &fixture.connection;
    var probe: ReadProbe = .{};
    var vtable = std.testing.io.vtable.*;
    vtable.operate = ReadProbe.operate;
    connection.stream.io = .{ .userdata = &probe, .vtable = &vtable };

    var payload: [64 * 1024]u8 = @splat('x');
    for ([_]usize{ 4096, 8192, 16384, 32768, 65536, 65536 }) |size| {
        payload[size - 1] = '\x03';
        probe.input = payload[0..size];
        try connection.readPending(std.math.maxInt(usize));
        try std.testing.expectEqual(size, probe.requested);
        try std.testing.expectEqualSlices(u8, payload[0..size], connection.accumulator.items);
        try std.testing.expectEqualSlices(u8, payload[0 .. size - 1], connection.takeFrame().?);
        connection.releaseConsumed();
        payload[size - 1] = 'x';
    }
}

test "client_buffer sets the initial buffers and the first read" {
    const base = (try fixtures.ConnectionFixture.init(std.testing.allocator)).connection;
    var unused = base;
    unused.deinit();

    // Small sizes grow; a size above the adaptive maximum is kept.
    for ([_]struct { configured: usize, second: usize }{
        .{ .configured = 1, .second = 2 },
        .{ .configured = 1024, .second = 2048 },
        .{ .configured = 256 * 1024, .second = 256 * 1024 },
    }) |case| {
        var connection = try Connection.init(
            std.testing.allocator,
            .{ .stream = base.stream, .address = base.address },
            case.configured,
        );
        defer connection.deinit();

        try std.testing.expect(connection.accumulator.capacity >= case.configured);
        try std.testing.expect(connection.tx_accumulator.capacity >= case.configured);

        var probe: ReadProbe = .{};
        var vtable = std.testing.io.vtable.*;
        vtable.operate = ReadProbe.operate;
        connection.stream.io = .{ .userdata = &probe, .vtable = &vtable };

        const payload = try std.testing.allocator.alloc(u8, case.configured);
        defer std.testing.allocator.free(payload);

        @memset(payload, 'x');

        for ([_]usize{ case.configured, case.second }) |expected| {
            probe.input = payload;

            try std.testing.expectError(
                error.IncompleteMessage,
                connection.readPending(std.math.maxInt(usize)),
            );

            try std.testing.expectEqual(expected, probe.requested);
        }
    }
}

test "Connection retains consumed bytes until compaction is needed and limits only unread bytes" {
    var fixture = try fixtures.ConnectionFixture.init(std.testing.allocator);
    defer fixture.connection.deinit();

    const connection = &fixture.connection;
    var probe: ReadProbe = .{ .input = "\x03" };
    var vtable = std.testing.io.vtable.*;
    vtable.operate = ReadProbe.operate;
    connection.stream.io = .{ .userdata = &probe, .vtable = &vtable };

    try connection.accumulator.appendSlice("usedabc");
    connection.receive_start = 4;
    try connection.readPending(4);
    try std.testing.expectEqualStrings("usedabc\x03", connection.accumulator.items);
    try std.testing.expectEqual(@as(usize, 4), connection.receive_start);

    try std.testing.expectEqualStrings("abc", connection.takeFrame().?);
    connection.releaseConsumed();
    try connection.accumulator.appendNTimes('x', connection.accumulator.capacity - 3);
    connection.receive_start = connection.accumulator.items.len;
    try connection.accumulator.appendSlice("abc");
    probe.input = "\x03";
    try connection.readPending(4);
    try std.testing.expectEqualStrings("abc\x03", connection.accumulator.items);
    try std.testing.expectEqual(@as(usize, 0), connection.receive_start);

    probe.input = "x";
    try std.testing.expectError(error.MessageTooLarge, connection.readPending(4));
    try std.testing.expectEqualStrings("abc\x03", connection.accumulator.items);
}

test "Connection enforces the request size before accumulating bytes" {
    const io = runtime_io.get();
    var server = try StreamServer.init(io, .{});
    defer server.deinit();

    try server.listen(Address.initIp4(.{ 127, 0, 0, 1 }, 0));

    const client = try server.listen_address.ip.connect(io, .{ .mode = .stream });
    defer client.close(io);

    var incoming = try server.accept(io);
    defer incoming.stream.close();

    var connection = try Connection.init(std.testing.allocator, incoming, 4096);
    defer connection.deinit();

    var writer = client.writer(io, &.{});
    try writer.interface.writeAll("abc\x03");
    try connection.readPending(4);
    try std.testing.expectEqualStrings("abc\x03", connection.accumulator.items);

    try writer.interface.writeAll("x");
    try std.testing.expectError(error.MessageTooLarge, connection.readPending(4));
    try std.testing.expectEqualStrings("abc\x03", connection.accumulator.items);
}

test "Connection accumulates fragmented requests directly into its buffer" {
    const io = runtime_io.get();
    var server = try StreamServer.init(io, .{});
    defer server.deinit();

    try server.listen(Address.initIp4(.{ 127, 0, 0, 1 }, 0));

    const client = try server.listen_address.ip.connect(io, .{ .mode = .stream });
    defer client.close(io);

    var incoming = try server.accept(io);
    defer incoming.stream.close();

    var connection = try Connection.init(std.testing.allocator, incoming, 4096);
    defer connection.deinit();

    var writer = client.writer(io, &.{});
    try writer.interface.writeAll("abc");
    try std.testing.expectError(error.IncompleteMessage, connection.readPending(4));
    try std.testing.expectEqualStrings("abc", connection.accumulator.items);

    try writer.interface.writeAll("\x03");
    try connection.readPending(4);
    try std.testing.expectEqualStrings("abc\x03", connection.accumulator.items);
}

test "Connection writePendingTimed propagates write timeout errors" {
    var fixture = try fixtures.ConnectionFixture.init(std.testing.allocator);
    defer fixture.connection.deinit();

    const connection = &fixture.connection;
    try connection.out().writeAll("response");

    const past = std.Io.Clock.Timestamp.now(connection.stream.io, .awake).addDuration(.{
        .raw = .fromMilliseconds(-1),
        .clock = .awake,
    });

    try std.testing.expectError(error.Timeout, connection.writePendingTimed(.{ .deadline = past }));
    try std.testing.expectEqual(@as(usize, 8), connection.tx_accumulator.items.len);
}

test "Connection flushes responses larger than the old write chunk" {
    const io = runtime_io.get();
    var server = try StreamServer.init(io, .{});
    defer server.deinit();

    try server.listen(Address.initIp4(.{ 127, 0, 0, 1 }, 0));

    const client = try server.listen_address.ip.connect(io, .{ .mode = .stream });
    defer client.close(io);

    var incoming = try server.accept(io);
    defer incoming.stream.close();

    var connection = try Connection.init(std.testing.allocator, incoming, 4096);
    defer connection.deinit();

    const response: [16384]u8 = @splat('x');
    try connection.out().writeAll(&response);
    try connection.writePending();

    var reader = client.reader(io, &.{});
    var received: [response.len]u8 = undefined;
    try reader.interface.readSliceAll(&received);
    try std.testing.expectEqualSlices(u8, &response, &received);
    try std.testing.expectEqual(@as(usize, 0), connection.tx_accumulator.items.len);
}

test "Connection releases large buffers when the client goes quiet" {
    // Only the server's own backend supports timed reads on Windows.
    var backend: runtime_io.Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();

    const io = backend.io();
    var listener = try StreamServer.init(io, .{});
    defer listener.deinit();

    try listener.listen(Address.initIp4(.{ 127, 0, 0, 1 }, 0));

    const client = try listener.listen_address.ip.connect(io, .{ .mode = .stream });
    defer client.close(io);

    var incoming = try listener.accept(io);
    defer incoming.stream.close();

    var connection = try Connection.init(std.testing.allocator, incoming, 4096);
    defer connection.deinit();

    // An unfinished request follows a large one that was already processed.
    try connection.accumulator.appendNTimes('x', 1024 * 1024);
    try connection.accumulator.appendSlice("begin");
    connection.receive_start = 1024 * 1024;
    try connection.tx_accumulator.ensureTotalCapacity(1024 * 1024);

    const Delayed = struct {
        fn send(task_io: std.Io, stream: std.Io.net.Stream) anyerror!void {
            try task_io.sleep(.fromMilliseconds(1300), .awake);

            var writer = stream.writer(task_io, &.{});
            try writer.interface.writeAll("end\x03");
        }
    };

    var sending = try io.concurrent(Delayed.send, .{ io, client });
    defer sending.cancel(io) catch {};

    try connection.readPendingQuiet(std.math.maxInt(usize), .none);

    try std.testing.expectEqualStrings("beginend", connection.takeFrame().?);
    try std.testing.expect(connection.accumulator.capacity <= 128 * 1024);
    try std.testing.expect(connection.tx_accumulator.capacity <= 128 * 1024);
}

test "a large client_buffer is not released and reserved again while the client is quiet" {
    // Only the server's own backend supports timed reads on Windows.
    var backend: runtime_io.Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();

    const io = backend.io();
    var listener = try StreamServer.init(io, .{});
    defer listener.deinit();

    try listener.listen(Address.initIp4(.{ 127, 0, 0, 1 }, 0));

    const client = try listener.listen_address.ip.connect(io, .{ .mode = .stream });
    defer client.close(io);

    var incoming = try listener.accept(io);
    defer incoming.stream.close();

    var connection = try Connection.init(std.testing.allocator, incoming, 1024 * 1024);
    defer connection.deinit();

    var writer = client.writer(io, &.{});
    try writer.interface.writeAll("a");

    try std.testing.expectError(
        error.IncompleteMessage,
        connection.readPending(std.math.maxInt(usize)),
    );

    try writer.interface.writeAll("b");

    try std.testing.expectError(
        error.IncompleteMessage,
        connection.readPending(std.math.maxInt(usize)),
    );

    const capacity = connection.accumulator.capacity;

    const quiet = std.Io.Clock.Timestamp.now(io, .awake).addDuration(.{
        .raw = .fromMilliseconds(1100),
        .clock = .awake,
    });

    try std.testing.expectError(
        error.Timeout,
        connection.readPendingQuiet(std.math.maxInt(usize), .{ .deadline = quiet }),
    );

    try std.testing.expectEqual(capacity, connection.accumulator.capacity);
}
