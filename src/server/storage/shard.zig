//! A shard owns its map, lock, and independently managed heap.
const std = @import("std");
const sync = @import("sync");
const runtime_io = @import("runtime_io");
const types = @import("../../protocol/types.zig");

const Shard = @This();
const PoolAllocator = @import("pool_allocator.zig").PoolAllocator;
/// Safety builds detect leaks and invalid frees per shard. Release builds use the
/// backing allocator directly, because the debug allocator never reuses freed
/// slots within a page and records metadata for each allocation.
const checked_heap = switch (@import("builtin").mode) {
    .debug, .safe => true,
    else => false,
};
const Heap = if (checked_heap) std.heap.DebugAllocator(.{ .thread_safe = false }) else struct {
    backing_allocator: std.mem.Allocator,

    fn allocator(self: *const @This()) std.mem.Allocator {
        return self.backing_allocator;
    }

    fn deinit(_: *const @This()) std.heap.Check {
        return .ok;
    }
};

pub const Budget = struct {
    used: std.atomic.Value(usize) = .init(0),
    limit: std.atomic.Value(usize) = .init(0),

    pub fn reserve(self: *Budget, bytes: usize) bool {
        const limit = self.limit.load(.monotonic);
        if (limit == 0) {
            _ = self.used.fetchAdd(bytes, .monotonic);
            return true;
        }
        var current = self.used.load(.monotonic);
        while (true) {
            const next = std.math.add(usize, current, bytes) catch return false;
            if (next > limit) return false;
            if (self.used.cmpxchgWeak(current, next, .monotonic, .monotonic)) |actual| {
                current = actual;
                continue;
            }
            return true;
        }
    }

    pub fn release(self: *Budget, bytes: usize) void {
        std.debug.assert(self.used.fetchSub(bytes, .monotonic) >= bytes);
    }
};

pub const Entry = struct {
    expired_at: i64 = 0, // Unix milliseconds; zero means persistent.
    value: types.ZType,

    pub fn isExpired(self: Entry, now: i64) bool {
        return self.expired_at != 0 and self.expired_at <= now;
    }
};

/// Hashes with a random seed. The seed keeps slots independent of the shard
/// choice, which uses a fixed seed, and keeps colliding keys unpredictable.
pub const KeyContext = struct {
    seed: u64,

    pub fn hash(self: KeyContext, key: []const u8) u64 {
        return std.hash.Wyhash.hash(self.seed, key);
    }

    pub fn eql(_: KeyContext, a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }
};

pub const Map = std.HashMap([]const u8, Entry, KeyContext, std.hash_map.default_max_load_percentage);

map: Map,
/// Capacity requested at startup; the map does not shrink below it.
initial_capacity: u32,
/// Removals since the map was last rebuilt, an upper bound on its tombstones.
removals: u32 = 0,
lock: sync.RwLock = .{},
heap: Heap,
pool: PoolAllocator = undefined,
budget: *Budget,
expiring: usize = 0,
/// No entry expires before this time. May be too early, never too late.
next_expiry: i64 = std.math.maxInt(i64),

/// Initialize in place: the map's allocator points into this shard.
pub fn init(
    self: *Shard,
    backing_allocator: std.mem.Allocator,
    budget: *Budget,
    capacity: u32,
    pool_capacity: usize,
    pool_growth_chunk: usize,
    huge_pages: bool,
    shrink_threshold: f64,
    shrink_factor: f64,
    shrink_interval: u64,
) !void {
    self.* = .{
        .map = undefined,
        .initial_capacity = capacity,
        .heap = .{ .backing_allocator = backing_allocator },
        .budget = budget,
    };
    errdefer _ = self.heap.deinit();

    self.pool = try PoolAllocator.init(
        self.heap.allocator(),
        pool_capacity,
        pool_growth_chunk,
        huge_pages,
        shrink_threshold,
        shrink_factor,
        shrink_interval,
    );
    errdefer self.pool.deinit();
    var seed: u64 = undefined;
    runtime_io.get().random(std.mem.asBytes(&seed));
    self.map = Map.initContext(self.allocator(), .{ .seed = seed });
    errdefer self.map.deinit();
    try self.map.ensureTotalCapacity(capacity);
}

