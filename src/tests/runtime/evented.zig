const std = @import("std");
const builtin = @import("builtin");
const Evented = @import("runtime_io").Evented;
const Io = std.Io;

comptime {
    if (builtin.os.tag != .windows) _ = @import("reactor.zig");
}

test "Windows reactor wake and one-shot readiness" {
    if (builtin.os.tag != .windows) return;
    var reactor = try Evented.Reactor.init(std.testing.allocator);
    defer reactor.deinit();
    reactor.notify();
    var events: [1]Evented.Reactor.Key = undefined;
    try std.testing.expectEqual(@as(usize, 0), try reactor.wait(&events, 0));
}

test "socket readiness registration errors reach the waiting fiber" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();
    const io = backend.io();
    const Check = struct {
        fn run(evented: *Evented) !void {
            const invalid: Io.net.Socket.Handle = if (builtin.os.tag == .windows)
                @ptrFromInt(std.math.maxInt(usize))
            else
                -1;
            try evented.parkSchedulerSocket(.{ .fd = invalid, .interest = .read }, .none);
        }
    };
    for (0..2) |_| {
        var future = try io.concurrent(Check.run, .{&backend});
        try std.testing.expectError(error.FileDescriptorInvalid, future.await(io));
    }
}

test "Windows evented read reports a reset while waiting" {
    if (builtin.os.tag != .windows) return;
    const WinSock = struct {
        const Linger = extern struct { enabled: u16, seconds: u16 };
        extern "ws2_32" fn setsockopt(usize, c_int, c_int, *const Linger, c_int) callconv(.winapi) c_int;
    };
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();
    const io = backend.io();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const peer = try listener.accept(io);
    var peer_open = true;
    defer if (peer_open) peer.close(io);
    const linger: WinSock.Linger = .{ .enabled = 1, .seconds = 0 };
    if (WinSock.setsockopt(@intFromPtr(peer.socket.handle), 0xffff, 0x0080, &linger, @sizeOf(WinSock.Linger)) != 0)
        return error.SocketOptionFailed;

    const Reader = struct {
        fn run(interface: Io, stream: Io.net.Stream) !void {
            var byte: [1]u8 = undefined;
            var buffers = [_][]u8{&byte};
            const result = try interface.operateTimeout(.{ .net_read = .{
                .socket_handle = stream.socket.handle,
                .data = &buffers,
            } }, .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } });
            _ = try result.net_read;
        }
    };
    var reader = try io.concurrent(Reader.run, .{ io, client });
    defer reader.cancel(io) catch {};
    try io.sleep(.fromMilliseconds(20), .awake);
    peer.close(io);
    peer_open = false;
    try std.testing.expectError(error.ConnectionResetByPeer, reader.await(io));
}

test "Windows reactor rearms a socket after completion and cancellation" {
    if (builtin.os.tag != .windows) return;
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();
    var reactor = try Evented.Reactor.init(std.testing.allocator);
    defer reactor.deinit();
    // The Windows reactor requires WinSock sockets, not Threaded's AFD handles.
    const io = backend.io();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const peer = try listener.accept(io);
    defer peer.close(io);
    defer reactor.forgetSocket(peer.socket.handle);

    const key: Evented.Reactor.Key = .{ .fd = peer.socket.handle, .interest = .read };
    var events: [1]Evented.Reactor.Key = undefined;
    var writer = client.writer(io, &.{});
    var reader = peer.reader(io, &.{});
    var byte: [1]u8 = undefined;

    try reactor.arm(key);
    try writer.interface.writeAll("a");
    try std.testing.expectEqual(@as(usize, 1), try reactor.wait(&events, std.time.ns_per_s));
    try std.testing.expectEqual(key, events[0]);
    try reactor.disarm(key);
    try reader.interface.readSliceAll(&byte);
    try std.testing.expectEqualStrings("a", &byte);

    try reactor.arm(key);
    try reactor.disarm(key);
    try reactor.arm(key);
    try writer.interface.writeAll("b");
    try std.testing.expectEqual(@as(usize, 1), try reactor.wait(&events, std.time.ns_per_s));
    try std.testing.expectEqual(key, events[0]);
    try reactor.disarm(key);
    try reader.interface.readSliceAll(&byte);
    try std.testing.expectEqualStrings("b", &byte);

    try reactor.arm(key);
    try reactor.disarm(key);
    try writer.interface.writeAll("c");
    try std.testing.expectEqual(@as(usize, 0), try reactor.wait(&events, 20 * std.time.ns_per_ms));
    try reactor.arm(key);
    try std.testing.expectEqual(@as(usize, 1), try reactor.wait(&events, std.time.ns_per_s));
    try reactor.disarm(key);
    try reader.interface.readSliceAll(&byte);
    try std.testing.expectEqualStrings("c", &byte);
}

