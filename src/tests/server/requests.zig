const std = @import("std");
const builtin = @import("builtin");
const fs = @import("fs");
const runtime_io = @import("runtime_io");

const Connection = @import("../../server/network/connection.zig");
const ZType = @import("../../protocol/types.zig").ZType;
const Auth = @import("../../server/auth.zig");

const fixtures = @import("../fixtures.zig");
const ContextFixture = fixtures.ContextFixture;
const storedValue = fixtures.storedValue;
const Logger = @import("../../server/logger.zig");

const Processor = @import("../../server/processing/requests.zig");
const AOF = @import("../../server/storage/aof.zig");
const replay = @import("../../server/processing/replay.zig").replay;

test "should deframe" {
    var fixture: ContextFixture = try .init();
    try fixture.create_memory();
    defer fixture.deinit();

    const conn_fixture: fixtures.ConnectionFixture = try .init(std.testing.allocator);

    const context = fixture.context();

    var processor: Processor = try .init(std.testing.allocator, context);
    defer processor.deinit();

    var connection = conn_fixture.connection;
    defer connection.deinit();

    const request1 = @constCast("*3\r\n$3\r\nSET\r\n$5\r\ntest1\r\n:43\r\n\x03");
    const request2 = @constCast("*3\r\n$3\r\nSET\r\n$5\r\ntest2\r\n:44\r\n\x03");
    try connection.accumulator.appendSlice(request1);
    try connection.accumulator.appendSlice(request2);

    processor.deframe(&connection);

    try std.testing.expectEqual(0, connection.accumulator.items.len);
    try std.testing.expectEqual(43, (try storedValue(&fixture.memory.?.fabric, "test1")).int);
    try std.testing.expectEqual(44, (try storedValue(&fixture.memory.?.fabric, "test2")).int);

    connection.accumulator.clearRetainingCapacity();

    _ = fixture.memory.?.delete("test1");

    try std.testing.expectEqual(error.NotFound, storedValue(&fixture.memory.?.fabric, "test1"));

    // partial request
    const partial_request = @constCast("*3\r\n$3\r\nSET\r\n$5\r");
    try connection.accumulator.appendSlice(request1);
    try connection.accumulator.appendSlice(partial_request);
    processor.deframe(&connection);

    try std.testing.expectEqual(43, (try storedValue(&fixture.memory.?.fabric, "test1")).int);
    try std.testing.expectEqual(request1.len, connection.receive_start);

    try std.testing.expectEqualStrings(
        request1,
        connection.accumulator.items[0..connection.receive_start],
    );

    try std.testing.expectEqualStrings(
        partial_request,
        connection.accumulator.items[connection.receive_start..],
    );

    // now we append rest of the partial request
    try connection.accumulator.appendSlice("\ntest8\r\n:44\r\n\x03");
    processor.deframe(&connection);

    try std.testing.expectEqual(44, (try storedValue(&fixture.memory.?.fabric, "test8")).int);

    try std.testing.expectEqual(0, connection.accumulator.items.len);
    try std.testing.expectEqual(@as(usize, 0), connection.receive_start);
}

test "deframe defers pipelined commands until pending replies have drained" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    fixture.config.network.max_pending_response_bytes = 1;

    const incoming = try fixtures.ConnectionFixture.init(std.testing.allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    var processor = try Processor.init(std.testing.allocator, fixture.context());
    defer processor.deinit();

    const first = "*1\r\n$4\r\nPING\r\n\x03";
    const second = "*3\r\n$3\r\nSET\r\n$3\r\nkey\r\n:2\r\n\x03";
    try connection.accumulator.appendSlice(first ++ second);
    processor.deframe(&connection);
    try std.testing.expectEqualStrings("+PONG\r\n\x03", connection.tx_accumulator.items);
    try std.testing.expectEqual(first.len, connection.receive_start);
    try std.testing.expectError(error.NotFound, storedValue(&fixture.memory.?.fabric, "key"));

    connection.tx_accumulator.clearRetainingCapacity();
    processor.deframe(&connection);

    try std.testing.expectEqual(
        @as(i64, 2),
        (try storedValue(&fixture.memory.?.fabric, "key")).int,
    );

    try std.testing.expectEqual(@as(usize, 0), connection.accumulator.items.len);
}

test "deframe batches pipelines by command count" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    fixture.config.network.max_pipeline_commands = 1;

    const incoming = try fixtures.ConnectionFixture.init(std.testing.allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    var processor = try Processor.init(std.testing.allocator, fixture.context());
    defer processor.deinit();

    const first = "*1\r\n$4\r\nPING\r\n\x03";
    const second = "*3\r\n$3\r\nSET\r\n$3\r\nkey\r\n:2\r\n\x03";
    try connection.accumulator.appendSlice(first ++ second);

    processor.deframe(&connection);
    try std.testing.expectEqualStrings("+PONG\r\n\x03", connection.tx_accumulator.items);
    try std.testing.expectEqual(first.len, connection.receive_start);
    try std.testing.expectError(error.NotFound, storedValue(&fixture.memory.?.fabric, "key"));

    connection.tx_accumulator.clearRetainingCapacity();
    processor.deframe(&connection);

    try std.testing.expectEqual(
        @as(i64, 2),
        (try storedValue(&fixture.memory.?.fabric, "key")).int,
    );

    try std.testing.expectEqual(@as(usize, 0), connection.accumulator.items.len);
}

/// Counts journal calls and fails commits on request.
const JournalProbe = struct {
    appends: usize = 0,
    commits: usize = 0,
    appends_at_commit: usize = 0,
    fail: bool = false,

    fn append(ptr: *anyopaque, _: []const u8) anyerror!void {
        const self: *JournalProbe = @ptrCast(@alignCast(ptr));
        self.appends += 1;
    }

    fn commit(ptr: *anyopaque) anyerror!void {
        const self: *JournalProbe = @ptrCast(@alignCast(ptr));
        self.commits += 1;
        self.appends_at_commit = self.appends;
        if (self.fail) return error.InputOutput;
    }
};

