//! Saves and restores the in-memory database using timestamped `.zcpf` snapshot files.
//! Snapshot values use the protocol encoding after a count-bearing file header.

const std = @import("std");
const fs = @import("fs");
const runtime_io = @import("runtime_io");
const sync = @import("sync");
const Agent = @import("../background/agent.zig");

const Config = @import("../config.zig");
const Fabric = @import("fabric.zig");
const Capture = @import("capture.zig");
const FileWindow = @import("file_window.zig");

// Context changes
const types = @import("../../protocol/types.zig");
const Serializer = @import("../../protocol/deserializer.zig").Deserializer;
const DeserializerT = @import("../../protocol/serializer.zig").SerializerT;
const fixed_buffer_stream = @import("../../protocol/fixed_buffer_stream.zig");
const frame = @import("../../protocol/frame.zig");

/// Protocol decoder specialized for reading a snapshot from a fixed-buffer reader.
const Deserializer = DeserializerT(fixed_buffer_stream.FixedBufferStream.Reader);

const Logger = @import("../logger.zig");

/// Directory used when no snapshot directory is configured.
const DEFAULT_PATH: []const u8 = "./persist/";

/// Name of an unfinished snapshot. Only one save runs at a time, and the next start or
/// save removes a file that a crash left behind.
const TEMPORARY_NAME = "dump.zcpf.tmp";

/// Encoded entries are written to disk in pieces of about this size.
const CHUNK_SIZE = 256 * 1024;

/// Metadata for a candidate snapshot file; `name` is owned by the discovering allocator.
const FileEntry = struct {
    /// Allocated basename of the snapshot file; caller frees the selected entry's name.
    name: []const u8,
    timestamp: i64,
};

/// Snapshot writer and reader bound to a configuration, logger, and storage allocator.
pub const Handler = @This();

/// Allocator for serializer state, temporary buffers, and snapshot paths.
allocator: std.mem.Allocator,

/// Decoder retained for the duration of this handler and released by `deinit`.
deserializer: Deserializer,

/// Server configuration associated with this persistence handler.
config: Config,

/// Logger used for filesystem errors that are handled locally.
logger: *Logger,

/// Configured snapshot directory; initialized to `DEFAULT_PATH` when omitted.
path: ?[]const u8,

/// Unix time of the state in the newest saved or loaded snapshot.
last_save: std.atomic.Value(i64),
save_lock: sync.Mutex = .{},
save_task: ?Agent.ScheduledTask = null,
save_in_progress: std.atomic.Value(bool) = .init(false),

/// Awake-clock milliseconds after which unfinished saves are abandoned.
give_up_at: std.atomic.Value(i64) = .init(std.math.maxInt(i64)),
test_started: ?*sync.Event = null,
test_gate: ?*sync.Event = null,

/// Initializes protocol decoding state and selects the configured or default directory.
pub fn init(
    allocator: std.mem.Allocator,
    config: Config,
    logger: *Logger,
    path: ?[]const u8,
) !Handler {
    var deserializer = try Deserializer.init(allocator);
    deserializer.max_depth = Deserializer.MAX_STORED_DEPTH;
    deserializer.accept_errors = false;

    return .{
        .allocator = allocator,
        .config = config,
        .deserializer = deserializer,
        .logger = logger,
        .path = path orelse config.snapshot.path orelse DEFAULT_PATH,
        .last_save = .init(runtime_io.timestamp()),
    };
}

/// Releases the decoder's allocated resources.
pub fn deinit(self: *Handler) void {
    self.stop();
    self.deserializer.deinit();
}

pub fn start(self: *Handler, agent: *Agent, fabric: *Fabric) !void {
    const interval = self.config.snapshot.interval_secs;
    if (interval == 0 or self.save_task != null) return;

    self.save_task = try agent.scheduleCancelable(
        saveScheduled,
        .{ self, fabric },
        interval,
    );
}

pub fn stop(self: *Handler) void {
    if (self.save_task) |*task| {
        task.deinit();
    }

    self.save_task = null;
}

