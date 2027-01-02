//! Routes operations to shards and coordinates cross-shard operations.

const std = @import("std");
const runtime_io = @import("runtime_io");
const types = @import("../../protocol/types.zig");
const Config = @import("../config.zig");
pub const Shard = @import("shard.zig");
const Capture = @import("capture.zig");
const Fabric = @This();

shards: []Shard,
allocator: std.mem.Allocator,
limit: usize,
budget: *Shard.Budget,
hash_key: Shard.HashKey,

/// When `size` last removed expired keys, in milliseconds of the awake clock.
size_purged_at: std.atomic.Value(i64) = .init(0),

// Startup replay reconstructs historical mutations before applying today's deadlines.
replaying: bool = false,

/// Suspends the memory limit while a snapshot is loaded.
unlimited: bool = false,

/// Active point-in-time captures: at most one snapshot and one AOF rewrite.
/// Changed only with every shard locked, read with any shard locked.
captures: [2]?*Capture = @splat(null),

/// Shortest pause between two calls of `size` that remove expired keys.
const size_purge_pause_ms = 100;

pub fn unixMillis() i64 {
    return std.Io.Clock.real.now(runtime_io.get()).toMilliseconds();
}

pub fn expiryTime(self: *const Fabric) i64 {
    return if (self.replaying) 0 else unixMillis();
}

pub fn init(allocator: std.mem.Allocator, config: Config.Memory) !Fabric {
    if (config.shard_count == 0) return error.InvalidShardCount;

    // HashMap rounds the load-adjusted capacity up to a power of two in u32.
    const max_capacity = ((@as(u64, 1) << 31) - 1) * std.hash_map.default_max_load_percentage / 100;

    if (config.default_capacity > max_capacity) return error.InvalidCapacity;

    const capacity = std.math.cast(u32, config.default_capacity) orelse {
        return error.InvalidCapacity;
    };

    const budget = try allocator.create(Shard.Budget);
    errdefer allocator.destroy(budget);

    budget.* = .{};

    var hash_key: Shard.HashKey = undefined;
    runtime_io.get().random(&hash_key);

    const shards = try allocator.alloc(Shard, config.shard_count);
    errdefer allocator.free(shards);

    var initialized: usize = 0;
    errdefer for (shards[0..initialized]) |*shard| shard.deinit();

    for (shards) |*shard| {
        try shard.init(
            allocator,
            budget,
            hash_key,
            capacity,
            config.allocator_pool_size,
            config.pool_growth_chunk,
            config.huge_pages,
            config.pool_shrink_threshold,
            config.pool_shrink_factor,
            config.pool_shrink_interval,
        );

        initialized += 1;
    }

    budget.limit.store(config.limit, .monotonic);

    return .{
        .shards = shards,
        .allocator = allocator,
        .limit = config.limit,
        .budget = budget,
        .hash_key = hash_key,
    };
}

pub fn keyOf(self: *const Fabric, bytes: []const u8) Shard.Key {
    return .init(bytes, &self.hash_key);
}

/// Uses the upper half of the hash. The maps choose slots by its lower bits, which would
/// otherwise be the same for all keys of a shard.
pub fn shardIndex(self: *const Fabric, key: Shard.Key) usize {
    return @intCast((key.hash >> 32) % self.shards.len);
}

fn shardFor(self: *Fabric, key: Shard.Key) *Shard {
    return &self.shards[self.shardIndex(key)];
}

/// Journal record of a mutation. The `*Journaled` mutators append it after changing
/// the data and before releasing their shard locks. Records of one key are therefore
/// in the order in which they changed it, and mutations of other shards do not wait.
/// Nothing is appended if the data did not change. If appending fails, the mutator
/// returns that error although the data may already have changed.
pub const Record = struct {
    context: ?*anyopaque = null,
    append: ?*const fn (context: *anyopaque, bytes: []const u8) anyerror!void = null,
    bytes: []const u8 = "",

    /// Appended instead of `bytes` if the mutation created the key. Needed by commands
    /// that read the value they change: an expired value that the command ignored is
    /// still present during replay, where the command itself would use it.
    creation: ?[]const u8 = null,

    fn write(self: Record, created: bool) !void {
        const append_bytes = self.append orelse return;
        try append_bytes(
            self.context.?,
            if (created) self.creation orelse self.bytes else self.bytes,
        );
    }
};

