const std = @import("std");
const fs = @import("fs");
const runtime_io = @import("runtime_io");

const Address = @import("../../server/network/address.zig").Address;
const Auth = @import("../../server/auth.zig");
const auth_limiter = @import("../../server/auth_limiter.zig");
const AuthConfig = @import("../../server/config.zig").AuthConfig;
const Connection = @import("../../server/network/connection.zig");
const Processor = @import("../../server/processing/requests.zig");
const ZType = @import("../../protocol/types.zig").ZType;
const fixtures = @import("../fixtures.zig");

const secret_hash = "2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b";

/// A processor and one connection to a server with one principal, whose token is `secret`.
const AuthFixture = struct {
    base: fixtures.ContextFixture,
    connection: Connection,
    processor: Processor,
    path_buffer: [64]u8,
    log_buffer: [64]u8,

    fn init(self: *AuthFixture, comptime permissions: []const u8) !void {
        const allocator = std.testing.allocator;
        try fs.cwd().makePath("./tmp");

        const stamp = runtime_io.timestampNanoseconds();
        const path = try std.fmt.bufPrint(&self.path_buffer, "./tmp/acl-{d}.zon", .{stamp});
        try writeFile(
            path,
            ".{ .principals = .{ .{ .id = \"app\", .name = \"app\", .token_sha256 = \"" ++
                secret_hash ++ "\", .permissions = " ++ permissions ++ " } } }",
        );

        self.base = try .init();
        self.base.config.auth.enabled = true;
        self.base.auth.deinit();

        if (self.base.config.auth.path) |previous| {
            allocator.free(previous);
        }

        self.base.config.auth.path = try allocator.dupe(u8, path);
        self.base.auth = try .init(allocator, self.base.config.auth);
        try self.base.create_memory();
        self.base.logger.deinit();

        const log_path = try std.fmt.bufPrint(&self.log_buffer, "./tmp/acl-{d}.log", .{stamp});
        self.base.logger = try .init(allocator, log_path, false);
        self.connection = (try fixtures.ConnectionFixture.init(allocator)).connection;
        self.processor = try .init(allocator, self.base.context());
    }

    fn deinit(self: *AuthFixture) void {
        fs.cwd().deleteFile(self.base.config.auth.path.?) catch {};
        fs.cwd().deleteFile(self.base.logger.log_path) catch {};
        self.processor.deinit();
        self.connection.deinit();
        self.base.deinit();
    }

    /// Replaces the connection with a new one from the same address.
    fn reconnect(self: *AuthFixture) !void {
        self.connection.deinit();
        self.connection = (try fixtures.ConnectionFixture.init(std.testing.allocator)).connection;
    }

    fn expect(self: *AuthFixture, comptime args: []const []const u8, reply: []const u8) !void {
        const request = comptime blk: {
            var text: []const u8 = std.fmt.comptimePrint("*{d}\r\n", .{args.len});
            for (args) |arg| {
                text = text ++ std.fmt.comptimePrint("${d}\r\n{s}\r\n", .{ arg.len, arg });
            }

            break :blk text;
        };

        return self.expectRaw(request, reply);
    }

    fn expectRaw(self: *AuthFixture, request: []const u8, reply: []const u8) !void {
        self.connection.tx_accumulator.clearRetainingCapacity();
        self.processor.process(&self.connection, @constCast(request));

        const output = self.connection.tx_accumulator.items;
        try std.testing.expectEqualStrings(reply, std.mem.trimEnd(u8, output, "\r\n\x03"));
    }

    fn readLog(self: *AuthFixture) ![]u8 {
        self.base.logger.flush();

        return std.Io.Dir.cwd().readFileAlloc(
            runtime_io.get(),
            self.base.logger.log_path,
            std.testing.allocator,
            .limited(1 << 20),
        );
    }
};

fn writeFile(path: []const u8, contents: []const u8) !void {
    const file = try fs.cwd().createFile(path, .{});
    defer file.close();

    try file.writeAll(contents);
}

test "authentication failures are counted per address across connections" {
    var fixture: AuthFixture = undefined;
    try fixture.init(".{ .groups = .{ .basic } }");
    defer fixture.deinit();

    fixture.base.config.auth.max_attempts = 2;

    try fixture.expect(&.{ "AUTH", "wrong" }, "-INVALID_CREDENTIALS");
    try fixture.reconnect();
    try fixture.expect(&.{ "AUTH", "wrong" }, "-INVALID_CREDENTIALS");
    try fixture.reconnect();
    try fixture.expect(&.{ "AUTH", "secret" }, "-AUTH_RATE_LIMITED");

    // Another address is not affected.
    fixture.connection.auth.source = Address.initIp4(.{ 192, 168, 0, 2 }, 1);
    try fixture.expect(&.{ "AUTH", "secret" }, "+OK");
}

