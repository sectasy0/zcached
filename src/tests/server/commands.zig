const std = @import("std");
const helper = @import("../helper.zig");

const fixtures = @import("../fixtures.zig");
const ContextFixture = fixtures.ContextFixture;
const storedValue = fixtures.storedValue;

const ZType = @import("../../protocol/types.zig").ZType;
const types = @import("../../protocol/types.zig");
const sets = @import("../../protocol/types.zig").sets;
const commands = @import("../../server/processing/commands.zig");
const Memory = @import("../../server/storage/memory.zig");
const Context = @import("../../server/context.zig");
const Clients = @import("../../server/network/clients.zig");

fn runCommand(handler: *commands.Handler, items: []const ZType) !commands.Handler.Result {
    var command: std.array_list.Managed(ZType) = .init(handler.allocator);
    defer command.deinit();

    try command.appendSlice(items);

    return handler.process(&command);
}

test "INFO, COMMAND and CLIENT provide server introspection" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var handler = commands.Handler.init(std.testing.allocator, fixture.context());

    var info = try runCommand(&handler, &.{.{ .str = "INFO" }});
    defer types.ztype_free(&info.ok, std.testing.allocator);

    try std.testing.expect(std.mem.indexOf(u8, info.ok.str, "zcached_version:1.0.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, info.ok.str, "connections_active:0\r\n") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, info.ok.str, "connections_rejected_total:0\r\n") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, info.ok.str, "commands_total:0\r\n") != null);

    try std.testing.expect(
        std.mem.indexOf(u8, info.ok.str, "# Persistence\r\naof_enabled:") != null,
    );

    try std.testing.expectEqual(
        @as(i64, 29),
        (try runCommand(&handler, &.{ .{ .str = "COMMAND" }, .{ .str = "COUNT" } })).ok.int,
    );

    var command_result = try runCommand(&handler, &.{.{ .str = "COMMAND" }});
    try std.testing.expect(command_result == .ok);
    try std.testing.expectEqual(@as(usize, 29), command_result.ok.array.items.len);

    for (command_result.ok.array.items) |name| {
        try std.testing.expect(!std.ascii.eqlIgnoreCase(name.str, "PEXPIREAT"));
    }

    types.ztype_free(&command_result.ok, std.testing.allocator);

    var clients = try runCommand(&handler, &.{ .{ .str = "CLIENT" }, .{ .str = "LIST" } });
    defer types.ztype_free(&clients.ok, std.testing.allocator);

    try std.testing.expectEqualStrings("id=0 addr=unknown name=\r\n", clients.ok.str);

    try std.testing.expectEqual(
        @as(i64, 0),
        (try runCommand(&handler, &.{ .{ .str = "CLIENT" }, .{ .str = "ID" } })).ok.int,
    );

    try std.testing.expectEqual(
        error.InvalidCommand,
        (try runCommand(
            &handler,
            &.{ .{ .str = "CLIENT" }, .{ .str = "SETNAME" }, .{ .str = "cache" } },
        )).err,
    );
}

test "CLIENT reports the connected clients" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var handler = commands.Handler.init(std.testing.allocator, fixture.context());

    var registry: Clients = .{};
    var first: Clients.Client = undefined;
    var second: Clients.Client = undefined;
    registry.add(&first, .initIp4(.{ 10, 0, 0, 1 }, 1000));
    registry.add(&second, try .parseIp("::1", 2000));
    handler.client = &second;

    try std.testing.expectEqual(
        @as(i64, 2),
        (try runCommand(&handler, &.{ .{ .str = "CLIENT" }, .{ .str = "ID" } })).ok.int,
    );

    var both = try runCommand(&handler, &.{ .{ .str = "CLIENT" }, .{ .str = "LIST" } });
    defer types.ztype_free(&both.ok, std.testing.allocator);

    try std.testing.expectEqualStrings(
        "id=1 addr=10.0.0.1:1000 name=\r\nid=2 addr=[::1]:2000 name=\r\n",
        both.ok.str,
    );

    registry.remove(&first);

    var one = try runCommand(&handler, &.{ .{ .str = "CLIENT" }, .{ .str = "LIST" } });
    defer types.ztype_free(&one.ok, std.testing.allocator);

    try std.testing.expectEqualStrings("id=2 addr=[::1]:2000 name=\r\n", one.ok.str);
}

fn freeMget(handler: *commands.Handler, result: *commands.Handler.Result) void {
    var name = [_]ZType{.{ .str = "MGET" }};
    const command: std.array_list.Managed(ZType) = .fromOwnedSlice(handler.allocator, &name);
    handler.free(&command, result);
}

test "MGET and KEYS stop copying at the response limit" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    fixture.config.network.max_response_bytes = 256 * 1024;

    const value: [100 * 1024]u8 = @splat('v');
    for ([_][]const u8{ "a", "b", "c", "d" }) |key| {
        try fixture.memory.?.put(key, .{ .str = &value });
    }

    var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var handler = commands.Handler.init(counting.allocator(), fixture.context());

    // A repeated key is read once.
    const repeated: [100]ZType = @splat(.{ .str = "a" });
    var result = try runCommand(&handler, &([_]ZType{.{ .str = "MGET" }} ++ repeated));
    try std.testing.expectEqual(@as(usize, 1), result.ok.map.count());
    freeMget(&handler, &result);
    try std.testing.expect(counting.allocated_bytes < 2 * value.len);

    counting.allocated_bytes = 0;

    const response = try runCommand(&handler, &.{
        .{ .str = "MGET" },
        .{ .str = "a" },
        .{ .str = "b" },
        .{ .str = "c" },
        .{ .str = "d" },
    });

    try std.testing.expectEqual(error.ResponseTooLarge, response.err);

    try std.testing.expect(counting.allocated_bytes < 3 * value.len);

    fixture.config.network.max_response_bytes = 0;

    result = try runCommand(
        &handler,
        &.{
            .{ .str = "MGET" },
            .{ .str = "a" },
            .{ .str = "b" },
            .{ .str = "c" },
            .{ .str = "missing" },
        },
    );

    try std.testing.expectEqual(@as(usize, 4), result.ok.map.count());
    try std.testing.expectEqual(ZType.null, result.ok.map.get("missing").?);
    freeMget(&handler, &result);

    fixture.memory.?.flush();

    var key: [1024]u8 = @splat('k');
    for (0..500) |index| {
        _ = try std.fmt.bufPrint(&key, "{d}", .{index});
        try fixture.memory.?.put(&key, .{ .int = 1 });
    }

    fixture.config.network.max_response_bytes = 256 * 1024;
    counting.allocated_bytes = 0;

    try std.testing.expectEqual(
        error.ResponseTooLarge,
        (try runCommand(&handler, &.{.{ .str = "KEYS" }})).err,
    );

    try std.testing.expect(counting.allocated_bytes < 1024);
}