/// Locks a shard for modification. Captures in progress write the shard out
/// first, so every path that changes live data must lock through here. Purging
/// is exempt because captures skip expired entries anyway.
fn lockForWrite(self: *Fabric, index: usize) *Shard {
    const shard = &self.shards[index];
    shard.lock.lock();

    for (self.captures) |slot| {
        if (slot) |capture| {
            capture.captureShard(index, shard);
        }
    }

    return shard;
}

/// Stops all mutations. None of them is between changing the data and appending its
/// record while this is held, so the data and the journal describe the same state.
pub fn lockAll(self: *Fabric) void {
    for (self.shards) |*shard| {
        shard.lock.lock();
    }
}

pub fn unlockAll(self: *Fabric) void {
    var index = self.shards.len;
    while (index > 0) {
        index -= 1;
        self.shards[index].lock.unlock();
    }
}

pub fn attachCapture(self: *Fabric, capture: *Capture) !void {
    self.lockAll();
    defer self.unlockAll();

    return self.attachCaptureLocked(capture);
}

/// The caller holds all shard locks.
pub fn attachCaptureLocked(self: *Fabric, capture: *Capture) !void {
    for (&self.captures) |*slot| {
        if (slot.* == null) {
            slot.* = capture;
            return;
        }
    }

    return error.CaptureInProgress;
}

pub fn detachCapture(self: *Fabric, capture: *Capture) void {
    self.lockAll();
    defer self.unlockAll();

    for (&self.captures) |*slot| {
        if (slot.* == capture) {
            slot.* = null;
        }
    }
}

/// Reports live requested bytes, including map capacities but excluding heap metadata.
pub fn memoryUsed(self: *Fabric) usize {
    return self.budget.used.load(.monotonic);
}

fn syncLimit(self: *Fabric) void {
    self.budget.limit.store(
        if (self.replaying or self.unlimited) 0 else self.limit,
        .monotonic,
    );
}

/// Frees expired entries after a write hit the memory limit, and returns whether
/// to repeat that write. It is repeated even if this call found nothing to free,
/// because another thread may have just freed the entries. Takes shard locks.
fn reclaim(self: *Fabric, err: anyerror) bool {
    if (err != error.MemoryLimitExceeded) return false;

    self.purgeExpired();

    return true;
}

pub fn put(self: *Fabric, key: []const u8, value: types.ZType) !void {
    return self.putExpiring(key, value, 0);
}

/// Atomically replaces a set of key/value pairs. Values and map capacity are
/// fully prepared before any shard is mutated.
pub fn putAll(self: *Fabric, entries: []const types.ZType) !void {
    return self.putAllJournaled(entries, .{});
}

pub fn putAllJournaled(self: *Fabric, entries: []const types.ZType, record: Record) !void {
    self.tryPutAll(entries, record) catch |err| {
        if (!self.reclaim(err)) return err;

        try self.tryPutAll(entries, record);
    };
}