test "evented futures and groups run on the reactor thread and cancel sleeps" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();
    const interface = backend.io();
    const Work = struct {
        /// Sleeps briefly and returns the thread ID on which its fiber ran.
        fn thread(io_arg: Io) Io.Cancelable!std.Thread.Id {
            try io_arg.sleep(.fromMilliseconds(1), .awake);
            return std.Thread.getCurrentId();
        }
        /// Remains parked until canceled, exercising future cancellation.
        fn block(io_arg: Io) Io.Cancelable!void {
            try io_arg.sleep(.fromSeconds(60), .awake);
        }
        /// Delays and then signals the supplied event.
        fn mark(io_arg: Io, event: *Io.Event) Io.Cancelable!void {
            try io_arg.sleep(.fromMilliseconds(1), .awake);
            event.set(io_arg);
        }
    };
    var thread = try interface.concurrent(Work.thread, .{interface});
    defer _ = thread.cancel(interface) catch {};
    var blocked = try interface.concurrent(Work.block, .{interface});
    defer blocked.cancel(interface) catch {};
    var event: Io.Event = .unset;
    var group: Io.Group = .init;
    defer group.cancel(interface);
    try group.concurrent(interface, Work.mark, .{ interface, &event });
    try event.waitTimeout(interface, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
    try group.await(interface);
    try std.testing.expectEqual(backend.owner, try thread.await(interface));
    try std.testing.expectError(error.Canceled, blocked.cancel(interface));
}

