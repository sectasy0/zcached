const std = @import("std");
const c = @import("capi");

test "C ABI initializes versioned options and exposes scalar values" {
    try std.testing.expectEqual(@as(u32, c.ZCACHED_ABI_VERSION), c.zcached_client_abi_version());

    var options: c.zcached_options = undefined;
    c.zcached_options_init(&options);
    try std.testing.expectEqual(@as(usize, @sizeOf(c.zcached_options)), options.struct_size);
    try std.testing.expectEqual(@as(u32, c.ZCACHED_ABI_VERSION), options.abi_version);
    try std.testing.expectEqual(@as(u16, 7556), options.port);

    const integer = c.zcached_value_new_integer(42) orelse return error.ValueAllocationFailed;
    defer c.zcached_value_free(integer);

    var result: i64 = 0;
    try std.testing.expect(c.zcached_value_as_integer(integer, &result));
    try std.testing.expectEqual(@as(i64, 42), result);

    try std.testing.expectEqual(
        @as(c_uint, c.ZCACHED_VALUE_INTEGER),
        c.zcached_value_type(integer),
    );

    const string = c.zcached_value_new_string("hello", 5) orelse return error.ValueAllocationFailed;
    defer c.zcached_value_free(string);

    var data: ?*const anyopaque = null;
    var length: usize = 0;
    try std.testing.expect(c.zcached_value_as_string(string, &data, &length));
    try std.testing.expectEqual(@as(usize, 5), length);
    try std.testing.expectEqualStrings("hello", @as([*]const u8, @ptrCast(data.?))[0..length]);
}

test "C ABI compound values copy and release nested data" {
    const first = c.zcached_value_new_string("first", 5) orelse return error.ValueAllocationFailed;
    defer c.zcached_value_free(first);

    const second = c.zcached_value_new_boolean(true) orelse return error.ValueAllocationFailed;
    defer c.zcached_value_free(second);

    const items = [_]?*const c.zcached_value{ first, second };
    const array = c.zcached_value_new_array(&items, items.len) orelse
        return error.ValueAllocationFailed;
    defer c.zcached_value_free(array);

    try std.testing.expectEqual(@as(usize, 2), c.zcached_value_length(array));

    var copy: ?*c.zcached_value = null;
    try std.testing.expect(c.zcached_value_array_at(array, 1, &copy));
    defer c.zcached_value_free(copy);

    var boolean = false;
    try std.testing.expect(c.zcached_value_as_boolean(copy, &boolean));
    try std.testing.expect(boolean);
}

test "C ABI exports a convenience function for every public command" {
    const symbols = [_]usize{
        @intFromPtr(&c.zcached_ping),
        @intFromPtr(&c.zcached_auth),
        @intFromPtr(&c.zcached_auth_reload),
        @intFromPtr(&c.zcached_info),
        @intFromPtr(&c.zcached_commands),
        @intFromPtr(&c.zcached_command_count),
        @intFromPtr(&c.zcached_client_list),
        @intFromPtr(&c.zcached_client_id),
        @intFromPtr(&c.zcached_get),
        @intFromPtr(&c.zcached_getex),
        @intFromPtr(&c.zcached_set),
        @intFromPtr(&c.zcached_set_ex),
        @intFromPtr(&c.zcached_set_px),
        @intFromPtr(&c.zcached_gset),
        @intFromPtr(&c.zcached_expire),
        @intFromPtr(&c.zcached_ttl),
        @intFromPtr(&c.zcached_persist),
        @intFromPtr(&c.zcached_delete),
        @intFromPtr(&c.zcached_flush),
        @intFromPtr(&c.zcached_mget),
        @intFromPtr(&c.zcached_mset),
        @intFromPtr(&c.zcached_msetnx),
        @intFromPtr(&c.zcached_incr),
        @intFromPtr(&c.zcached_decr),
        @intFromPtr(&c.zcached_append),
        @intFromPtr(&c.zcached_dbsize),
        @intFromPtr(&c.zcached_save),
        @intFromPtr(&c.zcached_asave),
        @intFromPtr(&c.zcached_keys),
        @intFromPtr(&c.zcached_lastsave),
        @intFromPtr(&c.zcached_sizeof),
        @intFromPtr(&c.zcached_rename),
        @intFromPtr(&c.zcached_echo),
        @intFromPtr(&c.zcached_copy),
        @intFromPtr(&c.zcached_execute),
    };

    for (symbols) |symbol| {
        try std.testing.expect(symbol != 0);
    }
}

const Io = std.Io;
const is_windows = @import("builtin").os.tag == .windows;

fn connectTo(port: u16) ?*c.zcached_client {
    var options: c.zcached_options = undefined;
    c.zcached_options_init(&options);
    options.host = "127.0.0.1";
    options.port = port;
    options.reconnect_attempts = 0;

    return c.zcached_connect(&options);
}

fn listen() !Io.net.Server {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    return address.listen(std.testing.io, .{});
}

