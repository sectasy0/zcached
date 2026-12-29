const std = @import("std");
const frame = @import("../../protocol/frame.zig");
const Deserializer = @import("../../protocol/deserializer.zig").Deserializer;
const ProtocolHandler = @import("../../protocol/handler.zig").ProtocolHandler;
const fixed_buffer_stream = @import("../../protocol/fixed_buffer_stream.zig");

const injected = "a\x03*1\r\n$5\r\nFLUSH\r\n\x03z";

/// Feeds growing prefixes and verifies the frame completes only at its last byte.
fn expectBoundary(bytes: []const u8) !void {
    var whole: frame.Scanner = .{};
    try std.testing.expectEqual(@as(?usize, bytes.len - 1), whole.scan(bytes));
    try std.testing.expectEqual(@as(?usize, bytes.len - 1), whole.scan(bytes));

    var incremental: frame.Scanner = .{};
    for (0..bytes.len) |length|
        try std.testing.expectEqual(@as(?usize, null), incremental.scan(bytes[0..length]));
    try std.testing.expectEqual(@as(?usize, bytes.len - 1), incremental.scan(bytes));
}

test "frame scanner treats the delimiter as payload inside strings" {
    try expectBoundary(std.fmt.comptimePrint("*3\r\n$3\r\nSET\r\n$1\r\nk\r\n${d}\r\n{s}\r\n\x03", .{ injected.len, injected }));
    try expectBoundary("*2\r\n+a\x03b\r\n$1\r\n\x03\r\n\x03");
    try expectBoundary("$2\r\n\r\n\r\n\x03");
}

test "frame scanner follows every value type and nesting" {
    try expectBoundary("+PONG\r\n\x03");
    try expectBoundary("-NOT_FOUND\r\n\x03");
    try expectBoundary("_\r\n\x03");
    try expectBoundary("*0\r\n\x03");
    try expectBoundary("*4\r\n:1\r\n,1.5\r\n#t\r\n_\r\n\x03");
    try expectBoundary("%2\r\n$1\r\na\r\n*2\r\n:1\r\n~1\r\n:2\r\n+b\r\n/1\r\n$0\r\n\r\n\x03");
}

test "frame scanner ends malformed frames at the next delimiter" {
    const cases = [_][]const u8{
        "\x03",
        "PING\x03",
        ":42\x03",
        "*2\r\n$4\r\nPING\r\n\x03",
        "$3\r\nabcdef\r\n\x03",
        "$x\r\n\x03",
        "*18446744073709551615\r\n\x03",
        "$18446744073709551615\r\n\x03",
        "%18446744073709551615\r\n\x03",
        "_x\r\n\x03",
        ":1\n\x03",
        "*1\r\n$4\r\nPING\r\nextra\x03",
        "*1\r\n$4\r\nPING\x03",
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {f}\n", .{std.zig.fmtString(case)});
        try expectBoundary(case);
    }
}

test "frame scanner agrees with the parser on random values" {
    var random_state = std.Random.DefaultPrng.init(0x7a63);
    const random = random_state.random();
    const alphabet = "\x03\r\n$*+:%a1";
    for (0..2000) |_| {
        var output = std.array_list.Managed(u8).init(std.testing.allocator);
        defer output.deinit();
        const count = random.uintLessThan(usize, 5);
        try output.print("*{d}\r\n", .{count});
        for (0..count) |_| {
            var text: [24]u8 = undefined;
            const slice = text[0..random.uintAtMost(usize, text.len)];
            for (slice) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
            try Deserializer.write(&output, if (random.boolean()) .{ .str = slice } else .{ .sstr = slice });
        }
        const value_end = output.items.len;
        try output.append(frame.DELIMITER);
        try output.appendSlice("*1\r\n$4\r\nPING\r\n\x03");

        var scanner: frame.Scanner = .{};
        try std.testing.expectEqual(@as(?usize, value_end), scanner.scan(output.items));
        var parser = try ProtocolHandler.init(std.testing.allocator);
        defer parser.deinit();
        var stream = fixed_buffer_stream.fixedBufferStream(output.items);
        const value = try parser.serialize(stream.reader());
        try std.testing.expectEqual(count, value.array.items.len);
        try std.testing.expectEqual(value_end, stream.pos);
    }
}
