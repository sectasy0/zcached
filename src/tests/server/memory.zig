const std = @import("std");
const runtime_io = @import("runtime_io");

const fixtures = @import("../fixtures.zig");
const ContextFixture = fixtures.ContextFixture;
const storedValue = fixtures.storedValue;
const Fabric = @import("../../server/storage/fabric.zig");

const types = @import("../../protocol/types.zig");
const helper = @import("../helper.zig");
const sync = @import("sync");
const PoolAllocator = @import("../../server/storage/pool_allocator.zig").PoolAllocator;

fn keyForShard(fabric: *Fabric, index: usize, buffer: []u8) ![]const u8 {
    var candidate: usize = 0;
    while (true) : (candidate += 1) {
        const key = try std.fmt.bufPrint(buffer, "shard-key-{d}", .{candidate});
        if (fabric.shardIndex(fabric.keyOf(key)) == index) return key;
    }
}

test "fabric routes to independently owned heaps and aggregates all shards" {
    var fabric = try Fabric.init(
        std.testing.allocator,
        .{ .shard_count = 3, .default_capacity = 8 },
    );
    defer fabric.deinit();

    for (fabric.shards, 0..) |*shard, index| {
        var buffer: [64]u8 = undefined;
        const key = try keyForShard(&fabric, index, &buffer);
        try fabric.put(key, .{ .str = "value" });
        try std.testing.expectEqual(@as(u32, 1), shard.map.count());
        try std.testing.expectEqual(@as(usize, 5), try fabric.valueSize(key));
        try std.testing.expectEqual(@as(*anyopaque, @ptrCast(shard)), shard.map.allocator.ptr);

        if (index > 0) {
            try std.testing.expect(shard.map.allocator.ptr != fabric.shards[0].map.allocator.ptr);
        }
    }

    try std.testing.expectEqual(@as(usize, 3), fabric.size());

    var keys = try fabric.keysCopy(std.testing.allocator);
    defer {
        for (keys.items) |*key| {
            types.ztype_free(key, std.testing.allocator);
        }

        keys.deinit();
    }

    {
        var iter = fabric.iterator();
        defer iter.deinit();

        try std.testing.expectEqual(@as(usize, 3), iter.count());
        _ = iter.next();
    }

    const used = fabric.memoryUsed();
    fabric.flush();
    try std.testing.expectEqual(@as(usize, 0), fabric.size());
    try std.testing.expect(fabric.memoryUsed() < used);

    for (keys.items) |key| {
        try std.testing.expectError(error.NotFound, storedValue(&fabric, key.str));
    }
}

test "shard allocator pool reuses buddy blocks and falls back to debug heap" {
    var fabric = try Fabric.init(std.testing.allocator, .{
        .shard_count = 1,
        .default_capacity = 0,
        .allocator_pool_size = 64 * 1024,
    });
    defer fabric.deinit();

    const shard = &fabric.shards[0];
    const allocator = shard.pool.allocator();
    const first = try allocator.alloc(u8, 100);
    try std.testing.expect(shard.pool.contains(first.ptr));
    allocator.free(first);

    const reused = try allocator.alloc(u8, 100);
    try std.testing.expectEqual(first.ptr, reused.ptr);
    allocator.free(reused);

    const overflow = try allocator.alloc(u8, 256 * 1024);
    try std.testing.expect(!shard.pool.contains(overflow.ptr));
    allocator.free(overflow);
    try std.testing.expectEqual(@as(usize, 0), shard.pool.allocated_blocks);
}

test "shard allocator pool grows by configured chunks" {
    var fabric = try Fabric.init(std.testing.allocator, .{
        .shard_count = 1,
        .default_capacity = 0,
        .allocator_pool_size = 128,
        .pool_growth_chunk = 128,
    });
    defer fabric.deinit();

    const shard = &fabric.shards[0];
    const allocator = shard.pool.allocator();
    const first = try allocator.alloc(u8, 128);
    const second = try allocator.alloc(u8, 128);
    try std.testing.expect(shard.pool.contains(first.ptr));
    try std.testing.expect(shard.pool.contains(second.ptr));
    allocator.free(first);
    allocator.free(second);
    try std.testing.expectEqual(@as(usize, 256), shard.pool.total_capacity);

    const cooldown = @as(i96, @intCast(shard.pool.shrink_interval_ns));
    shard.pool.maybeShrink(shard.pool.last_growth_ns + cooldown - 1);
    try std.testing.expectEqual(@as(usize, 256), shard.pool.total_capacity);
    shard.pool.maybeShrink(shard.pool.last_growth_ns + cooldown);
    try std.testing.expectEqual(@as(usize, 128), shard.pool.total_capacity);
}