fn saveScheduled(self: *Handler, fabric: *Fabric) void {
    _ = self.save(fabric) catch |err| {
        self.logger.err("# scheduled snapshot failed: {any}", .{err});
    };
}

/// Queues a snapshot and returns immediately. Only one save operation can be
/// synchronous, scheduled, or asynchronous at a time.
pub fn saveAsync(self: *Handler, agent: *Agent, fabric: *Fabric) !void {
    if (self.save_in_progress.swap(true, .acq_rel)) {
        return error.SaveInProgress;
    }

    errdefer self.save_in_progress.store(false, .release);

    try agent.schedule(saveAsynchronous, .{ self, fabric }, .{});
}

fn saveAsynchronous(self: *Handler, fabric: *Fabric) void {
    defer self.save_in_progress.store(false, .release);

    if (self.test_started) |event| {
        event.set();
    }

    if (self.test_gate) |event| {
        event.wait();
    }

    _ = self.saveLocked(fabric) catch |err| {
        self.logger.err("# asynchronous snapshot failed: {any}", .{err});
    };
}

/// Writes a snapshot of all memory entries and returns its byte length.
pub fn save(self: *Handler, fabric: *Fabric) !usize {
    if (self.save_in_progress.swap(true, .acq_rel)) return error.SaveInProgress;

    defer self.save_in_progress.store(false, .release);

    return self.saveLocked(fabric);
}

fn saveLocked(self: *Handler, fabric: *Fabric) !usize {
    // Shutdown stops the client that sent SAVE, but its snapshot must complete.
    const protection = runtime_io.blockCancellation();
    defer runtime_io.restoreCancellation(protection);

    self.save_lock.lock();
    defer self.save_lock.unlock();

    try fs.cwd().makePrivatePath(self.path.?);

    const io = runtime_io.get();
    const saved_at = runtime_io.timestamp();

    // Startup loads the highest number, so stay above files from a clock that ran ahead.
    const newest = try self.newestTimestamp() orelse saved_at;
    const timestamp = if (newest > saved_at) newest +| 1 else saved_at;
    const basename = try std.fmt.allocPrint(self.allocator, "dump_{d}.zcpf", .{timestamp});
    defer self.allocator.free(basename);

    const filename = try fs.path.join(
        self.allocator,
        &.{ self.path.?, basename },
    );
    defer self.allocator.free(filename);

    const temporary = try fs.path.join(self.allocator, &.{ self.path.?, TEMPORARY_NAME });
    defer self.allocator.free(temporary);

    const file = try fs.cwd().createFresh(temporary, .{ .permissions = fs.private_file });
    errdefer fs.cwd().deleteFile(temporary) catch {};

    var file_open = true;
    defer if (file_open) file.close();

    var buffer = try std.array_list.Managed(u8).initCapacity(self.allocator, CHUNK_SIZE);
    defer buffer.deinit();

    var capture = try Capture.init(self.allocator, fabric, file, encodeEntry, &buffer, CHUNK_SIZE);
    defer capture.deinit();

    capture.give_up_at = &self.give_up_at;
    try capture.checkDeadline();

    // Entry count and checksum are known only after streaming the entries, so
    // reserve a header of fixed width and fill it in afterwards.
    var header: [HEADER_SIZE]u8 = undefined;
    try file.writeAll(formatHeader(&header, 0, 0));
    try capture.begin();
    try capture.run(null);

    try file.inner.writePositionalAll(
        io,
        formatHeader(&header, capture.entries, capture.checksum.final()),
        0,
    );

    // Unlike `stat`, this works on a write-only file on Windows.
    const size: usize = @intCast(try file.inner.length(io));

    try capture.checkDeadline();
    try file.sync();

    // Windows cannot rename every open file.
    file.close();
    file_open = false;
    try fs.cwd().rename(temporary, filename);

    fs.syncParent(filename) catch |err| {
        self.logger.warn("# snapshot saved but its directory was not synced: {any}", .{err});
    };

    self.last_save.store(saved_at, .monotonic);

    self.prune(basename) catch |err| {
        self.logger.warn("# snapshot saved but retention failed: {any}", .{err});
    };

    return size;
}

