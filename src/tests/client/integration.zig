const std = @import("std");
const c = @import("capi");
const client = @import("client");
const runtime_io = @import("runtime_io");
const ops = @import("ops.zig");

const Evented = runtime_io.Evented;
const Io = std.Io;

/// Ports chosen by the system at startup, so that parallel runs and leftover
/// servers cannot interfere with the test.
var plain_port: u16 = 0;
var tls_port: u16 = 0;

/// Returns a loopback port that was free a moment ago.
fn freePort(io: Io) !u16 {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);

    return listener.socket.address.ip4.port;
}

const TestPaths = struct {
    root: []const u8,
    config: []const u8,
    log: []const u8,
};

fn createPaths(io: Io) !TestPaths {
    const root = try std.fmt.allocPrint(
        std.heap.page_allocator,
        "./.zcached-client-integration-{d}",
        .{runtime_io.timestampNanoseconds()},
    );

    try Io.Dir.cwd().createDir(io, root, .default_dir);

    return .{
        .root = root,
        .config = try std.fmt.allocPrint(std.heap.page_allocator, "{s}/config.zon", .{root}),
        .log = try std.fmt.allocPrint(std.heap.page_allocator, "{s}/server.log", .{root}),
    };
}

fn deinitPaths(io: Io, paths: TestPaths) void {
    Io.Dir.cwd().deleteTree(io, paths.root) catch {};
    std.heap.page_allocator.free(paths.root);
    std.heap.page_allocator.free(paths.config);
    std.heap.page_allocator.free(paths.log);
}

fn createConfig(io: Io, paths: TestPaths, tls: bool) !void {
    var buffer: [2048]u8 = undefined;
    const config = if (tls)
        try std.fmt.bufPrint(
            &buffer,
            \\.{{
            \\    .address = "127.0.0.1", .port = {d}, .workers = 1,
            \\    .tls = .{{
            \\        .enabled = true,
            \\        .cert_path = "./src/tests/e2e/certificate.pem",
            \\        .key_path = "./src/tests/e2e/private_key.pem",
            \\        .verify_mode = .none,
            \\    }},
            \\    .snapshot = .{{ .path = "{s}/snapshots", .interval_secs = 0 }},
            \\    .aof = .{{ .flush_strategy = .no, .path = "{s}/aof.log" }},
            \\    .whitelist = .{{ "127.0.0.1" }},
            \\}}
        ,
            .{ tls_port, paths.root, paths.root },
        )
    else
        try std.fmt.bufPrint(
            &buffer,
            \\.{{
            \\    .address = "127.0.0.1", .port = {d}, .workers = 1,
            \\    .tls = .{{ .enabled = false }},
            \\    .snapshot = .{{ .path = "{s}/snapshots", .interval_secs = 0 }},
            \\    .aof = .{{ .flush_strategy = .no, .path = "{s}/aof.log" }},
            \\    .whitelist = .{{ "127.0.0.1" }},
            \\}}
        ,
            .{ plain_port, paths.root, paths.root },
        );

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = paths.config, .data = config });
}

/// Waits until the server accepts connections.
fn waitUntilReady(io: Io, port: u16) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const deadline = runtime_io.timestampNanoseconds() + 20 * std.time.ns_per_s;
    while (true) {
        const stream = address.connect(io, .{ .mode = .stream }) catch |err| {
            if (runtime_io.timestampNanoseconds() >= deadline) return err;

            try io.sleep(.fromMilliseconds(20), .awake);

            continue;
        };

        stream.close(io);

        return;
    }
}

fn startServer(io: Io, binary: []const u8, paths: TestPaths, port: u16) !std.process.Child {
    const argv = [_][]const u8{ binary, "--config-path", paths.config, "--log-path", paths.log };
    var process = try std.process.spawn(io, .{ .argv = &argv });
    errdefer process.kill(io);

    try waitUntilReady(io, port);

    return process;
}

fn stopServer(io: Io, process: *std.process.Child) !void {
    const pid = process.id orelse return;

    if (@import("builtin").os.tag == .windows) {
        process.kill(io);
        return;
    }

    try std.posix.kill(pid, .TERM);

    const result = try process.wait(io);
    if (result != .exited or result.exited != 0) {
        return error.ServerExitedUncleanly;
    }
}