test "pool aligns large chunks when backing allocator limits alignment" {
    const LimitedAlignmentAllocator = struct {
        backing: std.mem.Allocator,

        const vtable: std.mem.Allocator.VTable = .{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        };

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (alignment.toByteUnits() > 64 * 1024) return null;

            return self.backing.rawAlloc(len, alignment, ra);
        }

        fn resize(
            ctx: *anyopaque,
            memory: []u8,
            alignment: std.mem.Alignment,
            len: usize,
            ra: usize,
        ) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawResize(memory, alignment, len, ra);
        }

        fn remap(
            ctx: *anyopaque,
            memory: []u8,
            alignment: std.mem.Alignment,
            len: usize,
            ra: usize,
        ) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawRemap(memory, alignment, len, ra);
        }

        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(memory, alignment, ra);
        }
    };

    var limited: LimitedAlignmentAllocator = .{ .backing = std.testing.allocator };
    var pool = try PoolAllocator.init(
        .{ .ptr = &limited, .vtable = &LimitedAlignmentAllocator.vtable },
        64,
        512 * 1024,
        false,
        0,
        0,
        0,
    );
    defer pool.deinit();

    pool.max_chunk_alignment = 64 * 1024;

    const allocator = pool.allocator();

    const first = try allocator.alignedAlloc(u8, .fromByteUnits(128 * 1024), 128 * 1024);
    const second = try allocator.alignedAlloc(u8, .fromByteUnits(256 * 1024), 256 * 1024);
    try std.testing.expect(pool.contains(first.ptr));
    try std.testing.expect(pool.contains(second.ptr));
    try std.testing.expect(std.mem.isAligned(@intFromPtr(first.ptr), 128 * 1024));
    try std.testing.expect(std.mem.isAligned(@intFromPtr(second.ptr), 256 * 1024));
    allocator.free(first);
    allocator.free(second);

    const merged = try allocator.alloc(u8, 512 * 1024);
    try std.testing.expect(pool.contains(merged.ptr));
    allocator.free(merged);
    pool.shrink_threshold = 1;
    pool.shrink_factor = 1;
    pool.maybeShrink(pool.last_growth_ns);
    try std.testing.expectEqual(@as(usize, 64), pool.total_capacity);

    const bytes = try std.testing.allocator.alloc(u8, 3 * 1024 * 1024);
    defer std.testing.allocator.free(bytes);

    const base = std.mem.alignForward(usize, @intFromPtr(bytes.ptr), 512 * 1024) + 64 * 1024;
    const backing_memory: [*]u8 = @ptrFromInt(base);
    var fixed = std.heap.FixedBufferAllocator.init(backing_memory[0 .. 2 * 1024 * 1024]);
    var fixed_limited: LimitedAlignmentAllocator = .{ .backing = fixed.allocator() };
    var fixed_pool = try PoolAllocator.init(
        .{ .ptr = &fixed_limited, .vtable = &LimitedAlignmentAllocator.vtable },
        64,
        512 * 1024,
        false,
        0,
        0,
        0,
    );
    defer fixed_pool.deinit();

    fixed_pool.max_chunk_alignment = 64 * 1024;

    const fixed_allocator = fixed_pool.allocator();
    const aligned = try fixed_allocator.alloc(u8, 512 * 1024);
    try std.testing.expect(fixed_pool.contains(aligned.ptr));
    try std.testing.expect(fixed_pool.chunks.?.allocation.ptr != fixed_pool.chunks.?.storage.ptr);
    try std.testing.expect(std.mem.isAligned(@intFromPtr(aligned.ptr), 512 * 1024));
    fixed_allocator.free(aligned);
}

test "fabric copy and rename preserve ownership within and across shards" {
    for ([_]usize{ 1, 3 }) |shard_count| {
        var fabric = try Fabric.init(
            std.testing.allocator,
            .{ .shard_count = shard_count, .default_capacity = 0 },
        );
        defer fabric.deinit();

        var source_buffer: [64]u8 = undefined;
        var destination_buffer: [64]u8 = undefined;
        const source = try keyForShard(&fabric, 0, &source_buffer);

        const destination = if (shard_count == 1)
            "destination"
        else
            try keyForShard(&fabric, 1, &destination_buffer);

        var array = try helper.setup_array(std.testing.allocator);
        defer array.deinit();

        try fabric.put(source, .{ .array = array });
        try fabric.put(destination, .{ .str = "previous destination" });
        try std.testing.expectError(error.BusyKey, fabric.copy(source, destination, false));
        try fabric.copy(source, destination, true);

        try std.testing.expect(
            (try storedValue(
                &fabric,
                source,
            )).array.items.ptr != (try storedValue(&fabric, destination)).array.items.ptr,
        );

        try fabric.rename(source, source);
        try fabric.copy(source, source, true);
        try std.testing.expectError(error.BusyKey, fabric.copy(source, source, false));
        try fabric.rename(source, destination);
        try std.testing.expectError(error.NotFound, storedValue(&fabric, source));
        try std.testing.expectEqual(@as(usize, 1), fabric.size());

        var copied = try fabric.getCopy(destination, std.testing.allocator);
        defer types.ztype_free(&copied, std.testing.allocator);

        fabric.flush();
        try helper.expectEqualZTypes(.{ .array = array }, copied);
    }
}

test "memory accepts legacy and section limits and rejects invalid shard settings" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    fixture.config.max_memory = 1;
    try fixture.create_memory();

    try std.testing.expectError(
        error.MemoryLimitExceeded,
        fixture.memory.?.put("blocked", .{ .int = 1 }),
    );

    fixture.config.memory.limit = std.math.maxInt(usize);
    try fixture.create_memory();
    try fixture.memory.?.put("allowed", .{ .int = 1 });

    try std.testing.expectError(
        error.InvalidShardCount,
        Fabric.init(std.testing.allocator, .{ .shard_count = 0 }),
    );

    try std.testing.expectError(
        error.InvalidCapacity,
        Fabric.init(std.testing.allocator, .{ .default_capacity = std.math.maxInt(u32) }),
    );

    try std.testing.expectError(
        error.InvalidPoolCapacity,
        Fabric.init(std.testing.allocator, .{ .allocator_pool_size = 513 * 1024 }),
    );

    try std.testing.expectError(
        error.InvalidPoolCapacity,
        Fabric.init(std.testing.allocator, .{ .pool_growth_chunk = 513 * 1024 }),
    );
}

