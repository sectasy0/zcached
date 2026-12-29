//! Storage facade over the sharded in-memory fabric and snapshot persistence.
const std = @import("std");
const sync = @import("sync");
const types = @import("../../protocol/types.zig");
const snapshot = @import("snapshot.zig");
const Config = @import("../config.zig");
const Agent = @import("../background/agent.zig");
pub const Fabric = @import("fabric.zig");

const Memory = @This();

fabric: Fabric,
mutation_lock: sync.Mutex = .{},
allocator: std.mem.Allocator,
persister: *snapshot.Handler,
config: Config,

pub fn init(allocator: std.mem.Allocator, config: Config, persister: *snapshot.Handler) !Memory {
    var settings = config.memory;
    if (settings.limit == 0) settings.limit = config.max_memory;
    return .{
        .fabric = try Fabric.init(allocator, settings),
        .allocator = allocator,
        .config = config,
        .persister = persister,
    };
}

pub fn put(self: *Memory, key: []const u8, value: types.ZType) !void {
    return self.fabric.put(key, value);
}

pub fn putAll(self: *Memory, entries: []const types.ZType) !void {
    return self.fabric.putAll(entries);
}

pub const unixMillis = Fabric.unixMillis;

pub fn putExpiring(self: *Memory, key: []const u8, value: types.ZType, deadline: i64) !void {
    return self.fabric.putExpiring(key, value, deadline);
}

pub fn putAllIfAbsent(self: *Memory, entries: []const types.ZType) !bool {
    return self.fabric.putAllIfAbsent(entries);
}

pub fn expireAt(self: *Memory, key: []const u8, deadline: i64) bool {
    return self.fabric.expireAt(key, deadline);
}

pub fn persist(self: *Memory, key: []const u8) bool {
    return self.fabric.persist(key);
}

pub fn ttl(self: *Memory, key: []const u8) i64 {
    return self.fabric.ttl(key);
}

pub fn purgeExpired(self: *Memory) void {
    self.fabric.purgeExpired();
}

/// Returns a borrowed value; do not retain it across concurrent mutations.
pub fn get(self: *Memory, key: []const u8) !types.ZType {
    return self.fabric.get(key);
}

/// Returns an owned copy; free it with types.ztype_free using allocator.
pub fn getCopy(self: *Memory, key: []const u8, allocator: std.mem.Allocator) !types.ZType {
    return self.fabric.getCopy(key, allocator);
}

/// Returns null if absent, or an owned value copy; free result.value with
/// types.ztype_free using allocator.
pub fn getEx(self: *Memory, key: []const u8, action: Fabric.GetExAction, allocator: std.mem.Allocator) !?Fabric.GetExResult {
    return self.fabric.getEx(key, action, allocator);
}

pub fn increment(self: *Memory, key: []const u8, delta: i64) !Fabric.Update(i64) {
    return self.fabric.increment(key, delta);
}

pub fn append(self: *Memory, key: []const u8, suffix: []const u8) !Fabric.Update(usize) {
    return self.fabric.append(key, suffix);
}

/// Returns an owned value copy; free result.value with types.ztype_free using allocator.
pub fn getOrSet(self: *Memory, key: []const u8, fallback: types.ZType, allocator: std.mem.Allocator) !Fabric.GetOrSetResult {
    return self.fabric.getOrSet(key, fallback, allocator);
}

pub fn withValue(self: *Memory, key: []const u8, context: anytype, callback: anytype) !void {
    return self.fabric.withValue(key, context, callback);
}

pub fn valueSize(self: *Memory, key: []const u8) !usize {
    return self.fabric.valueSize(key);
}

pub fn delete(self: *Memory, key: []const u8) bool {
    return self.fabric.delete(key);
}

pub fn flush(self: *Memory) void {
    self.fabric.flush();
}

pub fn size(self: *Memory) i64 {
    return @intCast(self.fabric.size());
}

pub fn memoryUsed(self: *Memory) usize {
    return self.fabric.memoryUsed();
}

pub fn save(self: *Memory) !usize {
    return self.persister.save(&self.fabric);
}

pub fn saveAsync(self: *Memory, agent: *Agent) !void {
    return self.persister.saveAsync(agent, &self.fabric);
}

/// Unix time of the state in the newest saved or loaded snapshot.
pub fn lastSave(self: *const Memory) i64 {
    return self.persister.last_save.load(.monotonic);
}

pub fn isSaveInProgress(self: *Memory) bool {
    return self.persister.isSaveInProgress();
}

/// The returned list owns its buffer, but borrows the stored key bytes.
pub fn keys(self: *Memory) !types.ZType.Array {
    return self.fabric.keys(self.allocator);
}

/// Returns an owned list of owned keys. Free each key with types.ztype_free
/// using allocator, then call deinit on the list.
pub fn keysCopy(self: *Memory, allocator: std.mem.Allocator) !types.ZType.Array {
    return self.fabric.keysCopy(allocator);
}

pub fn rename(self: *Memory, key: []const u8, new_key: []const u8) !void {
    return self.fabric.rename(key, new_key);
}

pub fn copy(self: *Memory, source: []const u8, destination: []const u8, replace: bool) !void {
    return self.fabric.copy(source, destination, replace);
}

/// Holds all shard shared locks until the returned iterator is deinitialized.
pub fn iterator(self: *Memory) Fabric.Iterator {
    return self.fabric.iterator();
}

/// Like `iterator`, but includes entries whose deadline has already passed.
pub fn historicalIterator(self: *Memory) Fabric.Iterator {
    var result = self.fabric.iterator();
    result.now = 0;
    return result;
}

pub fn deinit(self: *Memory) void {
    self.fabric.deinit();
}
