//! String-keyed map of protocol values that preserves insertion order.

const std = @import("std");
const context = @import("context.zig");
const ZType = @import("types.zig").ZType;

/// Keys and values are managed by the caller; the map owns only its own storage.
/// Hashing is keyed, so a client cannot choose keys that all collide.
pub const Map = struct {
    const Entries = std.array_hash_map.Custom([]const u8, ZType, KeyContext, true);

    pub const Iterator = Entries.Iterator;
    pub const GetOrPutResult = Entries.GetOrPutResult;

    allocator: std.mem.Allocator,
    entries: Entries = .empty,

    pub fn init(allocator: std.mem.Allocator) Map {
        return .{ .allocator = allocator };
    }

    /// Releases the backing storage and invalidates this map.
    pub fn deinit(self: *Map) void {
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    /// Makes room for `capacity` entries in total.
    pub fn ensureTotalCapacity(self: *Map, capacity: usize) std.mem.Allocator.Error!void {
        try self.entries.ensureTotalCapacity(self.allocator, capacity);
    }

    /// Stores a value; an existing equal key keeps its position and key bytes.
    pub fn put(self: *Map, key: []const u8, value: ZType) std.mem.Allocator.Error!void {
        try self.entries.put(self.allocator, key, value);
    }

    /// Finds or inserts a key. The caller must set the value of a new entry.
    pub fn getOrPut(self: *Map, key: []const u8) std.mem.Allocator.Error!GetOrPutResult {
        return self.entries.getOrPut(self.allocator, key);
    }

    pub fn get(self: Map, key: []const u8) ?ZType {
        return self.entries.get(key);
    }

    pub fn contains(self: Map, key: []const u8) bool {
        return self.entries.contains(key);
    }

    pub fn count(self: Map) usize {
        return self.entries.count();
    }

    /// Returns an iterator over the entries in insertion order.
    pub fn iterator(self: *const Map) Iterator {
        return self.entries.iterator();
    }
};

const KeyContext = struct {
    pub fn hash(_: KeyContext, key: []const u8) u32 {
        return @truncate(context.ztypeHash(.{ .str = key }));
    }

    pub fn eql(_: KeyContext, a: []const u8, b: []const u8, _: usize) bool {
        return std.mem.eql(u8, a, b);
    }
};
