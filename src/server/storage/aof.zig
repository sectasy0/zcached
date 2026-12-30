//! Implements the append-only journal used to record successful mutations.
//!
//! Writers append records to `buffer` under `mutex`. A flush takes the whole
//! buffer and performs disk I/O without that mutex, so records keep accumulating
//! for the next flush. A rewrite streams a point-in-time baseline to a new file,
//! copies the records journaled meanwhile, and replaces the journal.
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

const types = @import("../../protocol/types.zig");
const frame = @import("../../protocol/frame.zig");
const Encoder = @import("../../protocol/deserializer.zig").Deserializer;

/// Alias for this module's journal handler.
const Self = @This();

/// Path to the AOF (Append Only File).
/// Stores all write operations and is used to reconstruct
/// the database state after a restart.
pub const AOF_PATH = "aof.log";

/// Standard buffer size for normal AOF writes.
/// Holds new entries before they are flushed to disk.
/// 8 KiB is a compromise between frequent flushes and memory usage.
pub const BUFFER_SIZE = 8192; // 8 KiB
/// Maximum capacity retained after a successful flush.
/// Pending bytes must remain intact until they have been written.
pub const BUFFER_MAX_SIZE = 65536; // 64 KiB

const BASELINE = "*1\r\n$5\r\nFLUSH\r\n\x03";
/// A rewrite stops copying concurrently once less than this remains, and copies
/// the rest while mutations wait.
const FINAL_COPY_SIZE = 1024 * 1024;
/// With `.auto`, mutations wait for the disk only while more than this is not durable
/// yet. It bounds both the memory used and the data that a crash can lose.
pub const AUTO_PENDING_LIMIT = 1024 * 1024;
/// Delay before a failed automatic rewrite is attempted again.
const REWRITE_RETRY_SECONDS = 60;

/// Configurable policy controlling when buffered journal entries reach disk.
pub const Strategy = Config.AOFConfig.FlushStrategy;

/// Open journal file; ownership is held until `deinit`.
journal: fs.File,
/// Path of the journal file; borrowed from configuration or the static default.
path: []const u8,
/// Serializes flushes and journal replacement. Protects `journal`, `flushing`,
/// and `pending_flush_offset`.
flush_mutex: sync.Mutex = .{},
/// Protects `buffer`, `appended`, `synced`, and the commit thread's state.
mutex: sync.Mutex = .{},
/// Records not yet taken by a flush.
buffer: std.array_list.Managed(u8),
/// Records being flushed; retained after a failure until a retry succeeds.
flushing: std.array_list.Managed(u8),
/// Value of `appended` once `flushing` is durable.
flushing_end: u64 = 0,
/// File offset before a flush that has not yet been fully written and synced.
pending_flush_offset: ?u64 = null,
/// Total bytes ever appended, and how many of them are durable.
appended: u64 = 0,
synced: u64 = 0,

/// Scheduled periodic flush task for the `.everysec` strategy.
flush_task: ?Agent.ScheduledTask = null,
/// Performs flushes for `.always` and `.auto`, so that one sync covers many clients.
commit_thread: ?std.Thread = null,
commit_requested: sync.Condition = .{},
commit_done: sync.Condition = .{},
commit_stopping: bool = false,
/// Set when the commit thread gave up; every later commit fails with it.
commit_error: ?anyerror = null,
/// Whether any record could not be stored. The server stops when this happens.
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
/// Journal length including records that are still buffered.
size: std.atomic.Value(usize) = .init(0),

/// Lets tests run mutations between the start of a rewrite and its first shard.
test_rewrite_started: ?*sync.Event = null,
test_rewrite_gate: ?*sync.Event = null,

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
    try createParent(path);
    const journal = fs.cwd().openFile(path, .{ .mode = .read_write }) catch |err| switch (err) {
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
        .flushing = .init(allocator),
        .rewrite_buffer = try std.array_list.Managed(u8).initCapacity(
            allocator,
            context.config.aof.rewrite_buffer_size,
        ),
        .allocator = allocator,
        .size = .init(current_size),
        .last_rewrite_size = .init(current_size),
    };
}

