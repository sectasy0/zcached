const std = @import("std");
const runtime_io = @import("runtime_io");

const consts = @import("consts.zig");

const server = @import("server");
const SecureStream = server.Stream.StreamT(true);
const Stream = server.Stream.StreamT(false);

var passed: usize = 0;
var failed: usize = 0;

const green = "\x1b[32m";
const red = "\x1b[31m";
const reset = "\x1b[0m";

// Converts the provided byte array representing protocol raw data to its string
// representation by replacing occurrences of "\r\n" with "\\r\\n".
fn repr(allocator: std.mem.Allocator, value: []const u8) ![]const u8 {
    const size = std.mem.replacementSize(u8, value, "\r\n", "\\r\\n");
    const output = try allocator.alloc(u8, size);
    _ = std.mem.replace(u8, value, "\r\n", "\\r\\n", output);

    return output;
}

fn readResponse(socket: anytype) ![]const u8 {
    var buffer: [1025]u8 = undefined;
    var reader = socket.reader(&buffer);
    const response = reader.interface.takeDelimiterInclusive(
        consts.EXT_CHAR,
    ) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => return err,
    };

    return std.heap.page_allocator.dupe(u8, response[0 .. response.len - 1]);
}

fn sendAndExpect(
    socket: anytype,
    command: []const u8,
    label: []const u8,
    expected: []const u8,
    reverse: bool,
) !void {
    try socket.writeAll(command);

    const response = try readResponse(socket);
    defer std.heap.page_allocator.free(response);

    const raw = try repr(std.heap.page_allocator, response);
    defer std.heap.page_allocator.free(raw);

    const is_equal = !std.mem.eql(u8, response, expected);

    if (reverse != is_equal) {
        // reverse == true → expecting NOT equal → failed if is_equal == true
        // reverse == false → expecting equal → failed if is_equal == false
        const raw_expected = try repr(std.heap.page_allocator, expected);
        defer std.heap.page_allocator.free(raw_expected);

        failed += 1;

        std.debug.print("{s}x{s}\r\n", .{ red, reset });

        std.debug.print(
            "[FAIL] {s}: got '{s}', expected {s} '{s}'\n",
            .{ label, raw, if (reverse) "not" else "", raw_expected },
        );
    } else {
        std.debug.print("{s}.{s}", .{ green, reset });
        passed += 1;
    }
}

fn send(socket: anytype, command: []const u8) ![]const u8 {
    try socket.writeAll(command);
    return readResponse(socket);
}

fn expectBytes(socket: anytype, label: []const u8, expected: []const u8) !void {
    const allocator = std.heap.page_allocator;
    const response = try allocator.alloc(u8, expected.len);
    defer allocator.free(response);

    var received: usize = 0;
    var frames: usize = 0;
    const expected_frames = std.mem.count(u8, expected, &.{consts.EXT_CHAR});
    while (received < response.len) {
        const n = try socket.read(response[received..]);
        if (n == 0) {
            failed += 1;

            std.debug.print(
                "{s}x{s}\n[FAIL] {s}: EOF after {d} of {d} bytes\n",
                .{ red, reset, label, received, expected.len },
            );

            return error.UnexpectedResponseEof;
        }

        frames += std.mem.count(u8, response[received .. received + n], &.{consts.EXT_CHAR});
        received += n;
        if (frames >= expected_frames) break;
    }

    if (received != expected.len or !std.mem.eql(u8, response, expected)) {
        failed += 1;

        std.debug.print(
            "{s}x{s}\n[FAIL] {s}: response differs ({d} bytes, expected {d})\n",
            .{ red, reset, label, received, expected.len },
        );

        return error.ResponseMismatch;
    }

    passed += 1;
    std.debug.print("{s}.{s}", .{ green, reset });
}

fn testNetworkRegressions(socket: anytype) !void {
    try socket.writeAll("*1\r\n$4\r\nPI");
    runtime_io.sleepNanoseconds(50_000_000);
    try socket.writeAll("NG\r\n\x03*1\r\n$4\r\nPING\r\n\x03");
    try expectBytes(socket, "fragmented and pipelined PING", "+PONG\r\n\x03+PONG\r\n\x03");

    const allocator = std.heap.page_allocator;
    const payload = try allocator.alloc(u8, 64 * 1024);
    defer allocator.free(payload);

    const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789";
    for (payload, 0..) |*byte, i| {
        byte.* = alphabet[i % alphabet.len];
    }

    const set_command = try std.fmt.allocPrint(
        allocator,
        "*3\r\n$3\r\nSET\r\n$8\r\nlargekey\r\n${d}\r\n{s}\r\n\x03",
        .{ payload.len, payload },
    );
    defer allocator.free(set_command);

    try socket.writeAll(set_command);
    try expectBytes(socket, "large SET", "+OK\r\n\x03");

    const expected = try std.fmt.allocPrint(
        allocator,
        "${d}\r\n{s}\r\n\x03",
        .{ payload.len, payload },
    );
    defer allocator.free(expected);

    try socket.writeAll("*2\r\n$3\r\nGET\r\n$8\r\nlargekey\r\n\x03");
    try expectBytes(socket, "large GET", expected);
}

fn runServer(tls: bool, config_path: ?[]const u8, log_path: ?[]const u8) !std.process.Child {
    const argv = [_][]const u8{
        if (tls)
            if (@import("builtin").os.tag == .windows)
                "./zig-out/bin/zcached_tls.exe"
            else
                "./zig-out/bin/zcached_tls"
        else if (@import("builtin").os.tag == .windows)
            "./zig-out/bin/zcached.exe"
        else
            "./zig-out/bin/zcached",
        "--config-path",
        config_path orelse "",
        "--log-path",
        log_path orelse "",
    };

    const server_args = if (config_path != null) &argv else argv[0..1];
    const child = if (@import("builtin").os.tag == .windows) child: {
        const executable = try std.process.executablePathAlloc(
            runtime_io.get(),
            std.heap.page_allocator,
        );
        defer std.heap.page_allocator.free(executable);

        var wrapper_args: [argv.len + 2][]const u8 = undefined;
        wrapper_args[0] = executable;
        wrapper_args[1] = "--server-wrapper";
        @memcpy(wrapper_args[2..][0..server_args.len], server_args);

        break :child try std.process.spawn(runtime_io.get(), .{
            .argv = wrapper_args[0 .. server_args.len + 2],
            .stdin = .pipe,
        });
    } else try std.process.spawn(runtime_io.get(), .{ .argv = server_args });

    // The first connection retries until the server accepts it.
    return child;
}

fn createE2EConfig(path: []const u8, tls: bool) !void {
    const io = runtime_io.get();
    var config_buf: [1536]u8 = undefined;
    const config = if (tls)
        try std.fmt.bufPrint(
            &config_buf,
            \\.{{
            \\    .address = "{s}", .port = {d}, .workers = 2,
            \\    .tls = .{{
            \\        .enabled = true,
            \\        .cert_path = "./src/tests/e2e/certificate.pem",
            \\        .key_path = "./src/tests/e2e/private_key.pem",
            \\        .verify_mode = .none,
            \\    }},
            \\    .log_network_payloads = false,
            \\    .snapshot = .{{ .path = "{s}/snapshots" }},
            \\    .aof = .{{ .flush_strategy = .no, .path = "{s}/appendonly.aof" }},
            \\    .whitelist = .{{ "{s}" }},
            \\}}
        ,
            .{ consts.HOST, consts.PORT, path, path, consts.HOST },
        )
    else
        try std.fmt.bufPrint(
            &config_buf,
            \\.{{
            \\    .address = "{s}", .port = {d}, .workers = 2,
            \\    .tls = .{{ .enabled = false }},
            \\    .log_network_payloads = false,
            \\    .snapshot = .{{ .path = "{s}/snapshots" }},
            \\    .aof = .{{ .flush_strategy = .no, .path = "{s}/appendonly.aof" }},
            \\    .whitelist = .{{ "{s}" }},
            \\}}
        ,
            .{ consts.HOST, consts.PORT, path, path, consts.HOST },
        );

    var config_path_buf: [96]u8 = undefined;
    const config_path = try std.fmt.bufPrint(&config_path_buf, "{s}/config.zon", .{path});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = config_path, .data = config });
}

pub fn connectSecure() !SecureStream {
    var socket = try connectUnsecure(SecureStream);
    errdefer socket.close();

    socket.ctx = try server.secure.upgradeClient(socket.io, socket.socket);

    return socket;
}

/// Returns a loopback port that was free a moment ago.
fn freePort() !u16 {
    const io = runtime_io.get();
    const address = try std.Io.net.IpAddress.parse(consts.HOST, 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);

    return listener.socket.address.ip4.port;
}

