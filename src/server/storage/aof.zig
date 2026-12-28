//! Implements the append-only journal used to record and replay successful mutations.
//! Buffered writes are serialized under `mutex`; rewrite snapshots compact the journal.

const std = @import("std");
const sync = @import("sync");
const fs = @import("fs");
const runtime_io = @import("runtime_io");
const Config = @import("../config.zig");

const consts = @import("../network/consts.zig");

const Context = @import("../context.zig");
const Agent = @import("../background/agent.zig");

const types = @import("../../protocol/types.zig");

const builtin = @import("builtin");

const protocol_handler = @import("../../protocol/handler.zig");
const Deserializer = @import("../../protocol/deserializer.zig").Deserializer;
const Commands = @import("../processing/commands.zig");
/// Alias for this module's journal handler.
const Self = @This();

/// Path to the AOF (Append Only File).
/// Stores all write operations and is used to reconstruct
/// the database state after a restart.
const AOF_PATH = "aof.log";

/// Standard buffer size for normal AOF writes.
/// Holds new entries before they are flushed to disk.
/// 8 KiB is a compromise between frequent flushes and memory usage.
pub const BUFFER_SIZE = 8192; // 8 KiB
/// Maximum capacity retained after a successful flush.
/// Pending bytes must remain intact until they have been written.
pub const BUFFER_MAX_SIZE = 65536; // 64 KiB

/// Buffer used exclusively during rewrite operations.
/// Stores snapshot data and entries accumulated during the rewrite.
/// Normal new writes bypass this buffer and go to the regular buffer,
/// because flushes are disabled while rewrite is in progress.
const REWRITE_BUFFER_SIZE = 65536; // 64 KiB
/// Maximum allowed size for the rewrite buffer in peak load situations.
/// If the buffer grows beyond this, it will be reduced back to
/// `REWRITE_BUFFER_SIZE` after the rewrite completes.
const REWRITE_BUFFER_MAX_SIZE = 262144; // 256 KiB

/// Auto-flush threshold for the normal AOF buffer.
/// When reached, the buffer is written to disk.
/// only applicable for `.auto` strategy.
const AUTO_FLUSH_THRESHOLD = 4096; // 4 KiB

/// Configurable policy controlling when buffered journal entries reach disk.
pub const Strategy = Config.AOFConfig.FlushStrategy;
const fixed_buffer_stream = @import("../../protocol/fixed_buffer_stream.zig");
/// Protocol handler specialized for reading journal records from a fixed buffer.
const Protocol = protocol_handler.ProtocolHandlerT(fixed_buffer_stream.FixedBufferStream.Reader);

/// Open journal file; ownership is held until `deinit`.
journal: fs.File,
/// Path of the journal file; borrowed from configuration or the static default.
path: []const u8,
/// Serializes mutations to the write buffers and journal.
mutex: sync.Mutex = .{},
/// Scheduled periodic flush task for the `.everysec` strategy.
flush_task: ?Agent.ScheduledTask = null,
/// Normal buffer for new writes.
buffer: std.array_list.Managed(u8),
/// File offset before a flush that has not yet been fully written and synced.
pending_flush_offset: ?u64 = null,

/// Buffer used during rewrite (snapshot + merge).
rewrite_buffer: std.array_list.Managed(u8),
/// Flag indicating if rewrite is active, if set flushes are disabled.
rewrite_in_progress: std.atomic.Value(bool) = .init(false),
/// Size of the last successfully installed rewrite, used for rewrite-growth checks.
last_rewrite_size: std.atomic.Value(usize) = .init(0),
/// Prevents overlapping rewrite operations.
rewrite_mutex: sync.Mutex = .{},
/// Thread performing a rewrite, joined before the handler is destroyed.
rewrite_thread: ?std.Thread = null,
/// Concurrently appended commands queued for merging into the rewrite snapshot.
queue: Queue,

/// Approximate journal byte count used to decide when compaction is needed.
size: std.atomic.Value(usize) = .init(0),

/// Test-only synchronization hook used to pause a rewrite deterministically.
test_event: ?sync.Event = null,

/// Flush policy captured from configuration at initialization.
strategy: Strategy,
/// Normal append-buffer sizes captured from configuration.
buffer_size: usize,
buffer_max_size: usize,
auto_flush_threshold: usize,
/// Rewrite buffer sizes captured from configuration.
rewrite_buffer_size: usize,
rewrite_buffer_max_size: usize,
flush_aof_on_shutdown: bool,
/// Execution context or environment.
context: Context,