test "evented TCP accept, connect, streaming and batch timeout" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();
    const interface = backend.io();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(interface, .{ .reuse_address = true });
    defer listener.deinit(interface);
    var accepted = try interface.concurrent(Io.net.Server.accept, .{ &listener, interface });
    defer if (accepted.cancel(interface)) |stream| stream.close(interface) else |err| {
        if (err != error.Canceled) @panic(@errorName(err));
    };
    const client = try listener.socket.address.connect(interface, .{ .mode = .stream });
    defer client.close(interface);
    const peer = try accepted.await(interface);
    const sent = try interface.operate(.{ .net_write = .{ .socket_handle = client.socket.handle, .data = &.{"hello"} } });
    try std.testing.expectEqual(@as(usize, 5), try sent.net_write);
    var bytes: [8]u8 = undefined;
    var buffers = [_][]u8{&bytes};
    try std.testing.expectEqual(@as(usize, 5), try peer.read(interface, &buffers));
    try std.testing.expectEqualStrings("hello", bytes[0..5]);
    const ForeignWriter = struct {
        /// Writes from a foreign thread through the evented interface.
        fn run(io_arg: Io, stream: Io.net.Stream) void {
            var writer = stream.writer(io_arg, &.{});
            writer.interface.writeAll("thread") catch |err| @panic(@errorName(err));
        }
    };
    const foreign_thread = try std.Thread.spawn(.{}, ForeignWriter.run, .{ interface, client });
    defer foreign_thread.join();
    try std.testing.expectEqual(@as(usize, 6), try peer.read(interface, &buffers));
    try std.testing.expectEqualStrings("thread", bytes[0..6]);
    try std.testing.expectError(error.Timeout, interface.operateTimeout(.{ .net_read = .{ .socket_handle = peer.socket.handle, .data = &buffers } }, .{ .duration = .{ .raw = .fromMilliseconds(2), .clock = .awake } }));
    var writer = client.writer(interface, &.{});
    try writer.interface.writeAll("r");
    const retry = try interface.operateTimeout(.{ .net_read = .{
        .socket_handle = peer.socket.handle,
        .data = &buffers,
    } }, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
    try std.testing.expectEqualStrings("r", bytes[0..(try retry.net_read).data_len]);
    const Writer = struct {
        /// Repeatedly fills the socket until cancellation interrupts the write.
        fn run(io_arg: Io, fd: Io.net.Socket.Handle) !void {
            const payload: [65536]u8 = @splat(0);
            while (true) _ = try (try io_arg.operate(.{ .net_write = .{ .socket_handle = fd, .data = &.{&payload} } })).net_write;
        }
    };
    var writing = try interface.concurrent(Writer.run, .{ interface, client.socket.handle });
    try interface.sleep(.fromMilliseconds(2), .awake);
    try std.testing.expectError(error.Canceled, writing.cancel(interface));
    const ReadyWriter = struct {
        /// Repeats zero-byte writes to exercise cancellation while always ready.
        fn run(io_arg: Io, fd: Io.net.Socket.Handle) !void {
            while (true) _ = try (try io_arg.operate(.{ .net_write = .{ .socket_handle = fd, .data = &.{""} } })).net_write;
        }
    };
    var ready_writer = try interface.concurrent(ReadyWriter.run, .{ interface, client.socket.handle });
    try interface.sleep(.fromMilliseconds(2), .awake);
    try std.testing.expectError(error.Canceled, ready_writer.cancel(interface));
    var pending = try interface.concurrent(Io.net.Server.accept, .{ &listener, interface });
    try interface.sleep(.fromMilliseconds(1), .awake);
    try std.testing.expectError(error.Canceled, pending.cancel(interface));
}

test "evented futex wakeups interoperate with an external queue thread" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();
    const interface = backend.io();
    var semaphore: Io.Semaphore = .{};
    const Producer = struct {
        /// Posts all semaphore tokens from a non-owner thread.
        fn run(io_arg: Io, sem: *Io.Semaphore) void {
            for (0..2000) |_| sem.post(io_arg);
        }
    };
    const thread = try std.Thread.spawn(.{}, Producer.run, .{ interface, &semaphore });
    defer thread.join();
    for (0..2000) |_| try semaphore.waitTimeout(interface, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
}