pub fn connectUnsecure(T: type) !T {
    const address = try std.Io.net.IpAddress.parse(consts.HOST, consts.PORT);
    const io = runtime_io.get();

    const deadline = runtime_io.timestampNanoseconds() + 10 * std.time.ns_per_s;
    while (true) {
        const connected = address.connect(io, .{ .mode = .stream }) catch |err| {
            if (err != error.ConnectionRefused or runtime_io.timestampNanoseconds() >= deadline) {
                return err;
            }

            runtime_io.sleepNanoseconds(20 * std.time.ns_per_ms);

            continue;
        };

        return .{ .io = io, .socket = connected };
    }
}

/// Connects to a server started right after another one was killed. Linux closes the
/// sockets of a killed process late, so its listener may accept a connection and reset it.
fn connectAfterCrash() !Stream {
    const deadline = runtime_io.timestampNanoseconds() + 10 * std.time.ns_per_s;
    while (true) {
        var socket = try connectUnsecure(Stream);
        if (send(&socket, encodeCommand(&.{"PING"}))) |response| {
            defer std.heap.page_allocator.free(response);

            if (std.mem.eql(u8, response, "+PONG\r\n")) return socket;

            socket.close();

            return error.ResponseMismatch;
        } else |err| {
            socket.close();
            if (runtime_io.timestampNanoseconds() >= deadline) return err;

            runtime_io.sleepNanoseconds(std.time.ns_per_ms);
        }
    }
}

fn waitForClosedPort() !void {
    const address = try std.Io.net.IpAddress.parse(consts.HOST, consts.PORT);
    const io = runtime_io.get();
    const deadline = runtime_io.timestampNanoseconds() + 10 * std.time.ns_per_s;
    while (runtime_io.timestampNanoseconds() < deadline) {
        const connected = address.connect(io, .{ .mode = .stream }) catch |err| switch (err) {
            error.ConnectionRefused => return,
            error.ConnectionResetByPeer => continue,
            else => return err,
        };

        connected.close(io);
        runtime_io.sleepNanoseconds(std.time.ns_per_ms);
    }

    return error.PortStillOpen;
}

fn stopServer(child: *std.process.Child) !std.process.Child.Term {
    const pid = child.id orelse return error.ChildAlreadyWaited;
    if (@import("builtin").os.tag == .windows) {
        try (child.stdin orelse return error.MissingServerControlPipe).writeStreamingAll(
            runtime_io.get(),
            "G",
        );
    } else {
        try std.posix.kill(pid, .TERM);
    }

    return child.wait(runtime_io.get());
}

fn cleanStop(term: std.process.Child.Term) bool {
    return term == .exited and term.exited == 0;
}

const WindowsServerWrapper = if (@import("builtin").os.tag == .windows) struct {
    const windows = std.os.windows;

    extern "kernel32" fn FreeConsole() callconv(.winapi) windows.BOOL;
    extern "kernel32" fn AllocConsole() callconv(.winapi) windows.BOOL;
    extern "kernel32" fn SetStdHandle(windows.DWORD, windows.HANDLE) callconv(.winapi) windows.BOOL;

    extern "kernel32" fn SetConsoleCtrlHandler(
        ?*const fn (windows.DWORD) callconv(.winapi) windows.BOOL,
        windows.BOOL,
    ) callconv(.winapi) windows.BOOL;

    extern "kernel32" fn GenerateConsoleCtrlEvent(
        windows.DWORD,
        windows.DWORD,
    ) callconv(.winapi) windows.BOOL;

    extern "kernel32" fn TerminateProcess(
        windows.HANDLE,
        windows.UINT,
    ) callconv(.winapi) windows.BOOL;

    extern "kernel32" fn WaitForSingleObject(
        windows.HANDLE,
        windows.DWORD,
    ) callconv(.winapi) windows.DWORD;

    extern "kernel32" fn GetExitCodeProcess(
        windows.HANDLE,
        *windows.DWORD,
    ) callconv(.winapi) windows.BOOL;

    fn handleControl(event: windows.DWORD) callconv(.winapi) windows.BOOL {
        return if (event == 1) .TRUE else .FALSE;
    }

    fn win32Failure(err: anyerror) anyerror {
        std.debug.print(
            "Windows server wrapper: {s} (Win32 error {d})\n",
            .{ @errorName(err), @backingInt(windows.GetLastError()) },
        );

        return err;
    }

    fn run(args: []const []const u8) !u8 {
        const io = runtime_io.get();
        const input = std.Io.File.stdin();
        const output = std.Io.File.stdout();
        const err_output = std.Io.File.stderr();

        // A private console prevents CTRL+BREAK from reaching the test runner.
        if (FreeConsole() == .FALSE or AllocConsole() == .FALSE) {
            return win32Failure(error.ConsoleAllocationFailed);
        }

        if (SetStdHandle(@bitCast(@as(i32, -10)), input.handle) == .FALSE or
            SetStdHandle(@bitCast(@as(i32, -11)), output.handle) == .FALSE or
            SetStdHandle(@bitCast(@as(i32, -12)), err_output.handle) == .FALSE)
        {
            return win32Failure(error.ConsoleStandardHandleFailed);
        }

        if (SetConsoleCtrlHandler(&handleControl, .TRUE) == .FALSE) {
            return win32Failure(error.ConsoleHandlerFailed);
        }

        var server_process = try std.process.spawn(io, .{ .argv = args, .stdin = .ignore });
        defer if (server_process.id != null) server_process.kill(io);

        var command: [1]u8 = undefined;
        if (try input.readStreaming(io, &.{&command}) != 1) return error.ServerControlPipeClosed;

        const handle = server_process.id orelse return error.ChildAlreadyWaited;
        switch (WaitForSingleObject(handle, 0)) {
            258 => {},
            0 => return error.ServerExitedBeforeSignal,
            else => return win32Failure(error.ServerWaitFailed),
        }

        switch (command[0]) {
            'G' => if (GenerateConsoleCtrlEvent(
                1,
                0,
            ) == .FALSE) return win32Failure(error.ServerSignalFailed),
            'K' => if (TerminateProcess(
                handle,
                125,
            ) == .FALSE) return win32Failure(error.ServerTerminationFailed),
            else => return error.InvalidServerControlCommand,
        }

        switch (WaitForSingleObject(handle, 30_000)) {
            0 => {},
            258 => return error.ServerShutdownTimedOut,
            else => return win32Failure(error.ServerWaitFailed),
        }

        var exit_code: windows.DWORD = undefined;
        if (GetExitCodeProcess(handle, &exit_code) == .FALSE) {
            return win32Failure(error.ServerExitCodeFailed);
        }

        _ = try server_process.wait(io);

        if (exit_code != if (command[0] == 'G') @as(windows.DWORD, 0) else 125) {
            std.debug.print("Server exited with Windows code {d}\n", .{exit_code});
            return error.ServerExitedUncleanly;
        }

        return 0;
    }
} else struct {};

