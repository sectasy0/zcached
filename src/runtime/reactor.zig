//! Owner-thread-only, one-shot readiness reactor.
//! Architectural reference: Bun/TigerBeetle's completion queues and kqueue
//! EV_ONESHOT at oven-sh/bun e14a3af491ece8d1b0309e76ae3022b4fad91f16/src/io.
//! That Bun revision is MIT-licensed (README.md, "License"). This is an
//! independent implementation using std APIs; no Bun source is copied.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const winsock = if (builtin.os.tag == .windows) @import("winsock.zig") else undefined;
const Reactor = @This();

/// Read or write readiness requested for a descriptor.
pub const Interest = enum { read, write };
/// Identifies one descriptor's readiness direction in this reactor.
pub const Key = struct {
    fd: std.Io.net.Socket.Handle,
    interest: Interest,
};

/// Current one-shot registration and its completion state.
const Watch = struct {
    /// Monotonic token used to reject stale native completions.
    id: u64,
    /// Set once readiness arrives, retained until emitted by `wait`.
    ready: bool = false,
    pending: ?*anyopaque = null,
};

const Overlapped = if (builtin.os.tag == .windows) struct {
    const windows = std.os.windows;
    const Self = @This();

    extern "kernel32" fn CreateIoCompletionPort(
        file: ?windows.HANDLE,
        existing: ?windows.HANDLE,
        key: usize,
        threads: u32,
    ) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn CloseHandle(handle: windows.HANDLE) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn CancelIoEx(
        file: windows.HANDLE,
        overlapped: *winsock.WSAOVERLAPPED,
    ) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn PostQueuedCompletionStatus(
        port: windows.HANDLE,
        bytes: u32,
        key: usize,
        overlapped: ?*winsock.WSAOVERLAPPED,
    ) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn GetQueuedCompletionStatus(
        port: windows.HANDLE,
        bytes: *u32,
        key: *usize,
        overlapped: *?*winsock.WSAOVERLAPPED,
        timeout: u32,
    ) callconv(.winapi) windows.BOOL;

    const Pending = struct {
        overlapped: winsock.WSAOVERLAPPED = .{},
        key: Key,
        accepted: ?winsock.SOCKET = null,
        /// Private copy of the bytes being sent: a cancelled send may still read them
        /// after the caller has freed its buffer.
        write_bytes: []u8 = &.{},
        buffer: [128]u8 = undefined,
        byte: u8 = undefined,
    };
    /// Upper bound for one overlapped send, and therefore for its copy.
    const max_write_bytes = 64 * 1024;
    const ConnectAddress = struct { bytes: [128]u8, length: usize };

    allocator: std.mem.Allocator,
    completion: windows.HANDLE,

    associated: std.AutoHashMapUnmanaged(std.Io.net.Socket.Handle, void) = .empty,
    active: std.AutoHashMapUnmanaged(Key, *Pending) = .empty,
    accepted: std.AutoHashMapUnmanaged(Key, winsock.SOCKET) = .empty,
    connects: std.AutoHashMapUnmanaged(Key, ConnectAddress) = .empty,
    writes: std.AutoHashMapUnmanaged(Key, []const u8) = .empty,
    completed_writes: std.AutoHashMapUnmanaged(Key, usize) = .empty,
    completion_errors: std.AutoHashMapUnmanaged(Key, anyerror) = .empty,
    pending_operations: usize = 0,

    pub fn init(allocator: std.mem.Allocator) !Self {
        try winsock.startup();
        errdefer winsock.cleanup();
        const invalid_handle: windows.HANDLE = @ptrFromInt(std.math.maxInt(usize));
        const completion = CreateIoCompletionPort(invalid_handle, null, 0, 1) orelse {
            std.log.err("IOCP creation failed: {t}", .{windows.GetLastError()});
            return error.IocpCreationFailed;
        };
        return .{ .allocator = allocator, .completion = completion };
    }

    pub fn deinit(self: *Self) void {
        self.cancelAndDrain();

        var accepted = self.accepted.valueIterator();
        while (accepted.next()) |socket| {
            winsock.close(socket.*);
        }

        self.active.deinit(self.allocator);
        self.associated.deinit(self.allocator);
        self.accepted.deinit(self.allocator);
        self.connects.deinit(self.allocator);
        self.writes.deinit(self.allocator);
        self.completed_writes.deinit(self.allocator);
        self.completion_errors.deinit(self.allocator);

        _ = CloseHandle(self.completion);

        winsock.cleanup();
        self.* = undefined;
    }

    pub fn notify(self: *const Self) void {
        if (PostQueuedCompletionStatus(self.completion, 0, 0, null) == .FALSE) {
            @panic("reactor wake failed");
        }
    }

    pub fn arm(self: *Self, key: Key) !void {
        if (self.active.contains(key)) return;

        if (!self.associated.contains(key.fd)) {
            try self.associated.ensureUnusedCapacity(self.allocator, 1);
            if (CreateIoCompletionPort(key.fd, self.completion, 0, 0) == null) {
                std.log.err("IOCP association failed for socket {d} ({s}): {t}", .{
                    @intFromPtr(key.fd), @tagName(key.interest), windows.GetLastError(),
                });
                return error.IocpAssociationFailed;
            }
            self.associated.putAssumeCapacity(key.fd, {});
        }

        try self.active.ensureUnusedCapacity(self.allocator, 1);
        try self.accepted.ensureUnusedCapacity(self.allocator, 1);
        try self.completion_errors.ensureUnusedCapacity(self.allocator, 1);
        try self.completed_writes.ensureUnusedCapacity(self.allocator, 1);

        const pending = try self.allocator.create(Pending);
        pending.* = .{ .key = key };
        var armed = false;
        defer if (!armed) {
            _ = self.active.remove(key);
            self.destroy(pending);
        };

        self.active.putAssumeCapacity(key, pending);
        if (key.interest == .write) {
            if (self.connects.fetchRemove(key)) |address| {
                @memcpy(
                    pending.buffer[0..address.value.length],
                    address.value.bytes[0..address.value.length],
                );

                try winsock.connectPending(
                    winsock.fromHandle(key.fd),
                    &pending.buffer,
                    address.value.length,
                    &pending.overlapped,
                );
            } else if (self.writes.fetchRemove(key)) |bytes| {
                pending.write_bytes = try self.allocator.dupe(u8, bytes.value[0..@min(bytes.value.len, max_write_bytes)]);

                try winsock.sendPendingBuffer(winsock.fromHandle(key.fd), &pending.overlapped, pending.write_bytes);
            } else return error.MissingWindowsWrite;
        } else if (winsock.isListener(winsock.fromHandle(key.fd))) {
            const family = try winsock.socketFamily(winsock.fromHandle(key.fd));
            pending.accepted = try winsock.makeSocket(family, 1, 6);
            errdefer winsock.close(pending.accepted.?);

            try winsock.acceptPending(
                winsock.fromHandle(key.fd),
                pending.accepted.?,
                &pending.buffer,
                &pending.overlapped,
            );
        } else {
            try winsock.recvPending(winsock.fromHandle(key.fd), &pending.overlapped, &pending.byte);
        }

        self.pending_operations += 1;
        armed = true;
    }

    /// Frees a record whose operation has completed or was never started.
    fn destroy(self: *Self, pending: *Pending) void {
        self.allocator.free(pending.write_bytes);
        self.allocator.destroy(pending);
    }

    pub fn disarm(self: *Self, key: Key) void {
        // Keep read and accept requests alive so timeout does not cancel socket I/O.
        if (key.interest == .read) return;
        if (self.active.fetchRemove(key)) |entry| {
            _ = CancelIoEx(key.fd, &entry.value.overlapped);
        }
    }

    pub fn forgetSocket(self: *Self, handle: std.Io.net.Socket.Handle) void {
        _ = self.associated.remove(handle);
        const read: Key = .{ .fd = handle, .interest = .read };
        const write: Key = .{ .fd = handle, .interest = .write };
        _ = self.active.remove(read);
        _ = self.active.remove(write);
        if (self.accepted.fetchRemove(read)) |entry| winsock.close(entry.value);
        _ = self.completion_errors.remove(read);
        _ = self.completion_errors.remove(write);
        _ = self.connects.remove(write);
        _ = self.writes.remove(write);
        _ = self.completed_writes.remove(write);
    }

    pub fn wait(self: *Self, events: []Key, timeout_ns: ?u64) !usize {
        const deadline = if (timeout_ns) |ns| try Self.monotonic() +| ns else null;

        while (true) {
            const timeout_ms: u32 = if (deadline) |end| blk: {
                const remaining = end -| try Self.monotonic();
                break :blk @intCast(
                    @min((remaining + std.time.ns_per_ms - 1) / std.time.ns_per_ms, std.math.maxInt(u32) - 1),
                );
            } else std.math.maxInt(u32);

            var bytes: u32 = undefined;
            var completion_key: usize = undefined;
            var overlapped: ?*winsock.WSAOVERLAPPED = undefined;
            const ok = GetQueuedCompletionStatus(
                self.completion,
                &bytes,
                &completion_key,
                &overlapped,
                timeout_ms,
            );

            const completion_error: ?c_int = if (ok == .FALSE and overlapped != null)
                @intCast(@backingInt(windows.GetLastError()))
            else
                null;

            if (ok == .FALSE and overlapped == null) {
                if (windows.GetLastError() == .WAIT_TIMEOUT) return 0;
                return error.IocpWaitFailed;
            }

            if (overlapped == null) return 0;

            const pending: *Pending = @fieldParentPtr("overlapped", overlapped.?);
            self.pending_operations -= 1;
            const active = self.active.get(pending.key);
            if (active == null or active.? != pending) {
                if (pending.accepted) |accepted| winsock.close(accepted);
                self.destroy(pending);
                continue;
            }
            _ = self.active.remove(pending.key);

            if (pending.accepted) |accepted| {
                if (completion_error != null) winsock.close(accepted) else {
                    self.accepted.putAssumeCapacity(pending.key, accepted);
                }
            }

            if (completion_error) |code| {
                const err = winsock.errorFromCode(code);
                if (err == error.Unexpected) std.log.err("IOCP operation failed with code {d}", .{code});
                self.completion_errors.putAssumeCapacity(pending.key, err);
            }

            if (pending.key.interest == .write and bytes > 0) {
                self.completed_writes.putAssumeCapacity(pending.key, bytes);
            }
            events[0] = pending.key;
            self.destroy(pending);
            return 1;
        }
    }

    pub fn prepareConnect(self: *Self, key: Key, address: []const u8) !void {
        if (address.len > 128) return error.InvalidConnectAddress;

        var value: ConnectAddress = .{ .bytes = undefined, .length = address.len };
        @memcpy(value.bytes[0..address.len], address);

        try self.connects.ensureUnusedCapacity(self.allocator, 1);

        self.connects.putAssumeCapacity(key, value);
    }

    pub fn prepareWrite(self: *Self, key: Key, bytes: []const u8) !void {
        try self.writes.ensureUnusedCapacity(self.allocator, 1);

        self.writes.putAssumeCapacity(key, bytes);
    }

    pub fn takeWrite(self: *Self, key: Key) ?usize {
        const entry = self.completed_writes.fetchRemove(key) orelse return null;
        return entry.value;
    }

    pub fn takeAccepted(self: *Self, key: Key) ?winsock.SOCKET {
        const entry = self.accepted.fetchRemove(key) orelse return null;
        return entry.value;
    }

    pub fn completionError(self: *Self, key: Key) ?anyerror {
        const entry = self.completion_errors.fetchRemove(key) orelse return null;
        return entry.value;
    }

    fn cancelAndDrain(self: *Self) void {
        var it = self.active.valueIterator();
        while (it.next()) |pending| {
            _ = CancelIoEx(pending.*.key.fd, &pending.*.overlapped);
        }

        while (self.pending_operations != 0) {
            var bytes: u32 = undefined;
            var completion_key: usize = undefined;
            var overlapped: ?*winsock.WSAOVERLAPPED = undefined;
            if (GetQueuedCompletionStatus(
                self.completion,
                &bytes,
                &completion_key,
                &overlapped,
                std.math.maxInt(u32),
            ) == .FALSE and overlapped == null) {
                continue;
            }

            const entry = overlapped orelse continue;
            const pending: *Pending = @fieldParentPtr("overlapped", entry);

            if (pending.accepted) |accepted| winsock.close(accepted);

            self.destroy(pending);
            self.pending_operations -= 1;
        }
    }

    pub fn monotonic() !u64 {
        var counter: windows.LARGE_INTEGER = undefined;
        var frequency: windows.LARGE_INTEGER = undefined;
        if (!windows.ntdll.RtlQueryPerformanceCounter(&counter).toBool()) {
            return error.ClockUnavailable;
        }

        if (!windows.ntdll.RtlQueryPerformanceFrequency(&frequency).toBool()) {
            return error.ClockUnavailable;
        }

        return @intCast(@divTrunc(
            @as(u128, @intCast(counter)) * std.time.ns_per_s,
            @as(u128, @intCast(frequency)),
        ));
    }
} else struct {};

