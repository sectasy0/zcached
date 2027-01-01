//! Runs the installed server and `zcached-cli` as an operator does and checks
//! exit statuses, output streams, and daemon startup.

const std = @import("std");
const builtin = @import("builtin");
const runtime_io = @import("runtime_io");
const Io = std.Io;

const cli = if (builtin.os.tag == .windows)
    "./zig-out/bin/zcached-cli.exe"
else
    "./zig-out/bin/zcached-cli";

const token = "integration-token-0123456789";

const Expected = struct {
    status: u8 = 0,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
};

/// Runs a program and checks its status and that each stream contains the expected text.
/// An empty expectation for standard output requires it to be empty.
fn expectRun(
    io: Io,
    argv: []const []const u8,
    environ: ?*const std.process.Environ.Map,
    expected: Expected,
) !void {
    const allocator = std.heap.page_allocator;
    const result = try std.process.run(allocator, io, .{
        .argv = argv,
        .environ_map = environ,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    const passed = result.term == .exited and result.term.exited == expected.status and
        std.mem.indexOf(u8, result.stderr, expected.stderr) != null and
        if (expected.stdout.len == 0)
            result.stdout.len == 0
        else
            std.mem.indexOf(u8, result.stdout, expected.stdout) != null;

    if (passed) return;

    std.debug.print("command failed the expectation:", .{});

    for (argv) |argument| {
        std.debug.print(" {s}", .{argument});
    }

    std.debug.print(
        "\n{any}\nstdout: {s}\nstderr: {s}\n",
        .{ result.term, result.stdout, result.stderr },
    );

    return error.UnexpectedCommandResult;
}

/// Checks everything that needs no running server.
pub fn testOffline(io: Io, server: []const u8, root: []const u8) !void {
    const allocator = std.heap.page_allocator;
    const missing = try std.fmt.allocPrint(allocator, "{s}/missing/zcached.conf.zon", .{root});
    const malformed = try std.fmt.allocPrint(allocator, "{s}/malformed.zon", .{root});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = malformed, .data = "garbage" });

    // Help and version must not depend on a usable configuration.
    try expectRun(
        io,
        &.{ server, "--config-path", malformed, "--help" },
        null,
        .{ .stdout = "--config-path" },
    );

    try expectRun(
        io,
        &.{ server, "-c", malformed, "--version" },
        null,
        .{ .stdout = "zcached 1." },
    );

    try expectRun(
        io,
        &.{ server, "--bogus" },
        null,
        .{ .status = 2, .stderr = "unknown option: --bogus" },
    );

    try expectRun(
        io,
        &.{ server, "--config" },
        null,
        .{ .status = 2, .stderr = "requires a value: --config" },
    );

    try expectRun(
        io,
        &.{ server, "--config", missing },
        null,
        .{ .status = 1, .stderr = "FileNotFound" },
    );

    try expectRun(
        io,
        &.{ server, "--config-path", malformed },
        null,
        .{ .status = 1, .stderr = "ParseZon" },
    );

    try expectRun(io, &.{ cli, "--help" }, null, .{ .stdout = "--server-name" });
    try expectRun(io, &.{cli}, null, .{ .status = 2, .stderr = "Usage:" });

    try expectRun(
        io,
        &.{ cli, "--bogus", "PING" },
        null,
        .{ .status = 2, .stderr = "unknown option" },
    );

    try expectRun(
        io,
        &.{ cli, "--tls", "PING" },
        null,
        .{ .status = 2, .stderr = "--tls requires --ca" },
    );

    try expectRun(io, &.{ cli, "token", "generate", "--hash" }, null, .{ .stdout = "\nsha256=" });

    const auth = try std.fmt.allocPrint(allocator, "{s}/created-auth.zon", .{root});
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();

    try environ.put("ZCACHED_CLI_TOKEN", token);

    try expectRun(
        io,
        &.{ cli, "auth", "add", "--file", auth, "--id", "app", "--groups", "basic" },
        &environ,
        .{},
    );

    try expectRun(
        io,
        &.{ cli, "auth", "list", "--file", auth },
        null,
        .{ .stdout = "app\tapp\tadmin=false\n" },
    );

    try expectRun(
        io,
        &.{ cli, "auth", "rotate", "--file", auth, "--id", "app", "--token", "short" },
        null,
        .{ .status = 2, .stderr = "at least 16" },
    );
}