pub fn main(init: std.process.Init) !u8 {
    if (@import("builtin").os.tag == .windows) {
        const args = try init.minimal.args.toSlice(init.arena.allocator());
        if (args.len == 3 and std.mem.eql(u8, args[1], "--check-child-systemroot")) {
            const system_root = init.environ_map.get(
                "SystemRoot",
            ) orelse return error.MissingChildSystemRoot;

            if (!std.mem.eql(u8, system_root, args[2])) return error.ChildSystemRootMismatch;

            return 0;
        }
    }

    var threaded_io = std.Io.Threaded.init(
        std.heap.page_allocator,
        .{ .environ = init.minimal.environ },
    );
    defer threaded_io.deinit();

    runtime_io.runtime = threaded_io.io();

    if (@import("builtin").os.tag == .windows) {
        const args = try init.minimal.args.toSlice(init.arena.allocator());
        if (args.len >= 3 and std.mem.eql(u8, args[1], "--server-wrapper")) {
            return WindowsServerWrapper.run(args[2..]);
        }

        const system_root = init.environ_map.get(
            "SystemRoot",
        ) orelse return error.MissingSystemRoot;

        const executable = try std.process.executablePathAlloc(
            runtime_io.get(),
            std.heap.page_allocator,
        );
        defer std.heap.page_allocator.free(executable);

        var probe = try std.process.spawn(runtime_io.get(), .{
            .argv = &.{ executable, "--check-child-systemroot", system_root },
        });

        const result = try probe.wait(runtime_io.get());
        if (result != .exited or result.exited != 0) return error.ChildEnvironmentCheckFailed;
    }

    consts.PORT = try freePort();

    const cwd = std.Io.Dir.cwd();
    var path_buf: [80]u8 = undefined;
    const path = try std.fmt.bufPrint(
        &path_buf,
        ".zcached-e2e-main-{d}",
        .{runtime_io.timestampNanoseconds()},
    );

    try cwd.createDir(runtime_io.get(), path, .default_dir);

    defer cwd.deleteTree(runtime_io.get(), path) catch |err| {
        std.debug.print("\nFailed to clean up {s}: {s}\n", .{ path, @errorName(err) });
    };

    try createE2EConfig(path, false);

    var config_path_buf: [112]u8 = undefined;
    var log_path_buf: [112]u8 = undefined;
    const config_path = try std.fmt.bufPrint(&config_path_buf, "{s}/config.zon", .{path});
    const log_path = try std.fmt.bufPrint(&log_path_buf, "{s}/server.log", .{path});
    var server_process = try runServer(false, config_path, log_path);
    errdefer if (server_process.id != null) {
        _ = stopServer(&server_process) catch |err| {
            std.debug.print("Failed to stop server: {s}\n", .{@errorName(err)});
        };
    };

    var unsecure_stream = try connectUnsecure(Stream);
    defer unsecure_stream.close();

    try runTests(&unsecure_stream);
    try testNetworkRegressions(&unsecure_stream);

    var term = try stopServer(&server_process);

    // For now it means memory leak or crash
    if (!cleanStop(term)) {
        std.process.exit(1);
    }

    try createE2EConfig(path, true);

    var secure_server_process = try runServer(true, config_path, log_path);
    errdefer if (secure_server_process.id != null) {
        _ = stopServer(&secure_server_process) catch |err| {
            std.debug.print("Failed to stop secure server: {s}\n", .{@errorName(err)});
        };
    };

    var idle_connections: [4]Stream = undefined;
    var idle_count: usize = 0;
    defer {
        for (idle_connections[0..idle_count]) |*connection| {
            connection.close();
        }
    }

    while (idle_count < idle_connections.len) : (idle_count += 1) {
        idle_connections[idle_count] = try connectUnsecure(Stream);
    }

    var secure_stream = try connectSecure();
    defer secure_stream.close();

    try runTests(&secure_stream);
    try testNetworkRegressions(&secure_stream);

    term = try stopServer(&secure_server_process);
    if (!cleanStop(term)) {
        std.process.exit(1);
    }

    try testExpiryRecovery(.snapshot);
    try testExpiryRecovery(.aof);
    try testShutdownTimeout(.snapshot);
    try testShutdownTimeout(.aof);
    try testCrashRecovery(.snapshot);
    try testCrashRecovery(.aof);
    try testAuthentication();
    try testHandshakeDeadline();

    if (@import("builtin").os.tag != .windows) {
        try testDeletedWorkingDirectory();
        try testFailedHandshakeCleanup();
        try testSessionResumption();
    }

    if (failed > 0) {
        std.debug.print(
            "\n[SUMMARY] Test suite completed: {d} passed, {d} failed.\n",
            .{ passed, failed },
        );

        return 1; // Indicate failure
    } else {
        std.debug.print(
            "\n[SUMMARY] Test suite completed successfully: all {d} tests passed.\n",
            .{passed},
        );

        return 0; // Indicate success
    }
}

fn testAuthentication() !void {
    const io = runtime_io.get();
    const cwd = std.Io.Dir.cwd();
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(
        &path_buf,
        ".zcached-e2e-auth-{d}",
        .{runtime_io.timestampNanoseconds()},
    );

    try cwd.createDir(io, path, .default_dir);

    defer cwd.deleteTree(io, path) catch |err| {
        std.debug.print("\nFailed to clean up {s}: {s}\n", .{ path, @errorName(err) });
    };

    var auth_path_buf: [128]u8 = undefined;
    const auth_path = try std.fmt.bufPrint(&auth_path_buf, "{s}/auth.zon", .{path});
    try cwd.writeFile(io, .{ .sub_path = auth_path, .data =
        \\.{
        \\    .principals = .{
        \\        .{
        \\            .id = "e2e",
        \\            .name = "e2e",
        \\            .token_sha256 = "2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b",
        \\            .permissions = .{
        \\                .groups = .{ .basic },
        \\                .read = .{ "app:" },
        \\                .write = .{ "app:" },
        \\            },
        \\        },
        \\    },
        \\}
    });

    var config_path_buf: [128]u8 = undefined;
    var log_path_buf: [128]u8 = undefined;
    const config_path = try std.fmt.bufPrint(&config_path_buf, "{s}/config.zon", .{path});
    const log_path = try std.fmt.bufPrint(&log_path_buf, "{s}/server.log", .{path});
    var config_buf: [1536]u8 = undefined;
    const config = try std.fmt.bufPrint(
        &config_buf,
        \\.{{
        \\    .address = "{s}", .port = {d}, .workers = 1,
        \\    .tls = .{{ .enabled = false }},
        \\    .auth = .{{
        \\        .enabled = true,
        \\        .path = "{s}",
        \\        .timeout_ms = 2000,
        \\        .max_attempts = 3,
        \\        .rate_window_ms = 10000,
        \\        .rate_block_ms = 10000,
        \\    }},
        \\    .snapshot = .{{ .path = "{s}/snapshots" }},
        \\    .aof = .{{ .path = "{s}/appendonly.aof" }},
        \\    .whitelist = .{{ "{s}" }},
        \\}}
    ,
        .{ consts.HOST, consts.PORT, auth_path, path, path, consts.HOST },
    );

    try cwd.writeFile(io, .{ .sub_path = config_path, .data = config });

    std.debug.print("\n[authentication] ", .{});

    var child = try runServer(false, config_path, log_path);
    defer if (child.id != null) {
        _ = stopServer(&child) catch {};
    };

    var socket = try connectUnsecure(Stream);
    defer socket.close();

    try expectCommand(&socket, &.{"PING"}, "auth required", "-NOAUTH\r\n");
    try expectCommand(&socket, &.{ "AUTH", "wrong" }, "invalid token", "-INVALID_CREDENTIALS\r\n");
    try expectCommand(&socket, &.{ "AUTH", "secret" }, "valid token", "+OK\r\n");
    try expectCommand(&socket, &.{ "SET", "app:key", "value" }, "authorized write", "+OK\r\n");
    try expectCommand(&socket, &.{ "GET", "app:key" }, "authorized read", "$5\r\nvalue\r\n");

    try expectCommand(
        &socket,
        &.{ "GET", "other:key" },
        "unauthorized prefix",
        "-NO_PERMISSION\r\n",
    );

    const term = try stopServer(&child);
    if (term != .exited or term.exited != 0) return error.ServerExitedUncleanly;
}

fn check(label: []const u8, ok: bool) void {
    if (ok) {
        passed += 1;
        std.debug.print("{s}.{s}", .{ green, reset });
    } else {
        failed += 1;
        std.debug.print("{s}x{s}\n[FAIL] {s}\n", .{ red, reset, label });
    }
}

/// A client that never starts its handshake must be gone at the authentication deadline.
fn testHandshakeDeadline() !void {
    const io = runtime_io.get();
    const cwd = std.Io.Dir.cwd();
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(
        &path_buf,
        ".zcached-e2e-tls-{d}",
        .{runtime_io.timestampNanoseconds()},
    );

    try cwd.createDir(io, path, .default_dir);
    defer cwd.deleteTree(io, path) catch {};

    var auth_buf: [128]u8 = undefined;
    var config_path_buf: [128]u8 = undefined;
    var log_buf: [128]u8 = undefined;
    const auth_path = try std.fmt.bufPrint(&auth_buf, "{s}/auth.zon", .{path});
    const config_path = try std.fmt.bufPrint(&config_path_buf, "{s}/config.zon", .{path});
    const log_path = try std.fmt.bufPrint(&log_buf, "{s}/server.log", .{path});

    try cwd.writeFile(io, .{
        .sub_path = auth_path,
        .data = ".{ .principals = .{ .{ .id = \"e2e\", .name = \"e2e\", " ++
            ".token_sha256 = \"2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b\", " ++
            ".permissions = .{ .groups = .{ .basic } } } } }",
    });

    var config_buf: [1024]u8 = undefined;
    try cwd.writeFile(io, .{ .sub_path = config_path, .data = try std.fmt.bufPrint(
        &config_buf,
        \\.{{
        \\    .address = "{s}", .port = {d}, .workers = 1,
        \\    .tls = .{{
        \\        .enabled = true,
        \\        .cert_path = "./src/tests/e2e/certificate.pem",
        \\        .key_path = "./src/tests/e2e/private_key.pem",
        \\    }},
        \\    .auth = .{{ .enabled = true, .path = "{s}", .timeout_ms = 500 }},
        \\    .network = .{{ .idle_timeout_ms = 0 }},
        \\    .snapshot = .{{ .path = "{s}/snapshots" }},
        \\    .aof = .{{ .path = "{s}/appendonly.aof" }},
        \\}}
    ,
        .{ consts.HOST, consts.PORT, auth_path, path, path },
    ) });

    std.debug.print("\n[TLS] ", .{});

    var child = try runServer(true, config_path, log_path);
    defer if (child.id != null) {
        _ = stopServer(&child) catch {};
    };

    // Wait for the server first; only the evented backend supports timed reads on Windows.
    var probe = try connectUnsecure(Stream);
    probe.close();

    var backend: runtime_io.Evented = undefined;
    try backend.init(std.heap.page_allocator);
    defer backend.deinit();

    const evented = backend.io();
    const address = try std.Io.net.IpAddress.parse(consts.HOST, consts.PORT);
    var socket: Stream = .{
        .io = evented,
        .socket = try address.connect(evented, .{ .mode = .stream }),
    };
    defer socket.close();

    var byte: [1]u8 = undefined;

    const timeout: std.Io.Timeout = .{ .deadline = std.Io.Clock.Timestamp.now(
        evented,
        .awake,
    ).addDuration(.{
        .raw = .fromMilliseconds(5000),
        .clock = .awake,
    }) };

    const closed = if (socket.readTimed(&byte, timeout)) |count|
        count == 0
    else |err|
        err == error.ConnectionResetByPeer;

    check("a TLS handshake ends at the authentication deadline", closed);
    if (!cleanStop(try stopServer(&child))) return error.ServerExitedUncleanly;
}

