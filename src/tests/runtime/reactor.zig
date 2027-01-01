const std = @import("std");
const Reactor = @import("runtime_io").Evented.Reactor;
const Key = Reactor.Key;
const init = Reactor.init;

/// Creates a pipe for reactor tests, returning native errors as Zig errors.
fn testPipe() ![2]std.posix.fd_t {
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;

    return fds;
}

test "one-shot duplicate arm, rearm, disarm, and EOF" {
    var reactor = try init(std.testing.allocator);
    defer reactor.deinit();

    const fds = try testPipe();
    defer _ = std.c.close(fds[0]);

    var writer_open = true;
    defer if (writer_open) {
        _ = std.c.close(fds[1]);
    };

    const key: Key = .{ .fd = fds[0], .interest = .read };
    var events: [4]Key = undefined;
    try reactor.arm(key);
    try reactor.arm(key);
    try std.testing.expectEqual(@as(usize, 0), try reactor.wait(&events, 0));
    try std.testing.expectEqual(@as(isize, 1), std.c.write(fds[1], "x", 1));
    try std.testing.expectEqual(@as(usize, 1), try reactor.wait(&events, std.time.ns_per_s));
    try std.testing.expectEqual(key, events[0]);
    try std.testing.expectEqual(@as(usize, 0), try reactor.wait(&events, 0));
    try reactor.arm(key);
    try reactor.disarm(key);
    try std.testing.expectEqual(@as(usize, 0), try reactor.wait(&events, 0));
    try reactor.arm(key);
    try std.testing.expectEqual(@as(usize, 1), try reactor.wait(&events, std.time.ns_per_s));

    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 1), std.c.read(fds[0], &byte, 1));
    _ = std.c.close(fds[1]);
    writer_open = false;
    try reactor.arm(key);
    try std.testing.expectEqual(@as(usize, 1), try reactor.wait(&events, std.time.ns_per_s));
    try std.testing.expectEqual(@as(isize, 0), std.c.read(fds[0], &byte, 1));
}

test "bounded wait and output capacity preserve watches" {
    var reactor = try init(std.testing.allocator);
    defer reactor.deinit();

    const fds = try testPipe();
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    const read: Key = .{ .fd = fds[0], .interest = .read };
    const write: Key = .{ .fd = fds[1], .interest = .write };
    var events: [1]Key = undefined;
    try reactor.arm(read);

    const start = std.Io.Clock.awake.now(std.testing.io);
    try std.testing.expectEqual(@as(usize, 0), try reactor.wait(&events, 5 * std.time.ns_per_ms));

    const elapsed = start.durationTo(std.Io.Clock.awake.now(std.testing.io)).nanoseconds;
    try std.testing.expect(elapsed >= 5 * std.time.ns_per_ms);
    try std.testing.expect(elapsed < std.time.ns_per_s);
    try reactor.arm(write);
    try std.testing.expectEqual(@as(isize, 1), std.c.write(fds[1], "x", 1));
    try std.testing.expectEqual(@as(usize, 1), try reactor.wait(&events, std.time.ns_per_s));

    const first = events[0];
    try std.testing.expectEqual(@as(usize, 1), try reactor.wait(&events, std.time.ns_per_s));
    try std.testing.expect(first.interest != events[0].interest);
    try std.testing.expectEqual(@as(usize, 0), try reactor.wait(&events, 0));
}

test "rapid cancellation generations never deliver an old watch" {
    var reactor = try init(std.testing.allocator);
    defer reactor.deinit();

    const fds = try testPipe();
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    const key: Key = .{ .fd = fds[0], .interest = .read };
    for (0..600) |_| {
        try reactor.arm(key);
        try reactor.disarm(key);
    }

    try reactor.arm(key);
    try std.testing.expectEqual(@as(isize, 1), std.c.write(fds[1], "x", 1));

    var events: [1]Key = undefined;
    try std.testing.expectEqual(@as(usize, 1), try reactor.wait(&events, std.time.ns_per_s));
    try std.testing.expectEqual(key, events[0]);
    try std.testing.expectEqual(@as(usize, 0), try reactor.wait(&events, 0));
}

test "a registration can be canceled before wait submits it" {
    var reactor = try init(std.testing.allocator);
    defer reactor.deinit();

    const fds = try testPipe();
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    const key: Key = .{ .fd = fds[0], .interest = .read };
    var events: [1]Key = undefined;

    try reactor.arm(key);
    try std.testing.expectEqual(@as(isize, 1), std.c.write(fds[1], "x", 1));
    try std.testing.expectEqual(@as(usize, 1), try reactor.wait(&events, std.time.ns_per_s));

    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 1), std.c.read(fds[0], &byte, 1));

    try reactor.arm(key);
    try reactor.disarm(key);
    try std.testing.expectEqual(@as(usize, 0), try reactor.wait(&events, 0));

    try reactor.arm(key);
    try std.testing.expectEqual(@as(isize, 1), std.c.write(fds[1], "y", 1));
    try std.testing.expectEqual(@as(usize, 1), try reactor.wait(&events, std.time.ns_per_s));
    try std.testing.expectEqual(key, events[0]);
}