test "KEYS rejects a reply that is too large without reading the keys" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    fixture.config.network.max_response_bytes = 64;

    const memory = &fixture.memory.?;
    const long: [60]u8 = @splat('k');
    try memory.putExpiring(&long, .{ .int = 1 }, Memory.unixMillis() - 1);
    try memory.put("live", .{ .int = 1 });

    var handler = commands.Handler.init(std.testing.allocator, fixture.context());

    // Finding out that the long key has expired would mean reading the keys.
    const rejected = try runCommand(&handler, &.{.{ .str = "KEYS" }});
    try std.testing.expectEqual(error.ResponseTooLarge, rejected.err);

    memory.fabric.purgeExpired();

    var result = try runCommand(&handler, &.{.{ .str = "KEYS" }});
    defer types.ztype_free(&result.ok, std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), result.ok.array.items.len);
    try std.testing.expectEqualStrings("live", result.ok.array.items[0].str);
}

test "public commands reject unsupported extra arguments" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var handler = commands.Handler.init(std.testing.allocator, fixture.context());

    const cases = [_][]const ZType{
        &.{ .{ .str = "PING" }, .{ .str = "extra" } },
        &.{ .{ .str = "GET" }, .{ .str = "key" }, .{ .str = "extra" } },
        &.{ .{ .str = "DELETE" }, .{ .str = "key" }, .{ .str = "extra" } },
        &.{ .{ .str = "SIZEOF" }, .{ .str = "key" }, .{ .str = "extra" } },
        &.{ .{ .str = "RENAME" }, .{ .str = "from" }, .{ .str = "to" }, .{ .str = "extra" } },
        &.{ .{ .str = "ECHO" }, .{ .str = "value" }, .{ .str = "extra" } },
        &.{ .{ .str = "DBSIZE" }, .{ .str = "extra" } },
        &.{ .{ .str = "SAVE" }, .{ .str = "extra" } },
        &.{ .{ .str = "ASAVE" }, .{ .str = "extra" } },
        &.{ .{ .str = "KEYS" }, .{ .str = "extra" } },
        &.{ .{ .str = "FLUSH" }, .{ .str = "extra" } },
        &.{ .{ .str = "LASTSAVE" }, .{ .str = "extra" } },
        &.{ .{ .str = "INFO" }, .{ .str = "extra" } },
    };

    for (cases) |command| {
        try std.testing.expectEqual(error.InvalidCommand, (try runCommand(&handler, command)).err);
    }

    try std.testing.expectEqual(
        error.InvalidArgs,
        (try runCommand(&handler, &.{.{ .str = "MGET" }})).err,
    );
}

test "AOF commit failure stops server after memory mutation" {
    const FailAOF = struct {
        fn appendBytes(_: *anyopaque, _: []const u8) anyerror!void {
            return error.NoSpaceLeft;
        }
    };

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    fixtures.running.store(true, .release);
    defer fixtures.running.store(true, .release);

    var context = fixture.context();
    var state: u8 = 0;
    context.resources.aof = .{
        .ptr = &state,
        .append_bytes = FailAOF.appendBytes,
    };

    var handler = commands.Handler.init(std.testing.allocator, context);
    const result = try runCommand(
        &handler,
        &.{ .{ .str = "SET" }, .{ .str = "key" }, .{ .str = "value" } },
    );

    try std.testing.expectEqual(error.NoSpaceLeft, result.err);
    try std.testing.expect(!fixtures.running.load(.acquire));

    const rejected = try runCommand(
        &handler,
        &.{ .{ .str = "SET" }, .{ .str = "key" }, .{ .str = "new" } },
    );

    try std.testing.expectEqual(error.ServerShuttingDown, rejected.err);

    try std.testing.expectEqualStrings(
        "value",
        (try storedValue(&fixture.memory.?.fabric, "key")).str,
    );
}

