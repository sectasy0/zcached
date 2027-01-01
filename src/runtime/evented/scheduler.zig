//! Ready queue, timers, and waiters of the fibers of one evented backend.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const Io = std.Io;
const Reactor = @import("../reactor.zig");
const StackPool = @import("stack_pool.zig");

pub fn State(comptime Fiber: type, comptime Key: type) type {
    return struct {
        const Self = @This();
        const Waiters = struct { head: *Fiber, tail: *Fiber };

        ready_head: ?*Fiber = null,
        ready_tail: ?*Fiber = null,
        fibers: ?*Fiber = null,
        socket_waiters: std.AutoHashMapUnmanaged(Key, Waiters) = .empty,
        future_waiters: std.AutoHashMapUnmanaged(*Fiber, Waiters) = .empty,
        group_waiters: std.AutoHashMapUnmanaged(*Io.Group, Waiters) = .empty,
        group_members: std.AutoHashMapUnmanaged(*Io.Group, Waiters) = .empty,
        deadlines: std.ArrayListUnmanaged(*Fiber) = .empty,
        stack_pool: StackPool.PoolAllocator = .{},
        current: *Fiber = undefined,
        wake_pipe: if (builtin.os.tag == .windows) void else [2]posix.fd_t,

        pub fn init(
            self: *Self,
            main_fiber: *Fiber,
            wake_pipe: if (builtin.os.tag == .windows) void else [2]posix.fd_t,
        ) void {
            self.* = .{ .current = main_fiber, .wake_pipe = wake_pipe };
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            std.debug.assert(self.ready_head == null);
            std.debug.assert(self.fibers == null);
            std.debug.assert(self.socket_waiters.count() == 0);
            std.debug.assert(self.future_waiters.count() == 0);
            std.debug.assert(self.group_waiters.count() == 0);
            std.debug.assert(self.group_members.count() == 0);
            std.debug.assert(self.deadlines.items.len == 0);

            self.socket_waiters.deinit(allocator);
            self.future_waiters.deinit(allocator);
            self.group_waiters.deinit(allocator);
            self.group_members.deinit(allocator);
            self.deadlines.deinit(allocator);

            self.stack_pool.deinit();
        }

        /// Caller holds the backend mutex.
        pub fn acquireStack(self: *Self) ![]align(16) u8 {
            return self.stack_pool.acquire();
        }

        /// Caller holds the backend mutex.
        pub fn releaseStack(self: *Self, stack: []align(16) u8) void {
            self.stack_pool.release(stack);
        }

        /// Caller holds the backend mutex.
        pub fn setStackPoolCapacity(self: *Self, capacity: usize) void {
            self.stack_pool.setCapacity(capacity);
        }

        /// Caller holds the backend mutex.
        pub fn setStackPoolSize(self: *Self, stack_size: usize) !void {
            try self.stack_pool.setStackSize(stack_size);
        }

        pub fn enqueue(self: *Self, fiber: *Fiber) void {
            if (fiber.queued or fiber.done) return;

            fiber.parked = false;
            fiber.queued = true;
            fiber.ready_next = null;
            if (self.ready_tail) |tail| {
                tail.ready_next = fiber;
            } else {
                self.ready_head = fiber;
            }

            self.ready_tail = fiber;
        }

        pub fn unlink(self: *Self, fiber: *Fiber) void {
            var link = &self.fibers;
            while (link.* != fiber) {
                link = &link.*.?.next;
            }

            link.* = fiber.next;
        }

        pub fn destroy(self: *Self, allocator: std.mem.Allocator, fiber: *Fiber) void {
            if (fiber.stack) |stack| {
                self.releaseStack(stack);
            }

            allocator.free(fiber.arguments.?);
            allocator.free(fiber.result.?);
            allocator.destroy(fiber);
        }

        pub fn addSocketWaiter(
            self: *Self,
            allocator: std.mem.Allocator,
            fiber: *Fiber,
            key: Key,
        ) void {
            self.socket_waiters.ensureUnusedCapacity(
                allocator,
                1,
            ) catch @panic("socket waiter registration failed");

            fiber.socket_wait_next = null;
            if (self.socket_waiters.getPtr(key)) |waiters| {
                waiters.tail.socket_wait_next = fiber;
                waiters.tail = fiber;
            } else {
                self.socket_waiters.putAssumeCapacity(key, .{ .head = fiber, .tail = fiber });
            }
        }

        pub fn removeSocketWaiter(self: *Self, fiber: *Fiber, key: Key) void {
            const waiters = self.socket_waiters.getPtr(key) orelse return;
            var previous: ?*Fiber = null;
            var candidate: ?*Fiber = waiters.head;
            while (candidate) |current| : (candidate = current.socket_wait_next) {
                if (current != fiber) {
                    previous = current;
                    continue;
                }

                if (waiters.head == fiber and waiters.tail == fiber) {
                    _ = self.socket_waiters.remove(key);
                    fiber.socket_wait_next = null;

                    return;
                }

                if (previous) |prior| {
                    prior.socket_wait_next = fiber.socket_wait_next;
                } else {
                    waiters.head = fiber.socket_wait_next.?;
                }

                if (waiters.tail == fiber) {
                    waiters.tail = previous.?;
                }

                fiber.socket_wait_next = null;

                return;
            }
        }

        pub fn wakeSocket(self: *Self, key: Key) void {
            const removed = self.socket_waiters.fetchRemove(key) orelse return;
            var candidate: ?*Fiber = removed.value.head;
            while (candidate) |fiber| {
                candidate = fiber.socket_wait_next;
                fiber.socket_wait_next = null;
                fiber.wait = .none;
                self.enqueue(fiber);
            }
        }

        pub fn addFutureWaiter(
            self: *Self,
            allocator: std.mem.Allocator,
            fiber: *Fiber,
            future: *Fiber,
        ) void {
            self.future_waiters.ensureUnusedCapacity(
                allocator,
                1,
            ) catch @panic("future waiter registration failed");

            fiber.future_wait_next = null;
            if (self.future_waiters.getPtr(future)) |waiters| {
                waiters.tail.future_wait_next = fiber;
                waiters.tail = fiber;
            } else {
                self.future_waiters.putAssumeCapacity(future, .{ .head = fiber, .tail = fiber });
            }
        }

        pub fn removeFutureWaiter(self: *Self, fiber: *Fiber, future: *Fiber) void {
            self.removeWaiter(fiber, future, &self.future_waiters, "future_wait_next");
        }

        pub fn wakeFuture(self: *Self, future: *Fiber) void {
            const removed = self.future_waiters.fetchRemove(future) orelse return;
            var candidate: ?*Fiber = removed.value.head;
            while (candidate) |fiber| {
                candidate = fiber.future_wait_next;
                fiber.future_wait_next = null;
                self.enqueue(fiber);
            }
        }

        pub fn addGroupWaiter(
            self: *Self,
            allocator: std.mem.Allocator,
            fiber: *Fiber,
            group: *Io.Group,
        ) void {
            self.group_waiters.ensureUnusedCapacity(
                allocator,
                1,
            ) catch @panic("group waiter registration failed");

            fiber.group_wait_next = null;
            if (self.group_waiters.getPtr(group)) |waiters| {
                waiters.tail.group_wait_next = fiber;
                waiters.tail = fiber;
            } else {
                self.group_waiters.putAssumeCapacity(group, .{ .head = fiber, .tail = fiber });
            }
        }

        pub fn removeGroupWaiter(self: *Self, fiber: *Fiber, group: *Io.Group) void {
            self.removeWaiter(fiber, group, &self.group_waiters, "group_wait_next");
        }

        pub fn wakeGroup(self: *Self, group: *Io.Group) void {
            const removed = self.group_waiters.fetchRemove(group) orelse return;
            var candidate: ?*Fiber = removed.value.head;
            while (candidate) |fiber| {
                candidate = fiber.group_wait_next;
                fiber.group_wait_next = null;
                self.enqueue(fiber);
            }
        }

        pub fn addGroupMember(
            self: *Self,
            allocator: std.mem.Allocator,
            fiber: *Fiber,
            group: *Io.Group,
        ) !void {
            try self.group_members.ensureUnusedCapacity(allocator, 1);
            fiber.group_member_next = null;
            if (self.group_members.getPtr(group)) |members| {
                members.tail.group_member_next = fiber;
                members.tail = fiber;
            } else {
                self.group_members.putAssumeCapacity(group, .{ .head = fiber, .tail = fiber });
            }
        }

        pub fn removeGroupMember(self: *Self, fiber: *Fiber, group: *Io.Group) void {
            self.removeWaiter(fiber, group, &self.group_members, "group_member_next");
        }

        pub fn groupMembers(self: *const Self, group: *Io.Group) ?*Fiber {
            return if (self.group_members.get(group)) |members| members.head else null;
        }

        fn removeWaiter(
            self: *Self,
            fiber: *Fiber,
            key: anytype,
            map: anytype,
            comptime next_field: []const u8,
        ) void {
            _ = self;

            const waiters = map.getPtr(key) orelse return;
            var previous: ?*Fiber = null;
            var candidate: ?*Fiber = waiters.head;
            while (candidate) |current| : (candidate = @field(current, next_field)) {
                if (current != fiber) {
                    previous = current;
                    continue;
                }

                if (waiters.head == fiber and waiters.tail == fiber) {
                    _ = map.remove(key);
                    @field(fiber, next_field) = null;

                    return;
                }

                if (previous) |prior| {
                    @field(prior, next_field) = @field(fiber, next_field);
                } else {
                    waiters.head = @field(fiber, next_field).?;
                }

                if (waiters.tail == fiber) {
                    waiters.tail = previous.?;
                }

                @field(fiber, next_field) = null;

                return;
            }
        }

        fn before(left: *Fiber, right: *Fiber) bool {
            return left.deadline.?.raw.nanoseconds < right.deadline.?.raw.nanoseconds;
        }

        fn siftUp(self: *Self, start: usize) void {
            var index = start;
            while (index != 0) {
                const parent = (index - 1) / 2;
                if (!before(self.deadlines.items[index], self.deadlines.items[parent])) break;

                std.mem.swap(*Fiber, &self.deadlines.items[index], &self.deadlines.items[parent]);
                self.deadlines.items[index].deadline_index = index;
                self.deadlines.items[parent].deadline_index = parent;
                index = parent;
            }
        }

        fn siftDown(self: *Self, start: usize) void {
            var index = start;
            while (true) {
                var smallest = index;
                const left = index * 2 + 1;
                const right = left + 1;

                if (left < self.deadlines.items.len and
                    before(self.deadlines.items[left], self.deadlines.items[smallest]))
                {
                    smallest = left;
                }

                if (right < self.deadlines.items.len and
                    before(self.deadlines.items[right], self.deadlines.items[smallest]))
                {
                    smallest = right;
                }

                if (smallest == index) return;

                std.mem.swap(*Fiber, &self.deadlines.items[index], &self.deadlines.items[smallest]);
                self.deadlines.items[index].deadline_index = index;
                self.deadlines.items[smallest].deadline_index = smallest;
                index = smallest;
            }
        }

        pub fn addDeadline(self: *Self, allocator: std.mem.Allocator, fiber: *Fiber) void {
            std.debug.assert(fiber.deadline_index == null);

            self.deadlines.ensureUnusedCapacity(
                allocator,
                1,
            ) catch @panic("deadline registration failed");

            fiber.deadline_index = self.deadlines.items.len;
            self.deadlines.appendAssumeCapacity(fiber);
            self.siftUp(fiber.deadline_index.?);
        }

        pub fn removeDeadline(self: *Self, fiber: *Fiber) void {
            const index = fiber.deadline_index orelse return;
            const removed = self.deadlines.swapRemove(index);
            std.debug.assert(removed == fiber);
            fiber.deadline_index = null;
            if (index == self.deadlines.items.len) return;

            self.deadlines.items[index].deadline_index = index;

            if (index != 0 and
                before(self.deadlines.items[index], self.deadlines.items[(index - 1) / 2]))
            {
                self.siftUp(index);
            } else {
                self.siftDown(index);
            }
        }

        /// Makes fibers with a passed deadline ready. Returns the nanoseconds until the
        /// next deadline, or null without one.
        pub fn wakeExpired(self: *Self, io: Io) ?u64 {
            if (self.deadlines.items.len == 0) return null;

            var clock = self.deadlines.items[0].deadline.?.clock;
            var now = clock.now(io);
            while (self.deadlines.items.len != 0) {
                const fiber = self.deadlines.items[0];
                const deadline = fiber.deadline.?;
                if (deadline.clock != clock) {
                    clock = deadline.clock;
                    now = clock.now(io);
                }

                const remaining = now.durationTo(deadline.raw).nanoseconds;
                if (remaining > 0) return @intCast(@min(remaining, std.math.maxInt(u64)));

                self.removeDeadline(fiber);
                self.enqueue(fiber);
            }

            return null;
        }
    };
}

