const std = @import("std");
const sync = @import("sync");
const Queue = @import("../../server/storage/journal_queue.zig");

const testing = std.testing;

/// Removes all records from the queue and appends them to `output`.
fn drain(queue: *Queue, output: *std.array_list.Managed(u8)) !void {
    try queue.closeCurrent();

    const list = queue.takeClosed();
    defer queue.recycle(list);

    var next = list;
    while (next) |chunk| : (next = chunk.next) {
        try testing.expectEqual(@as(u64, output.items.len), chunk.start);
        try output.appendSlice(chunk.records());
    }
}

test "records of all sizes keep their order across chunks" {
    var queue = try Queue.init(testing.allocator, 64, 128);
    defer queue.deinit();

    var expected = std.array_list.Managed(u8).init(testing.allocator);
    defer expected.deinit();

    var actual = std.array_list.Managed(u8).init(testing.allocator);
    defer actual.deinit();

    // Below, equal to, and above the chunk size, with and without a terminator.
    for (0..600) |index| {
        var record: [150]u8 = undefined;
        const length = 1 + index * 7 % record.len;
        @memset(record[0..length], @intCast('a' + index % 26));

        const terminator: ?u8 = if (index % 3 == 0) null else '\n';

        try expected.appendSlice(record[0..length]);

        if (terminator) |byte| {
            try expected.append(byte);
        }

        const position = try queue.append(record[0..length], terminator);
        try testing.expectEqual(@as(u64, expected.items.len), position);
        try testing.expectEqual(position, queue.position());

        if (index % 50 == 0) {
            try drain(&queue, &actual);
        }
    }

    try drain(&queue, &actual);
    try testing.expectEqualStrings(expected.items, actual.items);
    try testing.expectEqual(queue.position(), queue.closedEnd());
    try testing.expect(queue.free_count <= 2);
}

test "concurrent appends lose nothing and keep the order of each thread" {
    const thread_count = 6;
    const record_count = 20_000;
    const Record = extern struct { thread: u32, index: u32 };

    const Shared = struct {
        queue: Queue,
        mutex: sync.Mutex = .{},
        running: std.atomic.Value(u32) = .init(thread_count),
        failed: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This(), thread: u32) void {
            defer _ = self.running.fetchSub(1, .release);

            for (0..record_count) |index| {
                const record: Record = .{ .thread = thread, .index = @intCast(index) };
                if (self.queue.tryAppend(std.mem.asBytes(&record), null) != null) continue;

                self.mutex.lock();
                defer self.mutex.unlock();

                _ = self.queue.append(
                    std.mem.asBytes(&record),
                    null,
                ) catch self.failed.store(true, .release);
            }
        }
    };

    // Small chunks that are reused often.
    var shared: Shared = .{ .queue = try .init(testing.allocator, 200, 400) };
    defer shared.queue.deinit();

    var threads: [thread_count]std.Thread = undefined;
    for (&threads, 0..) |*thread, index| {
        thread.* = try std.Thread.spawn(.{}, Shared.run, .{ &shared, @as(u32, @intCast(index)) });
    }

    var next_index: [thread_count]u32 = @splat(0);
    var ordered = true;
    var finished = false;
    while (!finished) {
        finished = shared.running.load(.acquire) == 0;

        const list = list: {
            shared.mutex.lock();
            defer shared.mutex.unlock();

            shared.queue.closeCurrent() catch shared.failed.store(true, .release);

            break :list shared.queue.takeClosed();
        };

        var next = list;
        while (next) |chunk| : (next = chunk.next) {
            var records = chunk.records();
            while (records.len != 0) : (records = records[@sizeOf(Record)..]) {
                const record = std.mem.bytesToValue(Record, records[0..@sizeOf(Record)]);
                if (record.thread >= thread_count or record.index != next_index[record.thread]) {
                    ordered = false;
                    continue;
                }

                next_index[record.thread] += 1;
            }
        }

        shared.mutex.lock();
        defer shared.mutex.unlock();

        shared.queue.recycle(list);
    }

    for (threads) |thread| {
        thread.join();
    }

    try testing.expect(ordered);
    try testing.expect(!shared.failed.load(.acquire));

    for (next_index) |count| {
        try testing.expectEqual(@as(u32, record_count), count);
    }
}

test "records can be written although memory is exhausted" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var queue = try Queue.init(failing.allocator(), 16, 16);
    defer queue.deinit();

    var output = std.array_list.Managed(u8).init(testing.allocator);
    defer output.deinit();

    failing.fail_index = failing.alloc_index;

    for (0..3) |_| {
        _ = try queue.append("0123456789", null);
        try testing.expectError(error.OutOfMemory, queue.append("too much", null));
        try testing.expectError(error.OutOfMemory, queue.append("larger than a whole chunk", null));
        try drain(&queue, &output);
    }

    try testing.expectEqualStrings("012345678901234567890123456789", output.items);
}