fn initializeReservedShards(allocator: std.mem.Allocator) !void {
    var fabric = try Fabric.init(allocator, .{ .shard_count = 3, .default_capacity = 64 });
    defer fabric.deinit();
}

test "expired entries are invisible, reclaimable and do not block cross-shard copy" {
    const allocator = std.testing.allocator;
    var fabric = try Fabric.init(allocator, .{ .shard_count = 3 });
    defer fabric.deinit();

    var src_buf: [64]u8 = undefined;
    var dst_buf: [64]u8 = undefined;
    const source = try keyForShard(&fabric, 0, &src_buf);
    const dest = try keyForShard(&fabric, 2, &dst_buf);
    const now = Fabric.unixMillis();
    try fabric.putExpiring(source, .{ .str = "live" }, now + 60_000);
    try fabric.putExpiring(dest, .{ .str = "expired" }, now - 1);
    try fabric.putExpiring("expired", .{ .str = "extra storage" }, now - 1);
    try std.testing.expectError(error.NotFound, storedValue(&fabric, dest));
    try std.testing.expectError(error.NotFound, fabric.getCopy(dest, allocator));
    try std.testing.expectError(error.NotFound, fabric.valueSize(dest));
    try std.testing.expectError(error.NotFound, fabric.rename(dest, "absent"));

    var keys = try fabric.keysCopy(allocator);
    defer {
        for (keys.items) |*key| {
            types.ztype_free(key, allocator);
        }

        keys.deinit();
    }

    try std.testing.expectEqual(@as(usize, 1), keys.items.len);
    try std.testing.expectEqualStrings(source, keys.items[0].str);

    const used = fabric.memoryUsed();
    fabric.purgeExpired();
    try std.testing.expect(fabric.memoryUsed() < used);
    try std.testing.expectEqual(@as(usize, 1), fabric.size());

    // Replace a logically absent value even before the next purge.
    try fabric.putExpiring(dest, .{ .str = "expired" }, now - 1);
    try fabric.copy(source, dest, false);
    try std.testing.expectEqualStrings("live", (try storedValue(&fabric, dest)).str);

    const entry = fabric.shards[2].map.get(fabric.keyOf(dest)).?;
    try std.testing.expectEqual(now + 60_000, entry.expired_at);
    try fabric.rename(dest, "renamed");

    const renamed = fabric.keyOf("renamed");
    const ren_shard = fabric.shardIndex(renamed);
    try std.testing.expectEqual(
        entry.expired_at,
        fabric.shards[ren_shard].map.get(renamed).?.expired_at,
    );
}

test "values and keys that were read stay valid after the storage changes" {
    const allocator = std.testing.allocator;
    var fabric = try Fabric.init(allocator, .{ .shard_count = 1 });
    defer fabric.deinit();

    // Long enough to be stored in an allocation of its own.
    const original: [256]u8 = @splat('a');
    const replacement: [256]u8 = @splat('b');
    try fabric.put("key", .{ .str = &original });

    var value = try fabric.getCopy("key", allocator);
    defer types.ztype_free(&value, allocator);

    var keys = try fabric.keysCopy(allocator);
    defer {
        for (keys.items) |*key| {
            types.ztype_free(key, allocator);
        }

        keys.deinit();
    }

    try fabric.put("key", .{ .str = &replacement });
    try std.testing.expect(fabric.delete("key"));

    try std.testing.expectEqualStrings(&original, value.str);
    try std.testing.expectEqualStrings("key", keys.items[0].str);
}

test "the storage has no reads that return borrowed values" {
    // Such a value could be freed by another connection as soon as the lock is released.
    inline for (.{ Fabric, @import("../../server/storage/memory.zig") }) |Storage| {
        try std.testing.expect(!@hasDecl(Storage, "get"));
        try std.testing.expect(!@hasDecl(Storage, "keys"));
    }
}

test "fabric frees previously initialized shards when reserving another shard fails" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        initializeReservedShards,
        .{},
    );
}

fn allocationFailureScenario(allocator: std.mem.Allocator, move: bool, same_shard: bool) !void {
    var fabric = try Fabric.init(
        allocator,
        .{ .shard_count = if (same_shard) 1 else 3, .default_capacity = 0 },
    );
    defer fabric.deinit();

    var source_buffer: [64]u8 = undefined;
    var destination_buffer: [64]u8 = undefined;
    const source = try keyForShard(&fabric, 0, &source_buffer);

    const destination = if (same_shard)
        "other"
    else
        try keyForShard(&fabric, 1, &destination_buffer);

    // A large string forces a backing allocation even after the shard heap has warmed up.
    const payload: [8192]u8 = @splat('x');
    try fabric.put(source, .{ .str = &payload });
    try fabric.put(destination, .{ .int = 42 });

    const result = if (move)
        fabric.rename(source, destination)
    else
        fabric.copy(source, destination, true);

    result catch |err| {
        try std.testing.expectEqualStrings(&payload, (try storedValue(&fabric, source)).str);
        try std.testing.expectEqual(@as(i64, 42), (try storedValue(&fabric, destination)).int);

        return err;
    };

    try std.testing.expectEqualStrings(&payload, (try storedValue(&fabric, destination)).str);
}

