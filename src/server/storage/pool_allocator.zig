//! Allocator for values of one shard, which takes memory in chunks and splits it into
//! blocks whose sizes are powers of two.

const std = @import("std");
const builtin = @import("builtin");
const runtime_io = @import("runtime_io");

const min_block_log2 = 6;
const max_order_count = @bitSizeOf(usize) - min_block_log2 + 1;

const FreeBlock = struct {
    next: ?*FreeBlock,
    previous: ?*FreeBlock,
};

const Chunk = struct {
    storage: []u8,
    allocation: []u8,
    alignment: std.mem.Alignment,
    root_log2: u6,

    /// For each minimum-sized unit, the log2 size of the free block starting
    /// there, or zero. Tells in constant time whether a buddy is free.
    free_log2: []u8,
    allocated_blocks: usize = 0,
    shrinkable: bool,
    next: ?*Chunk,
};

/// A growable buddy allocator backed by fixed chunks from another allocator.
/// Allocation and release take time independent of the number of blocks and chunks.
pub const PoolAllocator = struct {
    backing: std.mem.Allocator,
    chunks: ?*Chunk = null,

    /// The chunk of the initial capacity, which is never released.
    initial_chunk: ?*Chunk = null,

    /// Growth chunks by address divided by their size, to which they are aligned.
    growth_chunks: std.AutoHashMapUnmanaged(usize, *Chunk) = .empty,
    growth_chunk_size: usize = 0,
    initial_capacity: usize = 0,
    total_capacity: usize = 0,
    used_capacity: usize = 0,
    shrink_threshold: f64 = 0,
    shrink_factor: f64 = 0,
    shrink_interval_ns: u64 = 0,
    last_growth_ns: i96 = 0,
    last_shrink_check_ns: i96 = std.math.minInt(i96),
    huge_pages: bool = false,
    max_chunk_alignment: usize = if (builtin.os.tag == .windows)
        64 * 1024
    else
        std.math.maxInt(usize),

    free_lists: [max_order_count]?*FreeBlock = @splat(null),
    allocated_blocks: usize = 0,

    pub fn init(
        backing: std.mem.Allocator,
        capacity: usize,
        growth_chunk_size: usize,
        huge_pages: bool,
        shrink_threshold: f64,
        shrink_factor: f64,
        shrink_interval_ms: u64,
    ) !PoolAllocator {
        if (!validCapacity(capacity) or !validCapacity(growth_chunk_size)) {
            return error.InvalidPoolCapacity;
        }

        var self: PoolAllocator = .{
            .backing = backing,
            .initial_capacity = capacity,
            .growth_chunk_size = if (capacity == 0) 0 else growth_chunk_size,
            .huge_pages = huge_pages,
            .shrink_threshold = shrink_threshold,
            .shrink_factor = shrink_factor,
            .shrink_interval_ns = std.math.mul(
                u64,
                shrink_interval_ms,
                std.time.ns_per_ms,
            ) catch std.math.maxInt(u64),
        };
        errdefer self.deinit();

        if (capacity != 0) {
            try self.addChunk(capacity, false);
        }

        return self;
    }

    pub fn deinit(self: *PoolAllocator) void {
        std.debug.assert(self.allocated_blocks == 0);

        while (self.chunks) |chunk| {
            self.chunks = chunk.next;
            self.destroyChunk(chunk);
        }

        self.growth_chunks.deinit(self.backing);
        self.* = undefined;
    }

    pub fn allocator(self: *PoolAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &allocator_vtable };
    }

    pub fn contains(self: *const PoolAllocator, pointer: [*]const u8) bool {
        return self.chunkFor(pointer) != null;
    }

    fn validCapacity(capacity: usize) bool {
        return capacity == 0 or
            (capacity >= 1 << min_block_log2 and std.math.isPowerOfTwo(capacity));
    }

    fn chunkFor(self: *const PoolAllocator, pointer: [*]const u8) ?*Chunk {
        const address = @intFromPtr(pointer);
        if (self.initial_chunk) |chunk| {
            if (address -% @intFromPtr(chunk.storage.ptr) < chunk.storage.len) return chunk;
        }

        if (self.growth_chunks.size == 0) return null;

        return self.growth_chunks.get(address / self.growth_chunk_size);
    }

    fn addChunk(self: *PoolAllocator, capacity: usize, shrinkable: bool) !void {
        if (shrinkable) {
            try self.growth_chunks.ensureUnusedCapacity(self.backing, 1);
        }

        const chunk = try self.backing.create(Chunk);
        errdefer self.backing.destroy(chunk);

        const free_log2 = try self.backing.alloc(u8, capacity >> min_block_log2);
        errdefer self.backing.free(free_log2);

        @memset(free_log2, 0);

        const alignment_bytes = @min(capacity, self.max_chunk_alignment);
        const alignment = std.mem.Alignment.fromByteUnits(alignment_bytes);

        // Keep the original allocation for freeing after aligning the buddy root.
        const allocation_size = std.math.add(
            usize,
            capacity,
            capacity - alignment_bytes,
        ) catch return error.OutOfMemory;

        const allocation = self.backing.rawAlloc(
            allocation_size,
            alignment,
            @returnAddress(),
        ) orelse
            return error.OutOfMemory;
        errdefer self.backing.rawFree(allocation[0..allocation_size], alignment, @returnAddress());

        const ptr: [*]u8 = @ptrFromInt(std.mem.alignForward(
            usize,
            @intFromPtr(allocation),
            capacity,
        ));

        chunk.* = .{
            .storage = ptr[0..capacity],
            .allocation = allocation[0..allocation_size],
            .alignment = alignment,
            .root_log2 = @intCast(std.math.log2_int(usize, capacity)),
            .free_log2 = free_log2,
            .shrinkable = shrinkable,
            .next = self.chunks,
        };

        if (self.huge_pages and @import("builtin").os.tag == .linux) {
            const ptr_aligned: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(ptr));
            const rc = std.os.linux.madvise(
                ptr_aligned,
                capacity,
                std.os.linux.MADV.HUGEPAGE,
            );

            if (std.os.linux.errno(rc) != .SUCCESS) {
                std.log.warn(
                    "shard allocator huge-page advice failed: {t}",
                    .{std.os.linux.errno(rc)},
                );
            }
        }

        self.chunks = chunk;

        if (shrinkable) {
            self.growth_chunks.putAssumeCapacityNoClobber(@intFromPtr(ptr) / capacity, chunk);
        } else {
            self.initial_chunk = chunk;
        }

        self.pushBlock(chunk, @ptrCast(@alignCast(ptr)), chunk.root_log2);
        self.total_capacity += capacity;

        if (shrinkable) {
            self.last_growth_ns = runtime_io.timestampNanoseconds();
        }
    }

    fn blockLog2(len: usize, alignment: std.mem.Alignment) ?u6 {
        const minimum = @max(len, alignment.toByteUnits());
        const required = @max(minimum, @as(usize, 1) << min_block_log2);

        return @intCast(std.math.log2_int(usize, std.math.ceilPowerOfTwo(
            usize,
            required,
        ) catch return null));
    }

    fn index(log2: u6) usize {
        return log2 - min_block_log2;
    }

    fn freeLog2(chunk: *Chunk, block: *FreeBlock) *u8 {
        const offset = @intFromPtr(block) - @intFromPtr(chunk.storage.ptr);

        return &chunk.free_log2[offset >> min_block_log2];
    }

    fn pushBlock(self: *PoolAllocator, chunk: *Chunk, block: *FreeBlock, log2: u6) void {
        const head = &self.free_lists[index(log2)];
        block.* = .{ .next = head.*, .previous = null };

        if (head.*) |next| {
            next.previous = block;
        }

        head.* = block;
        freeLog2(chunk, block).* = log2;
    }

    fn removeBlock(self: *PoolAllocator, chunk: *Chunk, block: *FreeBlock, log2: u6) void {
        std.debug.assert(freeLog2(chunk, block).* == log2);

        if (block.previous) |previous| {
            previous.next = block.next;
        } else {
            self.free_lists[index(log2)] = block.next;
        }

        if (block.next) |next| {
            next.previous = block.previous;
        }

        freeLog2(chunk, block).* = 0;
    }

    fn allocateBlock(self: *PoolAllocator, wanted: u6) ?[*]u8 {
        const block, var available = for (self.free_lists[index(wanted)..], wanted..) |head, log2| {
            if (head) |block| break .{ block, @as(u6, @intCast(log2)) };
        } else return null;

        const chunk = self.chunkFor(@ptrCast(block)).?;
        self.removeBlock(chunk, block, available);

        while (available > wanted) {
            available -= 1;

            const buddy: *FreeBlock = @ptrFromInt(
                @intFromPtr(block) + (@as(usize, 1) << available),
            );

            self.pushBlock(chunk, buddy, available);
        }

        chunk.allocated_blocks += 1;
        self.used_capacity += @as(usize, 1) << wanted;
        self.allocated_blocks += 1;

        return @ptrCast(block);
    }

    fn releaseBlock(self: *PoolAllocator, chunk: *Chunk, pointer: [*]u8, log2: u6) void {
        const base = @intFromPtr(chunk.storage.ptr);
        var offset = @intFromPtr(pointer) - base;
        var current = log2;
        while (current < chunk.root_log2) : (current += 1) {
            const buddy_offset = offset ^ (@as(usize, 1) << current);
            const buddy: *FreeBlock = @ptrFromInt(base + buddy_offset);
            if (freeLog2(chunk, buddy).* != current) break;

            self.removeBlock(chunk, buddy, current);
            offset = @min(offset, buddy_offset);
        }

        self.pushBlock(chunk, @ptrFromInt(base + offset), current);
        chunk.allocated_blocks -= 1;
        self.used_capacity -= @as(usize, 1) << log2;
        self.allocated_blocks -= 1;
    }

    fn destroyChunk(self: *PoolAllocator, chunk: *Chunk) void {
        self.backing.rawFree(chunk.allocation, chunk.alignment, @returnAddress());
        self.backing.free(chunk.free_log2);
        self.backing.destroy(chunk);
    }

    pub fn maybeShrink(self: *PoolAllocator, now_ns: i96) void {
        if (self.shrink_threshold <= 0 or self.shrink_factor <= 0 or self.chunks == null) return;

        if (self.shrink_interval_ns != 0) {
            const interval: i96 = @intCast(self.shrink_interval_ns);
            if (now_ns - self.last_growth_ns < interval or
                self.last_shrink_check_ns != std.math.minInt(i96) and
                    now_ns - self.last_shrink_check_ns < interval)
            {
                return;
            }
        }

        self.last_shrink_check_ns = now_ns;

        if (@as(f64, @floatFromInt(self.used_capacity)) >=
            @as(f64, @floatFromInt(self.total_capacity)) * self.shrink_threshold)
        {
            return;
        }

        const minimum = @max(self.initial_capacity, @as(usize, @intFromFloat(
            @as(f64, @floatFromInt(self.total_capacity)) * (1.0 - self.shrink_factor),
        )));

        var link = &self.chunks;
        while (link.*) |chunk| {
            if (self.total_capacity <= minimum) break;

            if (!chunk.shrinkable or chunk.allocated_blocks != 0 or
                self.total_capacity - chunk.storage.len < minimum)
            {
                link = &chunk.next;
                continue;
            }

            link.* = chunk.next;
            self.removeBlock(chunk, @ptrCast(@alignCast(chunk.storage.ptr)), chunk.root_log2);
            _ = self.growth_chunks.remove(@intFromPtr(chunk.storage.ptr) / self.growth_chunk_size);
            self.total_capacity -= chunk.storage.len;
            self.destroyChunk(chunk);
        }
    }
};

