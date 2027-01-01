const std = @import("std");
const fs = @import("fs");
const runtime_io = @import("runtime_io");

const fixtures = @import("../fixtures.zig");
const ContextFixture = fixtures.ContextFixture;
const storedValue = fixtures.storedValue;
const Memory = @import("../../server/storage/memory.zig");
const types = @import("../../protocol/types.zig");
const Handler = @import("../../server/storage/snapshot.zig");

fn crc32(bytes: []const u8) u32 {
    var crc = std.hash.Crc32.init();
    crc.update(bytes);

    return crc.final();
}

test "snapshots restore live deadlines and skip expired records" {
    const allocator = std.testing.allocator;
    const path = try std.fmt.allocPrint(
        allocator,
        "./tmp/persist-ttl-{d}",
        .{runtime_io.timestampNanoseconds()},
    );
    defer allocator.free(path);

    try fs.cwd().makePath(path);
    defer fs.cwd().deleteTree(path) catch {};

    const dir = try fs.cwd().openDir(path, .{});
    defer dir.close();

    {
        const file = try dir.createFile("dump_1.zcpf", .{});
        defer file.close();

        const body = "$4\r\npast\r\n:1\r\n:1\r\n";
        var payload: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(
            &payload,
            "zcpf%1\r\n:{x:0>8}\r\n{s}",
            .{ crc32(body), body },
        );

        try file.writeAll(text);
    }

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    fixture.snapshot.?.path = path;

    const memory = &fixture.memory.?;
    try fixture.snapshot.?.load(&memory.fabric);
    try std.testing.expectEqual(@as(i64, 0), memory.size());

    const deadline = @import("../../server/storage/memory.zig").unixMillis() + 60_000;
    try memory.putExpiring("live", .{ .int = 42 }, deadline);
    try memory.putExpiring("past", .{ .int = 1 }, 1);
    try memory.put("permanent", .{ .int = 2 });
    _ = try memory.save();
    memory.flush();
    try fixture.snapshot.?.load(&memory.fabric);
    try std.testing.expectEqual(@as(i64, 2), memory.size());
    try std.testing.expectEqual(@as(i64, -1), memory.ttl("permanent"));

    var iter = memory.iterator();
    defer iter.deinit();

    while (iter.next()) |entry| {
        if (!std.mem.eql(u8, entry.key, "live")) continue;

        try std.testing.expectEqual(deadline, entry.expired_at);
        try std.testing.expectEqual(@as(i64, 42), entry.value.int);

        return;
    }

    return error.MissingKey;
}