pub fn allocateStack() ![]align(16) u8 {
    return StackPool.allocateStack(4 * 1024 * 1024);
}

pub fn freeStack(stack: []align(16) u8) void {
    StackPool.freeStack(stack);
}

pub fn enqueue(self: anytype, fiber: anytype) void {
    self.scheduler.enqueue(fiber);
}

pub fn yieldReady(self: anytype) void {
    self.mutex.lock();
    enqueue(self, self.scheduler.current);
    self.mutex.unlock();
    self.switchToScheduler();
}

pub fn checkCancel(self: anytype) Io.Cancelable!void {
    return self.checkCancelScheduler();
}

pub fn parkSocket(self: anytype, key: Reactor.Key, timeout: Io.Timeout) anyerror!void {
    return self.parkSchedulerSocket(key, timeout);
}

/// Marks the active fiber as parked, so that a wakeup, its deadline, or cancellation
/// can enqueue it. The caller holds the backend mutex and then switches to the scheduler.
pub fn beginPark(
    self: anytype,
    fiber: anytype,
    wait: anytype,
    timeout: Io.Timeout,
    cancelable: bool,
) void {
    fiber.wait = wait;
    fiber.deadline = timeout.toTimestamp(self.blocking.io());
    if (fiber.deadline != null) {
        self.scheduler.addDeadline(self.allocator, fiber);
    }

    fiber.cancelable = cancelable;
    fiber.parked = true;
}