const openssl = @import("tls_openssl");
const tls_stream = @import("tls_stream");

const ExFree = fn (
    ?*anyopaque,
    ?*anyopaque,
    ?*anyopaque,
    c_int,
    c_long,
    ?*anyopaque,
) callconv(.c) void;

extern fn CRYPTO_get_ex_new_index(
    c_int,
    c_long,
    ?*anyopaque,
    ?*anyopaque,
    ?*anyopaque,
    ?*const ExFree,
) c_int;

extern fn SSL_get1_session(*openssl.SSL) ?*anyopaque;
extern fn SSL_set_session(*openssl.SSL, *anyopaque) c_int;
extern fn SSL_session_reused(*openssl.SSL) c_int;
extern fn SSL_set_shutdown(*openssl.SSL, c_int) void;
extern fn SSL_SESSION_free(*anyopaque) void;

var freed_sessions: std.atomic.Value(usize) = .init(0);

fn countFreedSession(
    _: ?*anyopaque,
    _: ?*anyopaque,
    _: ?*anyopaque,
    _: c_int,
    _: c_long,
    _: ?*anyopaque,
) callconv(.c) void {
    _ = freed_sessions.fetchAdd(1, .monotonic);
}

const SocketPair = struct {
    client: std.Io.net.Stream,
    server: std.Io.net.Stream,

    fn init(io: std.Io) !SocketPair {
        const address = try std.Io.net.IpAddress.parse(consts.HOST, 0);
        var listener = try address.listen(io, .{});
        defer listener.deinit(io);

        const client = try listener.socket.address.connect(io, .{ .mode = .stream });
        errdefer client.close(io);

        return .{ .client = client, .server = try listener.accept(io) };
    }

    fn close(self: SocketPair, io: std.Io) void {
        self.client.close(io);
        self.server.close(io);
    }
};

fn testFailedHandshakeCleanup() !void {
    const io = runtime_io.get();

    var context = try server.secure.Context.init(
        "./src/tests/e2e/private_key.pem",
        "./src/tests/e2e/certificate.pem",
        null,
        .none,
    );
    defer context.deinit();

    // Index class 0 is the SSL object; the callback runs whenever one is freed.
    if (CRYPTO_get_ex_new_index(0, 0, null, null, null, &countFreedSession) < 0) {
        return error.ExDataFailure;
    }

    const pair = try SocketPair.init(io);
    defer pair.close(io);

    var writer = pair.client.writer(io, &.{});
    try writer.interface.writeAll("GET / HTTP/1.1\r\n\r\n");

    const before = freed_sessions.load(.monotonic);

    if (context.upgrade(io, pair.server, .none)) |_| {
        return error.HandshakeSucceeded;
    } else |_| {}

    check("a failed TLS handshake frees its state", freed_sessions.load(.monotonic) == before + 1);
}

fn acceptOneByte(
    context: *const server.secure.Context,
    io: std.Io,
    socket: std.Io.net.Stream,
) anyerror!void {
    var stream = try context.upgrade(io, socket, .none);
    defer stream.deinit();

    _ = try stream.write(socket, "x");
}

/// Resumption with client verification fails unless the server names its session context.
fn testSessionResumption() !void {
    const io = runtime_io.get();
    const certificate = "./src/tests/e2e/certificate.pem";
    var context = try server.secure.Context.init(
        "./src/tests/e2e/private_key.pem",
        certificate,
        certificate,
        .peer,
    );
    defer context.deinit();

    const client_context = openssl.ctxNew(
        openssl.tlsClientMethod(),
    ) orelse return error.SSLContextFailure;
    defer openssl.ctxFree(client_context);

    var session: ?*anyopaque = null;
    defer if (session) |value| SSL_SESSION_free(value);

    var reused = false;
    for (0..2) |_| {
        const pair = try SocketPair.init(io);
        defer pair.close(io);

        var accepting = try io.concurrent(acceptOneByte, .{ &context, io, pair.server });
        defer accepting.cancel(io) catch {};

        var client = try tls_stream.Context.initClient(io, client_context);
        defer client.deinit();

        if (session) |value| {
            if (SSL_set_session(client.ssl, value) != 1) return error.SessionRejected;
        }

        client.handshake(pair.client, .none) catch break;

        // Session tickets arrive together with the first application data.
        var byte: [1]u8 = undefined;
        _ = client.read(pair.client, &byte, .none) catch break;
        reused = SSL_session_reused(client.ssl) == 1;

        if (session == null) {
            session = SSL_get1_session(client.ssl);
        }

        // OpenSSL discards the session of a connection that was not shut down in both directions.
        SSL_set_shutdown(client.ssl, 3);
    }

    check("TLS sessions resume when client certificates are verified", reused);
}

fn runTests(socket: anytype) !void {
    // send ping command
    try sendAndExpect(
        socket,
        "*1\r\n$4\r\nPING\r\n\x03",
        "PING",
        "+PONG\r\n",
        false,
    );

    try expectCommand(socket, &.{ "COMMAND", "COUNT" }, "COMMAND COUNT", ":29\r\n");

    try sendAndExpect(
        socket,
        comptime encodeCommand(&.{ "CLIENT", "ID" }),
        "CLIENT ID",
        ":0\r\n",
        true,
    );

    try sendAndExpect(
        socket,
        "*3\r\n$3\r\nSET\r\n$9\r\nmycounter\r\n:42\r\n\x03",
        "SET mycounter",
        "+OK\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$3\r\nGET\r\n$9\r\nmycounter\r\n\x03",
        "GET mycounter",
        ":42\r\n",
        false,
    );

    try deleteAndGet(socket);
    try flushAndGet(socket);
    try mgetAndMset(socket);

    try dbsizeAndDelete(socket);
    try save(socket);
    try sizeOf(socket);
    try rename(socket);

    try testAdditionalTypes(socket);
    try testExpiry(socket);
}

fn encodeCommand(comptime args: []const []const u8) []const u8 {
    return comptime blk: {
        var frame: []const u8 = std.fmt.comptimePrint("*{d}\r\n", .{args.len});
        for (args) |arg| {
            frame = frame ++ std.fmt.comptimePrint("${d}\r\n{s}\r\n", .{ arg.len, arg });
        }

        break :blk frame ++ "\x03";
    };
}

fn expectCommand(
    socket: anytype,
    comptime args: []const []const u8,
    label: []const u8,
    expected: []const u8,
) !void {
    try sendAndExpect(socket, encodeCommand(args), label, expected, false);
}

fn readTtl(socket: anytype, comptime key: []const u8) !i64 {
    const response = try send(socket, encodeCommand(&.{ "TTL", key }));
    defer std.heap.page_allocator.free(response);

    if (!std.mem.startsWith(u8, response, ":") or !std.mem.endsWith(u8, response, "\r\n")) {
        std.debug.print(
            "\n[FAIL] TTL {s}: expected an integer reply, got '{s}'\n",
            .{ key, response },
        );

        return error.ResponseMismatch;
    }

    return std.fmt.parseInt(i64, response[1 .. response.len - 2], 10);
}

fn expectTtlRange(socket: anytype, comptime key: []const u8, min: i64, max: i64) !void {
    const ttl = try readTtl(socket, key);
    if (ttl < min or ttl > max) {
        std.debug.print("\n[FAIL] TTL {s}: got {d}, expected {d}..{d}\n", .{ key, ttl, min, max });
        return error.ResponseMismatch;
    }

    passed += 1;
    std.debug.print("{s}.{s}", .{ green, reset });
}