test "scheduled snapshots use configured directory and prune only older snapshots" {
    const allocator = std.testing.allocator;
    const path = try std.fmt.allocPrint(
        allocator,
        "./tmp/persist-scheduled-{d}",
        .{runtime_io.timestampNanoseconds()},
    );
    defer allocator.free(path);

    try fs.cwd().makePath(path);
    defer fs.cwd().deleteTree(path) catch {};

    const dir = try fs.cwd().openDir(path, .{ .iterate = true });
    defer dir.close();

    for ([_][]const u8{ "dump_1.zcpf", "dump_2.zcpf", "unrelated.zcpf" }) |name| {
        const file = try dir.createFile(name, .{});
        defer file.close();

        try file.writeAll("zcpf%0\r\n:00000000\r\n");
    }

    var fixture = try ContextFixture.init();
    defer fixture.deinit();
    defer fixture.agent.deinit();

    try fixture.create_memory();

    var config = fixture.config;
    config.snapshot = .{ .path = path, .interval_secs = 1, .keep_last = 2 };

    var persister = try Handler.init(allocator, config, &fixture.logger, null);
    defer persister.deinit();

    const memory = &fixture.memory.?;
    persister.last_save.store(0, .monotonic);
    try memory.put("scheduled", .{ .int = 12 });
    try fixture.agent.kickoff();
    try persister.start(&fixture.agent, &memory.fabric);

    const io = runtime_io.get();
    const limit = runtime_io.timestampNanoseconds() + 10 * std.time.ns_per_s;
    while (persister.last_save.load(.monotonic) == 0 and
        runtime_io.timestampNanoseconds() < limit)
    {
        try io.sleep(.fromMilliseconds(10), .awake);
    }

    const first_save = persister.last_save.load(.monotonic);
    try std.testing.expect(first_save > 2);

    while (persister.last_save.load(.monotonic) == first_save and
        runtime_io.timestampNanoseconds() < limit)
    {
        try io.sleep(.fromMilliseconds(10), .awake);
    }

    persister.stop();

    const last_save = persister.last_save.load(.monotonic);
    try std.testing.expect(last_save > first_save);

    for ([_][]const u8{ "dump_1.zcpf", "dump_2.zcpf" }) |name| {
        const removed = dir.openFile(name, .{});
        if (removed) |file| {
            file.close();
        } else |_| {}

        try std.testing.expectError(error.FileNotFound, removed);
    }

    const unrelated = try dir.openFile("unrelated.zcpf", .{});
    unrelated.close();

    var count: usize = 0;
    var newest: i64 = 0;
    var iter = dir.iterate();
    while (try iter.next()) |entry| {
        if (std.mem.eql(u8, entry.name, "unrelated.zcpf")) continue;

        try std.testing.expectEqual(.file, entry.kind);
        try std.testing.expect(std.mem.startsWith(u8, entry.name, "dump_"));
        try std.testing.expect(std.mem.endsWith(u8, entry.name, ".zcpf"));

        const timestamp = try std.fmt.parseInt(
            i64,
            entry.name["dump_".len .. entry.name.len - ".zcpf".len],
            10,
        );

        try std.testing.expect(timestamp > 2);
        newest = @max(newest, timestamp);
        count += 1;
    }

    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(last_save, newest);
    memory.flush();
    try persister.load(&memory.fabric);
    try std.testing.expectEqual(@as(i64, 12), (try storedValue(&memory.fabric, "scheduled")).int);
}

test "a save after a clock rollback replaces and outranks files from the future" {
    const allocator = std.testing.allocator;
    const path = try std.fmt.allocPrint(
        allocator,
        "./tmp/persist-retention-{d}",
        .{runtime_io.timestampNanoseconds()},
    );
    defer allocator.free(path);

    try fs.cwd().makePath(path);
    defer fs.cwd().deleteTree(path) catch {};

    const dir = try fs.cwd().openDir(path, .{ .iterate = true });
    defer dir.close();

    for ([_][]const u8{ "dump_1.zcpf", "dump_9000000000.zcpf" }) |name| {
        const file = try dir.createFile(name, .{});
        defer file.close();

        try file.writeAll("zcpf%0\r\n:00000000\r\n");
    }

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    fixture.config.snapshot.keep_last = 1;

    var persister = try Handler.init(allocator, fixture.config, &fixture.logger, path);
    defer persister.deinit();

    const memory = &fixture.memory.?;
    try memory.put("retained", .{ .int = 9 });

    _ = try persister.save(&memory.fabric);
    try std.testing.expect(persister.last_save.load(.monotonic) < 9000000000);

    var count: usize = 0;
    var iter = dir.iterate();
    while (try iter.next()) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zcpf")) continue;

        count += 1;
        try std.testing.expectEqualStrings("dump_9000000001.zcpf", entry.name);
    }

    try std.testing.expectEqual(@as(usize, 1), count);

    memory.flush();
    try persister.load(&memory.fabric);
    try std.testing.expectEqual(@as(i64, 9), (try storedValue(&memory.fabric, "retained")).int);
    try std.testing.expect(persister.last_save.load(.monotonic) < 9000000000);
}

