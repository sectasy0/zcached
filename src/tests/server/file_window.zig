const std = @import("std");
const fs = @import("fs");
const runtime_io = @import("runtime_io");
const FileWindow = @import("../../server/storage/file_window.zig");

test "a file window returns every byte and grows only for larger items" {
    const allocator = std.testing.allocator;
    const path = try std.fmt.allocPrint(
        allocator,
        "./tmp/window-{d}",
        .{runtime_io.timestampNanoseconds()},
    );
    defer allocator.free(path);
    defer fs.cwd().deleteFile(path) catch {};

    var contents: [1000]u8 = undefined;
    for (&contents, 0..) |*byte, index| {
        byte.* = @truncate(index *% 31);
    }

    const file = try fs.cwd().createFile(path, .{ .read = true });
    defer file.close();

    try file.writeAll(&contents);

    var window: FileWindow = try .init(allocator, file, 16);
    defer window.deinit();

    // Items of 7 bytes never fill the buffer.
    var consumed: usize = 0;
    while (consumed + 7 <= contents.len) : (consumed += 7) {
        while (window.unread().len < 7) {
            try std.testing.expect(try window.readMore());
        }

        try std.testing.expectEqual(@as(u64, consumed), window.offset());
        try std.testing.expectEqualStrings(contents[consumed..][0..7], window.unread()[0..7]);
        window.skip(7);
    }

    try std.testing.expectEqual(@as(usize, 16), window.buffer.len);

    // One item that is larger than the buffer.
    window.seek(100);
    while (try window.readMore()) {}

    try std.testing.expectEqualStrings(contents[100..], window.unread());
    try std.testing.expectEqual(@as(u64, 100), window.offset());
}