test "fabric cleans up allocation failures without losing transfer data" {
    for ([_]bool{ false, true }) |move| {
        for ([_]bool{ false, true }) |same_shard| {
            try std.testing.checkAllAllocationFailures(
                std.testing.allocator,
                allocationFailureScenario,
                .{ move, same_shard },
            );
        }
    }
}

const TransferWorker = struct {
    fabric: *Fabric,
    start: *sync.Event,
    source: []const u8,
    destination: []const u8,
    failure: ?anyerror = null,

    fn run(self: *TransferWorker) void {
        self.start.wait();

        for (0..100) |_| {
            self.fabric.copy(self.source, self.destination, true) catch |err| {
                self.failure = err;
                return;
            };
        }
    }
};

test "opposite cross-shard copies coordinate concurrent shard allocators" {
    var fabric = try Fabric.init(std.testing.allocator, .{ .shard_count = 3 });
    defer fabric.deinit();

    var left_buffer: [64]u8 = undefined;
    var right_buffer: [64]u8 = undefined;
    const left = try keyForShard(&fabric, 0, &left_buffer);
    const right = try keyForShard(&fabric, 2, &right_buffer);
    var array = try helper.setup_array(std.testing.allocator);
    defer array.deinit();

    try fabric.put(left, .{ .array = array });
    try fabric.put(right, .{ .array = array });

    var start: sync.Event = .{};
    var workers: [4]TransferWorker = undefined;
    var threads: [4]?std.Thread = @splat(null);
    defer {
        start.set();

        for (threads) |thread| {
            if (thread) |t| {
                t.join();
            }
        }
    }

    for (&workers, 0..) |*worker, index| {
        worker.* = .{
            .fabric = &fabric,
            .start = &start,
            .source = if (index % 2 == 0) left else right,
            .destination = if (index % 2 == 0) right else left,
        };

        threads[index] = try std.Thread.spawn(.{}, TransferWorker.run, .{worker});
    }

    start.set();

    for (&threads) |*thread| {
        thread.*.?.join();
        thread.* = null;
    }

    for (workers) |worker| {
        if (worker.failure) |err| return err;
    }

    try std.testing.expectEqual(@as(usize, 2), fabric.size());
    try helper.expectEqualZTypes(.{ .array = array }, try storedValue(&fabric, left));
    try helper.expectEqualZTypes(.{ .array = array }, try storedValue(&fabric, right));
}

test "should get existing and not get non-existing key" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    try helper.setup_storage(&fixture.memory.?);

    try std.testing.expectEqual(
        storedValue(&fixture.memory.?.fabric, "foo"),
        types.ZType{ .int = 42 },
    );

    try std.testing.expectEqual(
        storedValue(&fixture.memory.?.fabric, "foo2"),
        types.ZType{ .float = 123.45 },
    );

    try std.testing.expectEqual(
        storedValue(&fixture.memory.?.fabric, "foo3"),
        types.ZType{ .bool = true },
    );

    try std.testing.expectEqual(
        storedValue(&fixture.memory.?.fabric, "foo4"),
        types.ZType{ .null = {} },
    );

    // we have to compare values cause it's not same place in memory
    try std.testing.expectEqualStrings(
        (try storedValue(&fixture.memory.?.fabric, "foo5")).sstr,
        helper.SIMPLE_STRING,
    );

    try std.testing.expectEqualStrings(
        (try storedValue(&fixture.memory.?.fabric, "bar")).str,
        helper.STRING,
    );

    // array
    var array = try helper.setup_array(fixture.allocator);
    defer array.deinit();

    try fixture.memory.?.put("foo6", .{ .array = array });

    const getted = try storedValue(&fixture.memory.?.fabric, "foo6");
    try helper.expectEqualZTypes(getted, .{ .array = array });

    // map
    var map = try helper.setup_map(fixture.allocator);
    defer map.deinit();

    try fixture.memory.?.put("foo7", .{ .map = map });

    const getted_map = try storedValue(&fixture.memory.?.fabric, "foo7");
    try helper.expectEqualZTypes(getted_map, .{ .map = map });

    try std.testing.expectEqual(storedValue(&fixture.memory.?.fabric, "baz"), error.NotFound);
}

test "should delete existing key" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const string = "Die meisten Menschen sind nichts als Bauern auf einem Schachbrett, das von einer unbekannten Hand geführt wird.";
    const value: types.ZType = .{ .str = string };

    try fixture.memory.?.put("foo", .{ .int = 42 });
    try fixture.memory.?.put("bar", value);

    try std.testing.expectEqual(fixture.memory.?.delete("foo"), true);
    try std.testing.expectEqual(storedValue(&fixture.memory.?.fabric, "foo"), error.NotFound);

    try std.testing.expectEqualStrings(
        (try storedValue(&fixture.memory.?.fabric, "bar")).str,
        value.str,
    );
}

test "should not delete non-existing key" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    try std.testing.expectEqual(fixture.memory.?.delete("foo"), false);
}

test "should flush storage" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const string = "Es gibt Momente im Leben, da muss man verstehen, dass die Entscheidungen, die man trifft, nicht nur das eigene Schicksal angehen.";
    const value: types.ZType = .{ .str = string };

    try fixture.memory.?.put("foo", .{ .int = 42 });
    try fixture.memory.?.put("bar", value);

    fixture.memory.?.flush();

    try std.testing.expectEqual(storedValue(&fixture.memory.?.fabric, "foo"), error.NotFound);
    try std.testing.expectEqual(storedValue(&fixture.memory.?.fabric, "bar"), error.NotFound);
}