/// Platform-specific event queue, selected at compile time for supported OSes.
const Native = switch (builtin.os.tag) {
    .macos => std.posix.fd_t,
    .linux => linux.IoUring,
    .windows => void,
    else => @compileError("The native reactor supports macOS, Linux, and Windows"),
};
const PendingChanges = if (builtin.os.tag == .macos) struct {
    items: [64]std.c.Kevent = undefined,
    len: usize = 0,
} else void;

/// Allocator used for watch and generation maps for this reactor's lifetime.
allocator: std.mem.Allocator,
/// Native kqueue or io_uring handle owned by this reactor.
native: Native,
/// Active descriptor interests, including ready events not yet returned.
watches: std.AutoHashMapUnmanaged(Key, Watch) = .empty,
/// Maps live native tokens back to watches; stale tokens are ignored safely.
generations: std.AutoHashMapUnmanaged(u64, Key) = .empty,
/// Next unique token; exhaustion is reported rather than reusing a generation.
next_id: u64 = 1,
pending_changes: PendingChanges = if (builtin.os.tag == .macos) .{} else {},
overlapped: Overlapped = undefined,

/// Creates the native event queue, failing when required OS capabilities are absent.
pub fn init(allocator: std.mem.Allocator) !Reactor {
    const native = if (builtin.os.tag == .macos) blk: {
        while (true) {
            const fd = std.c.kqueue();
            if (fd >= 0) break :blk fd;

            const err = std.posix.errno(fd);
            if (err == .INTR) continue;

            return nativeError(err);
        }
    } else if (builtin.os.tag == .linux) blk: {
        var ring = try linux.IoUring.init(256, 0);
        errdefer ring.deinit();

        // EXT_ARG has syscall-scoped timeout storage, unlike an async SQE.
        // NODROP ensures CQ pressure never silently loses a one-shot watch.
        if (ring.features & linux.IORING_FEAT_EXT_ARG == 0) {
            return error.IoUringTimedWaitUnsupported;
        }

        if (ring.features & linux.IORING_FEAT_NODROP == 0) {
            return error.IoUringNoDropUnsupported;
        }

        break :blk ring;
    } else blk: {
        break :blk {};
    };
    return .{
        .allocator = allocator,
        .native = native,
        .overlapped = if (builtin.os.tag == .windows) try Overlapped.init(allocator) else undefined,
    };
}