test "records are journaled while the mutated shards are locked" {
    const Journal = struct {
        memory: *Memory,
        keys: []const []const u8 = &.{},
        appended: usize = 0,
        unlocked: usize = 0,

        fn appendBytes(ptr: *anyopaque, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.appended += 1;

            for (self.keys) |key| {
                const fabric = &self.memory.fabric;
                const lock = &fabric.shards[fabric.shardIndex(fabric.keyOf(key))].lock;
                if (!lock.tryLockShared()) continue;

                lock.unlockShared();
                self.unlocked += 1;
            }
        }
    };

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var context = fixture.context();
    var journal: Journal = .{ .memory = &fixture.memory.? };
    context.resources.aof = .{ .ptr = &journal, .append_bytes = Journal.appendBytes };

    var handler = commands.Handler.init(std.testing.allocator, context);

    const a: ZType = .{ .str = "a" };
    const b: ZType = .{ .str = "b" };
    const c: ZType = .{ .str = "c" };
    const one: ZType = .{ .int = 1 };
    const cases = [_]struct {
        command: []const ZType,
        keys: []const []const u8,
        records: usize = 1,
    }{
        .{ .command = &.{ .{ .str = "SET" }, a, one }, .keys = &.{"a"} },
        .{
            .command = &.{ .{ .str = "SET" }, a, one, .{ .str = "EX" }, .{ .int = 100 } },
            .keys = &.{"a"},
        },
        .{
            .command = &.{ .{ .str = "GETEX" }, a, .{ .str = "EX" }, .{ .int = 200 } },
            .keys = &.{"a"},
        },
        .{ .command = &.{ .{ .str = "PERSIST" }, a }, .keys = &.{"a"} },
        .{ .command = &.{ .{ .str = "PERSIST" }, a }, .keys = &.{}, .records = 0 },
        .{ .command = &.{ .{ .str = "EXPIRE" }, a, .{ .int = 100 } }, .keys = &.{"a"} },
        .{ .command = &.{ .{ .str = "INCR" }, a }, .keys = &.{"a"} },
        .{ .command = &.{ .{ .str = "DECR" }, a }, .keys = &.{"a"} },
        .{ .command = &.{ .{ .str = "GSET" }, b, .{ .str = "x" } }, .keys = &.{"b"} },
        .{ .command = &.{ .{ .str = "GSET" }, b, .{ .str = "x" } }, .keys = &.{}, .records = 0 },
        .{ .command = &.{ .{ .str = "APPEND" }, b, .{ .str = "y" } }, .keys = &.{"b"} },
        .{ .command = &.{ .{ .str = "MSET" }, a, one, b, one }, .keys = &.{ "a", "b" } },
        .{ .command = &.{ .{ .str = "MSETNX" }, a, one, c, one }, .keys = &.{}, .records = 0 },
        .{
            .command = &.{ .{ .str = "COPY" }, a, b, .{ .str = "REPLACE" } },
            .keys = &.{ "a", "b" },
        },
        .{ .command = &.{ .{ .str = "RENAME" }, a, c }, .keys = &.{ "a", "c" } },
        .{ .command = &.{ .{ .str = "DELETE" }, c }, .keys = &.{"c"} },
        .{ .command = &.{ .{ .str = "MSETNX" }, a, one, c, one }, .keys = &.{ "a", "c" } },
        .{ .command = &.{.{ .str = "FLUSH" }}, .keys = &.{ "a", "b", "c" } },
    };

    for (cases) |case| {
        errdefer std.debug.print("command: {s}\n", .{case.command[0].str});

        journal.keys = case.keys;
        journal.appended = 0;

        var result = try runCommand(&handler, case.command);
        try std.testing.expect(result == .ok);

        if (std.mem.startsWith(u8, case.command[0].str, "G")) {
            types.ztype_free(&result.ok, std.testing.allocator);
        }

        try std.testing.expectEqual(case.records, journal.appended);
        try std.testing.expectEqual(@as(usize, 0), journal.unlocked);
    }
}

test "a failed commit rejects the command and stops the server" {
    const FailCommit = struct {
        fn appendBytes(_: *anyopaque, _: []const u8) anyerror!void {}

        fn commit(_: *anyopaque) anyerror!void {
            return error.NoSpaceLeft;
        }
    };

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    defer fixtures.running.store(true, .release);

    var context = fixture.context();
    var state: u8 = 0;
    context.resources.aof = .{
        .ptr = &state,
        .append_bytes = FailCommit.appendBytes,
        .commit = FailCommit.commit,
    };

    var handler = commands.Handler.init(std.testing.allocator, context);

    // Reads do not wait for the journal.
    try std.testing.expectEqualStrings(
        "PONG",
        (try runCommand(&handler, &.{.{ .str = "PING" }})).ok.sstr,
    );

    const result = try runCommand(
        &handler,
        &.{ .{ .str = "GSET" }, .{ .str = "key" }, .{ .str = "owned" } },
    );

    try std.testing.expectEqual(error.NoSpaceLeft, result.err);
    try std.testing.expect(!fixtures.running.load(.acquire));
}

test "DELETE rejects a non-string key" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var handler = commands.Handler.init(std.testing.allocator, fixture.context());

    try std.testing.expectEqual(error.KeyNotString, (try runCommand(&handler, &.{
        .{ .str = "DELETE" },
        .{ .int = 1 },
    })).err);
}

test "GSET returns the inserted value and does not overwrite on a hit" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const memory = &fixture.memory.?;
    var handler = commands.Handler.init(std.testing.allocator, fixture.context());
    var command = std.array_list.Managed(ZType).init(handler.allocator);
    defer command.deinit();

    try command.appendSlice(&.{ .{ .str = "gSeT" }, .{ .str = "key" }, .{ .str = "first" } });

    {
        var result = handler.process(&command);
        try std.testing.expect(result == .ok);
        defer handler.free(&command, &result);

        try std.testing.expectEqualStrings("first", result.ok.str);
    }

    command.items[2] = .{ .str = "second" };
    memory.fabric.limit = memory.fabric.memoryUsed();

    var result = handler.process(&command);
    try std.testing.expect(result == .ok);
    defer handler.free(&command, &result);

    try std.testing.expectEqualStrings("first", (try storedValue(&memory.fabric, "key")).str);
    try std.testing.expect(memory.delete("key"));
    try std.testing.expectEqualStrings("first", result.ok.str);

    try std.testing.expectEqual(
        error.InvalidCommand,
        (try runCommand(&handler, command.items[0..2])).err,
    );

    try std.testing.expectEqual(
        error.KeyNotString,
        (try runCommand(&handler, &.{ command.items[0], .{ .int = 1 }, command.items[2] })).err,
    );
}

test "TTL commands set, replace and clear expiry with Redis integer responses" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var handler = commands.Handler.init(fixture.allocator, fixture.context());
    const key: ZType = .{ .str = "key" };
    const value: ZType = .{ .str = "value" };
    const ttl = &.{ ZType{ .str = "TTL" }, key };
    const persist = &.{ ZType{ .str = "PERSIST" }, key };
    try std.testing.expectEqual(@as(i64, -2), (try runCommand(&handler, ttl)).ok.int);
    try std.testing.expectEqual(@as(i64, 0), (try runCommand(&handler, persist)).ok.int);

    _ = try runCommand(
        &handler,
        &.{ .{ .str = "SET" }, key, value, .{ .str = "pX" }, .{ .str = "60000" } },
    );

    const remaining = (try runCommand(&handler, ttl)).ok.int;
    try std.testing.expect(remaining > 0 and remaining <= 60);
    try std.testing.expectEqual(@as(i64, 1), (try runCommand(&handler, persist)).ok.int);
    try std.testing.expectEqual(@as(i64, 0), (try runCommand(&handler, persist)).ok.int);
    try std.testing.expectEqual(@as(i64, -1), (try runCommand(&handler, ttl)).ok.int);

    try std.testing.expectEqualStrings(
        "OK",
        (try runCommand(
            &handler,
            &.{ .{ .str = "SET" }, key, value, .{ .str = "EX" }, .{ .int = 90 } },
        )).ok.sstr,
    );

    try std.testing.expect((try runCommand(&handler, ttl)).ok.int > 60);

    try std.testing.expectEqualStrings(
        "OK",
        (try runCommand(&handler, &.{ .{ .str = "SET" }, key, value })).ok.sstr,
    );

    try std.testing.expectEqual(@as(i64, -1), (try runCommand(&handler, ttl)).ok.int);

    try std.testing.expectEqual(
        @as(i64, 1),
        (try runCommand(&handler, &.{ .{ .str = "EXPIRE" }, key, .{ .int = 60 } })).ok.int,
    );

    try std.testing.expect((try runCommand(&handler, ttl)).ok.int > 0);

    try std.testing.expectEqual(
        @as(i64, 1),
        (try runCommand(&handler, &.{ .{ .str = "EXPIRE" }, key, .{ .int = 0 } })).ok.int,
    );

    try std.testing.expectEqual(
        @as(i64, 0),
        (try runCommand(&handler, &.{ .{ .str = "EXPIRE" }, key, .{ .int = 60 } })).ok.int,
    );

    try std.testing.expectEqual(@as(i64, -2), (try runCommand(&handler, ttl)).ok.int);
}