/// Allocator for buffers, protocol state, queued records, and temporary paths.
allocator: std.mem.Allocator,

/// Opens or creates the configured journal, positions it at EOF, and initializes buffers.
/// Returned state owns the file and allocated buffers; errors propagate from filesystem/allocation.
pub fn init(allocator: std.mem.Allocator, context: Context) !Self {
    const path = context.config.aof.path orelse AOF_PATH;
    @import("../utils.zig").createPath(path);
    const journal = fs.cwd().openFile(path, .{ .mode = .read_write }) catch |err| switch (err) {
        error.FileNotFound => try fs.cwd().createFile(path, .{ .read = true, .truncate = false }),
        else => return err,
    };
    try journal.seekFromEnd(0);
    const current_size: usize = @intCast((try journal.stat()).size);

    var aof: Self = .{
        .journal = journal,
        .path = path,
        .strategy = context.config.aof.flush_strategy,
        .buffer_size = context.config.aof.buffer_size,
        .buffer_max_size = context.config.aof.buffer_max_size,
        .auto_flush_threshold = context.config.aof.auto_flush_threshold,
        .rewrite_buffer_size = context.config.aof.rewrite_buffer_size,
        .rewrite_buffer_max_size = context.config.aof.rewrite_buffer_max_size,
        .flush_aof_on_shutdown = context.config.maintenance.flush_aof_on_shutdown,
        .context = context,
        .buffer = try std.array_list.Managed(u8).initCapacity(
            allocator,
            context.config.aof.buffer_size,
        ),
        .rewrite_buffer = try std.array_list.Managed(u8).initCapacity(
            allocator,
            context.config.aof.rewrite_buffer_size,
        ),
        .queue = try Queue.init(allocator),
        .allocator = allocator,
        .size = .init(current_size),
    };

    if (builtin.is_test) {
        aof.test_event = .{};
    }

    return aof;
}

/// Adds raw command bytes to the journal buffer, appending the record terminator if needed.
/// Empty commands and the disabled strategy are ignored; allocation and flush errors propagate.
pub fn append(self: *Self, command: []const u8) !void {
    if (command.len == 0 or self.strategy == .no) return;

    self.mutex.lock();
    defer self.mutex.unlock();

    const offset = self.buffer.items.len;
    try self.buffer.ensureUnusedCapacity(command.len + @intFromBool(command[command.len - 1] != consts.EXT_CHAR));
    try self.buffer.appendSlice(command);
    if (command[command.len - 1] != consts.EXT_CHAR) {
        try self.buffer.append(consts.EXT_CHAR);
    }
    try self.finishAppendLocked(self.buffer.items.len - offset);
}

/// Updates size accounting and applies the configured flush/rewrite policy while locked.
fn finishAppendLocked(self: *Self, appended_size: usize) !void {
    _ = self.size.fetchAdd(appended_size, .seq_cst);

    if (self.rewrite_in_progress.load(.seq_cst)) {
        try self.queue.enqueue(self.buffer.items);
        self.buffer.clearRetainingCapacity();
        return;
    }

    switch (self.strategy) {
        .always => try self.flushLocked(),
        .auto => {
            const threshold_reached = self.buffer.items.len >= self.auto_flush_threshold;
            if (threshold_reached) {
                try self.flushLocked();
            }
        },
        .everysec => {
            // Buffered data is flushed by the database task queue.
        },
        .no => return,
    }

    if (self.rewriteNeeded()) {
        self.queue.enqueue(self.buffer.items) catch |err| {
            self.context.resources.logger.log(
                .Error,
                "# Failed to enqueue AOF buffer: {}",
                .{err},
            );
            return;
        };

        // rewrite in new thread, we don't wait for it
        self.rewrite_thread = try std.Thread.spawn(
            .{},
            Self.rewrite,
            .{self},
        );
        self.size.store(0, .seq_cst);
    }
}

