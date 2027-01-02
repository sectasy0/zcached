//! Hashing and equality policies for protocol values stored in sets.

const std = @import("std");
const activeTag = std.meta.activeTag;

const ZType = @import("types.zig").ZType;

/// Selects whether set operations preserve insertion order.
const ContextType = enum {
    /// Use a context suitable for insertion-ordered sets.
    ordered,

    /// Use a context suitable for hash sets with arbitrary iteration order.
    unordered,
};

/// Returns the hash-map context matching the requested set ordering policy.
pub fn ZTypeContext(comptime ctype: anytype) type {
    switch (ctype) {
        .ordered => return ArrayContext,
        .unordered => return Context,
        else => @compileError("unsupported type"),
    }
}

/// Uses recursive content hashing for unordered protocol-value collections.
const Context = struct {
    /// Hashes a protocol value for use as a hash-map key.
    pub fn hash(_: Context, key: ZType) u64 {
        return ztypeHash(key);
    }

    /// Compares protocol values by their contents rather than their storage identity.
    pub fn eql(_: Context, a: ZType, b: ZType) bool {
        return ztypeEql(a, b);
    }
};

/// Adapts the recursive content policy to the ordered map's hash interface.
const ArrayContext = struct {
    /// Produces the truncated hash required by the ordered map implementation.
    pub fn hash(_: ArrayContext, key: ZType) u32 {
        return @truncate(ztypeHash(key));
    }

    /// Compares values by content; the map's index of the stored key is unused.
    pub fn eql(_: ArrayContext, a: ZType, b: ZType, _: usize) bool {
        return ztypeEql(a, b);
    }
};

/// Keyed, so that a client cannot choose set elements that all collide.
const Hasher = std.crypto.auth.siphash.SipHash64(1, 3);

/// Random bytes for the whole process. Chosen when the first value is hashed, so that
/// programs which use the client need no setup and no set can be older than the key.
var hash_key: [Hasher.key_length]u8 = undefined;
var hash_key_state: std.atomic.Value(HashKeyState) = .init(.missing);

const HashKeyState = enum(u8) { missing, choosing, ready };

fn hashKey() *const [Hasher.key_length]u8 {
    if (hash_key_state.load(.acquire) != .ready) {
        chooseHashKey();
    }

    return &hash_key;
}

/// Sets the key once. Other threads that need it at the same time wait.
fn chooseHashKey() void {
    @branchHint(.cold);

    const previous = hash_key_state.cmpxchgStrong(
        .missing,
        .choosing,
        .acquire,
        .acquire,
    );

    if (previous == null) {
        // Hash functions get no `std.Io`, and random bytes need none of its features.
        std.Io.Threaded.global_single_threaded.io().random(&hash_key);
        hash_key_state.store(.ready, .release);

        return;
    }

    while (hash_key_state.load(.acquire) != .ready) {
        std.atomic.spinLoopHint();
    }
}

/// Computes a recursive content hash. Maps and sets hash alike in any iteration order.
pub fn ztypeHash(value: ZType) u64 {
    var hasher: Hasher = .init(hashKey());
    hasher.update(&.{@backingInt(activeTag(value))});

    switch (value) {
        .str, .sstr => |text| hasher.update(text),
        .err => |client_error| hasher.update(client_error.message),
        .int => |number| hasher.update(std.mem.asBytes(&number)),
        .float => |number| hasher.update(std.mem.asBytes(&canonicalFloat(number))),
        .bool => |state| hasher.update(&.{@intFromBool(state)}),
        .null => {},
        .array => |array| for (array.items) |item| {
            hasher.update(std.mem.asBytes(&ztypeHash(item)));
        },
        .map => |map| {
            var sum: u64 = 0;
            var entries = map.iterator();
            while (entries.next()) |entry| {
                var pair: Hasher = .init(hashKey());
                pair.update(std.mem.asBytes(&ztypeHash(.{ .str = entry.key_ptr.* })));
                pair.update(std.mem.asBytes(&ztypeHash(entry.value_ptr.*)));
                sum +%= pair.finalInt();
            }

            hasher.update(std.mem.asBytes(&sum));
        },
        inline .set, .uset => |set| hasher.update(std.mem.asBytes(&set.content_hash)),
    }

    return hasher.finalInt();
}

/// Maps both zeros to one value and every NaN to another, matching `ztypeEql`.
fn canonicalFloat(value: f64) f64 {
    if (std.math.isNan(value)) return std.math.nan(f64);

    return if (value == 0) 0 else value;
}

/// Tests whether two tagged values have equal contents. Arrays compare in order;
/// maps and sets compare by lookup. NaN equals itself, so a set holds it once.
fn ztypeEql(a: ZType, b: ZType) bool {
    if (activeTag(a) != activeTag(b)) return false;

    switch (a) {
        inline .str, .sstr => |text, tag| return std.mem.eql(u8, text, @field(b, @tagName(tag))),
        .err => |client_error| return std.mem.eql(u8, client_error.message, b.err.message),
        .int => |number| return number == b.int,
        .float => |number| return number == b.float or
            (std.math.isNan(number) and std.math.isNan(b.float)),
        .bool => |state| return state == b.bool,
        .null => return true,
        .array => |array| {
            if (array.items.len != b.array.items.len) return false;

            for (array.items, b.array.items) |item, other| {
                if (!ztypeEql(item, other)) return false;
            }

            return true;
        },
        .map => |map| {
            if (map.count() != b.map.count()) return false;

            var entries = map.iterator();
            while (entries.next()) |entry| {
                const other = b.map.get(entry.key_ptr.*) orelse return false;
                if (!ztypeEql(entry.value_ptr.*, other)) return false;
            }

            return true;
        },
        .set => |set| {
            if (set.count() != b.set.count() or set.content_hash != b.set.content_hash) {
                return false;
            }

            for (set.hash_map.keys()) |item| {
                if (!b.set.hash_map.contains(item)) return false;
            }

            return true;
        },
        .uset => |set| {
            if (set.count() != b.uset.count() or set.content_hash != b.uset.content_hash) {
                return false;
            }

            var items = set.iterator();
            while (items.next()) |item| {
                if (!b.uset.hash_map.contains(item.*)) return false;
            }

            return true;
        },
    }
}
