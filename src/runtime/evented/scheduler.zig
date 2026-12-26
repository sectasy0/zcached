const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const Io = std.Io;
const Reactor = @import("../reactor.zig");
const stack_size = 4 * 1024 * 1024;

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
        current: *Fiber = undefined,
        wake_pipe: if (builtin.os.tag == .windows) void else [2]posix.fd_t,

        pub fn init(self: *Self, main_fiber: *Fiber, wake_pipe: if (builtin.os.tag == .windows) void else [2]posix.fd_t) void {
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
        }

        pub fn enqueue(self: *Self, fiber: *Fiber) void {
            if (fiber.queued or fiber.done) return;
            fiber.parked = false;
            fiber.queued = true;
            fiber.ready_next = null;
            if (self.ready_tail) |tail| tail.ready_next = fiber else self.ready_head = fiber;
            self.ready_tail = fiber;
        }

        pub fn unlink(self: *Self, fiber: *Fiber) void {
            var link = &self.fibers;
            while (link.* != fiber) link = &link.*.?.next;
            link.* = fiber.next;
        }

        pub fn destroy(self: *Self, allocator: std.mem.Allocator, fiber: *Fiber) void {
            _ = self;
            freeStack(fiber.stack.?);
            allocator.free(fiber.arguments.?);
            allocator.free(fiber.result.?);
            allocator.destroy(fiber);
        }

        pub fn addSocketWaiter(self: *Self, allocator: std.mem.Allocator, fiber: *Fiber, key: Key) void {
            self.socket_waiters.ensureUnusedCapacity(allocator, 1) catch @panic("socket waiter registration failed");
            fiber.socket_wait_next = null;
            if (self.socket_waiters.getPtr(key)) |waiters| {
                waiters.tail.socket_wait_next = fiber;
                waiters.tail = fiber;
            } else self.socket_waiters.putAssumeCapacity(key, .{ .head = fiber, .tail = fiber });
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
                if (previous) |prior| prior.socket_wait_next = fiber.socket_wait_next else waiters.head = fiber.socket_wait_next.?;
                if (waiters.tail == fiber) waiters.tail = previous.?;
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
                self.enqueue(fiber);
            }
        }

        pub fn addFutureWaiter(self: *Self, allocator: std.mem.Allocator, fiber: *Fiber, future: *Fiber) void {
            self.future_waiters.ensureUnusedCapacity(allocator, 1) catch @panic("future waiter registration failed");
            fiber.future_wait_next = null;
            if (self.future_waiters.getPtr(future)) |waiters| {
                waiters.tail.future_wait_next = fiber;
                waiters.tail = fiber;
            } else self.future_waiters.putAssumeCapacity(future, .{ .head = fiber, .tail = fiber });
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

        pub fn addGroupWaiter(self: *Self, allocator: std.mem.Allocator, fiber: *Fiber, group: *Io.Group) void {
            self.group_waiters.ensureUnusedCapacity(allocator, 1) catch @panic("group waiter registration failed");
            fiber.group_wait_next = null;
            if (self.group_waiters.getPtr(group)) |waiters| {
                waiters.tail.group_wait_next = fiber;
                waiters.tail = fiber;
            } else self.group_waiters.putAssumeCapacity(group, .{ .head = fiber, .tail = fiber });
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

        pub fn addGroupMember(self: *Self, allocator: std.mem.Allocator, fiber: *Fiber, group: *Io.Group) !void {
            try self.group_members.ensureUnusedCapacity(allocator, 1);
            fiber.group_member_next = null;
            if (self.group_members.getPtr(group)) |members| {
                members.tail.group_member_next = fiber;
                members.tail = fiber;
            } else self.group_members.putAssumeCapacity(group, .{ .head = fiber, .tail = fiber });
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
                if (previous) |prior| @field(prior, next_field) = @field(fiber, next_field) else waiters.head = @field(fiber, next_field).?;
                if (waiters.tail == fiber) waiters.tail = previous.?;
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
                if (left < self.deadlines.items.len and before(self.deadlines.items[left], self.deadlines.items[smallest])) smallest = left;
                if (right < self.deadlines.items.len and before(self.deadlines.items[right], self.deadlines.items[smallest])) smallest = right;
                if (smallest == index) return;
                std.mem.swap(*Fiber, &self.deadlines.items[index], &self.deadlines.items[smallest]);
                self.deadlines.items[index].deadline_index = index;
                self.deadlines.items[smallest].deadline_index = smallest;
                index = smallest;
            }
        }

        pub fn addDeadline(self: *Self, allocator: std.mem.Allocator, fiber: *Fiber) void {
            std.debug.assert(fiber.deadline_index == null);
            self.deadlines.ensureUnusedCapacity(allocator, 1) catch @panic("deadline registration failed");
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
            if (index != 0 and before(self.deadlines.items[index], self.deadlines.items[(index - 1) / 2]))
                self.siftUp(index)
            else
                self.siftDown(index);
        }

        pub fn wakeExpired(self: *Self, io: Io) void {
            while (self.deadlines.items.len != 0) {
                const fiber = self.deadlines.items[0];
                if (fiber.deadline.?.durationFromNow(io).raw.nanoseconds > 0) return;
                self.removeDeadline(fiber);
                self.enqueue(fiber);
            }
        }

        pub fn nextDeadline(self: *const Self, io: Io) ?u64 {
            if (self.deadlines.items.len == 0) return null;
            const remaining = self.deadlines.items[0].deadline.?.durationFromNow(io).raw.nanoseconds;
            if (remaining <= 0) return 0;
            return @intCast(@min(remaining, std.math.maxInt(u64)));
        }
    };
}