const allocator_vtable: std.mem.Allocator.VTable = .{
    .alloc = alloc,
    .resize = resize,
    .remap = remap,
    .free = free,
};

fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    const self: *PoolAllocator = @ptrCast(@alignCast(context));
    const log2 = PoolAllocator.blockLog2(len, alignment) orelse
        return self.backing.rawAlloc(len, alignment, ret_addr);

    if (self.allocateBlock(log2)) |block| return block;

    if (self.growth_chunk_size != 0) {
        const growth_log2: u6 = @intCast(std.math.log2_int(usize, self.growth_chunk_size));
        if (log2 <= growth_log2) {
            self.addChunk(self.growth_chunk_size, true) catch {
                return self.backing.rawAlloc(len, alignment, ret_addr);
            };

            if (self.allocateBlock(log2)) |block| return block;
        }
    }

    return self.backing.rawAlloc(len, alignment, ret_addr);
}

fn resize(
    context: *anyopaque,
    memory: []u8,
    alignment: std.mem.Alignment,
    new_len: usize,
    ret_addr: usize,
) bool {
    const self: *PoolAllocator = @ptrCast(@alignCast(context));
    if (!self.contains(memory.ptr)) {
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    const old_log2 = PoolAllocator.blockLog2(memory.len, alignment);
    const new_log2 = PoolAllocator.blockLog2(new_len, alignment);

    return old_log2 != null and old_log2.? == new_log2;
}

fn remap(
    context: *anyopaque,
    memory: []u8,
    alignment: std.mem.Alignment,
    new_len: usize,
    ret_addr: usize,
) ?[*]u8 {
    const self: *PoolAllocator = @ptrCast(@alignCast(context));
    if (!self.contains(memory.ptr)) {
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    if (!resize(context, memory, alignment, new_len, ret_addr)) return null;

    return memory.ptr;
}

fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    const self: *PoolAllocator = @ptrCast(@alignCast(context));
    const chunk = self.chunkFor(memory.ptr) orelse
        return self.backing.rawFree(memory, alignment, ret_addr);

    self.releaseBlock(chunk, memory.ptr, PoolAllocator.blockLog2(memory.len, alignment).?);
    self.maybeShrink(runtime_io.timestampNanoseconds());
}