/// Closes the native queue and frees internal maps; all registrations are discarded.
pub fn deinit(self: *Reactor) void {
    if (builtin.os.tag == .macos) {
        const rc = std.c.close(self.native);
        if (rc != 0) {
            std.log.err("reactor close: {t}", .{std.posix.errno(rc)});
        }
    } else if (builtin.os.tag == .linux) {
        // poll_add/remove carry only integer IDs, never userspace pointers.
        self.native.deinit();
    } else {
        self.overlapped.deinit();
    }

    self.watches.deinit(self.allocator);
    self.generations.deinit(self.allocator);
    self.* = undefined;
}

/// Registers `key` once; repeated registration is a no-op. The descriptor stays
/// caller-owned, and invalid descriptors or exhausted generations are errors.
pub fn arm(self: *Reactor, key: Key) !void {
    return self.armInner(key, false);
}

/// Re-registers a one-shot watch for the next wait.
/// On macOS the change is submitted together with the blocking `kevent` call.
pub fn rearm(self: *Reactor, key: Key) !void {
    return self.armInner(key, true);
}

fn armInner(self: *Reactor, key: Key, defer_change: bool) !void {
    if (self.watches.contains(key)) return;

    if (comptime builtin.os.tag != .windows) {
        if (key.fd < 0) return error.FileDescriptorInvalid;
    } else if (@intFromPtr(key.fd) == std.math.maxInt(usize)) {
        return error.FileDescriptorInvalid;
    }

    if (self.next_id == std.math.maxInt(u64)) return error.GenerationExhausted;

    const id = self.next_id;
    self.next_id += 1;

    try self.watches.ensureUnusedCapacity(self.allocator, 1);
    try self.generations.ensureUnusedCapacity(self.allocator, 1);

    if (builtin.os.tag == .macos) {
        const native_change = eventFor(key, id, std.c.EV.ADD | std.c.EV.ENABLE | std.c.EV.ONESHOT);
        if (defer_change) {
            if (self.pending_changes.len == self.pending_changes.items.len) {
                return error.TooManyPendingChanges;
            }
            self.pending_changes.items[self.pending_changes.len] = native_change;
            self.pending_changes.len += 1;
        } else try self.applyChange(native_change);
    } else if (builtin.os.tag == .linux) {
        const mask: u32 = (if (key.interest == .read) @as(u32, linux.POLL.IN) else @as(u32, linux.POLL.OUT)) |
            linux.POLL.ERR | linux.POLL.HUP;
        while (true) {
            _ = self.native.poll_add(id, key.fd, mask) catch |err| switch (err) {
                error.SubmissionQueueFull => {
                    try self.flush();
                    continue;
                },
            };
            break;
        }
    } else {
        try self.overlapped.arm(key);
    }

    self.watches.putAssumeCapacity(key, .{ .id = id });
    self.generations.putAssumeCapacity(id, key);
}

