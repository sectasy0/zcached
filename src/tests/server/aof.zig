const std = @import("std");
const fs = @import("fs");
const runtime_io = @import("runtime_io");
const AOF = @import("../../server/storage/aof.zig");
const Context = @import("../../server/context.zig");
const journal_record = @import("../../server/storage/journal_record.zig");
const replay = @import("../../server/processing/replay.zig").replay;
const Commands = @import("../../server/processing/commands.zig");
const Memory = @import("../../server/storage/memory.zig");
const fixtures = @import("../fixtures.zig");
const ContextFixture = fixtures.ContextFixture;
const storedValue = fixtures.storedValue;
const ZType = @import("../../protocol/types.zig").ZType;

const HEADER_SIZE = journal_record.HEADER_SIZE;

/// Returns the journal record of one command. Inline, so that its bytes are known at
/// compile time.
inline fn recordOf(comptime command: []const u8) *const [HEADER_SIZE + command.len]u8 {
    const record = comptime record: {
        @setEvalBranchQuota(100_000);

        break :record journal_record.headerOf(command) ++ command[0..command.len].*;
    };

    return &record;
}

fn appendAOFBytes(ptr: *anyopaque, bytes: []const u8) anyerror!void {
    const aof: *AOF = @ptrCast(@alignCast(ptr));
    try aof.append(bytes);
}

fn aofWriter(aof: *AOF) Context.AOFWriter {
    return .{ .ptr = aof, .append_bytes = appendAOFBytes };
}

fn uniquePath(allocator: std.mem.Allocator) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "tmp/aof-test-{d}.aof",
        .{runtime_io.timestampNanoseconds()},
    );
}

fn configureAOF(
    fixture: *ContextFixture,
    path: []const u8,
    strategy: AOF.Strategy,
) !void {
    if (fixture.config.aof.path) |configured_path| {
        fixture.allocator.free(configured_path);
    }

    fixture.config.aof.path = try fixture.allocator.dupe(u8, path);
    fixture.config.aof.flush_strategy = strategy;
}

fn fileSize(path: []const u8) !u64 {
    const file = try fs.cwd().openFile(path, .{});
    defer file.close();

    return (try file.stat()).size;
}

fn bufferedBytes(aof: *AOF) u64 {
    return aof.pendingBytes();
}

fn processCommand(
    handler: *Commands.Handler,
    allocator: std.mem.Allocator,
    items: []const ZType,
) !void {
    var command = std.array_list.Managed(ZType).init(allocator);
    defer command.deinit();

    try command.appendSlice(items);

    var result = handler.process(&command);
    if (result == .err) return result.err;

    handler.free(&command, &result);
}

fn crc32(bytes: []const u8) u32 {
    var crc = std.hash.Crc32.init();
    crc.update(bytes);

    return crc.final();
}

fn keyDeadline(fixture: *ContextFixture, key: []const u8) !i64 {
    var iter = fixture.memory.?.iterator();
    defer iter.deinit();

    while (iter.next()) |entry| {
        if (std.mem.eql(u8, entry.key, key)) return entry.expired_at;
    }

    return error.NotFound;
}

test "concurrent mutations replay in the same order as memory" {
    const Gate = struct {
        aof: *AOF,
        calls: std.atomic.Value(usize) = .init(0),
        first_entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        second_entered: std.Io.Event = .unset,

        fn append(ptr: *anyopaque, bytes: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (self.calls.fetchAdd(1, .seq_cst) == 0) {
                self.first_entered.set(std.testing.io);
                self.release.waitUncancelable(std.testing.io);
            } else {
                self.second_entered.set(std.testing.io);
            }

            try self.aof.append(bytes);
        }
    };

    const Worker = struct {
        context: Context,
        value: i64,
        started: std.Io.Event = .unset,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.started.set(std.testing.io);

            var handler = Commands.Handler.init(std.heap.page_allocator, self.context);
            processCommand(&handler, std.heap.page_allocator, &.{
                .{ .str = "SET" },
                .{ .str = "key" },
                .{ .int = self.value },
            }) catch |err| {
                self.failure = err;
            };
        }
    };

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    var context = fixture.context();
    var aof = try AOF.init(fixture.allocator, context);
    defer aof.deinit();

    var gate: Gate = .{ .aof = &aof };
    context.resources.aof = .{ .ptr = &gate, .append_bytes = Gate.append };

    var first: Worker = .{ .context = context, .value = 1 };
    var second: Worker = .{ .context = context, .value = 2 };
    var first_thread: ?std.Thread = try .spawn(.{}, Worker.run, .{&first});
    var second_thread: ?std.Thread = null;
    defer {
        gate.release.set(std.testing.io);

        if (first_thread) |thread| {
            thread.join();
        }

        if (second_thread) |thread| {
            thread.join();
        }
    }

    try gate.first_entered.waitTimeout(
        std.testing.io,
        .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } },
    );

    second_thread = try .spawn(.{}, Worker.run, .{&second});

    try second.started.waitTimeout(
        std.testing.io,
        .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } },
    );

    try std.testing.expectError(
        error.Timeout,
        gate.second_entered.waitTimeout(
            std.testing.io,
            .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } },
        ),
    );

    gate.release.set(std.testing.io);
    first_thread.?.join();
    first_thread = null;
    second_thread.?.join();
    second_thread = null;
    if (first.failure) |err| return err;
    if (second.failure) |err| return err;

    try std.testing.expectEqual(
        @as(i64, 2),
        (try storedValue(&fixture.memory.?.fabric, "key")).int,
    );

    fixture.memory.?.flush();
    try replay(&aof);

    try std.testing.expectEqual(
        @as(i64, 2),
        (try storedValue(&fixture.memory.?.fabric, "key")).int,
    );
}

test "automatic AOF rewrite does not replay buffered mutations twice" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .everysec);
    fixture.config.aof.rewrite_min_size = std.math.maxInt(usize);

    var context = fixture.context();
    var aof = try AOF.init(fixture.allocator, context);
    defer aof.deinit();

    context.resources.aof = aofWriter(&aof);

    var handler = Commands.Handler.init(fixture.allocator, context);
    try processCommand(
        &handler,
        fixture.allocator,
        &.{ .{ .str = "SET" }, .{ .str = "count" }, .{ .int = 1 } },
    );

    try aof.flush();
    fixture.config.aof.rewrite_min_size = 1;
    aof.check_size_at.store(0, .monotonic);
    try processCommand(&handler, fixture.allocator, &.{ .{ .str = "INCR" }, .{ .str = "count" } });

    const deadline = runtime_io.timestampNanoseconds() + 3 * std.time.ns_per_s;
    while (aof.rewrite_in_progress.load(.seq_cst) and
        runtime_io.timestampNanoseconds() < deadline)
    {
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }

    try std.testing.expect(!aof.rewrite_in_progress.load(.seq_cst));
    try std.testing.expect(aof.last_rewrite_size.load(.seq_cst) > 0);
    fixture.memory.?.flush();
    try replay(&aof);

    try std.testing.expectEqual(
        @as(i64, 2),
        (try storedValue(&fixture.memory.?.fabric, "count")).int,
    );
}

test "AOF baseline makes replay independent of a newer snapshot" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    var context = fixture.context();
    var aof = try AOF.init(fixture.allocator, context);
    defer aof.deinit();

    context.resources.aof = aofWriter(&aof);

    var handler = Commands.Handler.init(fixture.allocator, context);

    try fixture.memory.?.put("count", .{ .int = 1 });
    try std.testing.expect(!try aof.hasBaseline());
    try aof.ensureBaseline();
    try std.testing.expect(try aof.hasBaseline());
    try processCommand(&handler, fixture.allocator, &.{ .{ .str = "INCR" }, .{ .str = "count" } });
    try fixture.memory.?.put("count", .{ .int = 9 });
    try replay(&aof);

    try std.testing.expectEqual(
        @as(i64, 2),
        (try storedValue(&fixture.memory.?.fabric, "count")).int,
    );
}