fn testZigPlain(io: Io) !void {
    var zclient = try client.Client.connect(
        std.heap.page_allocator,
        io,
        "127.0.0.1",
        plain_port,
        null,
        .{ .reconnect_attempts = 0 },
    );
    defer zclient.deinit();

    var ping = try zclient.ping();
    defer ping.deinit();

    try std.testing.expectEqualStrings("PONG", (try ping.expectValue()).sstr);

    var set = try zclient.set("zig-client:key", .{ .str = "value" });
    defer set.deinit();

    var get = try zclient.get("zig-client:key");
    defer get.deinit();

    try std.testing.expectEqualStrings("value", (try get.expectValue()).str);

    var getex = try zclient.getEx("zig-client:key", .{ .ex = 60 });
    defer getex.deinit();

    try std.testing.expectEqualStrings("value", (try getex.expectValue()).str);

    var ttl = try zclient.ttl("zig-client:key");
    defer ttl.deinit();

    try std.testing.expect((try ttl.expectValue()).int > 0);
}

const large_pipeline_length = 100_000;
const large_value: [1024]u8 = @splat('v');

/// Neither the requests nor the replies of this pipeline fit into the socket buffers.
fn testZigLargePipeline(io: Io, port: u16, tls: client.TLSOptions) !void {
    const allocator = std.heap.c_allocator;
    var zclient = try client.Client.connect(allocator, io, "127.0.0.1", port, null, .{
        .reconnect_attempts = 0,
        .tls = tls,
    });
    defer zclient.deinit();

    var stored = try zclient.set("pipeline:key", .{ .str = &large_value });
    defer stored.deinit();

    const requests = try allocator.alloc(client.Request, large_pipeline_length);
    defer allocator.free(requests);

    @memset(requests, .{ .command = "GET", .arguments = &.{.{ .str = "pipeline:key" }} });

    // One request that exceeds the socket buffers by itself.
    const message = try allocator.alloc(u8, 4 * 1024 * 1024);
    defer allocator.free(message);

    @memset(message, 'm');
    requests[requests.len / 2] = .{ .command = "ECHO", .arguments = &.{.{ .str = message }} };

    const responses = try zclient.pipeline(requests);
    defer {
        for (responses) |*response| {
            response.deinit();
        }

        allocator.free(responses);
    }

    for (responses, 0..) |response, index| {
        const expected: []const u8 = if (index == requests.len / 2) message else &large_value;
        try std.testing.expectEqualStrings(expected, (try response.expectValue()).str);
    }

    var ping = try zclient.ping();
    defer ping.deinit();

    try std.testing.expectEqualStrings("PONG", (try ping.expectValue()).sstr);
}

fn testCLargePipeline(port: u16, tls: bool) !void {
    var options = configureC(port, tls);
    const cclient = c.zcached_connect(&options) orelse return error.CConnectFailed;
    defer c.zcached_close(cclient);

    const pipeline = c.zcached_pipeline_create(cclient) orelse return error.CPipelineFailed;
    defer c.zcached_pipeline_free(pipeline);

    const key = c.zcached_value_new_string("pipeline:key", 12) orelse return error.CValueFailed;
    defer c.zcached_value_free(key);

    const arguments = [_]?*const c.zcached_value{key};
    const request = c.zcached_request{
        .command = c.ZCACHED_COMMAND_GET,
        .arguments = &arguments,
        .argument_count = 1,
    };

    for (0..large_pipeline_length) |_| {
        try expectCResult(c.ZCACHED_RESULT_OK, c.zcached_pipeline_add(pipeline, &request));
    }

    try expectCResult(c.ZCACHED_RESULT_OK, c.zcached_pipeline_execute(pipeline));

    try std.testing.expectEqual(
        @as(usize, large_pipeline_length),
        c.zcached_pipeline_result_count(pipeline),
    );

    for (0..large_pipeline_length) |index| {
        var output: ?*const c.zcached_value = null;
        try expectCResult(c.ZCACHED_RESULT_OK, c.zcached_pipeline_result(pipeline, index, &output));
        try std.testing.expectEqual(large_value.len, c.zcached_value_length(output));
    }

    try expectCResult(c.ZCACHED_RESULT_OK, c.zcached_ping(cclient));
}

fn testZigTls(io: Io) !void {
    try std.testing.expectError(
        error.TLSProtocolError,
        client.Client.connect(
            std.heap.page_allocator,
            io,
            "127.0.0.1",
            tls_port,
            null,
            .{
                .reconnect_attempts = 0,
                .tls = .{
                    .enabled = true,
                    .verify_mode = .ca_and_host,
                    .server_name = "wrong.example",
                    .ca_path = "./src/tests/e2e/certificate.pem",
                },
            },
        ),
    );

    for ([_]?[]const u8{ null, "localhost" }) |server_name| {
        var zclient = try client.Client.connect(
            std.heap.page_allocator,
            io,
            "127.0.0.1",
            tls_port,
            null,
            .{
                .reconnect_attempts = 0,
                .tls = .{
                    .enabled = true,
                    .verify_mode = .ca_and_host,
                    .server_name = server_name,
                    .ca_path = "./src/tests/e2e/certificate.pem",
                    .cert_path = "./src/tests/e2e/certificate.pem",
                    .key_path = "./src/tests/e2e/private_key.pem",
                },
            },
        );
        defer zclient.deinit();

        var ping = try zclient.ping();
        defer ping.deinit();

        try std.testing.expectEqualStrings("PONG", (try ping.expectValue()).sstr);
    }
}