/// Cancels a registration if present. An already-ready event is simply removed.
pub fn disarm(self: *Reactor, key: Key) !void {
    const watch = self.watches.get(key) orelse return;
    if (builtin.os.tag == .macos) {
        if (!self.removePendingChange(key, watch.id)) {
            self.applyChange(eventFor(key, watch.id, std.c.EV.DELETE)) catch |err| switch (err) {
                // A closed fd or an already-emitted EV_ONESHOT is already deleted.
                error.FileNotFound, error.FileDescriptorInvalid => {},
                else => return err,
            };
        }
    } else if (builtin.os.tag == .linux and !watch.ready) {
        while (true) {
            _ = self.native.poll_remove(0, watch.id) catch |err| switch (err) {
                error.SubmissionQueueFull => {
                    try self.flush();
                    continue;
                },
            };

            break;
        }
    } else if (builtin.os.tag == .windows) {
        self.overlapped.disarm(key);
    }

    _ = self.watches.remove(key);
    _ = self.generations.remove(watch.id);
}

/// Waits for up to the supplied capacity of one-shot events.
/// A zero timeout polls, `null` waits indefinitely, and empty output returns
/// immediately. Events, including EOF/ERR, are consumed only when emitted;
/// native failures are returned and still-registered watches remain active.
pub fn wait(self: *Reactor, events: []Key, timeout_ns: ?u64) !usize {
    if (events.len == 0) return 0;

    const deadline: ?u64 = if (timeout_ns) |ns|
        (try if (builtin.os.tag == .windows) Overlapped.monotonic() else monotonic()) +| ns
    else
        null;

    if (builtin.os.tag == .macos) return self.waitKqueue(events, deadline);

    if (builtin.os.tag == .windows) {
        while (true) {
            const remaining = if (deadline) |end| end -| try Overlapped.monotonic() else null;
            const count = try self.overlapped.wait(events, remaining);
            if (count == 0 or self.watches.contains(events[0])) return count;
        }
    }

    var entered = false;
    while (true) {
        _ = try self.drain();
        const count = self.emit(events);
        if (count != 0) return count;

        const remaining: ?u64 = if (deadline) |end| end -| try monotonic() else null;
        if (remaining == 0 and entered) return 0;

        const submitted = self.native.flush_sq();
        const outcome = self.enterWait(submitted, remaining) catch |err| switch (err) {
            error.CompletionQueueOvercommitted, error.SystemResources => {
                if (try self.drain() == 0) return err;
                continue;
            },
            else => return err,
        };
        if (outcome == .timed_out) return 0;
        if (outcome == .interrupted) continue;

        entered = true;
    }
}

