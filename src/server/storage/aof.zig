//! Implements the append-only journal used to record successful mutations.
//!
//! Writers append records to `queue`, usually without a lock. A flush takes all records
//! and performs disk I/O without blocking them, so more can accumulate for the next
//! flush. With `.everysec`, full chunks of the queue are written as soon as possible,
//! and only the sync waits for the flush. A rewrite streams a point-in-time baseline to
//! a new file, copies the records journaled meanwhile, and replaces the journal.
//!
//! Records are appended while the mutated shards are locked, which keeps the records
//! of a key in order without a lock shared by all mutations.
//!
//! Lock order: `rewrite_mutex`, shard locks, `flush_mutex`, `mutex`.

const std = @import("std");
const sync = @import("sync");
const fs = @import("fs");
const runtime_io = @import("runtime_io");
const Config = @import("../config.zig");
const Context = @import("../context.zig");
const Agent = @import("../background/agent.zig");
const Capture = @import("capture.zig");
const Queue = @import("journal_queue.zig");
const FileWindow = @import("file_window.zig");
const journal_record = @import("journal_record.zig");

const types = @import("../../protocol/types.zig");
const frame = @import("../../protocol/frame.zig");
const Encoder = @import("../../protocol/deserializer.zig").Deserializer;

/// Alias for this module's journal handler.
const Self = @This();

/// Path to the AOF (Append Only File).
/// Stores all write operations and is used to reconstruct
/// the database state after a restart.
pub const AOF_PATH = "aof.log";

/// First record of a journal that describes the complete state.
const BASELINE = baseline: {
    const command = "*1\r\n$5\r\nFLUSH\r\n";

    break :baseline journal_record.headerOf(command) ++ command.*;
};

/// A rewrite stops copying concurrently once less than this remains, and copies
/// the rest while mutations wait.
const FINAL_COPY_SIZE = 1024 * 1024;

/// With `.auto`, mutations wait for the disk only while more than this is not durable
/// yet. It bounds both the memory used and the data that a crash can lose.
pub const AUTO_PENDING_LIMIT = 1024 * 1024;

/// With `.everysec`, mutations wait for the disk only while more than this waits to be
/// written. It bounds the memory used if the disk is slower than the clients.
pub const EVERYSEC_QUEUE_LIMIT = 128 * 1024 * 1024;

/// Appended bytes between two checks whether a rewrite is due although the journal is
/// large enough for one.
const SIZE_CHECK_INTERVAL = 1024 * 1024;

/// Delay before a failed automatic rewrite is attempted again.
const REWRITE_RETRY_SECONDS = 60;

/// Configurable policy controlling when buffered journal entries reach disk.
pub const Strategy = Config.AOFConfig.FlushStrategy;

/// Open journal file; ownership is held until `deinit`.
journal: fs.File,

/// Path of the journal file; borrowed from configuration or the static default.
path: []const u8,

/// Serializes flushes and journal replacement. Protects `journal`, `flushing`, and
/// `pending_flush_offset`.
flush_mutex: sync.Mutex = .{},

/// Protects `synced`, `base`, the commit thread's state, and `queue` except for appends
/// that fit into its current chunk.
mutex: sync.Mutex = .{},

/// Records not yet taken by a flush.
queue: Queue,

/// Chunks being flushed; retained after a failure until a retry succeeds.
flushing: ?*Queue.Chunk = null,

/// Number of appended bytes that the journal file contains. Changing it needs both
/// `flush_mutex` and `mutex`; either is enough to read it.
stored: u64 = 0,

/// With `.everysec`, set while `commit` has to wait until `queue_limit` is met again.
behind: std.atomic.Value(bool) = .init(false),

/// Bytes in full chunks that `.everysec` keeps before mutations wait. Tests lower it.
queue_limit: u64 = EVERYSEC_QUEUE_LIMIT,

/// File offset before a flush that has not yet been fully written and synced.
pending_flush_offset: ?u64 = null,

/// Number of appended bytes that are durable.
synced: u64 = 0,