/// Saves the final state before exit, waiting for a save that is still running:
/// that one may have started before the last writes.
pub fn saveFinal(self: *Handler, fabric: *Fabric) !usize {
    while (true) {
        return self.save(fabric) catch |err| switch (err) {
            error.SaveInProgress => {
                runtime_io.sleepNanoseconds(10 * std.time.ns_per_ms);
                continue;
            },
            else => err,
        };
    }
}

/// Makes saves that are unfinished at the given awake-clock time fail with
/// `ShutdownTimeout`; null lets them finish. Existing snapshots are not affected.
pub fn setDeadline(self: *Handler, awake_ms: ?i64) void {
    self.give_up_at.store(awake_ms orelse std.math.maxInt(i64), .release);
}

pub fn hasDeadline(self: *const Handler) bool {
    return self.give_up_at.load(.acquire) != std.math.maxInt(i64);
}

/// Locks the snapshot directory against use by another process, creating the
/// directory if needed. Two servers would replace and prune each other's files.
/// Also removes an unfinished snapshot, which only a crash leaves behind.
pub fn acquireLock(self: *Handler) !fs.File {
    try fs.cwd().makePrivatePath(self.path.?);

    const lock_path = try fs.path.join(self.allocator, &.{ self.path.?, ".lock" });
    defer self.allocator.free(lock_path);

    const lock = try fs.acquireLock(lock_path);
    errdefer lock.close();

    const temporary = try fs.path.join(self.allocator, &.{ self.path.?, TEMPORARY_NAME });
    defer self.allocator.free(temporary);

    fs.cwd().deleteFile(temporary) catch |err| {
        if (err != error.FileNotFound) {
            self.logger.warn("# unfinished snapshot {s} not removed: {any}", .{ temporary, err });
        }
    };

    return lock;
}

pub fn isSaveInProgress(self: *const Handler) bool {
    return self.save_in_progress.load(.acquire);
}

const HEADER_FORMAT = "zcpf%{d:0>20}\r\n:{x:0>8}\r\n";
const HEADER_SIZE = std.fmt.count(HEADER_FORMAT, .{ 0, 0 });

/// Zero padding keeps the width constant; readers parse the count as decimal.
fn formatHeader(buffer: *[HEADER_SIZE]u8, entries: usize, checksum: u32) []const u8 {
    return std.fmt.bufPrint(buffer, HEADER_FORMAT, .{ entries, checksum }) catch unreachable;
}

fn encodeEntry(
    output: *std.array_list.Managed(u8),
    key: []const u8,
    value: types.ZType,
    expired_at: i64,
) anyerror!void {
    try Serializer.write(output, .{ .str = key });
    try Serializer.write(output, value);
    try output.print(":{d}\r\n", .{expired_at});
}

fn prune(self: *Handler, protected_name: []const u8) !void {
    const keep = self.config.snapshot.keep_last;
    if (keep == 0) return;

    const dir = try fs.cwd().openDir(self.path.?, .{
        .follow_symlinks = false,
        .iterate = true,
    });
    defer dir.close();

    const entries = try self.listSnapshots(dir);
    defer self.freeEntries(entries);

    if (entries.len <= keep) return;

    var kept_others: usize = 0;
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.name, protected_name)) continue;

        if (kept_others < keep - 1) {
            kept_others += 1;
            continue;
        }

        try dir.deleteFile(entry.name);
    }
}

/// Returns the snapshot files in a directory, newest first; free with `freeEntries`.
fn listSnapshots(self: *Handler, dir: fs.Dir) ![]FileEntry {
    var entries: std.array_list.Managed(FileEntry) = .init(self.allocator);
    errdefer {
        for (entries.items) |entry| {
            self.allocator.free(entry.name);
        }

        entries.deinit();
    }

    var iterator = dir.iterate();
    while (try iterator.next()) |file| {
        if (file.kind != .file) continue;

        const timestamp = snapshotTimestamp(file.name) orelse continue;
        try entries.ensureUnusedCapacity(1);

        entries.appendAssumeCapacity(.{
            .name = try self.allocator.dupe(u8, file.name),
            .timestamp = timestamp,
        });
    }

    std.mem.sort(FileEntry, entries.items, {}, newer);

    return entries.toOwnedSlice();
}

