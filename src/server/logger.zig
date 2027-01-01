//! Formats, queues, and writes server logs and optional network payload records.
//!
//! Callers format a record and append it to a bounded in-memory queue without taking a
//! lock. After `start`, a dedicated thread writes queued records in batches, so a slow
//! disk delays neither requests nor persistence work. A full queue drops records and
//! reports how many were lost.

const std = @import("std");
const fs = @import("fs");
const utils = @import("utils.zig");
const builtin = @import("builtin");
const runtime_io = @import("runtime_io");
const sync = @import("sync");
const LogConfig = @import("config.zig").LogConfig;
const RecordQueue = @import("record_queue.zig");

/// Serializes formatted log output and owns the underlying log destinations.
pub const Logger = @This();

/// Default file path used when the caller does not specify a log destination.
pub const DEFAULT_PATH: []const u8 = "./log/zcached.log";

/// Longest message or payload prefix kept in one record, before escaping.
pub const max_text_bytes: usize = 4096;
const queue_capacity = 4 * 1024 * 1024;

/// Longest record: every byte escaped, the prefix, and the length of the whole text.
const max_record_bytes = 4 * max_text_bytes + 128;

/// Log files can contain stored data, so only the server account may read them.
const file_permissions: std.Io.File.Permissions = if (builtin.os.tag == .windows)
    .default_file
else
    .fromMode(0o600);

/// Severity labels written to the log.
pub const LogLevel = enum {
    /// Diagnostic details useful during development.
    Debug,

    /// Normal lifecycle and operational events.
    Info,

    /// Recoverable problems that may need attention.
    Warning,

    /// Failures that prevent an operation from completing.
    Error,
};

/// Direction of a network payload log record.
pub const EType = enum {
    /// Bytes received from a client.
    Request,

    /// Bytes sent to a client.
    Response,
};

/// State of the writer thread.
const Activity = enum(u32) {
    /// Looks at the queue again before it sleeps.
    awake,

    /// Sleeps until there is a record.
    idle,

    /// Sleeps until a record is due or the flush interval ends.
    waiting,
};

/// Allocator for batches.
allocator: std.mem.Allocator,

/// Minimum operational severity; payload logging is configured separately.
level: LogLevel = .Info,

/// Longest time a payload record may wait for its batch to fill.
flush_interval_ms: u32 = 1000,

/// Queued bytes that make waiting payload records due.
batch_size: usize = 64 * 1024,

/// Most bytes written at once.
max_batch_size: usize = 256 * 1024,

/// Most bytes waiting to be written, up to `queue_capacity`. Warnings and errors may use
/// all of them, other records only half.
max_queued_bytes: usize = queue_capacity,

/// Complete formatted lines waiting to be written.
queue: RecordQueue,

/// Records before this position should be written without waiting for more.
due_until: std.atomic.Value(u64) = .init(0),

/// Records lost since the last report in the log.
dropped: std.atomic.Value(usize) = .init(0),

/// Records lost since startup.
dropped_total: std.atomic.Value(usize) = .init(0),

/// Tells the writer thread to exit once the queue is empty.
stopping: std.atomic.Value(bool) = .init(false),

/// Held while taking records from the queue and writing them. Callers only take it before
/// `start` and after `stop`, when they write their records themselves.
write_mutex: sync.Mutex = .{},

/// Batch being written.
batch: std.array_list.Managed(u8),

/// What the writer thread is doing; it sleeps on this value.
activity: std.atomic.Value(Activity) = .init(.awake),

/// Writer thread, present between `start` and `stop`.
thread: ?std.Thread = null,

/// Append-only log file.
file: fs.File = undefined,

/// Optional stderr mirror, disabled in tests and unless requested.
stdout: ?fs.File = null,

/// Destination path used to open `file`.
log_path: []const u8 = DEFAULT_PATH,