/// Journal length minus the bytes appended by this process, modulo 2^64.
base: u64,

/// Queue position at which the journal may have grown enough for a rewrite.
check_size_at: std.atomic.Value(u64) = .init(0),

/// Scheduled periodic flush task for the `.everysec` strategy.
flush_task: ?Agent.ScheduledTask = null,

/// Performs flushes for `.always` and `.auto`, so that one sync covers many clients.
/// With `.everysec` it writes full chunks between the flushes.
commit_thread: ?std.Thread = null,
commit_requested: sync.Condition = .{},
commit_done: sync.Condition = .{},
commit_stopping: bool = false,

/// Set when the commit thread gave up; every later commit fails with it.
commit_error: ?anyerror = null,

/// Whether any record could not be stored. The server stops when this happens. Never
/// reset, not even by a flush that succeeds later: after a failed sync, the system may
/// have dropped full chunks that `.everysec` wrote before and that cannot be repeated.
failed: std.atomic.Value(bool) = .init(false),

/// Unix time of a snapshot with the same state, written during shutdown. `stop`
/// gives the journal this time, so that neither file looks newer than the other.
snapshot_time: ?i64 = null,

/// Staging buffer for the rewritten journal.
rewrite_buffer: std.array_list.Managed(u8),

/// Set from the moment a rewrite is triggered until it has finished.
rewrite_in_progress: std.atomic.Value(bool) = .init(false),

/// Journal size that growth is measured against: at startup or after a rewrite.
last_rewrite_size: std.atomic.Value(usize) = .init(0),

/// Awake-clock time before which no automatic rewrite starts after a failure.
rewrite_not_before: std.atomic.Value(i64) = .init(0),

/// Prevents overlapping rewrite operations.
rewrite_mutex: sync.Mutex = .{},

/// Thread performing a rewrite, joined before the handler is destroyed.
rewrite_thread: ?std.Thread = null,

/// Lets tests run mutations between the start of a rewrite and its first shard.
test_rewrite_started: ?*sync.Event = null,
test_rewrite_gate: ?*sync.Event = null,

/// Flush policy captured from configuration at initialization.
strategy: Strategy,

/// Pending bytes that make `.auto` flush, captured from configuration.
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

    try createParent(path);

    const journal = fs.cwd().openFile(
        path,
        .{ .mode = .read_write },
    ) catch |err| switch (err) {
        error.FileNotFound => try fs.cwd().createFile(path, .{
            .read = true,
            .truncate = false,
            .permissions = fs.private_file,
        }),
        else => return err,
    };

    try journal.seekFromEnd(0);

    const current_size: usize = @intCast((try journal.stat()).size);

    return .{
        .journal = journal,
        .path = path,
        .strategy = context.config.aof.flush_strategy,
        .auto_flush_threshold = context.config.aof.auto_flush_threshold,
        .rewrite_buffer_size = context.config.aof.rewrite_buffer_size,
        .rewrite_buffer_max_size = context.config.aof.rewrite_buffer_max_size,
        .flush_aof_on_shutdown = context.config.maintenance.flush_aof_on_shutdown,
        .context = context,
        .queue = try .init(
            allocator,
            context.config.aof.buffer_size,
            context.config.aof.buffer_max_size,
        ),
        .base = current_size,
        .rewrite_buffer = try std.array_list.Managed(u8).initCapacity(
            allocator,
            context.config.aof.rewrite_buffer_size,
        ),
        .allocator = allocator,
        .last_rewrite_size = .init(current_size),
    };
}

/// Locks the journal at `journal_path` against use by another process.
/// A separate file is locked because a rewrite replaces the journal itself.
pub fn acquireLock(allocator: std.mem.Allocator, journal_path: ?[]const u8) !fs.File {
    const path = journal_path orelse AOF_PATH;

    try createParent(path);

    const lock_path = try std.fmt.allocPrint(
        allocator,
        "{s}.lock",
        .{path},
    );

    defer allocator.free(lock_path);

    return fs.acquireLock(lock_path);
}

