//! POSIX socket operations driven by kqueue/io_uring readiness.

const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const Scheduler = @import("scheduler.zig");

pub fn connect(
    self: anytype,
    address: *const Io.net.IpAddress,
    options: Io.net.IpAddress.ConnectOptions,
) Io.net.IpAddress.ConnectError!Io.net.Socket {
    var storage: Io.Threaded.PosixAddress = undefined;
    const length = Io.Threaded.addressToPosix(address, &storage);

    const mode_protocol = try Io.Threaded.posixSocketModeProtocol(
        storage.any.family,
        options.mode,
        options.protocol,
    );

    const created = posix.system.socket(
        storage.any.family,
        @intCast(mode_protocol[0]),
        @intCast(mode_protocol[1]),
    );

    switch (posix.errno(created)) {
        .SUCCESS => {},
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NFILE => return error.SystemFdQuotaExceeded,
        .NOMEM, .NOBUFS => return error.SystemResources,
        .AFNOSUPPORT => return error.AddressFamilyUnsupported,
        .PROTONOSUPPORT => return error.ProtocolUnsupportedBySystem,
        .ACCES => return error.AccessDenied,
        else => |err| return posix.unexpectedErrno(err),
    }

    const fd: posix.fd_t = @intCast(created);
    errdefer Io.Threaded.closeFd(fd);

    nonblocking(fd) catch return error.Unexpected;

    _ = fcntl(fd, posix.F.SETFD, posix.FD_CLOEXEC) catch return error.Unexpected;

    if (options.mode == .stream) {
        sendImmediately(fd);
    }

    const deadline = options.timeout.toTimestamp(self.io());

    var err = posix.errno(posix.system.connect(fd, &storage.any, length));
    while (true) {
        switch (err) {
            .SUCCESS, .ISCONN => return .{ .handle = fd, .address = address.* },
            .INTR, .INPROGRESS, .ALREADY, .AGAIN => {},
            .CONNREFUSED => return error.ConnectionRefused,
            .CONNRESET => return error.ConnectionResetByPeer,
            .TIMEDOUT => return error.Timeout,
            .HOSTUNREACH => return error.HostUnreachable,
            .NETUNREACH => return error.NetworkUnreachable,
            .NETDOWN => return error.NetworkDown,
            .ADDRNOTAVAIL, .ADDRINUSE => return error.AddressUnavailable,
            .ACCES, .PERM => return error.AccessDenied,
            .AFNOSUPPORT => return error.AddressFamilyUnsupported,
            else => return posix.unexpectedErrno(err),
        }

        try parkSocket(
            self,
            .{ .fd = fd, .interest = .write },
            if (deadline) |timestamp| .{ .deadline = timestamp } else .none,
        );

        if (deadline) |timestamp| {
            if (timestamp.durationFromNow(self.io()).raw.nanoseconds <= 0) return error.Timeout;
        }

        var socket_error: i32 = 0;
        var error_length: posix.socklen_t = @sizeOf(i32);
        const result = posix.system.getsockopt(
            fd,
            posix.SOL.SOCKET,
            posix.SO.ERROR,
            @ptrCast(&socket_error),
            &error_length,
        );

        if (posix.errno(result) != .SUCCESS) {
            return posix.unexpectedErrno(posix.errno(result));
        }

        err = @fromBackingInt(@intCast(socket_error));
    }
}

/// Opens a nonblocking listener. `reuse_address` only permits rebinding while old
/// connections linger in TIME_WAIT. Unlike the standard library it never sets
/// `SO_REUSEPORT`, which would let a second process share the port unnoticed.
pub fn listen(
    _: anytype,
    address: *const Io.net.IpAddress,
    options: Io.net.IpAddress.ListenOptions,
) Io.net.IpAddress.ListenError!Io.net.Socket {
    var storage: Io.Threaded.PosixAddress = undefined;
    var length = Io.Threaded.addressToPosix(address, &storage);

    const mode, const protocol = try Io.Threaded.posixSocketModeProtocol(
        storage.any.family,
        options.mode,
        options.protocol,
    );

    const created = posix.system.socket(storage.any.family, @intCast(mode), @intCast(protocol));
    if (posix.errno(created) != .SUCCESS) {
        return listenError(posix.errno(created));
    }

    const fd: posix.fd_t = @intCast(created);
    errdefer Io.Threaded.closeFd(fd);

    nonblocking(fd) catch return error.Unexpected;

    _ = fcntl(fd, posix.F.SETFD, posix.FD_CLOEXEC) catch return error.Unexpected;

    if (options.reuse_address) {
        const enabled: c_int = 1;
        const result = posix.system.setsockopt(
            fd,
            posix.SOL.SOCKET,
            posix.SO.REUSEADDR,
            @ptrCast(&enabled),
            @sizeOf(c_int),
        );

        if (posix.errno(result) != .SUCCESS) return listenError(posix.errno(result));
    }

    const bound = posix.errno(posix.system.bind(fd, &storage.any, length));
    if (bound != .SUCCESS) return listenError(bound);

    const listening = posix.errno(posix.system.listen(fd, options.kernel_backlog));
    if (listening != .SUCCESS) return listenError(listening);

    const named = posix.errno(posix.system.getsockname(fd, &storage.any, &length));
    if (named != .SUCCESS) return listenError(named);

    return .{
        .handle = fd,
        .address = Io.Threaded.addressFromPosix(&storage),
    };
}