test "failed AOF baseline creation leaves the original journal intact" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    const rewrite_path = try std.fmt.allocPrint(fixture.allocator, "{s}.rewrite", .{path});
    defer fixture.allocator.free(rewrite_path);
    defer fs.cwd().deleteFile(rewrite_path) catch {};

    try configureAOF(&fixture, path, .always);

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    const command = "*3\r\n$3\r\nSET\r\n$3\r\nkey\r\n:1\r\n";
    const original = recordOf(command);
    try aof.append(command);
    try replay(&aof);

    const Fault = enum { write, sync, rename };
    for ([_]Fault{ .write, .sync, .rename }) |fault| {
        var disk: fixtures.DiskFull = .{
            .remaining = if (fault == .write) 0 else std.math.maxInt(usize),
            .fail_sync = fault == .sync,
            .fail_rename = fault == .rename,
            .ignored_file = fixture.logger.file.inner.handle,
        };

        disk.start();
        defer disk.stop();

        try std.testing.expectError(error.AofBaselineFailed, aof.ensureBaseline());
    }

    const journal = try fs.cwd().openFile(path, .{});
    defer journal.close();

    var actual: [original.len]u8 = undefined;
    try std.testing.expectEqual(@as(u64, original.len), try fileSize(path));
    try std.testing.expectEqual(original.len, try journal.readAll(&actual));
    try std.testing.expectEqualSlices(u8, original, &actual);

    try std.testing.expectEqual(
        @as(i64, 1),
        (try storedValue(&fixture.memory.?.fabric, "key")).int,
    );

    try aof.ensureBaseline();
    try std.testing.expect(try aof.hasBaseline());
}

test "AOF records GSET only when it replaces a missing or expired key" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    var context = fixture.context();
    var aof = try AOF.init(fixture.allocator, context);
    defer aof.deinit();

    context.resources.aof = aofWriter(&aof);

    var handler = Commands.Handler.init(fixture.allocator, context);
    const memory = &fixture.memory.?;
    const key: ZType = .{ .str = "key" };
    try aof.appendCommand(&.{
        .{ .str = "SET" },
        key,
        .{ .int = 1 },
        .{ .str = "PXAT" },
        .{ .int = 1 },
    });

    try memory.putExpiring(key.str, .{ .int = 1 }, 1);

    const original_size = try fileSize(path);

    try processCommand(&handler, fixture.allocator, &.{ .{ .str = "GSET" }, key, .{ .int = 2 } });
    try std.testing.expectEqual(@as(i64, -1), memory.ttl(key.str));

    const inserted_size = try fileSize(path);
    try std.testing.expect(inserted_size > original_size);
    try processCommand(&handler, fixture.allocator, &.{ .{ .str = "GSET" }, key, .{ .int = 3 } });
    try std.testing.expectEqual(inserted_size, try fileSize(path));

    memory.flush();
    try replay(&aof);
    try std.testing.expectEqual(@as(i64, 2), (try storedValue(&memory.fabric, key.str)).int);
    try std.testing.expectEqual(@as(i64, -1), memory.ttl(key.str));
}

test "AOF preserves absolute TTLs through replay and compaction" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    var context = fixture.context();
    var aof = try AOF.init(fixture.allocator, context);
    defer aof.deinit();

    context.resources.aof = aofWriter(&aof);

    var handler = Commands.Handler.init(fixture.allocator, context);
    try processCommand(
        &handler,
        fixture.allocator,
        &.{
            .{ .str = "SET" },
            .{ .str = "live" },
            .{ .int = 12 },
            .{ .str = "PX" },
            .{ .int = 60_000 },
        },
    );

    try processCommand(
        &handler,
        fixture.allocator,
        &.{ .{ .str = "SET" }, .{ .str = "persisted" }, .{ .int = 7 } },
    );

    try processCommand(
        &handler,
        fixture.allocator,
        &.{ .{ .str = "EXPIRE" }, .{ .str = "persisted" }, .{ .int = 60 } },
    );

    try processCommand(
        &handler,
        fixture.allocator,
        &.{ .{ .str = "PERSIST" }, .{ .str = "persisted" } },
    );

    try processCommand(
        &handler,
        fixture.allocator,
        &.{ .{ .str = "SET" }, .{ .str = "timed" }, .{ .int = 8 } },
    );

    try processCommand(
        &handler,
        fixture.allocator,
        &.{ .{ .str = "EXPIRE" }, .{ .str = "timed" }, .{ .int = 60 } },
    );

    const memory = &fixture.memory.?;
    const deadline = try keyDeadline(&fixture, "live");
    const timed_deadline = try keyDeadline(&fixture, "timed");
    try std.testing.expect(deadline > 0);
    try std.testing.expect(timed_deadline > 0);

    // COPY succeeds without REPLACE because the existing target has expired.
    try aof.appendCommand(&.{
        .{ .str = "SET" },
        .{ .str = "copied" },
        .{ .int = 2 },
        .{ .str = "PXAT" },
        .{ .int = 1 },
    });

    try memory.putExpiring("copied", .{ .int = 2 }, 1);

    try processCommand(
        &handler,
        fixture.allocator,
        &.{ .{ .str = "COPY" }, .{ .str = "live" }, .{ .str = "copied" } },
    );

    // Historical rename must replace the destination even if its source expired
    // while the server was offline.
    try aof.appendCommand(&.{
        .{ .str = "SET" },
        .{ .str = "old" },
        .{ .int = 1 },
        .{ .str = "PXAT" },
        .{ .int = 1 },
    });

    try aof.appendCommand(&.{ .{ .str = "SET" }, .{ .str = "destination" }, .{ .int = 2 } });
    try aof.appendCommand(&.{ .{ .str = "RENAME" }, .{ .str = "old" }, .{ .str = "destination" } });
    memory.flush();

    for (0..2) |pass| {
        if (pass == 1) {
            aof.rewrite();
            try std.testing.expect(aof.last_rewrite_size.load(.seq_cst) > 0);
            memory.flush();

            // Simulate an older snapshot overlaid by the compacted AOF.
            try memory.put("destination", .{ .int = 2 });
        }

        try replay(&aof);
        try std.testing.expectError(error.NotFound, storedValue(&memory.fabric, "destination"));
        try std.testing.expectError(error.NotFound, storedValue(&memory.fabric, "old"));
        try std.testing.expectEqual(@as(i64, -1), memory.ttl("persisted"));
        try std.testing.expectEqual(deadline, try keyDeadline(&fixture, "live"));
        try std.testing.expectEqual(deadline, try keyDeadline(&fixture, "copied"));
        try std.testing.expectEqual(timed_deadline, try keyDeadline(&fixture, "timed"));
        try std.testing.expectEqual(@as(i64, 12), (try storedValue(&memory.fabric, "copied")).int);
    }
}