fn createParent(path: []const u8) !void {
    try fs.cwd().makePrivatePath(fs.path.dirname(path) orelse return);
}

/// Appends raw command bytes and makes them as durable as the strategy requires.
pub fn append(self: *Self, command: []const u8) !void {
    try self.appendBuffered(command);
    try self.commit();
}

/// Adds one record to the buffer. A delimiter after the command is not part of it.
/// The record is not durable until a following `commit` succeeds.
/// Empty commands and the disabled strategy are ignored.
pub fn appendBuffered(self: *Self, command: []const u8) !void {
    const payload = if (std.mem.endsWith(u8, command, &.{frame.DELIMITER}))
        command[0 .. command.len - 1]
    else
        command;

    if (payload.len == 0 or self.strategy == .no) return;

    // A record after a missing one could change the result of replaying its key.
    if (self.failed.load(.acquire)) {
        return error.PersistenceStopped;
    }

    const header = journal_record.headerOf(payload);

    const position = self.queue.tryAppend(&header, payload) orelse
        try self.appendLocked(&header, payload);

    if (position >= self.check_size_at.load(.monotonic)) {
        self.checkSize();
    }
}

/// Encodes protocol values as one command and appends them to the journal.
/// Serialization errors append nothing; disabled journaling is a no-op.
pub fn appendCommand(self: *Self, command_items: []const types.ZType) !void {
    if (command_items.len == 0 or self.strategy == .no) return;

    var record = std.array_list.Managed(u8).init(self.allocator);
    defer record.deinit();

    try Encoder.writeArray(&record, command_items);

    try self.append(record.items);
}

/// Appends a record that does not fit into the current chunk.
fn appendLocked(self: *Self, header: []const u8, payload: []const u8) !u64 {
    self.mutex.lock();
    defer self.mutex.unlock();

    errdefer self.failed.store(true, .release);

    const position = try self.queue.append(header, payload);

    // The full chunk can be written before the next sync is due.
    if (self.strategy == .everysec) {
        self.commit_requested.signal();

        if (self.unwritten() > self.queue_limit) {
            self.behind.store(true, .monotonic);
        }
    }

    return position;
}

/// Journal length including records that are still buffered.
pub fn size(self: *Self) u64 {
    self.mutex.lock();
    defer self.mutex.unlock();

    return self.sizeLocked();
}

fn sizeLocked(self: *Self) u64 {
    return self.base +% self.queue.position();
}

/// Starts a rewrite if one is due. Otherwise decides when to check again.
fn checkSize(self: *Self) void {
    self.mutex.lock();
    defer self.mutex.unlock();

    if (!self.rewriteNeeded()) {
        // Nothing is missing while a rewrite is running or was postponed.
        const missing = self.rewriteSize() -| self.sizeLocked();
        self.check_size_at.store(
            self.queue.position() +| if (missing == 0) SIZE_CHECK_INTERVAL else missing,
            .monotonic,
        );

        return;
    }

    if (self.rewrite_thread) |thread| {
        thread.join();
    }

    self.rewrite_thread = null;
    self.rewrite_in_progress.store(true, .seq_cst);

    self.rewrite_thread = std.Thread.spawn(
        .{},
        Self.rewrite,
        .{self},
    ) catch |err| {
        // The record itself is safe; only compaction is postponed.
        self.postponeRewrite();
        self.rewrite_in_progress.store(false, .seq_cst);

        self.context.resources.logger.err(
            "# failed to start AOF rewrite: {any}",
            .{err},
        );

        return;
    };
}