test "snapshot round trip restores every shard with a different shard count" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    fixture.config.memory.shard_count = 3;
    try fixture.create_memory();

    const path = try std.fmt.allocPrint(
        fixture.allocator,
        "./tmp/persist-sharded-{d}/",
        .{runtime_io.timestampNanoseconds()},
    );
    defer fixture.allocator.free(path);

    try fs.cwd().makePath(path);
    defer fs.cwd().deleteDir(path) catch {};

    fixture.snapshot.?.path = path;

    for (0..128) |index| {
        var buffer: [32]u8 = undefined;
        const key = try std.fmt.bufPrint(&buffer, "snapshot-key-{d}", .{index});
        try fixture.memory.?.put(key, .{ .int = @intCast(index) });
    }

    for (fixture.memory.?.fabric.shards) |*shard| {
        try std.testing.expect(shard.map.count() > 0);
    }

    try std.testing.expect(try fixture.memory.?.save() > 0);

    const filename = try std.fmt.allocPrint(
        fixture.allocator,
        "{s}dump_{d}.zcpf",
        .{ path, fixture.memory.?.persister.last_save.load(.monotonic) },
    );
    defer fixture.allocator.free(filename);
    defer fs.cwd().deleteFile(filename) catch {};

    fixture.config.memory.shard_count = 5;
    try fixture.create_memory();
    try fixture.snapshot.?.load(&fixture.memory.?.fabric);
    try std.testing.expectEqual(@as(i64, 128), fixture.memory.?.size());

    for (0..128) |index| {
        var buffer: [32]u8 = undefined;
        const key = try std.fmt.bufPrint(&buffer, "snapshot-key-{d}", .{index});
        try std.testing.expectEqual(
            @as(i64, @intCast(index)),
            (try storedValue(&fixture.memory.?.fabric, key)).int,
        );
    }
}

// Verifies a valid snapshot restores all encoded entries.
test "should load" {
    fs.cwd().makePath("./tmp/persist-load") catch {};

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    fixture.snapshot.?.path = "./tmp/persist-load/";

    try std.testing.expectEqual(fixture.memory.?.size(), 0);

    const body = "$5\r\ntest2\r\n$8\r\ntesttest\r\n:0\r\n$5\r\ntest1\r\n$8\r\ntesttest\r\n:0\r\n$5\r\ntest3\r\n$8\r\ntesttest\r\n:0\r\n$5\r\ntest4\r\n$8\r\ntesttest\r\n:0\r\n";
    var payload: [256]u8 = undefined;
    const file_content = try std.fmt.bufPrint(
        &payload,
        "zcpf%4\r\n:{x:0>8}\r\n{s}",
        .{ crc32(body), body },
    );

    const file = try fs.cwd().createFile("./tmp/persist-load/dump_123.zcpf", .{});
    try file.writeAll(file_content);
    defer file.close();

    try fixture.snapshot.?.load(&fixture.memory.?.fabric);

    try std.testing.expectEqual(fixture.memory.?.size(), 4);

    fs.cwd().deleteFile("./tmp/persist-load/dump_123.zcpf") catch {};
    fs.cwd().deleteDir("./tmp/persist-load") catch {};
}

// Checks snapshot loading rejects a missing file signature.
test "should not load without header" {
    fs.cwd().makePath("./tmp/persist-no-header") catch {};

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    fixture.snapshot.?.path = "./tmp/persist-no-header/";

    fs.cwd().makeDir("./tmp/persist-no-header") catch {};

    try std.testing.expectEqual(fixture.memory.?.size(), 0);

    const file_content = "%4\r\n$5\r\ntest2\r\n$8\r\ntesttest\r\n$5\r\ntest1\r\n$8\r\ntesttest\r\n$5\r\ntest3\r\n$8\r\ntesttest\r\n$5\r\ntest4\r\n$8\r\ntesttest";
    const file = try fs.cwd().createFile("./tmp/persist-no-header/dump_123.zcpf", .{});
    try file.writeAll(file_content);
    defer file.close();

    try std.testing.expectEqual(
        fixture.snapshot.?.load(&fixture.memory.?.fabric),
        error.InvalidFile,
    );

    fs.cwd().deleteFile("./tmp/persist-no-header/dump_123.zcpf") catch {};
    fs.cwd().deleteDir("./tmp/persist-no-header") catch {};
}