/// Opens the log file. Records are written synchronously until `start`.
pub fn init(allocator: std.mem.Allocator, file_path: ?[]const u8, sout: bool) !Logger {
    var queue: RecordQueue = try .init(queue_capacity);
    errdefer queue.deinit();

    var batch: std.array_list.Managed(u8) = try .initCapacity(allocator, max_record_bytes);
    errdefer batch.deinit();

    var logger = Logger{
        .allocator = allocator,
        .queue = queue,
        .batch = batch,
        .log_path = file_path orelse DEFAULT_PATH,
        .stdout = if (sout and !builtin.is_test) fs.File.stderr() else null,
    };

    utils.createPath(logger.log_path);

    logger.file = try fs.cwd().createFile(
        logger.log_path,
        .{ .read = true, .truncate = false, .permissions = file_permissions },
    );

    var timestamp: [40]u8 = undefined;
    const t_size = utils.timestampf(&timestamp);

    std.debug.print(
        "INFO [{s}] event=logger_initialized log_path={s}\n",
        .{ timestamp[0..t_size], logger.log_path },
    );

    return logger;
}

/// Applies severity, batching, and buffer settings.
pub fn configure(self: *Logger, config: LogConfig) !void {
    self.level = switch (config.level) {
        .debug => .Debug,
        .info => .Info,
        .warning => .Warning,
        .@"error" => .Error,
    };

    self.flush_interval_ms = config.flush_interval_ms;
    self.batch_size = config.batch_size;
    self.max_batch_size = @max(config.max_buffer_size, max_record_bytes);
    try self.batch.ensureTotalCapacityPrecise(@max(config.buffer_size, max_record_bytes));
}

/// Records an error-severity message.
pub fn err(self: *Logger, comptime format: []const u8, args: anytype) void {
    self.log(.Error, format, args);
}

/// Records a warning-severity message.
pub fn warn(self: *Logger, comptime format: []const u8, args: anytype) void {
    self.log(.Warning, format, args);
}

/// Records an informational message.
pub fn info(self: *Logger, comptime format: []const u8, args: anytype) void {
    self.log(.Info, format, args);
}

/// Records a debug-severity message.
pub fn debug(self: *Logger, comptime format: []const u8, args: anytype) void {
    self.log(.Debug, format, args);
}

/// Moves writes to a dedicated thread. The logger must not move until `stop`.
pub fn start(self: *Logger) !void {
    if (self.thread != null) return;

    self.stopping.store(false, .monotonic);
    self.thread = try std.Thread.spawn(.{}, writeLoop, .{self});
}

/// Writes everything queued and joins the writer thread.
/// Later records are written synchronously again.
pub fn stop(self: *Logger) void {
    const thread = self.thread orelse return;
    self.stopping.store(true, .seq_cst);
    self.wake(self.activity.load(.seq_cst));
    thread.join();
    self.thread = null;
}

/// Records a message at the given severity.
pub fn log(self: *Logger, level: LogLevel, comptime format: []const u8, args: anytype) void {
    if (@backingInt(level) < @backingInt(self.level)) return;

    const normalized_format = comptime if (std.mem.startsWith(u8, format, "# ") or
        std.mem.startsWith(u8, format, "* "))
        format[2..]
    else
        format;

    var writer: std.Io.Writer = .fixed(&scratch.text);
    const length = if (writer.print(normalized_format, args)) |_|
        writer.end
    else |_|
        std.fmt.count(normalized_format, args);

    self.submit(level, scratch.format(level, "", &.{writer.buffered()}, length), true);
}

/// Records a network payload. Tokens must be filtered out by the caller.
pub fn logEvent(self: *Logger, etype: EType, payload: []const u8) void {
    self.logEventParts(etype, &.{payload});
}

/// Like `logEvent` for a payload in several places. Copies what it records before it
/// returns, so the parts need not outlive the call.
pub fn logEventParts(self: *Logger, etype: EType, payload: []const []const u8) void {
    var length: usize = 0;
    for (payload) |part| {
        length += part.len;
    }

    self.submit(
        .Info,
        scratch.format(
            .Info,
            switch (etype) {
                .Request => "> request: ",
                .Response => "< response: ",
            },
            payload,
            length,
        ),
        false,
    );
}

/// Memory for the record that a thread is formatting. Too large for a fiber stack;
/// formatting never yields, so the fibers of a thread can share it.
threadlocal var scratch: Scratch = .{};

