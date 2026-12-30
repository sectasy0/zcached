//! One stored key with its expiry and value.
//!
//! A node is a single allocation: this header, a payload that depends on the kind of
//! value, the key, and the bytes of a short string value. Maps therefore hold only a
//! pointer per slot, and reading a short string follows only that pointer.

const std = @import("std");
const types = @import("../../protocol/types.zig");

const Node = @This();

/// Unix milliseconds; zero means persistent.
expired_at: i64,
key_len: u32,
info: packed struct(u32) {
    kind: Kind,
    /// Length of a string value stored behind the key.
    value_len: u29 = 0,
},

const Kind = enum(u3) {
    /// Strings stored behind the key. They have no payload.
    str,
    sstr,
    /// Strings with an allocation of their own. The payload is a `[]u8`.
    long_str,
    long_sstr,
    /// The payload is an `i64`.
    int,
    /// Every other type. The payload is a `ZType`.
    other,
};

const alignment: std.mem.Alignment = .@"8";
/// Longer strings get their own allocation, so that only whole pages are rounded up.
const max_short = 32 * 1024;

comptime {
    std.debug.assert(@sizeOf(Node) == 16);
    std.debug.assert(@alignOf(types.ZType) <= alignment.toByteUnits());
}

/// Copies `stored_key` and `stored_value` into a new node.
pub fn create(allocator: std.mem.Allocator, stored_key: []const u8, stored_value: types.ZType, expired_at: i64) !*Node {
    const key_len = std.math.cast(u32, stored_key.len) orelse return error.OutOfMemory;
    const kind: Kind = switch (stored_value) {
        .str => |text| if (isShort(stored_key.len, text.len)) .str else .long_str,
        .sstr => |text| if (isShort(stored_key.len, text.len)) .sstr else .long_sstr,
        .int => .int,
        else => .other,
    };
    const text: []const u8 = switch (stored_value) {
        .str, .sstr => |bytes| bytes,
        else => "",
    };
    const value_len: u29 = switch (kind) {
        .str, .sstr => @intCast(text.len),
        else => 0,
    };

    const bytes = try allocator.alignedAlloc(u8, alignment, sizeFor(kind, stored_key.len, value_len));
    errdefer allocator.free(bytes);

    const self: *Node = @ptrCast(bytes.ptr);
    self.* = .{ .expired_at = expired_at, .key_len = key_len, .info = .{ .kind = kind, .value_len = value_len } };
    switch (kind) {
        .str, .sstr => @memcpy(self.shortText(), text),
        .long_str, .long_sstr => self.payload([]u8).* = try allocator.dupe(u8, text),
        .int => self.payload(i64).* = stored_value.int,
        .other => self.payload(types.ZType).* = try types.ztype_copy(stored_value, allocator),
    }
    @memcpy(@constCast(self.key()), stored_key);
    return self;
}

pub fn destroy(self: *Node, allocator: std.mem.Allocator) void {
    switch (self.info.kind) {
        .long_str, .long_sstr => allocator.free(self.payload([]u8).*),
        .other => types.ztype_free(self.payload(types.ZType), allocator),
        .str, .sstr, .int => {},
    }
    const bytes: [*]align(alignment.toByteUnits()) u8 = @ptrCast(@alignCast(self));
    allocator.free(bytes[0..sizeFor(self.info.kind, self.key_len, self.info.value_len)]);
}

pub fn key(self: *const Node) []const u8 {
    const bytes: [*]const u8 = @ptrCast(self);
    return bytes[@sizeOf(Node) + payloadSize(self.info.kind) ..][0..self.key_len];
}

/// Returns the value. What it points to belongs to the node.
pub fn value(self: *const Node) types.ZType {
    return switch (self.info.kind) {
        .str => .{ .str = self.shortText() },
        .sstr => .{ .sstr = self.shortText() },
        .long_str => .{ .str = self.payload([]u8).* },
        .long_sstr => .{ .sstr = self.payload([]u8).* },
        .int => .{ .int = self.payload(i64).* },
        .other => self.payload(types.ZType).*,
    };
}

/// Changes the value without allocating, which works for integers and for strings of
/// the same type and length. Returns whether the value was changed.
pub fn overwrite(self: *Node, new: types.ZType) bool {
    const incoming = switch (new) {
        .int => |number| {
            if (self.info.kind != .int) return false;
            self.payload(i64).* = number;
            return true;
        },
        .str, .sstr => |text| text,
        else => return false,
    };

    const simple = new == .sstr;
    const stored = switch (self.info.kind) {
        .str, .sstr => |kind| if ((kind == .sstr) == simple) self.shortText() else return false,
        .long_str, .long_sstr => |kind| if ((kind == .long_sstr) == simple) self.payload([]u8).* else return false,
        .int, .other => return false,
    };
    if (stored.len != incoming.len) return false;

    // The new value may be the stored one.
    @memmove(stored, incoming);
    return true;
}

pub fn isExpired(self: *const Node, now: i64) bool {
    return self.expired_at != 0 and self.expired_at <= now;
}

/// Whether storing the string behind the key takes no more memory than an allocation of
/// its own. The shard allocator rounds sizes up to powers of two.
fn isShort(key_len: usize, text_len: usize) bool {
    if (text_len > max_short or key_len > max_short) return false;
    const together = blockSize(sizeFor(.str, key_len, text_len));
    return together <= blockSize(sizeFor(.long_str, key_len, 0)) + blockSize(text_len);
}

fn blockSize(size: usize) usize {
    return std.math.ceilPowerOfTwoAssert(usize, @max(size, 64));
}

fn payloadSize(kind: Kind) usize {
    return switch (kind) {
        .str, .sstr => 0,
        .long_str, .long_sstr => @sizeOf([]u8),
        .int => @sizeOf(i64),
        .other => @sizeOf(types.ZType),
    };
}

fn sizeFor(kind: Kind, key_len: usize, value_len: usize) usize {
    return @sizeOf(Node) + payloadSize(kind) + key_len + value_len;
}

fn payload(self: *const Node, comptime T: type) *T {
    const bytes: [*]const u8 = @ptrCast(self);
    return @ptrCast(@alignCast(@constCast(bytes + @sizeOf(Node))));
}

fn shortText(self: *const Node) []u8 {
    const bytes: [*]u8 = @ptrCast(@constCast(self));
    return bytes[@sizeOf(Node) + self.key_len ..][0..self.info.value_len];
}