test "the table of failing addresses is bounded and keeps the blocked ones" {
    const policy: AuthConfig = .{
        .max_attempts = 3,
        .rate_window_ms = 1000,
        .rate_block_ms = 5000,
    };

    const sources = try std.testing.allocator.create(auth_limiter.Sources);
    defer std.testing.allocator.destroy(sources);

    sources.init();

    const attacker = Address.initIp4(.{ 10, 0, 0, 1 }, 1);
    for (0..3) |_| {
        sources.record(attacker, 100, policy);
    }

    try std.testing.expect(sources.isBlocked(attacker, 101));

    // The port and the IPv4-mapped notation do not make it another client.
    try std.testing.expect(sources.isBlocked(try .parseIp("::ffff:10.0.0.1", 2), 101));

    var random: std.Random.DefaultPrng = .init(1);
    for (0..100_000) |_| {
        var bytes: [4]u8 = undefined;
        random.random().bytes(&bytes);
        sources.record(.initIp4(bytes, 1), 200, policy);
    }

    try std.testing.expect(sources.isBlocked(attacker, 201));
    try std.testing.expect(!sources.isBlocked(attacker, 5101));

    // One IPv6 host can use every address of its /64 network.
    for (1..4) |host| {
        var address = try Address.parseIp("2001:db8::", 1);
        address.ip.ip6.bytes[15] = @intCast(host);
        sources.record(address, 300, policy);
    }

    try std.testing.expect(sources.isBlocked(try .parseIp("2001:db8::ffff", 1), 301));
    try std.testing.expect(!sources.isBlocked(try .parseIp("2001:db8:0:1::1", 1), 301));
}

test "authentication failures are logged with the address and at a limited rate" {
    var fixture: AuthFixture = undefined;
    try fixture.init(".{ .groups = .{ .basic } }");
    defer fixture.deinit();

    fixture.base.auth.failure_log.interval_seconds = 3600;

    for (0..5) |_| {
        try fixture.expect(&.{ "AUTH", "wrong" }, "-INVALID_CREDENTIALS");
    }

    for (0..45) |_| {
        try fixture.expect(&.{ "AUTH", "wrong" }, "-AUTH_RATE_LIMITED");
    }

    const log = try fixture.readLog();
    defer std.testing.allocator.free(log);

    try std.testing.expect(
        std.mem.indexOf(
            u8,
            log,
            "event=auth_failed address=192.168.0.1:1234 error=InvalidCredentials",
        ) != null,
    );

    try std.testing.expectEqual(@as(usize, 10), std.mem.count(u8, log, "event=auth_failed"));
}

test "AUTH RELOAD does not read the file for clients that may not reload" {
    var fixture: AuthFixture = undefined;
    try fixture.init(".{ .groups = .{ .basic } }");
    defer fixture.deinit();

    try writeFile(fixture.base.config.auth.path.?, "not valid zon");

    // Reading the file would fail with AUTH_RELOAD_FAILED.
    try fixture.expect(&.{ "AUTH", "RELOAD" }, "-NO_PERMISSION");
    try fixture.expect(&.{ "AUTH", "secret" }, "+OK");
    try fixture.expect(&.{ "AUTH", "RELOAD" }, "-NO_PERMISSION");
}

