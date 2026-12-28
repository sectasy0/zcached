const std = @import("std");
const builtin = @import("builtin");
const runtime_io = @import("runtime_io");

const min_block_log2 = 6;
const max_order_count = @bitSizeOf(usize) - min_block_log2 + 1;

const FreeBlock = struct {
    next: ?*FreeBlock,
};

const Chunk = struct {
    storage: []u8,
    allocation: []u8,
    alignment: std.mem.Alignment,
    root_log2: u6,
    allocated_blocks: usize = 0,
    shrinkable: bool,
    next: ?*Chunk,
};

/// A growable buddy allocator backed by fixed chunks from a debug allocator.
pub const PoolAllocator = struct {
    backing: std.mem.Allocator,
    chunks: ?*Chunk = null,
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
    max_chunk_alignment: usize = if (builtin.os.tag == .windows) 64 * 1024 else std.math.maxInt(usize),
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
            .shrink_interval_ns = std.math.mul(u64, shrink_interval_ms, std.time.ns_per_ms) catch std.math.maxInt(u64),
        };
        errdefer self.deinit();
        if (capacity != 0) try self.addChunk(capacity, false);
        return self;
    }

    pub fn deinit(self: *PoolAllocator) void {
        std.debug.assert(self.allocated_blocks == 0);
        while (self.chunks) |chunk| {
            self.chunks = chunk.next;
            self.backing.rawFree(chunk.allocation, chunk.alignment, @returnAddress());
            self.backing.destroy(chunk);
        }
        self.* = undefined;
    }

    pub fn allocator(self: *PoolAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &allocator_vtable };
    }

    pub fn contains(self: *const PoolAllocator, pointer: [*]const u8) bool {
        return self.chunkFor(pointer) != null;
    }

    fn validCapacity(capacity: usize) bool {
        return capacity == 0 or (capacity >= 1 << min_block_log2 and std.math.isPowerOfTwo(capacity));
    }

    fn chunkFor(self: *const PoolAllocator, pointer: [*]const u8) ?*Chunk {
        const address = @intFromPtr(pointer);
        var candidate = self.chunks;
        while (candidate) |chunk| : (candidate = chunk.next) {
            if (address >= @intFromPtr(chunk.storage.ptr) and
                address < @intFromPtr(chunk.storage.ptr) + chunk.storage.len)
            {
                return chunk;
            }
        }
        return null;
    }

    fn addChunk(self: *PoolAllocator, capacity: usize, shrinkable: bool) !void {
        const chunk = try self.backing.create(Chunk);
        errdefer self.backing.destroy(chunk);

        const alignment_bytes = @min(capacity, self.max_chunk_alignment);
        const alignment = std.mem.Alignment.fromByteUnits(alignment_bytes);
        // Keep the original allocation for freeing after aligning the buddy root.
        const allocation_size = std.math.add(usize, capacity, capacity - alignment_bytes) catch return error.OutOfMemory;
        const allocation = self.backing.rawAlloc(allocation_size, alignment, @returnAddress()) orelse
            return error.OutOfMemory;
        errdefer self.backing.rawFree(allocation[0..allocation_size], alignment, @returnAddress());
        const ptr: [*]u8 = @ptrFromInt(std.mem.alignForward(usize, @intFromPtr(allocation), capacity));

        chunk.* = .{
            .storage = ptr[0..capacity],
            .allocation = allocation[0..allocation_size],
            .alignment = alignment,
            .root_log2 = @intCast(std.math.log2_int(usize, capacity)),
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
                std.log.warn("shard allocator huge-page advice failed: {t}", .{std.os.linux.errno(rc)});
            }
        }
        self.chunks = chunk;
        self.pushBlock(@ptrCast(@alignCast(ptr)), chunk.root_log2);
        self.total_capacity += capacity;
        if (shrinkable) self.last_growth_ns = runtime_io.timestampNanoseconds();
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

    fn pushBlock(self: *PoolAllocator, block: *FreeBlock, log2: u6) void {
        const slot = &self.free_lists[index(log2)];
        block.next = slot.*;
        slot.* = block;
    }

    fn popBlock(self: *PoolAllocator, log2: u6) ?*FreeBlock {
        const slot = &self.free_lists[index(log2)];
        const block = slot.* orelse return null;
        slot.* = block.next;
        return block;
    }

    fn removeBlock(self: *PoolAllocator, target: *FreeBlock, log2: u6) bool {
        var link = &self.free_lists[index(log2)];
        while (link.*) |block| {
            if (block == target) {
                link.* = block.next;
                return true;
            }
            link = &block.next;
        }
        return false;
    }

    fn allocateBlock(self: *PoolAllocator, wanted: u6) ?[*]u8 {
        var available = wanted;
        while (available < max_order_count and self.free_lists[index(available)] == null) : (available += 1) {}
        if (available == max_order_count) return null;

        const block = self.popBlock(available).?;
        while (available > wanted) {
            available -= 1;
            const buddy: *FreeBlock = @ptrFromInt(@intFromPtr(block) + (@as(usize, 1) << available));
            self.pushBlock(buddy, available);
        }
        const chunk = self.chunkFor(@ptrCast(block)).?;
        chunk.allocated_blocks += 1;
        self.used_capacity += @as(usize, 1) << wanted;
        self.allocated_blocks += 1;
        return @ptrCast(block);
    }

    fn releaseBlock(self: *PoolAllocator, pointer: [*]u8, log2: u6) void {
        const chunk = self.chunkFor(pointer).?;
        var block = @intFromPtr(pointer);
        var current = log2;
        while (current < chunk.root_log2) {
            const buddy_address = (block - @intFromPtr(chunk.storage.ptr)) ^ (@as(usize, 1) << current);
            const buddy: *FreeBlock = @ptrFromInt(@intFromPtr(chunk.storage.ptr) + buddy_address);
            if (!self.removeBlock(buddy, current)) break;
            block = @min(block, @intFromPtr(buddy));
            current += 1;
        }
        self.pushBlock(@ptrFromInt(block), current);
        chunk.allocated_blocks -= 1;
        self.used_capacity -= @as(usize, 1) << log2;
        self.allocated_blocks -= 1;
    }

    fn removeChunk(self: *PoolAllocator, chunk: *Chunk) bool {
        if (!chunk.shrinkable or chunk.allocated_blocks != 0) return false;
        if (!self.removeBlock(@ptrCast(@alignCast(chunk.storage.ptr)), chunk.root_log2)) return false;

        var link = &self.chunks;
        while (link.*) |candidate| {
            if (candidate == chunk) {
                link.* = chunk.next;
                break;
            }
            link = &candidate.next;
        }
        self.total_capacity -= chunk.storage.len;
        self.backing.rawFree(chunk.allocation, chunk.alignment, @returnAddress());
        self.backing.destroy(chunk);
        return true;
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
        var chunk = self.chunks;
        while (chunk) |candidate| {
            const next = candidate.next;
            if (self.total_capacity <= minimum) break;
            if (candidate.shrinkable and self.total_capacity - candidate.storage.len >= minimum) {
                _ = self.removeChunk(candidate);
            }
            chunk = next;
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
            self.addChunk(self.growth_chunk_size, true) catch
                return self.backing.rawAlloc(len, alignment, ret_addr);
            if (self.allocateBlock(log2)) |block| return block;
        }
    }

    return self.backing.rawAlloc(len, alignment, ret_addr);
}

fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
    const self: *PoolAllocator = @ptrCast(@alignCast(context));
    if (!self.contains(memory.ptr)) {
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }
    const old_log2 = PoolAllocator.blockLog2(memory.len, alignment);
    const new_log2 = PoolAllocator.blockLog2(new_len, alignment);
    return old_log2 != null and old_log2.? == new_log2;
}

fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    const self: *PoolAllocator = @ptrCast(@alignCast(context));
    if (!self.contains(memory.ptr)) {
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }
    if (!resize(context, memory, alignment, new_len, ret_addr)) return null;
    return memory.ptr;
}

fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    const self: *PoolAllocator = @ptrCast(@alignCast(context));
    if (!self.contains(memory.ptr)) {
        self.backing.rawFree(memory, alignment, ret_addr);
        return;
    }
    self.releaseBlock(memory.ptr, PoolAllocator.blockLog2(memory.len, alignment).?);
    self.maybeShrink(runtime_io.timestampNanoseconds());
}