fn freeEntries(self: *Handler, entries: []FileEntry) void {
    for (entries) |entry| {
        self.allocator.free(entry.name);
    }

    self.allocator.free(entries);
}

/// Opens the snapshot directory, or returns `SnapshotNotFound` if it is missing.
fn openDirectory(self: *Handler) !fs.Dir {
    return fs.cwd().openDir(self.path.?, .{
        .follow_symlinks = false,
        .iterate = true,
    }) catch |err| switch (err) {
        error.FileNotFound => error.SnapshotNotFound,
        else => err,
    };
}

/// Returns the Unix time of the newest snapshot file without reading it.
pub fn newestTimestamp(self: *Handler) !?i64 {
    const dir = self.openDirectory() catch |err| switch (err) {
        error.SnapshotNotFound => return null,
        else => return err,
    };
    defer dir.close();

    const entries = try self.listSnapshots(dir);
    defer self.freeEntries(entries);

    return if (entries.len == 0) null else entries[0].timestamp;
}

fn newer(_: void, a: FileEntry, b: FileEntry) bool {
    return a.timestamp > b.timestamp;
}

fn snapshotTimestamp(name: []const u8) ?i64 {
    const prefix = "dump_";
    const suffix = ".zcpf";

    if (name.len <= prefix.len + suffix.len or !std.mem.startsWith(u8, name, prefix) or
        !std.mem.endsWith(u8, name, suffix))
    {
        return null;
    }

    const digits = name[prefix.len .. name.len - suffix.len];
    if (digits.len > 1 and digits[0] == '0') return null;

    for (digits) |digit| {
        if (!std.ascii.isDigit(digit)) return null;
    }

    return std.fmt.parseInt(i64, digits, 10) catch null;
}

/// Loads the newest valid snapshot from the configured directory into empty memory.
/// Returns `SnapshotNotFound` if there is none and `InvalidFile` if files exist but
/// all are damaged. Memory is empty after any error.
pub fn load(self: *Handler, fabric: *Fabric) !void {
    try self.loadSnapshot(fabric, false);
}

/// Retains historical entries until the AOF overlay has been replayed.
pub fn loadForReplay(self: *Handler, fabric: *Fabric) !void {
    fabric.replaying = true;
    defer fabric.replaying = false;

    try self.loadSnapshot(fabric, true);
}

fn loadSnapshot(self: *Handler, fabric: *Fabric, historical: bool) !void {
    const dir = try self.openDirectory();
    defer dir.close();

    const candidates = try self.listSnapshots(dir);
    defer self.freeEntries(candidates);

    if (candidates.len == 0) return error.SnapshotNotFound;

    // Maps that grow while most entries are already loaded need more memory than
    // they did originally, so a full server could not restore its own snapshot.
    fabric.unlimited = true;
    defer fabric.unlimited = false;

    for (candidates, 0..) |candidate, index| {
        self.loadFile(dir, candidate.name, fabric, historical) catch |err| {
            // Only damage justifies older data. Any other error, such as a lack of
            // memory, may be temporary and must not make the server drop entries.
            if (err != error.InvalidFile) return err;

            self.logger.err("# snapshot {s} is damaged", .{candidate.name});

            continue;
        };

        self.last_save.store(@min(candidate.timestamp, runtime_io.timestamp()), .monotonic);

        if (index != 0) {
            self.logger.warn(
                "# loaded fallback snapshot {s}; newer corruption detected",
                .{candidate.name},
            );
        }

        return;
    }

    return error.InvalidFile;
}