test "expiring a key at once needs the delete scope" {
    var fixture: AuthFixture = undefined;
    try fixture.init(
        ".{ .groups = .{ .basic }, .read = .{ \"*\" }, .write = .{ \"*\" }, .delete = .{ \"tmp:\" } }",
    );
    defer fixture.deinit();

    try fixture.expect(&.{ "AUTH", "secret" }, "+OK");
    try fixture.expect(&.{ "SET", "key", "value" }, "+OK");

    try fixture.expect(&.{ "EXPIRE", "key", "0" }, "-NO_PERMISSION");
    try fixture.expect(&.{ "EXPIRE", "key", "-5" }, "-NO_PERMISSION");
    try fixture.expectRaw("*3\r\n$6\r\nEXPIRE\r\n$3\r\nkey\r\n:0\r\n", "-NO_PERMISSION");
    try fixture.expect(&.{ "GETEX", "key", "PXAT", "1" }, "-NO_PERMISSION");
    try fixture.expect(&.{ "GETEX", "key", "exat", "1" }, "-NO_PERMISSION");
    try fixture.expect(&.{ "GETEX", "key", "EXAT", "9999999999", "EXAT", "1" }, "-NO_PERMISSION");
    try fixture.expect(&.{ "GETEX", "key", "EX", "0" }, "-INVALID_EXPIRY");
    try fixture.expect(&.{ "GETEX", "key", "EXAT", "9999999999" }, "$5\r\nvalue");
    try fixture.expect(&.{ "EXPIRE", "key", "60" }, ":1");

    try fixture.expect(&.{ "SET", "tmp:a", "value" }, "+OK");
    try fixture.expect(&.{ "EXPIRE", "tmp:a", "0" }, ":1");
    try fixture.expect(&.{ "SET", "tmp:b", "value" }, "+OK");
    try fixture.expect(&.{ "GETEX", "tmp:b", "PXAT", "1" }, "$5\r\nvalue");
    try std.testing.expectEqual(@as(i64, 1), fixture.base.memory.?.size());
}

test "write access alone reveals neither the existence nor the length of a key" {
    var fixture: AuthFixture = undefined;
    try fixture.init(
        ".{ .groups = .{ .basic }, .read = .{ \"both\" }, .write = .{ \"*\" }, .delete = .{ \"*\" } }",
    );
    defer fixture.deinit();

    try fixture.expect(&.{ "AUTH", "secret" }, "+OK");
    try fixture.expect(&.{ "SET", "both", "1" }, "+OK");

    // The replies must not depend on whether the key exists.
    inline for (.{ "present", "absent" }) |key| {
        if (comptime std.mem.eql(u8, key, "present")) {
            try fixture.expect(&.{ "SET", key, "1" }, "+OK");
        }

        try fixture.expect(&.{ "APPEND", key, "x" }, "-NO_PERMISSION");
        try fixture.expect(&.{ "EXPIRE", key, "60" }, "-NO_PERMISSION");
        try fixture.expect(&.{ "EXPIRE", key, "0" }, "-NO_PERMISSION");
        try fixture.expect(&.{ "PERSIST", key }, "-NO_PERMISSION");
        try fixture.expect(&.{ "MSETNX", key, "x" }, "-NO_PERMISSION");
        try fixture.expect(&.{ "MSETNX", "both", "x", key, "x" }, "-NO_PERMISSION");
        try fixture.expect(&.{ "COPY", "both", key }, "-NO_PERMISSION");
        try fixture.expect(&.{ "COPY", "both", key, "OTHER" }, "-NO_PERMISSION");
        try fixture.expect(&.{ "COPY", key, "both", "REPLACE" }, "-NO_PERMISSION");
    }

    inline for (.{ "present", "other" }) |key| {
        try fixture.expect(&.{ "COPY", "both", key, "replace" }, "$2\r\nOK");
        try fixture.expect(&.{ "MSET", key, "2" }, "+OK");
        try fixture.expect(&.{ "SET", key, "2" }, "+OK");
    }

    // With both scopes everything still works.
    try fixture.expect(&.{ "APPEND", "both", "2" }, ":2");
    try fixture.expect(&.{ "EXPIRE", "both", "60" }, ":1");
    try fixture.expect(&.{ "PERSIST", "both" }, ":1");
    try fixture.expect(&.{ "MSETNX", "both", "x" }, ":0");
    try fixture.expect(&.{ "COPY", "both", "both" }, "-BUSY_KEY");
}

test "a wildcard denial overrides every grant" {
    var fixture: AuthFixture = undefined;
    try fixture.init(
        ".{ .groups = .{ .all }, .allow = .{ \"*\", \"PING\" }, .deny = .{ \"*\" }, .read = .{ \"*\" }, .write = .{ \"*\" }, .delete = .{ \"*\" }, .admin = true }",
    );
    defer fixture.deinit();

    try fixture.expect(&.{ "AUTH", "secret" }, "+OK");
    try fixture.expect(&.{"PING"}, "-NO_PERMISSION");
    try fixture.expect(&.{ "SET", "key", "1" }, "-NO_PERMISSION");
    try fixture.expect(&.{ "GET", "key" }, "-NO_PERMISSION");
    try fixture.expect(&.{"FLUSH"}, "-NO_PERMISSION");
    try fixture.expect(&.{ "AUTH", "RELOAD" }, "-NO_PERMISSION");
    try fixture.expect(&.{"UNKNOWN"}, "-NO_PERMISSION");
}

