//! Process-wide index of fibers and threads waiting on futex words, keyed by address.

const std = @import("std");
const Io = std.Io;

pub fn Table(comptime Backend: type, comptime Fiber: type) type {
    return struct {
        const Self = @This();

        /// One waiting fiber or thread. It lives in the stack frame of the waiting call.
        pub const Waiter = struct {
            sleeper: union(enum) {
                fiber: struct { backend: *Backend, fiber: *Fiber },

                /// The thread blocks while this word, private to the wait, is zero.
                /// It is accessed atomically.
                thread: u32,
            },

            address: *const u32,
            previous: ?*Waiter = null,
            next: ?*Waiter = null,

            /// Cleared by whoever takes the waiter out of its bucket.
            linked: bool = false,
        };

        /// Waiters of all addresses with the same hash, oldest first.
        pub const Bucket = struct {
            /// Protects the list. It is always acquired before a backend mutex, and
            /// a waiter's backend cannot be destroyed while it is held.
            mutex: Io.Mutex align(std.atomic.cache_line) = .init,
            head: ?*Waiter = null,
            tail: ?*Waiter = null,

            /// Caller holds the bucket mutex.
            pub fn append(self: *Bucket, waiter: *Waiter) void {
                waiter.previous = self.tail;
                waiter.next = null;
                waiter.linked = true;

                if (self.tail) |tail| {
                    tail.next = waiter;
                } else {
                    self.head = waiter;
                }

                self.tail = waiter;
            }

            /// Caller holds the bucket mutex.
            pub fn remove(self: *Bucket, waiter: *Waiter) void {
                if (waiter.previous) |previous| {
                    previous.next = waiter.next;
                } else {
                    self.head = waiter.next;
                }

                if (waiter.next) |next| {
                    next.previous = waiter.previous;
                } else {
                    self.tail = waiter.previous;
                }

                waiter.linked = false;
            }
        };

        const bucket_bits = 8;

        buckets: [1 << bucket_bits]Bucket = @splat(.{}),

        pub fn bucket(self: *Self, address: *const u32) *Bucket {
            const hash = @as(u64, @intFromPtr(address)) *% 0x9e3779b97f4a7c15;
            return &self.buckets[@intCast(hash >> (64 - bucket_bits))];
        }
    };
}
