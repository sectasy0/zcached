//! Bounded accounting of failed authentication attempts.

const std = @import("std");
const runtime_io = @import("runtime_io");
const AuthConfig = @import("config.zig").AuthConfig;
const Address = @import("network/address.zig").Address;

/// Failures within one rate window and the block they caused.
/// Times are monotonic milliseconds.
pub const Failures = struct {
    count: u16 = 0,
    window_started: i64 = 0,
    blocked_until: i64 = 0,

    pub fn isBlocked(self: Failures, now: i64) bool {
        return self.blocked_until > now;
    }

    pub fn record(self: *Failures, now: i64, policy: AuthConfig) void {
        if (self.count == 0 or now - self.window_started > policy.rate_window_ms) {
            self.* = .{ .window_started = now };
        }

        self.count +|= 1;

        if (policy.max_attempts != 0 and self.count >= policy.max_attempts) {
            self.blocked_until = now + @as(i64, policy.rate_block_ms);
        }
    }
};

/// Failures per source address in a fixed-size table. When the slots available
/// to an address are taken, the one that matters least is reused.
pub const Sources = struct {
    const ways = 4;
    const groups = 256;

    /// An IPv4 address in IPv6-mapped form, or an IPv6 /64 prefix, because one
    /// host commonly controls a whole /64.
    const Key = [16]u8;

    /// Keyed, so that a client cannot choose addresses that push each other, or the block
    /// of another client, out of the table.
    const Hasher = std.crypto.auth.siphash.SipHash64(1, 3);

    const Slot = struct {
        key: Key = @splat(0),
        failures: Failures = .{},
    };

    hash_key: [Hasher.key_length]u8,
    slots: [groups][ways]Slot,

    /// Works in place, because the table is large for the stack.
    pub fn init(self: *Sources) void {
        runtime_io.get().random(&self.hash_key);
        self.slots = @splat(@splat(.{}));
    }

    fn keyOf(address: Address) Key {
        var key: Key = @splat(0);
        switch (address.unmapped().ip) {
            .ip4 => |ip4| {
                key[10..12].* = @splat(0xff);
                key[12..16].* = ip4.bytes;
            },
            .ip6 => |ip6| key[0..8].* = ip6.bytes[0..8].*,
        }

        return key;
    }

    fn groupOf(self: *Sources, key: *const Key) *[ways]Slot {
        return &self.slots[Hasher.toInt(key, &self.hash_key) % groups];
    }

    pub fn isBlocked(self: *Sources, address: Address, now: i64) bool {
        const key = keyOf(address);
        for (self.groupOf(&key)) |*slot| {
            if (std.mem.eql(u8, &slot.key, &key)) return slot.failures.isBlocked(now);
        }

        return false;
    }

    pub fn record(self: *Sources, address: Address, now: i64, policy: AuthConfig) void {
        const key = keyOf(address);
        const group = self.groupOf(&key);
        const slot = for (group) |*slot| {
            if (std.mem.eql(u8, &slot.key, &key)) break slot;
        } else blk: {
            var oldest = &group[0];
            for (group[1..]) |*candidate| {
                if (lastRelevant(candidate.failures) < lastRelevant(oldest.failures)) {
                    oldest = candidate;
                }
            }

            oldest.* = .{ .key = key };

            break :blk oldest;
        };

        slot.failures.record(now, policy);
    }

    fn lastRelevant(failures: Failures) i64 {
        return @max(failures.window_started, failures.blocked_until);
    }
};