/// Locks the journal at `journal_path` against use by another process.
/// A separate file is locked because a rewrite replaces the journal itself.
pub fn acquireLock(allocator: std.mem.Allocator, journal_path: ?[]const u8) !fs.File {
    const path = journal_path orelse AOF_PATH;
    try createParent(path);
    const lock_path = try std.fmt.allocPrint(allocator, "{s}.lock", .{path});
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

/// Adds one record to the buffer, appending the record terminator if needed.
/// The record is not durable until a following `commit` succeeds.
/// Empty commands and the disabled strategy are ignored.
pub fn appendBuffered(self: *Self, command: []const u8) !void {
    if (command.len == 0 or self.strategy == .no) return;

    self.mutex.lock();
    defer self.mutex.unlock();

    // A record after a missing one could change the result of replaying its key.
    if (self.failed.load(.acquire)) return error.PersistenceStopped;
    errdefer self.failed.store(true, .release);
    const terminated = command[command.len - 1] == frame.DELIMITER;
    try self.buffer.ensureUnusedCapacity(command.len + 1);
    self.buffer.appendSliceAssumeCapacity(command);
    if (!terminated) self.buffer.appendAssumeCapacity(frame.DELIMITER);
    try self.recordAppended(command.len + @intFromBool(!terminated));
}

/// Encodes protocol values as one terminated command and appends them to the journal.
/// Serialization errors leave the buffer unchanged; disabled journaling is a no-op.
pub fn appendCommand(self: *Self, command_items: []const types.ZType) !void {
    if (command_items.len == 0 or self.strategy == .no) return;
    {
        self.mutex.lock();
        defer self.mutex.unlock();
        const offset = self.buffer.items.len;
        errdefer self.buffer.shrinkRetainingCapacity(offset);
        try Encoder.writeArray(&self.buffer, command_items);
        try self.buffer.append(frame.DELIMITER);
        try self.recordAppended(self.buffer.items.len - offset);
    }
    try self.commit();
}

/// Updates accounting for appended bytes and starts a rewrite when due.
/// The caller holds `mutex`.
fn recordAppended(self: *Self, appended_size: usize) !void {
    self.appended += appended_size;
    _ = self.size.fetchAdd(appended_size, .seq_cst);

    if (!self.rewriteNeeded()) return;
    if (self.rewrite_thread) |thread| thread.join();
    self.rewrite_thread = null;
    self.rewrite_in_progress.store(true, .seq_cst);
    self.rewrite_thread = std.Thread.spawn(.{}, Self.rewrite, .{self}) catch |err| {
        // The record itself is safe; only compaction is postponed.
        self.postponeRewrite();
        self.rewrite_in_progress.store(false, .seq_cst);
        self.context.resources.logger.err("# failed to start AOF rewrite: {any}", .{err});
        return;
    };
}

/// Applies the flush policy to everything appended before this call.
/// For `.always` it returns once those records are on disk. For `.auto` it starts a
/// flush at the threshold, and waits only if the disk falls behind. Call it without
/// holding a shard lock so that concurrent commits share one sync.
pub fn commit(self: *Self) !void {
    switch (self.strategy) {
        .always => {
            self.mutex.lock();
            const target = self.appended;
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
            if (due) self.commit_requested.signal();
            // Above the threshold, so what is waited for is always being flushed.
            const limit = @max(AUTO_PENDING_LIMIT, self.auto_flush_threshold *| 2);
            try self.waitSynced(self.appended -| limit);
        },
        // Buffered data is flushed by the background task queue.
        .everysec, .no => {},
    }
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
fn flushDue(self: *const Self) bool {
    const pending = self.appended - self.synced;
    return if (self.strategy == .auto) pending >= self.auto_flush_threshold else pending != 0;
}

fn runCommits(self: *Self) void {
    while (true) {
        self.mutex.lock();
        while (!self.flushDue() and !self.commit_stopping)
            self.commit_requested.wait(&self.mutex);
        const finished = !self.flushDue();
        self.mutex.unlock();
        if (finished) return;

        self.flush() catch |err| {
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
    return self.appended - self.synced;
}

/// Starts the background flushing that the strategy needs. Repeated calls are harmless.
/// The journal must not move in memory afterwards.
pub fn start(self: *Self) !void {
    if ((self.strategy == .always or self.strategy == .auto) and self.commit_thread == null)
        self.commit_thread = try std.Thread.spawn(.{}, runCommits, .{self});
    if (self.strategy == .everysec and self.flush_task == null)
        self.flush_task = try self.context.resources.agent.scheduleCancelable(flushQueued, .{self}, 1);
}

/// Reports whether the journal starts with a complete-state baseline.
pub fn hasBaseline(self: *Self) !bool {
    const journal = try fs.cwd().openFile(self.path, .{});
    defer journal.close();
    var prefix: [BASELINE.len]u8 = undefined;
    if ((try journal.stat()).size < prefix.len) return false;
    return try journal.readAll(&prefix) == prefix.len and std.mem.eql(u8, &prefix, BASELINE);
}

/// Installs a complete-state baseline before accepting new mutations.
pub fn ensureBaseline(self: *Self) !void {
    if (self.strategy == .no or try self.hasBaseline()) return;
    self.rewriteChecked() catch return error.AofBaselineFailed;
}

/// Reads the journal for replay and removes a record torn by an interrupted write.
/// Returns only complete records, owned by the caller. A journal damaged anywhere
/// else is rejected with `InvalidFile` and left untouched.
pub fn recover(self: *Self) ![]u8 {
    self.flush_mutex.lock();
    defer self.flush_mutex.unlock();
    const io = runtime_io.get();

    const journal = try fs.cwd().openFile(self.path, .{ .mode = .read_only });
    defer journal.close();
    const file_size: usize = @intCast((try journal.stat()).size);
    var bytes = try self.allocator.alloc(u8, file_size);
    errdefer self.allocator.free(bytes);
    if (try journal.readAll(bytes) != bytes.len) return error.InvalidFile;

    var records: Records = .{ .bytes = bytes };
    while (records.next()) |_| if (records.malformed) {
        self.context.resources.logger.err("# malformed complete record in AOF replay", .{});
        return error.InvalidFile;
    };
    const tail = bytes[records.offset..];
    if (tail.len == 0) return bytes;

    // A damaged length makes intact records after it look like one torn payload.
    if (endsWithRecord(tail)) {
        self.context.resources.logger.err("# damaged record length in AOF replay at offset {d}", .{records.offset});
        return error.InvalidFile;
    }
    // The tail may still hold more than one record; keep a copy of what is removed.
    if (std.mem.indexOfScalar(u8, tail, frame.DELIMITER) != null) try self.preserveTail(tail);

    try self.journal.inner.setLength(io, records.offset);
    try self.journal.sync();
    try self.journal.seekFromEnd(0);
    _ = self.size.fetchSub(tail.len, .seq_cst);
    self.last_rewrite_size.store(self.size.load(.seq_cst), .seq_cst);
    self.context.resources.logger.warn(
        "# Truncated torn trailing AOF record ({d} bytes removed)",
        .{tail.len},
    );
    if (self.allocator.remap(bytes, records.offset)) |shrunk| return shrunk;
    const complete = try self.allocator.dupe(u8, bytes[0..records.offset]);
    self.allocator.free(bytes);
    bytes = complete;
    return complete;
}

/// Iterates over delimiter-terminated records, following declared value lengths.
pub const Records = struct {
    bytes: []u8,
    /// Start of the next record; after the last one, start of the torn tail.
    offset: usize = 0,
    /// Whether the most recently returned record violates the encoding rules.
    malformed: bool = false,

    pub fn next(self: *Records) ?[]u8 {
        const rest = self.bytes[self.offset..];
        var scanner: frame.Scanner = .{};
        const length = scanner.scan(rest) orelse return null;
        self.malformed = scanner.malformed;
        self.offset += length + 1;
        return rest[0..length];
    }
};

/// Reports whether `tail` ends with a complete, well-formed command record.
fn endsWithRecord(tail: []const u8) bool {
    if (tail[tail.len - 1] != frame.DELIMITER) return false;
    var end = tail.len - 1;
    while (std.mem.lastIndexOfScalar(u8, tail[0..end], frame.DELIMITER)) |position| {
        end = position;
        const candidate = tail[position + 1 ..];
        if (candidate[0] != '*') continue;
        var scanner: frame.Scanner = .{};
        const length = scanner.scan(candidate) orelse continue;
        if (!scanner.malformed and length == candidate.len - 1) return true;
    }
    return false;
}

fn preserveTail(self: *Self, tail: []const u8) !void {
    const path = try std.fmt.allocPrint(self.allocator, "{s}.torn", .{self.path});
    defer self.allocator.free(path);
    const file = try fs.cwd().createFile(path, .{ .permissions = fs.private_file });
    defer file.close();
    try file.writeAll(tail);
    try file.sync();
    self.context.resources.logger.warn("# torn AOF tail saved to {s}", .{path});
}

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
        .{self.size.load(.seq_cst)},
    );
    defer self.releaseRewriteBuffer();
    self.performRewrite() catch |err| {
        self.postponeRewrite();
        self.context.resources.logger.err("# AOF rewrite failed; keeping the current journal: {any}", .{err});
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
    const rewritten = try fs.cwd().createFile(rewritten_path, .{
        .read = true,
        .truncate = true,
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
    try self.rewrite_buffer.appendSlice(BASELINE);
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
        break :start self.size.load(.seq_cst);
    };
    if (self.test_rewrite_started) |event| event.set();
    if (self.test_rewrite_gate) |event| event.wait();
    try capture.run(running);

    // Copy records journaled meanwhile until few remain. `lockUrgent` is needed because
    // under constant load the next flush always follows immediately.
    for (0..8) |_| {
        const end = end: {
            self.flush_mutex.lockUrgent();
            defer self.flush_mutex.unlock();
            try self.flushExclusive();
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
    if (!running.load(.acquire)) return error.PersistenceStopped;
    try self.flushExclusive();
    const end = (try self.journal.stat()).size;
    // Offsets are derived from this counter; never install a journal if it drifted.
    {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (end + self.buffer.items.len != self.size.load(.seq_cst) or copied > end) return error.JournalSizeMismatch;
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
        self.size.store(rewritten_size + self.buffer.items.len, .seq_cst);
        self.last_rewrite_size.store(rewritten_size, .seq_cst);
    }
    fs.syncParent(self.path) catch |err| {
        self.context.resources.logger.warn("# AOF rewritten but its directory was not synced: {any}", .{err});
    };
}

/// Encodes one entry as the `SET` record that recreates it.
fn encodeEntry(output: *std.array_list.Managed(u8), key: []const u8, value: types.ZType, expired_at: i64) anyerror!void {
    try output.appendSlice(if (expired_at == 0) "*3\r\n$3\r\nSET\r\n" else "*5\r\n$3\r\nSET\r\n");
    try Encoder.write(output, .{ .str = key });
    try Encoder.write(output, value);
    if (expired_at != 0) try output.print("$4\r\nPXAT\r\n:{d}\r\n", .{expired_at});
    try output.append(frame.DELIMITER);
}

/// Appends journal bytes `[from, to)` to the rewritten file.
fn copyRecords(self: *Self, source: fs.File, destination: fs.File, from: u64, to: u64) !void {
    defer self.rewrite_buffer.clearRetainingCapacity();
    var offset = from;
    while (offset < to) {
        const length: usize = @intCast(@min(to - offset, self.rewrite_buffer_size));
        try self.rewrite_buffer.resize(length);
        if (try source.inner.readPositionalAll(runtime_io.get(), self.rewrite_buffer.items, offset) != length)
            return error.UnexpectedEndOfFile;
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
    self.rewrite_not_before.store(runtime_io.awakeSeconds() + REWRITE_RETRY_SECONDS, .seq_cst);
}

/// Makes every record appended before this call durable.
/// After a failure the records are retained, and the next call writes them again.
pub fn flush(self: *Self) !void {
    // The batch holds records of other clients as well.
    const protection = runtime_io.blockCancellation();
    defer runtime_io.restoreCancellation(protection);
    errdefer self.failed.store(true, .release);
    self.flush_mutex.lock();
    defer self.flush_mutex.unlock();

    try self.flushExclusive();
}

/// Flushes a batch left by a failed attempt, then the current buffer.
/// The caller holds `flush_mutex` but not `mutex`.
fn flushExclusive(self: *Self) !void {
    var took_buffer = false;
    while (true) {
        if (self.flushing.items.len == 0) {
            if (took_buffer) return;
            took_buffer = true;
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.buffer.items.len == 0) return;
            std.mem.swap(std.array_list.Managed(u8), &self.buffer, &self.flushing);
            self.flushing_end = self.appended;
        }

        if (self.pending_flush_offset) |offset| {
            try self.journal.inner.setLength(runtime_io.get(), offset);
        } else {
            self.pending_flush_offset = (try self.journal.stat()).size;
        }
        try self.journal.seekFromEnd(0);
        try self.journal.writeAll(self.flushing.items);
        try self.journal.sync();
        self.pending_flush_offset = null;

        if (self.flushing.capacity > self.buffer_max_size) {
            self.flushing.clearAndFree();
        } else {
            self.flushing.clearRetainingCapacity();
        }
        self.mutex.lock();
        defer self.mutex.unlock();
        self.synced = self.flushing_end;
        self.commit_done.broadcast();
    }
}

/// Determines whether accumulated journal growth meets the configured rewrite threshold.
fn rewriteNeeded(self: *Self) bool {
    const current_size = self.size.load(.seq_cst);
    const last_size = self.last_rewrite_size.load(.seq_cst);
    const rewrite_percentage = self.context.config.aof.rewrite_percentage;

    // The minimum applies to every rewrite, or small journals would be rewritten constantly.
    if (current_size < self.context.config.aof.rewrite_min_size or current_size <= last_size) return false;
    const growth = current_size - last_size;
    if (@as(u128, growth) * 100 < @as(u128, last_size) * rewrite_percentage) return false;
    if (self.rewrite_in_progress.load(.seq_cst)) return false;
    if (runtime_io.awakeSeconds() < self.rewrite_not_before.load(.seq_cst)) return false;

    self.context.resources.logger.log(
        .Info,
        "# AOF rewrite needed, current size: {d}, last rewrite size: {d}, growth: {d}",
        .{ current_size, last_size, growth },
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
    if (rewrite_thread) |thread| thread.join();

    if (!self.flush_aof_on_shutdown) return;
    try self.flush();
    // Startup compares this time with snapshots to find a journal left behind
    // by a period without the AOF.
    if (self.strategy == .no) return;
    const time: std.Io.File.SetTimestamp = if (self.snapshot_time) |seconds|
        .{ .new = .fromNanoseconds(@as(i96, seconds) * std.time.ns_per_s) }
    else
        .now;
    self.journal.inner.setTimestamps(runtime_io.get(), .{ .access_timestamp = .now, .modify_timestamp = time }) catch {};
}

/// Stops the journal if `stop` was not called, and releases its resources.
pub fn deinit(self: *Self) void {
    self.stop() catch |err| {
        self.context.resources.logger.err("# failed to flush AOF during shutdown: {any}", .{err});
    };
    self.buffer.deinit();
    self.flushing.deinit();
    self.rewrite_buffer.deinit();
    self.journal.close();
}
