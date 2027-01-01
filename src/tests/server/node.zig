const std = @import("std");
const Node = @import("../../server/storage/node.zig");
const ZType = @import("../../protocol/types.zig").ZType;
const helper = @import("../helper.zig");

test "nodes return the key, value, and expiry they were created with" {
    const allocator = std.testing.allocator;
    const text = try allocator.alloc(u8, 70 * 1024);
    defer allocator.free(text);

    for (text, 0..) |*byte, index| {
        byte.* = @truncate(index *% 31);
    }

    const lengths = [_]usize{
        0,
        1,
        7,
        8,
        20,
        47,
        48,
        49,
        100,
        1000,
        1024,
        Node.min_shared - 1,
        Node.min_shared,
        32 * 1024 + 1,
        70 * 1024,
    };

    for (lengths) |key_len| {
        for (lengths) |value_len| {
            const key = text[text.len - key_len ..];
            const value = text[0..value_len];
            const bulk = try Node.create(allocator, key, .{ .str = value }, 5);
            defer bulk.destroy(allocator);

            try std.testing.expectEqualSlices(u8, key, bulk.key());
            try std.testing.expectEqualSlices(u8, value, bulk.value().str);
            try std.testing.expectEqual(@as(i64, 5), bulk.expired_at);

            const simple = try Node.create(allocator, key, .{ .sstr = value }, 0);
            defer simple.destroy(allocator);

            try std.testing.expectEqualSlices(u8, key, simple.key());
            try std.testing.expectEqualSlices(u8, value, simple.value().sstr);
        }
    }

    var array: ZType.Array = .init(allocator);
    defer array.deinit();

    try array.appendSlice(&.{ .{ .int = 1 }, .{ .str = "two" }, .{ .bool = true } });

    const values = [_]ZType{
        .{ .int = std.math.minInt(i64) },
        .{ .float = 1.5 },
        .{ .bool = false },
        .null,
        .{ .array = array },
    };

    for (values) |value| {
        const node = try Node.create(allocator, "key", value, std.math.maxInt(i64));
        defer node.destroy(allocator);

        try std.testing.expectEqualStrings("key", node.key());
        try helper.expectEqualZTypes(value, node.value());
        try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), node.expired_at);
    }
}

test "nodes are overwritten in place only by values of the same shape" {
    const allocator = std.testing.allocator;
    const long: [40 * 1024]u8 = @splat('x');
    const other: [40 * 1024]u8 = @splat('y');

    const values = [_]ZType{
        .{ .str = "abc" },
        .{ .sstr = "abc" },
        .{ .str = &long },
        .{ .sstr = &long },
        .{ .int = 1 },
        .{ .bool = true },
        .{ .str = "abcd" },
    };

    for (values, 0..) |stored, index| {
        for (values, 0..) |new, new_index| {
            const node = try Node.create(allocator, "key", stored, 0);
            defer node.destroy(allocator);

            const same_shape = index == new_index and stored != .bool;
            try std.testing.expectEqual(same_shape, node.overwrite(new));
            try helper.expectEqualZTypes(stored, node.value());
        }
    }

    const node = try Node.create(allocator, "key", .{ .str = &long }, 0);
    defer node.destroy(allocator);

    try std.testing.expect(node.overwrite(.{ .str = &other }));
    try std.testing.expectEqualSlices(u8, &other, node.value().str);
    try std.testing.expect(node.overwrite(node.value()));
    try std.testing.expectEqualSlices(u8, &other, node.value().str);
    try std.testing.expectEqualStrings("key", node.key());
}

test "a shared value stays unchanged until its last reader is done" {
    const allocator = std.testing.allocator;
    const text: [Node.min_shared]u8 = @splat('x');
    const other: [Node.min_shared]u8 = @splat('y');

    const node = try Node.create(allocator, "key", .{ .str = &text }, 0);
    const first = node.share().?;
    const second = node.share().?;
    try std.testing.expect(!node.overwrite(.{ .str = &other }));

    // Leaves the map while two replies are sending it.
    node.destroy(allocator);
    try std.testing.expect(!node.unshare());
    try std.testing.expectEqualSlices(u8, &text, first);
    try std.testing.expectEqualSlices(u8, &text, second);
    try std.testing.expect(node.unshare());
    node.free(allocator);

    const reused = try Node.create(allocator, "key", .{ .str = &text }, 0);
    defer reused.destroy(allocator);

    _ = reused.share().?;
    try std.testing.expect(!reused.unshare());
    try std.testing.expect(reused.overwrite(.{ .str = &other }));

    for ([_]ZType{ .{ .str = text[1..] }, .{ .sstr = &text }, .{ .int = 1 }, .null }) |value| {
        const copied = try Node.create(allocator, "key", value, 0);
        defer copied.destroy(allocator);

        try std.testing.expectEqual(null, copied.share());
    }
}

test "creating a node releases everything if an allocation fails" {
    const Create = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const long: [40 * 1024]u8 = @splat('x');
            for ([_]ZType{ .{ .str = "short" }, .{ .str = &long }, .{ .int = 1 } }) |value| {
                const node = try Node.create(allocator, "key", value, 0);
                node.destroy(allocator);
            }
        }
    };

    try std.testing.checkAllAllocationFailures(std.testing.allocator, Create.run, .{});
}