/// Encodes protocol values as one terminated command and appends them to the journal.
/// Serialization errors leave the buffer unchanged; disabled journaling is a no-op.
pub fn appendCommand(self: *Self, command_items: []const types.ZType) !void {
    if (command_items.len == 0 or self.strategy == .no) return;
    self.mutex.lock();
    defer self.mutex.unlock();
    const offset = self.buffer.items.len;
    Deserializer.writeArray(&self.buffer, command_items) catch |err| {
        self.buffer.shrinkRetainingCapacity(offset);
        return err;
    };
    self.buffer.append(consts.EXT_CHAR) catch |err| {
        self.buffer.shrinkRetainingCapacity(offset);
        return err;
    };
    try self.finishAppendLocked(self.buffer.items.len - offset);
}

/// Schedules the recurring flush task once, and only for the `.everysec` strategy.
pub fn start(self: *Self) !void {
    if (self.strategy != .everysec or self.flush_task != null) return;
    self.flush_task = try self.context.resources.agent.scheduleCancelable(flushQueued, .{self}, 1);
}

/// Scheduled callback that flushes pending bytes and logs failures.
fn flushQueued(self: *Self) void {
    self.flush() catch |err| {
        self.context.running.store(false, .release);
        self.context.resources.logger.err("# failed to flush AOF file: {any}", .{err});
    };
}

/// Replays terminated journal records into memory without recursively journaling them.
/// An incomplete tail is truncated before new records can be appended.
/// Malformed records reject the entire replay; the live memory remains unchanged.
pub fn replay(self: *Self) !void {
    if (self.strategy == .no) return;

    const memory = self.context.resources.memory;
    var staged = try @import("memory.zig").init(self.allocator, memory.config, memory.persister);
    defer staged.deinit();
    staged.fabric.replaying = true;
    for (memory.fabric.shards) |*source_shard| {
        source_shard.lock.lockShared();
        defer source_shard.lock.unlockShared();
        var iterator = source_shard.map.iterator();
        while (iterator.next()) |entry|
            try staged.putExpiring(entry.key_ptr.*, entry.value_ptr.value, entry.value_ptr.expired_at);
    }

    const journal = try fs.cwd().openFile(self.path, .{ .mode = .read_only });
    defer journal.close();

    const size = (try journal.stat()).size;

    if (size == 0) return;

    var buffer = try self.allocator.alloc(u8, size);
    defer self.allocator.free(buffer);

    var readed_size: usize = 0;
    while (readed_size < buffer.len) {
        const bytes_read = try journal.read(buffer[readed_size..]);
        if (bytes_read == 0) return error.InvalidFile;
        readed_size += bytes_read;
    }

    var stream = fixed_buffer_stream.fixedBufferStream(buffer[0..buffer.len]);
    const reader = stream.reader();

    var protocol: Protocol = try Protocol.init(self.allocator);
    defer protocol.deinit();

    var replay_context = self.context;
    replay_context.resources.aof = null;
    replay_context.resources.memory = &staged;
    var handler: Commands.Handler = .init(self.allocator, replay_context);
    handler.replaying = true;

    var replayed_commands: usize = 0;
    var malformed_commands: usize = 0;
    const complete = buffer.len == 0 or buffer[buffer.len - 1] == consts.EXT_CHAR;
    if (!complete) {
        const valid_size = if (std.mem.lastIndexOfScalar(u8, buffer, consts.EXT_CHAR)) |end| end + 1 else 0;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            try self.journal.inner.setLength(runtime_io.get(), valid_size);
            try self.journal.inner.sync(runtime_io.get());
            try self.journal.seekFromEnd(0);
            _ = self.size.fetchSub(buffer.len - valid_size, .seq_cst);
        }
        malformed_commands += 1;
        self.context.resources.logger.warn(
            "# Truncated torn trailing AOF record ({d} bytes removed)",
            .{buffer.len - valid_size},
        );
    }
    while (true) {
        const command_bytes = reader.readUntilDelimiterAlloc(
            self.allocator,
            consts.EXT_CHAR,
            std.math.maxInt(usize),
        ) catch |err| {
            if (error.EndOfStream == err) {
                break;
            }
            self.context.resources.logger.err("# invalid record framing in AOF replay", .{});
            return error.InvalidFile;
        };

        defer self.allocator.free(command_bytes);
        defer protocol.reset();

        var command_stream = fixed_buffer_stream.fixedBufferStream(command_bytes);
        const command_set = protocol.serialize(command_stream.reader()) catch {
            self.context.resources.logger.err("# malformed complete record in AOF replay", .{});
            return error.InvalidFile;
        };

        if (std.meta.activeTag(command_set) != .array) {
            var invalid = command_set;
            types.ztype_free(&invalid, self.allocator);
            self.context.resources.logger.err("# non-array record in AOF replay", .{});
            return error.InvalidFile;
        }

        defer command_set.array.deinit();

        var cmd_result = handler.process(&command_set.array);
        if (cmd_result != .ok) {
            self.context.resources.logger.err("# invalid command in AOF replay: {any}", .{cmd_result.err});
            return error.InvalidFile;
        }

        defer handler.free(&command_set.array, &cmd_result);
        replayed_commands += 1;
    }
    staged.fabric.replaying = false;
    staged.purgeExpired();
    const installed = memory.fabric;
    memory.fabric = staged.fabric;
    staged.fabric = installed;

    self.context.resources.logger.log(
        .Info,
        "# Successfully replayed {d} commands from the AOF file (total size: {d}, malformed/skipped: {d})",
        .{ replayed_commands, readed_size, malformed_commands },
    );
}