/// Validates one snapshot completely, then applies it.
fn loadFile(
    self: *Handler,
    dir: fs.Dir,
    name: []const u8,
    fabric: *Fabric,
    historical: bool,
) !void {
    const file = try dir.openFile(name, .{ .mode = .read_only, .follow_symlinks = false });
    defer file.close();

    var window: FileWindow = try .init(self.allocator, file, FileWindow.DEFAULT_SIZE);
    defer window.deinit();

    // The header is much smaller than the window.
    _ = try window.readMore();

    const header = try parseHeader(window.unread());
    window.skip(header.length);

    defer self.deserializer.reset();

    var checksum: std.hash.Crc32 = .init();
    for (0..header.entries) |_| {
        _ = try self.readEntry(&window, &checksum);
    }

    while (window.unread().len < 2 and try window.readMore()) {}

    const rest = window.unread();
    if (rest.len != 0 and !std.mem.eql(u8, rest, "\x03")) return error.InvalidFile;

    checksum.update(rest);
    if (checksum.final() != header.checksum) return error.InvalidFile;

    errdefer fabric.flush();

    const now = if (historical) 0 else Fabric.unixMillis();
    window.seek(header.length);

    for (0..header.entries) |_| {
        const entry = try self.readEntry(&window, null);
        if (entry.deadline != 0 and entry.deadline <= now) continue;

        try fabric.putExpiring(entry.key, entry.value, entry.deadline);
    }
}

const Header = struct {
    entries: usize,
    checksum: u32,

    /// Bytes before the first entry.
    length: usize,
};

/// Parses `zcpf%<entries>\r\n:<crc32 as 8 hex digits>\r\n`.
fn parseHeader(bytes: []const u8) error{InvalidFile}!Header {
    const magic = "zcpf%";
    const checksum_size = ":00000000\r\n".len;
    if (!std.mem.startsWith(u8, bytes, magic)) return error.InvalidFile;

    const count_end = std.mem.indexOfPos(
        u8,
        bytes,
        magic.len,
        "\r\n",
    ) orelse return error.InvalidFile;

    const checksum = bytes[count_end + 2 ..];
    if (checksum.len < checksum_size or checksum[0] != ':' or
        !std.mem.eql(u8, checksum[9..11], "\r\n"))
    {
        return error.InvalidFile;
    }

    for (checksum[1..9]) |digit| {
        if (!std.ascii.isHex(digit)) return error.InvalidFile;
    }

    return .{
        .entries = std.fmt.parseInt(
            usize,
            bytes[magic.len..count_end],
            10,
        ) catch return error.InvalidFile,
        .checksum = std.fmt.parseInt(u32, checksum[1..9], 16) catch return error.InvalidFile,
        .length = count_end + 2 + checksum_size,
    };
}

/// Key, value, and deadline.
const values_per_entry = 3;

const Entry = struct { key: []const u8, value: types.ZType, deadline: i64 };

/// Decodes one entry, which stays valid until the next call, and adds it to `checksum`.
fn readEntry(self: *Handler, window: *FileWindow, checksum: ?*std.hash.Crc32) !Entry {
    self.deserializer.reset();

    var scanner: frame.Scanner = .{ .remaining = values_per_entry };
    const length = while (true) {
        const end = scanner.scanValues(window.unread()) catch return error.InvalidFile;
        if (end) |length| break length;
        if (!try window.readMore()) return error.InvalidFile;
    };

    const bytes = window.unread()[0..length];
    window.skip(length);

    if (checksum) |sum| {
        sum.update(bytes);
    }

    var stream = fixed_buffer_stream.fixedBufferStream(bytes);
    const reader = stream.reader();
    const key = try self.readValue(reader);
    const value = try self.readValue(reader);
    const deadline = try self.readValue(reader);
    if (key != .str or deadline != .int or deadline.int < 0) return error.InvalidFile;
    if (stream.pos != length) return error.InvalidFile;

    return .{ .key = key.str, .value = value, .deadline = deadline.int };
}

fn readValue(self: *Handler, reader: fixed_buffer_stream.FixedBufferStream.Reader) !types.ZType {
    return self.deserializer.process(reader) catch |err| switch (err) {
        error.OutOfMemory => err,
        else => error.InvalidFile,
    };
}
