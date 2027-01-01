const std = @import("std");
const builtin = @import("builtin");
const fs = @import("fs");
const runtime_io = @import("runtime_io");

const Creation = struct {
    dir: fs.Dir,
    path: []const u8,
    done: std.Io.Event = .unset,
    shared: anyerror!void = {},
    private: anyerror!void = {},

    fn run(self: *Creation) void {
        self.shared = self.dir.makePath(self.path);
        self.private = self.dir.makePrivatePath(self.path);
        self.done.set(runtime_io.get());
    }
};

test "creating a path in a deleted directory fails instead of looping" {
    // Windows does not delete a directory that is still open.
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const parent: fs.Dir = .{ .inner = tmp.dir };
    try parent.makeDir("gone");

    const dir = try parent.openDir("gone", .{});
    defer dir.close();

    try parent.deleteDir("gone");

    for ([_][]const u8{ "persist", "./persist", "./persist/", "././persist/nested" }) |path| {
        var creation: Creation = .{ .dir = dir, .path = path };
        const thread = try std.Thread.spawn(.{}, Creation.run, .{&creation});

        creation.done.waitTimeout(runtime_io.get(), .{
            .duration = .{ .raw = .fromSeconds(10), .clock = .awake },
        }) catch {
            // The thread cannot be stopped and still uses this stack frame.
            std.debug.panic("creating {s} in a deleted directory did not return", .{path});
        };

        thread.join();
        try std.testing.expectError(error.FileNotFound, creation.shared);
        try std.testing.expectError(error.FileNotFound, creation.private);
    }
}

test "creating a path accepts existing directories and rejects files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir: fs.Dir = .{ .inner = tmp.dir };

    for (0..2) |_| {
        try dir.makePath("./a/b/c");
    }

    try dir.makePrivatePath("a/b/private/nested");
    try std.testing.expectEqual(.directory, (try dir.statFile("a/b/c")).kind);

    const private = try dir.statFile("a/b/private");
    try std.testing.expectEqual(.directory, private.kind);

    if (builtin.os.tag != .windows) {
        try std.testing.expectEqual(0o700, @as(u32, private.permissions.toMode()) & 0o777);
    }

    (try dir.createFile("file", .{})).close();
    try std.testing.expectError(error.NotDir, dir.makePath("file"));
    try std.testing.expectError(error.BadPathName, dir.makePath(""));
}