/// Replaces the journal with a compact snapshot plus queued writes made during the rewrite.
/// Rewrite failures are logged and may leave the current journal unmodified or the rewrite incomplete.
pub fn rewrite(self: *Self) void {
    self.rewrite_in_progress.store(true, .seq_cst);
    self.mutex.lock();
    defer self.mutex.unlock();
    self.rewrite_mutex.lock();
    defer self.rewrite_mutex.unlock();

    self.context.resources.logger.log(
        .Info,
        "# AOF rewrite started (current size: {d})",
        .{self.size.load(.seq_cst)},
    );

    defer {
        self.rewrite_in_progress.store(false, .seq_cst);

        if (self.rewrite_buffer.capacity > self.rewrite_buffer_max_size) {
            // If rewrite buffer exceeds max size, shrink it to the default size
            self.context.resources.logger.log(
                .Debug,
                "# AOF rewrite buffer size exceeded max size ({d}), shrinking from {d} to {d}",
                .{ self.rewrite_buffer_max_size, self.rewrite_buffer.capacity, self.rewrite_buffer_size },
            );
            self.rewrite_buffer.shrinkRetainingCapacity(self.rewrite_buffer_size);
        }

        self.context.resources.logger.log(
            .Info,
            "# AOF rewrite completed successfully (last_rewrite_size updated to: {d})",
            .{self.rewrite_buffer.items.len},
        );

        self.rewrite_buffer.clearRetainingCapacity();
        self.rewrite_thread = null;
    }

    if (self.test_event) |_| {
        self.test_event.?.set();
        self.test_event.?.wait();
    }

    const rewritten_path = std.fmt.allocPrint(self.allocator, "{s}.rewrite", .{self.path}) catch |err| {
        self.context.resources.logger.log(.Error, "# Failed to create rewrite path: {}", .{err});
        return;
    };
    defer self.allocator.free(rewritten_path);
    const rewritten = fs.cwd().createFile(
        rewritten_path,
        .{ .truncate = true },
    ) catch |err| {
        self.context.resources.logger.log(
            .Error,
            "# Failed to create rewritten AOF file: {}",
            .{err},
        );
        return;
    };
    var rewrite_installed = false;
    defer if (!rewrite_installed) rewritten.close();

    var iterator = self.context.resources.memory.iterator();
    defer iterator.deinit();

    var handler: Protocol = Protocol.init(self.allocator) catch |err| {
        self.context.resources.logger.log(.Error, "# Failed to initialize AOF rewrite serializer: {}", .{err});
        return;
    };
    defer handler.deinit();

    // A compacted journal is a full baseline, not a delta on an older snapshot.
    self.rewrite_buffer.appendSlice("*1\r\n$5\r\nFLUSH\r\n\x03") catch |err| {
        self.context.resources.logger.err("# Failed to append AOF baseline: {}", .{err});
        return;
    };
    while (iterator.next()) |item| {
        const header = if (item.expired_at == 0) "*3\r\n$3\r\nSET\r\n" else "*5\r\n$3\r\nSET\r\n";
        self.rewrite_buffer.appendSlice(header) catch |err| {
            self.context.resources.logger.log(
                .Error,
                "# Failed to append command header to rewrite buffer: {}",
                .{err},
            );
            return;
        };

        const key_bytes = handler.deserialize(.{ .str = item.key_ptr.* }) catch |err| {
            self.context.resources.logger.log(
                .Error,
                "# Failed to deserialize item key: {}",
                .{err},
            );
            return;
        };
        self.rewrite_buffer.appendSlice(key_bytes) catch |err| {
            self.context.resources.logger.log(
                .Error,
                "# Failed to append item key to rewrite buffer: {}",
                .{err},
            );
            return;
        };

        const bytes = handler.deserialize(item.value_ptr.*) catch |err| {
            self.context.resources.logger.log(
                .Error,
                "# Failed to deserialize item value: {}",
                .{err},
            );
            return;
        };
        self.rewrite_buffer.appendSlice(bytes) catch |err| {
            self.context.resources.logger.log(
                .Error,
                "# Failed to append item value to rewrite buffer: {}",
                .{err},
            );
            return;
        };

        if (item.expired_at != 0) {
            self.rewrite_buffer.print("$4\r\nPXAT\r\n:{d}\r\n", .{item.expired_at}) catch |err| {
                self.context.resources.logger.err("# Failed to append AOF expiry: {}", .{err});
                return;
            };
        }
        self.rewrite_buffer.append(consts.EXT_CHAR) catch |err| {
            self.context.resources.logger.log(
                .Error,
                "# Failed to append EXT_CHAR to rewrite buffer: {}",
                .{err},
            );
            return;
        };
    }

    // merge with data appended during rewrite
    const queue_items = self.queue.dequeueAll();
    self.rewrite_buffer.appendSlice(queue_items) catch |err| {
        self.context.resources.logger.log(
            .Error,
            "# Failed to append buffer items to rewrite buffer: {}",
            .{err},
        );
        return;
    };

    rewritten.writeAll(self.rewrite_buffer.items) catch |err| {
        self.context.resources.logger.log(
            .Error,
            "# Failed to write to rewritten AOF file: {}",
            .{err},
        );
        return;
    };
    rewritten.inner.sync(runtime_io.get()) catch |err| {
        self.context.resources.logger.log(
            .Error,
            "# Failed to sync rewritten AOF file: {}",
            .{err},
        );
        return;
    };
    const rewritten_size = self.rewrite_buffer.items.len;

    const old_journal = self.journal;
    fs.cwd().rename(rewritten_path, self.path) catch |err| {
        self.context.resources.logger.log(
            .Error,
            "# Failed to rename rewritten AOF file: {}",
            .{err},
        );
        return;
    };
    old_journal.close();

    self.journal = rewritten;
    rewrite_installed = true;
    self.last_rewrite_size.store(rewritten_size, .seq_cst);
    self.size.store(rewritten_size, .seq_cst);
    self.buffer.clearRetainingCapacity();
    self.pending_flush_offset = null;
}