/// Applies the flush policy to everything appended before this call.
/// For `.always` it returns once those records are on disk. For `.auto` it starts a
/// flush at the threshold, and waits only if the disk falls behind. For `.everysec` it
/// only waits while too much memory holds records for the disk. Call it without
/// holding a shard lock so that concurrent commits share one sync.
pub fn commit(self: *Self) !void {
    switch (self.strategy) {
        .always => {
            self.mutex.lock();

            const target = self.queue.position();

            if (self.commit_thread == null) {
                self.mutex.unlock();
                return self.flush();
            }

            defer self.mutex.unlock();

            self.commit_requested.signal();
            try self.waitSynced(target);
        },
        .auto => {
            self.mutex.lock();

            const due = self.flushDue();
            if (self.commit_thread == null) {
                self.mutex.unlock();
                return if (due) self.flush();
            }

            defer self.mutex.unlock();

            if (self.commit_error) |err| return err;

            if (due) {
                self.commit_requested.signal();
            }

            // Above the threshold, so what is waited for is always being flushed.
            const limit = @max(AUTO_PENDING_LIMIT, self.auto_flush_threshold *| 2);
            try self.waitSynced(self.queue.position() -| limit);
        },
        // Buffered data is flushed by the background task queue.
        .everysec => if (self.behind.load(.monotonic)) {
            try self.waitWritten();
        },
        .no => {},
    }
}

/// Bytes in full chunks that are not in the journal file. The caller holds `mutex`.
fn unwritten(self: *const Self) u64 {
    return self.queue.closedEnd() - self.stored;
}

/// Waits until at most `queue_limit` bytes in full chunks wait to be written.
fn waitWritten(self: *Self) !void {
    self.mutex.lock();
    defer self.mutex.unlock();

    while (self.commit_thread != null and self.unwritten() > self.queue_limit) {
        // The server stops, so the disk may never catch up.
        if (self.failed.load(.acquire)) return error.PersistenceStopped;

        self.commit_requested.signal();
        self.commit_done.wait(&self.mutex);
    }

    self.behind.store(false, .monotonic);
}

/// Waits until the first `target` appended bytes are durable. The caller holds `mutex`.
fn waitSynced(self: *Self, target: u64) !void {
    while (self.synced < target) {
        if (self.commit_error) |err| return err;

        self.commit_done.wait(&self.mutex);
    }
}

/// Whether the commit thread has work. Counts records that a failed flush left
/// behind, too. The caller holds `mutex`.
fn flushDue(self: *Self) bool {
    if (self.strategy == .everysec) return self.unwritten() != 0;

    const pending = self.queue.position() - self.synced;

    return if (self.strategy == .auto) pending >= self.auto_flush_threshold else pending != 0;
}

fn runCommits(self: *Self) void {
    while (true) {
        self.mutex.lock();

        while (!self.flushDue() and !self.commit_stopping) {
            self.commit_requested.wait(&self.mutex);
        }

        const finished = !self.flushDue();
        self.mutex.unlock();
        if (finished) return;

        self.flushExtent(if (self.strategy == .everysec) .full_chunks else .sync) catch |err| {
            self.stopServer(err);
            self.mutex.lock();
            defer self.mutex.unlock();

            self.commit_error = err;
            self.commit_done.broadcast();

            return;
        };
    }
}

/// Performs the periodic flush; a failure stops the server.
fn flushQueued(self: *Self) void {
    if (!self.context.running.load(.acquire)) return;

    self.flush() catch |err| self.stopServer(err);
}

fn stopServer(self: *Self, err: anyerror) void {
    self.context.resources.logger.err("# failed to flush AOF file: {any}", .{err});
    self.context.running.store(false, .release);
}

/// Number of appended bytes that are not durable yet.
pub fn pendingBytes(self: *Self) u64 {
    self.mutex.lock();
    defer self.mutex.unlock();

    return self.queue.position() - self.synced;
}

/// Starts the background flushing that the strategy needs. Repeated calls are harmless.
/// The journal must not move in memory afterwards.
pub fn start(self: *Self) !void {
    if (self.strategy != .no and self.commit_thread == null) {
        self.commit_thread = try std.Thread.spawn(.{}, runCommits, .{self});
    }

    if (self.strategy == .everysec and self.flush_task == null) {
        self.flush_task = try self.context.resources.agent.scheduleCancelable(
            flushQueued,
            .{self},
            1,
        );
    }
}

