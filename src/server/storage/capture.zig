//! Streams a point-in-time view of a fabric to a file while writes continue.
//!
//! `begin` marks the instant being captured. From then on each shard is written
//! out exactly once: by `run`, or by the first mutation that is about to change
//! it. Either way the shard is encoded before it differs from that instant, so
//! the file is consistent although shards are written at different times. A
//! writer waits for at most the shards it touches, never for the whole database.

const std = @import("std");
const fs = @import("fs");
const sync = @import("sync");
const runtime_io = @import("runtime_io");
const types = @import("../../protocol/types.zig");
const Fabric = @import("fabric.zig");
const Shard = @import("shard.zig");

const Capture = @This();

/// Appends the encoding of one entry to the buffer.
pub const Encoder = *const fn (
    output: *std.array_list.Managed(u8),
    key: []const u8,
    value: types.ZType,
    expired_at: i64,
) anyerror!void;

fabric: *Fabric,
file: fs.File,
encode: Encoder,

/// Borrowed staging buffer; its contents are written once it exceeds `chunk_size`.
buffer: *std.array_list.Managed(u8),
chunk_size: usize,

/// Awake-clock milliseconds after which the capture fails with `ShutdownTimeout`.
give_up_at: ?*const std.atomic.Value(i64) = null,
allocator: std.mem.Allocator,

/// Mutations waiting to write out a shard. `run` lets them go first, because the
/// mutex is not fair and would otherwise keep them waiting for many shards.
waiting_writers: std.atomic.Value(usize) = .init(0),

/// Guards every field below. Always acquired after shard locks.
mutex: sync.Mutex = .{},
captured: []bool,
attached: bool = false,

/// First failure; it cancels the capture but never the mutation that hit it.
failure: ?anyerror = null,
entries: usize = 0,
checksum: std.hash.Crc32 = .init(),

pub fn init(
    allocator: std.mem.Allocator,
    fabric: *Fabric,
    file: fs.File,
    encode: Encoder,
    buffer: *std.array_list.Managed(u8),
    chunk_size: usize,
) !Capture {
    const captured = try allocator.alloc(bool, fabric.shards.len);
    @memset(captured, false);

    return .{
        .fabric = fabric,
        .file = file,
        .encode = encode,
        .buffer = buffer,
        .chunk_size = chunk_size,
        .allocator = allocator,
        .captured = captured,
    };
}

/// Fixes the captured instant. The capture must stay at this address until `end`.
/// Waits for mutations already holding shard locks, including multi-shard ones.
pub fn begin(self: *Capture) !void {
    try self.fabric.attachCapture(self);
    self.attached = true;
}

/// Like `begin` for a caller that holds all shard locks.
pub fn beginLocked(self: *Capture) !void {
    try self.fabric.attachCaptureLocked(self);
    self.attached = true;
}

/// Writes every shard that no mutation has written yet.
/// Stops with `Canceled` when `running` becomes false.
pub fn run(self: *Capture, running: ?*const std.atomic.Value(bool)) !void {
    for (self.fabric.shards, 0..) |*shard, index| {
        if (running) |flag| {
            if (!flag.load(.acquire)) return error.Canceled;
        }

        while (self.waiting_writers.load(.acquire) != 0) {
            runtime_io.sleepNanoseconds(20 * std.time.ns_per_us);
        }

        shard.lock.lockShared();
        defer shard.lock.unlockShared();

        self.mutex.lock();
        defer self.mutex.unlock();

        self.writeOnce(index, shard);
    }

    self.end();
    if (self.failure) |err| return err;

    try self.flushBuffer();
}

/// Detaches from the fabric; later mutations no longer see this capture.
pub fn end(self: *Capture) void {
    if (!self.attached) return;

    self.fabric.detachCapture(self);
    self.attached = false;
}

pub fn deinit(self: *Capture) void {
    self.end();
    self.allocator.free(self.captured);
}

/// Writes one shard if it is still pending, before a mutation changes it.
/// The caller holds the shard's exclusive lock.
pub fn captureShard(self: *Capture, index: usize, shard: *Shard) void {
    const protection = runtime_io.blockCancellation();
    defer runtime_io.restoreCancellation(protection);

    {
        _ = self.waiting_writers.fetchAdd(1, .acq_rel);
        defer _ = self.waiting_writers.fetchSub(1, .acq_rel);

        self.mutex.lock();
    }

    defer self.mutex.unlock();

    self.writeOnce(index, shard);
}

/// The caller holds `mutex` and the shard's lock, and has not changed the shard
/// since acquiring it.
fn writeOnce(self: *Capture, index: usize, shard: *Shard) void {
    if (self.captured[index] or self.failure != null) return;

    self.captured[index] = true;

    self.writeShard(shard) catch |err| {
        self.failure = err;
    };
}

fn writeShard(self: *Capture, shard: *Shard) !void {
    const now = self.fabric.expiryTime();
    var iterator = shard.map.iterator();
    var visited: usize = 0;
    try self.checkDeadline();

    while (iterator.next()) |node| {
        visited += 1;
        if (visited % 256 == 0) {
            try self.checkDeadline();
        }

        if (node.isExpired(now)) continue;

        const start = self.buffer.items.len;
        try self.encode(self.buffer, node.key(), node.value(), node.expired_at);
        self.checksum.update(self.buffer.items[start..]);
        self.entries += 1;

        if (self.buffer.items.len >= self.chunk_size) {
            try self.flushBuffer();
        }
    }
}

/// Fails once the time allowed for this capture has passed.
pub fn checkDeadline(self: *const Capture) error{ShutdownTimeout}!void {
    const limit = self.give_up_at orelse return;
    if (runtime_io.awakeMilliseconds() >= limit.load(.acquire)) return error.ShutdownTimeout;
}

fn flushBuffer(self: *Capture) !void {
    if (self.buffer.items.len == 0) return;

    try self.checkDeadline();
    try self.file.writeAll(self.buffer.items);
    self.buffer.clearRetainingCapacity();
}
