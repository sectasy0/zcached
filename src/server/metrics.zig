//! Atomically updated runtime counters exposed through the INFO command.

const std = @import("std");

const Metrics = @This();

connections_accepted: std.atomic.Value(usize) = .init(0),
connections_active: std.atomic.Value(usize) = .init(0),
connections_closed: std.atomic.Value(usize) = .init(0),
connections_rejected: std.atomic.Value(usize) = .init(0),
commands_total: Counter = .{},
command_errors_total: Counter = .{},
auth_failures_total: std.atomic.Value(usize) = .init(0),
authorization_denials_total: std.atomic.Value(usize) = .init(0),
auth_timeouts_total: std.atomic.Value(usize) = .init(0),
auth_reload_total: std.atomic.Value(usize) = .init(0),
auth_reload_failures_total: std.atomic.Value(usize) = .init(0),
malformed_requests_total: std.atomic.Value(usize) = .init(0),
memory_limit_rejections_total: std.atomic.Value(usize) = .init(0),
request_limit_rejections_total: std.atomic.Value(usize) = .init(0),
response_limit_rejections_total: std.atomic.Value(usize) = .init(0),
read_timeouts_total: std.atomic.Value(usize) = .init(0),
request_bytes_total: Counter = .{},
response_bytes_total: Counter = .{},
response_batches_total: Counter = .{},
write_errors_total: std.atomic.Value(usize) = .init(0),

/// A counter that every worker updates for each batch of commands. Threads add to
/// different cache lines, because sharing one costs more than a short command.
pub const Counter = struct {
    cells: [32]Cell = @splat(.{}),

    const Cell = struct {
        value: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(0),
    };

    var threads: std.atomic.Value(usize) = .init(0);
    threadlocal var thread_cell: ?usize = null;

    pub fn add(self: *Counter, count: usize) void {
        const index = thread_cell orelse assign: {
            const index = threads.fetchAdd(1, .monotonic) % self.cells.len;
            thread_cell = index;

            break :assign index;
        };

        _ = self.cells[index].value.fetchAdd(count, .monotonic);
    }

    pub fn load(self: *const Counter, comptime order: std.builtin.AtomicOrder) usize {
        var total: usize = 0;
        for (&self.cells) |*cell| {
            total +%= cell.value.load(order);
        }

        return total;
    }
};

/// Counts of one connection's commands that the shared counters do not include yet.
/// Updating a counter that all workers share costs more than a short command.
pub const Batch = struct {
    commands: usize = 0,
    errors: usize = 0,
};

pub fn connectionOpened(self: *Metrics) void {
    _ = self.connections_accepted.fetchAdd(1, .monotonic);
    _ = self.connections_active.fetchAdd(1, .monotonic);
}

pub fn connectionClosed(self: *Metrics) void {
    _ = self.connections_active.fetchSub(1, .monotonic);
    _ = self.connections_closed.fetchAdd(1, .monotonic);
}

/// Counts a connection that was closed because of the client limit.
pub fn connectionRejected(self: *Metrics) void {
    _ = self.connections_rejected.fetchAdd(1, .monotonic);
}

/// Adds the counts of `batch` to the totals and clears it.
pub fn commandsCompleted(self: *Metrics, batch: *Batch) void {
    if (batch.commands != 0) {
        self.commands_total.add(batch.commands);
    }

    if (batch.errors != 0) {
        self.command_errors_total.add(batch.errors);
    }

    batch.* = .{};
}

/// Counts a failure in `batch`, and rarer kinds of failures right away.
pub fn commandFailed(self: *Metrics, batch: *Batch, err: anyerror) void {
    batch.errors += 1;

    switch (err) {
        error.Unprocessable,
        error.InvalidLength,
        error.InvalidType,
        error.InvalidKey,
        error.PayloadExceeded,
        => _ = self.malformed_requests_total.fetchAdd(1, .monotonic),
        error.MemoryLimitExceeded => _ = self.memory_limit_rejections_total.fetchAdd(1, .monotonic),
        error.ResponseTooLarge => _ = self.response_limit_rejections_total.fetchAdd(1, .monotonic),
        error.InvalidCredentials,
        error.AuthRateLimited,
        error.AuthTimeout,
        error.NoAuth,
        => _ = self.auth_failures_total.fetchAdd(1, .monotonic),
        else => {},
    }
}

pub fn requestBytes(self: *Metrics, count: usize) void {
    self.request_bytes_total.add(count);
}

pub fn requestLimitRejected(self: *Metrics) void {
    _ = self.request_limit_rejections_total.fetchAdd(1, .monotonic);
}

pub fn responseBatch(self: *Metrics, count: usize) void {
    self.response_bytes_total.add(count);
    self.response_batches_total.add(1);
}

pub fn readTimeout(self: *Metrics) void {
    _ = self.read_timeouts_total.fetchAdd(1, .monotonic);
}

pub fn authorizationDenied(self: *Metrics) void {
    _ = self.authorization_denials_total.fetchAdd(1, .monotonic);
}

pub fn authTimeout(self: *Metrics) void {
    _ = self.auth_timeouts_total.fetchAdd(1, .monotonic);
}

pub fn authReloaded(self: *Metrics) void {
    _ = self.auth_reload_total.fetchAdd(1, .monotonic);
}

pub fn authReloadFailed(self: *Metrics) void {
    _ = self.auth_reload_failures_total.fetchAdd(1, .monotonic);
}

pub fn writeFailed(self: *Metrics) void {
    _ = self.write_errors_total.fetchAdd(1, .monotonic);
}
