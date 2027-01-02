//! A shard owns its map, lock, and independently managed heap.

const std = @import("std");
const sync = @import("sync");
const types = @import("../../protocol/types.zig");
pub const Node = @import("node.zig");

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

/// Keyed, so that a client cannot choose keys that all collide. Faster hashes do not
/// prevent that: keys exist whose Wyhash is the same for every seed.
const Hasher = std.crypto.auth.siphash.SipHash64(1, 3);

/// Random bytes that make the hashes of a store unpredictable.
pub const HashKey = [Hasher.key_length]u8;

/// A stored key with its hash, which selects both the shard and the slot in its map.
pub const Key = struct {
    bytes: []const u8,
    hash: u64,

    pub fn init(bytes: []const u8, hash_key: *const HashKey) Key {
        return .{ .bytes = bytes, .hash = Hasher.toInt(bytes, hash_key) };
    }

    /// Lets hash maps use the hash that is already known.
    pub const Context = struct {
        pub fn hash(_: Context, key: Key) u64 {
            return key.hash;
        }

        pub fn eql(_: Context, a: Key, b: Key) bool {
            return std.mem.eql(u8, a.bytes, b.bytes);
        }
    };
};

/// Nodes by key. A slot takes only a pointer, because up to 60% of the slots are empty.
pub const Map = struct {
    allocator: std.mem.Allocator,
    hash_key: HashKey,
    nodes: Nodes = .empty,

    /// Length of all keys together.
    key_bytes: usize = 0,

    const Nodes = std.HashMapUnmanaged(
        *Node,
        void,
        NodeContext,
        std.hash_map.default_max_load_percentage,
    );

    const NodeContext = struct {
        hash_key: *const HashKey,

        pub fn hash(self: NodeContext, node: *Node) u64 {
            return Key.init(node.key(), self.hash_key).hash;
        }

        pub fn eql(_: NodeContext, a: *Node, b: *Node) bool {
            return std.mem.eql(u8, a.key(), b.key());
        }
    };

    /// Finds nodes by their key.
    const Lookup = struct {
        pub fn hash(_: Lookup, key: Key) u64 {
            return key.hash;
        }

        pub fn eql(_: Lookup, key: Key, node: *Node) bool {
            return std.mem.eql(u8, key.bytes, node.key());
        }
    };

    pub const Iterator = struct {
        inner: Nodes.KeyIterator,

        pub fn next(self: *Iterator) ?*Node {
            return (self.inner.next() orelse return null).*;
        }
    };

    fn nodeContext(self: *const Map) NodeContext {
        return .{ .hash_key = &self.hash_key };
    }

    pub fn deinit(self: *Map) void {
        self.nodes.deinit(self.allocator);
    }

    pub fn count(self: *const Map) u32 {
        return self.nodes.count();
    }

    pub fn capacity(self: *const Map) u32 {
        return self.nodes.capacity();
    }

    pub fn iterator(self: *const Map) Iterator {
        return .{ .inner = self.nodes.keyIterator() };
    }

    /// The node stays valid until the key is removed or gets another value.
    pub fn find(self: *const Map, key: Key) ?*Node {
        return self.nodes.getKeyAdapted(key, Lookup{});
    }

    pub fn get(self: *const Map, key: Key) ?Entry {
        const node = self.find(key) orelse return null;
        return .{ .value = node.value(), .expired_at = node.expired_at };
    }

    pub fn contains(self: *const Map, key: Key) bool {
        return self.find(key) != null;
    }

    pub fn ensureUnusedCapacity(self: *Map, additional: u32) !void {
        try self.nodes.ensureUnusedCapacityContext(self.allocator, additional, self.nodeContext());
    }

    /// Returns the slot that points to the node of `key`.
    fn slot(self: *const Map, key: Key) ?**Node {
        return self.nodes.getKeyPtrAdapted(key, Lookup{});
    }

    /// Adds the node of an absent key in reserved capacity.
    fn insertAssumeCapacity(self: *Map, key: Key, node: *Node) void {
        const entry = self.nodes.getOrPutAssumeCapacityAdapted(key, Lookup{});
        std.debug.assert(!entry.found_existing);

        entry.key_ptr.* = node;
        self.key_bytes += key.bytes.len;
    }

    /// Empties a slot. The caller destroys the node afterwards.
    fn remove(self: *Map, used: **Node) void {
        self.key_bytes -= used.*.key().len;
        self.nodes.removeByPtr(used);
    }

    fn clear(self: *Map) void {
        self.nodes.clearRetainingCapacity();
        self.key_bytes = 0;
    }

    fn rehash(self: *Map) void {
        self.nodes.rehash(self.nodeContext());
    }
};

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
    hash_key: HashKey,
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

    self.map = .{ .allocator = self.allocator(), .hash_key = hash_key };
    errdefer self.map.deinit();

    try self.map.ensureUnusedCapacity(capacity);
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
    if (result == null) {
        self.budget.release(len);
    }

    return result;
}

