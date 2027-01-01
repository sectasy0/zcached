const std = @import("std");
const runtime_io = @import("runtime_io");
const sync = @import("sync");

test "a reader/writer lock excludes writers, admits readers, and loses no wakeup" {
    const Shared = struct {
        lock: sync.RwLock = .{},
        a: u64 = 0,
        b: u64 = 0,
        torn: std.atomic.Value(u32) = .init(0),

        fn run(self: *@This(), seed: u64) void {
            var random = std.Random.DefaultPrng.init(seed);
            for (0..30_000) |_| {
                const roll = random.random().int(u32);
                if (roll % 4 == 0) {
                    self.lock.lock();
                    defer self.lock.unlock();

                    self.a += 1;

                    if (roll % 1024 == 0) {
                        std.Thread.yield() catch {};
                    }

                    self.b += 1;
                } else {
                    self.lock.lockShared();
                    defer self.lock.unlockShared();

                    if (self.a != self.b) {
                        _ = self.torn.fetchAdd(1, .monotonic);
                    }

                    if (roll % 1024 == 1) {
                        std.Thread.yield() catch {};
                    }
                }
            }
        }
    };

    var shared: Shared = .{};
    var threads: [12]std.Thread = undefined;
    for (&threads, 0..) |*thread, index| {
        thread.* = try .spawn(.{}, Shared.run, .{ &shared, index });
    }

    for (threads) |thread| {
        thread.join();
    }

    try std.testing.expectEqual(0, shared.torn.load(.monotonic));
    try std.testing.expectEqual(shared.a, shared.b);

    // Nobody holds the lock or announces that they want it.
    try std.testing.expect(shared.lock.tryLockShared());
    shared.lock.unlockShared();
}

test "a sleeping writer does not keep readers out" {
    const Writer = struct {
        lock: sync.RwLock = .{},
        written: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            self.lock.lock();
            defer self.lock.unlock();

            self.written.store(true, .release);
        }
    };

    var writer: Writer = .{};
    writer.lock.lockShared();

    const thread = try std.Thread.spawn(.{}, Writer.run, .{&writer});

    // By then the writer has given up retrying.
    runtime_io.sleepNanoseconds(50 * std.time.ns_per_ms);

    const admitted = writer.lock.tryLockShared();
    try std.testing.expect(!writer.written.load(.acquire));

    if (admitted) {
        writer.lock.unlockShared();
    }

    writer.lock.unlockShared();
    thread.join();
    try std.testing.expect(admitted);
    try std.testing.expect(writer.written.load(.acquire));
}

test "a writer gets its turn among readers that never pause" {
    const Shared = struct {
        lock: sync.RwLock = .{},
        stop: std.atomic.Value(bool) = .init(false),

        fn read(self: *@This()) void {
            while (!self.stop.load(.monotonic)) {
                self.lock.lockShared();
                self.lock.unlockShared();
            }
        }
    };

    var shared: Shared = .{};
    var readers: [4]std.Thread = undefined;
    for (&readers) |*thread| {
        thread.* = try .spawn(.{}, Shared.read, .{&shared});
    }

    for (0..2_000) |_| {
        shared.lock.lock();
        shared.lock.unlock();
    }

    shared.stop.store(true, .monotonic);

    for (readers) |thread| {
        thread.join();
    }
}