fn tryPutAll(self: *Fabric, entries: []const types.ZType, record: Record) !void {
    self.syncLimit();

    if (entries.len == 0 or entries.len & 1 == 1) {
        return error.InvalidArgs;
    }

    for (0..entries.len / 2) |index| {
        if (entries[index * 2] != .str) {
            return error.KeyNotString;
        }
    }

    const keys = try self.allocator.alloc(Shard.Key, entries.len / 2);
    defer self.allocator.free(keys);

    const touched = try self.allocator.alloc(bool, self.shards.len);
    defer self.allocator.free(touched);

    self.hashKeys(entries, keys, touched);

    for (touched, 0..) |in_use, index| {
        if (in_use) {
            _ = self.lockForWrite(index);
        }
    }

    defer {
        var index = self.shards.len;
        while (index > 0) {
            index -= 1;
            if (touched[index]) {
                self.shards[index].lock.unlock();
            }
        }
    }

    const Prepared = struct {
        node: *Shard.Node,
        shard: *Shard,
        consumed: bool = false,
    };

    var prepared = std.HashMap(
        Shard.Key,
        Prepared,
        Shard.Key.Context,
        std.hash_map.default_max_load_percentage,
    ).init(self.allocator);

    defer {
        var cleanup = prepared.iterator();
        while (cleanup.next()) |item| {
            if (item.value_ptr.consumed) continue;

            item.value_ptr.node.destroy(item.value_ptr.shard.allocator());
        }

        prepared.deinit();
    }

    for (keys, 0..) |key, index| {
        const shard = self.shardFor(key);

        const node = Shard.Node.create(
            shard.allocator(),
            key.bytes,
            entries[index * 2 + 1],
            0,
        ) catch |err| {
            return self.classifyAllocation(err);
        };
        errdefer node.destroy(shard.allocator());

        const staged = try prepared.getOrPut(key);
        if (staged.found_existing) {
            staged.value_ptr.node.destroy(shard.allocator());
        }

        staged.value_ptr.* = .{ .node = node, .shard = shard };
    }

    var counts = try self.allocator.alloc(usize, self.shards.len);
    defer self.allocator.free(counts);

    @memset(counts, 0);

    var staged = prepared.iterator();
    while (staged.next()) |item| {
        if (item.value_ptr.shard.map.contains(item.key_ptr.*)) continue;

        counts[self.shardIndex(item.key_ptr.*)] += 1;
    }

    // A failure must not leave the shards before it with needlessly large maps.
    errdefer for (self.shards, touched) |*shard, in_use| if (in_use) {
        _ = shard.shrinkMap();
    };

    for (self.shards, counts) |*shard, count| {
        // Shards without new keys are not locked by this operation.
        if (count == 0) continue;

        shard.map.ensureUnusedCapacity(
            std.math.cast(u32, count) orelse return error.InvalidCapacity,
        ) catch |err| return self.classifyAllocation(err);
    }

    staged = prepared.iterator();
    while (staged.next()) |item| {
        item.value_ptr.shard.install(item.key_ptr.*, item.value_ptr.node);
        item.value_ptr.consumed = true;
    }

    try record.write(false);
}

/// Hashes the keys of alternating key/value `entries` and marks their shards in `touched`.
fn hashKeys(
    self: *const Fabric,
    entries: []const types.ZType,
    keys: []Shard.Key,
    touched: []bool,
) void {
    @memset(touched, false);

    for (keys, 0..) |*key, index| {
        key.* = self.keyOf(entries[index * 2].str);
        touched[self.shardIndex(key.*)] = true;
    }
}

pub fn putExpiring(self: *Fabric, key: []const u8, value: types.ZType, deadline: i64) !void {
    return self.putExpiringJournaled(key, value, deadline, .{});
}

pub fn putExpiringJournaled(
    self: *Fabric,
    key: []const u8,
    value: types.ZType,
    deadline: i64,
    record: Record,
) !void {
    self.tryPutExpiring(key, value, deadline, record) catch |err| {
        if (!self.reclaim(err)) return err;

        try self.tryPutExpiring(key, value, deadline, record);
    };
}

fn tryPutExpiring(
    self: *Fabric,
    key: []const u8,
    value: types.ZType,
    deadline: i64,
    record: Record,
) !void {
    self.syncLimit();

    const hashed = self.keyOf(key);
    const shard = self.lockForWrite(self.shardIndex(hashed));
    defer shard.lock.unlock();

    try shard.put(hashed, .{ .value = value, .expired_at = deadline });
    try record.write(false);
}

/// Atomically stores all alternating key/value entries only when every key is absent.
pub fn putAllIfAbsent(self: *Fabric, entries: []const types.ZType) !bool {
    return self.putAllIfAbsentJournaled(entries, .{});
}

pub fn putAllIfAbsentJournaled(self: *Fabric, entries: []const types.ZType, record: Record) !bool {
    return self.tryPutAllIfAbsent(entries, record) catch |err| {
        if (!self.reclaim(err)) return err;

        return self.tryPutAllIfAbsent(entries, record);
    };
}