fn configureC(port: u16, tls: bool) c.zcached_options {
    var options: c.zcached_options = undefined;
    c.zcached_options_init(&options);
    options.host = "127.0.0.1";
    options.port = port;
    options.reconnect_attempts = 0;

    if (tls) {
        options.tls_enabled = true;
        options.tls_verify_mode = c.ZCACHED_TLS_VERIFY_CA_AND_HOST;
        options.tls_server_name = "localhost";
        options.tls_ca_path = "./src/tests/e2e/certificate.pem";
        options.tls_cert_path = "./src/tests/e2e/certificate.pem";
        options.tls_key_path = "./src/tests/e2e/private_key.pem";
    }

    return options;
}

fn expectCResult(expected: c_int, actual: c_uint) !void {
    try std.testing.expectEqual(@as(c_uint, @intCast(expected)), actual);
}

fn testCPlain() !void {
    var options = configureC(plain_port, false);
    const cclient = c.zcached_connect(&options) orelse return error.CConnectFailed;
    defer c.zcached_close(cclient);

    try expectCResult(c.ZCACHED_RESULT_OK, c.zcached_ping(cclient));

    const input = c.zcached_value_new_string("hello", 5) orelse return error.CValueFailed;
    defer c.zcached_value_free(input);

    try expectCResult(c.ZCACHED_RESULT_OK, c.zcached_set(cclient, "c-client:key", input));

    var output: ?*c.zcached_value = null;
    try expectCResult(c.ZCACHED_RESULT_OK, c.zcached_get(cclient, "c-client:key", &output));
    defer c.zcached_value_free(output);

    var bytes: ?*const anyopaque = null;
    var length: usize = 0;
    try std.testing.expect(c.zcached_value_as_string(output, &bytes, &length));
    try std.testing.expectEqualStrings("hello", @as([*]const u8, @ptrCast(bytes.?))[0..length]);

    var getex_output: ?*c.zcached_value = null;
    try expectCResult(
        c.ZCACHED_RESULT_OK,
        c.zcached_getex(cclient, "c-client:key", c.ZCACHED_GETEX_EX, 60, &getex_output),
    );
    defer c.zcached_value_free(getex_output);

    try std.testing.expect(c.zcached_value_as_string(getex_output, &bytes, &length));
    try std.testing.expectEqualStrings("hello", @as([*]const u8, @ptrCast(bytes.?))[0..length]);

    var ttl_output: ?*c.zcached_value = null;
    try expectCResult(c.ZCACHED_RESULT_OK, c.zcached_ttl(cclient, "c-client:key", &ttl_output));
    defer c.zcached_value_free(ttl_output);

    var ttl: i64 = 0;
    try std.testing.expect(c.zcached_value_as_integer(ttl_output, &ttl));
    try std.testing.expect(ttl > 0);

    try expectCResult(
        c.ZCACHED_RESULT_INVALID_ARGUMENT,
        c.zcached_getex(cclient, "c-client:key", 99, 0, null),
    );

    const pipeline = c.zcached_pipeline_create(cclient) orelse return error.CPipelineFailed;
    defer c.zcached_pipeline_free(pipeline);

    const request = c.zcached_request{ .command = c.ZCACHED_COMMAND_PING };
    try expectCResult(c.ZCACHED_RESULT_OK, c.zcached_pipeline_add(pipeline, &request));
    try expectCResult(c.ZCACHED_RESULT_OK, c.zcached_pipeline_execute(pipeline));
    try std.testing.expectEqual(@as(usize, 1), c.zcached_pipeline_result_count(pipeline));
}

fn testCli(io: Io) !void {
    var port_buffer: [5]u8 = undefined;
    const port = try std.fmt.bufPrint(&port_buffer, "{d}", .{plain_port});
    const argv = [_][]const u8{
        if (@import("builtin").os.tag == .windows)
            "./zig-out/bin/zcached-cli.exe"
        else
            "./zig-out/bin/zcached-cli",
        "--host",
        "127.0.0.1",
        "--port",
        port,
        "PING",
    };

    var process = try std.process.spawn(io, .{ .argv = &argv });
    const result = try process.wait(io);
    if (result != .exited or result.exited != 0) return error.CliFailed;
}