pub fn notify(self: *const Reactor) void {
    if (builtin.os.tag != .windows) unreachable;

    self.overlapped.notify();
}

pub fn prepareWrite(self: *Reactor, handle: std.Io.net.Socket.Handle, bytes: []const u8) !void {
    return self.overlapped.prepareWrite(.{ .fd = handle, .interest = .write }, bytes);
}

pub fn takeWrite(self: *Reactor, handle: std.Io.net.Socket.Handle) ?usize {
    return self.overlapped.takeWrite(.{ .fd = handle, .interest = .write });
}

pub fn completionError(self: *Reactor, key: Key) ?anyerror {
    return self.overlapped.completionError(key);
}

pub fn forgetSocket(self: *Reactor, handle: std.Io.net.Socket.Handle) void {
    if (builtin.os.tag == .windows) self.overlapped.forgetSocket(handle);
}

pub fn prepareConnect(self: *Reactor, handle: std.Io.net.Socket.Handle, address: []const u8) !void {
    return self.overlapped.prepareConnect(.{ .fd = handle, .interest = .write }, address);
}

pub fn takeAccepted(self: *Reactor, listener: std.Io.net.Socket.Handle) ?winsock.SOCKET {
    return self.overlapped.takeAccepted(.{ .fd = listener, .interest = .read });
}