test "should not store error" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const err_value: types.ZType = .{ .err = .{ .message = "random error" } };
    try std.testing.expectEqual(fixture.memory.?.put("test", err_value), error.InvalidValue);
}

test "should return error.MemoryLimitExceeded" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var arena = std.heap.ArenaAllocator.init(fixture.allocator);
    defer arena.deinit();

    const string = "Was wir wissen, ist ein Tropfen, was wir nicht wissen, ein Ozean.";
    const value: types.ZType = .{ .str = string };
    for (0..64) |i| {
        const key = try std.fmt.allocPrint(arena.allocator(), "key-{d}", .{i});
        try fixture.memory.?.put(key, value);
    }

    fixture.memory.?.fabric.limit = fixture.memory.?.fabric.memoryUsed();
    try std.testing.expectEqual(fixture.memory.?.put("test key", value), error.MemoryLimitExceeded);
}

test "memory limit rejects a single allocation that would exceed the remaining capacity" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    const memory = &fixture.memory.?;
    try memory.put("existing", .{ .str = "small" });

    const before = memory.memoryUsed();
    memory.fabric.limit = before + 8;

    try std.testing.expectError(
        error.MemoryLimitExceeded,
        memory.put("oversized", .{ .str = "this value cannot fit" }),
    );

    try std.testing.expectError(error.NotFound, storedValue(&memory.fabric, "oversized"));
    try std.testing.expect(memory.memoryUsed() <= memory.fabric.limit);
}

test "should not return error.MemoryLimitExceed when max but deleted some" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    try fixture.create_memory();

    var arena = std.heap.ArenaAllocator.init(fixture.allocator);
    defer arena.deinit();

    const string = "Was wir wissen, ist ein Tropfen, was wir nicht wissen, ein Ozean.";
    const value: types.ZType = .{ .str = string };
    for (0..8) |i| {
        const key = try std.fmt.allocPrint(arena.allocator(), "key-{d}", .{i});
        try fixture.memory.?.put(key, value);
    }

    fixture.memory.?.fabric.limit = fixture.memory.?.fabric.memoryUsed();
    try std.testing.expectError(error.MemoryLimitExceeded, fixture.memory.?.put("blocked", value));

    for (0..3) |i| {
        const key = try std.fmt.allocPrint(arena.allocator(), "key-{d}", .{i});

        _ = fixture.memory.?.delete(key);
    }

    const result = fixture.memory.?.put("test key", value);

    try std.testing.expectEqual({}, result);
}

test "memory should not grow if key overriden with put" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    fixture.config.max_memory = std.math.maxInt(usize);
    try fixture.create_memory();

    try helper.setup_storage(&fixture.memory.?);

    var arena = std.heap.ArenaAllocator.init(fixture.allocator);
    defer arena.deinit();

    const string = "Was wir wissen, ist ein Tropfen, was wir nicht wissen, ein Ozean.";
    const value: types.ZType = .{ .str = string };
    for (0..8) |i| {
        const key = try std.fmt.allocPrint(arena.allocator(), "key-{d}", .{i});
        fixture.memory.?.put(key, value) catch {};
    }

    const before_put = fixture.memory.?.fabric.memoryUsed();
    try fixture.memory.?.put("key-1", value);
    try fixture.memory.?.put("key-2", value);

    try std.testing.expectEqual(before_put, fixture.memory.?.fabric.memoryUsed());
}

test "same-length string overwrite reuses stored allocation" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    fixture.config.max_memory = std.math.maxInt(usize);
    try fixture.create_memory();

    try fixture.memory.?.put("key", .{ .str = "old" });

    const stored = (try storedValue(&fixture.memory.?.fabric, "key")).str.ptr;
    const bytes_before = fixture.memory.?.fabric.memoryUsed();

    try fixture.memory.?.put("key", .{ .str = "new" });

    try std.testing.expectEqual(stored, (try storedValue(&fixture.memory.?.fabric, "key")).str.ptr);
    try std.testing.expectEqual(bytes_before, fixture.memory.?.fabric.memoryUsed());

    try std.testing.expectEqualStrings(
        "new",
        (try storedValue(&fixture.memory.?.fabric, "key")).str,
    );
}

test "same-length simple string overwrite reuses stored allocation" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    fixture.config.max_memory = std.math.maxInt(usize);
    try fixture.create_memory();

    try fixture.memory.?.put("key", .{ .sstr = "old" });

    const stored = (try storedValue(&fixture.memory.?.fabric, "key")).sstr.ptr;
    const bytes_before = fixture.memory.?.fabric.memoryUsed();

    try fixture.memory.?.put("key", .{ .sstr = "new" });

    try std.testing.expectEqual(
        stored,
        (try storedValue(&fixture.memory.?.fabric, "key")).sstr.ptr,
    );

    try std.testing.expectEqual(bytes_before, fixture.memory.?.fabric.memoryUsed());

    try std.testing.expectEqualStrings(
        "new",
        (try storedValue(&fixture.memory.?.fabric, "key")).sstr,
    );
}