fn tryPutAllIfAbsent(self: *Fabric, entries: []const types.ZType, record: Record) !bool {
    self.syncLimit();

    if (entries.len == 0 or entries.len & 1 == 1) return error.InvalidArgs;

    var pair_index: usize = 0;
    while (pair_index < entries.len) : (pair_index += 2) {
        if (entries[pair_index] != .str) return error.KeyNotString;
    }

    const keys = try self.allocator.alloc(Shard.Key, entries.len / 2);
    defer self.allocator.free(keys);

    const touched = try self.allocator.alloc(bool, self.shards.len);
    defer self.allocator.free(touched);

    self.hashKeys(entries, keys, touched);

    for (touched, 0..) |in_use, index| {
        if (in_use) {
            _ = self.lockForWrite(index);
        }
    }

    defer {
        var index = self.shards.len;
        while (index > 0) {
            index -= 1;
            if (touched[index]) {
                self.shards[index].lock.unlock();
            }
        }
    }

    for (keys) |key| {
        if (self.liveEntry(self.shardFor(key), key) != null) return false;
    }

    var stored: usize = 0;
    errdefer while (stored > 0) {
        stored -= 1;
        _ = self.shardFor(keys[stored]).delete(keys[stored]);
    };

    while (stored < keys.len) : (stored += 1) {
        try self.shardFor(keys[stored]).put(
            keys[stored],
            .{ .value = entries[stored * 2 + 1] },
        );
    }

    try record.write(false);

    return true;
}

pub const GetOrSetResult = struct {
    value: types.ZType,
    inserted: bool,
};

/// Returns an owned copy of the value, inserting the fallback if absent.
pub fn getOrSet(
    self: *Fabric,
    key: []const u8,
    fallback: types.ZType,
    allocator: std.mem.Allocator,
) !GetOrSetResult {
    return self.getOrSetJournaled(
        key,
        fallback,
        allocator,
        .{},
    );
}

pub fn getOrSetJournaled(
    self: *Fabric,
    key: []const u8,
    fallback: types.ZType,
    allocator: std.mem.Allocator,
    record: Record,
) !GetOrSetResult {
    return self.tryGetOrSet(
        key,
        fallback,
        allocator,
        record,
    ) catch |err| {
        if (!self.reclaim(err)) return err;

        return self.tryGetOrSet(
            key,
            fallback,
            allocator,
            record,
        );
    };
}

fn tryGetOrSet(
    self: *Fabric,
    key: []const u8,
    fallback: types.ZType,
    allocator: std.mem.Allocator,
    record: Record,
) !GetOrSetResult {
    self.syncLimit();

    if (self.getCopy(key, allocator)) |value| {
        return .{ .value = value, .inserted = false };
    } else |err| {
        if (err != error.NotFound) return err;
    }

    const hashed = self.keyOf(key);
    const shard = self.lockForWrite(self.shardIndex(hashed));
    defer shard.lock.unlock();

    if (self.liveEntry(shard, hashed)) |entry| {
        return .{
            .value = try types.ztype_copy(entry.value, allocator),
            .inserted = false,
        };
    }

    if (fallback == .err) return error.InvalidValue;

    var result = try types.ztype_copy(fallback, allocator);
    errdefer types.ztype_free(&result, allocator);

    try shard.put(hashed, .{ .value = fallback });
    try record.write(false);

    return .{ .value = result, .inserted = true };
}

pub const GetExAction = union(enum) {
    keep,
    persist,
    expire: error{InvalidExpiry}!i64,
};

pub const GetExResult = struct {
    value: types.ZType,
    changed: bool,
};

/// Copies a string value and optionally changes its expiry under one shard lock.
pub fn getEx(
    self: *Fabric,
    key: []const u8,
    action: GetExAction,
    allocator: std.mem.Allocator,
) !?GetExResult {
    return self.getExJournaled(key, action, allocator, .{});
}

pub fn getExJournaled(
    self: *Fabric,
    key: []const u8,
    action: GetExAction,
    allocator: std.mem.Allocator,
    record: Record,
) !?GetExResult {
    const hashed = self.keyOf(key);
    const shard = self.lockForWrite(self.shardIndex(hashed));
    defer shard.lock.unlock();

    const entry = shard.map.find(hashed) orelse return null;
    const now = self.expiryTime();
    if (entry.isExpired(now)) return null;

    const value: types.ZType = switch (entry.value()) {
        .str, .sstr => |text| .{ .str = try allocator.dupe(u8, text) },
        .int => |number| .{
            .str = try std.fmt.allocPrint(allocator, "{d}", .{number}),
        },
        else => return error.InvalidType,
    };
    errdefer {
        var owned = value;
        types.ztype_free(&owned, allocator);
    }

    var changed = false;
    switch (action) {
        .keep => {},
        .persist => {
            if (entry.expired_at != 0) {
                shard.setExpiry(entry, 0);
                changed = true;
            }
        },
        .expire => |deadline_result| {
            const deadline = try deadline_result;
            if (deadline <= now) {
                _ = shard.delete(hashed);
            } else {
                shard.setExpiry(entry, deadline);
            }

            changed = true;
        },
    }

    if (changed) {
        try record.write(false);
    }

    return .{ .value = value, .changed = changed };
}