test "a registration canceled before submission may have a closed descriptor" {
    var reactor = try init(std.testing.allocator);
    defer reactor.deinit();

    const closed = try testPipe();
    defer _ = std.c.close(closed[1]);

    const open = try testPipe();
    defer _ = std.c.close(open[0]);
    defer _ = std.c.close(open[1]);

    const canceled: Key = .{ .fd = closed[0], .interest = .read };
    try reactor.arm(canceled);
    try reactor.disarm(canceled);
    _ = std.c.close(closed[0]);

    var events: [2]Key = undefined;
    try std.testing.expectEqual(@as(usize, 0), try reactor.wait(&events, 0));
    try std.testing.expectEqual(@as(usize, 0), try reactor.wait(&events, std.time.ns_per_ms));

    // Other registrations still work.
    const key: Key = .{ .fd = open[0], .interest = .read };
    try reactor.arm(key);
    try std.testing.expectEqual(@as(isize, 1), std.c.write(open[1], "x", 1));
    try std.testing.expectEqual(@as(usize, 1), try reactor.wait(&events, std.time.ns_per_s));
    try std.testing.expectEqual(key, events[0]);
}

test "a closed descriptor is reported as ready and does not fail the wait" {
    var reactor = try init(std.testing.allocator);
    defer reactor.deinit();

    const closed = try testPipe();
    defer _ = std.c.close(closed[1]);

    const open = try testPipe();
    defer _ = std.c.close(open[0]);
    defer _ = std.c.close(open[1]);

    const refused: Key = .{ .fd = closed[0], .interest = .read };
    try reactor.arm(refused);
    _ = std.c.close(closed[0]);

    // The operation that waits for the key reports the error of its descriptor.
    var events: [2]Key = undefined;
    try std.testing.expectEqual(@as(usize, 1), try reactor.wait(&events, std.time.ns_per_s));
    try std.testing.expectEqual(refused, events[0]);
    try std.testing.expectEqual(@as(usize, 0), try reactor.wait(&events, 0));

    const key: Key = .{ .fd = open[0], .interest = .read };
    try reactor.arm(key);
    try std.testing.expectEqual(@as(isize, 1), std.c.write(open[1], "x", 1));
    try std.testing.expectEqual(@as(usize, 1), try reactor.wait(&events, std.time.ns_per_s));
    try std.testing.expectEqual(key, events[0]);
}

test "a busy wait reports events while it polls and after it, and honors its timeout" {
    var reactor = try init(std.testing.allocator);
    defer reactor.deinit();

    const fds = try testPipe();
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    const key: Key = .{ .fd = fds[0], .interest = .read };
    var events: [1]Key = undefined;

    const Writer = struct {
        fn run(fd: std.posix.fd_t) void {
            std.testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
            _ = std.c.write(fd, "x", 1);
        }
    };

    // The event arrives while the first wait still polls, and after the second one sleeps.
    for ([_]u64{ 60 * std.time.ns_per_s, std.time.ns_per_ms }) |busy_ns| {
        try reactor.arm(key);

        const writer = try std.Thread.spawn(.{}, Writer.run, .{fds[1]});
        const count = reactor.waitBusy(&events, null, busy_ns);
        writer.join();
        try std.testing.expectEqual(@as(usize, 1), try count);
        try std.testing.expectEqual(key, events[0]);

        var byte: [1]u8 = undefined;
        try std.testing.expectEqual(@as(isize, 1), std.c.read(fds[0], &byte, 1));
    }

    try reactor.arm(key);

    const timeout = 5 * std.time.ns_per_ms;
    for ([_]u64{ 0, std.time.ns_per_ms, 60 * std.time.ns_per_s }) |busy_ns| {
        const start = std.Io.Clock.awake.now(std.testing.io);
        try std.testing.expectEqual(@as(usize, 0), try reactor.waitBusy(&events, timeout, busy_ns));

        const elapsed = start.durationTo(std.Io.Clock.awake.now(std.testing.io)).nanoseconds;
        try std.testing.expect(elapsed >= timeout);
        try std.testing.expect(elapsed < 10 * std.time.ns_per_s);
    }
}