test "GETEX returns strings and atomically updates or removes expiry" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var handler = commands.Handler.init(fixture.allocator, fixture.context());
    const memory = &fixture.memory.?;
    const key: ZType = .{ .str = "key" };
    const command: ZType = .{ .str = "GETEX" };
    try std.testing.expect((try runCommand(&handler, &.{ command, key })).ok == .null);

    try std.testing.expect(
        (try runCommand(&handler, &.{ command, key, .{ .str = "EX" }, .{ .int = 0 } })).ok == .null,
    );

    try memory.putExpiring("expired", .{ .str = "value" }, Memory.unixMillis() - 1);

    try std.testing.expect(
        (try runCommand(
            &handler,
            &.{ command, .{ .str = "expired" }, .{ .str = "PERSIST" } },
        )).ok == .null,
    );

    _ = memory.delete("expired");

    const initial_memory_used = memory.memoryUsed();
    try memory.put("key", .{ .str = "value" });

    const now = Memory.unixMillis();
    const cases = [_]struct { option: []const u8, amount: i64 }{
        .{ .option = "eX", .amount = 60 },
        .{ .option = "PX", .amount = 60_000 },
        .{ .option = "EXAT", .amount = @divTrunc(now, 1000) + 60 },
        .{ .option = "PXAT", .amount = now + 60_000 },
    };

    for (cases) |case| {
        var result = try runCommand(
            &handler,
            &.{ command, key, .{ .str = case.option }, .{ .int = case.amount } },
        );
        defer types.ztype_free(&result.ok, fixture.allocator);

        try std.testing.expectEqualStrings("value", result.ok.str);
        try std.testing.expect(memory.ttl("key") > 50);
    }

    {
        var result = try runCommand(
            &handler,
            &.{
                command,
                key,
                .{ .str = "EX" },
                .{ .str = "ignored" },
                .{ .str = "ex" },
                .{ .int = 60 },
            },
        );
        defer types.ztype_free(&result.ok, fixture.allocator);

        try std.testing.expectEqualStrings("value", result.ok.str);
        try std.testing.expect(memory.ttl("key") > 50);
    }

    {
        var result = try runCommand(&handler, &.{ command, key });
        defer types.ztype_free(&result.ok, fixture.allocator);

        try std.testing.expectEqualStrings("value", result.ok.str);
        try std.testing.expect(memory.ttl("key") > 50);
    }

    {
        var result = try runCommand(&handler, &.{ command, key, .{ .str = "persist" } });
        defer types.ztype_free(&result.ok, fixture.allocator);

        try std.testing.expectEqualStrings("value", result.ok.str);
        try std.testing.expectEqual(@as(i64, -1), memory.ttl("key"));
    }

    {
        var result = try runCommand(
            &handler,
            &.{ command, key, .{ .str = "PXAT" }, .{ .int = 1 } },
        );
        defer types.ztype_free(&result.ok, fixture.allocator);

        try std.testing.expectEqualStrings("value", result.ok.str);
        try std.testing.expectError(error.NotFound, storedValue(&memory.fabric, "key"));
        try std.testing.expectEqual(initial_memory_used, memory.memoryUsed());
    }

    try memory.put("key", .{ .int = 42 });

    var number = try runCommand(&handler, &.{ command, key });
    defer types.ztype_free(&number.ok, fixture.allocator);

    try std.testing.expectEqualStrings("42", number.ok.str);
}

test "GETEX rejects invalid expiry, syntax and non-string values without changing data" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var handler = commands.Handler.init(fixture.allocator, fixture.context());
    const memory = &fixture.memory.?;
    const command: ZType = .{ .str = "GETEX" };
    const key: ZType = .{ .str = "key" };
    try memory.putExpiring("key", .{ .str = "value" }, Memory.unixMillis() + 60_000);

    for ([_]ZType{
        .{ .int = 0 },
        .{ .int = -1 },
        .{ .int = std.math.maxInt(i64) },
        .{ .str = "invalid" },
    }) |expiry| {
        try std.testing.expectEqual(
            error.InvalidExpiry,
            (try runCommand(&handler, &.{ command, key, .{ .str = "EX" }, expiry })).err,
        );
    }

    for ([_][]const ZType{
        &.{command},
        &.{ command, key, .{ .str = "EX" } },
        &.{ command, key, .{ .str = "UNKNOWN" }, .{ .int = 1 } },
        &.{ command, key, .{ .str = "PERSIST" }, .{ .int = 1 } },
        &.{ command, key, .{ .str = "EX" }, .{ .int = 1 }, .{ .str = "PX" }, .{ .int = 1 } },
    }) |args| {
        try std.testing.expectEqual(error.InvalidCommand, (try runCommand(&handler, args)).err);
    }

    try std.testing.expectEqualStrings("value", (try storedValue(&memory.fabric, "key")).str);
    try std.testing.expect(memory.ttl("key") > 50);

    try memory.putExpiring("key", .{ .bool = true }, Memory.unixMillis() + 60_000);

    try std.testing.expectEqual(
        error.InvalidType,
        (try runCommand(&handler, &.{ command, key, .{ .str = "EX" }, .{ .int = 0 } })).err,
    );

    try std.testing.expect(memory.ttl("key") > 50);
}

