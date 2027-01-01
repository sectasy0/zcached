const stdlib = @import("std");

const std = struct {
    pub const testing = stdlib.testing;
    pub const array_list = stdlib.array_list;
};

const ProtocolHandlerT = @import("../../protocol/handler.zig").ProtocolHandlerT;
const fixed_buffer_stream = @import("../../protocol/fixed_buffer_stream.zig");
const types = @import("../../protocol/types.zig");

// Verifies the handler parses one command array into its typed arguments.
test "serialize" {
    var stream = fixed_buffer_stream.fixedBufferStream(
        "*3\r\n$3\r\nSET\r\n$9\r\nmycounter\r\n:42\r\n",
    );

    const reader = stream.reader();

    const HandlerType = ProtocolHandlerT(@TypeOf(reader));
    var handler = try HandlerType.init(std.testing.allocator);
    defer handler.deinit();

    const result = try handler.serialize(reader);
    const result_array = result.array.items;
    try std.testing.expectEqualStrings("SET", result_array[0].str);
    try std.testing.expectEqualStrings("mycounter", result_array[1].str);
    try std.testing.expectEqual(42, result_array[2].int);
}

// Verifies the handler encodes a typed array using the protocol wire format.
test "deserialize" {
    var array = try std.array_list.Managed(types.ZType).initCapacity(std.testing.allocator, 3);
    defer array.deinit();

    try array.append(.{ .str = "first" });
    try array.append(.{ .str = "second" });
    try array.append(.{ .str = "third" });

    const HandlerType = ProtocolHandlerT(fixed_buffer_stream.FixedBufferStream.Reader);
    var handler = try HandlerType.init(std.testing.allocator);
    defer handler.deinit();

    const result = try handler.deserialize(.{ .array = array });
    const expected = "*3\r\n$5\r\nfirst\r\n$6\r\nsecond\r\n$5\r\nthird\r\n";
    try std.testing.expectEqualStrings(expected, result);
}

test "requests reject error values that clients accept" {
    const Reader = fixed_buffer_stream.FixedBufferStream.Reader;
    const Parser = @import("../../protocol/serializer.zig").SerializerT(Reader);
    for ([_][]const u8{
        "-x\r\n",
        "~1\r\n-x\r\n",
        "/1\r\n-x\r\n",
        "*1\r\n%1\r\n+k\r\n-x\r\n",
    }) |encoded| {
        var handler = try ProtocolHandlerT(Reader).init(std.testing.allocator);
        defer handler.deinit();

        var request = fixed_buffer_stream.fixedBufferStream(encoded);
        try std.testing.expectError(error.Unprocessable, handler.serialize(request.reader()));

        var parser = try Parser.init(std.testing.allocator);
        defer parser.deinit();

        var response = fixed_buffer_stream.fixedBufferStream(encoded);
        _ = try parser.process(response.reader());
    }
}
