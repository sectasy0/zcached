//! Formats, queues, and writes server logs and optional network payload records.
//!
//! Callers format a record into a bounded in-memory queue. After `start`, a
//! dedicated thread writes everything queued as one batch, so a slow disk delays
//! neither requests nor persistence work. A full queue drops records and reports
//! how many were lost.
const std = @import("std");
const fs = @import("fs");
const utils = @import("utils.zig");
const builtin = @import("builtin");
const runtime_io = @import("runtime_io");
const sync = @import("sync");
const LogConfig = @import("config.zig").LogConfig;

/// Serializes formatted log output and owns the underlying log destinations.
pub const Logger = @This();

/// Default file path used when the caller does not specify a log destination.
pub const DEFAULT_PATH: []const u8 = "./log/zcached.log";
/// Longest message or payload prefix kept in one record, before escaping.
pub const max_text_bytes: usize = 4096;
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

/// Allocator for the record queue.
allocator: std.mem.Allocator,
/// Minimum operational severity; payload logging is configured separately.
level: LogLevel = .Info,
/// Longest time a payload record may wait for its batch to fill.
flush_interval_ms: u32 = 1000,
/// Queued bytes that make waiting payload records due.
batch_size: usize = 64 * 1024,
/// Queue-buffer capacity kept after a write.
retained_buffer_size: usize = 256 * 1024,
/// Most bytes and records waiting to be written. Warnings and errors may use the
/// whole queue, other records only half of it.
max_queued_bytes: usize = 4 * 1024 * 1024,
max_queued_records: usize = 32 * 1024,

/// Protects the queue and the fields below it.
mutex: sync.Mutex = .{},
/// Complete formatted lines waiting to be written.
queue: std.array_list.Managed(u8),
/// Number of lines in `queue`.
queued_records: usize = 0,
/// Records lost since the last report in the log.
dropped: usize = 0,
/// Records lost since startup.
dropped_total: usize = 0,
/// Queued records should be written without waiting for more.
due: bool = false,
/// Tells the writer thread to exit once the queue is empty.
stopping: bool = false,
/// Unescaped text of the record being formatted.
text: std.Io.Writer.Allocating,
/// Cached timestamp text reused until the current second changes.
timestamp: [40]u8 = undefined,
/// Length of the valid prefix in `timestamp`.
timestamp_len: usize = 0,
/// Second represented by the cached timestamp, if initialized.
timestamp_second: ?i64 = null,

/// Keeps batches in order; taken before `mutex`.
write_mutex: sync.Mutex = .{},
/// Batch being written, swapped with `queue`.
batch: std.array_list.Managed(u8),
/// Wakes the writer thread.
wakeup: std.Io.Event = .unset,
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
    var logger = Logger{
        .allocator = allocator,
        .queue = .init(allocator),
        .batch = .init(allocator),
        .text = .init(allocator),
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
    self.retained_buffer_size = config.max_buffer_size;
    try self.queue.ensureTotalCapacity(config.buffer_size);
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
    self.stopping = false;
    self.thread = try std.Thread.spawn(.{}, writeLoop, .{self});
}

/// Writes everything queued and joins the writer thread.
/// Later records are written synchronously again.
pub fn stop(self: *Logger) void {
    const thread = self.thread orelse return;
    self.mutex.lock();
    self.stopping = true;
    self.wakeup.set(runtime_io.get());
    self.mutex.unlock();
    thread.join();
    self.thread = null;
}

/// Records a message at the given severity.
pub fn log(self: *Logger, level: LogLevel, comptime format: []const u8, args: anytype) void {
    if (@backingInt(level) < @backingInt(self.level)) return;
    const normalized_format = comptime if (std.mem.startsWith(u8, format, "# ") or std.mem.startsWith(u8, format, "* "))
        format[2..]
    else
        format;

    self.mutex.lock();
    self.text.clearRetainingCapacity();
    if (self.text.writer.print(normalized_format, args)) |_| {
        self.enqueue(level, "", self.text.written(), true);
    } else |_| {
        self.drop(1);
    }
    self.mutex.unlock();
    if (self.thread == null) self.flush();
}

/// Records a network payload. Tokens must be filtered out by the caller.
pub fn logEvent(self: *Logger, etype: EType, payload: []const u8) void {
    self.mutex.lock();
    self.enqueue(.Info, switch (etype) {
        .Request => "> request: ",
        .Response => "< response: ",
    }, payload, false);
    self.mutex.unlock();
    if (self.thread == null) self.flush();
}

/// Appends one record or counts it as dropped. Requires `mutex`.
fn enqueue(self: *Logger, level: LogLevel, label: []const u8, text: []const u8, urgent: bool) void {
    const share: usize = if (@backingInt(level) >= @backingInt(LogLevel.Warning)) 1 else 2;
    const was_empty = self.queued_records == 0;
    const offset = self.queue.items.len;
    if (self.queued_records >= self.max_queued_records / share) return self.drop(1);
    self.appendRecord(level, label, text) catch {
        self.queue.shrinkRetainingCapacity(offset);
        return self.drop(1);
    };
    if (self.queue.items.len > self.max_queued_bytes / share) {
        self.queue.shrinkRetainingCapacity(offset);
        return self.drop(1);
    }
    self.queued_records += 1;
    if (urgent or self.queue.items.len >= self.batch_size) self.due = true;
    if (self.thread != null and (was_empty or self.due)) self.wakeup.set(runtime_io.get());
}

