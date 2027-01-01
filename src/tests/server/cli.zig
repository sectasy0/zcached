const std = @import("std");
const cli = @import("../../server/cli.zig");

fn testArgs(allocator: std.mem.Allocator, values: []const []const u8) ![][:0]u8 {
    const args = try allocator.alloc([:0]u8, values.len);
    var initialized: usize = 0;
    errdefer {
        for (args[0..initialized]) |arg| {
            allocator.free(arg);
        }

        allocator.free(args);
    }

    for (values, 0..) |value, index| {
        args[index] = try allocator.dupeSentinel(u8, value, 0);
        initialized += 1;
    }

    return args;
}

fn freeTestArgs(allocator: std.mem.Allocator, args: []const [:0]u8) void {
    for (args) |arg| {
        allocator.free(arg);
    }

    allocator.free(args);
}

test "CLI parses long option values and boolean short options" {
    const allocator = std.testing.allocator;
    const argv = try testArgs(allocator, &.{
        "zcached",
        "--config-path",
        "./test-config.zon",
        "-s",
        "-d",
    });
    defer freeTestArgs(allocator, argv);

    var rejected: []const u8 = "";
    const args = try cli.Parser.parseArgs(argv, &rejected);
    try std.testing.expectEqualStrings("./test-config.zon", args.@"config-path".?);
    try std.testing.expect(args.sout);
    try std.testing.expect(args.daemon);
}

test "CLI parses shorthand option values and long boolean options" {
    const allocator = std.testing.allocator;
    const argv = try testArgs(allocator, &.{
        "zcached",
        "-c",
        "./short-config.zon",
        "--version",
    });
    defer freeTestArgs(allocator, argv);

    var rejected: []const u8 = "";
    const args = try cli.Parser.parseArgs(argv, &rejected);
    try std.testing.expectEqualStrings("./short-config.zon", args.@"config-path".?);
    try std.testing.expect(args.version);
}

test "CLI accepts --config as an alias and both PID spellings" {
    var rejected: []const u8 = "";
    const args = try cli.Parser.parseArgs(
        &.{ "zcached", "--config", "a.zon", "-pid", "a.pid" },
        &rejected,
    );

    try std.testing.expectEqualStrings("a.zon", args.@"config-path".?);
    try std.testing.expectEqualStrings("a.pid", args.pid.?);

    const long = try cli.Parser.parseArgs(&.{ "zcached", "--pid", "b.pid" }, &rejected);
    try std.testing.expectEqualStrings("b.pid", long.pid.?);
}

test "CLI rejects unknown options, stray arguments, and missing values" {
    for ([_]struct { argv: []const [:0]const u8, failure: anyerror, rejected: []const u8 }{
        .{
            .argv = &.{ "zcached", "--sout", "--bogus" },
            .failure = error.UnknownOption,
            .rejected = "--bogus",
        },
        .{
            .argv = &.{ "zcached", "--c", "a.zon" },
            .failure = error.UnknownOption,
            .rejected = "--c",
        },
        .{ .argv = &.{ "zcached", "stray" }, .failure = error.UnknownOption, .rejected = "stray" },
        .{
            .argv = &.{ "zcached", "--config-path" },
            .failure = error.MissingValue,
            .rejected = "--config-path",
        },
        .{ .argv = &.{ "zcached", "-l", "" }, .failure = error.MissingValue, .rejected = "-l" },
        .{
            .argv = &.{ "zcached", "-c", "--daemon" },
            .failure = error.MissingValue,
            .rejected = "-c",
        },
    }) |case| {
        var rejected: []const u8 = "";
        try std.testing.expectError(case.failure, cli.Parser.parseArgs(case.argv, &rejected));
        try std.testing.expectEqualStrings(case.rejected, rejected);
    }
}
