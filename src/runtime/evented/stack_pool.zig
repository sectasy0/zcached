//! Reuses the stacks of finished fibers.

const std = @import("std");
const builtin = @import("builtin");

const default_stack_size = 4 * 1024 * 1024;
pub const default_capacity = 2;

const FreeStack = struct {
    next: ?*FreeStack,
};

/// Fixed-size allocator for guarded fiber stacks.
/// Mutating methods must be serialized by the backend mutex.
pub const PoolAllocator = struct {
    free: ?*FreeStack = null,
    cached_count: usize = 0,
    capacity: usize = default_capacity,
    stack_size: usize = default_stack_size,

    pub fn deinit(self: *PoolAllocator) void {
        while (self.take()) |stack| {
            freeStack(stack);
        }

        std.debug.assert(self.cached_count == 0);
    }

    pub fn acquire(self: *PoolAllocator) ![]align(16) u8 {
        return self.take() orelse allocateStack(self.stack_size);
    }

    pub fn release(self: *PoolAllocator, stack: []align(16) u8) void {
        if (stack.len != self.stack_size or self.cached_count >= self.capacity) {
            freeStack(stack);
            return;
        }

        const free_stack: *FreeStack = @ptrCast(@alignCast(stack.ptr));
        free_stack.* = .{ .next = self.free };
        self.free = free_stack;
        self.cached_count += 1;
    }

    pub fn setCapacity(self: *PoolAllocator, capacity: usize) void {
        self.capacity = capacity;
        while (self.cached_count > capacity) {
            freeStack(self.take().?);
        }
    }

    pub fn setStackSize(self: *PoolAllocator, stack_size: usize) !void {
        const page_size = std.heap.pageSize();
        if (stack_size < page_size or stack_size % page_size != 0) {
            return error.InvalidFiberStackSize;
        }

        _ = std.math.add(usize, stack_size, page_size) catch return error.InvalidFiberStackSize;
        if (stack_size == self.stack_size) return;

        while (self.take()) |stack| {
            freeStack(stack);
        }

        self.stack_size = stack_size;
    }

    fn take(self: *PoolAllocator) ?[]align(16) u8 {
        const free_stack = self.free orelse return null;
        self.free = free_stack.next;
        self.cached_count -= 1;

        const stack: [*]align(16) u8 = @ptrCast(@alignCast(free_stack));

        return stack[0..self.stack_size];
    }
};

extern "kernel32" fn VirtualAlloc(
    address: ?*anyopaque,
    size: usize,
    allocation_type: u32,
    protect: u32,
) callconv(.winapi) ?*anyopaque;

extern "kernel32" fn VirtualProtect(
    address: *anyopaque,
    size: usize,
    new_protect: u32,
    old_protect: *u32,
) callconv(.winapi) std.os.windows.BOOL;

extern "kernel32" fn VirtualFree(
    address: *anyopaque,
    size: usize,
    free_type: u32,
) callconv(.winapi) std.os.windows.BOOL;

pub fn allocateStack(stack_size: usize) ![]align(16) u8 {
    const guard = std.heap.pageSize();
    if (builtin.os.tag == .windows) {
        const MEM_COMMIT: u32 = 0x1000;
        const MEM_RESERVE: u32 = 0x2000;
        const PAGE_READWRITE: u32 = 0x0004;
        const PAGE_NOACCESS: u32 = 0x0001;
        const MEM_RELEASE: u32 = 0x8000;

        const base = VirtualAlloc(
            null,
            stack_size + guard,
            MEM_RESERVE | MEM_COMMIT,
            PAGE_READWRITE,
        ) orelse
            return error.OutOfMemory;

        var previous: u32 = undefined;
        if (VirtualProtect(base, guard, PAGE_NOACCESS, &previous) == .FALSE) {
            _ = VirtualFree(base, 0, MEM_RELEASE);
            return error.StackGuardFailed;
        }

        return @alignCast(
            @as([*]align(16) u8, @ptrCast(@alignCast(base)))[guard .. guard + stack_size],
        );
    }

    const memory = std.heap.page_allocator.rawAlloc(
        stack_size + guard,
        .@"16",
        @returnAddress(),
    ) orelse
        return error.OutOfMemory;
    errdefer std.heap.page_allocator.rawFree(
        memory[0 .. stack_size + guard],
        .@"16",
        @returnAddress(),
    );

    if (std.posix.errno(std.posix.system.mprotect(
        @ptrCast(@alignCast(memory)),
        guard,
        .{},
    )) != .SUCCESS) {
        return error.StackGuardFailed;
    }

    // A fiber uses a few KiB of its stack. A huge page would commit 2 MiB for that.
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.madvise(memory, stack_size + guard, std.os.linux.MADV.NOHUGEPAGE);
    }

    return @alignCast(memory[guard .. guard + stack_size]);
}

pub fn freeStack(stack: []align(16) u8) void {
    const guard = std.heap.pageSize();
    if (builtin.os.tag == .windows) {
        const MEM_RELEASE: u32 = 0x8000;
        _ = VirtualFree(@ptrCast(@as([*]u8, @ptrCast(stack.ptr)) - guard), 0, MEM_RELEASE);

        return;
    }

    const memory = stack.ptr - guard;
    std.heap.page_allocator.rawFree(memory[0 .. stack.len + guard], .@"16", @returnAddress());
}