fn liveNode(self: *const Fabric, shard: *const Shard, key: Shard.Key) ?*Shard.Node {
    const node = shard.map.find(key) orelse return null;

    if (node.expired_at != 0 and node.isExpired(self.expiryTime())) {
        return null;
    }

    return node;
}

fn liveEntry(self: *const Fabric, shard: *const Shard, key: Shard.Key) ?Shard.Entry {
    const node = self.liveNode(shard, key) orelse return null;
    return .{ .value = node.value(), .expired_at = node.expired_at };
}

pub fn expireAt(self: *Fabric, key: []const u8, deadline: i64) bool {
    return self.expireAtJournaled(key, deadline, .{}) catch unreachable;
}

pub fn expireAtJournaled(self: *Fabric, key: []const u8, deadline: i64, record: Record) !bool {
    self.syncLimit();

    const hashed = self.keyOf(key);
    const shard = self.lockForWrite(self.shardIndex(hashed));
    defer shard.lock.unlock();

    const entry = shard.map.find(hashed) orelse return false;

    const now = self.expiryTime();
    if (entry.isExpired(now)) {
        _ = shard.delete(hashed);
        return false;
    }

    if (deadline <= now) {
        _ = shard.delete(hashed);
    } else {
        shard.setExpiry(entry, deadline);
    }

    try record.write(false);

    return true;
}

pub fn persist(self: *Fabric, key: []const u8) bool {
    return self.persistJournaled(key, .{}) catch unreachable;
}

pub fn persistJournaled(self: *Fabric, key: []const u8, record: Record) !bool {
    self.syncLimit();

    const hashed = self.keyOf(key);
    const shard = self.lockForWrite(self.shardIndex(hashed));
    defer shard.lock.unlock();

    const entry = shard.map.find(hashed) orelse return false;
    if (entry.expired_at == 0) return false;

    if (entry.isExpired(self.expiryTime())) {
        _ = shard.delete(hashed);
        return false;
    }

    shard.setExpiry(entry, 0);

    try record.write(false);

    return true;
}

pub fn ttl(self: *Fabric, key: []const u8) i64 {
    const hashed = self.keyOf(key);
    const shard = self.shardFor(hashed);
    shard.lock.lockShared();
    defer shard.lock.unlockShared();

    const entry = shard.map.get(hashed) orelse return -2;
    if (entry.expired_at == 0) return -1;

    const now = self.expiryTime();
    if (entry.isExpired(now)) return -2;

    const remaining = entry.expired_at - now;

    return @divTrunc(remaining, 1000) + @as(
        i64,
        @intFromBool(@rem(remaining, 1000) >= 500),
    );
}

pub fn purgeExpired(self: *Fabric) void {
    self.syncLimit();

    const now = unixMillis();
    for (self.shards) |*shard| {
        shard.lock.lockShared();

        const due = shard.expiring != 0 and shard.next_expiry <= now;
        shard.lock.unlockShared();

        if (!due) continue;

        shard.lock.lock();
        defer shard.lock.unlock();

        _ = shard.purgeExpired(now);
    }
}

pub fn getCopy(self: *Fabric, key: []const u8, allocator: std.mem.Allocator) !types.ZType {
    const hashed = self.keyOf(key);
    const shard = self.shardFor(hashed);
    shard.lock.lockShared();
    defer shard.lock.unlockShared();

    return types.ztype_copy(
        (self.liveEntry(shard, hashed) orelse return error.NotFound).value,
        allocator,
    );
}

/// Outcome of a command that creates its key when absent.
pub fn Update(comptime T: type) type {
    return struct {
        result: T,

        /// Whether no live value existed before.
        created: bool,
    };
}

/// Atomically increments or decrements an integer-compatible value.
pub fn increment(self: *Fabric, key: []const u8, delta: i64) !Update(i64) {
    return self.incrementJournaled(key, delta, .{});
}

pub fn incrementJournaled(self: *Fabric, key: []const u8, delta: i64, record: Record) !Update(i64) {
    return self.tryIncrement(key, delta, record) catch |err| {
        if (!self.reclaim(err)) return err;

        return self.tryIncrement(key, delta, record);
    };
}

