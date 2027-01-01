const std = @import("std");
const fs = @import("fs");
const daemon = @import("../../server/daemon.zig");

test "PID file stays locked and is not truncated by a second instance" {
    const path = "./tmp/daemon-lock.pid";
    try std.Io.Dir.cwd().writeFile(
        std.testing.io,
        .{ .sub_path = path, .data = "a longer stale value" },
    );
    defer fs.cwd().deleteFile(path) catch {};

    {
        const file = try daemon.createPidFile(path, 123);
        defer file.close();

        try std.testing.expectError(error.AlreadyRunning, daemon.createPidFile(path, 456));
        try expectContents(path, "123");
    }

    const next = try daemon.createPidFile(path, 456);
    defer next.close();

    try expectContents(path, "456");
}

fn expectContents(path: []const u8, expected: []const u8) !void {
    const file = try fs.cwd().openFile(path, .{});
    defer file.close();

    var buffer: [32]u8 = undefined;
    const size: usize = @intCast((try file.stat()).size);
    try std.testing.expectEqualStrings(expected, buffer[0..try file.readAll(buffer[0..size])]);
}