/// Reports whether the journal starts with a complete-state baseline.
pub fn hasBaseline(self: *Self) !bool {
    const journal = try fs.cwd().openFile(self.path, .{});
    defer journal.close();

    var prefix: [BASELINE.len]u8 = undefined;
    if ((try journal.stat()).size < prefix.len) return false;

    return try journal.readAll(&prefix) == prefix.len and std.mem.eql(u8, &prefix, &BASELINE);
}

/// Installs a complete-state baseline before accepting new mutations.
pub fn ensureBaseline(self: *Self) !void {
    if (self.strategy == .no or try self.hasBaseline()) return;

    self.rewriteChecked() catch return error.AofBaselineFailed;
}

/// Opens the journal for replay. The caller releases the result with `close`.
pub fn openRecords(self: *Self) !Records {
    const journal = try fs.cwd().openFile(self.path, .{ .mode = .read_only });
    errdefer journal.close();

    const file_size = try journal.inner.length(runtime_io.get());

    return .{
        .window = try .init(self.allocator, journal, FileWindow.DEFAULT_SIZE),
        .file_size = file_size,
    };
}

/// Removes a record torn by an interrupted write, after `records` has returned all
/// complete ones.
pub fn removeTornTail(self: *Self, records: *const Records) !void {
    const removed = records.file_size - records.end;
    if (removed == 0) return;

    self.flush_mutex.lock();
    defer self.flush_mutex.unlock();

    try self.journal.inner.setLength(runtime_io.get(), records.end);
    try self.journal.sync();
    try self.journal.seekFromEnd(0);
    self.base -%= removed;
    self.last_rewrite_size.store(self.size(), .seq_cst);

    self.context.resources.logger.warn(
        "# Truncated torn trailing AOF record ({d} bytes removed)",
        .{removed},
    );
}

/// Reads the complete records of a journal. After the last one, `end` is the offset of
/// a torn record, or the end of the file.
pub const Records = struct {
    window: FileWindow,
    file_size: u64,

    /// File offset of the record that `next` read or tried to read most recently.
    end: u64 = 0,

    /// Returns the payload of the next record. It is valid until the next call. Fails
    /// with `DamagedRecord` unless what is missing can only be an interrupted write.
    pub fn next(self: *Records) !?[]u8 {
        self.end = self.window.offset();
        if (!try self.buffer(1)) return null;

        // Anything else must not be removed, not even if it is shorter than a header.
        if (self.window.unread()[0] != journal_record.VERSION) return self.endUnwritten(1);

        if (!try self.buffer(journal_record.HEADER_SIZE)) return null;

        const header = journal_record.parse(
            self.window.unread()[0..journal_record.HEADER_SIZE],
        ) orelse return self.endUnwritten(journal_record.HEADER_SIZE);

        const length = journal_record.HEADER_SIZE + header.length;
        if (!try self.buffer(length)) return null;

        const payload = self.window.unread()[journal_record.HEADER_SIZE..length];
        if (!journal_record.matches(header, payload)) return self.endUnwritten(length);

        self.window.skip(length);

        return payload;
    }

    /// Makes `count` bytes available, or returns false if the file ends before them.
    fn buffer(self: *Records, count: usize) !bool {
        if (self.file_size - self.end < count) return false;

        while (self.window.unread().len < count) {
            if (!try self.window.readMore()) return error.UnexpectedEndOfFile;
        }

        return true;
    }

    /// Ends the iteration at a record whose first `length` bytes are invalid, if their
    /// last byte and all bytes after it are zero. Some file systems extend a file before
    /// they write its contents. Commands end with a line break, so the payload was then
    /// never written completely.
    fn endUnwritten(self: *Records, length: usize) !?[]u8 {
        self.window.skip(length - 1);

        while (true) {
            const bytes = self.window.unread();
            if (!std.mem.allEqual(u8, bytes, 0)) return error.DamagedRecord;

            self.window.skip(bytes.len);
            if (!try self.window.readMore()) return null;
        }
    }

    pub fn close(self: *Records) void {
        self.window.file.close();
        self.window.deinit();
    }
};