fn tryIncrement(self: *Fabric, key: []const u8, delta: i64, record: Record) !Update(i64) {
    self.syncLimit();

    const hashed = self.keyOf(key);
    const shard = self.lockForWrite(self.shardIndex(hashed));
    defer shard.lock.unlock();

    const entry = self.liveEntry(shard, hashed);
    const current: i64 = if (entry) |stored| switch (stored.value) {
        .int => |value| value,
        .str, .sstr => |value| std.fmt.parseInt(i64, value, 10) catch return error.InvalidType,
        else => return error.InvalidType,
    } else 0;

    const result = std.math.add(i64, current, delta) catch return error.InvalidType;
    if (entry) |stored| {
        switch (stored.value) {
            .str => {
                const text = try std.fmt.allocPrint(self.allocator, "{d}", .{result});
                defer self.allocator.free(text);

                try shard.put(hashed, .{
                    .value = .{ .str = text },
                    .expired_at = stored.expired_at,
                });
            },
            .sstr => {
                const text = try std.fmt.allocPrint(self.allocator, "{d}", .{result});
                defer self.allocator.free(text);

                try shard.put(
                    hashed,
                    .{
                        .value = .{ .sstr = text },
                        .expired_at = stored.expired_at,
                    },
                );
            },
            else => try shard.put(hashed, .{
                .value = .{ .int = result },
                .expired_at = stored.expired_at,
            }),
        }
    } else {
        try shard.put(hashed, .{ .value = .{ .int = result } });
    }

    try record.write(entry == null);

    return .{ .result = result, .created = entry == null };
}

/// Atomically appends bytes to a string value and returns the resulting length.
pub fn append(self: *Fabric, key: []const u8, suffix: []const u8) !Update(usize) {
    return self.appendJournaled(
        key,
        suffix,
        std.math.maxInt(usize),
        .{},
    );
}

/// Fails with `PayloadExceeded` if the string would get longer than `max_length`.
pub fn appendJournaled(
    self: *Fabric,
    key: []const u8,
    suffix: []const u8,
    max_length: usize,
    record: Record,
) !Update(usize) {
    return self.tryAppend(key, suffix, max_length, record) catch |err| {
        if (!self.reclaim(err)) return err;

        return self.tryAppend(key, suffix, max_length, record);
    };
}

fn tryAppend(
    self: *Fabric,
    key: []const u8,
    suffix: []const u8,
    max_length: usize,
    record: Record,
) !Update(usize) {
    self.syncLimit();

    const hashed = self.keyOf(key);
    const shard = self.lockForWrite(self.shardIndex(hashed));
    defer shard.lock.unlock();

    const node = self.liveNode(shard, hashed);
    const current = if (node) |stored| switch (stored.value()) {
        .str, .sstr => |value| value,
        else => return error.InvalidType,
    } else "";

    const length = std.math.add(usize, current.len, suffix.len) catch return error.InvalidLength;
    if (length > max_length) return error.PayloadExceeded;

    if (node) |stored| {
        if (try shard.append(stored, suffix)) {
            try record.write(false);
            return .{ .result = length, .created = false };
        }
    }

    const combined = try self.allocator.alloc(u8, length);
    defer self.allocator.free(combined);

    @memcpy(combined[0..current.len], current);
    @memcpy(combined[current.len..], suffix);

    const simple = if (node) |stored| stored.value() == .sstr else false;

    try shard.put(hashed, .{
        .value = if (simple) .{ .sstr = combined } else .{ .str = combined },
        .expired_at = if (node) |stored| stored.expired_at else 0,
    });

    try record.write(node == null);

    return .{ .result = length, .created = node == null };
}

/// A stored string that a reply sends without copying it. It stays unchanged until
/// `release`, even if its key is overwritten or removed, and counts as used memory.
pub const Shared = struct {
    fabric: *Fabric,
    node: *Shard.Node,
    text: []const u8,

    /// The caller holds no shard lock.
    pub fn release(self: Shared) void {
        if (!self.node.unshare()) return;

        const shard = self.fabric.shardFor(self.fabric.keyOf(self.node.key()));
        shard.lock.lock();
        defer shard.lock.unlock();

        self.node.free(shard.allocator());
    }

    /// Like `release`, inside the `withNode` call that shared the string. The map still
    /// refers to the node there, so this never frees it.
    pub fn cancel(self: Shared) void {
        const last = self.node.unshare();
        std.debug.assert(!last);
    }
};

