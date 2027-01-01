//! Bounded queue of byte records for many producers and one consumer.
//!
//! There are no locks and no allocations per record. A producer reserves space by
//! advancing `tail`, copies its record there, and then marks it as complete. Records are
//! read in the order in which their space was reserved, so the consumer stops at one that
//! is not complete yet. Positions only grow; their remainder is the place in the buffer.

const std = @import("std");
const assert = std.debug.assert;

const RecordQueue = @This();

/// Precedes every record. `mark` tells whether the record at this position is complete:
/// earlier contents of the memory are marks of other positions or text, and text has no
/// zero bytes where a mark has them. Consumed space therefore needs no clearing.
const Header = extern struct {
    mark: std.atomic.Value(u64),
    length: u64,
};

const complete: u64 = 1 << 63;

comptime {
    assert(@sizeOf(Header) == 16);
}

/// Taken from the system, so that it is zero and unused parts take no memory.
buffer: []align(std.heap.page_size_min) u8,

/// End of the reserved space.
tail: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),

/// Start of the next record to read. Only the consumer changes it.
head: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),

/// `capacity` is a power of two and at least the size of a page.
pub fn init(capacity: usize) !RecordQueue {
    assert(std.math.isPowerOfTwo(capacity));

    return .{
        .buffer = try std.heap.page_allocator.alignedAlloc(
            u8,
            .fromByteUnits(std.heap.page_size_min),
            capacity,
        ),
    };
}

pub fn deinit(self: *RecordQueue) void {
    std.heap.page_allocator.free(self.buffer);
}

/// Appends a record without zero bytes and returns the position of its end, or null if more than
/// `limit` bytes would be in use.
pub fn push(self: *RecordQueue, record: []const u8, limit: usize) ?u64 {
    const size = @sizeOf(Header) + std.mem.alignForward(usize, record.len, @sizeOf(Header));
    const usable = @min(limit, self.buffer.len);

    var start = self.tail.load(.monotonic);
    while (true) {
        // The consumer has finished reading everything before `head`.
        const head = self.head.load(.acquire);

        // `start` may be older than `head`; the exchange fails then.
        if ((start -| head) + size > usable) return null;

        start = self.tail.cmpxchgWeak(start, start + size, .monotonic, .monotonic) orelse break;
    }

    self.copyIn(start + @sizeOf(Header), record);

    // Text followed by parts of an older mark could look like a complete record later.
    const text_end = start + @sizeOf(Header) + record.len;
    @memset(self.buffer[self.offsetOf(text_end)..][0..@intCast(start + size - text_end)], 0);

    const header = self.headerAt(start);
    header.length = record.len;

    // Sequentially consistent, so that a producer that sees the consumer awake afterwards
    // knows that its record will be found.
    header.mark.store(complete | start, .seq_cst);

    return start + size;
}

/// Bytes in use, including records that are not complete.
pub fn used(self: *const RecordQueue) usize {
    const head = self.head.load(.acquire);
    return @intCast(self.tail.load(.acquire) -| head);
}

/// Whether a complete record can be read. For the consumer.
pub fn isReady(self: *const RecordQueue) bool {
    const head = self.head.raw;
    return self.headerAt(head).mark.load(.seq_cst) == complete | head;
}

/// Moves complete records to `output` while they fit in its capacity, and returns their
/// number. For the consumer.
pub fn drain(self: *RecordQueue, output: *std.array_list.Managed(u8)) usize {
    var head = self.head.raw;
    var count: usize = 0;
    while (true) : (count += 1) {
        const header = self.headerAt(head);
        if (header.mark.load(.acquire) != complete | head) break;

        const length: usize = @intCast(header.length);
        if (output.unusedCapacitySlice().len < length) break;

        self.copyOut(head + @sizeOf(Header), output.addManyAsSliceAssumeCapacity(length));
        head += @sizeOf(Header) + std.mem.alignForward(usize, length, @sizeOf(Header));
    }

    self.head.store(head, .release);

    return count;
}

fn offsetOf(self: *const RecordQueue, position: u64) usize {
    return @intCast(position & (self.buffer.len - 1));
}

/// Never wraps around, because all sizes are multiples of its size.
fn headerAt(self: *const RecordQueue, position: u64) *Header {
    return @ptrCast(@alignCast(self.buffer.ptr + self.offsetOf(position)));
}

fn copyIn(self: *RecordQueue, position: u64, bytes: []const u8) void {
    const offset = self.offsetOf(position);
    const first = @min(bytes.len, self.buffer.len - offset);
    @memcpy(self.buffer[offset..][0..first], bytes[0..first]);
    @memcpy(self.buffer[0 .. bytes.len - first], bytes[first..]);
}

fn copyOut(self: *const RecordQueue, position: u64, bytes: []u8) void {
    const offset = self.offsetOf(position);
    const first = @min(bytes.len, self.buffer.len - offset);
    @memcpy(bytes[0..first], self.buffer[offset..][0..first]);
    @memcpy(bytes[first..], self.buffer[0 .. bytes.len - first]);
}
