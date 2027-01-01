const std = @import("std");
const c = @import("capi");

/// Contains the exported functions, so that tests can replace their allocator.
const implementation = @import("capi_implementation");

const Io = std.Io;
const request_count = 3;

/// Answers the requests of one connection until the client closes it.
fn serve(listener: *Io.net.Server) !void {
    const io = std.testing.io;
    const stream = try listener.accept(io);
    defer stream.close(io);

    var read_buffer: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var writer = stream.writer(io, &.{});
    while (true) {
        _ = reader.interface.takeDelimiterInclusive('\x03') catch return;
        writer.interface.writeAll("$5\r\nvalue\r\n\x03") catch return;
    }
}

fn connectTo(port: u16) ?*c.zcached_client {
    var options: c.zcached_options = undefined;
    c.zcached_options_init(&options);
    options.host = "127.0.0.1";
    options.port = port;
    options.reconnect_attempts = 0;

    return c.zcached_connect(&options);
}

fn createPipeline(client: *c.zcached_client) !*c.zcached_pipeline {
    const pipeline = c.zcached_pipeline_create(client) orelse return error.PipelineFailed;
    errdefer c.zcached_pipeline_free(pipeline);

    const request = c.zcached_request{ .command = c.ZCACHED_COMMAND_PING };
    for (0..request_count) |_| {
        try std.testing.expectEqual(
            @as(c_uint, c.ZCACHED_RESULT_OK),
            c.zcached_pipeline_add(pipeline, &request),
        );
    }

    return pipeline;
}

fn expectValues(pipeline: *const c.zcached_pipeline) !void {
    try std.testing.expectEqual(
        @as(usize, request_count),
        c.zcached_pipeline_result_count(pipeline),
    );

    for (0..request_count) |index| {
        var value: ?*const c.zcached_value = null;
        try std.testing.expectEqual(
            @as(c_uint, c.ZCACHED_RESULT_OK),
            c.zcached_pipeline_result(pipeline, index, &value),
        );

        var data: ?*const anyopaque = null;
        var length: usize = 0;
        try std.testing.expect(c.zcached_value_as_string(value, &data, &length));
        try std.testing.expectEqualStrings("value", @as([*]const u8, @ptrCast(data.?))[0..length]);
    }
}

/// Executes a pipeline whose allocation number `fail_after` fails, and returns whether
/// there were that many. The test allocator reports what the pipeline leaks.
fn executeFailing(listener: *Io.net.Server, fail_after: usize) !bool {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    const original = implementation.allocator;
    implementation.allocator = failing.allocator();
    defer implementation.allocator = original;

    const server = try std.Thread.spawn(.{}, serve, .{listener});
    defer server.join();

    const client = connectTo(listener.socket.address.ip4.port) orelse return error.ConnectFailed;
    defer c.zcached_close(client);

    const pipeline = try createPipeline(client);
    defer c.zcached_pipeline_free(pipeline);

    failing.fail_index = failing.alloc_index + fail_after;

    const result = c.zcached_pipeline_execute(pipeline);
    failing.fail_index = std.math.maxInt(usize);

    if (result == c.ZCACHED_RESULT_OK) {
        try expectValues(pipeline);
    } else {
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(@as(c_uint, c.ZCACHED_RESULT_OUT_OF_MEMORY), result);
        try std.testing.expectEqual(@as(usize, 0), c.zcached_pipeline_result_count(pipeline));
    }

    return failing.has_induced_failure;
}

test "a pipeline releases its replies wherever memory runs out" {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);

    var fail_after: usize = 0;
    while (try executeFailing(&listener, fail_after)) {
        fail_after += 1;
    }

    // At least each reply and its copy are allocated.
    try std.testing.expect(fail_after > 2 * request_count);
}

test "pipeline results outlive the client" {
    const original = implementation.allocator;
    implementation.allocator = std.testing.allocator;
    defer implementation.allocator = original;

    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);

    const server = try std.Thread.spawn(.{}, serve, .{&listener});
    defer server.join();

    const client = connectTo(listener.socket.address.ip4.port) orelse return error.ConnectFailed;
    const pipeline = createPipeline(client) catch |err| {
        c.zcached_close(client);
        return err;
    };
    defer c.zcached_pipeline_free(pipeline);

    const result = c.zcached_pipeline_execute(pipeline);
    c.zcached_close(client);

    try std.testing.expectEqual(@as(c_uint, c.ZCACHED_RESULT_OK), result);
    try expectValues(pipeline);
}