/// Checks replies, error replies, and TLS options against a running server.
pub fn testOnline(io: Io, port: u16, tls: bool) !void {
    var buffer: [5]u8 = undefined;
    const port_text = try std.fmt.bufPrint(&buffer, "{d}", .{port});
    const connection: []const []const u8 = if (tls)
        &.{
            cli,
            "--port",
            port_text,
            "--ca",
            "./src/tests/e2e/certificate.pem",
            "--server-name",
            "localhost",
        }
    else
        &.{ cli, "--port", port_text };

    var argv: std.array_list.Managed([]const u8) = .init(std.heap.page_allocator);
    defer argv.deinit();

    for ([_]struct { command: []const []const u8, expected: Expected }{
        .{ .command = &.{"PING"}, .expected = .{ .stdout = "+PONG" } },
        .{
            .command = &.{ "GET", "no-such-key" },
            .expected = .{ .status = 1, .stderr = "NOT_FOUND" },
        },
    }) |case| {
        argv.clearRetainingCapacity();
        try argv.appendSlice(connection);
        try argv.appendSlice(case.command);
        try expectRun(io, argv.items, null, case.expected);
    }

    // The certificate is checked, not merely accepted.
    if (tls) {
        try expectRun(
            io,
            &.{
                cli,
                "--port",
                port_text,
                "--ca",
                "./src/tests/e2e/certificate.pem",
                "--server-name",
                "wrong.example",
                "PING",
            },
            null,
            .{ .status = 1, .stderr = "TLS" },
        );
    }
}

/// Starts daemons whose relative paths only work in the configured working directory.
pub fn testDaemon(io: Io, server: []const u8, root: []const u8, port: u16) !void {
    if (builtin.os.tag == .windows) return;

    const allocator = std.heap.page_allocator;
    const work = try std.fmt.allocPrint(allocator, "{s}/work", .{root});
    const config = try std.fmt.allocPrint(allocator, "{s}/daemon.zon", .{root});
    const pid_path = try std.fmt.allocPrint(allocator, "{s}/daemon.pid", .{root});
    const log_path = try std.fmt.allocPrint(allocator, "{s}/daemon.log", .{root});
    try Io.Dir.cwd().createDir(io, work, .default_dir);

    var port_buffer: [5]u8 = undefined;

    const argv = [_][]const u8{
        server,
        "--config-path",
        config,
        "--pid",
        pid_path,
        "--log-path",
        log_path,
        "--daemon",
    };

    // Whatever goes wrong below, no detached server may outlive the test.
    defer killDaemon(io, pid_path);

    // Startup fails after the process has detached; the launcher must still report it.
    try writeDaemonConfig(io, config, port, work, ".");
    try expectRun(io, &argv, null, .{ .status = 1 });

    try writeDaemonConfig(io, config, port, work, "journal.aof");
    try expectRun(io, &argv, null, .{});

    const pid = try readPid(io, pid_path);

    // The launcher returned, so the server must already accept connections.
    try expectRun(
        io,
        &.{ cli, "--port", try std.fmt.bufPrint(&port_buffer, "{d}", .{port}), "PING" },
        null,
        .{ .stdout = "+PONG" },
    );

    try Io.Dir.cwd().access(io, try std.fmt.allocPrint(allocator, "{s}/journal.aof", .{work}), .{});
    try Io.Dir.cwd().access(io, log_path, .{});

    // A second instance must fail and leave the running one's PID in place.
    try expectRun(io, &argv, null, .{ .status = 1, .stderr = "AlreadyRunning" });
    try std.testing.expectEqual(pid, try readPid(io, pid_path));

    try std.posix.kill(pid, .TERM);

    for (0..500) |_| {
        std.posix.kill(pid, @fromBackingInt(0)) catch return;
        try io.sleep(.fromMilliseconds(20), .awake);
    }

    return error.DaemonDidNotStop;
}

/// Kills the daemon that holds the PID file. Without the lock, the recorded PID is stale.
fn killDaemon(io: Io, pid_path: []const u8) void {
    const file = Io.Dir.cwd().openFile(io, pid_path, .{}) catch return;
    defer file.close(io);

    if (file.tryLock(io, .exclusive) catch return) return;

    const pid = readPid(io, pid_path) catch return;
    std.posix.kill(pid, .KILL) catch {};
}

fn writeDaemonConfig(
    io: Io,
    path: []const u8,
    port: u16,
    work: []const u8,
    journal: []const u8,
) !void {
    const text = try std.fmt.allocPrint(
        std.heap.page_allocator,
        \\.{{
        \\    .address = "127.0.0.1", .port = {d}, .workers = 1,
        \\    .snapshot = .{{ .path = "snapshots" }},
        \\    .aof = .{{ .path = "{s}" }},
        \\    .daemon = .{{ .working_directory = "{s}" }},
        \\    .whitelist = .{{ "127.0.0.1" }},
        \\}}
    ,
        .{ port, journal, work },
    );

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });
}

fn readPid(io: Io, path: []const u8) !std.posix.pid_t {
    var buffer: [32]u8 = undefined;
    return std.fmt.parseInt(std.posix.pid_t, try Io.Dir.cwd().readFile(io, path, &buffer), 10);
}
