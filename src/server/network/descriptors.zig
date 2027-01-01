//! Matches the process's open-file limit to the configured number of clients.

const std = @import("std");
const builtin = @import("builtin");
const Logger = @import("../logger.zig");

/// Files the server itself may hold: listener, persistence, logs, and standard streams.
const process_files = 64;

/// Files each worker's event loop holds.
const worker_files = 8;

/// Raises the soft limit towards what `max_clients` needs and warns if it stays too low.
pub fn reserve(logger: *Logger, max_clients: usize, workers: usize) void {
    if (builtin.os.tag == .windows) return;

    const needed = max_clients +| process_files +| workers *| worker_files;
    const available = raise(needed) catch |err| {
        logger.warn("# failed to read the open-file limit: {s}", .{@errorName(err)});
        return;
    };

    if (available < needed) {
        logger.warn(
            "# open-file limit {d} is too low for max_clients={d}; about {d} files are needed, so some clients may have to wait",
            .{ available, max_clients, needed },
        );
    }
}

/// Returns the soft limit after trying to raise it to `needed`.
fn raise(needed: usize) !usize {
    const limit = try std.posix.getrlimit(.NOFILE);
    if (limit.cur >= needed) return std.math.cast(usize, limit.cur) orelse std.math.maxInt(usize);

    // macOS reports an unlimited hard limit, but rejects soft limits above OPEN_MAX.
    const open_max = 10240;
    for ([_]usize{ needed, open_max }) |target| {
        var raised = limit;
        raised.cur = @min(target, limit.max);
        if (raised.cur <= limit.cur) continue;

        std.posix.setrlimit(.NOFILE, raised) catch continue;

        return @intCast(raised.cur);
    }

    return @intCast(limit.cur);
}