test "AOF replays GETEX expiry, persistence and immediate deletion" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    var context = fixture.context();
    var aof = try AOF.init(fixture.allocator, context);
    defer aof.deinit();

    context.resources.aof = aofWriter(&aof);

    var handler = Commands.Handler.init(fixture.allocator, context);
    const memory = &fixture.memory.?;

    try processCommand(
        &handler,
        fixture.allocator,
        &.{ .{ .str = "SET" }, .{ .str = "live" }, .{ .str = "value" } },
    );

    try processCommand(
        &handler,
        fixture.allocator,
        &.{ .{ .str = "GETEX" }, .{ .str = "live" }, .{ .str = "PX" }, .{ .int = 60_000 } },
    );

    const deadline = try keyDeadline(&fixture, "live");

    try processCommand(
        &handler,
        fixture.allocator,
        &.{
            .{ .str = "SET" },
            .{ .str = "kept" },
            .{ .str = "value" },
            .{ .str = "EX" },
            .{ .int = 60 },
        },
    );

    try processCommand(
        &handler,
        fixture.allocator,
        &.{ .{ .str = "GETEX" }, .{ .str = "kept" }, .{ .str = "PERSIST" } },
    );

    try processCommand(
        &handler,
        fixture.allocator,
        &.{ .{ .str = "SET" }, .{ .str = "deleted" }, .{ .str = "value" } },
    );

    try processCommand(
        &handler,
        fixture.allocator,
        &.{ .{ .str = "GETEX" }, .{ .str = "deleted" }, .{ .str = "PXAT" }, .{ .int = 1 } },
    );

    const size = try fileSize(path);

    try processCommand(
        &handler,
        fixture.allocator,
        &.{ .{ .str = "GETEX" }, .{ .str = "missing" } },
    );

    try processCommand(
        &handler,
        fixture.allocator,
        &.{ .{ .str = "GETEX" }, .{ .str = "kept" }, .{ .str = "PERSIST" } },
    );

    try std.testing.expectEqual(size, try fileSize(path));

    memory.flush();
    try replay(&aof);
    try std.testing.expectEqualStrings("value", (try storedValue(&memory.fabric, "live")).str);
    try std.testing.expectEqual(deadline, try keyDeadline(&fixture, "live"));
    try std.testing.expectEqual(@as(i64, -1), memory.ttl("kept"));
    try std.testing.expectError(error.NotFound, storedValue(&memory.fabric, "deleted"));
}

test "AOF replays historical snapshot keys and does not drop writes at the memory limit" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    const snapshot_path = try std.fmt.allocPrint(
        fixture.allocator,
        "tmp/aof-snapshot-{d}",
        .{runtime_io.timestampNanoseconds()},
    );
    defer fixture.allocator.free(snapshot_path);

    try fs.cwd().makePath(snapshot_path);
    defer fs.cwd().deleteTree(snapshot_path) catch {};

    var dir = try fs.cwd().openDir(snapshot_path, .{});
    defer dir.close();

    {
        const file = try dir.createFile("dump_1.zcpf", .{});
        defer file.close();

        const body = "$3\r\nold\r\n:1\r\n:1\r\n$4\r\ndest\r\n:2\r\n:0\r\n";
        var payload: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(
            &payload,
            "zcpf%2\r\n:{x:0>8}\r\n{s}",
            .{ crc32(body), body },
        );

        try file.writeAll(text);
    }

    const memory = &fixture.memory.?;
    fixture.snapshot.?.path = snapshot_path;
    try fixture.snapshot.?.loadForReplay(&memory.fabric);
    memory.fabric.limit = memory.fabric.memoryUsed();

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    try aof.appendCommand(&.{ .{ .str = "RENAME" }, .{ .str = "old" }, .{ .str = "dest" } });
    try aof.appendCommand(&.{ .{ .str = "SET" }, .{ .str = "survivor" }, .{ .int = 3 } });
    try replay(&aof);

    try std.testing.expectError(error.NotFound, storedValue(&memory.fabric, "dest"));
    try std.testing.expectEqual(@as(i64, 3), (try storedValue(&memory.fabric, "survivor")).int);
    memory.fabric.limit = memory.fabric.memoryUsed();
    try std.testing.expectError(error.MemoryLimitExceeded, memory.put("new", .{ .int = 4 }));
}

test "AOF rewrite snapshots every shard and replays into a different shard count" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    fixture.config.memory.shard_count = 3;
    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    const rewrite_path = try std.fmt.allocPrint(fixture.allocator, "{s}.rewrite", .{path});
    defer fixture.allocator.free(rewrite_path);
    defer fs.cwd().deleteFile(rewrite_path) catch {};

    try configureAOF(&fixture, path, .everysec);

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    for (0..128) |index| {
        var buffer: [32]u8 = undefined;
        const key = try std.fmt.bufPrint(&buffer, "rewrite-key-{d}", .{index});
        try fixture.memory.?.put(key, .{ .int = @intCast(index) });
    }

    for (fixture.memory.?.fabric.shards) |*shard| {
        try std.testing.expect(shard.map.count() > 0);
    }

    aof.rewrite();
    try std.testing.expect(aof.last_rewrite_size.load(.seq_cst) > 0);
    try std.testing.expectEqual(aof.last_rewrite_size.load(.seq_cst), try fileSize(path));
    fixture.config.memory.shard_count = 5;
    try fixture.create_memory();
    try replay(&aof);
    try std.testing.expectEqual(@as(i64, 128), fixture.memory.?.size());

    for (0..128) |index| {
        var buffer: [32]u8 = undefined;
        const key = try std.fmt.bufPrint(&buffer, "rewrite-key-{d}", .{index});
        try std.testing.expectEqual(
            @as(i64, @intCast(index)),
            (try storedValue(&fixture.memory.?.fabric, key)).int,
        );
    }
}

// Verifies successful mutations are journaled and replay restores the final key state.
test "AOF stores successful mutations and replays them from configured path" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .everysec);

    var context: Context = fixture.context();
    var aof = try AOF.init(fixture.allocator, context);
    defer aof.deinit();

    context.resources.aof = aofWriter(&aof);

    var handler = Commands.Handler.init(fixture.allocator, context);
    try processCommand(&handler, fixture.allocator, &.{
        .{ .str = "SET" },
        .{ .str = "original" },
        .{ .str = "original-value" },
    });

    try processCommand(&handler, fixture.allocator, &.{
        .{ .str = "MSET" },
        .{ .str = "alpha" },
        .{ .str = "first" },
        .{ .str = "beta" },
        .{ .str = "second" },
    });

    try processCommand(&handler, fixture.allocator, &.{
        .{ .str = "MSETNX" },
        .{ .str = "counter" },
        .{ .int = 40 },
        .{ .str = "message" },
        .{ .str = "hello" },
    });

    try processCommand(&handler, fixture.allocator, &.{
        .{ .str = "INCR" },
        .{ .str = "counter" },
    });

    try processCommand(&handler, fixture.allocator, &.{
        .{ .str = "DECR" },
        .{ .str = "counter" },
    });

    try processCommand(&handler, fixture.allocator, &.{
        .{ .str = "APPEND" },
        .{ .str = "message" },
        .{ .str = " world" },
    });

    try processCommand(&handler, fixture.allocator, &.{
        .{ .str = "RENAME" },
        .{ .str = "original" },
        .{ .str = "renamed" },
    });

    try processCommand(&handler, fixture.allocator, &.{
        .{ .str = "COPY" },
        .{ .str = "alpha" },
        .{ .str = "copied" },
    });

    try processCommand(&handler, fixture.allocator, &.{
        .{ .str = "DELETE" },
        .{ .str = "beta" },
    });

    fixture.memory.?.flush();
    try aof.flush();
    try replay(&aof);

    try std.testing.expectEqualStrings(
        "original-value",
        (try storedValue(&fixture.memory.?.fabric, "renamed")).str,
    );

    try std.testing.expectEqualStrings(
        "first",
        (try storedValue(&fixture.memory.?.fabric, "alpha")).str,
    );

    try std.testing.expectEqualStrings(
        "first",
        (try storedValue(&fixture.memory.?.fabric, "copied")).str,
    );

    try std.testing.expectEqual(
        @as(i64, 40),
        (try storedValue(&fixture.memory.?.fabric, "counter")).int,
    );

    try std.testing.expectEqualStrings(
        "hello world",
        (try storedValue(&fixture.memory.?.fabric, "message")).str,
    );

    try std.testing.expectError(error.NotFound, storedValue(&fixture.memory.?.fabric, "original"));
    try std.testing.expectError(error.NotFound, storedValue(&fixture.memory.?.fabric, "beta"));

    try processCommand(&handler, fixture.allocator, &.{.{ .str = "FLUSH" }});
    fixture.memory.?.flush();
    try aof.flush();
    try replay(&aof);
    try std.testing.expectEqual(@as(i64, 0), fixture.memory.?.size());
}

// Checks the always policy writes each append to disk immediately.
test "always strategy flushes each append immediately" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    try aof.append("x");
    try std.testing.expectEqual(@as(u64, HEADER_SIZE + 1), try fileSize(path));
    try std.testing.expectEqual(@as(u64, 0), aof.pendingBytes());
}