/// Clears the wait state of a resumed fiber. The caller holds the backend mutex.
pub fn endPark(self: anytype, fiber: anytype) void {
    self.scheduler.removeDeadline(fiber);
    fiber.wait = .none;
    fiber.deadline = null;
}

/// Whether `deadline` has passed. Durations must have been converted to a deadline.
pub fn expired(self: anytype, deadline: Io.Timeout) bool {
    return switch (deadline) {
        .none => false,
        .deadline => |timestamp| timestamp.durationFromNow(self.io()).raw.nanoseconds <= 0,
        .duration => unreachable,
    };
}

pub fn park(
    self: anytype,
    wait: anytype,
    timeout: Io.Timeout,
    cancelable: bool,
    comptime socket_wait: bool,
) if (socket_wait) anyerror!void else Io.Cancelable!void {
    const fiber = self.active().?;

    if (cancelable) {
        try checkCancel(self);
    }

    self.mutex.lock();

    if (cancelable and fiber.cancel_requested and fiber.protection == .unblocked) {
        fiber.cancel_requested = false;
        self.mutex.unlock();

        return error.Canceled;
    }

    if (wait == .socket) {
        self.scheduler.addSocketWaiter(self.allocator, fiber, wait.socket);

        self.reactor.arm(wait.socket) catch |err| {
            self.scheduler.removeSocketWaiter(fiber, wait.socket);
            self.mutex.unlock();
            if (socket_wait) return err;

            unreachable;
        };
    }

    beginPark(self, fiber, wait, timeout, cancelable);
    self.mutex.unlock();
    self.switchToScheduler();
    self.mutex.lock();

    // Readiness has already ended the registration and cleared the wait.
    const registered = fiber.wait == .socket;
    endPark(self, fiber);

    if (wait == .socket and registered) {
        self.scheduler.removeSocketWaiter(fiber, wait.socket);

        if (!self.scheduler.socket_waiters.contains(wait.socket)) {
            self.reactor.disarm(wait.socket) catch |err| {
                std.log.err("socket readiness cancellation failed: {s}", .{@errorName(err)});
                @panic("socket readiness cancellation failed");
            };
        }
    }

    self.mutex.unlock();

    if (cancelable) {
        try checkCancel(self);
    }
}