extern "kernel32" fn VirtualAlloc(address: ?*anyopaque, size: usize, allocation_type: u32, protect: u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn VirtualProtect(address: *anyopaque, size: usize, new_protect: u32, old_protect: *u32) callconv(.winapi) std.os.windows.BOOL;
extern "kernel32" fn VirtualFree(address: *anyopaque, size: usize, free_type: u32) callconv(.winapi) std.os.windows.BOOL;

pub fn allocateStack() ![]align(16) u8 {
    const guard = std.heap.pageSize();
    if (builtin.os.tag == .windows) {
        const MEM_COMMIT: u32 = 0x1000;
        const MEM_RESERVE: u32 = 0x2000;
        const PAGE_READWRITE: u32 = 0x0004;
        const base = VirtualAlloc(null, stack_size + guard, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE) orelse
            return error.OutOfMemory;
        var previous: u32 = undefined;
        if (VirtualProtect(base, guard, 0x0001, &previous) == .FALSE) {
            _ = VirtualFree(base, 0, 0x8000);
            return error.StackGuardFailed;
        }
        return @alignCast(@as([*]align(16) u8, @ptrCast(@alignCast(base)))[guard .. guard + stack_size]);
    }

    const memory = std.heap.page_allocator.rawAlloc(stack_size + guard, .@"16", @returnAddress()) orelse
        return error.OutOfMemory;
    errdefer std.heap.page_allocator.rawFree(memory[0 .. stack_size + guard], .@"16", @returnAddress());
    if (std.posix.errno(std.posix.system.mprotect(@ptrCast(@alignCast(memory)), guard, .{})) != .SUCCESS) {
        return error.StackGuardFailed;
    }
    return @alignCast(memory[guard .. guard + stack_size]);
}

pub fn freeStack(stack: []align(16) u8) void {
    const guard = std.heap.pageSize();
    if (builtin.os.tag == .windows) {
        _ = VirtualFree(@ptrCast(@as([*]u8, @ptrCast(stack.ptr)) - guard), 0, 0x8000);
        return;
    }
    const memory = stack.ptr - guard;
    std.heap.page_allocator.rawFree(memory[0 .. stack.len + guard], .@"16", @returnAddress());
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

pub fn parkSocket(self: anytype, key: Reactor.Key, timeout: Io.Timeout) Io.Cancelable!void {
    return self.parkSchedulerSocket(key, timeout);
}

pub fn park(self: anytype, wait: anytype, timeout: Io.Timeout, cancelable: bool) Io.Cancelable!void {
    const fiber = self.active().?;
    if (cancelable) try checkCancel(self);
    self.mutex.lock();
    if (wait == .futex and @atomicLoad(u32, wait.futex.ptr, .acquire) != wait.futex.expected) {
        self.mutex.unlock();
        return;
    }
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
            std.log.err("socket readiness registration failed: {s}", .{@errorName(err)});
            @panic("socket readiness registration failed");
        };
    }
    fiber.wait = wait;
    fiber.deadline = timeout.toTimestamp(self.blocking.io());
    if (fiber.deadline != null) self.scheduler.addDeadline(self.allocator, fiber);
    fiber.cancelable = cancelable;
    fiber.parked = true;
    self.mutex.unlock();
    self.switchToScheduler();
    self.mutex.lock();
    self.scheduler.removeDeadline(fiber);
    fiber.wait = .none;
    fiber.deadline = null;
    if (wait == .socket) {
        self.scheduler.removeSocketWaiter(fiber, wait.socket);
        if (!self.scheduler.socket_waiters.contains(wait.socket)) self.reactor.disarm(wait.socket) catch |err| {
            std.log.err("socket readiness cancellation failed: {s}", .{@errorName(err)});
            @panic("socket readiness cancellation failed");
        };
    }
    self.mutex.unlock();
    if (cancelable) try checkCancel(self);
}

pub fn run(self: anytype) noreturn {
    var ready_runs: usize = 0;
    while (true) {
        self.mutex.lock();
        if (self.finished) |fiber| {
            self.finished = null;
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
                if (group.token.load(.acquire) == null) self.scheduler.wakeGroup(group);
            }
            if (self.main_fiber.parked and self.main_fiber.wait == .future and self.main_fiber.wait.future == fiber)
                enqueue(self, &self.main_fiber);
            self.condition.broadcast();
            if (fiber.group != null) {
                self.scheduler.unlink(fiber);
                self.scheduler.destroy(self.allocator, fiber);
            }
        }
        if (self.stopping) {
            self.mutex.unlock();
            self.returnToMain();
        }
        self.scheduler.wakeExpired(self.blocking.io());
        var timeout = self.scheduler.nextDeadline(self.blocking.io());
        if (self.scheduler.ready_head != null) timeout = 0;
        const poll = self.scheduler.ready_head == null or ready_runs >= 32;
        self.mutex.unlock();

        var events: [64]Reactor.Key = undefined;
        const count = if (poll) self.reactor.wait(&events, timeout) catch |err| {
            std.log.err("reactor wait failed: {s}", .{@errorName(err)});
            @panic("reactor wait failed");
        } else 0;
        if (poll) ready_runs = 0;
        self.mutex.lock();
        for (events[0..count]) |key| {
            if (!self.consumeWake(key)) {
                self.scheduler.wakeSocket(key);
            }
        }
        if (self.scheduler.ready_head) |fiber| {
            self.scheduler.ready_head = fiber.ready_next;
            if (self.scheduler.ready_head == null) self.scheduler.ready_tail = null;
            fiber.ready_next = null;
            fiber.queued = false;
            self.scheduler.current = fiber;
            ready_runs += 1;
            self.mutex.unlock();
            self.switchToFiber(fiber);
        } else self.mutex.unlock();
    }
}