// Records of any size are preserved until the flush, in order.
test "everysec preserves pending records larger than a chunk" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch |err| std.log.err(
        "Failed to remove AOF test file: {any}",
        .{err},
    );

    try configureAOF(&fixture, path, .everysec);

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    const payload = try fixture.allocator.alloc(u8, fixture.config.aof.buffer_size * 2);
    defer fixture.allocator.free(payload);

    @memset(payload, 'x');
    try aof.append("first");
    try aof.append(payload);
    try aof.append("last");

    const expected_size = 3 * HEADER_SIZE + "first".len + payload.len + "last".len;
    try std.testing.expectEqual(@as(u64, expected_size), aof.pendingBytes());
    try std.testing.expectEqual(@as(u64, 0), try fileSize(path));
    try aof.flush();
    try std.testing.expectEqual(expected_size, try fileSize(path));
    try std.testing.expectEqual(@as(u64, 0), aof.pendingBytes());

    const file = try fs.cwd().openFile(path, .{});
    defer file.close();

    const bytes = try fixture.allocator.alloc(u8, expected_size);
    defer fixture.allocator.free(bytes);

    try std.testing.expectEqual(expected_size, try file.readAll(bytes));

    const first = recordOf("first");
    const last = recordOf("last");
    try std.testing.expectEqualSlices(u8, first, bytes[0..first.len]);
    try std.testing.expectEqualSlices(u8, last, bytes[bytes.len - last.len ..]);

    try std.testing.expectEqualSlices(
        u8,
        payload,
        bytes[first.len + HEADER_SIZE .. bytes.len - last.len],
    );
}

test "AOF uses configured buffer and rewrite sizes" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    fixture.config.aof.buffer_size = 1024;
    fixture.config.aof.buffer_max_size = 2048;
    fixture.config.aof.auto_flush_threshold = 16;
    fixture.config.aof.rewrite_buffer_size = 512;
    fixture.config.aof.rewrite_buffer_max_size = 1024;

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .auto);

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    try std.testing.expectEqual(@as(usize, 1024), aof.queue.chunk_size);
    try std.testing.expectEqual(@as(usize, 2), aof.queue.retained_chunks);
    try std.testing.expect(aof.rewrite_buffer.capacity >= 512);
    try std.testing.expectEqual(@as(usize, 1024), aof.rewrite_buffer_max_size);
    try std.testing.expectEqual(@as(usize, 16), aof.auto_flush_threshold);

    try aof.append("x");
    try std.testing.expectEqual(@as(u64, 0), try fileSize(path));
    try aof.append("123456789012345");
    try std.testing.expect((try fileSize(path)) > 0);
}

// Checks automatic flushing occurs only when the configured buffer threshold is reached.
test "auto strategy flushes when the buffer threshold is reached" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .auto);

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    const below_threshold = try fixture.allocator.alloc(u8, 4095 - HEADER_SIZE);
    defer fixture.allocator.free(below_threshold);

    @memset(below_threshold, 'x');
    try aof.append(below_threshold);
    try std.testing.expectEqual(@as(u64, 0), try fileSize(path));
    try std.testing.expectEqual(@as(u64, 4095), aof.pendingBytes());

    try aof.append("x");
    try std.testing.expectEqual(@as(u64, 4095 + HEADER_SIZE + 1), try fileSize(path));
    try std.testing.expectEqual(@as(u64, 0), aof.pendingBytes());
}

test "auto strategy flushes in the background and bounds the pending bytes" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .auto);

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    try aof.start();

    const record = try fixture.allocator.alloc(u8, 64 * 1024);
    defer fixture.allocator.free(record);

    @memset(record, 'x');

    {
        // While the disk is busy, mutations below the limit do not wait for it.
        aof.flush_mutex.lock();
        defer aof.flush_mutex.unlock();

        while (aof.pendingBytes() + record.len + HEADER_SIZE <= AOF.AUTO_PENDING_LIMIT) {
            try aof.append(record);
        }

        try std.testing.expectEqual(@as(u64, 0), try fileSize(path));
    }

    for (0..200) |_| {
        try aof.append(record);
        try std.testing.expect(aof.pendingBytes() <= AOF.AUTO_PENDING_LIMIT);
    }

    const deadline = runtime_io.timestampNanoseconds() + 5 * std.time.ns_per_s;
    while (aof.pendingBytes() != 0 and runtime_io.timestampNanoseconds() < deadline) {
        runtime_io.sleepNanoseconds(std.time.ns_per_ms);
    }

    try std.testing.expectEqual(@as(u64, 0), aof.pendingBytes());
    try std.testing.expectEqual(aof.size(), try fileSize(path));
}

test "everysec writes full chunks before the next sync and reuses them" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    // Without its worker, the background queue never flushes.
    defer fixture.agent.deinit();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .everysec);
    fixture.config.aof.buffer_size = 1024;
    fixture.config.aof.buffer_max_size = 4096;

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    try aof.start();

    const record: [100 - HEADER_SIZE]u8 = @splat('x');
    const expected = 10 * (record.len + HEADER_SIZE);
    for (1..1001) |count| {
        try aof.append(&record);
        if (count % 10 != 0) continue;

        // Ten records fill a chunk; the last one stays in memory.
        const written = (count / 10 - 1) * expected;
        const deadline = runtime_io.timestampNanoseconds() + 5 * std.time.ns_per_s;
        while (try fileSize(path) < written and runtime_io.timestampNanoseconds() < deadline) {
            runtime_io.sleepNanoseconds(std.time.ns_per_ms / 10);
        }

        try std.testing.expectEqual(@as(u64, written), try fileSize(path));
    }

    {
        aof.mutex.lock();
        defer aof.mutex.unlock();

        try std.testing.expect(aof.queue.free_count <= 4);
    }

    // Written is not durable.
    try std.testing.expectEqual(@as(u64, 100 * expected), aof.pendingBytes());
    try aof.flush();
    try std.testing.expectEqual(@as(u64, 0), aof.pendingBytes());
    try std.testing.expectEqual(@as(u64, 100 * expected), try fileSize(path));
    try std.testing.expectEqual(aof.size(), try fileSize(path));
}

// Blocks the database worker so the test can prove every-second flushing uses that queue.
test "everysec flush waits for the database queue instead of a dedicated thread" {
    const io = runtime_io.get();
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    defer fixture.agent.deinit();

    var entered: std.Io.Event = .unset;
    var release: std.Io.Event = .unset;
    defer release.set(io);

    // Synchronizes the worker start with the test and holds it until explicitly released.
    const Blocker = struct {
        // Signals entry, then waits without cancellation for the release event.
        fn run(started: *std.Io.Event, finish: *std.Io.Event) void {
            started.set(runtime_io.get());
            finish.waitUncancelable(runtime_io.get());
        }
    };

    try fixture.agent.schedule(Blocker.run, .{ &entered, &release }, .{});
    try fixture.agent.kickoff();
    try entered.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } });

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .everysec);

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    try aof.append("x");
    try std.testing.expectEqual(@as(u64, 0), try fileSize(path));
    try aof.start();
    try aof.start();

    runtime_io.sleepNanoseconds(1200 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u64, 0), try fileSize(path));
    release.set(io);

    var attempts: usize = 0;
    while (attempts < 150 and
        (try fileSize(path) == 0 or bufferedBytes(&aof) != 0)) : (attempts += 1)
    {
        runtime_io.sleepNanoseconds(20 * std.time.ns_per_ms);
    }

    try std.testing.expectEqual(@as(u64, HEADER_SIZE + 1), try fileSize(path));
    try std.testing.expectEqual(@as(u64, 0), bufferedBytes(&aof));
}