/// Compacts the journal. Failures are logged and leave the current journal in use.
pub fn rewrite(self: *Self) void {
    self.rewriteChecked() catch {};
}

fn rewriteChecked(self: *Self) !void {
    // Last action: the next trigger may join this thread while holding locks.
    defer self.rewrite_in_progress.store(false, .seq_cst);

    self.rewrite_mutex.lock();
    defer self.rewrite_mutex.unlock();

    self.rewrite_in_progress.store(true, .seq_cst);

    self.context.resources.logger.log(
        .Info,
        "# AOF rewrite started (current size: {d})",
        .{self.size()},
    );
    defer self.releaseRewriteBuffer();

    self.performRewrite() catch |err| {
        self.postponeRewrite();

        self.context.resources.logger.err(
            "# AOF rewrite failed; keeping the current journal: {any}",
            .{err},
        );

        return error.AofRewriteFailed;
    };

    self.context.resources.logger.log(
        .Info,
        "# AOF rewrite completed successfully (last_rewrite_size updated to: {d})",
        .{self.last_rewrite_size.load(.seq_cst)},
    );
}

fn performRewrite(self: *Self) !void {
    const memory = self.context.resources.memory;
    const running = self.context.running;

    const rewritten_path = try std.fmt.allocPrint(self.allocator, "{s}.rewrite", .{self.path});
    defer self.allocator.free(rewritten_path);

    const rewritten = try fs.cwd().createFresh(rewritten_path, .{
        .read = true,
        .permissions = (try self.journal.stat()).permissions,
    });
    errdefer {
        rewritten.close();
        fs.cwd().deleteFile(rewritten_path) catch {};
    }

    const source = try fs.cwd().openFile(self.path, .{ .mode = .read_only });
    var source_open = true;
    defer if (source_open) source.close();

    // A compacted journal is a full baseline, not a delta on an older snapshot.
    try self.rewrite_buffer.appendSlice(&BASELINE);

    var capture = try Capture.init(
        self.allocator,
        &memory.fabric,
        rewritten,
        encodeEntry,
        &self.rewrite_buffer,
        self.rewrite_buffer_size,
    );
    defer capture.deinit();

    // The baseline equals the state after exactly the first `copied` journal bytes.
    var copied: u64 = start: {
        // Mutations append their records before they release their shards.
        memory.fabric.lockAll();
        defer memory.fabric.unlockAll();

        if (!running.load(.acquire)) return error.PersistenceStopped;

        try capture.beginLocked();

        break :start self.size();
    };

    if (self.test_rewrite_started) |event| {
        event.set();
    }

    if (self.test_rewrite_gate) |event| {
        event.wait();
    }

    try capture.run(running);

    // Copy records journaled meanwhile until few remain. `lockUrgent` is needed because
    // under constant load the next flush always follows immediately.
    for (0..8) |_| {
        const end = end: {
            self.flush_mutex.lockUrgent();
            defer self.flush_mutex.unlock();

            try self.flushExclusive(.sync);

            break :end (try self.journal.stat()).size;
        };

        const length = end -| copied;
        try self.copyRecords(source, rewritten, copied, end);

        copied = @max(copied, end);
        if (length < FINAL_COPY_SIZE) break;
    }

    try rewritten.sync();

    // Only flushes change the journal file. Mutations continue and stay in the buffer.
    self.flush_mutex.lockUrgent();
    defer self.flush_mutex.unlock();

    if (!running.load(.acquire)) {
        return error.PersistenceStopped;
    }

    try self.flushExclusive(.sync);

    const end = (try self.journal.stat()).size;

    // Offsets are derived from this counter; never install a journal if it drifted.
    {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (end != self.base +% self.stored or copied > end) {
            return error.JournalSizeMismatch;
        }
    }

    if (copied < end) {
        try self.copyRecords(source, rewritten, copied, end);
        try rewritten.sync();
    }

    const rewritten_size: usize = @intCast((try rewritten.stat()).size);
    source.close();
    source_open = false;

    try fs.cwd().rename(rewritten_path, self.path);
    self.journal.close();
    self.journal = rewritten;

    {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.base = rewritten_size -% self.stored;
        self.last_rewrite_size.store(rewritten_size, .seq_cst);
        self.check_size_at.store(0, .monotonic);
    }

    fs.syncParent(self.path) catch |err| {
        self.context.resources.logger.warn(
            "# AOF rewritten but its directory was not synced: {any}",
            .{err},
        );
    };
}