/// Copies ready keys into caller storage and consumes exactly those registrations.
fn emit(self: *Reactor, events: []Key) usize {
    var count: usize = 0;

    var it = self.watches.iterator();
    while (it.next()) |entry| {
        if (!entry.value_ptr.ready) continue;

        events[count] = entry.key_ptr.*;
        count += 1;

        if (count == events.len) break;
    }

    // Removing after iteration avoids invalidating the iterator.
    for (events[0..count]) |key| {
        const watch = self.watches.fetchRemove(key).?.value;
        _ = self.generations.remove(watch.id);
    }

    return count;
}

/// Applies a single kqueue change, retrying interrupted syscalls.
fn eventFor(key: Key, id: u64, flags: u16) std.c.Kevent {
    return .{
        .ident = @intCast(key.fd),
        .filter = if (key.interest == .read) std.c.EVFILT.READ else std.c.EVFILT.WRITE,
        .flags = flags,
        .fflags = 0,
        .data = 0,
        .udata = @intCast(id),
    };
}

fn removePendingChange(self: *Reactor, key: Key, id: u64) bool {
    const expected = eventFor(key, id, 0);
    for (self.pending_changes.items[0..self.pending_changes.len], 0..) |change, index| {
        if (change.ident != expected.ident or change.filter != expected.filter or change.udata != expected.udata) continue;

        self.pending_changes.len -= 1;
        self.pending_changes.items[index] = self.pending_changes.items[self.pending_changes.len];
        return true;
    }
    return false;
}

fn applyChange(self: *Reactor, native_change: std.c.Kevent) !void {
    const changes = [1]std.c.Kevent{native_change};
    var unused: [0]std.c.Kevent = .{};
    while (true) {
        const rc = std.c.kevent(
            self.native,
            &changes,
            1,
            &unused,
            0,
            null,
        );
        if (rc >= 0) return;

        const err = std.posix.errno(rc);
        if (err == .INTR) continue;

        return nativeError(err);
    }
}

/// Waits on kqueue until an event or deadline, discarding stale tokens.
fn waitKqueue(self: *Reactor, events: []Key, deadline: ?u64) !usize {
    var native_events: [128]std.c.Kevent = undefined;

    while (true) {
        var ts: std.c.timespec = undefined;
        if (deadline) |end| {
            const ns = end -| try monotonic();
            ts = .{
                .sec = @intCast(ns / std.time.ns_per_s),
                .nsec = @intCast(ns % std.time.ns_per_s),
            };
        }

        const rc = std.c.kevent(
            self.native,
            self.pending_changes.items[0..].ptr,
            @intCast(self.pending_changes.len),
            &native_events,
            @intCast(
                @min(events.len, native_events.len),
            ),
            if (deadline != null) &ts else null,
        );

        if (rc < 0) {
            const err = std.posix.errno(rc);
            if (err == .INTR) continue;

            return nativeError(err);
        }
        self.pending_changes.len = 0;
        var count: usize = 0;
        for (native_events[0..@intCast(rc)]) |event| {
            const key = self.generations.get(event.udata) orelse continue;

            // EV_EOF and EV_ERROR are deliberately not filtered out.
            events[count] = key;
            count += 1;
            _ = self.watches.remove(key);
            _ = self.generations.remove(event.udata);
        }
        if (count != 0 or rc == 0) return count;

        if (deadline) |end| {
            if (try monotonic() >= end) return 0;
        }
    }
}

/// Submits queued io_uring operations and drains completions under CQ pressure.
fn flush(self: *Reactor) !void {
    _ = self.native.flush_sq();

    while (self.native.sq_ready() != 0) {
        _ = self.native.submit() catch |err| switch (err) {
            error.SignalInterrupt => continue,
            error.CompletionQueueOvercommitted, error.SystemResources => {
                // Preserve readiness under CQ pressure rather than discarding it.
                if (try self.drain() == 0) return err;
                continue;
            },
            else => return err,
        };
    }
}