test "invalid expiry cannot overwrite an existing value" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    try fixture.memory.?.put("key", .{ .str = "old" });

    var handler = commands.Handler.init(fixture.allocator, fixture.context());
    const key: ZType = .{ .str = "key" };
    for ([_]ZType{
        .{ .int = 0 },
        .{ .int = -1 },
        .{ .int = std.math.maxInt(i64) },
        .{ .str = "NaN" },
    }) |duration| {
        const result = try runCommand(
            &handler,
            &.{ .{ .str = "SET" }, key, .{ .str = "new" }, .{ .str = "EX" }, duration },
        );

        try std.testing.expectEqual(error.InvalidExpiry, result.err);
    }

    try std.testing.expectEqual(
        error.UnknownCommand,
        (try runCommand(&handler, &.{ .{ .str = "PEXPIREAT" }, key, .{ .int = 1 } })).err,
    );

    try std.testing.expectEqualStrings(
        "old",
        (try storedValue(&fixture.memory.?.fabric, "key")).str,
    );

    try std.testing.expectEqual(@as(i64, -1), fixture.memory.?.ttl("key"));
}

// Confirms SET returns OK and stores the supplied value.
test "should handle SET command" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "SET" });
    try command_set.append(.{ .str = "key" });
    try command_set.append(.{ .str = "value" });

    const result = cmd_handler.process(&command_set);

    try std.testing.expectEqual(result.ok, ZType{ .sstr = "OK" });

    try std.testing.expectEqualStrings(
        (try storedValue(&fixture.memory.?.fabric, "key")).str,
        "value",
    );
}

// Checks SET rejects a missing value.
test "should SET return error.InvalidCommand when passed 2 args" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "SET" });
    try command_set.append(.{ .str = "key" });

    const result = cmd_handler.process(&command_set);

    try std.testing.expectEqual(result.err, error.InvalidCommand);
}

// Checks SET rejects a command with no key or value.
test "should SET return error.InvalidCommand when passed 1 args" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "SET" });

    const result = cmd_handler.process(&command_set);

    try std.testing.expectEqual(result.err, error.InvalidCommand);
}

// Confirms GET returns an owned snapshot that remains valid after storage changes.
test "should handle GET command" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try fixture.memory.?.put("key", .{ .str = "value" });

    try command_set.append(.{ .str = "GET" });
    try command_set.append(.{ .str = "key" });

    var result = cmd_handler.process(&command_set);
    defer cmd_handler.free(&command_set, &result);

    try fixture.memory.?.put("key", .{ .str = "replacement" });
    try std.testing.expect(fixture.memory.?.delete("key"));
    try std.testing.expectEqualStrings(result.ok.str, "value");
}

// Checks GET rejects a request without a key.
test "should SET return error.InvalidCommand when missing key" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    try fixture.memory.?.put("key", .{ .str = "value" });

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "GET" });

    const result = cmd_handler.process(&command_set);
    try std.testing.expectEqual(result.err, error.InvalidCommand);
}

// Confirms DELETE removes an existing key and returns OK.
test "should handle DELETE command" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    try fixture.memory.?.put("key", .{ .str = "value" });

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "DELETE" });
    try command_set.append(.{ .str = "key" });

    const result = cmd_handler.process(&command_set);
    try std.testing.expectEqual(result, commands.Handler.Result{ .ok = .{ .sstr = "OK" } });
    try std.testing.expectEqual(storedValue(&fixture.memory.?.fabric, "key"), error.NotFound);
}

// Checks DELETE reports NotFound for an absent key.
test "should return error.NotFound for non existing during DELETE command" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "DELETE" });
    try command_set.append(.{ .str = "key" });

    const result = cmd_handler.process(&command_set);
    try std.testing.expectEqual(result, commands.Handler.Result{ .err = error.NotFound });
}

// Checks DELETE rejects a request without a key.
test "should DELETE return error.InvalidCommand when missing key" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    try fixture.memory.?.put("key", .{ .str = "value" });

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "DELETE" });

    const result = cmd_handler.process(&command_set);
    try std.testing.expectEqual(result.err, error.InvalidCommand);
}

// Confirms FLUSH removes every stored entry and returns OK.
test "should handle FLUSH command" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    try fixture.memory.?.put("key", .{ .str = "value" });

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "FLUSH" });

    const result = cmd_handler.process(&command_set);
    try std.testing.expectEqual(result.ok, ZType{ .sstr = "OK" });
    try std.testing.expectEqual(fixture.memory.?.size(), 0);
}

// Confirms PING returns the PONG response.
test "should handle PING command" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    try fixture.memory.?.put("key", .{ .str = "value" });

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "PING" });

    const result = cmd_handler.process(&command_set);
    try std.testing.expectEqual(result.ok, ZType{ .sstr = "PONG" });
}

// Confirms DBSIZE reports the number of stored keys.
test "should handle DBSIZE command" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    try fixture.memory.?.put("key", .{ .str = "value" });

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "DBSIZE" });

    const result = cmd_handler.process(&command_set);
    try std.testing.expectEqual(result.ok, ZType{ .int = 1 });
}

// Checks MGET returns present values and null for a missing key.
test "should handle MGET command" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    try fixture.memory.?.put("key", .{ .str = "value" });
    try fixture.memory.?.put("key2", .{ .str = "value2" });

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "MGET" });
    try command_set.append(.{ .str = "key" });
    try command_set.append(.{ .str = "key2" });
    try command_set.append(.{ .str = "key3" });

    var result = cmd_handler.process(&command_set);
    defer cmd_handler.free(&command_set, &result);

    fixture.memory.?.flush();

    try std.testing.expectEqual(std.meta.activeTag(result.ok), .map);
    try std.testing.expectEqualStrings(result.ok.map.get("key").?.str, "value");
    try std.testing.expectEqualStrings(result.ok.map.get("key2").?.str, "value2");
    try std.testing.expectEqual(result.ok.map.get("key3").?, ZType{ .null = {} });
}