/// Counts lost records. Requires `mutex`.
fn drop(self: *Logger, count: usize) void {
    self.dropped += count;
    self.dropped_total += count;
}

/// Appends the timestamped severity prefix and the escaped, bounded text as one line.
fn appendRecord(self: *Logger, level: LogLevel, label: []const u8, text: []const u8) !void {
    const second = runtime_io.timestamp();
    if (self.timestamp_second == null or self.timestamp_second.? != second) {
        self.timestamp_len = utils.timestampf(&self.timestamp);
        self.timestamp_second = second;
    }
    try self.queue.print("{s} [{s}] {s}", .{
        switch (level) {
            .Debug => "DEBUG",
            .Info => "INFO",
            .Warning => "WARN",
            .Error => "ERROR",
        },
        self.timestamp[0..self.timestamp_len],
        label,
    });
    try appendEscaped(&self.queue, text[0..@min(text.len, max_text_bytes)]);
    if (text.len > max_text_bytes) try self.queue.print("... ({d} bytes)", .{text.len});
    try self.queue.append('\n');
}

/// Appends text with every byte outside printable ASCII escaped, so that a
/// record is always one line and cannot drive a terminal.
fn appendEscaped(output: *std.array_list.Managed(u8), text: []const u8) !void {
    var start_index: usize = 0;
    for (text, 0..) |byte, index| {
        if (std.ascii.isPrint(byte)) continue;
        try output.appendSlice(text[start_index..index]);
        start_index = index + 1;
        switch (byte) {
            '\r' => try output.appendSlice("\\r"),
            '\n' => try output.appendSlice("\\n"),
            '\t' => try output.appendSlice("\\t"),
            else => try output.print("\\x{x:0>2}", .{byte}),
        }
    }
    try output.appendSlice(text[start_index..]);
}

/// Writes batches until `stop`, sleeping while nothing is due.
fn writeLoop(self: *Logger) void {
    self.mutex.lock();
    defer self.mutex.unlock();
    while (true) {
        const pending = self.queued_records != 0;
        if (pending and (self.due or self.stopping or self.flush_interval_ms == 0)) {
            self.mutex.unlock();
            self.flush();
            self.mutex.lock();
            continue;
        }
        if (self.stopping) return;

        // Reset under the mutex so that a concurrent record cannot lose its wakeup.
        self.wakeup.reset();
        self.mutex.unlock();
        const io = runtime_io.get();
        var expired = false;
        if (pending) {
            self.wakeup.waitTimeout(io, .{
                .duration = .{ .raw = .fromMilliseconds(self.flush_interval_ms), .clock = .awake },
            }) catch {
                expired = true;
            };
        } else self.wakeup.waitUncancelable(io);
        self.mutex.lock();
        if (expired) self.due = true;
    }
}

/// Writes everything queued so far, followed by a report of dropped records.
pub fn flush(self: *Logger) void {
    self.write_mutex.lock();
    defer self.write_mutex.unlock();

    self.mutex.lock();
    if (self.dropped != 0) {
        const offset = self.queue.items.len;
        var buffer: [64]u8 = undefined;
        const report = std.fmt.bufPrint(&buffer, "event=log_records_dropped count={d}", .{self.dropped}) catch unreachable;
        if (self.appendRecord(.Warning, "", report)) {
            self.dropped = 0;
        } else |_| {
            self.queue.shrinkRetainingCapacity(offset);
        }
    }
    std.mem.swap(std.array_list.Managed(u8), &self.queue, &self.batch);
    const records = self.queued_records;
    self.queued_records = 0;
    self.due = false;
    self.mutex.unlock();
    if (self.batch.items.len == 0) return;

    if (self.stdout) |stdout| stdout.writeAll(self.batch.items) catch |e| {
        std.log.err("# failed to mirror log records: {any}", .{e});
    };
    self.writeBatch() catch |e| {
        std.log.err("# failed to write log records: {any}", .{e});
        self.mutex.lock();
        self.drop(records);
        self.mutex.unlock();
    };

    if (self.batch.capacity > self.retained_buffer_size) {
        self.batch.clearAndFree();
    } else {
        self.batch.clearRetainingCapacity();
    }
}

/// Appends the batch at the current end of the file, which external rotation may have moved.
fn writeBatch(self: *Logger) !void {
    try self.file.seekFromEnd(0);
    try self.file.writeAll(self.batch.items);
}

/// Writes queued records and releases owned resources.
pub fn deinit(self: *Logger) void {
    self.stop();
    self.flush();
    self.queue.deinit();
    self.batch.deinit();
    self.text.deinit();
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