/// Encodes one entry as the `SET` record that recreates it.
fn encodeEntry(
    output: *std.array_list.Managed(u8),
    key: []const u8,
    value: types.ZType,
    expired_at: i64,
) anyerror!void {
    const record_start = output.items.len;
    try output.appendNTimes(0, journal_record.HEADER_SIZE);

    try output.appendSlice(if (expired_at == 0) "*3\r\n$3\r\nSET\r\n" else "*5\r\n$3\r\nSET\r\n");

    try Encoder.write(output, .{ .str = key });
    try Encoder.write(output, value);

    if (expired_at != 0) {
        try output.print("$4\r\nPXAT\r\n:{d}\r\n", .{expired_at});
    }

    // The header can only be made now, when the payload is complete.
    const record = output.items[record_start..];
    record[0..journal_record.HEADER_SIZE].* =
        journal_record.headerOf(record[journal_record.HEADER_SIZE..]);
}

/// Appends journal bytes `[from, to)` to the rewritten file.
fn copyRecords(self: *Self, source: fs.File, destination: fs.File, from: u64, to: u64) !void {
    defer self.rewrite_buffer.clearRetainingCapacity();

    var offset = from;

    while (offset < to) {
        const length: usize = @intCast(@min(to - offset, self.rewrite_buffer_size));

        try self.rewrite_buffer.resize(length);

        if (try source.inner.readPositionalAll(
            runtime_io.get(),
            self.rewrite_buffer.items,
            offset,
        ) != length) {
            return error.UnexpectedEndOfFile;
        }

        try destination.writeAll(self.rewrite_buffer.items);

        offset += length;
    }
}

fn releaseRewriteBuffer(self: *Self) void {
    if (self.rewrite_buffer.capacity > self.rewrite_buffer_max_size) {
        self.rewrite_buffer.clearAndFree();
    } else {
        self.rewrite_buffer.clearRetainingCapacity();
    }
}

fn postponeRewrite(self: *Self) void {
    self.rewrite_not_before.store(
        runtime_io.awakeSeconds() + REWRITE_RETRY_SECONDS,
        .seq_cst,
    );
}

/// Makes every record appended before this call durable.
/// After a failure the last batch is retained, and the next call writes it again.
pub fn flush(self: *Self) !void {
    try self.flushExtent(.sync);
}

/// What a flush does with the queue.
const Extent = enum {
    /// Writes all records and makes them durable.
    sync,

    /// Only writes full chunks, so that their memory can be used again.
    full_chunks,
};

fn flushExtent(self: *Self, extent: Extent) !void {
    // The batch holds records of other clients as well.
    const protection = runtime_io.blockCancellation();
    defer runtime_io.restoreCancellation(protection);
    errdefer {
        self.failed.store(true, .release);

        self.mutex.lock();
        defer self.mutex.unlock();

        self.commit_done.broadcast();
    }

    self.flush_mutex.lock();
    defer self.flush_mutex.unlock();

    try self.flushExclusive(extent);
}