pub fn run(self: anytype) noreturn {
    var ready_runs: usize = 0;
    while (true) {
        self.mutex.lock();

        if (self.finished) |fiber| {
            self.finished = null;
            self.scheduler.releaseStack(fiber.stack.?);
            fiber.stack = null;
            fiber.done = true;

            if (fiber.group) |group| {
                group.state -= 2;
                if (group.state < 2) {
                    group.state = 0;
                    group.token.store(null, .release);
                }
            }

            self.scheduler.wakeFuture(fiber);

            if (fiber.group) |group| {
                self.scheduler.removeGroupMember(fiber, group);

                if (group.token.load(.acquire) == null) {
                    self.scheduler.wakeGroup(group);
                }
            }

            if (self.main_fiber.parked and
                self.main_fiber.wait == .future and
                self.main_fiber.wait.future == fiber)
            {
                enqueue(self, &self.main_fiber);
            }

            self.condition.broadcast();

            if (fiber.group != null) {
                self.scheduler.unlink(fiber);
                self.scheduler.destroy(self.allocator, fiber);
            }
        }

        if (self.scheduler.ready_head == null or ready_runs >= 32) {
            ready_runs = 0;

            const remaining = self.scheduler.wakeExpired(self.blocking.io());
            const timeout = if (self.scheduler.ready_head != null) 0 else remaining;
            self.mutex.unlock();

            var events: [64]Reactor.Key = undefined;
            const count = self.reactor.waitBusy(&events, timeout, self.busy_poll_ns) catch |err| {
                std.log.err("reactor wait failed: {s}", .{@errorName(err)});
                @panic("reactor wait failed");
            };

            self.mutex.lock();

            for (events[0..count]) |key| {
                if (!self.consumeWake(key)) {
                    self.scheduler.wakeSocket(key);
                }
            }
        }

        if (self.scheduler.ready_head) |fiber| {
            self.scheduler.ready_head = fiber.ready_next;
            if (self.scheduler.ready_head == null) {
                self.scheduler.ready_tail = null;
            }

            fiber.ready_next = null;
            fiber.queued = false;
            self.scheduler.current = fiber;
            fiber.socket_operations = 0;
            ready_runs += 1;
            self.mutex.unlock();
            self.switchToFiber(fiber);
        } else {
            self.mutex.unlock();
        }
    }
}