test "AOF replay rejects malformed complete records without touching the journal" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    const file = try fs.cwd().createFile(path, .{});

    const complete_records = recordOf("*3\r\n$3\r\nSET\r\n$4\r\ngood\r\n:1\r\n") ++
        recordOf("*1\r\n$3\r\nNOPE");

    const torn = recordOf("*3\r\n$3\r\nSET\r\n$3\r\nbad\r\n:1\r\n")[0..30];
    try file.writeAll(complete_records ++ torn);
    file.close();

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    try fixture.memory.?.put("baseline", .{ .int = 9 });
    try std.testing.expectError(error.InvalidFile, replay(&aof));

    // A damaged journal is evidence for recovery; replay must not modify it.
    try std.testing.expectEqual(@as(u64, complete_records.len + torn.len), try fileSize(path));
    try std.testing.expectError(error.NotFound, storedValue(&fixture.memory.?.fabric, "good"));

    try std.testing.expectEqual(
        @as(i64, 9),
        (try storedValue(&fixture.memory.?.fabric, "baseline")).int,
    );

    try aof.appendCommand(&.{ .{ .str = "SET" }, .{ .str = "after" }, .{ .int = 2 } });
    fixture.memory.?.flush();
    try std.testing.expectError(error.InvalidFile, replay(&aof));
}

test "AOF replay rejects commands that the server never journals" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    // A background save would still use the staged memory after replay has freed it.
    for ([_][]const u8{
        recordOf("*1\r\n$5\r\nASAVE\r\n"),
        recordOf("*1\r\n$4\r\nSAVE\r\n"),
        recordOf("*1\r\n$4\r\nPING\r\n"),
        recordOf("*2\r\n$3\r\nGET\r\n$4\r\ngood\r\n"),
        recordOf("*1\r\n$7\r\nUNKNOWN\r\n"),
        recordOf("*1\r\n:1\r\n"),
        recordOf("*0\r\n"),
    }) |record| {
        const journal = try std.mem.concat(
            fixture.allocator,
            u8,
            &.{ recordOf("*3\r\n$3\r\nSET\r\n$4\r\ngood\r\n:1\r\n"), record },
        );
        defer fixture.allocator.free(journal);

        try writeJournal(path, journal);

        var aof = try AOF.init(fixture.allocator, fixture.context());
        defer aof.deinit();

        try std.testing.expectError(error.InvalidFile, replay(&aof));
        try std.testing.expect(!fixture.snapshot.?.isSaveInProgress());
        try std.testing.expectEqual(@as(u64, journal.len), try fileSize(path));
        try std.testing.expectError(error.NotFound, storedValue(&fixture.memory.?.fabric, "good"));
    }
}

test "AOF replay reads a long journal in parts" {
    const allocator = std.testing.allocator;
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(allocator);
    defer allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    var journal: std.array_list.Managed(u8) = .init(allocator);
    defer journal.deinit();

    // Record sizes that are no fraction of the buffer make records cross its end.
    const value: [1013]u8 = @splat('v');
    for (0..4000) |index| {
        var record = std.array_list.Managed(u8).init(allocator);
        defer record.deinit();

        try record.print("*3\r\n$3\r\nSET\r\n$8\r\nkey-{d:0>4}\r\n$1013\r\n", .{index});
        try record.appendSlice(&value);
        try record.appendSlice("\r\n");
        try journal.appendSlice(&journal_record.headerOf(record.items));
        try journal.appendSlice(record.items);
    }

    const complete = journal.items.len;
    try journal.appendSlice(recordOf("*3\r\n$3\r\nSET\r\n$4\r\ntorn\r\n:1\r\n")[0..30]);
    try writeJournal(path, journal.items);

    var aof = try AOF.init(allocator, fixture.context());
    defer aof.deinit();

    {
        var records = try aof.openRecords();
        defer records.close();

        const buffer_size = records.window.buffer.len;
        try std.testing.expect(buffer_size < complete / 4);

        var count: usize = 0;
        while (try records.next()) |_| {
            count += 1;
        }

        try std.testing.expectEqual(@as(usize, 4000), count);
        try std.testing.expectEqual(buffer_size, records.window.buffer.len);
    }

    try replay(&aof);
    try std.testing.expectEqual(@as(u64, complete), try fileSize(path));
    try std.testing.expectEqual(@as(i64, 4000), fixture.memory.?.size());

    try std.testing.expectEqualStrings(
        &value,
        (try storedValue(&fixture.memory.?.fabric, "key-3999")).str,
    );
}

test "everysec makes mutations wait when the disk falls too far behind" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    defer fixture.agent.deinit();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .everysec);
    fixture.config.aof.buffer_size = 1024;

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    aof.queue_limit = 4096;
    try aof.start();

    const Writer = struct {
        appended: std.atomic.Value(usize) = .init(0),
        outcome: anyerror!void = {},

        fn run(self: *@This(), journal: *AOF) void {
            const record: [100 - HEADER_SIZE]u8 = @splat('x');
            for (0..200) |_| {
                journal.append(&record) catch |err| {
                    self.outcome = err;
                    return;
                };

                _ = self.appended.fetchAdd(1, .monotonic);
            }
        }
    };

    var writer: Writer = .{};

    // As if the disk did not finish a write.
    aof.flush_mutex.lock();

    const thread = std.Thread.spawn(.{}, Writer.run, .{ &writer, &aof }) catch |err| {
        aof.flush_mutex.unlock();
        return err;
    };

    runtime_io.sleepNanoseconds(200 * std.time.ns_per_ms);

    const blocked_at = writer.appended.load(.monotonic);
    aof.flush_mutex.unlock();
    thread.join();

    try writer.outcome;
    try std.testing.expect(blocked_at >= 40 and blocked_at < 80);
    try std.testing.expectEqual(@as(usize, 200), writer.appended.load(.monotonic));
    try aof.flush();
    try std.testing.expectEqual(@as(u64, 200 * 100), try fileSize(path));
}

test "everysec releases waiting mutations when the disk fails" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    defer fixture.agent.deinit();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .everysec);
    fixture.config.aof.buffer_size = 1024;
    fixture.logger.level = .Error;

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    aof.queue_limit = 1024;
    try aof.start();

    // Writing through a read-only handle fails.
    aof.flush_mutex.lock();

    const journal = aof.journal;
    aof.journal = fs.cwd().openFile(path, .{ .mode = .read_only }) catch |err| {
        aof.flush_mutex.unlock();
        return err;
    };

    aof.flush_mutex.unlock();
    journal.close();

    const record: [100 - HEADER_SIZE]u8 = @splat('x');
    const result = for (0..1000) |_| {
        aof.append(&record) catch |err| break err;
    } else {};

    try std.testing.expectError(error.PersistenceStopped, result);

    // The thread that failed stops the server right after releasing the mutation.
    aof.stop() catch {};
    try std.testing.expect(!fixtures.running.load(.acquire));
}

test "AOF rewrites do not write through a link" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(allocator);
    defer allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    const victim = try std.fmt.allocPrint(allocator, "{s}.victim", .{path});
    defer allocator.free(victim);
    defer fs.cwd().deleteFile(victim) catch {};

    const link = try std.fmt.allocPrint(allocator, "{s}.rewrite", .{path});
    defer allocator.free(link);
    defer fs.cwd().deleteFile(link) catch {};

    try writeJournal(victim, "unrelated");
    try fs.cwd().inner.symLink(runtime_io.get(), fs.path.basename(victim), link, .{});
    try configureAOF(&fixture, path, .always);

    var aof = try AOF.init(allocator, fixture.context());
    defer aof.deinit();

    aof.rewrite();
    try std.testing.expect(try aof.hasBaseline());
    try std.testing.expectEqual(@as(u64, "unrelated".len), try fileSize(victim));
}

test "AOF recovery removes a wholly incomplete journal" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    const file = try fs.cwd().createFile(path, .{});
    try file.writeAll(recordOf("*3\r\n$3\r\nSET\r\n$1\r\na\r\n:1\r\n")[0..20]);
    file.close();

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    try replay(&aof);
    try std.testing.expectEqual(@as(u64, 0), try fileSize(path));
    try aof.appendCommand(&.{ .{ .str = "SET" }, .{ .str = "after" }, .{ .int = 3 } });
    try replay(&aof);

    try std.testing.expectEqual(
        @as(i64, 3),
        (try storedValue(&fixture.memory.?.fabric, "after")).int,
    );
}