// Checks files without the snapshot extension are not accepted.
test "should not load invalid ext" {
    fs.cwd().makePath("./tmp/persist-invalid-ext") catch {};

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    fixture.snapshot.?.path = "./tmp/persist-invalid-ext/";

    fs.cwd().makeDir("./tmp/persist-invalid-ext") catch {};

    try std.testing.expectEqual(fixture.memory.?.size(), 0);

    const file_content = "%4\r\n$5\r\ntest2\r\n$8\r\ntesttest\r\n$5\r\ntest1\r\n$8\r\ntesttest\r\n$5\r\ntest3\r\n$8\r\ntesttest\r\n$5\r\ntest4\r\n$8\r\ntesttest";
    const file = try fs.cwd().createFile("./tmp/persist-invalid-ext/dump_latest_123.asdf", .{});
    try file.writeAll(file_content);
    defer file.close();

    try std.testing.expectEqual(
        fixture.snapshot.?.load(&fixture.memory.?.fabric),
        error.SnapshotNotFound,
    );

    fs.cwd().deleteFile("./tmp/persist-invalid-ext/dump_latest_123.asdf") catch {};
    fs.cwd().deleteDir("./tmp/persist-invalid-ext") catch {};
}

test "rejects malformed contents in a recognized snapshot file" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = "./tmp/persist-corrupted/";
    const filename = path ++ "dump_123.zcpf";
    try fs.cwd().makePath(path);
    defer fs.cwd().deleteDir(path) catch {};
    defer fs.cwd().deleteFile(filename) catch {};

    fixture.snapshot.?.path = path;

    const memory = &fixture.memory.?;
    const last_save = memory.persister.last_save.load(.monotonic);

    for ([_][]const u8{
        "zc",
        "zcpf%1\r\n:5\r\n:7\r\n",
        "zcpf%1\r\n$3\r\nkey\r\n$8\r\n",
    }) |payload| {
        {
            const file = try fs.cwd().createFile(filename, .{});
            defer file.close();

            try file.writeAll(payload);
        }

        try std.testing.expectError(error.InvalidFile, fixture.snapshot.?.load(&memory.fabric));
        try std.testing.expectEqual(@as(i64, 0), memory.size());
        try std.testing.expectEqual(last_save, memory.persister.last_save.load(.monotonic));
    }
}

test "snapshot loader falls back after a newer corrupted snapshot" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = "./tmp/persist-fallback/";
    const old_name = path ++ "dump_1.zcpf";
    const new_name = path ++ "dump_2.zcpf";
    try fs.cwd().makePath(path);
    defer fs.cwd().deleteDir(path) catch {};
    defer fs.cwd().deleteFile(old_name) catch {};
    defer fs.cwd().deleteFile(new_name) catch {};

    fixture.snapshot.?.path = path;

    const old_file = try fs.cwd().createFile(old_name, .{});
    defer old_file.close();

    const old_body = "$3\r\nold\r\n:7\r\n:0\r\n";
    var old_payload: [128]u8 = undefined;
    const old_text = try std.fmt.bufPrint(
        &old_payload,
        "zcpf%1\r\n:{x:0>8}\r\n{s}",
        .{ crc32(old_body), old_body },
    );

    try old_file.writeAll(old_text);

    const new_file = try fs.cwd().createFile(new_name, .{});
    defer new_file.close();

    try new_file.writeAll("zcpf%1\r\n$3\r\nbad\r\n");

    try fixture.snapshot.?.load(&fixture.memory.?.fabric);

    try std.testing.expectEqual(
        @as(i64, 7),
        (try storedValue(&fixture.memory.?.fabric, "old")).int,
    );
}