test "unlimited storage supports mutations through shard allocators" {
    var fixture = try ContextFixture.init();
    defer fixture.deinit();

    fixture.config.max_memory = 0;
    try fixture.create_memory();

    try std.testing.expectEqual(fixture.allocator.ptr, fixture.memory.?.allocator.ptr);
    try std.testing.expectEqual(fixture.allocator.vtable, fixture.memory.?.allocator.vtable);
    try fixture.memory.?.put("key", .{ .str = "value" });
    try fixture.memory.?.copy("key", "copy", false);
    try fixture.memory.?.rename("copy", "longer-key");

    try std.testing.expectEqualStrings(
        "value",
        (try storedValue(&fixture.memory.?.fabric, "longer-key")).str,
    );

    try std.testing.expect(fixture.memory.?.delete("key"));
    fixture.memory.?.flush();

    try std.testing.expectEqual(@as(i64, 0), fixture.memory.?.size());
}

test "pool blocks never overlap and always merge back" {
    var pool = try PoolAllocator.init(std.testing.allocator, 4096, 16 * 1024, false, 1, 1, 0);
    defer pool.deinit();

    const allocator = pool.allocator();
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();

    var live: [300]?[]u8 = @splat(null);
    for (0..30_000) |_| {
        const slot = random.uintLessThan(usize, live.len);
        if (live[slot]) |bytes| {
            // Another block written over this one would change the pattern.
            for (bytes) |byte| {
                try std.testing.expectEqual(@as(u8, @truncate(slot)), byte);
            }

            allocator.free(bytes);
            live[slot] = null;
        } else {
            const bytes = try allocator.alloc(
                u8,
                1 + random.uintLessThan(usize, @as(usize, 1) << random.intRangeAtMost(u6, 1, 15)),
            );

            @memset(bytes, @truncate(slot));
            live[slot] = bytes;
        }
    }

    for (&live) |*slot| {
        if (slot.*) |bytes| {
            allocator.free(bytes);
        }
    }

    try std.testing.expectEqual(@as(usize, 0), pool.used_capacity);

    // Fully merged growth chunks are releasable, and the initial one is whole again.
    pool.maybeShrink(0);
    try std.testing.expectEqual(@as(usize, 4096), pool.total_capacity);

    const whole = try allocator.alloc(u8, 4096);
    defer allocator.free(whole);

    try std.testing.expect(pool.contains(whole.ptr));
}

test "map stays correct and compact under churn" {
    var fabric = try Fabric.init(
        std.testing.allocator,
        .{ .shard_count = 1, .default_capacity = 8 },
    );
    defer fabric.deinit();

    const shard = &fabric.shards[0];
    var buffer: [32]u8 = undefined;
    const window = 500;
    for (0..20_000) |index| {
        try fabric.put(
            try std.fmt.bufPrint(&buffer, "key{d}", .{index}),
            .{ .int = @intCast(index) },
        );

        if (index < window) continue;

        try std.testing.expect(fabric.delete(try std.fmt.bufPrint(
            &buffer,
            "key{d}",
            .{index - window},
        )));

        try std.testing.expect(shard.removals <= @max(shard.map.capacity() / 8, 8));
        if (index % 97 != 0) continue;

        for (index - window + 1..index + 1) |present| {
            try std.testing.expectEqual(
                @as(i64, @intCast(present)),
                (try storedValue(&fabric, try std.fmt.bufPrint(&buffer, "key{d}", .{present}))).int,
            );
        }
    }

    try std.testing.expectEqual(@as(usize, window), fabric.size());
    try std.testing.expect(shard.map.capacity() <= 2048);

    for (0..20_000) |index| {
        _ = fabric.delete(try std.fmt.bufPrint(&buffer, "key{d}", .{index}));
    }

    try std.testing.expect(shard.map.capacity() <= 64);
}

test "shard choice and map slot use independent parts of the hash" {
    var fabric = try Fabric.init(std.testing.allocator, .{ .shard_count = 16 });
    defer fabric.deinit();

    var slots: std.StaticBitSet(16) = .empty;
    var buffer: [32]u8 = undefined;
    for (0..4000) |index| {
        const key = fabric.keyOf(try std.fmt.bufPrint(&buffer, "key{d}", .{index}));
        if (fabric.shardIndex(key) == 0) {
            slots.set(@intCast(key.hash % 16));
        }
    }

    try std.testing.expectEqual(@as(usize, 16), slots.count());
}

test "purge skips shards without due entries and finds later deadlines" {
    var fabric = try Fabric.init(std.testing.allocator, .{ .shard_count = 1 });
    defer fabric.deinit();

    const shard = &fabric.shards[0];
    const now = Fabric.unixMillis();
    try fabric.putExpiring("soon", .{ .int = 1 }, now + 1000);
    try fabric.putExpiring("later", .{ .int = 1 }, now + 5000);
    try fabric.put("forever", .{ .int = 1 });
    try std.testing.expectEqual(@as(usize, 0), shard.purgeExpired(now));
    try std.testing.expectEqual(@as(usize, 1), shard.purgeExpired(now + 1000));
    try std.testing.expectEqual(now + 5000, shard.next_expiry);
    try std.testing.expect(fabric.expireAt("later", now + 3000));
    try std.testing.expectEqual(@as(usize, 1), shard.purgeExpired(now + 3000));
    try std.testing.expectEqual(@as(usize, 0), shard.expiring);
    try std.testing.expectEqual(@as(usize, 1), fabric.size());
}