test "AOF retries a partially written batch after disk space is exhausted" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    try aof.appendCommand(&.{ .{ .str = "SET" }, .{ .str = "count" }, .{ .int = 1 } });

    const original_size = try fileSize(path);

    {
        var disk: fixtures.DiskFull = .{ .remaining = 8 };
        disk.start();
        defer disk.stop();

        try std.testing.expectError(
            error.NoSpaceLeft,
            aof.appendCommand(&.{ .{ .str = "INCR" }, .{ .str = "count" } }),
        );

        try std.testing.expectEqual(@as(usize, 0), disk.remaining);
    }

    try std.testing.expectEqual(original_size + 8, try fileSize(path));
    try std.testing.expect(bufferedBytes(&aof) > 0);

    {
        var disk: fixtures.DiskFull = .{ .remaining = 3 };
        disk.start();
        defer disk.stop();

        try std.testing.expectError(error.NoSpaceLeft, aof.flush());
    }

    try std.testing.expectEqual(original_size + 3, try fileSize(path));
    try aof.flush();
    try std.testing.expectEqual(@as(u64, 0), bufferedBytes(&aof));
    try replay(&aof);

    try std.testing.expectEqual(
        @as(i64, 2),
        (try storedValue(&fixture.memory.?.fabric, "count")).int,
    );
}

test "AOF retries without duplicating a batch when syncing reports disk full" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    try aof.appendCommand(&.{ .{ .str = "SET" }, .{ .str = "count" }, .{ .int = 1 } });

    const original_size = try fileSize(path);

    {
        var disk: fixtures.DiskFull = .{
            .remaining = std.math.maxInt(usize),
            .fail_sync = true,
        };

        disk.start();
        defer disk.stop();

        try std.testing.expectError(
            error.NoSpaceLeft,
            aof.appendCommand(&.{ .{ .str = "INCR" }, .{ .str = "count" } }),
        );
    }

    try std.testing.expect((try fileSize(path)) > original_size);
    try aof.flush();
    try replay(&aof);

    try std.testing.expectEqual(
        @as(i64, 2),
        (try storedValue(&fixture.memory.?.fabric, "count")).int,
    );
}

// Ensures deinitialization cancels scheduled flushes before the handler's memory is freed.
test "AOF deinit cancels pending flush before the AOF object is freed" {
    const io = runtime_io.get();
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    defer fixture.agent.deinit();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .everysec);

    const aof = try fixture.allocator.create(AOF);
    aof.* = AOF.init(fixture.allocator, fixture.context()) catch |err| {
        fixture.allocator.destroy(aof);
        return err;
    };

    {
        defer {
            aof.deinit();
            fixture.allocator.destroy(aof);
        }

        try aof.append("x");
        try aof.start();
    }

    try std.testing.expectEqual(@as(u64, HEADER_SIZE + 1), try fileSize(path));

    try fixture.agent.kickoff();
    runtime_io.sleepNanoseconds(1200 * std.time.ns_per_ms);

    var completed: std.Io.Event = .unset;

    // Marks that work scheduled after the cancelled flush has completed.
    const Marker = struct {
        // Signals completion to the waiting test thread.
        fn run(event: *std.Io.Event) void {
            event.set(runtime_io.get());
        }
    };

    try fixture.agent.schedule(Marker.run, .{&completed}, .{});
    try completed.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
    try std.testing.expectEqual(@as(u64, HEADER_SIZE + 1), try fileSize(path));
}

// Checks the disabled policy leaves the journal and memory unchanged.
test "no strategy neither appends nor replays commands" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .no);

    const existing_command = recordOf("*3\r\n$3\r\nSET\r\n$7\r\nignored\r\n$5\r\nvalue\r\n");
    {
        const file = try fs.cwd().createFile(path, .{ .truncate = true });
        defer file.close();

        try file.writeAll(existing_command);
    }

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    try aof.append("ignored");
    try replay(&aof);
    try std.testing.expectEqual(@as(u64, existing_command.len), try fileSize(path));
    try std.testing.expectEqual(@as(u64, 0), aof.pendingBytes());
    try std.testing.expectEqual(@as(i64, 0), fixture.memory.?.size());
}

/// Verifies that both memories hold the same keys, values, and deadlines.
fn expectSameState(expected: *Memory, actual: *Memory) !void {
    try std.testing.expectEqual(expected.size(), actual.size());

    var iterator = expected.iterator();
    defer iterator.deinit();

    while (iterator.next()) |entry| {
        const value = storedValue(&actual.fabric, entry.key) catch |err| {
            std.debug.print("missing key {s}\n", .{entry.key});
            return err;
        };

        switch (entry.value) {
            .int => |number| try std.testing.expectEqual(number, value.int),
            .str => |text| try std.testing.expectEqualStrings(text, value.str),
            else => unreachable,
        }

        try std.testing.expectEqual(entry.expired_at == 0, actual.ttl(entry.key) == -1);
    }
}

const RandomWriter = struct {
    context: Context,
    seed: u64,
    operations: usize,
    failure: ?anyerror = null,

    fn run(self: *RandomWriter) void {
        self.write() catch |err| {
            self.failure = err;
        };
    }

    fn write(self: *RandomWriter) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();

        var handler = Commands.Handler.init(arena.allocator(), self.context);
        var prng = std.Random.DefaultPrng.init(self.seed);
        const random = prng.random();
        for (0..self.operations) |_| {
            defer _ = arena.reset(.retain_capacity);

            var names: [3][16]u8 = undefined;
            var keys: [3]ZType = undefined;
            for (&names, &keys) |*name, *key| {
                key.* = .{
                    .str = try std.fmt.bufPrint(name, "n{d}", .{random.uintLessThan(u32, 200)}),
                };
            }

            const items: []const ZType = switch (random.uintLessThan(u32, 100)) {
                0...39 => &.{ .{ .str = "INCR" }, keys[0] },
                40...59 => &.{ .{ .str = "APPEND" }, keys[0], .{ .str = "7" } },
                60...69 => &.{ .{ .str = "RENAME" }, keys[0], keys[1] },
                70...79 => &.{ .{ .str = "COPY" }, keys[0], keys[1], .{ .str = "REPLACE" } },
                80...86 => &.{ .{ .str = "DELETE" }, keys[0] },
                87...91 => &.{ .{ .str = "EXPIRE" }, keys[0], .{ .int = 1000 } },
                92...98 => &.{
                    .{ .str = "MSET" },
                    keys[0],
                    .{ .int = 1 },
                    keys[1],
                    .{ .int = 2 },
                    keys[2],
                    .{ .int = 3 },
                },
                else => if (random.uintLessThan(u32, 10) == 0)
                    &.{.{ .str = "FLUSH" }}
                else
                    &.{ .{ .str = "SET" }, keys[0], .{ .int = 5 } },
            };

            processCommand(&handler, arena.allocator(), items) catch |err| switch (err) {
                // Expected for missing keys and for appends that overflow an integer.
                error.NotFound, error.InvalidType => {},
                else => return err,
            };
        }
    }
};

fn commitAOF(ptr: *anyopaque) anyerror!void {
    const aof: *AOF = @ptrCast(@alignCast(ptr));
    try aof.commit();
}

fn appendBufferedAOF(ptr: *anyopaque, bytes: []const u8) anyerror!void {
    const aof: *AOF = @ptrCast(@alignCast(ptr));
    try aof.appendBuffered(bytes);
}