/// Caller holds this shard's exclusive lock.
pub fn allocator(self: *Shard) std.mem.Allocator {
    return .{ .ptr = self, .vtable = &allocator_vtable };
}

const allocator_vtable: std.mem.Allocator.VTable = .{
    .alloc = alloc,
    .resize = resize,
    .remap = remap,
    .free = free,
};

fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    const self: *Shard = @ptrCast(@alignCast(context));
    if (!self.budget.reserve(len)) return null;
    const result = self.pool.allocator().rawAlloc(len, alignment, ret_addr);
    if (result == null) self.budget.release(len);
    return result;
}

fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
    const self: *Shard = @ptrCast(@alignCast(context));
    if (new_len <= memory.len) {
        if (!self.pool.allocator().rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.budget.release(memory.len - new_len);
        return true;
    }
    if (!self.budget.reserve(new_len - memory.len)) return false;
    if (self.pool.allocator().rawResize(memory, alignment, new_len, ret_addr)) return true;
    self.budget.release(new_len - memory.len);
    return false;
}

fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    const self: *Shard = @ptrCast(@alignCast(context));
    if (new_len <= memory.len) {
        const result = self.pool.allocator().rawRemap(memory, alignment, new_len, ret_addr);
        if (result != null) self.budget.release(memory.len - new_len);
        return result;
    }
    if (!self.budget.reserve(new_len - memory.len)) return null;
    const result = self.pool.allocator().rawRemap(memory, alignment, new_len, ret_addr);
    if (result == null) self.budget.release(new_len - memory.len);
    return result;
}

fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    const self: *Shard = @ptrCast(@alignCast(context));
    self.pool.allocator().rawFree(memory, alignment, ret_addr);
    self.budget.release(memory.len);
}

pub fn put(self: *Shard, key: []const u8, entry: Entry) !void {
    if (entry.value == .err) return error.InvalidValue;
    if (self.map.getPtr(key)) |stored| {
        const old: ?[]const u8 = switch (stored.value) {
            .str, .sstr => |bytes| bytes,
            else => null,
        };
        const incoming: ?[]const u8 = switch (entry.value) {
            .str, .sstr => |bytes| bytes,
            else => null,
        };
        if (old != null and incoming != null and
            std.meta.activeTag(stored.value) == std.meta.activeTag(entry.value) and
            old.?.len == incoming.?.len)
        {
            @memmove(@constCast(old.?), incoming.?);
            self.setExpiry(stored, entry.expired_at);
            return;
        }
        var value = types.ztype_copy(entry.value, self.allocator()) catch |err| return classifyAllocation(self, err);
        errdefer types.ztype_free(&value, self.allocator());
        types.ztype_free(&stored.value, self.allocator());
        stored.value = value;
        self.setExpiry(stored, entry.expired_at);
        return;
    }

    const shard_allocator = self.allocator();
    var value = types.ztype_copy(entry.value, shard_allocator) catch |err| return classifyAllocation(self, err);
    errdefer types.ztype_free(&value, shard_allocator);
    const owned_key = shard_allocator.dupe(u8, key) catch |err| return classifyAllocation(self, err);
    errdefer shard_allocator.free(owned_key);

    self.map.ensureUnusedCapacity(1) catch |err| return classifyAllocation(self, err);
    self.map.putAssumeCapacityNoClobber(owned_key, .{ .value = value, .expired_at = entry.expired_at });
    self.trackExpiry(entry.expired_at);
}

fn trackExpiry(self: *Shard, deadline: i64) void {
    if (deadline == 0) return;
    self.expiring += 1;
    self.next_expiry = @min(self.next_expiry, deadline);
}

pub fn setExpiry(self: *Shard, entry: *Entry, deadline: i64) void {
    if (entry.expired_at != 0) self.expiring -= 1;
    entry.expired_at = deadline;
    self.trackExpiry(deadline);
}