test "evented synchronization wakes fibers on another reactor thread" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();
    const interface = backend.io();
    const Shared = struct {
        /// Signals that the peer backend is ready to exchange semaphore tokens.
        ready: Io.Event = .unset,
        /// Requests work from the peer thread.
        request: Io.Semaphore = .{},
        /// Acknowledges one completed peer update.
        response: Io.Semaphore = .{},
        /// Protects the shared update count.
        mutex: Io.Mutex = .init,
        /// Number of updates performed by both threads.
        count: usize = 0,
        /// Captures a failure from the worker thread for the test thread.
        failure: ?anyerror = null,

        /// Runs peer work and records any error for the owning test.
        fn run(self: *@This()) void {
            self.work() catch |err| {
                self.failure = err;
            };
        }

        /// Creates a peer backend and participates in the synchronized exchange.
        fn work(self: *@This()) !void {
            var peer: Evented = undefined;
            try peer.init(std.testing.allocator);
            defer peer.deinit();
            const io_arg = peer.io();
            self.ready.set(io_arg);
            for (0..2000) |_| {
                try self.request.waitTimeout(io_arg, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
                self.mutex.lockUncancelable(io_arg);
                self.count += 1;
                self.mutex.unlock(io_arg);
                self.response.post(io_arg);
            }
        }
    };
    var shared: Shared = .{};
    {
        const thread = try std.Thread.spawn(.{}, Shared.run, .{&shared});
        defer thread.join();
        try shared.ready.waitTimeout(interface, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
        for (0..2000) |_| {
            shared.mutex.lockUncancelable(interface);
            shared.count += 1;
            shared.mutex.unlock(interface);
            shared.request.post(interface);
            try shared.response.waitTimeout(interface, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
        }
    }
    if (shared.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 4000), shared.count);
}

test "evented completed group members return stacks before the group is canceled" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();
    const interface = backend.io();
    var group: Io.Group = .init;
    defer group.cancel(interface);
    var count: usize = 0;
    var completed: Io.Event = .unset;
    const Work = struct {
        /// Parks until group cancellation reaches this task.
        fn block(io_arg: Io) Io.Cancelable!void {
            try io_arg.sleep(.fromSeconds(60), .awake);
        }
        /// Increments completion count and signals when all short tasks finish.
        fn finish(io_arg: Io, n: *usize, event: *Io.Event) void {
            n.* += 1;
            if (n.* == 32) event.set(io_arg);
        }
    };
    try group.concurrent(interface, Work.block, .{interface});
    for (0..32) |_| try group.concurrent(interface, Work.finish, .{ interface, &count, &completed });
    try completed.waitTimeout(interface, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
    try std.testing.expect(backend.scheduler.fibers != null);
    try std.testing.expect(backend.scheduler.fibers.?.next == null);
    try std.testing.expectEqual(@as(usize, 2), backend.scheduler.stack_pool.cached_count);
    group.cancel(interface);
    try std.testing.expect(backend.scheduler.fibers == null);
}

test "evented reuses a completed future's stack before it is awaited" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();
    const interface = backend.io();
    var completed: Io.Event = .unset;
    const Work = struct {
        fn run(io_arg: Io, event: *Io.Event) usize {
            event.set(io_arg);
            return 42;
        }
    };
    var first = try interface.concurrent(Work.run, .{ interface, &completed });
    defer _ = first.cancel(interface);
    const original_stack = backend.scheduler.fibers.?.stack.?.ptr;
    try completed.waitTimeout(interface, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
    try std.testing.expect(backend.scheduler.fibers.?.stack == null);
    try std.testing.expectEqual(@as(usize, 1), backend.scheduler.stack_pool.cached_count);

    var second = try interface.concurrent(Work.run, .{ interface, &completed });
    defer _ = second.cancel(interface);
    try std.testing.expectEqual(original_stack, backend.scheduler.fibers.?.stack.?.ptr);
    try std.testing.expectEqual(@as(usize, 0), backend.scheduler.stack_pool.cached_count);
    try std.testing.expectEqual(@as(usize, 42), second.await(interface));
    try std.testing.expectEqual(@as(usize, 42), first.await(interface));
}

test "evented stack pool honors capacity changes and can be disabled" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();
    const interface = backend.io();
    const Work = struct {
        fn run() void {}
    };

    backend.setStackPoolCapacity(5);
    var group: Io.Group = .init;
    defer group.cancel(interface);
    for (0..5) |_| try group.concurrent(interface, Work.run, .{});
    try group.await(interface);
    try std.testing.expectEqual(@as(usize, 5), backend.scheduler.stack_pool.cached_count);

    backend.setStackPoolCapacity(1);
    try std.testing.expectEqual(@as(usize, 1), backend.scheduler.stack_pool.cached_count);
    backend.setStackPoolCapacity(0);
    try std.testing.expectEqual(@as(usize, 0), backend.scheduler.stack_pool.cached_count);
    var future = try interface.concurrent(Work.run, .{});
    future.await(interface);
    try std.testing.expectEqual(@as(usize, 0), backend.scheduler.stack_pool.cached_count);
}

test "evented stack pool uses configurable guarded stack sizes" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();
    const interface = backend.io();

    const stack_size = 2 * std.heap.pageSize();
    try backend.setStackPoolSize(stack_size);
    var future = try interface.concurrent(struct {
        fn run() void {}
    }.run, .{});
    try std.testing.expectEqual(stack_size, backend.scheduler.fibers.?.stack.?.len);
    future.await(interface);
    try std.testing.expectEqual(@as(usize, 1), backend.scheduler.stack_pool.cached_count);

    try backend.setStackPoolSize(4 * 1024 * 1024);
    try std.testing.expectEqual(@as(usize, 0), backend.scheduler.stack_pool.cached_count);
    try std.testing.expectError(error.InvalidFiberStackSize, backend.setStackPoolSize(std.heap.pageSize() + 1));
}