test "a pipeline shares one journal commit, and its failure acknowledges nothing" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var probe: JournalProbe = .{};
    var context = fixture.context();
    context.resources.aof = .{
        .ptr = &probe,
        .append_bytes = JournalProbe.append,
        .commit = JournalProbe.commit,
    };

    const incoming = try fixtures.ConnectionFixture.init(std.testing.allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    var processor = try Processor.init(std.testing.allocator, context);
    defer processor.deinit();

    const set = "*3\r\n$3\r\nSET\r\n$3\r\nkey\r\n:2\r\n\x03";
    const get = "*2\r\n$3\r\nGET\r\n$3\r\nkey\r\n\x03";
    try connection.accumulator.appendSlice(set ++ set ++ get ++ set);
    processor.deframe(&connection);

    try std.testing.expectEqualStrings(
        "+OK\r\n\x03+OK\r\n\x03:2\r\n\x03+OK\r\n\x03",
        connection.tx_accumulator.items,
    );

    try std.testing.expectEqual(@as(usize, 1), probe.commits);
    try std.testing.expectEqual(@as(usize, 3), probe.appends_at_commit);

    // Reads have nothing to wait for.
    connection.tx_accumulator.clearRetainingCapacity();
    try connection.accumulator.appendSlice(get);
    processor.deframe(&connection);
    try std.testing.expectEqual(@as(usize, 1), probe.commits);
    try std.testing.expect(!connection.closing);

    connection.tx_accumulator.clearRetainingCapacity();
    probe.fail = true;
    try connection.accumulator.appendSlice(get ++ set ++ set);
    processor.deframe(&connection);
    try std.testing.expectEqual(@as(usize, 2), probe.commits);
    try std.testing.expectStringStartsWith(connection.tx_accumulator.items, "-");

    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, connection.tx_accumulator.items, "\x03"),
    );

    try std.testing.expect(connection.closing);
    try std.testing.expect(!context.running.load(.acquire));
}

test "metrics include every command of a pipeline, also for an INFO inside it" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const incoming = try fixtures.ConnectionFixture.init(std.testing.allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    var processor = try Processor.init(std.testing.allocator, fixture.context());
    defer processor.deinit();

    const ping = "*1\r\n$4\r\nPING\r\n\x03";
    const miss = "*2\r\n$3\r\nGET\r\n$4\r\nnone\r\n\x03";
    try connection.accumulator.appendSlice(ping ++ miss ++ "*1\r\n$4\r\nINFO\r\n\x03" ++ miss);
    processor.deframe(&connection);

    try std.testing.expect(
        std.mem.indexOf(
            u8,
            connection.tx_accumulator.items,
            "commands_total:3\r\ncommand_errors_total:1\r\n",
        ) != null,
    );

    try std.testing.expectEqual(@as(usize, 4), fixture.metrics.commands_total.load(.monotonic));

    try std.testing.expectEqual(
        @as(usize, 2),
        fixture.metrics.command_errors_total.load(.monotonic),
    );
}

test "GET gives the same reply in every encoding and split" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    try fixture.memory.?.put("key", .{ .str = "value" });

    const incoming = try fixtures.ConnectionFixture.init(std.testing.allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    var processor = try Processor.init(std.testing.allocator, fixture.context());
    defer processor.deinit();

    const plain = "*2\r\n$3\r\nGET\r\n$3\r\nkey\r\n\x03";
    const other = "*2\r\n$3\r\nget\r\n$03\r\nkey\r\n\x03";
    const reply = "$5\r\nvalue\r\n\x03";
    const input = plain ++ other ++ plain;
    for (0..input.len) |split| {
        try connection.accumulator.appendSlice(input[0..split]);
        _ = connection.hasPendingFrame();
        processor.deframe(&connection);
        try connection.accumulator.appendSlice(input[split..]);
        processor.deframe(&connection);

        try std.testing.expectEqualStrings(
            reply ++ reply ++ reply,
            connection.tx_accumulator.items,
        );

        try std.testing.expect(!connection.hasUnread());
        connection.tx_accumulator.clearRetainingCapacity();
    }
}

test "SET has the same effect in every encoding and split" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const memory = &fixture.memory.?;
    const incoming = try fixtures.ConnectionFixture.init(std.testing.allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    var processor = try Processor.init(std.testing.allocator, fixture.context());
    defer processor.deinit();

    const input = "*3\r\n$3\r\nSET\r\n$5\r\nplain\r\n$4\r\na\x03\r\n\r\n\x03" ++
        "*3\r\n$3\r\nset\r\n$05\r\nother\r\n$5\r\nvalue\r\n\x03" ++
        "*3\r\n$3\r\nSET\r\n$4\r\nlast\r\n$0\r\n\r\n\x03";

    const reply = "+OK\r\n\x03";
    for (0..input.len) |split| {
        memory.flush();

        // A plain SET must also remove the expiry of the value it replaces.
        try memory.fabric.putExpiring("plain", .{ .str = "abcd" }, std.math.maxInt(i64));
        try connection.accumulator.appendSlice(input[0..split]);
        _ = connection.hasPendingFrame();
        processor.deframe(&connection);
        try connection.accumulator.appendSlice(input[split..]);
        processor.deframe(&connection);

        try std.testing.expectEqualStrings(
            reply ++ reply ++ reply,
            connection.tx_accumulator.items,
        );

        try std.testing.expect(!connection.hasUnread());
        connection.tx_accumulator.clearRetainingCapacity();

        try std.testing.expectEqualStrings(
            "a\x03\r\n",
            (try storedValue(&memory.fabric, "plain")).str,
        );

        try std.testing.expectEqualStrings("value", (try storedValue(&memory.fabric, "other")).str);
        try std.testing.expectEqualStrings("", (try storedValue(&memory.fabric, "last")).str);
        try std.testing.expectEqual(@as(i64, -1), memory.ttl("plain"));
    }
}

