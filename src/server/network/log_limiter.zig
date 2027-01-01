//! Caps how often a repeated event is logged, so that clients cannot flood the log.

const std = @import("std");
const runtime_io = @import("runtime_io");

const LogLimiter = @This();

/// Messages admitted per interval.
burst: u32 = 10,
interval_seconds: i64 = 1,
interval: std.atomic.Value(i64) = .init(-1),
admitted: std.atomic.Value(u32) = .init(0),
suppressed: std.atomic.Value(u32) = .init(0),

/// Returns the number of messages suppressed since the last admitted one,
/// or null if this message must be suppressed too. Safe for concurrent use.
pub fn admit(self: *LogLimiter) ?u32 {
    const seconds = std.Io.Clock.awake.now(runtime_io.get()).toSeconds();
    const interval = @divFloor(seconds, self.interval_seconds);
    if (self.interval.swap(interval, .monotonic) != interval) {
        self.admitted.store(0, .monotonic);
    }

    if (self.admitted.load(.monotonic) < self.burst) {
        _ = self.admitted.fetchAdd(1, .monotonic);
        return self.suppressed.swap(0, .monotonic);
    }

    _ = self.suppressed.fetchAdd(1, .monotonic);

    return null;
}
