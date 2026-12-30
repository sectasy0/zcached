//! Buffered request and response I/O for one accepted client connection.
const std = @import("std");
const assert = std.debug.assert;
const Address = @import("address.zig").Address;

// Local modules
const consts = @import("consts.zig");
const server = @import("stream_server.zig");
const socket = @import("socket.zig");
const Stream = @import("stream.zig").Stream;
const Auth = @import("../auth.zig");
const frame = @import("../../protocol/frame.zig");

/// Current connection type, used by methods returning or mutating this value.
const Self = @This();
/// Upper bound for the adaptive size of a single socket read.
const max_read_chunk: usize = 64 * 1024;
/// Capacity above which a buffer is released once the client goes quiet, unless
/// `client_buffer` is larger.
const max_quiet_capacity: usize = 128 * 1024;
/// How long a client must be quiet. Busy clients keep their large buffers.
const quiet_ms = 1000;

/// Stream abstraction over the socket handle.
stream: Stream,
/// Remote address of the connected client.
address: Address,

/// Accumulator holding received bytes until the request processor consumes them.
accumulator: std.array_list.Managed(u8),
/// Index of the first unread byte; earlier bytes may remain until compaction is needed.
receive_start: usize = 0,
/// Boundary search for the frame beginning at `receive_start`.
scanner: frame.Scanner = .{},
/// Configured initial size of the buffers and of a single read.
initial_buffer: usize,
/// Current read size, increased after full reads up to `max_read_chunk`.
read_chunk: usize,
/// Bytes returned by the most recent socket read, including a rejected over-limit read.
last_read_bytes: usize = 0,
/// Accumulator containing response bytes awaiting transmission.
tx_accumulator: std.array_list.Managed(u8),
auth: Auth.Session = .{},
/// Set when the connection must be closed after its pending responses are sent.
closing: bool = false,

// --- Lifecycle ---

/// Initializes per-connection buffers of `client_buffer` bytes; the accepted stream remains owned by the caller.
pub fn init(
    allocator: std.mem.Allocator,
    incoming: server.Connection,
    client_buffer: usize,
) !Self {
    assert(client_buffer > 0);

    var accumulator = try std.array_list.Managed(u8).initCapacity(allocator, client_buffer);
    errdefer accumulator.deinit();

    return .{
        .stream = incoming.stream,
        .address = incoming.address,
        .accumulator = accumulator,
        .initial_buffer = client_buffer,
        .read_chunk = client_buffer,
        .tx_accumulator = try .initCapacity(allocator, client_buffer),
        .auth = .{ .source = incoming.address },
    };
}

/// Releases the request and response buffers; does not close the transport.
pub fn deinit(self: *Self) void {
    self.accumulator.deinit();
    self.tx_accumulator.deinit();
}

/// Returns a writer that appends response bytes to this connection's output buffer.
pub fn out(self: *Self) OutWriter {
    return .{ .list = &self.tx_accumulator };
}

pub const OutWriter = struct {
    /// Destination buffer, valid only while the owning connection remains alive.
    list: *std.array_list.Managed(u8),

    /// Appends all bytes, returning allocation failure if the buffer cannot grow.
    pub fn writeAll(self: OutWriter, bytes: []const u8) !void {
        try self.list.appendSlice(bytes);
    }

    /// Appends one byte to the pending response.
    pub fn writeByte(self: OutWriter, byte: u8) !void {
        try self.list.append(byte);
    }

    /// Formats and appends response data using Zig's formatting rules.
    pub fn print(self: OutWriter, comptime format: []const u8, args: anytype) !void {
        try self.list.print(format, args);
    }
};

// --- I/O Operations ---

/// Reads more request bytes, enforcing the limit on unread data and requiring a frame terminator.
pub fn readPending(self: *Self, max_size: usize) !void {
    return self.readPendingTimed(max_size, .none);
}

pub fn readPendingTimed(self: *Self, max_size: usize, timeout: std.Io.Timeout) !void {
    self.last_read_bytes = 0;
    const pending_len = self.accumulator.items.len - self.receive_start;
    if (pending_len > max_size) return error.MessageTooLarge;

    const remaining = max_size - pending_len;
    const read_capacity = if (remaining < self.read_chunk)
        remaining + 1
    else
        self.read_chunk;

    if (self.receive_start > 0 and self.accumulator.capacity - self.accumulator.items.len < read_capacity) {
        std.mem.copyForwards(
            u8,
            self.accumulator.items,
            self.accumulator.items[self.receive_start..],
        );
        self.accumulator.shrinkRetainingCapacity(pending_len);
        self.receive_start = 0;
    }

    try self.accumulator.ensureUnusedCapacity(read_capacity);
    const old_len = self.accumulator.items.len;
    const read_buffer = self.accumulator.items.ptr[old_len .. old_len + read_capacity];
    const read_size = try self.stream.readTimed(read_buffer, timeout);
    self.last_read_bytes = read_size;
    if (read_size == 0) return error.ConnectionClosed;

    if (read_size > remaining) return error.MessageTooLarge;

    self.accumulator.items.len += read_size;
    if (read_size == self.read_chunk) {
        self.read_chunk = @min(
            self.read_chunk * 2,
            @max(max_read_chunk, self.initial_buffer),
        );
    }

    // The processor consumes complete frames before the next read.
    if (!self.hasPendingFrame()) return error.IncompleteMessage;
}