fn testExpiry(socket: anytype) !void {
    try expectCommand(socket, &.{"FLUSH"}, "clear state before TTL tests", "+OK\r\n");
    try expectCommand(socket, &.{ "TTL", "src" }, "TTL missing key", ":-2\r\n");
    try expectCommand(socket, &.{ "GETEX", "src", "EX", "0" }, "GETEX missing key", "_\r\n");
    try expectCommand(socket, &.{ "SET", "getex", "value" }, "prepare GETEX key", "+OK\r\n");

    try expectCommand(
        socket,
        &.{ "GETEX", "getex", "PX", "60000" },
        "GETEX sets milliseconds",
        "$5\r\nvalue\r\n",
    );

    try expectTtlRange(socket, "getex", 55, 60);

    try expectCommand(
        socket,
        &.{ "GETEX", "getex", "EX", "0" },
        "GETEX rejects zero expiry",
        "-INVALID_EXPIRY\r\n",
    );

    try expectCommand(
        socket,
        &.{ "GETEX", "getex", "PERSIST" },
        "GETEX clears expiry",
        "$5\r\nvalue\r\n",
    );

    try expectCommand(socket, &.{ "TTL", "getex" }, "GETEX PERSIST clears TTL", ":-1\r\n");

    try expectCommand(
        socket,
        &.{ "GETEX", "getex", "PXAT", "1" },
        "GETEX past deadline returns value",
        "$5\r\nvalue\r\n",
    );

    try expectCommand(socket, &.{ "GETEX", "getex" }, "GETEX past deadline deletes key", "_\r\n");
    try expectCommand(socket, &.{ "EXPIRE", "src", "60" }, "EXPIRE missing key", ":0\r\n");
    try expectCommand(socket, &.{ "PERSIST", "src" }, "PERSIST missing key", ":0\r\n");

    try expectCommand(
        socket,
        &.{ "SET", "src", "value", "EX", "60" },
        "SET with seconds",
        "+OK\r\n",
    );

    try expectTtlRange(socket, "src", 55, 60);

    try expectCommand(
        socket,
        &.{ "SET", "src", "changed", "PX", "0" },
        "zero SET expiry is rejected",
        "-INVALID_EXPIRY\r\n",
    );

    try expectCommand(
        socket,
        &.{ "SET", "src", "changed", "EX", "9223372036854775807" },
        "overflowing SET expiry is rejected",
        "-INVALID_EXPIRY\r\n",
    );

    try expectCommand(
        socket,
        &.{ "GET", "src" },
        "rejected SET leaves the value unchanged",
        "$5\r\nvalue\r\n",
    );

    try expectTtlRange(socket, "src", 55, 60);

    try expectCommand(socket, &.{ "EXPIRE", "src", "90" }, "EXPIRE changes the deadline", ":1\r\n");
    try expectTtlRange(socket, "src", 85, 90);
    try expectCommand(socket, &.{ "COPY", "src", "target" }, "COPY with TTL", "$2\r\nOK\r\n");

    try expectCommand(
        socket,
        &.{ "COPY", "src", "target" },
        "COPY rejects an occupied target",
        "-BUSY_KEY\r\n",
    );

    try expectCommand(socket, &.{ "RENAME", "target", "moved" }, "RENAME with TTL", "+OK\r\n");
    try expectTtlRange(socket, "moved", 85, 90);

    try expectCommand(
        socket,
        &.{ "TTL", "target" },
        "TTL after RENAME removed the source",
        ":-2\r\n",
    );

    try expectCommand(socket, &.{ "PERSIST", "moved" }, "PERSIST removes expiry", ":1\r\n");
    try expectCommand(socket, &.{ "PERSIST", "moved" }, "PERSIST on a persistent key", ":0\r\n");
    try expectCommand(socket, &.{ "TTL", "moved" }, "TTL persistent key", ":-1\r\n");

    try expectCommand(
        socket,
        &.{ "SET", "src", "value" },
        "plain SET overwrites expiring key",
        "+OK\r\n",
    );

    try expectCommand(socket, &.{ "TTL", "src" }, "plain SET clears TTL", ":-1\r\n");
    try expectCommand(socket, &.{ "EXPIRE", "src", "0" }, "EXPIRE zero deletes the key", ":1\r\n");
    try expectCommand(socket, &.{ "GET", "src" }, "GET after immediate expiry", "-NOT_FOUND\r\n");
    try expectCommand(socket, &.{ "EXPIRE", "moved", "60" }, "EXPIRE before MSET", ":1\r\n");

    try expectCommand(
        socket,
        &.{ "MSET", "moved", "value" },
        "MSET overwrites expiring key",
        "+OK\r\n",
    );

    try expectCommand(socket, &.{ "TTL", "moved" }, "MSET clears TTL", ":-1\r\n");

    try expectCommand(
        socket,
        &.{ "SET", "brief", "value", "PX", "60000" },
        "SET with milliseconds",
        "+OK\r\n",
    );

    try expectTtlRange(socket, "brief", 55, 60);

    try socket.writeAll(
        comptime encodeCommand(&.{ "SET", "brief", "value", "PX", "250" }) ++
            encodeCommand(&.{"PING"}),
    );

    try expectBytes(socket, "pipelined SET PX and PING", "+OK\r\n\x03+PONG\r\n\x03");

    const timeout = runtime_io.timestampNanoseconds() + 5 * std.time.ns_per_s;
    while (true) {
        const ttl = try readTtl(socket, "brief");
        if (ttl == -2) break;

        if (ttl != 0 or runtime_io.timestampNanoseconds() >= timeout) {
            std.debug.print(
                "\n[FAIL] SET PX 250: expected a sub-second expiry, got TTL {d}\n",
                .{ttl},
            );

            return error.ResponseMismatch;
        }

        runtime_io.sleepNanoseconds(20 * std.time.ns_per_ms);
    }

    try expectCommand(socket, &.{ "GET", "brief" }, "GET hides an expired key", "-NOT_FOUND\r\n");

    try expectCommand(
        socket,
        &.{ "MGET", "brief" },
        "MGET returns null for an expired key",
        "%1\r\n$5\r\nbrief\r\n_\r\n",
    );

    try expectCommand(socket, &.{"KEYS"}, "KEYS omits expired keys", "*1\r\n$5\r\nmoved\r\n");
    try expectCommand(socket, &.{"DBSIZE"}, "DBSIZE omits expired keys", ":1\r\n");

    try expectCommand(
        socket,
        &.{ "COPY", "moved", "brief" },
        "COPY can reuse an expired destination",
        "$2\r\nOK\r\n",
    );

    try expectCommand(
        socket,
        &.{ "TTL", "brief" },
        "COPY replaces the old destination deadline",
        ":-1\r\n",
    );
}

fn testExpiryRecovery(mode: enum { snapshot, aof }) !void {
    const io = runtime_io.get();
    const cwd = std.Io.Dir.cwd();
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(
        &path_buf,
        ".zcached-e2e-{s}-{d}",
        .{ @tagName(mode), runtime_io.timestampNanoseconds() },
    );

    try cwd.createDir(io, path, .default_dir);

    defer cwd.deleteTree(io, path) catch |err| {
        std.debug.print("\nFailed to clean up {s}: {s}\n", .{ path, @errorName(err) });
    };

    var config_path_buf: [96]u8 = undefined;
    var log_path_buf: [96]u8 = undefined;
    const config_path = try std.fmt.bufPrint(&config_path_buf, "{s}/config.zon", .{path});
    const log_path = try std.fmt.bufPrint(&log_path_buf, "{s}/server.log", .{path});
    var config_buf: [1024]u8 = undefined;
    const config = try std.fmt.bufPrint(
        &config_buf,
        \\.{{
        \\    .address = "{s}", .port = {d}, .workers = 2,
        \\    .tls = .{{ .enabled = false }},
        \\    .log_network_payloads = false,
        \\    .snapshot = .{{ .path = "{s}/snapshots" }},
        \\    .aof = .{{ .flush_strategy = .{s}, .path = "{s}/appendonly.aof" }},
        \\    .whitelist = .{{ "{s}" }},
        \\}}
    ,
        .{
            consts.HOST,
            consts.PORT,
            path,
            if (mode == .aof) "always" else "no",
            path,
            consts.HOST,
        },
    );

    try cwd.writeFile(io, .{ .sub_path = config_path, .data = config });

    std.debug.print("\n[{s} restart] ", .{@tagName(mode)});

    for (0..2) |boot| {
        var child = try runServer(false, config_path, log_path);
        errdefer if (child.id != null) {
            _ = stopServer(&child) catch |err| {
                std.debug.print("Failed to stop recovery server: {s}\n", .{@errorName(err)});
            };
        };

        {
            var socket = try connectUnsecure(Stream);
            defer socket.close();

            if (boot == 0) {
                try expectCommand(
                    &socket,
                    &.{ "SET", "live", "yes" },
                    "write key before restart",
                    "+OK\r\n",
                );

                try expectCommand(
                    &socket,
                    &.{ "GETEX", "live", "EX", "60" },
                    "set deadline before restart",
                    "$3\r\nyes\r\n",
                );

                try expectCommand(
                    &socket,
                    &.{ "SET", "keep", "yes", "EX", "60" },
                    "write key to persist",
                    "+OK\r\n",
                );

                try expectCommand(
                    &socket,
                    &.{ "GETEX", "keep", "PERSIST" },
                    "persist key before restart",
                    "$3\r\nyes\r\n",
                );

                try expectCommand(
                    &socket,
                    &.{ "SET", "offline", "yes", "EX", "3" },
                    "write key that expires offline",
                    "+OK\r\n",
                );

                try expectTtlRange(&socket, "offline", 1, 3);

                if (mode == .snapshot) {
                    try expectCommand(&socket, &.{"SAVE"}, "SAVE TTL snapshot", "+OK\r\n");
                }

                if (mode == .aof) {
                    try expectCommand(
                        &socket,
                        &.{ "INCR", "count" },
                        "increment before snapshot",
                        ":1\r\n",
                    );

                    try expectCommand(&socket, &.{"SAVE"}, "save while AOF is enabled", "+OK\r\n");

                    try expectCommand(
                        &socket,
                        &.{ "INCR", "count" },
                        "increment after snapshot",
                        ":2\r\n",
                    );
                }
            } else {
                try expectCommand(
                    &socket,
                    &.{ "GET", "live" },
                    "live key survives restart",
                    "$3\r\nyes\r\n",
                );

                try expectTtlRange(&socket, "live", 1, 57);

                try expectCommand(
                    &socket,
                    &.{ "TTL", "keep" },
                    "PERSIST survives restart",
                    ":-1\r\n",
                );

                try expectCommand(
                    &socket,
                    &.{ "TTL", "offline" },
                    "offline expiry survives restart",
                    ":-2\r\n",
                );

                try expectCommand(
                    &socket,
                    &.{ "GET", "offline" },
                    "offline expiry is not resurrected",
                    "-NOT_FOUND\r\n",
                );

                if (mode == .aof) {
                    try expectCommand(
                        &socket,
                        &.{ "GET", "count" },
                        "AOF and snapshot do not duplicate increments",
                        ":2\r\n",
                    );
                }
            }
        }

        const term = try stopServer(&child);
        if (term != .exited or term.exited != 0) return error.ServerExitedUncleanly;

        if (boot == 0) {
            runtime_io.sleepNanoseconds(3 * std.time.ns_per_s);
        }
    }
}