test "rewrites during non-idempotent mutations preserve the exact state" {
    for ([_]AOF.Strategy{ .always, .auto, .everysec }) |strategy| {
        var fixture = try ContextFixture.init();
        defer fixture.deinit();

        try fixture.create_memory();

        const path = try uniquePath(fixture.allocator);
        defer fixture.allocator.free(path);
        defer fs.cwd().deleteFile(path) catch {};

        try configureAOF(&fixture, path, strategy);
        fixture.config.aof.rewrite_min_size = std.math.maxInt(usize);

        var context = fixture.context();
        var aof = try AOF.init(fixture.allocator, context);
        defer aof.deinit();

        if (strategy != .everysec) {
            try aof.start();
        }

        context.resources.aof = .{
            .ptr = &aof,
            .append_bytes = appendBufferedAOF,
            .commit = commitAOF,
        };

        var writers: [4]RandomWriter = undefined;
        var threads: [4]std.Thread = undefined;

        for (&writers, 0..) |*writer, index| {
            writer.* = .{
                .context = context,
                .seed = index + 1,
                .operations = if (strategy == .always) 1500 else 6000,
            };
        }

        for (&threads, &writers) |*thread, *writer| {
            thread.* = try std.Thread.spawn(.{}, RandomWriter.run, .{writer});
        }

        for (0..15) |_| {
            aof.rewrite();
        }

        for (threads) |thread| {
            thread.join();
        }

        for (writers) |writer| {
            if (writer.failure) |err| return err;
        }

        aof.rewrite();
        try std.testing.expect(try aof.hasBaseline());
        try std.testing.expectEqual(@as(i64, 0), aof.rewrite_not_before.load(.seq_cst));

        // Leave records after the baseline as well.
        var tail: RandomWriter = .{ .context = context, .seed = 99, .operations = 200 };
        try tail.write();
        try aof.flush();
        try std.testing.expectEqual(aof.size(), try fileSize(path));

        var restored = try Memory.init(fixture.allocator, fixture.config, &fixture.snapshot.?);
        defer restored.deinit();

        const live = aof.context.resources.memory;
        aof.context.resources.memory = &restored;
        defer aof.context.resources.memory = live;

        try replay(&aof);
        try expectSameState(live, &restored);
    }
}

test "mutations continue while a rewrite is waiting to write shards" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    var context = fixture.context();
    var aof = try AOF.init(fixture.allocator, context);
    defer aof.deinit();

    context.resources.aof = aofWriter(&aof);

    var handler = Commands.Handler.init(fixture.allocator, context);
    try processCommand(
        &handler,
        fixture.allocator,
        &.{ .{ .str = "SET" }, .{ .str = "count" }, .{ .int = 1 } },
    );

    try processCommand(
        &handler,
        fixture.allocator,
        &.{ .{ .str = "SET" }, .{ .str = "old" }, .{ .str = "value" } },
    );

    var started: @import("sync").Event = .{};
    var gate: @import("sync").Event = .{};
    aof.test_rewrite_started = &started;
    aof.test_rewrite_gate = &gate;

    const thread = try std.Thread.spawn(.{}, AOF.rewrite, .{&aof});
    {
        defer thread.join();
        defer gate.set();

        started.wait();

        try processCommand(
            &handler,
            fixture.allocator,
            &.{ .{ .str = "INCR" }, .{ .str = "count" } },
        );

        try processCommand(
            &handler,
            fixture.allocator,
            &.{ .{ .str = "RENAME" }, .{ .str = "old" }, .{ .str = "new" } },
        );

        try processCommand(
            &handler,
            fixture.allocator,
            &.{ .{ .str = "APPEND" }, .{ .str = "new" }, .{ .str = "+" } },
        );
    }

    try std.testing.expect(try aof.hasBaseline());
    fixture.memory.?.flush();
    try replay(&aof);

    try std.testing.expectEqual(
        @as(i64, 2),
        (try storedValue(&fixture.memory.?.fabric, "count")).int,
    );

    try std.testing.expectEqualStrings(
        "value+",
        (try storedValue(&fixture.memory.?.fabric, "new")).str,
    );

    try std.testing.expectError(error.NotFound, storedValue(&fixture.memory.?.fabric, "old"));
}

test "a rewrite finishes while flushes follow each other without a pause" {
    const Flusher = struct {
        aof: *AOF,
        done: std.atomic.Value(bool) = .init(false),
        give_up_at: i128,

        // Holds the lock like a flush that syncs, and takes it again at once.
        fn run(self: *@This()) void {
            while (!self.done.load(.acquire) and
                runtime_io.timestampNanoseconds() < self.give_up_at)
            {
                self.aof.flush_mutex.lock();
                defer self.aof.flush_mutex.unlock();

                runtime_io.sleepNanoseconds(std.time.ns_per_ms);
            }
        }
    };

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    var flusher: Flusher = .{
        .aof = &aof,
        .give_up_at = runtime_io.timestampNanoseconds() + 5 * std.time.ns_per_s,
    };

    const thread = try std.Thread.spawn(.{}, Flusher.run, .{&flusher});

    for (0..5) |_| {
        aof.rewrite();
    }

    const finished_at = runtime_io.timestampNanoseconds();
    flusher.done.store(true, .release);
    thread.join();
    try std.testing.expect(finished_at < flusher.give_up_at);
    try std.testing.expect(try aof.hasBaseline());
}

test "nothing is journaled after a record was lost" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .everysec);

    var failing = std.testing.FailingAllocator.init(fixture.allocator, .{});
    var aof = try AOF.init(failing.allocator(), fixture.context());
    defer aof.deinit();

    try aof.appendBuffered("first");

    // The buffer cannot grow for the second record, but would still fit the third.
    const large = try fixture.allocator.alloc(u8, 1024 * 1024);
    defer fixture.allocator.free(large);

    @memset(large, 'x');
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try std.testing.expectError(error.OutOfMemory, aof.appendBuffered(large));
    try std.testing.expectError(error.PersistenceStopped, aof.appendBuffered("third"));
    try aof.flush();
    try std.testing.expectEqual(@as(u64, HEADER_SIZE + "first".len), try fileSize(path));
}

test "small journals are not rewritten after the first baseline" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .everysec);

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    try aof.ensureBaseline();

    const baseline = aof.last_rewrite_size.load(.seq_cst);
    try std.testing.expect(baseline > 0);

    for (0..100) |_| {
        try aof.appendCommand(&.{ .{ .str = "SET" }, .{ .str = "key" }, .{ .int = 1 } });
    }

    try std.testing.expect(aof.rewrite_thread == null);
    try std.testing.expectEqual(baseline, aof.last_rewrite_size.load(.seq_cst));
}

fn writeJournal(path: []const u8, bytes: []const u8) !void {
    const file = try fs.cwd().createFile(path, .{});
    defer file.close();

    try file.writeAll(bytes);
}

/// Replays a journal with these contents into empty memory.
fn replayBytes(fixture: *ContextFixture, path: []const u8, bytes: []const u8) !void {
    try writeJournal(path, bytes);
    fixture.memory.?.flush();

    var aof = try AOF.init(std.testing.allocator, fixture.context());
    defer aof.deinit();

    try replay(&aof);
}

/// Checks that the journal is rejected without changing it or memory.
fn expectDamaged(fixture: *ContextFixture, path: []const u8, bytes: []const u8) !void {
    try std.testing.expectError(error.InvalidFile, replayBytes(fixture, path, bytes));
    try std.testing.expectEqual(@as(i64, 0), fixture.memory.?.size());

    const actual = try std.testing.allocator.alloc(u8, try fileSize(path));
    defer std.testing.allocator.free(actual);

    const file = try fs.cwd().openFile(path, .{});
    defer file.close();

    try std.testing.expectEqual(actual.len, try file.readAll(actual));
    try std.testing.expectEqualSlices(u8, bytes, actual);
}