fn resize(
    context: *anyopaque,
    memory: []u8,
    alignment: std.mem.Alignment,
    new_len: usize,
    ret_addr: usize,
) bool {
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

fn remap(
    context: *anyopaque,
    memory: []u8,
    alignment: std.mem.Alignment,
    new_len: usize,
    ret_addr: usize,
) ?[*]u8 {
    const self: *Shard = @ptrCast(@alignCast(context));
    if (new_len <= memory.len) {
        const result = self.pool.allocator().rawRemap(memory, alignment, new_len, ret_addr);
        if (result != null) {
            self.budget.release(memory.len - new_len);
        }

        return result;
    }

    if (!self.budget.reserve(new_len - memory.len)) return null;

    const result = self.pool.allocator().rawRemap(memory, alignment, new_len, ret_addr);
    if (result == null) {
        self.budget.release(new_len - memory.len);
    }

    return result;
}

fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    const self: *Shard = @ptrCast(@alignCast(context));
    self.pool.allocator().rawFree(memory, alignment, ret_addr);
    self.budget.release(memory.len);
}

pub fn put(self: *Shard, key: Key, entry: Entry) !void {
    if (entry.value == .err) return error.InvalidValue;

    const slot = self.map.slot(key);
    if (slot) |stored| {
        if (stored.*.overwrite(entry.value)) {
            self.setExpiry(stored.*, entry.expired_at);
            return;
        }
    }

    const node = Node.create(
        self.allocator(),
        key.bytes,
        entry.value,
        entry.expired_at,
    ) catch |err| return classifyAllocation(self, err);

    if (slot) |stored| {
        self.replace(stored, node);
        return;
    }

    errdefer node.destroy(self.allocator());

    self.map.ensureUnusedCapacity(1) catch |err| return classifyAllocation(self, err);
    self.map.insertAssumeCapacity(key, node);
    self.trackExpiry(entry.expired_at);
}

/// Appends to a string without creating another node. Returns false if that is not
/// possible; the caller must then store the whole new value.
pub fn append(self: *Shard, node: *Node, suffix: []const u8) !bool {
    return node.append(self.allocator(), suffix) catch |err| classifyAllocation(self, err);
}

fn replace(self: *Shard, slot: **Node, node: *Node) void {
    const old = slot.*;
    slot.* = node;

    if (old.expired_at != 0) {
        self.expiring -= 1;
    }

    self.trackExpiry(node.expired_at);
    old.destroy(self.allocator());
}

fn trackExpiry(self: *Shard, deadline: i64) void {
    if (deadline == 0) return;

    self.expiring += 1;
    self.next_expiry = @min(self.next_expiry, deadline);
}

pub fn setExpiry(self: *Shard, node: *Node, deadline: i64) void {
    if (node.expired_at != 0) {
        self.expiring -= 1;
    }

    node.expired_at = deadline;
    self.trackExpiry(deadline);
}

/// Installs a node created with this shard's allocator. Does not allocate: the caller
/// must reserve capacity for a new key, and hold the exclusive shard lock.
pub fn install(self: *Shard, key: Key, node: *Node) void {
    if (self.map.slot(key)) |slot| {
        self.replace(slot, node);
        return;
    }

    self.map.insertAssumeCapacity(key, node);
    self.trackExpiry(node.expired_at);
}

/// Caller holds this shard's exclusive lock. Invalidates the node of `key`.
pub fn delete(self: *Shard, key: Key) bool {
    const slot = self.map.slot(key) orelse return false;
    const node = slot.*;
    self.map.remove(slot);

    if (node.expired_at != 0) {
        self.expiring -= 1;
    }

    node.destroy(self.allocator());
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
    var slots = self.map.nodes.keyIterator();
    while (remaining != 0) {
        const slot = slots.next() orelse break;
        const node = slot.*;
        if (node.expired_at == 0) continue;

        remaining -= 1;

        if (node.expired_at > now) {
            next_expiry = @min(next_expiry, node.expired_at);
            continue;
        }

        self.map.remove(slot);
        node.destroy(self.allocator());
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

    if (!self.shrinkMap()) {
        self.map.rehash();
    }
}

/// Moves the entries to a smaller map if they occupy little of the current one.
/// Caller holds this shard's exclusive lock.
pub fn shrinkMap(self: *Shard) bool {
    // Leaves room to double, so that alternating growth and removal does not resize.
    const wanted = @max(self.map.count() *| 2, self.initial_capacity);
    const slots = @as(u64, wanted) * 100 / std.hash_map.default_max_load_percentage + 1;
    if (std.math.ceilPowerOfTwoAssert(u64, slots) * 2 > self.map.capacity()) return false;

    var smaller: Map = .{ .allocator = self.map.allocator, .hash_key = self.map.hash_key };
    smaller.ensureUnusedCapacity(wanted) catch return false;

    var iter = self.map.iterator();
    while (iter.next()) |node| {
        smaller.insertAssumeCapacity(.init(node.key(), &smaller.hash_key), node);
    }

    self.map.deinit();
    self.map = smaller;

    return true;
}

/// Caller holds this shard's exclusive lock.
pub fn flush(self: *Shard) void {
    const shard_allocator = self.allocator();
    var iter = self.map.iterator();
    while (iter.next()) |node| {
        node.destroy(shard_allocator);
    }

    self.map.clear();
    self.expiring = 0;
    self.next_expiry = std.math.maxInt(i64);
    self.removals = 0;
    _ = self.shrinkMap();
}

fn classifyAllocation(self: *Shard, err: anyerror) anyerror {
    if (err == error.OutOfMemory and self.budget.limit.load(.monotonic) != 0) {
        return error.MemoryLimitExceeded;
    }

    return err;
}

pub fn deinit(self: *Shard) void {
    self.flush();
    self.map.deinit();
    self.pool.deinit();

    const status = self.heap.deinit();
    std.debug.assert(status == .ok);
}