/// Returns the lowest unused descriptor.
fn nextDescriptor() !c_int {
    const descriptor = std.c.dup(0);
    if (descriptor < 0) return error.DuplicateFailed;

    _ = std.c.close(descriptor);

    return descriptor;
}

test "failed connects release their descriptors" {
    if (is_windows) return error.SkipZigTest;

    var listener = try listen();
    const port = listener.socket.address.ip4.port;
    listener.deinit(std.testing.io);

    const before = try nextDescriptor();

    for (0..20) |_| {
        try std.testing.expect(connectTo(port) == null);
    }

    try std.testing.expectEqual(before, try nextDescriptor());
}

test "calls from another thread fail at once and another thread may close" {
    var listener = try listen();
    defer listener.deinit(std.testing.io);

    const client = connectTo(listener.socket.address.ip4.port) orelse return error.ConnectFailed;
    const pipeline = c.zcached_pipeline_create(client) orelse return error.PipelineFailed;
    const request = c.zcached_request{ .command = c.ZCACHED_COMMAND_PING };
    try std.testing.expectEqual(
        @as(c_uint, c.ZCACHED_RESULT_OK),
        c.zcached_pipeline_add(pipeline, &request),
    );

    const Foreign = struct {
        results: [5]c_uint = undefined,
        created: ?*c.zcached_pipeline = null,
        message: [*c]const u8 = null,

        fn run(
            self: *@This(),
            handle: *c.zcached_client,
            queued: *c.zcached_pipeline,
            item: *const c.zcached_request,
        ) void {
            var output: ?*c.zcached_value = null;
            self.results = .{
                c.zcached_ping(handle),
                c.zcached_get(handle, "key", &output),
                c.zcached_execute(handle, c.ZCACHED_COMMAND_PING, null, 0, &output),
                c.zcached_pipeline_add(queued, item),
                c.zcached_pipeline_execute(queued),
            };

            self.created = c.zcached_pipeline_create(handle);
            self.message = c.zcached_last_error(handle);
            c.zcached_pipeline_free(queued);
            c.zcached_close(handle);
        }
    };

    var foreign: Foreign = .{};
    const thread = try std.Thread.spawn(
        .{},
        Foreign.run,
        .{ &foreign, client, pipeline, &request },
    );

    thread.join();

    for (foreign.results) |result| {
        try std.testing.expectEqual(@as(c_uint, c.ZCACHED_RESULT_WRONG_THREAD), result);
    }

    try std.testing.expect(foreign.created == null);
    try std.testing.expectEqualStrings("WrongThread", std.mem.span(foreign.message));
}

const HostSignals = struct {
    var received: std.atomic.Value(usize) = .init(0);

    fn handle(_: std.posix.SIG) callconv(.c) void {
        _ = received.fetchAdd(1, .monotonic);
    }

    fn expectInstalled() !void {
        for ([_]std.posix.SIG{ .PIPE, .IO }) |signal| {
            var current: std.posix.Sigaction = undefined;
            std.posix.sigaction(signal, null, &current);
            try std.testing.expect(current.handler.handler == &handle);
        }
    }
};

test "clients keep the host's signal handlers and never raise SIGPIPE" {
    if (is_windows) return error.SkipZigTest;

    const io = std.testing.io;
    var listener = try listen();
    defer listener.deinit(io);

    const port = listener.socket.address.ip4.port;

    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = HostSignals.handle },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };

    var previous: [2]std.posix.Sigaction = undefined;
    std.posix.sigaction(.PIPE, &action, &previous[0]);
    defer std.posix.sigaction(.PIPE, &previous[0], null);

    std.posix.sigaction(.IO, &action, &previous[1]);
    defer std.posix.sigaction(.IO, &previous[1], null);

    const first = connectTo(port) orelse return error.ConnectFailed;
    const second = connectTo(port) orelse return error.ConnectFailed;
    try HostSignals.expectInstalled();

    // A pipeline to a closed peer keeps writing until the kernel rejects it.
    for (0..2) |_| {
        const peer = try listener.accept(io);
        peer.close(io);
    }

    const value = c.zcached_value_new_string(
        &@as([64 * 1024]u8, @splat('v')),
        64 * 1024,
    ) orelse return error.ValueAllocationFailed;
    defer c.zcached_value_free(value);

    const pipeline = c.zcached_pipeline_create(first) orelse return error.PipelineFailed;
    defer c.zcached_pipeline_free(pipeline);

    const arguments = [_]?*const c.zcached_value{value};
    const request = c.zcached_request{
        .command = c.ZCACHED_COMMAND_ECHO,
        .arguments = &arguments,
        .argument_count = 1,
    };

    for (0..32) |_| {
        try std.testing.expectEqual(
            @as(c_uint, c.ZCACHED_RESULT_OK),
            c.zcached_pipeline_add(pipeline, &request),
        );
    }

    try std.testing.expect(c.zcached_pipeline_execute(pipeline) != c.ZCACHED_RESULT_OK);

    c.zcached_close(first);
    c.zcached_close(second);
    try HostSignals.expectInstalled();
    try std.testing.expectEqual(@as(usize, 0), HostSignals.received.load(.monotonic));
}