test "a plain SET reports errors like any other SET" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const incoming = try fixtures.ConnectionFixture.init(std.testing.allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    const Journal = struct {
        fn append(_: *anyopaque, _: []const u8) anyerror!void {
            return error.JournalFailed;
        }
    };

    var unused: u8 = 0;
    const plain = "*3\r\n$3\r\nSET\r\n$3\r\nkey\r\n$5\r\nvalue\r\n\x03";
    const other = "*3\r\n$3\r\nset\r\n$3\r\nkey\r\n$5\r\nvalue\r\n\x03";
    const Case = enum { small_response, journal_failure, stopped };
    for (std.enums.values(Case)) |case| {
        var replies: [2][]u8 = undefined;
        for ([_][]const u8{ plain, other }, &replies) |request, *reply| {
            var context = fixture.context();
            context.running.store(case != .stopped, .release);
            fixture.config.network.max_response_bytes = if (case == .small_response) 5 else 0;

            if (case != .small_response) {
                context.resources.aof = .{ .ptr = &unused, .append_bytes = Journal.append };
            }

            var processor = try Processor.init(std.testing.allocator, context);
            defer processor.deinit();

            try connection.accumulator.appendSlice(request);
            processor.deframe(&connection);

            // The journal failure stops the server.
            try std.testing.expectEqual(case == .small_response, context.running.load(.acquire));
            reply.* = try std.testing.allocator.dupe(u8, connection.tx_accumulator.items);
            connection.tx_accumulator.clearRetainingCapacity();
        }

        defer for (replies) |reply| std.testing.allocator.free(reply);

        try std.testing.expect(replies[0][0] == '-');
        try std.testing.expectEqualStrings(replies[1], replies[0]);
    }
}

test "requests are journaled as received and replayed to the same state" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try std.fmt.allocPrint(
        std.testing.allocator,
        "tmp/raw-{d}.aof",
        .{runtime_io.timestampNanoseconds()},
    );
    defer std.testing.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    if (fixture.config.aof.path) |configured| {
        fixture.allocator.free(configured);
    }

    fixture.config.aof.path = try fixture.allocator.dupe(u8, path);
    fixture.config.aof.flush_strategy = .always;

    var context = fixture.context();
    var aof = try AOF.init(fixture.allocator, context);
    defer aof.deinit();

    const Adapter = struct {
        fn append(ptr: *anyopaque, bytes: []const u8) anyerror!void {
            try @as(*AOF, @ptrCast(@alignCast(ptr))).appendBuffered(bytes);
        }

        fn commit(ptr: *anyopaque) anyerror!void {
            try @as(*AOF, @ptrCast(@alignCast(ptr))).commit();
        }
    };

    context.resources.aof = .{
        .ptr = &aof,
        .append_bytes = Adapter.append,
        .commit = Adapter.commit,
    };

    const incoming = try fixtures.ConnectionFixture.init(std.testing.allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    var processor = try Processor.init(std.testing.allocator, context);
    defer processor.deinit();

    const ok = "+OK\r\n\x03";

    // Valid spellings that the server itself would write differently.
    const requests = "*3\r\n$03\r\nset\r\n$5\r\nfloat\r\n,1e2\r\n\x03" ++
        "*3\r\n$3\r\nSET\r\n$4\r\ntext\r\n$3\r\na\x03b\r\n\x03" ++
        "*3\r\n$3\r\nSET\r\n$4\r\nlist\r\n*3\r\n:+1\r\n+s\x03\r\n%1\r\n+k\r\n#T\r\n\x03" ++
        "*5\r\n$4\r\nmset\r\n$1\r\na\r\n:1\r\n$1\r\nb\r\n~2\r\n:1\r\n:1\r\n\x03" ++
        "*2\r\n$4\r\nincr\r\n$1\r\na\r\n\x03";

    try connection.accumulator.appendSlice(requests);
    processor.deframe(&connection);

    try std.testing.expectEqualStrings(
        ok ++ ok ++ ok ++ ok ++ ":2\r\n\x03",
        connection.tx_accumulator.items,
    );

    var stored = std.array_list.Managed(u8).init(std.testing.allocator);
    defer stored.deinit();

    {
        var records = try aof.openRecords();
        defer records.close();

        while (try records.next()) |record| {
            try stored.appendSlice(record);
            try stored.append('\x03');
        }
    }

    try std.testing.expectEqualStrings(requests, stored.items);

    const reads = "*2\r\n$3\r\nGET\r\n$5\r\nfloat\r\n\x03*2\r\n$3\r\nGET\r\n$4\r\ntext\r\n\x03" ++
        "*2\r\n$3\r\nGET\r\n$4\r\nlist\r\n\x03*2\r\n$3\r\nGET\r\n$1\r\na\r\n\x03*2\r\n$3\r\nGET\r\n$1\r\nb\r\n\x03";

    connection.tx_accumulator.clearRetainingCapacity();
    try connection.accumulator.appendSlice(reads);
    processor.deframe(&connection);

    const before = try std.testing.allocator.dupe(u8, connection.tx_accumulator.items);
    defer std.testing.allocator.free(before);

    try std.testing.expect(std.mem.indexOfScalar(u8, before, '-') == null);

    fixture.memory.?.flush();
    try replay(&aof);
    connection.tx_accumulator.clearRetainingCapacity();
    try connection.accumulator.appendSlice(reads);
    processor.deframe(&connection);
    try std.testing.expectEqualStrings(before, connection.tx_accumulator.items);
}