fn listenError(err: posix.E) Io.net.IpAddress.ListenError {
    return switch (err) {
        .ACCES, .PERM => error.AccessDenied,
        .ADDRINUSE => error.AddressInUse,
        .ADDRNOTAVAIL => error.AddressUnavailable,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .PROTONOSUPPORT => error.ProtocolUnsupportedBySystem,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOMEM, .NOBUFS => error.SystemResources,
        else => posix.unexpectedErrno(err),
    };
}

pub fn accept(
    self: anytype,
    fd: Io.net.Socket.Handle,
    _: Io.net.Server.AcceptOptions,
) Io.net.Server.AcceptError!Io.net.Socket {
    var address: Io.Threaded.PosixAddress = undefined;
    var length: posix.socklen_t = @sizeOf(Io.Threaded.PosixAddress);
    while (true) {
        Scheduler.yieldReady(self);
        try Scheduler.checkCancel(self);

        const result = posix.system.accept(fd, &address.any, &length);
        switch (posix.errno(result)) {
            .SUCCESS => {
                const incoming: posix.fd_t = @intCast(result);
                errdefer Io.Threaded.closeFd(incoming);

                nonblocking(incoming) catch return error.Unexpected;
                _ = fcntl(incoming, posix.F.SETFD, posix.FD_CLOEXEC) catch return error.Unexpected;
                sendImmediately(incoming);

                return .{ .handle = incoming, .address = Io.Threaded.addressFromPosix(&address) };
            },
            .INTR => continue,
            .AGAIN => try parkSocket(self, .{ .fd = fd, .interest = .read }, .none),
            .CONNABORTED => return error.ConnectionAborted,
            .INVAL => return error.SocketNotListening,
            .MFILE => return error.ProcessFdQuotaExceeded,
            .NFILE => return error.SystemFdQuotaExceeded,
            .NOBUFS, .NOMEM => return error.SystemResources,
            .PROTO => return error.ProtocolFailure,
            .PERM => return error.BlockedByFirewall,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

pub fn readSocket(
    self: anytype,
    operation: Io.Operation.NetRead,
    deadline: Io.Timeout,
) (Io.Cancelable || Io.Timeout.Error || Io.Operation.NetRead.Error)!Io.net.Stream.ReadResult {
    var buffers: [8]posix.iovec = undefined;
    var count: usize = 0;
    for (operation.data) |bytes| {
        if (count == buffers.len) break;
        if (bytes.len == 0) continue;

        buffers[count] = .{ .base = bytes.ptr, .len = bytes.len };
        count += 1;
    }

    if (count == 0) return .{ .data_len = 0 };

    var message: posix.msghdr = .{
        .name = null,
        .namelen = 0,
        .iov = &buffers,
        .iovlen = @intCast(count),
        .control = operation.control.ptr,
        .controllen = @intCast(operation.control.len),
        .flags = 0,
    };

    const fiber = self.scheduler.current;
    if (fiber.drained == operation.socket_handle) {
        fiber.drained = null;
        try parkSocket(self, .{ .fd = operation.socket_handle, .interest = .read }, deadline);
    }

    var wanted: usize = 0;
    for (buffers[0..count]) |buffer| {
        wanted += buffer.len;
    }

    while (true) {
        try Scheduler.checkCancel(self);

        const result = if (count == 1 and operation.control.len == 0)
            posix.system.recvfrom(
                operation.socket_handle,
                buffers[0].base,
                buffers[0].len,
                0,
                null,
                null,
            )
        else
            posix.system.recvmsg(operation.socket_handle, &message, 0);

        if (result > 0 and @as(usize, @intCast(result)) < wanted) {
            fiber.drained = operation.socket_handle;
        }

        switch (posix.errno(result)) {
            .SUCCESS => return .{
                .data_len = @intCast(result),
                .control_len = @intCast(message.controllen),
                .control_truncated = message.flags & posix.MSG.CTRUNC != 0,
            },
            .INTR => continue,
            .AGAIN => {
                if (Scheduler.expired(self, deadline)) return error.Timeout;

                try parkSocket(
                    self,
                    .{ .fd = operation.socket_handle, .interest = .read },
                    deadline,
                );
            },
            .NOBUFS, .NOMEM => return error.SystemResources,
            .NOTCONN, .PIPE => return error.SocketUnconnected,
            .CONNRESET => return error.ConnectionResetByPeer,
            .TIMEDOUT => return error.ConnectionTimedOut,
            .NETDOWN => return error.NetworkDown,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

pub fn writeSocket(
    self: anytype,
    operation: Io.Operation.NetWrite,
    deadline: Io.Timeout,
) (Io.Cancelable || Io.Timeout.Error || Io.Operation.NetWrite.Error)!usize {
    // A pipeline of large values takes two buffers for each of them.
    var buffers: [64]posix.iovec_const = undefined;
    var count: usize = 0;
    if (operation.header.len > 0) {
        buffers[count] = .{
            .base = operation.header.ptr,
            .len = operation.header.len,
        };

        count += 1;
    }

    for (operation.data, 0..) |bytes, index| {
        const repeats = if (index + 1 == operation.data.len) operation.splat else 1;
        for (0..@min(repeats, buffers.len - count)) |_| {
            if (bytes.len == 0) continue;

            buffers[count] = .{ .base = bytes.ptr, .len = bytes.len };
            count += 1;
        }

        if (count == buffers.len) break;
    }

    if (count == 0) return 0;

    const message: posix.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &buffers,
        .iovlen = @intCast(count),
        .control = if (operation.control.len == 0) null else @constCast(operation.control.ptr),
        .controllen = @intCast(operation.control.len),
        .flags = 0,
    };

    while (true) {
        try Scheduler.checkCancel(self);

        const result = if (count == 1 and operation.control.len == 0)
            posix.system.sendto(
                operation.socket_handle,
                buffers[0].base,
                buffers[0].len,
                posix.MSG.NOSIGNAL,
                null,
                0,
            )
        else
            posix.system.sendmsg(operation.socket_handle, &message, posix.MSG.NOSIGNAL);

        switch (posix.errno(result)) {
            .SUCCESS => return @intCast(result),
            .INTR => continue,
            .AGAIN => {
                if (Scheduler.expired(self, deadline)) return error.Timeout;

                try parkSocket(
                    self,
                    .{ .fd = operation.socket_handle, .interest = .write },
                    deadline,
                );
            },
            .NOBUFS, .NOMEM => return error.SystemResources,
            .NOTCONN, .PIPE => return error.SocketUnconnected,
            .CONNRESET => return error.ConnectionResetByPeer,
            .TIMEDOUT => return error.ConnectionTimedOut,
            .NETDOWN => return error.NetworkDown,
            .HOSTUNREACH => return error.HostUnreachable,
            .NETUNREACH => return error.NetworkUnreachable,
            .AFNOSUPPORT => return error.AddressFamilyUnsupported,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

fn parkSocket(
    self: anytype,
    key: @import("../reactor.zig").Key,
    timeout: Io.Timeout,
) (Io.Cancelable || error{ SystemResources, Unexpected })!void {
    Scheduler.parkSocket(self, key, timeout) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.OutOfMemory, error.SystemResources => return error.SystemResources,
        else => {
            std.log.err("socket readiness registration failed: {s}", .{@errorName(err)});
            return error.Unexpected;
        },
    };
}

/// Turns off Nagle's algorithm. Otherwise a short write waits until the peer has
/// acknowledged the previous one, which the peer may delay by 40 ms or more.
/// Failure only costs latency, and is normal for sockets that do not use TCP.
fn sendImmediately(fd: posix.fd_t) void {
    const enabled: c_int = 1;
    _ = posix.system.setsockopt(
        fd,
        posix.IPPROTO.TCP,
        posix.TCP.NODELAY,
        @ptrCast(&enabled),
        @sizeOf(c_int),
    );
}

fn nonblocking(fd: posix.fd_t) !void {
    const flags = try fcntl(fd, posix.F.GETFL, 0);
    const mask: u32 = @bitCast(@as(posix.O, .{ .NONBLOCK = true }));
    _ = try fcntl(fd, posix.F.SETFL, flags | mask);
}

fn fcntl(fd: posix.fd_t, command: i32, argument: usize) !usize {
    while (true) {
        const result = posix.system.fcntl(fd, command, argument);
        switch (posix.errno(result)) {
            .SUCCESS => return @intCast(result),
            .INTR => continue,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}
