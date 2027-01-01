const std = @import("std");
const fs = @import("fs");
const ctime = @import("c");
const utils = @import("../../server/utils.zig");

test "enumTypeFromStr" {
    const Tag = enum {
        a,
        b,
    };

    const str = "A";
    const expected = Tag.a;
    const actual = utils.enumTypeFromStr(Tag, str).?;
    try std.testing.expectEqual(expected, actual);
}

test "createPath creates missing parent directories" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buffer: [128]u8 = undefined;
    const parent = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}/a/b", .{&tmp.sub_path});

    try expectCreatesParent(parent);

    // An existing directory is not an error.
    try expectCreatesParent(parent);
}

test "createPath accepts an absolute path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buffer: [128]u8 = undefined;
    const base = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const absolute = try fs.cwd().realpathAlloc(std.testing.allocator, base);
    defer std.testing.allocator.free(absolute);

    const parent = try fs.path.join(std.testing.allocator, &.{ absolute, "a", "b" });
    defer std.testing.allocator.free(parent);

    try expectCreatesParent(parent);
}

test "createPath gives other users no access to new directories" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buffer: [128]u8 = undefined;
    const parent = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}/logs", .{&tmp.sub_path});

    // The result must not depend on the umask.
    const previous = std.c.umask(0);
    defer _ = std.c.umask(previous);

    try expectCreatesParent(parent);

    const mode: u32 = (try fs.cwd().statFile(parent)).permissions.toMode();
    try std.testing.expectEqual(@as(u32, 0o700), mode & 0o777);
}

/// Calls `createPath` for a file in `parent` and checks that only the directory appears.
fn expectCreatesParent(parent: []const u8) !void {
    const file_path = try fs.path.join(std.testing.allocator, &.{ parent, "file.txt" });
    defer std.testing.allocator.free(file_path);

    utils.createPath(file_path);

    var dir = try fs.cwd().openDir(parent, .{});
    dir.close();
    try std.testing.expectError(error.FileNotFound, fs.cwd().openFile(file_path, .{}));
}

test "timestampf should format current time correctly" {
    var buff: [40]u8 = undefined;
    const expected = "2024-01-06T12:00:00.000 UTC";
    _ = expected;

    var ex_buffer: [40]u8 = undefined;

    const time = ctime.time(null);
    const local_time = ctime.localtime(&time);

    const time_len = ctime.strftime(
        &ex_buffer,
        ex_buffer.len,
        "%Y-%m-%dT%H:%M:%S.000 %Z",
        local_time,
    );

    const actual_len = utils.timestampf(buff[0..]);
    const actual = std.mem.bytesAsSlice(u8, buff[0..actual_len]);

    try std.testing.expectEqualStrings(ex_buffer[0..time_len], actual);
}

test "repr" {
    const expected: []const u8 = "Hello\\r\\nWorld";
    const input: []const u8 = "Hello\r\nWorld";
    const actual = try utils.repr(std.testing.allocator, input);
    defer std.testing.allocator.free(actual);

    try std.testing.expectEqualStrings(expected, actual);
}