test "response size limit rejects a large reply before serialization" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    fixture.config.network.max_response_bytes = 8;
    try fixture.memory.?.put("key", .{ .str = "too-large" });

    const incoming = try fixtures.ConnectionFixture.init(std.testing.allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    var processor = try Processor.init(std.testing.allocator, fixture.context());
    defer processor.deinit();

    processor.process(&connection, @constCast("*2\r\n$3\r\nGET\r\n$3\r\nkey\r\n"));

    try std.testing.expectEqualStrings(
        "-RESPONSE_TOO_LARGE\r\n\x03",
        connection.tx_accumulator.items,
    );
}

test "malformed collection count is rejected before a large allocation" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const incoming = try fixtures.ConnectionFixture.init(std.testing.allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    var processor = try Processor.init(std.testing.allocator, fixture.context());
    defer processor.deinit();

    processor.process(&connection, @constCast("*18446744073709551615\r\n"));
    try std.testing.expectEqualStrings("-INVALID_LENGTH\r\n\x03", connection.tx_accumulator.items);
}

test "a malformed frame does not prevent the next pipelined command" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    fixture.config.network.max_pipeline_commands = 0;
    fixture.config.network.max_pending_response_bytes = 0;

    const incoming = try fixtures.ConnectionFixture.init(std.testing.allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    var processor = try Processor.init(std.testing.allocator, fixture.context());
    defer processor.deinit();

    const malformed = "*18446744073709551615\r\n\x03";
    const valid = "*1\r\n$4\r\nPING\r\n\x03";
    try connection.accumulator.appendSlice(malformed ++ valid);
    processor.deframe(&connection);

    try std.testing.expectEqualStrings(
        "-INVALID_LENGTH\r\n\x03+PONG\r\n\x03",
        connection.tx_accumulator.items,
    );

    try std.testing.expectEqual(@as(usize, 0), connection.accumulator.items.len);
}

test "memory limit returns a stable protocol error without changing data" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const incoming = try fixtures.ConnectionFixture.init(std.testing.allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    var processor = try Processor.init(std.testing.allocator, fixture.context());
    defer processor.deinit();

    try fixture.memory.?.put("existing", .{ .int = 1 });
    fixture.memory.?.fabric.limit = fixture.memory.?.fabric.memoryUsed();
    processor.process(&connection, @constCast("*3\r\n$3\r\nSET\r\n$7\r\nblocked\r\n:2\r\n"));

    try std.testing.expectEqualStrings(
        "-MEMORY_LIMIT_EXCEEDED\r\n\x03",
        connection.tx_accumulator.items,
    );

    try std.testing.expectEqual(@as(usize, 1), fixture.metrics.commands_total.load(.monotonic));

    try std.testing.expectEqual(
        @as(usize, 1),
        fixture.metrics.command_errors_total.load(.monotonic),
    );

    try std.testing.expectEqual(
        @as(usize, 1),
        fixture.metrics.memory_limit_rejections_total.load(.monotonic),
    );

    try std.testing.expectEqual(
        @as(i64, 1),
        (try storedValue(&fixture.memory.?.fabric, "existing")).int,
    );

    try std.testing.expectError(error.NotFound, storedValue(&fixture.memory.?.fabric, "blocked"));
}

test "ASAVE returns immediately and serializes background saves" {
    const allocator = std.testing.allocator;
    const path = try std.fmt.allocPrint(
        allocator,
        "./tmp/asave-{d}",
        .{runtime_io.timestampNanoseconds()},
    );
    defer allocator.free(path);
    defer fs.cwd().deleteTree(path) catch {};

    var fixture = try ContextFixture.init();
    defer fixture.deinit();
    defer fixture.agent.deinit();

    try fixture.create_memory();
    try fixture.agent.kickoff();
    try fixture.memory.?.put("key", .{ .int = 7 });
    fixture.snapshot.?.path = path;

    var started: @import("sync").Event = .{};
    var gate: @import("sync").Event = .{};
    fixture.snapshot.?.test_started = &started;
    fixture.snapshot.?.test_gate = &gate;

    var handler = Processor.init(allocator, fixture.context()) catch unreachable;
    defer handler.deinit();

    var command = std.array_list.Managed(ZType).init(allocator);
    defer command.deinit();

    try command.append(.{ .str = "ASAVE" });

    var result = handler.cmd_handler.process(&command);
    try std.testing.expectEqualStrings("OK", result.ok.sstr);
    started.wait();
    try std.testing.expect(fixture.memory.?.isSaveInProgress());

    result = handler.cmd_handler.process(&command);
    try std.testing.expectEqual(error.SaveInProgress, result.err);

    const synchronous = fixture.memory.?.save();
    try std.testing.expectError(error.SaveInProgress, synchronous);

    gate.set();

    const limit = runtime_io.timestampNanoseconds() + 5 * std.time.ns_per_s;
    while (fixture.memory.?.isSaveInProgress() and runtime_io.timestampNanoseconds() < limit) {
        try runtime_io.get().sleep(.fromMilliseconds(10), .awake);
    }

    try std.testing.expect(!fixture.memory.?.isSaveInProgress());
    try std.testing.expect(fixture.memory.?.persister.last_save.load(.monotonic) > 0);

    const filename = try std.fmt.allocPrint(
        allocator,
        "{s}/dump_{d}.zcpf",
        .{ path, fixture.memory.?.persister.last_save.load(.monotonic) },
    );
    defer allocator.free(filename);

    const file = try fs.cwd().openFile(filename, .{});
    file.close();
}