const Scratch = struct {
    text: [max_text_bytes]u8 = undefined,
    record: [max_record_bytes]u8 = undefined,
    end: usize = 0,

    /// Cached timestamp text reused until the current second changes.
    timestamp: [40]u8 = undefined,
    timestamp_len: usize = 0,
    timestamp_second: ?i64 = null,

    /// Returns the timestamped severity prefix and the escaped, bounded text as one line.
    /// It is valid until the next call.
    fn format(
        self: *Scratch,
        level: LogLevel,
        label: []const u8,
        text: []const []const u8,
        length: usize,
    ) []const u8 {
        const second = runtime_io.timestamp();
        if (self.timestamp_second == null or self.timestamp_second.? != second) {
            self.timestamp_len = utils.timestampf(&self.timestamp);
            self.timestamp_second = second;
        }

        self.end = 0;

        self.append(switch (level) {
            .Debug => "DEBUG [",
            .Info => "INFO [",
            .Warning => "WARN [",
            .Error => "ERROR [",
        });

        self.append(self.timestamp[0..self.timestamp_len]);
        self.append("] ");
        self.append(label);

        var remaining = max_text_bytes;
        for (text) |part| {
            const kept = part[0..@min(part.len, remaining)];
            self.appendEscaped(kept);
            remaining -= kept.len;
        }

        if (length > max_text_bytes) {
            self.print("... ({d} bytes)", .{length});
        }

        self.append("\n");

        return self.record[0..self.end];
    }

    fn append(self: *Scratch, bytes: []const u8) void {
        @memcpy(self.record[self.end..][0..bytes.len], bytes);
        self.end += bytes.len;
    }

    fn print(self: *Scratch, comptime text: []const u8, args: anytype) void {
        self.end += (std.fmt.bufPrint(self.record[self.end..], text, args) catch unreachable).len;
    }

    /// Appends text with every byte outside printable ASCII escaped, so that a
    /// record is always one line and cannot drive a terminal.
    fn appendEscaped(self: *Scratch, text: []const u8) void {
        var start_index: usize = 0;
        for (text, 0..) |byte, index| {
            if (std.ascii.isPrint(byte)) continue;

            self.append(text[start_index..index]);
            start_index = index + 1;

            switch (byte) {
                '\r' => self.append("\\r"),
                '\n' => self.append("\\n"),
                '\t' => self.append("\\t"),
                else => self.print("\\x{x:0>2}", .{byte}),
            }
        }

        self.append(text[start_index..]);
    }
};

/// Queues one record or counts it as dropped.
fn submit(self: *Logger, level: LogLevel, record: []const u8, urgent: bool) void {
    const share: usize = if (@backingInt(level) >= @backingInt(LogLevel.Warning)) 1 else 2;
    const end = self.queue.push(record, self.max_queued_bytes / share) orelse {
        self.drop(1);
        return;
    };

    if (self.thread == null) return self.flush();

    const due = urgent or self.queue.used() >= self.batch_size;
    if (due) {
        _ = self.due_until.fetchMax(end, .seq_cst);
    }

    // The writer announces its sleep before it looks at the queue for the last time, so
    // one that is awake here will still find this record.
    const activity = self.activity.load(.seq_cst);
    if (activity == .idle or activity == .waiting and due) {
        self.wake(activity);
    }
}

/// Wakes the writer thread if it is still in the given state.
fn wake(self: *Logger, activity: Activity) void {
    if (self.activity.cmpxchgStrong(
        activity,
        .awake,
        .seq_cst,
        .monotonic,
    ) != null) {
        return;
    }

    runtime_io.get().futexWake(Activity, &self.activity.raw, 1);
}

/// Counts lost records.
fn drop(self: *Logger, count: usize) void {
    _ = self.dropped.fetchAdd(count, .monotonic);
    _ = self.dropped_total.fetchAdd(count, .monotonic);
}

fn isDue(self: *Logger) bool {
    return self.flush_interval_ms == 0 or self.due_until.load(.seq_cst) > self.queue.head.raw;
}