test "a snapshot with an error value is damaged and an older one is used" {
    const allocator = std.testing.allocator;
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try std.fmt.allocPrint(
        allocator,
        "./tmp/persist-error-value-{d}",
        .{runtime_io.timestampNanoseconds()},
    );
    defer allocator.free(path);

    try fs.cwd().makePath(path);
    defer fs.cwd().deleteTree(path) catch {};

    fixture.snapshot.?.path = path;

    // The checksums match, so only the values can show the damage.
    try writeSnapshot(path, 1, 1, "$3\r\nold\r\n:7\r\n:0\r\n");

    for ([_][]const u8{
        "$3\r\nbad\r\n-ERR\r\n:0\r\n",
        "$3\r\nbad\r\n*1\r\n-ERR\r\n:0\r\n",
    }) |body| {
        try writeSnapshot(path, 2, 1, body);
        fixture.memory.?.flush();
        try fixture.snapshot.?.load(&fixture.memory.?.fabric);

        try std.testing.expectEqual(
            @as(i64, 7),
            (try storedValue(&fixture.memory.?.fabric, "old")).int,
        );

        try std.testing.expectEqual(@as(i64, 1), fixture.memory.?.size());
    }
}

fn writeSnapshot(path: []const u8, timestamp: usize, entries: usize, body: []const u8) !void {
    const allocator = std.testing.allocator;
    const name = try std.fmt.allocPrint(allocator, "{s}/dump_{d}.zcpf", .{ path, timestamp });
    defer allocator.free(name);

    const text = try std.fmt.allocPrint(
        allocator,
        "zcpf%{d}\r\n:{x:0>8}\r\n{s}",
        .{ entries, crc32(body), body },
    );
    defer allocator.free(text);

    const file = try fs.cwd().createFile(name, .{});
    defer file.close();

    try file.writeAll(text);
}

test "a snapshot left unfinished by a crash is removed at the next start" {
    const allocator = std.testing.allocator;
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try std.fmt.allocPrint(
        allocator,
        "./tmp/persist-unfinished-{d}",
        .{runtime_io.timestampNanoseconds()},
    );
    defer allocator.free(path);

    try fs.cwd().makePath(path);
    defer fs.cwd().deleteTree(path) catch {};

    const persister = &fixture.snapshot.?;
    persister.path = path;

    const unfinished = try fs.path.join(allocator, &.{ path, "dump.zcpf.tmp" });
    defer allocator.free(unfinished);

    try writeFile(unfinished, "half a snapshot");

    const lock = try persister.acquireLock();
    defer lock.close();

    try std.testing.expectError(error.FileNotFound, fs.cwd().statFile(unfinished));

    // A save replaces such a file as well and leaves none of its own.
    try writeFile(unfinished, "half a snapshot");
    try fixture.memory.?.put("key", .{ .int = 1 });
    _ = try persister.save(&fixture.memory.?.fabric);
    try std.testing.expectError(error.FileNotFound, fs.cwd().statFile(unfinished));

    fixture.memory.?.flush();
    try persister.load(&fixture.memory.?.fabric);
    try std.testing.expectEqual(@as(i64, 1), fixture.memory.?.size());
}

fn writeFile(path: []const u8, contents: []const u8) !void {
    const file = try fs.cwd().createFile(path, .{});
    defer file.close();

    try file.writeAll(contents);
}

test "snapshot disk full preserves the last completed snapshot" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const path = try std.fmt.allocPrint(
        fixture.allocator,
        "./tmp/persist-full-{d}",
        .{runtime_io.timestampNanoseconds()},
    );
    defer fixture.allocator.free(path);

    try fs.cwd().makePath(path);
    defer fs.cwd().deleteTree(path) catch {};

    fixture.snapshot.?.path = path;

    const memory = &fixture.memory.?;
    try memory.put("before", .{ .int = 7 });
    _ = try fixture.snapshot.?.save(&memory.fabric);

    const last_save = memory.persister.last_save.load(.monotonic);
    for ([_]bool{ false, true }) |fail_sync| {
        try memory.put("after", .{ .int = 8 });

        {
            var disk: fixtures.DiskFull = .{
                .remaining = if (fail_sync) std.math.maxInt(usize) else 8,
                .fail_sync = fail_sync,
            };

            disk.start();
            defer disk.stop();

            try std.testing.expectError(error.NoSpaceLeft, fixture.snapshot.?.save(&memory.fabric));

            if (!fail_sync) {
                try std.testing.expectEqual(@as(usize, 0), disk.remaining);
            }
        }

        try std.testing.expectEqual(last_save, memory.persister.last_save.load(.monotonic));
        memory.flush();
        try fixture.snapshot.?.load(&memory.fabric);
        try std.testing.expectEqual(@as(i64, 7), (try storedValue(&memory.fabric, "before")).int);
        try std.testing.expectError(error.NotFound, storedValue(&memory.fabric, "after"));
    }

    try memory.put("after", .{ .int = 8 });
    _ = try fixture.snapshot.?.save(&memory.fabric);
    memory.flush();
    try fixture.snapshot.?.load(&memory.fabric);
    try std.testing.expectEqual(@as(i64, 7), (try storedValue(&memory.fabric, "before")).int);
    try std.testing.expectEqual(@as(i64, 8), (try storedValue(&memory.fabric, "after")).int);
}