test "a write at the memory limit reclaims expired entries" {
    var fabric = try Fabric.init(
        std.testing.allocator,
        .{ .shard_count = 2, .default_capacity = 8, .limit = 256 * 1024 },
    );
    defer fabric.deinit();

    const block: [100 * 1024]u8 = @splat('x');
    try fabric.putExpiring("a", .{ .str = &block }, Fabric.unixMillis() + 20);
    try fabric.putExpiring("b", .{ .str = &block }, Fabric.unixMillis() + 20);
    @import("runtime_io").sleepNanoseconds(40 * std.time.ns_per_ms);

    // No purge has run, so both expired values still occupy memory.
    try fabric.put("c", .{ .str = &block });
    try fabric.putAll(&.{ .{ .str = "d" }, .{ .str = &block } });
    try std.testing.expectError(error.MemoryLimitExceeded, fabric.put("e", .{ .str = &block }));
}

test "every allocation failure under a limit is reported as the limit" {
    var fabric = try Fabric.init(
        std.testing.allocator,
        .{ .shard_count = 2, .default_capacity = 8, .limit = 64 * 1024 },
    );
    defer fabric.deinit();

    var buffer: [32]u8 = undefined;
    const idle = fabric.memoryUsed();
    var stored: usize = 0;
    for (0..20_000) |index| {
        fabric.put(try std.fmt.bufPrint(&buffer, "key{d}", .{index}), .{ .int = 1 }) catch |err| {
            try std.testing.expectEqual(error.MemoryLimitExceeded, err);
            continue;
        };

        stored += 1;
    }

    try std.testing.expect(stored > 0 and stored < 20_000);

    // Deleting everything returns the memory of the maps as well. A map that was last
    // rebuilt when a few keys were left is slightly larger than at the start.
    for (0..20_000) |index| {
        _ = fabric.delete(try std.fmt.bufPrint(&buffer, "key{d}", .{index}));
    }

    try std.testing.expect(fabric.memoryUsed() < idle + 1024);

    const large: [40 * 1024]u8 = @splat('x');
    try fabric.put("large", .{ .str = &large });
}

test "MSET that overwrites existing keys does not enlarge their map" {
    var fabric = try Fabric.init(
        std.testing.allocator,
        .{ .shard_count = 1, .default_capacity = 8 },
    );
    defer fabric.deinit();

    var names: [1000][8]u8 = undefined;
    var entries: [2000]types.ZType = undefined;
    for (&names, 0..) |*name, index| {
        entries[index * 2] = .{ .str = try std.fmt.bufPrint(name, "key{d}", .{index}) };
        entries[index * 2 + 1] = .{ .int = @intCast(index) };
    }

    try fabric.putAll(&entries);

    const capacity = fabric.shards[0].map.capacity();
    try fabric.putAll(&entries);
    try std.testing.expectEqual(capacity, fabric.shards[0].map.capacity());
    try std.testing.expectEqual(@as(usize, 1000), fabric.size());
}

/// Keys for which every seed gives the same Wyhash: they make its first round multiply by
/// zero, which removes the seed from the result.
fn keyCollidingInWyhash(index: u64) [96]u8 {
    var key: [96]u8 = @splat('k');
    for ([_]u64{ 0xe7037ed1a0b428db, 0x8ebc6af09c88c6e3, 0x589965cc75374cc3 }, 0..) |secret, lane| {
        std.mem.writeInt(u64, key[16 * lane ..][0..8], secret, .little);
        std.mem.writeInt(u64, key[16 * lane + 8 ..][0..8], index, .little);
    }

    return key;
}

test "a client cannot choose keys that share a hash" {
    const allocator = std.testing.allocator;
    var fabric = try Fabric.init(allocator, .{ .shard_count = 4 });
    defer fabric.deinit();

    var hashes: std.AutoHashMap(u64, void) = .init(allocator);
    defer hashes.deinit();

    const first = keyCollidingInWyhash(0);
    var shards: std.StaticBitSet(4) = .empty;
    for (0..1000) |index| {
        const bytes = keyCollidingInWyhash(index);
        for ([_]u64{ 0, 1, 0x0123456789abcdef }) |seed| {
            try std.testing.expectEqual(
                std.hash.Wyhash.hash(seed, &first),
                std.hash.Wyhash.hash(seed, &bytes),
            );
        }

        const key = fabric.keyOf(&bytes);
        try hashes.put(key.hash, {});
        shards.set(fabric.shardIndex(key));
    }

    try std.testing.expectEqual(@as(u32, 1000), hashes.count());
    try std.testing.expectEqual(@as(usize, 4), shards.count());

    // Nor learn the hashes from another server.
    var other = try Fabric.init(allocator, .{ .shard_count = 4 });
    defer other.deinit();

    try std.testing.expect(fabric.keyOf("key").hash != other.keyOf("key").hash);
}

test "counting keys does not visit them" {
    var fabric = try Fabric.init(std.testing.allocator, .{ .shard_count = 2 });
    defer fabric.deinit();

    const past = Fabric.unixMillis() - 1;
    try fabric.put("live", .{ .int = 1 });
    try fabric.putExpiring("expired", .{ .int = 1 }, past);
    try std.testing.expectEqual(@as(usize, 1), fabric.size());

    // Right after a purge, another one would let clients make the server visit all keys
    // over and over.
    const now = runtime_io.awakeMilliseconds();
    fabric.size_purged_at.store(now + std.time.ms_per_hour, .monotonic);
    try fabric.putExpiring("expired", .{ .int = 1 }, past);
    try std.testing.expectEqual(@as(usize, 2), fabric.size());

    fabric.size_purged_at.store(now - std.time.ms_per_hour, .monotonic);
    try std.testing.expectEqual(@as(usize, 1), fabric.size());
}