// Confirms MSET stores alternating key/value arguments.
test "should handle MSET command" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "MSET" });
    try command_set.append(.{ .str = "key" });
    try command_set.append(.{ .str = "value123" });

    const result = cmd_handler.process(&command_set);

    try std.testing.expectEqual(result.ok, ZType{ .sstr = "OK" });

    try std.testing.expectEqualStrings(
        (try storedValue(&fixture.memory.?.fabric, "key")).str,
        command_set.items[2].str,
    );
}

// Checks MSET requires at least one key/value pair.
test "should handle MSET return InvalidArgs when empty" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "MSET" });

    const result = cmd_handler.process(&command_set);

    try std.testing.expectEqual(result.err, error.InvalidArgs);
}

// Checks MSET rejects an unmatched key argument.
test "should handle MSET and return InvalidArgs when not even" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "MSET" });
    try command_set.append(.{ .str = "key" });

    const result = cmd_handler.process(&command_set);

    try std.testing.expectEqual(result.err, error.InvalidArgs);
}

// Checks MSET rejects non-string keys.
test "should handle MSET and return KeyNotString" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "MSET" });
    try command_set.append(.{ .sstr = "key" });
    try command_set.append(.{ .sstr = "value" });

    const result = cmd_handler.process(&command_set);

    try std.testing.expectEqual(result.err, error.KeyNotString);
}

test "MSETNX atomically inserts all pairs or none" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var handler = commands.Handler.init(fixture.allocator, fixture.context());

    const inserted = try runCommand(&handler, &.{
        .{ .str = "MSETNX" },
        .{ .str = "first" },
        .{ .str = "one" },
        .{ .str = "second" },
        .{ .int = 2 },
    });

    try std.testing.expectEqual(@as(i64, 1), inserted.ok.int);

    try std.testing.expectEqualStrings(
        "one",
        (try storedValue(&fixture.memory.?.fabric, "first")).str,
    );

    try std.testing.expectEqual(
        @as(i64, 2),
        (try storedValue(&fixture.memory.?.fabric, "second")).int,
    );

    const rejected = try runCommand(&handler, &.{
        .{ .str = "MSETNX" },
        .{ .str = "second" },
        .{ .int = 20 },
        .{ .str = "third" },
        .{ .str = "three" },
    });

    try std.testing.expectEqual(@as(i64, 0), rejected.ok.int);
    try std.testing.expectError(error.NotFound, storedValue(&fixture.memory.?.fabric, "third"));

    try std.testing.expectEqual(
        @as(i64, 2),
        (try storedValue(&fixture.memory.?.fabric, "second")).int,
    );

    try std.testing.expectEqual(
        error.InvalidArgs,
        (try runCommand(&handler, &.{.{ .str = "MSETNX" }})).err,
    );

    try std.testing.expectEqual(error.KeyNotString, (try runCommand(&handler, &.{
        .{ .str = "MSETNX" },
        .{ .int = 1 },
        .{ .str = "value" },
    })).err);
}

test "INCR and DECR support integers and encoded integer strings" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var handler = commands.Handler.init(fixture.allocator, fixture.context());

    try std.testing.expectEqual(@as(i64, 1), (try runCommand(&handler, &.{
        .{ .str = "INCR" },
        .{ .str = "missing" },
    })).ok.int);

    try std.testing.expectEqual(@as(i64, 0), (try runCommand(&handler, &.{
        .{ .str = "DECR" },
        .{ .str = "missing" },
    })).ok.int);

    try fixture.memory.?.put("encoded", .{ .str = "41" });

    try std.testing.expectEqual(@as(i64, 42), (try runCommand(&handler, &.{
        .{ .str = "INCR" },
        .{ .str = "encoded" },
    })).ok.int);

    try std.testing.expectEqualStrings(
        "42",
        (try storedValue(&fixture.memory.?.fabric, "encoded")).str,
    );

    try fixture.memory.?.put("not-integer", .{ .str = "nope" });

    try std.testing.expectEqual(error.InvalidType, (try runCommand(&handler, &.{
        .{ .str = "INCR" },
        .{ .str = "not-integer" },
    })).err);

    try fixture.memory.?.put("overflow", .{ .int = std.math.maxInt(i64) });

    try std.testing.expectEqual(error.InvalidType, (try runCommand(&handler, &.{
        .{ .str = "INCR" },
        .{ .str = "overflow" },
    })).err);
}

test "APPEND creates strings, extends values, and preserves expiry" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var handler = commands.Handler.init(fixture.allocator, fixture.context());

    try std.testing.expectEqual(@as(i64, 5), (try runCommand(&handler, &.{
        .{ .str = "APPEND" },
        .{ .str = "key" },
        .{ .str = "hello" },
    })).ok.int);

    const deadline = Memory.unixMillis() + 60_000;
    try fixture.memory.?.putExpiring("key", .{ .str = "hello" }, deadline);

    try std.testing.expectEqual(@as(i64, 11), (try runCommand(&handler, &.{
        .{ .str = "APPEND" },
        .{ .str = "key" },
        .{ .str = " world" },
    })).ok.int);

    try std.testing.expectEqualStrings(
        "hello world",
        (try storedValue(&fixture.memory.?.fabric, "key")).str,
    );

    try std.testing.expect(fixture.memory.?.ttl("key") > 0);

    try fixture.memory.?.put("number", .{ .int = 1 });

    try std.testing.expectEqual(error.InvalidType, (try runCommand(&handler, &.{
        .{ .str = "APPEND" },
        .{ .str = "number" },
        .{ .str = "2" },
    })).err);

    try std.testing.expectEqual(error.InvalidType, (try runCommand(&handler, &.{
        .{ .str = "APPEND" },
        .{ .str = "key" },
        .{ .int = 1 },
    })).err);
}