test "AOF recovery removes a torn record whatever its value contains" {
    const allocator = std.testing.allocator;

    // A client can store the bytes of complete records in a value.
    const payload = "a\x03" ++ recordOf("*1\r\n$5\r\nFLUSH\r\n") ++ "*1\r\n$5\r\nFLUSH\r\n\x03";
    const record = recordOf(std.fmt.comptimePrint(
        "*3\r\n$3\r\nSET\r\n$1\r\nk\r\n${d}\r\n{s}\r\n",
        .{ payload.len, payload },
    ));

    const intact = recordOf("*3\r\n$3\r\nSET\r\n$1\r\na\r\n:1\r\n");

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(allocator);
    defer allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    // Interrupted after every possible byte.
    for (0..record.len) |length| {
        const journal = try std.mem.concat(allocator, u8, &.{ intact, record[0..length] });
        defer allocator.free(journal);

        try replayBytes(&fixture, path, journal);
        try std.testing.expectEqual(@as(u64, intact.len), try fileSize(path));
        try std.testing.expectEqual(@as(i64, 1), fixture.memory.?.size());
    }

    try replayBytes(&fixture, path, intact ++ record);
    try std.testing.expectEqual(@as(u64, intact.len + record.len), try fileSize(path));

    try std.testing.expectEqualStrings(
        payload,
        (try storedValue(&fixture.memory.?.fabric, "k")).str,
    );
}

test "AOF replay detects every changed byte" {
    const allocator = std.testing.allocator;
    const first = recordOf("*3\r\n$3\r\nSET\r\n$1\r\na\r\n$5\r\nvalue\r\n");
    const last = recordOf("*3\r\n$3\r\nSET\r\n$1\r\nb\r\n$5\r\nvalue\r\n");

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(allocator);
    defer allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    // Also in the last record: it is complete, so no interrupted write explains it.
    for (0..first.len + last.len) |index| {
        var journal = (first ++ last).*;
        journal[index] ^= 0x10;

        try expectDamaged(&fixture, path, &journal);
    }
}

test "AOF replay rejects files in another format" {
    const allocator = std.testing.allocator;

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(allocator);
    defer allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    // Shorter than a header, a journal of a version before 1.0.0, and bytes after zeros.
    for ([_][]const u8{
        "text",
        "*1\r\n$5\r\nFLUSH\r\n\x03",
        "\x00\x00\x00text",
    }) |bytes| {
        try expectDamaged(&fixture, path, bytes);
    }
}

test "AOF recovery removes a tail that was never written" {
    const allocator = std.testing.allocator;
    const intact = recordOf("*3\r\n$3\r\nSET\r\n$1\r\na\r\n:1\r\n");
    const record = recordOf("*3\r\n$3\r\nSET\r\n$1\r\nb\r\n$5\r\nvalue\r\n");

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(allocator);
    defer allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    // The file already has its new size, but the data ends after `length` bytes. The
    // longer tail does not fit into the read buffer.
    for ([_]usize{ record.len, 600 * 1024 }) |tail_size| {
        const journal = try allocator.alloc(u8, intact.len + tail_size);
        defer allocator.free(journal);

        for (0..record.len) |length| {
            @memset(journal, 0);
            @memcpy(journal[0..intact.len], intact);
            @memcpy(journal[intact.len..][0..length], record[0..length]);

            try replayBytes(&fixture, path, journal);
            try std.testing.expectEqual(@as(u64, intact.len), try fileSize(path));
            try std.testing.expectEqual(@as(i64, 1), fixture.memory.?.size());
        }

        // Data after the gap shows that more than the end is missing.
        @memset(journal[intact.len..], 0);
        journal[journal.len - 1] = 'x';
        try expectDamaged(&fixture, path, journal);
    }
}

test "only one holder can lock a journal" {
    const allocator = std.testing.allocator;
    const path = try uniquePath(allocator);
    defer allocator.free(path);

    const lock_path = try std.fmt.allocPrint(allocator, "{s}.lock", .{path});
    defer allocator.free(lock_path);
    defer fs.cwd().deleteFile(lock_path) catch {};

    {
        const held = try AOF.acquireLock(allocator, path);
        defer held.close();

        try std.testing.expectError(error.AlreadyLocked, AOF.acquireLock(allocator, path));
    }

    const reacquired = try AOF.acquireLock(allocator, path);
    reacquired.close();
}

test "commands that found an expired value replay to the acknowledged state" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .always);

    var context = fixture.context();
    var aof = try AOF.init(fixture.allocator, context);
    defer aof.deinit();

    context.resources.aof = aofWriter(&aof);

    var handler = Commands.Handler.init(fixture.allocator, context);

    // "text" would also make a replayed INCR fail and prevent startup.
    for ([_][]const u8{ "incr", "append", "msetnx", "decr" }) |key| {
        try processCommand(
            &handler,
            fixture.allocator,
            &.{
                .{ .str = "SET" },
                .{ .str = key },
                .{ .str = "text" },
                .{ .str = "PX" },
                .{ .int = 5 },
            },
        );
    }

    try processCommand(
        &handler,
        fixture.allocator,
        &.{
            .{ .str = "SET" },
            .{ .str = "live" },
            .{ .str = "5" },
            .{ .str = "EX" },
            .{ .int = 1000 },
        },
    );

    runtime_io.sleepNanoseconds(20 * std.time.ns_per_ms);
    try processCommand(&handler, fixture.allocator, &.{ .{ .str = "INCR" }, .{ .str = "incr" } });
    try processCommand(&handler, fixture.allocator, &.{ .{ .str = "INCR" }, .{ .str = "incr" } });
    try processCommand(&handler, fixture.allocator, &.{ .{ .str = "DECR" }, .{ .str = "decr" } });

    try processCommand(
        &handler,
        fixture.allocator,
        &.{ .{ .str = "APPEND" }, .{ .str = "append" }, .{ .str = "new" } },
    );

    try processCommand(
        &handler,
        fixture.allocator,
        &.{
            .{ .str = "MSETNX" },
            .{ .str = "msetnx" },
            .{ .int = 3 },
            .{ .str = "other" },
            .{ .int = 4 },
        },
    );

    try processCommand(&handler, fixture.allocator, &.{ .{ .str = "INCR" }, .{ .str = "live" } });

    var restored = try Memory.init(fixture.allocator, fixture.config, &fixture.snapshot.?);
    defer restored.deinit();

    const live = aof.context.resources.memory;
    aof.context.resources.memory = &restored;
    defer aof.context.resources.memory = live;

    try replay(&aof);
    try expectSameState(live, &restored);
    try std.testing.expectEqual(@as(i64, 2), (try storedValue(&restored.fabric, "incr")).int);
    try std.testing.expectEqual(@as(i64, -1), (try storedValue(&restored.fabric, "decr")).int);
    try std.testing.expectEqualStrings("6", (try storedValue(&restored.fabric, "live")).str);
}

test "everysec flushes periodically and when stopping" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .everysec);
    defer fixture.agent.deinit();

    try fixture.agent.kickoff();

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    try aof.start();
    try aof.append("first");

    const limit = runtime_io.timestampNanoseconds() + 10 * std.time.ns_per_s;
    while (aof.pendingBytes() != 0 and runtime_io.timestampNanoseconds() < limit) {
        runtime_io.sleepNanoseconds(10 * std.time.ns_per_ms);
    }

    try std.testing.expectEqual(@as(u64, HEADER_SIZE + "first".len), try fileSize(path));
    try aof.append("last");
    try aof.stop();
    try std.testing.expectEqual(@as(u64, 2 * HEADER_SIZE + "firstlast".len), try fileSize(path));
    try std.testing.expect(!aof.failed.load(.acquire));
}

test "stored data is readable only by its owner" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try uniquePath(fixture.allocator);
    defer fixture.allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    try configureAOF(&fixture, path, .everysec);

    var aof = try AOF.init(fixture.allocator, fixture.context());
    defer aof.deinit();

    try std.testing.expectEqual(
        @as(u32, 0o600),
        @as(u32, (try fs.cwd().statFile(path)).permissions.toMode()) & 0o777,
    );

    // A rewrite keeps permissions that the operator chose.
    try aof.journal.inner.setPermissions(runtime_io.get(), .fromMode(0o640));
    aof.rewrite();

    try std.testing.expectEqual(
        @as(u32, 0o640),
        @as(u32, (try fs.cwd().statFile(path)).permissions.toMode()) & 0o777,
    );
}
