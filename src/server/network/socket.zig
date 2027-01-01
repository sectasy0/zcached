//! Small socket read/write adapters using the caller-supplied I/O implementation.

const std = @import("std");

/// Socket-level errors, with explicit detection of a zero-progress write.
pub const Error = std.Io.net.Stream.Reader.Error ||
    std.Io.net.Stream.Writer.Error ||
    std.Io.OperateTimeoutError ||
    error{WriteZero};

pub fn deadline(io: std.Io, milliseconds: u32) std.Io.Timeout {
    if (milliseconds == 0) return .none;

    return .{ .deadline = std.Io.Clock.Timestamp.now(io, .awake).addDuration(.{
        .raw = .fromMilliseconds(milliseconds),
        .clock = .awake,
    }) };
}

/// Returns the timeout that expires first. Both must be `.none` or deadlines on the same clock.
pub fn earlier(a: std.Io.Timeout, b: std.Io.Timeout) std.Io.Timeout {
    if (a == .none) return b;
    if (b == .none) return a;

    return if (a.deadline.raw.nanoseconds <= b.deadline.raw.nanoseconds) a else b;
}

/// Reports whether a deadline has passed; `.none` never expires.
pub fn expired(io: std.Io, timeout: std.Io.Timeout) bool {
    return timeout != .none and timeout.deadline.durationFromNow(io).raw.nanoseconds <= 0;
}

/// Reads into one mutable buffer; an empty destination succeeds without I/O.
/// `error.Timeout` means that no byte was consumed, so the read can be repeated.
pub fn read(
    io: std.Io,
    socket: std.Io.net.Stream,
    buffer: []u8,
    timeout: std.Io.Timeout,
) Error!usize {
    if (buffer.len == 0) return 0;

    var vectors = [_][]u8{buffer};
    if (timeout == .none) return socket.read(io, &vectors);
    if (expired(io, timeout)) return error.Timeout;

    var storage: [1]std.Io.Operation.Storage = undefined;
    var batch: std.Io.Batch = .init(&storage);
    batch.addAt(0, .{ .net_read = .{
        .socket_handle = socket.socket.handle,
        .data = &vectors,
    } });

    batch.awaitConcurrent(io, timeout) catch |err| if (err != error.Timeout) return err;

    // The read may complete while the timeout cancels it; its bytes must not be lost.
    const completion = batch.next() orelse return error.Timeout;

    return (try completion.result.net_read).data_len;
}

/// Writes one buffer once; empty writes succeed and a zero-byte result is an error.
pub fn write(io: std.Io, socket: std.Io.net.Stream, bytes: []const u8) Error!usize {
    return writeTimed(io, socket, bytes, .none);
}

pub fn writeTimed(
    io: std.Io,
    socket: std.Io.net.Stream,
    bytes: []const u8,
    timeout: std.Io.Timeout,
) Error!usize {
    if (bytes.len == 0) return 0;

    return writeSlicesTimed(io, socket, &.{bytes}, timeout);
}

/// Like `writeTimed` for bytes in several places, at least one of which is not empty.
pub fn writeSlicesTimed(
    io: std.Io,
    socket: std.Io.net.Stream,
    slices: []const []const u8,
    timeout: std.Io.Timeout,
) Error!usize {
    if (expired(io, timeout)) return error.Timeout;

    const count = try (try io.operateTimeout(
        .{ .net_write = .{
            .socket_handle = socket.socket.handle,
            .data = slices,
            .splat = 1,
        } },
        timeout,
    )).net_write;

    if (count == 0) return error.WriteZero;

    return count;
}

/// Repeats partial writes until every byte is sent or a socket error occurs.
pub fn writeAll(
    io: std.Io,
    socket: std.Io.net.Stream,
    bytes: []const u8,
    timeout: std.Io.Timeout,
) Error!void {
    var written: usize = 0;
    while (written < bytes.len) {
        written += try writeTimed(
            io,
            socket,
            bytes[written..],
            timeout,
        );
    }
}