test "worker applies its configured fiber stack pool capacity" {
    const Worker = @import("runtime_io").Worker;
    const State = struct {
        worker: *Worker,
        capacity: usize = undefined,
        cached: usize = undefined,
        failure: ?anyerror = null,

        fn run(io_arg: Io, state: *@This()) void {
            state.work(io_arg) catch |err| {
                state.failure = err;
            };
        }

        fn work(state: *@This(), io_arg: Io) !void {
            const Work = struct {
                fn run() void {}
            };
            var group: Io.Group = .init;
            defer group.cancel(io_arg);
            for (0..3) |_| try group.concurrent(io_arg, Work.run, .{});
            try group.await(io_arg);
            state.capacity = state.worker.backend.scheduler.stack_pool.capacity;
            state.cached = state.worker.backend.scheduler.stack_pool.cached_count;
        }
    };
    for ([_]struct { capacity: usize, cached: usize }{
        .{ .capacity = 0, .cached = 0 },
        .{ .capacity = 5, .cached = 3 },
    }) |case| {
        var worker: Worker = .{};
        var state: State = .{ .worker = &worker };
        try worker.start(std.testing.io, std.testing.allocator, case.capacity, 4 * 1024 * 1024, State.run, .{&state});
        worker.join();
        if (state.failure) |err| return err;
        try std.testing.expectEqual(case.capacity, state.capacity);
        try std.testing.expectEqual(case.cached, state.cached);
    }
}

test "evented reuses stacks while a foreign thread schedules futures" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();
    const interface = backend.io();
    const Work = struct {
        fn value() usize {
            return 42;
        }
        fn run(io_arg: Io) !void {
            for (0..128) |_| {
                var future = try io_arg.concurrent(value, .{});
                try std.testing.expectEqual(@as(usize, 42), future.await(io_arg));
            }
        }
    };
    const Foreign = struct {
        io: Io,
        done: Io.Event = .unset,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            Work.run(self.io) catch |err| {
                self.failure = err;
            };
            self.done.set(self.io);
        }
    };
    var foreign: Foreign = .{ .io = interface };
    const thread = try std.Thread.spawn(.{}, Foreign.run, .{&foreign});
    defer thread.join();
    const owner_result = Work.run(interface);
    try foreign.done.waitTimeout(interface, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    if (foreign.failure) |err| return err;
    try owner_result;
}

test "evented cancellation protection, cleanup and recancel" {
    var backend: Evented = undefined;
    try backend.init(std.testing.allocator);
    defer backend.deinit();
    const interface = backend.io();
    var entered: Io.Event = .unset;
    var cleaned = false;
    const Work = struct {
        /// Tests shielding, cleanup, and redelivery of cancellation.
        fn run(io_arg: Io, event: *Io.Event, cleanup: *bool) !void {
            defer cleanup.* = true;
            const previous = io_arg.swapCancelProtection(.blocked);
            defer _ = io_arg.swapCancelProtection(previous);
            event.set(io_arg);
            try io_arg.sleep(.fromMilliseconds(2), .awake);
            _ = io_arg.swapCancelProtection(previous);
            try std.testing.expectError(error.Canceled, io_arg.checkCancel());
            try io_arg.checkCancel();
            io_arg.recancel();
            try std.testing.expectError(error.Canceled, io_arg.checkCancel());
        }
    };
    var future = try interface.concurrent(Work.run, .{ interface, &entered, &cleaned });
    defer future.cancel(interface) catch |err| @panic(@errorName(err));
    try entered.waitTimeout(interface, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
    try future.cancel(interface);
    try std.testing.expect(cleaned);
}
