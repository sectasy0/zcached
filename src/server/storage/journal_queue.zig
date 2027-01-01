//! Journal records that wait to be written, in one total order.
//!
//! An append reserves space in the current chunk with one atomic operation and copies
//! its record without a lock, so appends of different threads do not wait for each
//! other. Only replacing a full chunk needs a mutex, which the owner of the queue
//! provides. The headers of chunks that were current keep their address until `deinit`,
//! so an append may look at one that was replaced meanwhile: either it is closed, or it
//! has become current again and accepts the record.

const std = @import("std");

const Self = @This();
const cache_line = std.atomic.cache_line;

/// Value of `Chunk.reserved` while the chunk accepts no records. Far enough from
/// overflow for any number of appends that still try.
const closed: usize = std.math.maxInt(usize) / 2;

/// Value of `Chunk.full_at` while every record has fitted.
const not_full: usize = std.math.maxInt(usize);

/// Counters of copied bytes in a chunk, so that threads rarely share one.
const STRIPES = 16;

const Counter = struct {
    bytes: std.atomic.Value(usize) align(cache_line) = .init(0),
};

var known_threads: std.atomic.Value(usize) = .init(0);

/// One more than the stripe of this thread, or 0 before its first append. Must start
/// with 0: macOS otherwise allocates the thread-local variables of the whole program
/// for every thread.
threadlocal var assigned_stripe: usize = 0;

fn ownStripe() usize {
    if (assigned_stripe == 0) {
        assigned_stripe = known_threads.fetchAdd(1, .monotonic) % STRIPES + 1;
    }

    return assigned_stripe - 1;
}

/// Part of the queue. Everything without a comment on threads belongs to the owner of
/// the mutex, or to whoever took the closed chunk.
pub const Chunk = struct {
    /// Bytes reserved by appends, or at least `closed`. More than the chunk's size once
    /// a record did not fit; `full_at` then holds the number of bytes used.
    reserved: std.atomic.Value(usize) align(cache_line) = .init(closed),

    /// Bytes copied by appends. Their sum equals `end` once a closed chunk is complete.
    copied: [STRIPES]Counter = @splat(.{}),

    /// Set by the append whose record was the first that did not fit.
    full_at: std.atomic.Value(usize) align(cache_line) = .init(not_full),
    bytes: []u8,

    /// Position of the first byte in the sequence of all bytes ever appended.
    start: u64 = 0,

    /// Number of bytes used; valid once the chunk is closed.
    end: usize = 0,
    next: ?*Chunk = null,

    /// Returns the records of a closed chunk after waiting for unfinished copies.
    pub fn records(self: *Chunk) []const u8 {
        var attempts: usize = 0;
        while (self.copiedBytes() != self.end) : (attempts += 1) {
            relax(attempts);
        }

        return self.bytes[0..self.end];
    }

    fn copiedBytes(self: *Chunk) usize {
        var sum: usize = 0;
        for (&self.copied) |*counter| {
            sum += counter.bytes.load(.acquire);
        }

        return sum;
    }

    /// Number of bytes used, given the value of `reserved` before the chunk was closed.
    fn used(self: *Chunk, reserved: usize) usize {
        if (reserved <= self.bytes.len) return reserved;

        // The append that exceeded the size stores this as its next step.
        var attempts: usize = 0;
        while (true) : (attempts += 1) {
            const end = self.full_at.load(.acquire);
            if (end != not_full) return end;

            relax(attempts);
        }
    }
};

/// The awaited thread is usually running, but the scheduler may have paused it.
fn relax(attempts: usize) void {
    if (attempts < 1000) {
        std.atomic.spinLoopHint();
    } else {
        std.Thread.yield() catch {};
    }
}

current: std.atomic.Value(*Chunk) align(cache_line),

/// Size of every chunk except those for a single larger record.
chunk_size: usize,

/// Number of free chunks to keep; at least one.
retained_chunks: usize,
allocator: std.mem.Allocator,

/// Closed chunks in order.
first: ?*Chunk align(cache_line) = null,
last: ?*Chunk = null,

/// Chunks for reuse. Appends leave the last one to `closeCurrent`, so that records can
/// still be written when memory is exhausted.
free: ?*Chunk = null,
free_count: usize = 0,

/// Chunks whose bytes were freed.
headers: ?*Chunk = null,

/// Creates a queue that keeps up to `retained_size` bytes for reuse.
pub fn init(allocator: std.mem.Allocator, chunk_size: usize, retained_size: usize) !Self {
    var self: Self = .{
        .current = undefined,
        .chunk_size = chunk_size,
        .retained_chunks = @max(1, retained_size / chunk_size),
        .allocator = allocator,
    };

    const chunk = try self.newChunk();
    errdefer {
        allocator.free(chunk.bytes);
        allocator.destroy(chunk);
    }

    self.recycle(try self.newChunk());

    chunk.reserved.store(0, .release);
    self.current = .init(chunk);

    return self;
}

/// Releases all chunks except those returned by `takeClosed`, including records in them.
pub fn deinit(self: *Self) void {
    self.recycle(self.takeClosed());

    for ([_]?*Chunk{ self.current.raw, self.free, self.headers }) |list| {
        var next = list;
        while (next) |chunk| {
            next = chunk.next;

            if (chunk.bytes.len != 0) {
                self.allocator.free(chunk.bytes);
            }

            self.allocator.destroy(chunk);
        }
    }
}