// Verifies saving writes a snapshot and reports its serialized length.
test "should save" {
    fs.cwd().makePath("./tmp/persist-save") catch {};

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    fixture.snapshot.?.path = "./tmp/persist-save/";

    try fixture.memory.?.put("test1", .{ .str = "testtest" });
    try fixture.memory.?.put("test2", .{ .str = "testtest" });
    try fixture.memory.?.put("test3", .{ .str = "testtest" });
    try fixture.memory.?.put("test4", .{ .str = "testtest" });

    const result = try fixture.snapshot.?.save(&fixture.memory.?.fabric);

    try std.testing.expect(result > 108);

    const filename = try std.fmt.allocPrint(
        std.testing.allocator,
        "./tmp/persist-save/dump_{d}.zcpf",
        .{fixture.memory.?.persister.last_save.load(.monotonic)},
    );
    defer std.testing.allocator.free(filename);

    fs.cwd().deleteFile(filename) catch {};
    fs.cwd().deleteDir("./tmp/persist-save") catch {};
}

test "a snapshot taken during writes is one consistent instant" {
    const allocator = std.testing.allocator;
    const path = try std.fmt.allocPrint(
        allocator,
        "./tmp/persist-concurrent-{d}",
        .{runtime_io.timestampNanoseconds()},
    );
    defer allocator.free(path);
    defer fs.cwd().deleteTree(path) catch {};

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();
    fixture.snapshot.?.path = path;

    const memory = &fixture.memory.?;

    const Writer = struct {
        fn run(
            target: *Memory,
            stop: *std.atomic.Value(bool),
            failed: *std.atomic.Value(bool),
        ) void {
            var round: i64 = 0;
            while (!stop.load(.acquire)) : (round += 1) {
                var names: [32][8]u8 = undefined;
                var entries: [64]types.ZType = undefined;
                for (&names, 0..) |*name, index| {
                    entries[index * 2] = .{
                        .str = std.fmt.bufPrint(name, "pair{d}", .{index}) catch unreachable,
                    };

                    entries[index * 2 + 1] = .{ .int = round };
                }

                target.putAll(&entries) catch return failed.store(true, .release);
            }
        }
    };

    var name: [16]u8 = undefined;
    for (0..32) |index| {
        try memory.put(try std.fmt.bufPrint(&name, "pair{d}", .{index}), .{ .int = 0 });
    }

    for (0..2000) |index| {
        try memory.put(try std.fmt.bufPrint(&name, "filler{d}", .{index}), .{ .int = 1 });
    }

    var stop: std.atomic.Value(bool) = .init(false);
    var failed: std.atomic.Value(bool) = .init(false);
    const writer = try std.Thread.spawn(.{}, Writer.run, .{ memory, &stop, &failed });
    var restored = try Memory.init(allocator, fixture.config, &fixture.snapshot.?);
    defer restored.deinit();

    {
        defer writer.join();
        defer stop.store(true, .release);

        for (0..20) |_| {
            _ = try fixture.snapshot.?.save(&memory.fabric);
            restored.flush();
            try fixture.snapshot.?.load(&restored.fabric);
            try std.testing.expectEqual(@as(i64, 2032), restored.size());

            const expected = (try storedValue(&restored.fabric, "pair0")).int;
            for (0..32) |index| {
                try std.testing.expectEqual(
                    expected,
                    (try storedValue(
                        &restored.fabric,
                        try std.fmt.bufPrint(&name, "pair{d}", .{index}),
                    )).int,
                );
            }
        }
    }

    try std.testing.expect(!failed.load(.acquire));
}