/// The timeout cuts the final snapshot short only if the AOF holds the same data.
fn testShutdownTimeout(mode: enum { snapshot, aof }) !void {
    const io = runtime_io.get();
    const cwd = std.Io.Dir.cwd();
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(
        &path_buf,
        ".zcached-e2e-timeout-{s}-{d}",
        .{ @tagName(mode), runtime_io.timestampNanoseconds() },
    );

    try cwd.createDir(io, path, .default_dir);

    defer cwd.deleteTree(io, path) catch |err| {
        std.debug.print("\nFailed to clean up {s}: {s}\n", .{ path, @errorName(err) });
    };

    var config_path_buf: [128]u8 = undefined;
    var log_path_buf: [128]u8 = undefined;
    var snapshot_path_buf: [128]u8 = undefined;
    const config_path = try std.fmt.bufPrint(&config_path_buf, "{s}/config.zon", .{path});
    const log_path = try std.fmt.bufPrint(&log_path_buf, "{s}/server.log", .{path});
    const snapshot_path = try std.fmt.bufPrint(&snapshot_path_buf, "{s}/snapshots", .{path});
    var config_buf: [1024]u8 = undefined;
    const config = try std.fmt.bufPrint(
        &config_buf,
        \\.{{
        \\    .address = "{s}", .port = {d}, .workers = 2,
        \\    .snapshot = .{{ .path = "{s}" }},
        \\    .aof = .{{ .flush_strategy = .{s}, .path = "{s}/appendonly.aof" }},
        \\    .maintenance = .{{ .shutdown_timeout_ms = 1 }},
        \\}}
    ,
        .{ consts.HOST, consts.PORT, snapshot_path, if (mode == .aof) "everysec" else "no", path },
    );

    try cwd.writeFile(io, .{ .sub_path = config_path, .data = config });

    std.debug.print("\n[{s} shutdown timeout] ", .{@tagName(mode)});

    for (0..2) |boot| {
        var child = try runServer(false, config_path, log_path);
        errdefer if (child.id != null) child.kill(io);

        {
            var socket = try connectUnsecure(Stream);
            defer socket.close();

            if (boot == 0) {
                // Saving this much data takes longer than the timeout of 1 ms.
                const filler = try std.heap.page_allocator.alloc(u8, 8 * 1024 * 1024);
                defer std.heap.page_allocator.free(filler);

                @memset(filler, 'x');

                try socket.writeAll(std.fmt.comptimePrint(
                    "*3\r\n$3\r\nSET\r\n$6\r\nfiller\r\n${d}\r\n",
                    .{8 * 1024 * 1024},
                ));

                try socket.writeAll(filler);
                try sendAndExpect(&socket, "\r\n\x03", "write a large value", "+OK\r\n", false);

                try expectCommand(
                    &socket,
                    &.{ "SET", "last", "yes" },
                    "write before shutdown",
                    "+OK\r\n",
                );
            }

            try expectCommand(
                &socket,
                &.{ "GET", "last" },
                "write survives the timeout",
                "$3\r\nyes\r\n",
            );
        }

        const term = try stopServer(&child);
        if (term != .exited or term.exited != 0) return error.ServerExitedUncleanly;
    }

    var snapshots: usize = 0;
    var dir = try cwd.openDir(io, snapshot_path, .{ .iterate = true });
    defer dir.close(io);

    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".zcpf")) {
            snapshots += 1;
        }
    }

    try std.testing.expectEqual(mode == .snapshot, snapshots != 0);
}

/// Kills a server that is still running after `timeout`, so that a hang fails the test.
const Watchdog = struct {
    pid: std.posix.pid_t,
    timeout: std.Io.Duration,
    done: std.Io.Event = .unset,

    fn run(self: *Watchdog) void {
        self.done.waitTimeout(runtime_io.get(), .{
            .duration = .{ .raw = self.timeout, .clock = .awake },
        }) catch std.posix.kill(self.pid, .KILL) catch {};
    }
};

/// A final snapshot that cannot be written must end the server with an error, not hang it.
fn testDeletedWorkingDirectory() !void {
    const io = runtime_io.get();
    const cwd = std.Io.Dir.cwd();
    const allocator = std.heap.page_allocator;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    const path = try std.fmt.allocPrint(
        arena,
        ".zcached-e2e-cwd-{d}",
        .{runtime_io.timestampNanoseconds()},
    );

    try cwd.createDir(io, path, .default_dir);

    defer cwd.deleteTree(io, path) catch |err| {
        std.debug.print("\nFailed to clean up {s}: {s}\n", .{ path, @errorName(err) });
    };

    // The server runs elsewhere, so everything except the snapshot path is absolute.
    const root = try cwd.realPathFileAlloc(io, path, arena);
    const executable = try cwd.realPathFileAlloc(io, "./zig-out/bin/zcached", arena);
    const work_path = try std.fmt.allocPrint(arena, "{s}/work", .{root});
    const config_path = try std.fmt.allocPrint(arena, "{s}/config.zon", .{root});
    const log_path = try std.fmt.allocPrint(arena, "{s}/server.log", .{root});
    try cwd.createDir(io, work_path, .default_dir);

    try cwd.writeFile(io, .{ .sub_path = config_path, .data = try std.fmt.allocPrint(
        arena,
        \\.{{
        \\    .address = "{s}", .port = {d}, .workers = 1,
        \\    .snapshot = .{{ .path = "./persist" }},
        \\    .aof = .{{ .flush_strategy = .no }},
        \\}}
    ,
        .{ consts.HOST, consts.PORT },
    ) });

    std.debug.print("\n[deleted working directory] ", .{});

    var child = try std.process.spawn(io, .{
        .argv = &.{ executable, "--config-path", config_path, "--log-path", log_path },
        .cwd = .{ .path = work_path },
    });
    defer if (child.id != null) child.kill(io);

    {
        var socket = try connectUnsecure(Stream);
        defer socket.close();

        try expectCommand(
            &socket,
            &.{ "SET", "key", "value" },
            "write before the directory is deleted",
            "+OK\r\n",
        );
    }

    try cwd.deleteTree(io, work_path);

    var watchdog: Watchdog = .{ .pid = child.id.?, .timeout = .fromSeconds(10) };
    const thread = try std.Thread.spawn(.{}, Watchdog.run, .{&watchdog});
    const stopped = stopServer(&child);
    watchdog.done.set(io);
    thread.join();

    const term = try stopped;
    check("the server exits by itself", term == .exited);
    check("the exit status reports the lost snapshot", term == .exited and term.exited == 1);

    const log = try cwd.readFileAlloc(io, log_path, arena, .limited(1024 * 1024));
    check(
        "the log names the failed snapshot",
        std.mem.indexOf(u8, log, "shutdown snapshot failed") != null,
    );
}