test "AUTH authenticates pipelines and enforces command and key scopes" {
    const allocator = std.testing.allocator;
    const path = try std.fmt.allocPrint(
        allocator,
        "./tmp/auth-{d}.zon",
        .{runtime_io.timestampNanoseconds()},
    );
    defer allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try fs.cwd().makePath("./tmp");

    const file = try fs.cwd().createFile(path, .{});
    defer file.close();

    try file.writeAll(
        \\.{
        \\    .principals = .{
        \\        .{
        \\            .id = "app",
        \\            .name = "app",
        \\            .token_sha256 = "2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b",
        \\            .permissions = .{
        \\                .groups = .{ .basic, .diagnostic },
        \\                .read = .{ "app:" },
        \\                .write = .{ "app:" },
        \\                .delete = .{ "app:" },
        \\            },
        \\        },
        \\    },
        \\}
        ,
    );

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    fixture.config.auth.enabled = true;
    fixture.config.auth.max_attempts = 2;
    fixture.auth.deinit();

    if (fixture.config.auth.path) |auth_path| {
        allocator.free(auth_path);
    }

    fixture.config.auth.path = try allocator.dupe(u8, path);
    fixture.auth = try Auth.init(allocator, fixture.config.auth);
    try fixture.create_memory();

    const incoming = try fixtures.ConnectionFixture.init(allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    var processor = try Processor.init(allocator, fixture.context());
    defer processor.deinit();

    processor.process(&connection, @constCast("*1\r\n$4\r\nPING\r\n"));
    try std.testing.expectEqualStrings("-NOAUTH\r\n\x03", connection.tx_accumulator.items);
    connection.tx_accumulator.clearRetainingCapacity();

    processor.process(&connection, @constCast("*2\r\n$4\r\nAUTH\r\n$5\r\nwrong\r\n"));

    try std.testing.expectEqualStrings(
        "-INVALID_CREDENTIALS\r\n\x03",
        connection.tx_accumulator.items,
    );

    connection.tx_accumulator.clearRetainingCapacity();
    processor.process(&connection, @constCast("*2\r\n$4\r\nAUTH\r\n$5\r\nwrong\r\n"));

    try std.testing.expectEqualStrings(
        "-INVALID_CREDENTIALS\r\n\x03",
        connection.tx_accumulator.items,
    );

    connection.tx_accumulator.clearRetainingCapacity();
    processor.process(&connection, @constCast("*2\r\n$4\r\nAUTH\r\n$6\r\nsecret\r\n"));

    try std.testing.expectEqualStrings(
        "-AUTH_RATE_LIMITED\r\n\x03",
        connection.tx_accumulator.items,
    );

    connection.tx_accumulator.clearRetainingCapacity();

    connection.auth = .{};

    try connection.accumulator.appendSlice(
        "*2\r\n$4\r\nAUTH\r\n$6\r\nsecret\r\n\x03" ++
            "*3\r\n$3\r\nSET\r\n$7\r\napp:key\r\n:7\r\n\x03" ++
            "*2\r\n$3\r\nGET\r\n$7\r\napp:key\r\n\x03" ++
            "*2\r\n$3\r\nGET\r\n$9\r\nother:key\r\n\x03",
    );

    processor.deframe(&connection);

    try std.testing.expectEqualStrings(
        "+OK\r\n\x03+OK\r\n\x03:7\r\n\x03-NO_PERMISSION\r\n\x03",
        connection.tx_accumulator.items,
    );

    try std.testing.expectEqual(
        @as(i64, 7),
        (try storedValue(&fixture.memory.?.fabric, "app:key")).int,
    );
}

test "AUTH preflights every key in a multi-key command" {
    const allocator = std.testing.allocator;
    const path = try std.fmt.allocPrint(
        allocator,
        "./tmp/auth-multi-{d}.zon",
        .{runtime_io.timestampNanoseconds()},
    );
    defer allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    const file = try fs.cwd().createFile(path, .{});
    defer file.close();

    try file.writeAll(
        \\.{
        \\    .principals = .{
        \\        .{
        \\            .id = "writer",
        \\            .name = "writer",
        \\            .token_sha256 = "2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b",
        \\            .permissions = .{
        \\                .groups = .{ .basic },
        \\                .read = .{ "app:read", "app:both" },
        \\                .write = .{ "app:write", "app:both" },
        \\            },
        \\        },
        \\    },
        \\}
        ,
    );

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    fixture.config.auth.enabled = true;
    fixture.auth.deinit();

    if (fixture.config.auth.path) |auth_path| {
        allocator.free(auth_path);
    }

    fixture.config.auth.path = try allocator.dupe(u8, path);
    fixture.auth = try Auth.init(allocator, fixture.config.auth);
    try fixture.create_memory();

    const incoming = try fixtures.ConnectionFixture.init(allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    try fixture.auth.authenticate(
        &connection.auth,
        "secret",
        fixture.config.auth,
    );

    var processor = try Processor.init(allocator, fixture.context());
    defer processor.deinit();

    processor.process(
        &connection,
        @constCast("*5\r\n$4\r\nMSET\r\n$5\r\napp:a\r\n:1\r\n$7\r\nother:b\r\n:2\r\n"),
    );

    try std.testing.expectEqualStrings("-NO_PERMISSION\r\n\x03", connection.tx_accumulator.items);
    try std.testing.expectError(error.NotFound, storedValue(&fixture.memory.?.fabric, "app:a"));
    try std.testing.expectError(error.NotFound, storedValue(&fixture.memory.?.fabric, "other:b"));
    connection.tx_accumulator.clearRetainingCapacity();

    try fixture.memory.?.put("app:read", .{ .str = "value" });
    try fixture.memory.?.put("app:write", .{ .str = "value" });
    try fixture.memory.?.put("app:both", .{ .str = "value" });

    processor.process(
        &connection,
        @constCast("*4\r\n$5\r\nGETEX\r\n$8\r\napp:read\r\n$2\r\nEX\r\n:60\r\n"),
    );

    processor.process(
        &connection,
        @constCast("*4\r\n$5\r\nGETEX\r\n$9\r\napp:write\r\n$2\r\nEX\r\n:60\r\n"),
    );

    processor.process(
        &connection,
        @constCast("*4\r\n$5\r\nGETEX\r\n$8\r\napp:both\r\n$2\r\nEX\r\n:60\r\n"),
    );

    try std.testing.expectEqualStrings(
        "-NO_PERMISSION\r\n\x03-NO_PERMISSION\r\n\x03$5\r\nvalue\r\n\x03",
        connection.tx_accumulator.items,
    );

    try std.testing.expectEqual(@as(i64, -1), fixture.memory.?.ttl("app:read"));
    try std.testing.expectEqual(@as(i64, -1), fixture.memory.?.ttl("app:write"));
    try std.testing.expect(fixture.memory.?.ttl("app:both") > 0);
}

test "auth files reject duplicate identities and permissive empty prefixes" {
    const allocator = std.testing.allocator;

    const cases = [_][]const u8{
        \\.{
        \\    .principals = .{
        \\        .{ .id = "one", .name = "one", .token_sha256 = "2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b", .permissions = .{} },
        \\        .{ .id = "one", .name = "one", .token_sha256 = "2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b", .permissions = .{} },
        \\    },
        \\}
        ,
        \\.{
        \\    .principals = .{
        \\        .{
        \\            .id = "one",
        \\            .name = "one",
        \\            .token_sha256 = "2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b",
        \\            .permissions = .{ .read = .{ "" } },
        \\        },
        \\    },
        \\}
        ,
    };

    for (cases, 0..) |contents, index| {
        const path = try std.fmt.allocPrint(
            allocator,
            "./tmp/auth-invalid-{d}-{d}.zon",
            .{ runtime_io.timestampNanoseconds(), index },
        );
        defer allocator.free(path);
        defer fs.cwd().deleteFile(path) catch {};

        const file = try fs.cwd().createFile(path, .{});
        try file.writeAll(contents);
        file.close();

        const config: @import("../../server/config.zig").AuthConfig = .{
            .enabled = true,
            .path = path,
        };

        try std.testing.expectError(error.InvalidPrincipal, Auth.init(allocator, config));
    }
}

test "AUTH RELOAD atomically revokes sessions and survives reinitialization" {
    const allocator = std.testing.allocator;
    const path = try std.fmt.allocPrint(
        allocator,
        "./tmp/auth-reload-{d}.zon",
        .{runtime_io.timestampNanoseconds()},
    );
    defer allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    const original =
        \\.{
        \\    .principals = .{
        \\        .{
        \\            .id = "admin",
        \\            .name = "admin",
        \\            .token_sha256 = "2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b",
        \\            .permissions = .{ .groups = .{ .all }, .admin = true, .read = .{ "*" }, .write = .{ "*" }, .delete = .{ "*" } },
        \\        },
        \\    },
        \\}
    ;

    var file = try fs.cwd().createFile(path, .{});
    try file.writeAll(original);
    file.close();

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    fixture.config.auth.enabled = true;
    fixture.auth.deinit();

    if (fixture.config.auth.path) |auth_path| {
        allocator.free(auth_path);
    }

    fixture.config.auth.path = try allocator.dupe(u8, path);
    fixture.auth = try Auth.init(allocator, fixture.config.auth);
    try fixture.create_memory();

    const incoming = try fixtures.ConnectionFixture.init(allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    var processor = try Processor.init(allocator, fixture.context());
    defer processor.deinit();

    processor.process(&connection, @constCast("*2\r\n$4\r\nAUTH\r\n$6\r\nsecret\r\n"));
    try std.testing.expectEqualStrings("+OK\r\n\x03", connection.tx_accumulator.items);
    connection.tx_accumulator.clearRetainingCapacity();

    file = try fs.cwd().createFile(path, .{});
    try file.writeAll("not valid zon");
    file.close();
    processor.process(&connection, @constCast("*2\r\n$4\r\nAUTH\r\n$6\r\nRELOAD\r\n"));

    try std.testing.expectEqualStrings(
        "-AUTH_RELOAD_FAILED\r\n\x03",
        connection.tx_accumulator.items,
    );

    connection.tx_accumulator.clearRetainingCapacity();
    try fixture.auth.authorize(&connection.auth, &.{.{ .str = "PING" }});

    const rotated = try allocator.alloc(u8, original.len);
    defer allocator.free(rotated);

    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.replace(
            u8,
            original,
            "2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b",
            "8810ad581e59f2bc3928b261707a71308f7e139eb04820366dc4d5c18d980225",
            rotated,
        ),
    );

    file = try fs.cwd().createFile(path, .{});
    try file.writeAll(rotated);
    file.close();
    processor.process(&connection, @constCast("*2\r\n$4\r\nAUTH\r\n$6\r\nRELOAD\r\n"));
    try std.testing.expectEqualStrings("+OK\r\n\x03", connection.tx_accumulator.items);
    connection.tx_accumulator.clearRetainingCapacity();

    try std.testing.expectError(
        error.NoAuth,
        fixture.auth.authorize(&connection.auth, &.{.{ .str = "PING" }}),
    );

    var restarted = try Auth.init(allocator, fixture.config.auth);
    defer restarted.deinit();

    var restarted_session: Auth.Session = .{};
    try std.testing.expectError(
        error.InvalidCredentials,
        restarted.authenticate(&restarted_session, "secret", fixture.config.auth),
    );

    try restarted.authenticate(&restarted_session, "wrong", fixture.config.auth);
}

test "processing repeated commands bounds protocol arena memory" {
    var fixture = try ContextFixture.init();
    try fixture.create_memory();
    defer fixture.deinit();

    const incoming = try fixtures.ConnectionFixture.init(std.testing.allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    var processor = try Processor.init(std.testing.allocator, fixture.context());
    defer processor.deinit();

    for (0..2000) |_| {
        processor.process(&connection, @constCast("*1\r\n$4\r\nPING\r\n"));
        try std.testing.expectEqualStrings("+PONG\r\n\x03", connection.tx_accumulator.items);
        connection.tx_accumulator.clearRetainingCapacity();
    }

    try std.testing.expect(processor.protocol.serializer.arena.queryCapacity() <= 4096);
    try std.testing.expect(processor.protocol.deserializer.arena.queryCapacity() <= 4096);
}

test "GET serializes stored values directly into the connection output" {
    var fixture: ContextFixture = try .init();
    try fixture.create_memory();
    defer fixture.deinit();

    try fixture.memory.?.put("key", .{ .str = "value" });

    const conn_fixture: fixtures.ConnectionFixture = try .init(std.testing.allocator);
    var connection = conn_fixture.connection;
    defer connection.deinit();

    var processor: Processor = try .init(std.testing.allocator, fixture.context());
    defer processor.deinit();

    processor.process(&connection, @constCast("*2\r\n$3\r\nGET\r\n$3\r\nkey\r\n"));

    try std.testing.expectEqualStrings("$5\r\nvalue\r\n\x03", connection.tx_accumulator.items);

    connection.tx_accumulator.clearRetainingCapacity();
    try fixture.memory.?.putExpiring("key", .{ .str = "value" }, 1);
    processor.process(&connection, @constCast("*2\r\n$3\r\nGET\r\n$3\r\nkey\r\n"));
    try std.testing.expectEqualStrings("-NOT_FOUND\r\n\x03", connection.tx_accumulator.items);
}

test "GET sends large values from the storage" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const length = 16 * 1024;
    const text: [length]u8 = @splat('x');
    const other: [length]u8 = @splat('y');
    const get = "*2\r\n$3\r\nGET\r\n$3\r\nkey\r\n\x03";

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const memory = &fixture.memory.?;
    const empty = memory.fabric.memoryUsed();
    try memory.put("key", .{ .str = &text });

    const used = memory.fabric.memoryUsed();

    var probe: JournalProbe = .{};
    var context = fixture.context();
    context.resources.aof = .{
        .ptr = &probe,
        .append_bytes = JournalProbe.append,
        .commit = JournalProbe.commit,
    };

    const incoming = try fixtures.ConnectionFixture.init(std.testing.allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    var processor = try Processor.init(std.testing.allocator, context);
    defer processor.deinit();

    // Both the short path and parsed requests send the value from the storage.
    try connection.accumulator.appendSlice(get ++ "*2\r\n+GET\r\n$3\r\nkey\r\n\x03" ++ get);
    processor.deframe(&connection);

    const framing = "$16384\r\n\r\n\x03";
    try std.testing.expect(std.mem.startsWith(u8, connection.tx_accumulator.items, framing));
    try std.testing.expect(connection.insertions.items.len >= 2);
    try std.testing.expectEqual(framing.len - 3, connection.insertions.items[0].position);

    // Replacing or removing the value does not change replies that wait to be sent.
    try memory.put("key", .{ .str = &other });
    try std.testing.expect(memory.delete("key"));

    for (connection.insertions.items) |insertion| {
        try std.testing.expectEqualSlices(u8, &text, insertion.shared.text);
    }

    try std.testing.expect(memory.fabric.memoryUsed() >= empty + length);
    connection.truncateOutput(0);
    try std.testing.expectEqual(@as(usize, 0), connection.pendingOutput());
    try std.testing.expectEqual(empty, memory.fabric.memoryUsed());

    // A failed commit drops these replies like all others.
    try memory.put("key", .{ .str = &text });
    try std.testing.expectEqual(used, memory.fabric.memoryUsed());
    probe.fail = true;

    try connection.accumulator.appendSlice(
        get ++ "*3\r\n$3\r\nSET\r\n$5\r\nother\r\n:2\r\n\x03" ++ get,
    );

    processor.deframe(&connection);
    try std.testing.expect(connection.closing);
    try std.testing.expectEqual(connection.tx_accumulator.items.len, connection.pendingOutput());
    try std.testing.expectStringStartsWith(connection.tx_accumulator.items, "-");
}

test "a reply with a large value is logged like any other" {
    const path = "./tmp/large-reply.log";
    fs.cwd().deleteFile(path) catch {};
    defer fs.cwd().deleteFile(path) catch {};

    var logger = try Logger.init(std.testing.allocator, path, false);
    defer logger.deinit();

    // The recorded part ends inside the value and contains bytes that are escaped.
    var text: [16 * 1024]u8 = undefined;
    for (&text, 0..) |*byte, index| {
        byte.* = @truncate(index *% 31);
    }

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    fixture.config.log_network_payloads = true;
    try fixture.memory.?.put("key", .{ .str = &text });

    var context = fixture.context();
    context.resources.logger = &logger;

    const incoming = try fixtures.ConnectionFixture.init(std.testing.allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    var processor = try Processor.init(std.testing.allocator, context);
    defer processor.deinit();

    const get = "*2\r\n$3\r\nGET\r\n$3\r\nkey\r\n\x03";
    try connection.accumulator.appendSlice(get ++ get);
    processor.deframe(&connection);

    if (builtin.os.tag != .windows) {
        try std.testing.expectEqual(@as(usize, 2), connection.insertions.items.len);
    }

    // What the record looks like if the reply is in one piece.
    logger.logEvent(.Response, "$16384\r\n" ++ text ++ "\r\n");

    const file = try fs.cwd().openFile(path, .{});
    defer file.close();

    const bytes = try file.readToEndAllocOptions(
        std.testing.allocator,
        1024 * 1024,
        null,
        .@"1",
        0,
    );
    defer std.testing.allocator.free(bytes);

    const label = "< response: ";
    var records: [3][]const u8 = undefined;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        const start = std.mem.indexOf(u8, line, label) orelse continue;
        records[count] = line[start..];
        count += 1;
    }

    try std.testing.expectEqual(records.len, count);
    try std.testing.expectStringEndsWith(records[2], "... (16394 bytes)");
    try std.testing.expectEqualStrings(records[2], records[0]);
    try std.testing.expectEqualStrings(records[2], records[1]);
}

fn expectExchange(fixture: *ContextFixture, request: []const u8, expected: []const u8) !void {
    const incoming = try fixtures.ConnectionFixture.init(std.testing.allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    var processor = try Processor.init(std.testing.allocator, fixture.context());
    defer processor.deinit();

    try connection.accumulator.appendSlice(request);
    processor.deframe(&connection);
    try std.testing.expectEqualStrings(expected, connection.tx_accumulator.items);
    try std.testing.expect(!connection.hasUnread());
}

test "a stored value containing a complete frame is not executed" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const payload = "a\x03*1\r\n$5\r\nFLUSH\r\n\x03z";
    try fixture.memory.?.put("existing", .{ .int = 1 });

    const bulk = std.fmt.comptimePrint("${d}\r\n{s}\r\n", .{ payload.len, payload });
    try expectExchange(
        &fixture,
        "*3\r\n$3\r\nSET\r\n$4\r\nuser\r\n" ++ bulk ++ "\x03" ++
            "*2\r\n$3\r\nGET\r\n$4\r\nuser\r\n\x03",
        "+OK\r\n\x03" ++ bulk ++ "\x03",
    );

    try std.testing.expectEqual(@as(i64, 2), fixture.memory.?.size());
}

test "bytes after the command value reject the whole frame" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    try expectExchange(
        &fixture,
        "*3\r\n$3\r\nSET\r\n$3\r\nkey\r\n:1\r\nextra\x03",
        "-UNPROCESSABLE\r\n\x03",
    );

    try std.testing.expectError(error.NotFound, storedValue(&fixture.memory.?.fabric, "key"));
}

/// Encodes an empty array wrapped in `depth - 1` single-element arrays.
fn nestedArrays(comptime depth: usize) *const [depth * 4]u8 {
    const levels: [depth][4]u8 = @splat("*1\r\n".*);
    const outer: [depth * 4]u8 = @bitCast(levels);
    const result = outer[0 .. (depth - 1) * 4].* ++ "*0\r\n".*;

    return &result;
}

test "nesting is limited before it can exhaust a fiber stack" {
    const MAX_DEPTH = @import("../../protocol/serializer.zig").MAX_DEPTH;
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    // The command array is the first level.
    const deepest = comptime nestedArrays(MAX_DEPTH - 1);
    try expectExchange(
        &fixture,
        "*3\r\n$3\r\nSET\r\n$3\r\nkey\r\n" ++ deepest ++ "\x03" ++
            "*2\r\n$3\r\nGET\r\n$3\r\nkey\r\n\x03",
        "+OK\r\n\x03" ++ deepest ++ "\x03",
    );

    try expectExchange(
        &fixture,
        "*3\r\n$3\r\nSET\r\n$3\r\nkey\r\n*1\r\n" ++ deepest ++ "\x03",
        "-UNPROCESSABLE\r\n\x03",
    );

    try expectExchange(
        &fixture,
        comptime nestedArrays(100_000) ++ "\x03",
        "-UNPROCESSABLE\r\n\x03",
    );
}

test "appending a line break to a simple string keeps its reply framed" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    try expectExchange(
        &fixture,
        "*3\r\n$3\r\nSET\r\n$3\r\nkey\r\n+ab\r\n\x03" ++
            "*3\r\n$6\r\nAPPEND\r\n$3\r\nkey\r\n$5\r\n\r\n\x03:1\r\n\x03" ++
            "*2\r\n$3\r\nGET\r\n$3\r\nkey\r\n\x03",
        "+OK\r\n\x03:7\r\n\x03$7\r\nab\r\n\x03:1\r\n\x03",
    );
}

test "a large request does not pin parser memory" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    fixture.config.log_network_payloads = false;

    const incoming = try fixtures.ConnectionFixture.init(std.testing.allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    var processor = try Processor.init(std.testing.allocator, fixture.context());
    defer processor.deinit();

    // Every element needs its own space in the parsed array.
    const count = 50_000;
    var request: std.array_list.Managed(u8) = .init(std.testing.allocator);
    defer request.deinit();

    try request.print("*{d}\r\n", .{count});

    for (0..count) |_| {
        try request.appendSlice(":1\r\n");
    }

    processor.process(&connection, request.items);
    try std.testing.expect(processor.protocol.serializer.arena.queryCapacity() <= 64 * 1024);
}

test "metrics add up the counts of all threads" {
    const Metrics = @import("../../server/metrics.zig");
    const Adder = struct {
        fn run(counter: *Metrics.Counter) void {
            for (0..1000) |_| {
                counter.add(3);
            }
        }
    };

    var counter: Metrics.Counter = .{};
    var threads: [40]std.Thread = undefined;
    for (&threads) |*thread| {
        thread.* = try std.Thread.spawn(.{}, Adder.run, .{&counter});
    }

    for (threads) |thread| {
        thread.join();
    }

    try std.testing.expectEqual(@as(usize, 40 * 3000), counter.load(.monotonic));
}

test "requests with too many elements are rejected without closing the connection" {
    var fixture: ContextFixture = try .init();
    defer fixture.deinit();

    try fixture.create_memory();
    fixture.config.max_request_elements = 5;

    const incoming = try fixtures.ConnectionFixture.init(std.testing.allocator);
    var connection = incoming.connection;
    defer connection.deinit();

    var processor = try Processor.init(std.testing.allocator, fixture.context());
    defer processor.deinit();

    try connection.accumulator.appendSlice("*3\r\n$3\r\nSET\r\n$1\r\na\r\n*3\r\n_\r\n_\r\n_\r\n\x03" ++
        "*3\r\n$3\r\nSET\r\n$1\r\nb\r\n*2\r\n_\r\n_\r\n\x03");
    processor.deframe(&connection);

    try std.testing.expectEqualStrings(
        "-PAYLOAD_EXCEEDED\r\n\x03+OK\r\n\x03",
        connection.tx_accumulator.items,
    );

    try std.testing.expect(!connection.closing);
    try std.testing.expectError(
        error.NotFound,
        storedValue(&fixture.memory.?.fabric, "a"),
    );
}