/// Writes batches until `stop`, sleeping while nothing is due.
fn writeLoop(self: *Logger) void {
    const io = runtime_io.get();
    while (true) {
        if (self.queue.isReady() and self.isDue()) {
            self.flush();
            continue;
        }

        const activity: Activity = if (self.queue.isReady()) .waiting else .idle;
        self.activity.store(activity, .seq_cst);

        // Look again: whoever saw this thread awake relies on it.
        const stopping = self.stopping.load(.seq_cst);
        const ready = self.queue.isReady();
        if (stopping or ready and (activity == .idle or self.isDue())) {
            self.activity.store(.awake, .seq_cst);
            if (!stopping) continue;

            self.flush();

            return;
        }

        switch (activity) {
            .awake => unreachable,
            .idle => io.futexWaitUncancelable(Activity, &self.activity.raw, activity),
            .waiting => {
                io.futexWaitTimeout(Activity, &self.activity.raw, activity, .{
                    .duration = .{
                        .raw = .fromMilliseconds(self.flush_interval_ms),
                        .clock = .awake,
                    },
                }) catch {};

                if (self.activity.load(.seq_cst) == .waiting) {
                    self.flush();
                }
            },
        }

        self.activity.store(.awake, .seq_cst);
    }
}

/// Writes everything queued so far, followed by a report of dropped records.
pub fn flush(self: *Logger) void {
    self.write_mutex.lock();
    defer self.write_mutex.unlock();

    const end = self.queue.tail.load(.acquire);
    while (self.queue.head.raw < end) {
        // A smaller batch also works: there is always room for a record.
        self.batch.ensureTotalCapacityPrecise(@min(
            self.max_batch_size,
            self.queue.used(),
        )) catch {};

        const records = self.queue.drain(&self.batch);
        if (records == 0) break;

        self.writeBatch() catch self.drop(records);
    }

    const dropped = self.dropped.swap(0, .monotonic);
    if (dropped == 0) return;

    var buffer: [64]u8 = undefined;
    const report = std.fmt.bufPrint(
        &buffer,
        "event=log_records_dropped count={d}",
        .{dropped},
    ) catch unreachable;

    self.batch.appendSliceAssumeCapacity(scratch.format(.Warning, "", &.{report}, report.len));

    self.writeBatch() catch {
        _ = self.dropped.fetchAdd(dropped, .monotonic);
    };
}

/// Writes and clears `batch`.
fn writeBatch(self: *Logger) !void {
    defer self.batch.clearRetainingCapacity();

    if (self.stdout) |stdout| {
        stdout.writeAll(self.batch.items) catch |e| {
            std.log.err("# failed to mirror log records: {any}", .{e});
        };
    }

    self.appendToFile() catch |e| {
        std.log.err("# failed to write log records: {any}", .{e});
        return e;
    };
}

/// Appends the batch at the current end of the file, which external rotation may have moved.
fn appendToFile(self: *Logger) !void {
    try self.file.seekFromEnd(0);
    try self.file.writeAll(self.batch.items);
}

/// Writes queued records and releases owned resources.
pub fn deinit(self: *Logger) void {
    self.stop();
    self.flush();
    self.queue.deinit();
    self.batch.deinit();
    self.file.close();
}

/// Appends a panic message and the current stack trace to the log at `path`.
/// Uses its own handle and the debug I/O, because the runtime may be the part that failed.
pub fn writePanic(path: []const u8, msg: []const u8, first_address: usize) !void {
    const io = std.Options.debug_io;
    const file = try std.Io.Dir.cwd().createFile(io, path, .{
        .truncate = false,
        .permissions = file_permissions,
    });
    defer file.close(io);

    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buffer);

    // Unlike `stat`, this needs no read access on Windows.
    try file_writer.seekTo(try file.length(io));

    const writer = &file_writer.interface;
    try writer.print("== PANIC ==\n{s}\n", .{msg});

    try std.debug.writeCurrentStackTrace(
        .{ .first_address = first_address },
        .{ .writer = writer, .mode = .no_color },
    );

    try writer.writeAll("== END OF ERROR TRACE ==\n");
    try writer.flush();
}