/// Copies available io_uring completions and updates corresponding watches.
fn drain(self: *Reactor) !usize {
    var cqes: [128]linux.io_uring_cqe = undefined;
    var total: usize = 0;
    while (true) {
        const count = self.native.copy_cqes(&cqes, 0) catch |err| switch (err) {
            error.SignalInterrupt => continue,
            else => return err,
        };

        total += count;
        for (cqes[0..count]) |cqe| {
            try self.complete(cqe);
        }

        if (count < cqes.len) return total;
    }
}

/// Marks a live watch ready or classifies a cancellation/stale completion.
fn complete(self: *Reactor, cqe: linux.io_uring_cqe) !void {
    if (cqe.user_data == 0) {
        // A poll may win its race with cancellation (ENOENT/EALREADY).
        if (cqe.res == 0 or cqe.res == -@as(i32, @backingInt(linux.E.NOENT)) or
            cqe.res == -@as(i32, @backingInt(linux.E.ALREADY)))
        {
            return;
        }

        std.log.err("reactor poll_remove completion: {d}", .{cqe.res});

        return error.PollRemoveFailed;
    }
    const key = self.generations.get(cqe.user_data) orelse {
        // Only a canceled or previously completed generation may be stale.
        if (cqe.res >= 0 or cqe.res == -@as(i32, @backingInt(linux.E.CANCELED))) return;

        std.log.err("reactor stale poll completion {d}: {d}", .{ cqe.user_data, cqe.res });

        return error.PollFailed;
    };
    if (cqe.res < 0 and cqe.res != -@as(i32, @backingInt(linux.E.BADF))) {
        std.log.err("reactor poll completion {d}: {d}", .{ cqe.user_data, cqe.res });
        return error.PollFailed;
    }

    self.watches.getPtr(key).?.ready = true;
    _ = self.generations.remove(cqe.user_data);
}

/// Enters io_uring once to submit queued SQEs and wait for a completion.
fn enterWait(self: *Reactor, to_submit: u32, remaining: ?u64) !enum { completed, interrupted, timed_out } {
    var ts: linux.kernel_timespec = undefined;
    var arg: linux.io_uring_getevents_arg = .{ .sigmask = 0, .sigmask_sz = 0, .pad = 0, .ts = 0 };
    var flags: u32 = linux.IORING_ENTER_GETEVENTS;
    if (remaining) |ns| {
        ts = .{
            .sec = @intCast(ns / std.time.ns_per_s),
            .nsec = @intCast(ns % std.time.ns_per_s),
        };
        arg.ts = @intFromPtr(&ts);
        flags |= linux.IORING_ENTER_EXT_ARG;
    }

    const rc = linux.syscall6(
        .io_uring_enter,
        @as(u32, @bitCast(self.native.fd)),
        to_submit,
        if (remaining == 0) 0 else 1,
        flags,
        if (remaining != null) @intFromPtr(&arg) else 0,
        if (remaining != null) @sizeOf(linux.io_uring_getevents_arg) else 0,
    );
    switch (linux.errno(rc)) {
        .SUCCESS => return .completed,
        .INTR => return .interrupted,
        .TIME => return .timed_out,
        .AGAIN => return error.SystemResources,
        .BUSY => return error.CompletionQueueOvercommitted,
        else => |err| return nativeError(err),
    }
}

/// Returns monotonic nanoseconds using libc's vDSO path where available.
fn monotonic() !u64 {
    var ts: std.c.timespec = undefined;
    while (true) {
        const rc = std.c.clock_gettime(.MONOTONIC, &ts);
        if (rc == 0) break;
        const err = std.posix.errno(rc);
        if (err == .INTR) continue;
        return nativeError(err);
    }

    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(
        u64,
        @intCast(ts.nsec),
    );
}

/// Converts common native errors into stable reactor errors.
fn nativeError(err: std.posix.E) anyerror {
    return switch (err) {
        .BADF => error.FileDescriptorInvalid,
        .NOENT => error.FileNotFound,
        .NOMEM, .NOBUFS, .AGAIN => error.SystemResources,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .PERM, .ACCES => error.PermissionDenied,
        .INVAL => error.InvalidArgument,
        .NOSYS => error.SystemOutdated,
        else => blk: {
            std.log.err("reactor native syscall: {t}", .{err});
            break :blk error.Unexpected;
        },
    };
}