/// Writes a command into bounded buffer chunks, ensuring the final record has a terminator.
/// Returns the remaining buffer position (zero after successful chunk writes).
fn writeInChunks(self: *Self, command: []u8, available: usize, start_pos: usize) !usize {
    const chunks = try std.math.divCeil(usize, command.len, available);

    var position = start_pos;
    for (0..chunks) |i| {
        const start_offset = i * available;
        var copy_end = start_offset + available;
        if (copy_end > command.len) copy_end = command.len;

        const copy_len = copy_end - start_offset;
        @memcpy(
            self.buffer[position .. position + copy_len],
            command[start_offset..copy_end],
        );
        position += copy_len;

        // if last chunk is missing EXT_CHAR
        if (i == chunks - 1 and (copy_len == 0 or self.buffer[position - 1] != consts.EXT_CHAR)) {
            self.buffer[position] = consts.EXT_CHAR;
            position += 1;
        }

        try self.journal.writeAll(self.buffer[0..position]);
        position = 0; // reset position for the next chunk
    }

    return position;
}

/// Flushes pending bytes while holding the journal mutex.
/// File seek/write failures propagate and pending bytes are retained until a successful write.
pub fn flush(self: *Self) !void {
    self.mutex.lock();
    defer self.mutex.unlock();

    try self.flushLocked();
}