fn testCrashRecovery(mode: enum { snapshot, aof }) !void {
    const io = runtime_io.get();
    const cwd = std.Io.Dir.cwd();
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(
        &path_buf,
        ".zcached-e2e-crash-{s}-{d}",
        .{ @tagName(mode), runtime_io.timestampNanoseconds() },
    );

    try cwd.createDir(io, path, .default_dir);

    defer cwd.deleteTree(io, path) catch |err| {
        std.debug.print("\nFailed to clean up {s}: {s}\n", .{ path, @errorName(err) });
    };

    var config_path_buf: [128]u8 = undefined;
    var log_path_buf: [128]u8 = undefined;
    const config_path = try std.fmt.bufPrint(&config_path_buf, "{s}/config.zon", .{path});
    const log_path = try std.fmt.bufPrint(&log_path_buf, "{s}/server.log", .{path});
    var config_buf: [1024]u8 = undefined;
    const config = try std.fmt.bufPrint(
        &config_buf,
        \\.{{
        \\    .address = "{s}", .port = {d}, .workers = 2,
        \\    .tls = .{{ .enabled = false }},
        \\    .log_network_payloads = false,
        \\    .snapshot = .{{ .path = "{s}/snapshots" }},
        \\    .aof = .{{ .flush_strategy = .{s}, .path = "{s}/appendonly.aof" }},
        \\    .whitelist = .{{ "{s}" }},
        \\}}
    ,
        .{
            consts.HOST,
            consts.PORT,
            path,
            if (mode == .aof) "always" else "no",
            path,
            consts.HOST,
        },
    );

    try cwd.writeFile(io, .{ .sub_path = config_path, .data = config });

    std.debug.print("\n[{s} crash recovery] ", .{@tagName(mode)});

    for (0..3) |boot| {
        var child = try runServer(false, config_path, log_path);
        defer if (child.id != null) {
            if (@import("builtin").os.tag == .windows) {
                _ = stopServer(&child) catch |err| {
                    std.debug.print(
                        "Failed to stop crash recovery server: {s}\n",
                        .{@errorName(err)},
                    );
                };
            } else {
                child.kill(io);
            }
        };

        {
            var socket = if (boot == 0) try connectUnsecure(Stream) else try connectAfterCrash();
            defer socket.close();

            if (boot == 0) {
                try expectCommand(
                    &socket,
                    &.{ "SET", "durable", "first" },
                    "write before crash",
                    "+OK\r\n",
                );

                if (mode == .snapshot) {
                    try expectCommand(&socket, &.{"SAVE"}, "save before crash", "+OK\r\n");
                }
            } else {
                try expectCommand(
                    &socket,
                    &.{ "GET", "durable" },
                    "restore acknowledged write",
                    "$5\r\nfirst\r\n",
                );

                try expectCommand(
                    &socket,
                    &.{ "GET", "incomplete" },
                    "ignore partial write",
                    "-NOT_FOUND\r\n",
                );

                if (boot == 1) {
                    try expectCommand(
                        &socket,
                        &.{ "SET", "after", "second" },
                        "write after recovery",
                        "+OK\r\n",
                    );

                    if (mode == .snapshot) {
                        try expectCommand(&socket, &.{"SAVE"}, "save after recovery", "+OK\r\n");
                    }
                } else {
                    try expectCommand(
                        &socket,
                        &.{ "GET", "after" },
                        "restore write after recovery",
                        "$6\r\nsecond\r\n",
                    );
                }
            }
        }

        if (@import("builtin").os.tag == .windows) {
            try (child.stdin orelse return error.MissingServerControlPipe).writeStreamingAll(
                io,
                "K",
            );

            const term = try child.wait(io);
            if (!cleanStop(term)) return error.ServerNotKilled;
        } else {
            const pid = child.id orelse return error.ChildAlreadyWaited;
            try std.posix.kill(pid, .KILL);

            const term = try child.wait(io);
            if (term != .signal or term.signal != .KILL) return error.ServerNotKilled;

            // The last server has no successor here, so its listener must be gone before the
            // next test.
            if (boot == 2) {
                try waitForClosedPort();
            }
        }

        if (boot == 0) {
            var file_path_buf: [160]u8 = undefined;

            const file_name = if (mode == .aof)
                "appendonly.aof"
            else
                "snapshots/dump_9223372036854775807.zcpf";

            const file_path = try std.fmt.bufPrint(&file_path_buf, "{s}/{s}", .{ path, file_name });

            if (mode == .aof) {
                const file = try cwd.openFile(io, file_path, .{ .mode = .read_write });
                defer file.close(io);

                // The header of the first record and a part of its command.
                var torn: [20]u8 = undefined;
                if (try file.readPositionalAll(io, &torn, 0) != torn.len) {
                    return error.UnexpectedEndOfFile;
                }

                const size = (try file.stat(io)).size;
                try io.vtable.fileSeekTo(io.userdata, file, size);
                try file.writeStreamingAll(io, &torn);
            } else {
                try cwd.writeFile(
                    io,
                    .{ .sub_path = file_path, .data = "zcpf%1\r\n:12345678\r\n$10\r\nincomplete" },
                );
            }
        }
    }
}

fn deleteAndGet(socket: anytype) !void {
    try sendAndExpect(
        socket,
        "*2\r\n$6\r\nDELETE\r\n$9\r\nmycounter\r\n\x03",
        "DELETE mycounter",
        "+OK\r\n",
        false,
    );

    // try to get deleted key
    try sendAndExpect(
        socket,
        "*2\r\n$3\r\nGET\r\n$9\r\nmycounter\r\n\x03",
        "GET mycounter after DELETE",
        "-NOT_FOUND\r\n",
        false,
    );
}

fn flushAndGet(socket: anytype) !void {
    try sendAndExpect(
        socket,
        "*3\r\n$3\r\nSET\r\n$9\r\nmycounter\r\n:42\r\n\x03",
        "SET mycounter",
        "+OK\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*1\r\n$5\r\nFLUSH\r\n\x03",
        "FLUSH",
        "+OK\r\n",
        false,
    );

    // try to get deleted key
    try sendAndExpect(
        socket,
        "*2\r\n$3\r\nGET\r\n$9\r\nmycounter\r\n\x03",
        "GET mycounter after FLUSH",
        "-NOT_FOUND\r\n",
        false,
    );
}

fn mgetAndMset(socket: anytype) !void {
    // MSET multiple keys
    try sendAndExpect(
        socket,
        "*7\r\n$4\r\nMSET\r\n$4\r\nkey1\r\n:1\r\n$4\r\nkey2\r\n:2\r\n$4\r\nkey3\r\n:3\r\n\x03",
        "MSET multiple keys",
        "+OK\r\n",
        false,
    );

    // MGET multiple keys
    try sendAndExpect(
        socket,
        "*4\r\n$4\r\nMGET\r\n$4\r\nkey1\r\n$4\r\nkey2\r\n$4\r\nkey3\r\n\x03",
        "MGET multiple keys",
        "%3\r\n$4\r\nkey1\r\n:1\r\n$4\r\nkey2\r\n:2\r\n$4\r\nkey3\r\n:3\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*5\r\n$6\r\nMSETNX\r\n$7\r\ncounter\r\n:40\r\n$7\r\nmessage\r\n$5\r\nhello\r\n\x03",
        "MSETNX new keys",
        ":1\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*5\r\n$6\r\nMSETNX\r\n$4\r\nkey1\r\n:9\r\n$11\r\nnot-created\r\n$5\r\nvalue\r\n\x03",
        "MSETNX existing key is atomic",
        ":0\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$4\r\nINCR\r\n$7\r\ncounter\r\n\x03",
        "INCR counter",
        ":41\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$4\r\nDECR\r\n$7\r\ncounter\r\n\x03",
        "DECR counter",
        ":40\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*3\r\n$6\r\nAPPEND\r\n$7\r\nmessage\r\n$6\r\n world\r\n\x03",
        "APPEND message",
        ":11\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$3\r\nGET\r\n$7\r\nmessage\r\n\x03",
        "GET appended message",
        "$11\r\nhello world\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$3\r\nGET\r\n$11\r\nnot-created\r\n\x03",
        "MSETNX did not insert another key",
        "-NOT_FOUND\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$6\r\nDELETE\r\n$7\r\ncounter\r\n\x03",
        "DELETE counter",
        "+OK\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$6\r\nDELETE\r\n$7\r\nmessage\r\n\x03",
        "DELETE message",
        "+OK\r\n",
        false,
    );
}