fn testCliAuthReload(io: Io, binary: []const u8, paths: TestPaths) !void {
    const auth_path = try std.fmt.allocPrint(
        std.heap.page_allocator,
        "{s}/auth.zon",
        .{paths.root},
    );
    defer std.heap.page_allocator.free(auth_path);

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = auth_path, .data =
        \\.{
        \\    .principals = .{.{
        \\        .id = "admin", .name = "admin",
        \\        .token_sha256 = "2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b",
        \\        .permissions = .{ .groups = .{ .all }, .admin = true },
        \\    }},
        \\}
    });

    const config = try std.fmt.allocPrint(
        std.heap.page_allocator,
        \\.{{
        \\    .address = "127.0.0.1", .port = {d}, .workers = 1,
        \\    .tls = .{{ .enabled = false }},
        \\    .auth = .{{ .enabled = true, .path = "{s}" }},
        \\    .snapshot = .{{ .path = "{s}/snapshots", .interval_secs = 0 }},
        \\    .aof = .{{ .flush_strategy = .no, .path = "{s}/aof.log" }},
        \\    .whitelist = .{{ "127.0.0.1" }},
        \\}}
    ,
        .{ plain_port, auth_path, paths.root, paths.root },
    );
    defer std.heap.page_allocator.free(config);

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = paths.config, .data = config });

    var server_process = try startServer(io, binary, paths, plain_port);
    defer if (server_process.id != null) server_process.kill(io);

    var port_buffer: [5]u8 = undefined;
    const port = try std.fmt.bufPrint(&port_buffer, "{d}", .{plain_port});
    const argv = [_][]const u8{
        if (@import("builtin").os.tag == .windows)
            "./zig-out/bin/zcached-cli.exe"
        else
            "./zig-out/bin/zcached-cli",
        "auth",
        "reload",
        "--host",
        "127.0.0.1",
        "--port",
        port,
        "--token",
        "secret",
    };

    var cli_process = try std.process.spawn(io, .{ .argv = &argv });
    const result = try cli_process.wait(io);
    if (result != .exited or result.exited != 0) return error.CliAuthReloadFailed;

    try stopServer(io, &server_process);
}

fn testCTls(io: Io, binary: []const u8, paths: TestPaths, process: *std.process.Child) !void {
    var options = configureC(tls_port, true);
    options.tls_server_name = "wrong.example";
    try std.testing.expect(c.zcached_connect(&options) == null);

    options.tls_server_name = "localhost";

    const cclient = c.zcached_connect(&options) orelse return error.CConnectFailed;
    defer c.zcached_close(cclient);

    options.host = null;
    options.tls_server_name = null;
    options.tls_ca_path = null;
    options.tls_cert_path = null;
    options.tls_key_path = null;
    try expectCResult(c.ZCACHED_RESULT_OK, c.zcached_ping(cclient));
    try stopServer(io, process);
    try expectCResult(c.ZCACHED_RESULT_TLS_ERROR, c.zcached_ping(cclient));
    process.* = try startServer(io, binary, paths, tls_port);
    try expectCResult(c.ZCACHED_RESULT_OK, c.zcached_ping(cclient));
    try stopServer(io, process);
}

const FaultServer = struct {
    io: Io,
    listener: Io.net.Server,
    partial_pipeline: bool,
    result: ?anyerror = null,

    fn run(self: *@This()) void {
        self.serve() catch |err| {
            self.result = err;
        };
    }

    fn serve(self: *@This()) !void {
        const stream = try self.listener.accept(self.io);
        defer stream.close(self.io);

        var buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &buffer);
        _ = try reader.interface.takeDelimiterInclusive('\x03');
        if (self.partial_pipeline) {
            _ = try reader.interface.takeDelimiterInclusive('\x03');

            var writer = stream.writer(self.io, &.{});
            try writer.interface.writeAll("+PONG\r\n\x03");
        } else {
            self.io.sleep(.fromMilliseconds(200), .awake) catch {};
        }
    }
};

