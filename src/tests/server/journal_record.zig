const std = @import("std");
const journal_record = @import("../../server/storage/journal_record.zig");

const testing = std.testing;
const HEADER_SIZE = journal_record.HEADER_SIZE;

const COMMAND = "*1\r\n$5\r\nFLUSH\r\n";

/// Header of `COMMAND`.
const PINNED = [HEADER_SIZE]u8{
    0x01, 0x0f, 0x00, 0x00, 0x00, 0x00, 0xdc, 0x6c, 0x9a, 0x99, 0x0a, 0x50,
};

test "the encoding of records does not change" {
    // Existing journals cannot be read anymore if these bytes change.
    try testing.expectEqualSlices(u8, &PINNED, &journal_record.headerOf(COMMAND));
}

test "a header fits only the payload that it was made for" {
    const header = journal_record.parse(&journal_record.headerOf(COMMAND)).?;
    try testing.expectEqual(COMMAND.len, header.length);
    try testing.expect(journal_record.matches(header, COMMAND));
    try testing.expect(!journal_record.matches(header, "*1\r\n$5\r\nflush\r\n"));
}

test "damaged headers are recognized" {
    for (0..8 * 8) |bit| {
        var header = journal_record.headerOf(COMMAND);
        header[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        try testing.expectEqual(null, journal_record.parse(&header));
    }

    // Zeros, as in a part of a file that was never written.
    try testing.expectEqual(null, journal_record.parse(&@splat(0)));
}