test "a snapshot larger than the memory limit is restored completely" {
    const allocator = std.testing.allocator;
    const path = try std.fmt.allocPrint(
        allocator,
        "./tmp/persist-limit-{d}",
        .{runtime_io.timestampNanoseconds()},
    );
    defer allocator.free(path);
    defer fs.cwd().deleteTree(path) catch {};

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const persister = &fixture.snapshot.?;
    persister.path = path;

    const memory = &fixture.memory.?;
    var name: [16]u8 = undefined;
    for (0..2000) |index| {
        try memory.put(try std.fmt.bufPrint(&name, "key{d}", .{index}), .{ .int = 1 });
    }

    _ = try persister.save(&memory.fabric);

    const dir = try fs.cwd().openDir(path, .{});
    defer dir.close();

    const older = try dir.createFile("dump_1.zcpf", .{});
    try older.writeAll("zcpf%0\r\n:00000000\r\n");
    older.close();

    var config = fixture.config;
    config.max_memory = 0;
    config.memory = .{ .shard_count = 1, .default_capacity = 8, .limit = 32 * 1024 };

    var limited = try Memory.init(allocator, config, persister);
    defer limited.deinit();

    try persister.load(&limited.fabric);
    try std.testing.expectEqual(@as(i64, 2000), limited.size());

    // The limit applies again afterwards.
    try std.testing.expectError(error.MemoryLimitExceeded, limited.put("new", .{ .str = "value" }));
}

test "missing snapshots are distinguished from damaged ones" {
    const allocator = std.testing.allocator;
    const path = try std.fmt.allocPrint(
        allocator,
        "./tmp/persist-missing-{d}",
        .{runtime_io.timestampNanoseconds()},
    );
    defer allocator.free(path);
    defer fs.cwd().deleteTree(path) catch {};

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const persister = &fixture.snapshot.?;
    persister.path = path;

    const fabric = &fixture.memory.?.fabric;
    try std.testing.expectEqual(@as(?i64, null), try persister.newestTimestamp());
    try std.testing.expectError(error.SnapshotNotFound, persister.load(fabric));

    const lock = try persister.acquireLock();
    defer lock.close();

    try std.testing.expectError(error.AlreadyLocked, persister.acquireLock());
    try std.testing.expectError(error.SnapshotNotFound, persister.load(fabric));

    _ = try persister.save(fabric);
    try persister.load(fabric);

    const timestamp = (try persister.newestTimestamp()).?;
    try std.testing.expectEqual(persister.last_save.load(.monotonic), timestamp);

    const file_path = try std.fmt.allocPrint(allocator, "{s}/dump_{d}.zcpf", .{ path, timestamp });
    defer allocator.free(file_path);

    const file = try fs.cwd().openFile(file_path, .{ .mode = .read_write });
    defer file.close();

    try file.inner.writePositionalAll(runtime_io.get(), "f", 27);
    try std.testing.expectError(error.InvalidFile, persister.load(fabric));
}

test "stored values nested deeper than network input allows are restored" {
    const allocator = std.testing.allocator;
    const path = try std.fmt.allocPrint(
        allocator,
        "./tmp/persist-deep-{d}",
        .{runtime_io.timestampNanoseconds()},
    );
    defer allocator.free(path);
    defer fs.cwd().deleteTree(path) catch {};

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const persister = &fixture.snapshot.?;
    persister.path = path;

    const memory = &fixture.memory.?;

    const depth = 1000;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();

    var value: types.ZType = .{ .int = 7 };
    for (0..depth) |_| {
        var outer: types.ZType.Array = .init(arena.allocator());
        try outer.append(value);
        value = .{ .array = outer };
    }

    try memory.put("deep", value);
    _ = try persister.save(&memory.fabric);
    memory.flush();
    try persister.load(&memory.fabric);

    var restored = try storedValue(&memory.fabric, "deep");
    for (0..depth) |_| {
        restored = restored.array.items[0];
    }

    try std.testing.expectEqual(@as(i64, 7), restored.int);
}