test "APPEND cannot make a string longer than a request" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    fixture.config.max_request_size = 8;

    var handler = commands.Handler.init(fixture.allocator, fixture.context());
    const grow = [_]ZType{ .{ .str = "APPEND" }, .{ .str = "key" }, .{ .str = "1234" } };
    for ([_]i64{ 4, 8 }) |length| {
        try std.testing.expectEqual(length, (try runCommand(&handler, &grow)).ok.int);
    }

    try std.testing.expectEqual(error.PayloadExceeded, (try runCommand(&handler, &grow)).err);
    try std.testing.expectEqualStrings(
        "12341234",
        (try storedValue(&fixture.memory.?.fabric, "key")).str,
    );

    // A journal written with a higher limit must not lose data.
    handler.replaying = true;
    try std.testing.expectEqual(@as(i64, 12), (try runCommand(&handler, &grow)).ok.int);

    handler.replaying = false;
    fixture.config.max_request_size = 0;
    try std.testing.expectEqual(@as(i64, 16), (try runCommand(&handler, &grow)).ok.int);
}

// Confirms KEYS returns all stored keys in the expected array.
test "should handle KEYS command" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    try fixture.memory.?.put("key", .{ .str = "value" });
    try fixture.memory.?.put("key2", .{ .str = "value2" });

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "KEYS" });

    var result = cmd_handler.process(&command_set);
    defer cmd_handler.free(&command_set, &result);

    fixture.memory.?.flush();

    // The order depends on the shards of the keys.
    const keys = result.ok.array.items;
    try std.testing.expectEqual(2, keys.len);

    const swapped = keys[0].str.len > keys[1].str.len;
    try std.testing.expectEqualStrings("key", keys[@intFromBool(swapped)].str);
    try std.testing.expectEqualStrings("key2", keys[@intFromBool(!swapped)].str);
}

// Checks KEYS returns an empty array for empty storage.
test "should handle KEYS command no data in storage" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "KEYS" });

    var expected = std.array_list.Managed(ZType).init(fixture.allocator);
    defer expected.deinit();

    var result = cmd_handler.process(&command_set);
    defer cmd_handler.free(&command_set, &result);

    try std.testing.expectEqual(result.ok.array.items.len, expected.items.len);
    try helper.expectEqualZTypes(result.ok, .{ .array = expected });
}

// Confirms LASTSAVE exposes the current persistence timestamp.
test "should handle LASTSAVE command" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const expected = fixture.memory.?.persister.last_save.load(.monotonic);

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "LASTSAVE" });

    const result = cmd_handler.process(&command_set);
    try helper.expectEqualZTypes(result.ok, .{ .int = expected });
}

// An empty snapshot is what makes a preceding FLUSH durable.
test "should SAVE an empty database" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "SAVE" });

    const result = cmd_handler.process(&command_set);

    try std.testing.expectEqualStrings("OK", result.ok.sstr);
}

// Checks SIZEOF reports encoded byte sizes for supported value types.
test "should handle SIZEOF command" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var my_map = ZType.Map.init(fixture.allocator);
    try my_map.put("123", .{ .int = 50 });
    defer my_map.deinit();

    var my_set = sets.Set(ZType).init(fixture.allocator);
    try my_set.insert(.{ .int = 50 });
    defer my_set.deinit();

    var my_uset = sets.SetUnordered(ZType).init(fixture.allocator);
    try my_uset.insert(.{ .int = 50 });
    defer my_uset.deinit();

    var my_array = std.array_list.Managed(ZType).init(fixture.allocator);
    try my_array.append(.{ .bool = false });
    try my_array.append(.{ .bool = true });
    defer my_array.deinit();

    try fixture.memory.?.put("map-key", .{ .map = my_map });
    try fixture.memory.?.put("array-key", .{ .array = my_array });
    try fixture.memory.?.put("set-key", .{ .set = my_set });
    try fixture.memory.?.put("uset-key", .{ .uset = my_uset });

    try fixture.memory.?.put("str-key", .{ .str = "test value" });
    try fixture.memory.?.put("simple-str-key", .{ .sstr = "test simple value" });

    try fixture.memory.?.put("int-key", .{ .int = 1025 });
    try fixture.memory.?.put("float-key", .{ .float = 809.6 });

    try fixture.memory.?.put("bool-key", .{ .bool = true });
    try fixture.memory.?.put("null-key", .{ .null = undefined });

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    // Strings

    try command_set.append(.{ .str = "SIZEOF" });
    try command_set.append(.{ .str = "str-key" });

    var result = cmd_handler.process(&command_set);
    try helper.expectEqualZTypes(result.ok, .{ .int = 10 });

    command_set.items[1] = .{ .str = "simple-str-key" };
    result = cmd_handler.process(&command_set);
    try helper.expectEqualZTypes(result.ok, .{ .int = 17 });

    // Numbers

    command_set.items[1] = .{ .str = "float-key" };
    result = cmd_handler.process(&command_set);
    try helper.expectEqualZTypes(result.ok, .{ .int = 8 });

    command_set.items[1] = .{ .str = "int-key" };
    result = cmd_handler.process(&command_set);
    try helper.expectEqualZTypes(result.ok, .{ .int = 8 });

    // Bool / Null

    command_set.items[1] = .{ .str = "bool-key" };
    result = cmd_handler.process(&command_set);
    try helper.expectEqualZTypes(result.ok, .{ .int = 1 });

    command_set.items[1] = .{ .str = "null-key" };
    result = cmd_handler.process(&command_set);
    try helper.expectEqualZTypes(result.ok, .{ .int = 0 });

    // Map / Array

    command_set.items[1] = .{ .str = "map-key" };
    result = cmd_handler.process(&command_set);
    try helper.expectEqualZTypes(result.ok, .{ .int = 1 });

    command_set.items[1] = .{ .str = "array-key" };
    result = cmd_handler.process(&command_set);
    try helper.expectEqualZTypes(result.ok, .{ .int = 2 });

    command_set.items[1] = .{ .str = "set-key" };
    result = cmd_handler.process(&command_set);
    try helper.expectEqualZTypes(result.ok, .{ .int = 1 });

    command_set.items[1] = .{ .str = "uset-key" };
    result = cmd_handler.process(&command_set);
    try helper.expectEqualZTypes(result.ok, .{ .int = 1 });
}

// Checks SIZEOF reports NotFound for an absent key.
test "should return error.NotFound for non existing during SIZEOF command" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "SIZEOF" });
    try command_set.append(.{ .str = "null-key" });

    const result = cmd_handler.process(&command_set);
    try std.testing.expectEqual(result.err, error.NotFound);
}