/// Like `readPendingTimed`, but releases oversized buffers while the client is quiet.
pub fn readPendingQuiet(self: *Self, max_size: usize, timeout: std.Io.Timeout) !void {
    if (self.hasExcessCapacity()) {
        const quiet = socket.earlier(
            timeout,
            socket.deadline(self.stream.io, quiet_ms),
        );
        if (self.readPendingTimed(max_size, quiet)) |_| return else |err| {
            if (err != error.Timeout) return err;
            self.releaseExcessCapacity();
        }
    }
    return self.readPendingTimed(max_size, timeout);
}

/// Capacity a quiet connection may keep. Growing an array reserves up to half as
/// much again, which must not count as excess right after a release.
fn quietCapacity(self: *const Self) usize {
    return @max(max_quiet_capacity, self.initial_buffer *| 2);
}

fn hasExcessCapacity(self: *const Self) bool {
    const unread = self.accumulator.items.len - self.receive_start;
    return self.accumulator.capacity - unread > self.quietCapacity() or
        self.tx_accumulator.capacity - self.tx_accumulator.items.len > self.quietCapacity();
}

fn releaseExcessCapacity(self: *Self) void {
    const unread = self.accumulator.items.len - self.receive_start;
    if (self.accumulator.capacity - unread > self.quietCapacity()) {
        std.mem.copyForwards(
            u8,
            self.accumulator.items,
            self.accumulator.items[self.receive_start..],
        );
        self.receive_start = 0;
        self.accumulator.shrinkAndFree(unread);
    }

    if (self.tx_accumulator.capacity - self.tx_accumulator.items.len > self.quietCapacity()) {
        self.tx_accumulator.shrinkAndFree(self.tx_accumulator.items.len);
    }
}

/// Reports whether the next frame cannot be a request because no value starts
/// with its first byte. Browsers and other protocols send such input. Stray
/// line breaks and empty frames are ordinary malformed frames instead.
pub fn hasForeignInput(self: *const Self) bool {
    if (!self.hasUnread()) return false;
    return switch (self.accumulator.items[self.receive_start]) {
        '\r', '\n', consts.EXT_CHAR => false,
        else => |byte| !frame.isMarker(byte),
    };
}

/// Drops all unread input.
pub fn discardInput(self: *Self) void {
    self.receive_start = self.accumulator.items.len;
    self.scanner = .{};
    self.releaseConsumed();
}

/// Reports whether at least one complete request frame remains unread.
pub fn hasPendingFrame(self: *Self) bool {
    if (frame.plainGet(self.accumulator.items[self.receive_start..]) != null) {
        return true;
    }

    return self.scanner.scan(self.accumulator.items[self.receive_start..]) != null;
}

/// Returns the next complete frame without its delimiter and marks it consumed.
/// The slice stays valid until the next read or `releaseConsumed`.
pub fn takeFrame(self: *Self) ?[]u8 {
    const unread = self.accumulator.items[self.receive_start..];
    const length = self.scanner.scan(unread) orelse return null;
    self.receive_start += length + 1;
    self.scanner = .{};
    return unread[0..length];
}

/// Returns the key if the next frame is a plain GET, and marks the frame consumed.
/// The key stays valid as long as the result of `takeFrame`.
pub fn takePlainGet(self: *Self) ?[]const u8 {
    const get = frame.plainGet(self.accumulator.items[self.receive_start..]) orelse {
        return null;
    };
    self.receive_start += get.length;
    self.scanner = .{};
    return get.key;
}

/// Empties the receive buffer once every buffered byte has been consumed.
pub fn releaseConsumed(self: *Self) void {
    if (self.receive_start != self.accumulator.items.len) return;

    self.accumulator.clearRetainingCapacity();
    self.receive_start = 0;
}

/// Reports whether bytes of an unfinished or unprocessed frame are buffered.
pub fn hasUnread(self: *const Self) bool {
    return self.receive_start < self.accumulator.items.len;
}

/// Sends the full buffered response and retains buffer capacity for later writes.
pub fn writePending(self: *Self) !void {
    try self.stream.writeAll(self.tx_accumulator.items);
    self.tx_accumulator.clearRetainingCapacity();
}

pub fn writePendingTimed(self: *Self, timeout: std.Io.Timeout) !void {
    var written: usize = 0;
    while (written < self.tx_accumulator.items.len) {
        written += try self.stream.writeTimed(
            self.tx_accumulator.items[written..],
            timeout,
        );
    }
    self.tx_accumulator.clearRetainingCapacity();
}