/// Appends `record` and `terminator`, if any, unless the current chunk lacks space.
/// Returns the position after them. Needs no lock.
pub inline fn tryAppend(self: *Self, record: []const u8, terminator: ?u8) ?u64 {
    const length = record.len + @intFromBool(terminator != null);
    const chunk = self.current.load(.acquire);

    const offset = chunk.reserved.fetchAdd(length, .acquire);
    if (offset + length > self.chunk_size) {
        @branchHint(.unlikely);

        if (offset <= self.chunk_size) {
            chunk.full_at.store(offset, .release);
        }

        return null;
    }

    @memcpy(chunk.bytes[offset..][0..record.len], record);

    if (terminator) |byte| {
        chunk.bytes[offset + record.len] = byte;
    }

    // After the last step below, the chunk may be written and used again.
    const position_after = chunk.start + offset + length;
    _ = chunk.copied[ownStripe()].bytes.fetchAdd(length, .release);

    return position_after;
}

/// Like `tryAppend`, but makes space first if necessary. The caller holds the mutex.
/// After an error the record is missing, but the queue remains usable.
pub fn append(self: *Self, record: []const u8, terminator: ?u8) !u64 {
    const length = record.len + @intFromBool(terminator != null);
    if (length > self.chunk_size) return self.appendLarge(record, terminator);

    while (true) {
        if (self.tryAppend(record, terminator)) |position_after| return position_after;

        self.replaceCurrent(try self.chunkForAppends());
    }
}

/// Puts a record into a chunk of its own, between the current and the next one.
fn appendLarge(self: *Self, record: []const u8, terminator: ?u8) !u64 {
    const length = record.len + @intFromBool(terminator != null);

    const large = try self.allocator.create(Chunk);
    errdefer self.allocator.destroy(large);

    large.* = .{ .bytes = try self.allocator.alloc(u8, length), .end = length };
    errdefer self.allocator.free(large.bytes);

    const next = try self.chunkForAppends();

    @memcpy(large.bytes[0..record.len], record);

    if (terminator) |byte| {
        large.bytes[record.len] = byte;
    }

    large.copied[0].bytes = .init(length);

    large.start = self.close();
    self.push(large);
    self.open(next, large.start + length);

    return large.start + length;
}

/// Makes `takeClosed` return all records appended so far. The caller holds the mutex.
pub fn closeCurrent(self: *Self) !void {
    if (self.current.raw.reserved.load(.monotonic) == 0) return;

    self.replaceCurrent(self.takeFree() orelse try self.newChunk());
}

/// Position after the last closed chunk. The caller holds the mutex.
pub fn closedEnd(self: *const Self) u64 {
    return self.current.raw.start;
}

/// Removes and returns the closed chunks as a list. The caller holds the mutex.
pub fn takeClosed(self: *Self) ?*Chunk {
    const list = self.first;
    self.first = null;
    self.last = null;

    return list;
}

/// Makes a list of written chunks available again. The caller holds the mutex.
pub fn recycle(self: *Self, list: ?*Chunk) void {
    var next = list;
    while (next) |chunk| {
        next = chunk.next;

        if (chunk.bytes.len != self.chunk_size) {
            // Was never current, so no append can still look at it.
            self.allocator.free(chunk.bytes);
            self.allocator.destroy(chunk);
        } else if (self.free_count < self.retained_chunks) {
            chunk.next = self.free;
            self.free = chunk;
            self.free_count += 1;
        } else {
            self.allocator.free(chunk.bytes);
            chunk.bytes = &.{};
            chunk.next = self.headers;
            self.headers = chunk;
        }
    }
}

/// Number of bytes ever appended. The caller holds the mutex.
pub fn position(self: *Self) u64 {
    const chunk = self.current.raw;
    return chunk.start + chunk.used(chunk.reserved.load(.monotonic));
}

fn replaceCurrent(self: *Self, next: *Chunk) void {
    self.open(next, self.close());
}

/// Closes the current chunk and returns the position after it.
fn close(self: *Self) u64 {
    const chunk = self.current.raw;
    chunk.end = chunk.used(chunk.reserved.swap(closed, .acq_rel));
    self.push(chunk);

    return chunk.start + chunk.end;
}

/// Makes a chunk current. It accepts records slightly before others can find it, which
/// is harmless: the previous one is closed, so no later record can end up in front.
fn open(self: *Self, chunk: *Chunk, start: u64) void {
    chunk.start = start;
    chunk.next = null;

    chunk.full_at.store(not_full, .monotonic);

    for (&chunk.copied) |*counter| {
        counter.bytes.store(0, .monotonic);
    }

    chunk.reserved.store(0, .release);
    self.current.store(chunk, .release);
}

fn push(self: *Self, chunk: *Chunk) void {
    chunk.next = null;
    if (self.last) |last| {
        last.next = chunk;
    } else {
        self.first = chunk;
    }

    self.last = chunk;
}

fn chunkForAppends(self: *Self) !*Chunk {
    return if (self.free_count > 1) self.takeFree().? else self.newChunk();
}

fn takeFree(self: *Self) ?*Chunk {
    const chunk = self.free orelse return null;
    self.free = chunk.next;
    self.free_count -= 1;

    return chunk;
}

fn newChunk(self: *Self) !*Chunk {
    const bytes = try self.allocator.alloc(u8, self.chunk_size);
    errdefer self.allocator.free(bytes);

    if (self.headers) |chunk| {
        self.headers = chunk.next;
        chunk.bytes = bytes;
        chunk.next = null;

        return chunk;
    }

    const chunk = try self.allocator.create(Chunk);
    chunk.* = .{ .bytes = bytes };

    return chunk;
}