fn dbsizeAndDelete(socket: anytype) !void {
    // DBSIZE command
    try sendAndExpect(
        socket,
        "*1\r\n$6\r\nDBSIZE\r\n\x03",
        "DBSIZE",
        ":3\r\n",
        false,
    );

    // DELETE command
    try sendAndExpect(
        socket,
        "*2\r\n$6\r\nDELETE\r\n$4\r\nkey1\r\n\x03",
        "DELETE key1",
        "+OK\r\n",
        false,
    );

    // Check DBSIZE again
    try sendAndExpect(
        socket,
        "*1\r\n$6\r\nDBSIZE\r\n\x03",
        "DBSIZE after DELETE",
        ":2\r\n",
        false,
    );

    // ECHO
    try sendAndExpect(
        socket,
        "*2\r\n$4\r\nECHO\r\n$5\r\nHello\r\n\x03",
        "ECHO Hello",
        "$5\r\nHello\r\n",
        false,
    );
}

fn save(socket: anytype) !void {
    const save_response = try send(socket, "*1\r\n$8\r\nLASTSAVE\r\n\x03");
    defer std.heap.page_allocator.free(save_response);

    try sendAndExpect(
        socket,
        "*1\r\n$8\r\nLASTSAVE\r\n\x03",
        "LASTSAVE before SAVE",
        save_response,
        false,
    );

    // set something
    try sendAndExpect(
        socket,
        "*3\r\n$3\r\nSET\r\n$9\r\nmycounter\r\n:42\r\n\x03",
        "SET mycounter before SAVE",
        "+OK\r\n",
        false,
    );

    runtime_io.sleepNanoseconds(1000000000); // Wait for a second to ensure LASTSAVE changes

    // SAVE command
    try sendAndExpect(
        socket,
        "*1\r\n$4\r\nSAVE\r\n\x03",
        "SAVE",
        "+OK\r\n",
        false,
    );

    // Check LASTSAVE
    try sendAndExpect(
        socket,
        "*1\r\n$8\r\nLASTSAVE\r\n\x03",
        "LASTSAVE different after SAVE",
        save_response,
        true,
    );

    const before_async = try send(socket, "*1\r\n$8\r\nLASTSAVE\r\n\x03");
    defer std.heap.page_allocator.free(before_async);

    runtime_io.sleepNanoseconds(std.time.ns_per_s);

    try sendAndExpect(
        socket,
        "*1\r\n$5\r\nASAVE\r\n\x03",
        "ASAVE accepted",
        "+OK\r\n",
        false,
    );

    const deadline = runtime_io.timestampNanoseconds() + 5 * std.time.ns_per_s;
    while (runtime_io.timestampNanoseconds() < deadline) {
        const current = try send(socket, "*1\r\n$8\r\nLASTSAVE\r\n\x03");
        defer std.heap.page_allocator.free(current);

        if (!std.mem.eql(u8, current, before_async)) {
            passed += 1;
            break;
        }

        runtime_io.sleepNanoseconds(20 * std.time.ns_per_ms);
    } else {
        failed += 1;
        return error.ResponseMismatch;
    }
}

fn sizeOf(socket: anytype) !void {
    // SET some keys to test SIZEOF
    try sendAndExpect(
        socket,
        "*3\r\n$3\r\nSET\r\n$4\r\nkey1\r\n:42\r\n\x03",
        "SET key1",
        "+OK\r\n",
        false,
    );

    // SIZEOF command
    try sendAndExpect(
        socket,
        "*2\r\n$6\r\nSIZEOF\r\n$4\r\nkey1\r\n\x03",
        "SIZEOF key1",
        ":8\r\n",
        false,
    );

    // Check SIZEOF for a non-existing key
    try sendAndExpect(
        socket,
        "*2\r\n$6\r\nSIZEOF\r\n$11\r\nnonexistent\r\n\x03",
        "SIZEOF nonexistent",
        "-NOT_FOUND\r\n",
        false,
    );
}

fn rename(socket: anytype) !void {
    // RENAME command
    try sendAndExpect(
        socket,
        "*3\r\n$6\r\nRENAME\r\n$4\r\nkey1\r\n$7\r\nnewkey1\r\n\x03",
        "RENAME key1 to newkey1",
        "+OK\r\n",
        false,
    );

    // Check if the key was renamed
    try sendAndExpect(
        socket,
        "*2\r\n$3\r\nGET\r\n$7\r\nnewkey1\r\n\x03",
        "GET newkey1 after RENAME",
        ":42\r\n",
        false,
    );

    // Check if the old key no longer exists
    try sendAndExpect(
        socket,
        "*2\r\n$3\r\nGET\r\n$4\r\nkey1\r\n\x03",
        "GET key1 after RENAME",
        "-NOT_FOUND\r\n",
        false,
    );
}

fn copy(socket: anytype) !void {
    // COPY command
    try sendAndExpect(
        socket,
        "*3\r\n$4\r\nCOPY\r\n$4\r\nkey1\r\n$7\r\nnewkey1\r\n\x03",
        "COPY key1 to newkey1",
        "+OK\r\n",
        false,
    );

    // Check if the new key exists
    try sendAndExpect(
        socket,
        "*2\r\n$3\r\nGET\r\n$7\r\nnewkey1\r\n\x03",
        "GET newkey1 after COPY",
        ":42\r\n",
        false,
    );
}

fn testAdditionalTypes(socket: anytype) !void {
    // Float test
    try sendAndExpect(
        socket,
        "*3\r\n$3\r\nSET\r\n$5\r\nfloat\r\n,3.1415\r\n\x03",
        "SET float",
        "+OK\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$3\r\nGET\r\n$5\r\nfloat\r\n\x03",
        "GET float",
        ",3.1415\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$6\r\nSIZEOF\r\n$5\r\nfloat\r\n\x03",
        "GET float SIZEOF",
        ":8\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$6\r\nDELETE\r\n$5\r\nfloat\r\n\x03",
        "DELETE float",
        "+OK\r\n",
        false,
    );

    // Boolean test: true
    try sendAndExpect(
        socket,
        "*3\r\n$3\r\nSET\r\n$4\r\nbool\r\n#t\r\n\x03",
        "SET bool true",
        "+OK\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$3\r\nGET\r\n$4\r\nbool\r\n\x03",
        "GET bool",
        "#t\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$6\r\nSIZEOF\r\n$4\r\nbool\r\n\x03",
        "GET bool SIZEOF",
        ":1\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$6\r\nDELETE\r\n$4\r\nbool\r\n\x03",
        "DELETE bool",
        "+OK\r\n",
        false,
    );

    // Null test
    try sendAndExpect(
        socket,
        "*3\r\n$3\r\nSET\r\n$7\r\nnullkey\r\n_\r\n\x03",
        "SET null",
        "+OK\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$3\r\nGET\r\n$7\r\nnullkey\r\n\x03",
        "GET nullkey",
        "_\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$6\r\nSIZEOF\r\n$7\r\nnullkey\r\n\x03",
        "GET nullkey SIZEOF",
        ":0\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$6\r\nDELETE\r\n$7\r\nnullkey\r\n\x03",
        "DELETE nullkey",
        "+OK\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$3\r\nGET\r\n$7\r\nnullkey\r\n\x03",
        "GET nullkey after DELETE",
        "-NOT_FOUND\r\n",
        false,
    );

    // Array test
    try sendAndExpect(
        socket,
        "*3\r\n$3\r\nSET\r\n$5\r\narray\r\n*1\r\n$4\r\nitem\r\n\x03",
        "SET array",
        "+OK\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$3\r\nGET\r\n$5\r\narray\r\n\x03",
        "GET array",
        "*1\r\n$4\r\nitem\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$6\r\nSIZEOF\r\n$5\r\narray\r\n\x03",
        "GET array SIZEOF",
        ":1\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$6\r\nDELETE\r\n$5\r\narray\r\n\x03",
        "DELETE array",
        "+OK\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$3\r\nGET\r\n$5\r\narray\r\n\x03",
        "GET array after DELETE",
        "-NOT_FOUND\r\n",
        false,
    );

    // Map test
    try sendAndExpect(
        socket,
        "*3\r\n$3\r\nSET\r\n$3\r\nmap\r\n%2\r\n$4\r\nkey1\r\n$6\r\nvalue1\r\n$4\r\nkey2\r\n$6\r\nvalue2\r\n\x03",
        "SET map",
        "+OK\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$3\r\nGET\r\n$3\r\nmap\r\n\x03",
        "GET map",
        "%2\r\n$4\r\nkey1\r\n$6\r\nvalue1\r\n$4\r\nkey2\r\n$6\r\nvalue2\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$6\r\nSIZEOF\r\n$3\r\nmap\r\n\x03",
        "GET map SIZEOF",
        ":2\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$6\r\nDELETE\r\n$3\r\nmap\r\n\x03",
        "DELETE map",
        "+OK\r\n",
        false,
    );

    try sendAndExpect(
        socket,
        "*2\r\n$3\r\nGET\r\n$3\r\nmap\r\n\x03",
        "GET map after DELETE",
        "-NOT_FOUND\r\n",
        false,
    );
}