/// Writes buffered bytes to disk; caller must hold `mutex`.
fn flushLocked(self: *Self) !void {
    if (self.buffer.items.len == 0) return;

    if (self.rewrite_in_progress.load(.seq_cst)) {
        self.context.resources.logger.log(
            .Debug,
            "# AOF flush skipped, rewrite in progress",
            .{},
        );
        return;
    }

    if (self.pending_flush_offset) |offset| {
        try self.journal.inner.setLength(runtime_io.get(), offset);
    } else {
        self.pending_flush_offset = (try self.journal.stat()).size;
    }
    try self.journal.seekFromEnd(0);
    try self.journal.writeAll(self.buffer.items);
    try self.journal.inner.sync(runtime_io.get());
    self.pending_flush_offset = null;

    if (self.buffer.capacity > self.buffer_max_size) {
        self.buffer.clearAndFree();
    } else {
        self.buffer.clearRetainingCapacity();
    }
}

/// Determines whether accumulated journal growth meets the configured rewrite threshold.
fn rewriteNeeded(self: *Self) bool {
    const current_size = self.size.load(.seq_cst);
    const last_size = self.last_rewrite_size.load(.seq_cst);
    const rewrite_min_size = self.context.config.aof.rewrite_min_size;
    const rewrite_percentage = self.context.config.aof.rewrite_percentage;

    if (self.rewrite_in_progress.load(.seq_cst)) {
        self.context.resources.logger.log(
            .Debug,
            "# AOF rewrite already in progress, skipping check",
            .{},
        );
        return false;
    }

    // If this is the first rewrite and the current size is large enough
    if (last_size == 0) {
        if (current_size >= rewrite_min_size) {
            self.context.resources.logger.log(
                .Info,
                "# AOF rewrite needed, current size: {d}, last rewrite size: {d}",
                .{ current_size, last_size },
            );
            return true;
        } else {
            return false;
        }
    }

    // Safety check: if current size is 0, do not rewrite
    if (current_size == 0) {
        return false;
    }

    // Prevent underflow: if current_size < last_rewrite_size, no rewrite
    if (current_size <= last_size) {
        return false;
    }

    const growth = current_size - last_size;

    // Safe growth percentage check without overflow
    if (@as(u128, growth) * 100 >= @as(u128, last_size) * rewrite_percentage) {
        self.context.resources.logger.log(
            .Info,
            "# AOF rewrite needed, current size: {d}, last rewrite size: {d}, growth: {d} ({d}%)",
            .{ current_size, last_size, growth, (@as(u128, growth) * 100) / @as(u128, last_size) },
        );
        return true;
    }

    return false;
}

/// Cancels scheduled work, joins an active rewrite, flushes pending bytes, and releases resources.
pub fn deinit(self: *Self) void {
    if (self.flush_task) |*task| {
        task.deinit();
        self.flush_task = null;
    }
    self.mutex.lock();
    const rewrite_thread = self.rewrite_thread;
    self.mutex.unlock();
    if (rewrite_thread) |thread| thread.join();

    if (self.flush_aof_on_shutdown) {
        if (self.flush()) {
            self.context.resources.logger.info("# AOF shutdown flush complete", .{});
        } else |err| {
            self.context.resources.logger.err("# shutdown incomplete: failed to flush AOF: {any}", .{err});
        }
    }
    self.buffer.deinit();
    self.rewrite_buffer.deinit();
    self.queue.deinit();
    self.journal.close();
}

/// Thread-safe byte queue used to carry mutations across an AOF rewrite.
const Queue = struct {
    /// Allocator-backed concatenation of queued, already-terminated command records.
    items: std.array_list.Managed(u8),
    /// Protects all access to `items`.
    lock: sync.Mutex,

    /// Creates an empty queue using the supplied allocator.
    pub fn init(allocator: std.mem.Allocator) !Queue {
        return .{
            .items = std.array_list.Managed(u8).init(allocator),
            .lock = .{},
        };
    }

    /// Copies command bytes into the queue while holding its lock.
    pub fn enqueue(self: *Queue, cmd: []u8) !void {
        self.lock.lock();
        defer self.lock.unlock();
        try self.items.appendSlice(cmd);
    }

    /// Returns the current backing slice and clears the queue while locked.
    /// The slice remains backed by the queue and is valid only until subsequent queue mutation.
    pub fn dequeueAll(self: *Queue) []u8 {
        self.lock.lock();
        defer self.lock.unlock();
        const slice = self.items.items;
        self.items.clearRetainingCapacity();
        return slice;
    }

    /// Releases the queue's allocated storage.
    pub fn deinit(self: *Queue) void {
        self.items.deinit();
    }
};