test "stopping the client that requested a snapshot does not interrupt it" {
    const allocator = std.testing.allocator;
    const path = try std.fmt.allocPrint(
        allocator,
        "./tmp/persist-canceled-{d}",
        .{runtime_io.timestampNanoseconds()},
    );
    defer allocator.free(path);
    defer fs.cwd().deleteTree(path) catch {};

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const persister = &fixture.snapshot.?;
    persister.path = path;

    const memory = &fixture.memory.?;
    var name: [16]u8 = undefined;
    for (0..2000) |index| {
        try memory.put(try std.fmt.bufPrint(&name, "key{d}", .{index}), .{ .int = 1 });
    }

    const Work = struct {
        fn write(io: std.Io, target: *Memory, stop: *std.atomic.Value(bool)) void {
            runtime_io.thread_runtime = io;
            defer runtime_io.thread_runtime = null;

            var buffer: [16]u8 = undefined;
            var index: usize = 0;
            while (!stop.load(.acquire)) : (index += 1) {
                target.put(
                    std.fmt.bufPrint(&buffer, "key{d}", .{index % 2000}) catch unreachable,
                    .{ .int = 2 },
                ) catch return;
            }
        }
    };

    var backend: runtime_io.Evented = undefined;
    try backend.init(allocator);
    defer backend.deinit();

    const io = backend.io();
    const previous = runtime_io.thread_runtime;
    runtime_io.thread_runtime = io;
    defer runtime_io.thread_runtime = previous;

    var stop: std.atomic.Value(bool) = .init(false);
    var writers: [2]std.Thread = undefined;
    for (&writers) |*writer| {
        writer.* = try std.Thread.spawn(.{}, Work.write, .{ io, memory, &stop });
    }

    defer for (writers) |writer| writer.join();
    defer stop.store(true, .release);

    for (0..20) |_| {
        var save = try io.concurrent(Handler.save, .{ persister, &memory.fabric });
        try io.sleep(.fromMicroseconds(10), .awake);
        try std.testing.expect(try save.cancel(io) > 0);
    }
}

test "a save past its deadline fails without touching existing snapshots" {
    const allocator = std.testing.allocator;
    const path = try std.fmt.allocPrint(
        allocator,
        "./tmp/persist-deadline-{d}",
        .{runtime_io.timestampNanoseconds()},
    );
    defer allocator.free(path);
    defer fs.cwd().deleteTree(path) catch {};

    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const persister = &fixture.snapshot.?;
    persister.path = path;

    const memory = &fixture.memory.?;
    try memory.put("saved", .{ .int = 1 });
    _ = try memory.save();

    const kept = (try persister.newestTimestamp()).?;

    // Large enough that writing it takes far longer than the deadline.
    var name: [16]u8 = undefined;
    for (0..200_000) |index| {
        try memory.put(try std.fmt.bufPrint(&name, "key{d}", .{index}), .{ .int = 1 });
    }

    for ([_]i64{ 0, 2 }) |allowed_ms| {
        persister.setDeadline(runtime_io.awakeMilliseconds() + allowed_ms);
        try std.testing.expectError(error.ShutdownTimeout, persister.saveFinal(&memory.fabric));
    }

    try std.testing.expect(!persister.isSaveInProgress());

    const dir = try fs.cwd().openDir(path, .{ .iterate = true });
    defer dir.close();

    var files: usize = 0;
    var iterator = dir.iterate();
    while (try iterator.next()) |_| {
        files += 1;
    }

    try std.testing.expectEqual(@as(usize, 1), files);
    try std.testing.expectEqual(kept, (try persister.newestTimestamp()).?);

    persister.setDeadline(null);
    _ = try persister.saveFinal(&memory.fabric);
    memory.flush();
    try persister.load(&memory.fabric);
    try std.testing.expectEqual(@as(i64, 200_001), memory.size());
}
