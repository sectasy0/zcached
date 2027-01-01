const std = @import("std");

const snapshot = @import("../server/storage/snapshot.zig");
const Memory = @import("../server/storage/memory.zig");

const commands = @import("../server/processing/commands.zig");

const types = @import("../protocol/types.zig");

const Config = @import("../server/config.zig");
const Logger = @import("../server/logger.zig");
const activeTag = std.meta.activeTag;

pub const STRING: []const u8 = "Was wir wissen, ist ein Tropfen, was wir nicht wissen, ein Ozean.";
pub const SIMPLE_STRING: []const u8 = "simple string";

pub fn setup_array(allocator: std.mem.Allocator) !std.array_list.Managed(types.ZType) {
    var array = std.array_list.Managed(types.ZType).init(allocator);
    try array.append(.{ .str = STRING });
    try array.append(.{ .sstr = SIMPLE_STRING });
    try array.append(.{ .int = 47 });
    try array.append(.{ .float = 47.47 });
    try array.append(.{ .bool = false });
    try array.append(.{ .null = {} });

    return array;
}

pub fn setup_map(allocator: std.mem.Allocator) !types.ZType.Map {
    var map = types.ZType.Map.init(allocator);
    try map.put("test5", .{ .str = STRING });
    try map.put("test6", .{ .sstr = SIMPLE_STRING });
    try map.put("test1", .{ .int = 88 });
    try map.put("test2", .{ .float = 88.45 });
    try map.put("test3", .{ .bool = true });
    try map.put("test4", .{ .null = {} });

    return map;
}

pub fn setup_storage(storage: *Memory) !void {
    try storage.put("foo", .{ .int = 42 });
    try storage.put("foo2", .{ .float = 123.45 });
    try storage.put("foo3", .{ .bool = true });
    try storage.put("foo4", .{ .null = {} });
    try storage.put("foo5", .{ .sstr = SIMPLE_STRING });
    try storage.put("bar", .{ .str = STRING });
}

/// Checks two protocol values for deep equality, including element order and map keys.
pub fn expectEqualZTypes(first: types.ZType, second: types.ZType) !void {
    if (equalZTypes(first, second)) return;

    std.debug.print("values differ:\n  first: {any}\n  second: {any}\n", .{ first, second });

    return error.NotEqual;
}

/// Compares two values recursively. Only unordered sets and map entries ignore order.
fn equalZTypes(first: types.ZType, second: types.ZType) bool {
    if (activeTag(first) != activeTag(second)) return false;

    switch (first) {
        .array => |array| {
            if (array.items.len != second.array.items.len) return false;

            for (array.items, second.array.items) |fitem, sitem| {
                if (!equalZTypes(fitem, sitem)) return false;
            }

            return true;
        },
        .map => |map| {
            if (map.count() != second.map.count()) return false;

            var iter = map.iterator();
            while (iter.next()) |entry| {
                const other = second.map.get(entry.key_ptr.*) orelse return false;
                if (!equalZTypes(entry.value_ptr.*, other)) return false;
            }

            return true;
        },
        .set => |set| {
            if (set.count() != second.set.count()) return false;

            var fiter = set.iterator();
            var siter = second.set.iterator();
            while (fiter.next()) |fitem| {
                const sitem = siter.next() orelse return false;
                if (!equalZTypes(fitem.key_ptr.*, sitem.key_ptr.*)) return false;
            }

            return true;
        },
        .uset => |uset| {
            var other = second.uset;
            if (uset.count() != other.count()) return false;

            var iter = uset.iterator();
            while (iter.next()) |item| {
                if (!other.contains(item.*)) return false;
            }

            return true;
        },
        .str => return std.mem.eql(u8, first.str, second.str),
        .sstr => return std.mem.eql(u8, first.sstr, second.sstr),
        .int => return first.int == second.int,
        .float => return first.float == second.float,
        .bool => return first.bool == second.bool,
        .null => return true,
        .err => return std.mem.eql(u8, first.err.message, second.err.message),
    }
}

test "expectEqualZTypes compares array order" {
    var first = [_]types.ZType{ .{ .int = 1 }, .{ .int = 2 } };
    var second = [_]types.ZType{ .{ .int = 2 }, .{ .int = 1 } };
    const allocator = std.testing.allocator;
    const Array = types.ZType.Array;

    try expectEqualZTypes(
        .{ .array = Array.fromOwnedSlice(allocator, &first) },
        .{ .array = Array.fromOwnedSlice(allocator, &first) },
    );

    try std.testing.expect(!equalZTypes(
        .{ .array = Array.fromOwnedSlice(allocator, &first) },
        .{ .array = Array.fromOwnedSlice(allocator, &second) },
    ));
}

test "expectEqualZTypes compares map keys" {
    var first = types.ZType.Map.init(std.testing.allocator);
    defer first.deinit();

    try first.put("a", .{ .int = 1 });
    try first.put("b", .{ .int = 2 });

    var second = types.ZType.Map.init(std.testing.allocator);
    defer second.deinit();

    try second.put("a", .{ .int = 1 });
    try second.put("c", .{ .int = 2 });

    try expectEqualZTypes(.{ .map = first }, .{ .map = first });
    try std.testing.expect(!equalZTypes(.{ .map = first }, .{ .map = second }));
}

test "expectEqualZTypes compares set members" {
    var first = types.ZType.Set.init(std.testing.allocator);
    defer first.deinit();

    var second = types.ZType.Set.init(std.testing.allocator);
    defer second.deinit();

    var unordered = types.ZType.USet.init(std.testing.allocator);
    defer unordered.deinit();

    var reversed = types.ZType.USet.init(std.testing.allocator);
    defer reversed.deinit();

    for ([_]i64{ 1, 2 }, [_]i64{ 2, 1 }) |value, other| {
        try first.insert(.{ .int = value });
        try second.insert(.{ .int = other });
        try unordered.insert(.{ .int = value });
        try reversed.insert(.{ .int = other });
    }

    try expectEqualZTypes(.{ .set = first }, .{ .set = first });
    try std.testing.expect(!equalZTypes(.{ .set = first }, .{ .set = second }));
    try expectEqualZTypes(.{ .uset = unordered }, .{ .uset = reversed });
    try reversed.insert(.{ .int = 3 });
    try unordered.insert(.{ .int = 4 });
    try std.testing.expect(!equalZTypes(.{ .uset = unordered }, .{ .uset = reversed }));
}