/// Shares the value of a node inside `withNode`, or returns null if it should be copied.
pub fn share(self: *Fabric, node: *Shard.Node) ?Shared {
    return .{ .fabric = self, .node = node, .text = node.share() orelse return null };
}

/// Calls `callback` with the node of `key` while its shard is locked for reading.
pub fn withNode(self: *Fabric, key: []const u8, context: anytype, callback: anytype) !void {
    const hashed = self.keyOf(key);
    const shard = self.shardFor(hashed);
    shard.lock.lockShared();
    defer shard.lock.unlockShared();

    try callback(context, self.liveNode(shard, hashed) orelse return error.NotFound);
}

pub fn withValue(self: *Fabric, key: []const u8, context: anytype, callback: anytype) !void {
    const hashed = self.keyOf(key);
    const shard = self.shardFor(hashed);
    shard.lock.lockShared();
    defer shard.lock.unlockShared();

    try callback(context, (self.liveEntry(shard, hashed) orelse return error.NotFound).value);
}

pub fn valueSize(self: *Fabric, key: []const u8) !usize {
    const hashed = self.keyOf(key);
    const shard = self.shardFor(hashed);
    shard.lock.lockShared();
    defer shard.lock.unlockShared();

    return switch ((self.liveEntry(shard, hashed) orelse return error.NotFound).value) {
        .str, .sstr => |text| text.len,
        .array => |array| array.items.len,
        inline .map, .set, .uset => |collection| collection.count(),
        inline .int, .float, .bool => |scalar| @sizeOf(@TypeOf(scalar)),
        else => 0,
    };
}

pub fn delete(self: *Fabric, key: []const u8) bool {
    return self.deleteJournaled(key, .{}) catch unreachable;
}

pub fn deleteJournaled(self: *Fabric, key: []const u8, record: Record) !bool {
    const hashed = self.keyOf(key);
    const shard = self.lockForWrite(self.shardIndex(hashed));
    defer shard.lock.unlock();

    const was_live = self.liveEntry(shard, hashed) != null;
    _ = shard.delete(hashed);

    if (was_live) {
        try record.write(false);
    }

    return was_live;
}

pub fn flush(self: *Fabric) void {
    self.flushJournaled(.{}) catch unreachable;
}

pub fn flushJournaled(self: *Fabric, record: Record) !void {
    for (0..self.shards.len) |index| {
        _ = self.lockForWrite(index);
    }

    defer self.unlockAll();

    for (self.shards) |*shard| {
        shard.flush();
    }

    try record.write(false);
}

/// Counts the keys without visiting them. Removes expired ones first, which visits whole
/// shards and therefore happens at most once per `size_purge_pause_ms`. Keys that expired
/// since then are counted.
pub fn size(self: *Fabric) usize {
    const now = runtime_io.awakeMilliseconds();
    const purged_at = self.size_purged_at.load(.monotonic);
    if (!self.replaying and now - purged_at >= size_purge_pause_ms and
        self.size_purged_at.cmpxchgStrong(purged_at, now, .monotonic, .monotonic) == null)
    {
        self.purgeExpired();
    }

    var iter = self.iterator();
    defer iter.deinit();

    return iter.count();
}

pub fn keysCopy(self: *Fabric, allocator: std.mem.Allocator) !types.ZType.Array {
    var iter = self.iterator();
    defer iter.deinit();

    var result = try types.ZType.Array.initCapacity(allocator, iter.count());
    errdefer {
        for (result.items) |*key| {
            types.ztype_free(key, allocator);
        }

        result.deinit();
    }

    while (iter.next()) |entry| {
        result.appendAssumeCapacity(.{
            .str = try allocator.dupe(u8, entry.key),
        });
    }

    return result;
}

pub fn rename(self: *Fabric, source: []const u8, destination: []const u8) !void {
    return self.renameJournaled(source, destination, .{});
}

pub fn renameJournaled(
    self: *Fabric,
    source: []const u8,
    destination: []const u8,
    record: Record,
) !void {
    return self.transfer(source, destination, true, true, record);
}

pub fn copy(self: *Fabric, source: []const u8, destination: []const u8, replace: bool) !void {
    return self.copyJournaled(source, destination, replace, .{});
}

