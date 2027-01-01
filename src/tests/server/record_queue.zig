const std = @import("std");

const RecordQueue = @import("../../server/record_queue.zig");

const capacity = 64 * 1024;

test "records of any size survive many laps of the buffer" {
    var queue: RecordQueue = try .init(capacity);
    defer queue.deinit();

    var output: std.array_list.Managed(u8) = try .initCapacity(std.testing.allocator, capacity);
    defer output.deinit();

    var record: [3000]u8 = undefined;
    var sizes: [40]usize = undefined;
    for (0..2000) |round| {
        var count: usize = 0;
        while (count < sizes.len) : (count += 1) {
            const size = (round * 131 + count * 977) % record.len;
            @memset(record[0..size], 'a' + @as(u8, @intCast((round + count) % 26)));
            if (queue.push(record[0..size], capacity) == null) break;

            sizes[count] = size;
        }

        try std.testing.expect(count > 0 and queue.isReady());

        output.clearRetainingCapacity();
        try std.testing.expectEqual(count, queue.drain(&output));

        var rest: []const u8 = output.items;
        for (sizes[0..count], 0..) |size, index| {
            for (rest[0..size]) |byte| {
                try std.testing.expectEqual('a' + @as(u8, @intCast((round + index) % 26)), byte);
            }

            rest = rest[size..];
        }

        try std.testing.expectEqual(0, rest.len);
        try std.testing.expectEqual(0, queue.used());

        // Whatever earlier laps left behind is not a record.
        try std.testing.expect(!queue.isReady());
    }
}

test "the limit bounds the bytes in use and a small output takes whole records" {
    var queue: RecordQueue = try .init(capacity);
    defer queue.deinit();

    var output: std.array_list.Managed(u8) = try .initCapacity(std.testing.allocator, 25);
    defer output.deinit();

    // Each takes 16 bytes and a header of 16 bytes.
    for (0..4) |_| {
        try std.testing.expect(queue.push("0123456789", 128) != null);
    }

    try std.testing.expectEqual(null, queue.push("", 128));
    try std.testing.expectEqual(128, queue.used());

    const room: usize = @min(output.capacity / 10, 4);
    try std.testing.expectEqual(room, queue.drain(&output));
    try std.testing.expectEqual(room * 10, output.items.len);
    try std.testing.expect(queue.push("", 128) != null);
}

test "leftovers of an old header after a text are not taken for a record" {
    var queue: RecordQueue = try .init(capacity);
    defer queue.deinit();

    var output: std.array_list.Managed(u8) = try .initCapacity(std.testing.allocator, capacity);
    defer output.deinit();

    // A header at 32, then text over its first bytes one lap later.
    _ = queue.push("0123456789", capacity).?;

    const old = queue.push("0123456789", capacity).?;
    const filler: [capacity - 80]u8 = @splat('x');
    _ = queue.push(&filler, capacity).?;
    _ = queue.drain(&output);
    try std.testing.expectEqual(64, old);
    _ = queue.push("0123456789abcdef0123", capacity).?;

    const word = std.mem.readInt(u64, queue.buffer[32..40], .little);
    try std.testing.expectEqual(std.mem.readInt(u64, "0123\x00\x00\x00\x00", .little), word);
}