test "INCR and DECR need the read scope because they return the value" {
    var fixture: AuthFixture = undefined;
    try fixture.init(
        ".{ .groups = .{ .basic }, .read = .{ \"both\" }, .write = .{ \"both\", \"write\" } }",
    );
    defer fixture.deinit();

    try fixture.expect(&.{ "AUTH", "secret" }, "+OK");
    try fixture.expect(&.{ "INCR", "write" }, "-NO_PERMISSION");
    try fixture.expect(&.{ "DECR", "write" }, "-NO_PERMISSION");
    try fixture.expect(&.{ "INCR", "both" }, ":1");
    try fixture.expect(&.{ "DECR", "both" }, ":0");
}

test "payload logging starts after authorization and never shows AUTH" {
    var fixture: AuthFixture = undefined;
    try fixture.init(".{ .groups = .{ .basic }, .write = .{ \"app:\" } }");
    defer fixture.deinit();

    fixture.base.config.log_network_payloads = true;

    try fixture.expect(&.{ "SET", "app:early", "1" }, "-NOAUTH");
    try fixture.expect(&.{ "AUTH", "secret" }, "+OK");
    try fixture.expect(&.{ "SET", "other", "1" }, "-NO_PERMISSION");
    try fixture.expect(&.{ "SET", "app:logged", "1" }, "+OK");
    fixture.base.config.auth.enabled = false;
    try fixture.expect(&.{ "AUTH", "hidden-token" }, "-INVALID_COMMAND");
    fixture.connection.tx_accumulator.clearRetainingCapacity();

    fixture.processor.process(
        &fixture.connection,
        @constCast("*2\r\n+AUTH\r\n$12\r\nhidden-token\r\n"),
    );

    const log = try fixture.readLog();
    defer std.testing.allocator.free(log);

    try std.testing.expect(std.mem.indexOf(u8, log, "app:logged") != null);

    for ([_][]const u8{ "app:early", "other", "hidden-token", "secret" }) |text| {
        try std.testing.expect(std.mem.indexOf(u8, log, text) == null);
    }
}

test "malformed frames and extra GET arguments are client errors" {
    var fixture: AuthFixture = undefined;
    try fixture.init(".{ .groups = .{ .basic }, .read = .{ \"*\" }, .write = .{ \"*\" } }");
    defer fixture.deinit();

    for ([_][]const u8{
        "",
        "*2\r\n$4\r\nPING\r\n",
        "*3\r\n$3\r\nGET\r\n",
        "*1\r\n*2\r\n:1\r\n",
    }) |request| {
        try fixture.expectRaw(request, "-UNPROCESSABLE");
    }

    try fixture.expect(&.{ "AUTH", "secret" }, "+OK");
    try fixture.expect(&.{ "SET", "key", "1" }, "+OK");
    try fixture.expect(&.{ "GET", "key" }, "$1\r\n1");
    try fixture.expect(&.{ "GET", "key", "other" }, "-INVALID_COMMAND");
    try fixture.expect(&.{"GET"}, "-NO_PERMISSION");
}

test "a client cannot choose addresses that share a place in the table" {
    const policy: AuthConfig = .{
        .max_attempts = 1,
        .rate_window_ms = 1000,
        .rate_block_ms = 5000,
    };

    const sources = try std.testing.allocator.create(auth_limiter.Sources);
    defer std.testing.allocator.destroy(sources);

    sources.init();

    // With a hash that is known in advance, these would all need the same four slots.
    var addresses: [12]Address = undefined;
    var found: usize = 0;
    var candidate: u32 = 0;
    while (found < addresses.len) : (candidate += 1) {
        var key: [16]u8 = @splat(0);
        key[10..12].* = @splat(0xff);
        std.mem.writeInt(u32, key[12..16], candidate, .big);
        if (std.hash.Wyhash.hash(0, &key) % 256 != 0) continue;

        addresses[found] = .initIp4(key[12..16].*, 1);
        found += 1;
    }

    for (addresses) |address| {
        sources.record(address, 100, policy);
    }

    for (addresses) |address| {
        try std.testing.expect(sources.isBlocked(address, 101));
    }
}