/// Installs an already-owned key/value without allocating. Caller must reserve
/// capacity and hold the exclusive shard lock.
pub fn installOwned(self: *Shard, key: []u8, entry: Entry) void {
    if (self.map.getPtr(key)) |stored| {
        self.allocator().free(key);
        types.ztype_free(&stored.value, self.allocator());
        stored.value = entry.value;
        self.setExpiry(stored, entry.expired_at);
        return;
    }
    self.map.putAssumeCapacityNoClobber(key, entry);
    self.trackExpiry(entry.expired_at);
}

/// Caller holds this shard's exclusive lock. Invalidates pointers into the map.
pub fn delete(self: *Shard, key: []const u8) bool {
    var entry = self.map.fetchRemove(key) orelse return false;
    if (entry.value.expired_at != 0) self.expiring -= 1;
    self.allocator().free(entry.key);
    types.ztype_free(&entry.value.value, self.allocator());
    self.removals += 1;
    self.rebuildIfSparse();
    return true;
}

/// Removes entries whose deadline has passed and returns their number.
/// Caller holds this shard's exclusive lock.
pub fn purgeExpired(self: *Shard, now: i64) usize {
    if (self.expiring == 0 or self.next_expiry > now) return 0;

    var purged: usize = 0;
    var remaining = self.expiring;
    var next_expiry: i64 = std.math.maxInt(i64);
    var iter = self.map.iterator();
    while (remaining != 0) {
        const entry = iter.next() orelse break;
        const deadline = entry.value_ptr.expired_at;
        if (deadline == 0) continue;
        remaining -= 1;
        if (deadline > now) {
            next_expiry = @min(next_expiry, deadline);
            continue;
        }
        self.allocator().free(entry.key_ptr.*);
        types.ztype_free(&entry.value_ptr.value, self.allocator());
        self.map.removeByPtr(entry.key_ptr);
        purged += 1;
    }
    self.expiring -= purged;
    self.next_expiry = next_expiry;
    self.removals += @intCast(purged);
    self.rebuildIfSparse();
    return purged;
}

/// The map marks removed entries with tombstones that lookups of absent keys
/// must step over, and never releases capacity. Rebuilding it after a fixed
/// share of its slots were removed bounds both at constant amortized cost.
fn rebuildIfSparse(self: *Shard) void {
    if (self.removals < @max(self.map.capacity() / 8, 8)) return;
    self.removals = 0;
    if (!self.shrinkMap()) self.map.rehash();
}

/// Moves the entries to a smaller map if they occupy little of the current one.
/// Caller holds this shard's exclusive lock.
pub fn shrinkMap(self: *Shard) bool {
    // Leaves room to double, so that alternating growth and removal does not resize.
    const wanted = @max(self.map.count() *| 2, self.initial_capacity);
    const slots = @as(u64, wanted) * 100 / std.hash_map.default_max_load_percentage + 1;
    if (std.math.ceilPowerOfTwoAssert(u64, slots) * 2 > self.map.capacity()) return false;

    var smaller = Map.initContext(self.map.allocator, self.map.ctx);
    smaller.ensureTotalCapacity(wanted) catch return false;
    var iter = self.map.iterator();
    while (iter.next()) |entry| smaller.putAssumeCapacityNoClobber(entry.key_ptr.*, entry.value_ptr.*);
    self.map.deinit();
    self.map = smaller;
    return true;
}

/// Caller holds this shard's exclusive lock.
pub fn flush(self: *Shard) void {
    const shard_allocator = self.allocator();
    var iter = self.map.iterator();
    while (iter.next()) |entry| {
        shard_allocator.free(entry.key_ptr.*);
        types.ztype_free(&entry.value_ptr.value, shard_allocator);
    }

    self.map.clearRetainingCapacity();
    self.expiring = 0;
    self.next_expiry = std.math.maxInt(i64);
    self.removals = 0;
    _ = self.shrinkMap();
}

fn classifyAllocation(self: *Shard, err: anyerror) anyerror {
    if (err == error.OutOfMemory and self.budget.limit.load(.monotonic) != 0)
        return error.MemoryLimitExceeded;
    return err;
}

pub fn deinit(self: *Shard) void {
    self.flush();
    self.map.deinit();
    self.pool.deinit();
    const status = self.heap.deinit();
    std.debug.assert(status == .ok);
}