/// Flushes a batch left by a failed attempt, then the queue.
/// The caller holds `flush_mutex` but not `mutex`.
fn flushExclusive(self: *Self, extent: Extent) !void {
    var took_queue = false;
    while (true) {
        if (self.flushing == null) {
            if (took_queue) return;

            took_queue = true;
            self.mutex.lock();
            defer self.mutex.unlock();

            if (extent == .sync) {
                try self.queue.closeCurrent();
            }

            self.flushing = self.queue.takeClosed();

            // Chunks written earlier may still need a sync.
            const needs_sync = extent == .sync and self.synced != self.stored;
            if (self.flushing == null and !needs_sync) return;
        }

        if (self.pending_flush_offset) |offset| {
            try self.journal.inner.setLength(runtime_io.get(), offset);
        } else {
            self.pending_flush_offset = (try self.journal.stat()).size;
        }

        try self.journal.seekFromEnd(0);

        var end = self.stored;
        var next = self.flushing;
        while (next) |chunk| : (next = chunk.next) {
            try self.journal.writeAll(chunk.records());
            end = chunk.start + chunk.end;
        }

        if (extent == .sync) {
            try self.journal.sync();
        }

        self.pending_flush_offset = null;

        self.mutex.lock();
        defer self.mutex.unlock();

        self.stored = end;
        self.queue.recycle(self.flushing);
        self.flushing = null;

        if (extent == .sync) {
            self.synced = end;
        }

        self.commit_done.broadcast();
    }
}

/// Journal size at which the configuration asks for a rewrite.
fn rewriteSize(self: *const Self) u64 {
    const last_size = self.last_rewrite_size.load(.seq_cst);
    const config = self.context.config.aof;
    const growth = (@as(u128, last_size) * config.rewrite_percentage + 99) / 100;
    const grown_size = std.math.lossyCast(u64, last_size + @max(1, growth));

    // The minimum applies to every rewrite, or small journals would be rewritten constantly.
    return @max(config.rewrite_min_size, grown_size);
}

/// Determines whether accumulated journal growth meets the configured rewrite threshold.
/// The caller holds `mutex`.
fn rewriteNeeded(self: *Self) bool {
    const current_size = self.sizeLocked();
    const last_size = self.last_rewrite_size.load(.seq_cst);

    if (current_size < self.rewriteSize()) return false;

    if (self.rewrite_in_progress.load(.seq_cst)) return false;

    if (runtime_io.awakeSeconds() < self.rewrite_not_before.load(.seq_cst)) {
        return false;
    }

    self.context.resources.logger.log(
        .Info,
        "# AOF rewrite needed, current size: {d}, last rewrite size: {d}, growth: {d}",
        .{ current_size, last_size, current_size - last_size },
    );

    return true;
}

/// Stops background work and stores the remaining records, unless the
/// configuration disables that. Mutations must have ended.
pub fn stop(self: *Self) !void {
    if (self.flush_task) |*task| {
        task.deinit();
        self.flush_task = null;
    }

    if (self.commit_thread) |thread| {
        {
            self.mutex.lock();
            defer self.mutex.unlock();

            self.commit_stopping = true;
            self.commit_requested.signal();
        }

        thread.join();

        self.commit_thread = null;
    }

    self.mutex.lock();

    const rewrite_thread = self.rewrite_thread;
    self.rewrite_thread = null;

    self.mutex.unlock();

    if (rewrite_thread) |thread| {
        thread.join();
    }

    if (!self.flush_aof_on_shutdown) return;

    try self.flush();

    // Startup compares this time with snapshots to find a journal left behind
    // by a period without the AOF.
    if (self.strategy == .no) return;

    const time: std.Io.File.SetTimestamp = if (self.snapshot_time) |seconds|
        .{ .new = .fromNanoseconds(@as(i96, seconds) * std.time.ns_per_s) }
    else
        .now;

    self.journal.inner.setTimestamps(
        runtime_io.get(),
        .{ .access_timestamp = .now, .modify_timestamp = time },
    ) catch {};
}

/// Stops the journal if `stop` was not called, and releases its resources.
pub fn deinit(self: *Self) void {
    self.stop() catch |err| {
        self.context.resources.logger.err(
            "# failed to flush AOF during shutdown: {any}",
            .{err},
        );
    };

    self.queue.recycle(self.flushing);
    self.queue.deinit();
    self.rewrite_buffer.deinit();
    self.journal.close();
}