fn testCFailures() !void {
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();

    const io = threaded.io();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    var server = FaultServer{
        .io = io,
        .listener = listener,
        .partial_pipeline = true,
    };

    const thread = try std.Thread.spawn(.{}, FaultServer.run, .{&server});
    var options = configureC(listener.socket.address.ip4.port, false);
    options.connect_timeout_ms = 100;
    options.read_timeout_ms = 50;
    options.reconnect_attempts = 0;

    const cclient = c.zcached_connect(&options) orelse return error.CConnectFailed;
    defer c.zcached_close(cclient);

    const pipeline = c.zcached_pipeline_create(cclient) orelse return error.CPipelineFailed;
    defer c.zcached_pipeline_free(pipeline);

    const request = c.zcached_request{ .command = c.ZCACHED_COMMAND_PING };
    try expectCResult(c.ZCACHED_RESULT_OK, c.zcached_pipeline_add(pipeline, &request));
    try expectCResult(c.ZCACHED_RESULT_OK, c.zcached_pipeline_add(pipeline, &request));

    try expectCResult(
        c.ZCACHED_RESULT_CONNECTION_CLOSED,
        c.zcached_pipeline_execute(pipeline),
    );

    try std.testing.expectEqual(@as(usize, 0), c.zcached_pipeline_result_count(pipeline));
    thread.join();
    if (server.result) |err| return err;

    var timeout_listener = try address.listen(io, .{ .reuse_address = true });
    defer timeout_listener.deinit(io);

    var timeout_server = FaultServer{
        .io = io,
        .listener = timeout_listener,
        .partial_pipeline = false,
    };

    const timeout_thread = try std.Thread.spawn(.{}, FaultServer.run, .{&timeout_server});
    options = configureC(timeout_listener.socket.address.ip4.port, false);
    options.connect_timeout_ms = 100;
    options.read_timeout_ms = 20;
    options.reconnect_attempts = 0;

    const timeout_client = c.zcached_connect(&options) orelse return error.CConnectFailed;
    defer c.zcached_close(timeout_client);

    try expectCResult(c.ZCACHED_RESULT_TIMEOUT, c.zcached_ping(timeout_client));
    timeout_thread.join();
    if (timeout_server.result) |err| return err;
}

fn testCReconnect(io: Io, binary: []const u8, paths: TestPaths) !void {
    var process = try startServer(io, binary, paths, plain_port);
    defer if (process.id != null) process.kill(io);

    var options = configureC(plain_port, false);
    const cclient = c.zcached_connect(&options) orelse return error.CConnectFailed;
    defer c.zcached_close(cclient);

    try expectCResult(c.ZCACHED_RESULT_OK, c.zcached_ping(cclient));
    try stopServer(io, &process);
    try expectCResult(c.ZCACHED_RESULT_CONNECTION_CLOSED, c.zcached_ping(cclient));
    process = try startServer(io, binary, paths, plain_port);
    try expectCResult(c.ZCACHED_RESULT_OK, c.zcached_ping(cclient));
    try stopServer(io, &process);
}

pub fn main(init: std.process.Init) !void {
    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    if (arguments.len != 3) return error.InvalidArguments;

    var threaded = std.Io.Threaded.init(
        std.heap.page_allocator,
        .{ .environ = init.minimal.environ },
    );
    defer threaded.deinit();

    runtime_io.runtime = threaded.io();

    const io = runtime_io.get();
    plain_port = try freePort(io);
    tls_port = try freePort(io);

    const paths = try createPaths(io);
    defer deinitPaths(io, paths);

    try createConfig(io, paths, false);

    var process = try startServer(io, arguments[1], paths, plain_port);
    defer if (process.id != null) process.kill(io);

    var evented: Evented = undefined;
    try evented.init(std.heap.page_allocator);
    try testZigPlain(evented.io());
    try testZigLargePipeline(evented.io(), plain_port, .{});
    evented.deinit();
    try testCPlain();
    try testCLargePipeline(plain_port, false);
    try testCli(io);
    try ops.testOnline(io, plain_port, false);
    try stopServer(io, &process);
    try testCReconnect(io, arguments[1], paths);
    try testCliAuthReload(io, arguments[1], paths);
    try ops.testOffline(io, arguments[1], paths.root);
    try ops.testDaemon(io, arguments[1], paths.root, plain_port);

    try createConfig(io, paths, true);
    process = try startServer(io, arguments[2], paths, tls_port);
    try evented.init(std.heap.page_allocator);
    try testZigTls(evented.io());

    try testZigLargePipeline(evented.io(), tls_port, .{
        .enabled = true,
        .ca_path = "./src/tests/e2e/certificate.pem",
    });

    try ops.testOnline(io, tls_port, true);
    evented.deinit();
    try testCLargePipeline(tls_port, true);
    try testCTls(io, arguments[2], paths, &process);

    try testCFailures();

    std.debug.print(
        "client integration: plaintext, TLS, reconnect, timeout, partial and large pipelines passed\n",
        .{},
    );
}