test "the length of all keys is known after every kind of change" {
    var fabric = try Fabric.init(
        std.testing.allocator,
        .{ .shard_count = 3, .default_capacity = 8 },
    );
    defer fabric.deinit();

    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    var buffers: [2][64]u8 = undefined;
    for (0..4000) |step| {
        const key = try std.fmt.bufPrint(&buffers[0], "{d:0>[1]}", .{
            random.uintLessThan(usize, 300),
            random.intRangeAtMost(usize, 3, 5),
        });
        const other = try std.fmt.bufPrint(&buffers[1], "other{d}", .{
            random.uintLessThan(usize, 300),
        });

        const now = Fabric.unixMillis();
        switch (random.uintLessThan(usize, 9)) {
            0, 1 => try fabric.put(key, .{ .int = 1 }),
            2 => try fabric.putExpiring(key, .{ .str = "text" }, now - 1),
            3 => _ = fabric.delete(key),
            4 => fabric.rename(key, other) catch {},
            5 => fabric.copy(key, other, true) catch {},
            6 => try fabric.putAll(&.{ .{ .str = key }, .{ .int = 1 }, .{ .str = other }, .null }),
            7 => _ = try fabric.putAllIfAbsent(&.{ .{ .str = key }, .{ .int = 1 } }),
            8 => if (step % 50 == 0) fabric.flush() else fabric.purgeExpired(),
            else => unreachable,
        }

        fabric.purgeExpired();

        var iterator = fabric.iterator();
        defer iterator.deinit();

        const known = iterator.keyBytes();
        var length: usize = 0;
        while (iterator.next()) |entry| {
            length += entry.key.len;
        }

        try std.testing.expectEqual(length, known);
    }
}

test "repeated APPEND rarely moves a long string" {
    const allocator = std.testing.allocator;
    var fabric = try Fabric.init(allocator, .{ .shard_count = 1 });
    defer fabric.deinit();

    const idle = fabric.memoryUsed();

    var expected: std.array_list.Managed(u8) = .init(allocator);
    defer expected.deinit();

    const deadline = Fabric.unixMillis() + std.time.ms_per_hour;
    try expected.appendNTimes('x', 100_000);
    try fabric.putExpiring("text", .{ .str = expected.items }, deadline);

    var moves: usize = 0;
    var address: usize = 0;
    for (0..50_000) |index| {
        const suffix = [_]u8{ @truncate(index), 'y' };
        try expected.appendSlice(&suffix);

        const update = try fabric.append("text", &suffix);
        try std.testing.expectEqual(expected.items.len, update.result);
        try std.testing.expect(!update.created);

        const text = (try storedValue(&fabric, "text")).str;
        if (@intFromPtr(text.ptr) != address) {
            moves += 1;
            address = @intFromPtr(text.ptr);
        }
    }

    // The string doubles, and each step leaves room for about an eighth of its length.
    try std.testing.expect(moves <= 12);
    try std.testing.expectEqualStrings(expected.items, (try storedValue(&fabric, "text")).str);
    try std.testing.expect(fabric.memoryUsed() - idle < expected.items.len * 9 / 8 + 1024);

    const node = fabric.shards[0].map.find(fabric.keyOf("text")).?;
    try std.testing.expectEqual(deadline, node.expired_at);

    try std.testing.expect(fabric.delete("text"));
    try std.testing.expectEqual(idle, fabric.memoryUsed());
}

test "APPEND does not change a string that a reply is sending" {
    const allocator = std.testing.allocator;
    var fabric = try Fabric.init(allocator, .{ .shard_count = 1 });
    defer fabric.deinit();

    const original: [20_000]u8 = @splat('x');
    try fabric.put("text", .{ .str = &original });
    _ = try fabric.append("text", "1");

    const node = fabric.shards[0].map.find(fabric.keyOf("text")).?;
    const shared = fabric.share(node).?;
    _ = try fabric.append("text", "2");
    _ = try fabric.append("text", "3");
    try std.testing.expectEqualStrings(original ++ "1", shared.text);
    try std.testing.expectEqualStrings(original ++ "123", (try storedValue(&fabric, "text")).str);

    shared.release();
}

test "APPEND that exceeds the memory limit leaves the string unchanged" {
    const allocator = std.testing.allocator;
    var fabric = try Fabric.init(allocator, .{ .shard_count = 1, .limit = 128 * 1024 });
    defer fabric.deinit();

    const original: [40_000]u8 = @splat('x');
    try fabric.put("text", .{ .str = &original });
    _ = try fabric.append("text", "1");

    const used = fabric.memoryUsed();
    const large: [100_000]u8 = @splat('y');
    try std.testing.expectError(error.MemoryLimitExceeded, fabric.append("text", &large));
    try std.testing.expectEqual(used, fabric.memoryUsed());
    try std.testing.expectEqualStrings(original ++ "1", (try storedValue(&fabric, "text")).str);

    // A simple string stays one.
    try fabric.put("text", .{ .sstr = original[0..20_000] });
    _ = try fabric.append("text", "1");
    try std.testing.expectEqualStrings(
        original[0..20_000] ++ "1",
        (try storedValue(&fabric, "text")).sstr,
    );
}
