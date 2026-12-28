//! A shard owns its map, lock, and independently managed heap.
const std = @import("std");
const sync = @import("sync");
const types = @import("../../protocol/types.zig");

const Shard = @This();
const PoolAllocator = @import("pool_allocator.zig").PoolAllocator;
const Heap = std.heap.DebugAllocator(.{
    .thread_safe = false,
    .enable_memory_limit = true,
});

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

pub const Map = std.StringHashMap(Entry);

map: Map,
lock: sync.RwLock = .{},
heap: Heap,
pool: PoolAllocator = undefined,
budget: *Budget,
expiring: usize = 0,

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
    self.map = Map.init(self.allocator());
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
    const owned_key = try shard_allocator.dupe(u8, key);
    errdefer shard_allocator.free(owned_key);

    try self.map.ensureUnusedCapacity(1);
    self.map.putAssumeCapacityNoClobber(owned_key, .{ .value = value, .expired_at = entry.expired_at });
    if (entry.expired_at != 0) self.expiring += 1;
}

pub fn setExpiry(self: *Shard, entry: *Entry, deadline: i64) void {
    if (entry.expired_at != 0) self.expiring -= 1;
    entry.expired_at = deadline;
    if (deadline != 0) self.expiring += 1;
}

/// Installs an already-owned key/value without allocating. Caller must reserve
/// capacity and hold the exclusive shard lock.
pub fn installOwned(self: *Shard, key: []u8, entry: Entry) void {
    if (self.map.fetchRemove(key)) |old_const| {
        var old = old_const;
        if (old.value.expired_at != 0) self.expiring -= 1;
        self.allocator().free(old.key);
        types.ztype_free(&old.value.value, self.allocator());
    }
    self.map.putAssumeCapacityNoClobber(key, entry);
    if (entry.expired_at != 0) self.expiring += 1;
}

/// Caller holds this shard's exclusive lock.
pub fn delete(self: *Shard, key: []const u8) bool {
    var entry = self.map.fetchRemove(key) orelse return false;
    if (entry.value.expired_at != 0) self.expiring -= 1;
    self.allocator().free(entry.key);
    types.ztype_free(&entry.value.value, self.allocator());
    return true;
}

pub fn purgeExpired(self: *Shard, now: i64) void {
    var iter = self.map.iterator();
    while (self.expiring != 0) {
        const entry = iter.next() orelse break;
        if (!entry.value_ptr.isExpired(now)) continue;
        self.allocator().free(entry.key_ptr.*);
        types.ztype_free(&entry.value_ptr.value, self.allocator());
        self.map.removeByPtr(entry.key_ptr);
        self.expiring -= 1;
    }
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