// Confirms ECHO preserves both string and simple-string response types.
test "should handle ECHO command" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "ECHO" });
    try command_set.append(.{ .str = "Hello World!" });

    var result = cmd_handler.process(&command_set);
    try helper.expectEqualZTypes(result.ok, .{ .str = "Hello World!" });

    // Simple string case.
    command_set.items[1] = .{ .sstr = "Hello Mars!" };
    result = cmd_handler.process(&command_set);
    try helper.expectEqualZTypes(result.ok, .{ .sstr = "Hello Mars!" });
}

// Checks ECHO rejects a non-string argument.
test "should ECHO return error.KeyNotString" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "ECHO" });
    try command_set.append(.{ .int = 5 });

    const result = cmd_handler.process(&command_set);
    try std.testing.expectEqual(result.err, error.KeyNotString);
}

// Confirms RENAME moves a value to the destination key.
test "should handle RENAME command" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    try fixture.memory.?.put("key", .{ .bool = true });

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "RENAME" });
    try command_set.append(.{ .str = "key" });
    try command_set.append(.{ .str = "key2" });

    const result = cmd_handler.process(&command_set);

    try helper.expectEqualZTypes(result.ok, .{ .sstr = "OK" });

    try helper.expectEqualZTypes(
        try storedValue(&fixture.memory.?.fabric, "key2"),
        .{ .bool = true },
    );
}

// Checks RENAME reports NotFound when the source key is absent.
test "should RENAME return error.NotFound" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "RENAME" });
    try command_set.append(.{ .str = "key" });
    try command_set.append(.{ .str = "key2" });

    const result = cmd_handler.process(&command_set);
    try std.testing.expectEqual(result.err, error.NotFound);
}

// Checks RENAME rejects a missing destination key.
test "should RENAME return error.InvalidCommand" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "RENAME" });
    try command_set.append(.{ .str = "key" });

    const result = cmd_handler.process(&command_set);
    try std.testing.expectEqual(result.err, error.InvalidCommand);
}

// Checks RENAME rejects non-string source or destination keys.
test "should RENAME return error.KeyNotString" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "RENAME" });
    try command_set.append(.{ .int = 50 });
    try command_set.append(.{ .int = 10 });

    var result = cmd_handler.process(&command_set);
    try std.testing.expectEqual(result.err, error.KeyNotString);

    // To test second key.
    command_set.items[1] = .{ .str = "testkey" };
    result = cmd_handler.process(&command_set);
    try std.testing.expectEqual(result.err, error.KeyNotString);
}

// Confirms COPY creates a destination with the source value.
test "should handle COPY command" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    try fixture.memory.?.put("test", .{ .int = 10 });

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "COPY" });
    try command_set.append(.{ .str = "test" });
    try command_set.append(.{ .str = "testcopy" });

    const result = cmd_handler.process(&command_set);
    try helper.expectEqualZTypes(result.ok, .{ .str = "OK" });

    try helper.expectEqualZTypes(
        try storedValue(&fixture.memory.?.fabric, "testcopy"),
        .{ .int = 10 },
    );
}

// Checks COPY with REPLACE overwrites an existing destination.
test "should handle COPY command with REPLACE param" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    try fixture.memory.?.put("test", .{ .int = 1 });
    try fixture.memory.?.put("test2", .{ .int = 2 });

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "COPY" });
    try command_set.append(.{ .str = "test" });
    try command_set.append(.{ .str = "test2" });
    try command_set.append(.{ .str = "REPLACE" });

    const result = cmd_handler.process(&command_set);
    try helper.expectEqualZTypes(result.ok, .{ .str = "OK" });
    try helper.expectEqualZTypes(try storedValue(&fixture.memory.?.fabric, "test2"), .{ .int = 1 });
}

// Checks COPY rejects a request missing its destination.
test "should COPY return error.InvalidCommand" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "COPY" });
    try command_set.append(.{ .str = "test" });

    const result = cmd_handler.process(&command_set);
    try std.testing.expectEqual(result.err, error.InvalidCommand);
}

// Checks COPY rejects non-string source, destination, or modifier arguments.
test "should COPY return error.KeyNotString" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());

    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "COPY" });
    try command_set.append(.{ .float = 0.1 });
    try command_set.append(.{ .float = 0.2 });
    try command_set.append(.{ .float = 0.3 });

    var result = cmd_handler.process(&command_set);
    try std.testing.expectEqual(result.err, error.KeyNotString);

    command_set.items[1] = .{ .str = "strparam" };
    result = cmd_handler.process(&command_set);
    try std.testing.expectEqual(result.err, error.KeyNotString);
}

test "COPY rejects anything but REPLACE as its third argument" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    try fixture.memory.?.put("from", .{ .int = 1 });
    try fixture.memory.?.put("to", .{ .int = 2 });

    var handler = commands.Handler.init(fixture.allocator, fixture.context());

    const copy: [3]ZType = .{ .{ .str = "COPY" }, .{ .str = "from" }, .{ .str = "to" } };
    for ([_]ZType{
        .{ .str = "REPLACED" },
        .{ .str = "" },
        .{ .sstr = "REPLACE" },
        .{ .int = 1 },
        .null,
    }) |modifier| {
        try std.testing.expectEqual(
            error.InvalidCommand,
            (try runCommand(&handler, &(copy ++ .{modifier}))).err,
        );
    }

    try std.testing.expectEqual(@as(i64, 2), (try storedValue(&fixture.memory.?.fabric, "to")).int);
    _ = (try runCommand(&handler, &(copy ++ .{ZType{ .str = "replace" }}))).ok;
    try std.testing.expectEqual(@as(i64, 1), (try storedValue(&fixture.memory.?.fabric, "to")).int);
}

// Checks COPY without REPLACE rejects an existing destination.
test "should COPY return error.BusyKey" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    try fixture.memory.?.put("test", .{ .int = 1 });
    try fixture.memory.?.put("test2", .{ .int = 2 });

    var cmd_handler = commands.Handler.init(fixture.allocator, fixture.context());
    var command_set = std.array_list.Managed(ZType).init(fixture.allocator);
    defer command_set.deinit();

    try command_set.append(.{ .str = "COPY" });
    try command_set.append(.{ .str = "test" });
    try command_set.append(.{ .str = "test2" });

    const result = cmd_handler.process(&command_set);
    try std.testing.expectEqual(result.err, error.BusyKey);
}