pub fn copyJournaled(
    self: *Fabric,
    source: []const u8,
    destination: []const u8,
    replace: bool,
    record: Record,
) !void {
    return self.transfer(source, destination, replace, false, record);
}

fn transfer(
    self: *Fabric,
    source: []const u8,
    destination: []const u8,
    replace: bool,
    move: bool,
    record: Record,
) !void {
    self.tryTransfer(source, destination, replace, move, record) catch |err| {
        if (!self.reclaim(err)) return err;

        try self.tryTransfer(source, destination, replace, move, record);
    };
}

fn tryTransfer(
    self: *Fabric,
    source: []const u8,
    destination: []const u8,
    replace: bool,
    move: bool,
    record: Record,
) !void {
    self.syncLimit();

    const source_key = self.keyOf(source);
    const destination_key = self.keyOf(destination);
    const source_index = self.shardIndex(source_key);
    const destination_index = self.shardIndex(destination_key);
    const first_index = @min(source_index, destination_index);
    const second_index = @max(source_index, destination_index);
    const first = self.lockForWrite(first_index);
    defer first.lock.unlock();

    const second = if (first_index != second_index) self.lockForWrite(second_index) else null;
    defer if (second) |shard| shard.lock.unlock();

    const source_shard = &self.shards[source_index];
    const destination_shard = &self.shards[destination_index];
    const entry = self.liveEntry(source_shard, source_key) orelse return error.NotFound;
    if (!replace and self.liveEntry(destination_shard, destination_key) != null) {
        return error.BusyKey;
    }

    if (std.mem.eql(u8, source, destination)) return record.write(false);

    // Copy with the destination allocator before removing anything from the source.
    try destination_shard.put(destination_key, entry);

    if (move) {
        const deleted = source_shard.delete(source_key);
        std.debug.assert(deleted);
    }

    try record.write(false);
}

pub const Iterator = struct {
    fabric: *Fabric,
    now: i64,
    shard_index: usize = 0,
    current: ?Shard.Map.Iterator = null,

    pub const Entry = struct {
        key: []const u8,
        value: types.ZType,
        expired_at: i64,
    };

    pub fn next(self: *Iterator) ?Entry {
        while (self.shard_index < self.fabric.shards.len) {
            if (self.current == null) {
                self.current = self.fabric.shards[self.shard_index].map.iterator();
            }

            while (self.current.?.next()) |node| {
                if (node.isExpired(self.now)) continue;

                return .{
                    .key = node.key(),
                    .value = node.value(),
                    .expired_at = node.expired_at,
                };
            }

            self.shard_index += 1;
            self.current = null;
        }

        return null;
    }

    /// Number of keys, including expired ones that were not removed yet.
    pub fn count(self: *const Iterator) usize {
        var total: usize = 0;
        for (self.fabric.shards) |*shard| {
            total += shard.map.count();
        }

        return total;
    }

    /// Length of these keys together.
    pub fn keyBytes(self: *const Iterator) usize {
        var total: usize = 0;
        for (self.fabric.shards) |*shard| {
            total += shard.map.key_bytes;
        }

        return total;
    }

    pub fn hasExpiry(self: *const Iterator) bool {
        for (self.fabric.shards) |*shard| {
            if (shard.expiring != 0) return true;
        }

        return false;
    }

    pub fn deinit(self: *Iterator) void {
        var index = self.fabric.shards.len;
        while (index > 0) {
            index -= 1;
            self.fabric.shards[index].lock.unlockShared();
        }

        self.* = undefined;
    }
};

/// The caller must deinitialize the iterator even if iteration stops early.
pub fn iterator(self: *Fabric) Iterator {
    for (self.shards) |*shard| {
        shard.lock.lockShared();
    }

    return .{ .fabric = self, .now = self.expiryTime() };
}

pub fn deinit(self: *Fabric) void {
    for (self.shards) |*shard| {
        shard.deinit();
    }

    self.allocator.free(self.shards);

    std.debug.assert(self.budget.used.load(.monotonic) == 0);
    self.allocator.destroy(self.budget);
}

fn classifyAllocation(self: *Fabric, err: anyerror) anyerror {
    if (err == error.OutOfMemory and self.limit != 0) return error.MemoryLimitExceeded;

    return err;
}
