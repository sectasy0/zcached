//! Windows socket operations driven by IOCP overlapped completion.

const std = @import("std");
const Io = std.Io;
const winsock = @import("../winsock.zig");
const Reactor = @import("../reactor.zig");
const Scheduler = @import("scheduler.zig");

pub fn connect(
    self: anytype,
    address: *const Io.net.IpAddress,
    options: Io.net.IpAddress.ConnectOptions,
) Io.net.IpAddress.ConnectError!Io.net.Socket {
    var storage: Io.Threaded.PosixAddress = undefined;
    const length = Io.Threaded.addressToPosix(address, &storage);

    const mode, const protocol = try Io.Threaded.posixSocketModeProtocol(
        storage.any.family,
        options.mode,
        options.protocol,
    );

    const socket = winsock.makeSocket(
        storage.any.family,
        @intCast(mode),
        @intCast(protocol),
    ) catch |err| return connectError(err);
    errdefer self.closeWindowsSocket(winsock.toHandle(socket));

    winsock.setNonblocking(socket) catch |err| return connectError(err);

    if (options.mode == .stream) {
        winsock.sendImmediately(socket);
    }

    const deadline = options.timeout.toTimestamp(self.io());
    var local_storage: Io.Threaded.PosixAddress = undefined;

    const local_address: Io.net.IpAddress = switch (address.*) {
        .ip4 => .{ .ip4 = .unspecified(0) },
        .ip6 => .{ .ip6 = .unspecified(0) },
    };

    const local_length = Io.Threaded.addressToPosix(&local_address, &local_storage);
    winsock.bindSocket(
        socket,
        &local_storage.any,
        local_length,
    ) catch |err| return connectError(err);

    const encoded: []const u8 = @as([*]const u8, @ptrCast(&storage.any))[0..length];
    self.reactor.prepareConnect(
        winsock.toHandle(socket),
        encoded,
    ) catch |err| return connectError(err);

    while (true) {
        const handle = winsock.toHandle(socket);
        const key: Reactor.Key = .{ .fd = handle, .interest = .write };
        Scheduler.parkSocket(
            self,
            key,
            if (deadline) |timestamp| .{ .deadline = timestamp } else .none,
        ) catch |err| {
            if (err == error.Canceled) return error.Canceled;

            const mapped = connectError(err);
            logRegistrationError(err, mapped);

            return mapped;
        };

        if (self.reactor.completionError(key)) |err| return connectError(err);

        if (deadline) |timestamp| {
            if (timestamp.durationFromNow(self.io()).raw.nanoseconds <= 0) return error.Timeout;
        }

        const socket_error = winsock.socketError(socket) catch |err| return connectError(err);
        if (socket_error == 0 or socket_error == winsock.WSAEISCONN) {
            return .{ .handle = handle, .address = address.* };
        }

        switch (socket_error) {
            winsock.WSAEINPROGRESS, winsock.WSAEWOULDBLOCK, winsock.WSAEALREADY => continue,
            else => return connectCode(socket_error),
        }
    }
}

pub fn listen(
    self: anytype,
    address: *const Io.net.IpAddress,
    options: Io.net.IpAddress.ListenOptions,
) Io.net.IpAddress.ListenError!Io.net.Socket {
    if (options.mode != .stream) return error.SocketModeUnsupported;

    var storage: Io.Threaded.PosixAddress = undefined;
    var length = Io.Threaded.addressToPosix(address, &storage);

    const mode, const protocol = try Io.Threaded.posixSocketModeProtocol(
        storage.any.family,
        options.mode,
        options.protocol,
    );

    const socket = winsock.makeSocket(
        storage.any.family,
        @intCast(mode),
        @intCast(protocol),
    ) catch |err| return listenError(err);
    errdefer winsock.close(socket);

    // `reuse_address` needs no option: Windows already allows rebinding a port in
    // TIME_WAIT, and its SO_REUSEADDR would let another process take the port over.
    winsock.bindSocket(socket, &storage.any, length) catch |err| return listenError(err);
    winsock.listenSocket(socket, options.kernel_backlog) catch |err| return listenError(err);

    var native_length: c_int = @intCast(length);
    winsock.localAddress(socket, &storage.any, &native_length) catch |err| return listenError(err);
    length = @intCast(native_length);
    winsock.setNonblocking(socket) catch |err| return listenError(err);

    _ = self;

    return .{
        .handle = winsock.toHandle(socket),
        .address = Io.Threaded.addressFromPosix(&storage),
    };
}

pub fn accept(
    self: anytype,
    listener: Io.net.Socket.Handle,
    options: Io.net.Server.AcceptOptions,
) Io.net.Server.AcceptError!Io.net.Socket {
    if (options.mode != .stream) return error.Unexpected;

    var storage: Io.Threaded.PosixAddress = undefined;
    var length: c_int = @sizeOf(Io.Threaded.PosixAddress);
    while (true) {
        Scheduler.yieldReady(self);
        try Scheduler.checkCancel(self);

        if (self.reactor.takeAccepted(listener)) |accepted| {
            winsock.updateAcceptContext(winsock.fromHandle(listener), accepted) catch |err| {
                winsock.close(accepted);
                return acceptError(err);
            };

            var address: Io.Threaded.PosixAddress = undefined;
            var address_length: c_int = @sizeOf(Io.Threaded.PosixAddress);
            winsock.peerAddress(accepted, &address.any, &address_length) catch |err| {
                winsock.close(accepted);
                return acceptError(err);
            };

            winsock.setNonblocking(accepted) catch |err| {
                winsock.close(accepted);
                return acceptError(err);
            };

            winsock.sendImmediately(accepted);

            return .{
                .handle = winsock.toHandle(accepted),
                .address = Io.Threaded.addressFromPosix(&address),
            };
        }

        const key: Reactor.Key = .{ .fd = listener, .interest = .read };
        if (self.reactor.completionError(key)) |err| return acceptError(err);

        const socket = winsock.acceptSocket(
            winsock.fromHandle(listener),
            &storage.any,
            &length,
        ) catch |err| switch (err) {
            error.Interrupted => continue,
            error.WouldBlock => {
                Scheduler.parkSocket(self, key, .none) catch |park_err| {
                    if (park_err == error.Canceled) return error.Canceled;

                    const mapped = acceptError(park_err);
                    logRegistrationError(park_err, mapped);

                    return mapped;
                };

                continue;
            },
            error.ConnectionResetByPeer => continue,
            else => |e| return acceptError(e),
        };
        errdefer winsock.close(socket);

        winsock.setNonblocking(socket) catch |err| return acceptError(err);
        winsock.sendImmediately(socket);

        return .{
            .handle = winsock.toHandle(socket),
            .address = Io.Threaded.addressFromPosix(&storage),
        };
    }
}

pub fn readSocket(
    self: anytype,
    operation: Io.Operation.NetRead,
    deadline: Io.Timeout,
) (Io.Cancelable || Io.Timeout.Error || Io.Operation.NetRead.Error)!Io.net.Stream.ReadResult {
    if (operation.control.len != 0) return error.Unexpected;

    for (operation.data) |buffer| {
        if (buffer.len == 0) continue;

        while (true) {
            try Scheduler.checkCancel(self);

            const count = winsock.receive(
                winsock.fromHandle(operation.socket_handle),
                buffer,
            ) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WouldBlock => {
                    if (Scheduler.expired(self, deadline)) return error.Timeout;

                    const key: Reactor.Key = .{ .fd = operation.socket_handle, .interest = .read };
                    Scheduler.parkSocket(self, key, deadline) catch |park_err| {
                        if (park_err == error.Canceled) return error.Canceled;

                        const mapped = netError(park_err);
                        logRegistrationError(park_err, mapped);

                        return mapped;
                    };

                    if (self.reactor.completionError(key)) |completion_err| {
                        return netError(completion_err);
                    }

                    continue;
                },
                else => |e| return netError(e),
            };

            return .{ .data_len = count };
        }
    }

    return .{ .data_len = 0 };
}

pub fn writeSocket(
    self: anytype,
    operation: Io.Operation.NetWrite,
    deadline: Io.Timeout,
) (Io.Cancelable || Io.Timeout.Error || Io.Operation.NetWrite.Error)!usize {
    if (operation.control.len != 0) return error.Unexpected;

    if (operation.header.len != 0) {
        return writeBuffer(self, operation.socket_handle, operation.header, deadline);
    }

    for (operation.data) |buffer| {
        if (buffer.len == 0) continue;

        return writeBuffer(self, operation.socket_handle, buffer, deadline);
    }

    return 0;
}

fn writeBuffer(
    self: anytype,
    handle: Io.net.Socket.Handle,
    buffer: []const u8,
    deadline: Io.Timeout,
) !usize {
    while (true) {
        try Scheduler.checkCancel(self);

        const count = winsock.sendBytes(
            winsock.fromHandle(handle),
            buffer,
        ) catch |err| switch (err) {
            error.Interrupted => continue,
            error.WouldBlock => {
                if (Scheduler.expired(self, deadline)) return error.Timeout;

                const key: Reactor.Key = .{ .fd = handle, .interest = .write };
                self.reactor.prepareWrite(handle, buffer) catch return error.SystemResources;

                Scheduler.parkSocket(self, key, deadline) catch |park_err| {
                    if (park_err == error.Canceled) return error.Canceled;

                    const mapped = writeError(park_err);
                    logRegistrationError(park_err, mapped);

                    return mapped;
                };

                if (self.reactor.completionError(key)) |completion_err| {
                    return writeError(completion_err);
                }

                if (self.reactor.takeWrite(handle)) |count| return count;

                return if (Scheduler.expired(self, deadline)) error.Timeout else error.Unexpected;
            },
            else => |e| return writeError(e),
        };

        return count;
    }
}

pub fn close(sockets: []const Io.net.Socket) void {
    for (sockets) |socket| {
        winsock.close(winsock.fromHandle(socket.handle));
    }
}

fn logRegistrationError(err: anyerror, mapped: anyerror) void {
    if (mapped == error.Unexpected) {
        std.log.err(
            "socket readiness registration failed: {s}",
            .{@errorName(err)},
        );
    }
}

fn listenError(err: anyerror) Io.net.IpAddress.ListenError {
    return switch (err) {
        error.AccessDenied => error.AccessDenied,
        error.AddressFamilyUnsupported => error.AddressFamilyUnsupported,
        error.ProtocolUnsupportedBySystem => error.ProtocolUnsupportedBySystem,
        error.ProtocolUnsupportedByAddressFamily => error.ProtocolUnsupportedByAddressFamily,
        error.AddressInUse => error.AddressInUse,
        error.AddressUnavailable => error.AddressUnavailable,
        error.SocketModeUnsupported => error.SocketModeUnsupported,
        error.SystemResources => error.SystemResources,
        else => error.Unexpected,
    };
}

fn connectError(err: anyerror) Io.net.IpAddress.ConnectError {
    if (err == error.ConnectionResetByPeer) return error.ConnectionResetByPeer;

    return connectCode(switch (err) {
        error.WouldBlock => winsock.WSAEWOULDBLOCK,
        error.ConnectionRefused => 10061,
        error.HostUnreachable => 10064,
        error.NetworkUnreachable => 10051,
        error.NetworkDown => 10050,
        error.Timeout => 10060,
        error.AddressUnavailable => 10049,
        error.AccessDenied => 10013,
        error.SystemResources, error.OutOfMemory => 10055,
        else => 0,
    });
}

fn connectCode(code: c_int) Io.net.IpAddress.ConnectError {
    return switch (code) {
        10061 => error.ConnectionRefused,
        10060 => error.Timeout,
        10064, 10065 => error.HostUnreachable,
        10050 => error.NetworkDown,
        10051 => error.NetworkUnreachable,
        10049, 10048 => error.AddressUnavailable,
        10013 => error.AccessDenied,
        10055, 10067, 10024 => error.SystemResources,
        else => error.Unexpected,
    };
}

fn acceptError(err: anyerror) Io.net.Server.AcceptError {
    return switch (err) {
        error.AccessDenied => error.BlockedByFirewall,
        error.SystemResources, error.OutOfMemory => error.SystemResources,
        error.ConnectionResetByPeer => error.ConnectionAborted,
        error.FileDescriptorInvalid => error.SocketNotListening,
        else => error.Unexpected,
    };
}

fn netError(err: anyerror) Io.Operation.NetRead.Error {
    return switch (err) {
        error.ConnectionResetByPeer => error.ConnectionResetByPeer,
        error.SocketUnconnected => error.SocketUnconnected,
        error.Timeout => error.ConnectionTimedOut,
        error.NetworkDown => error.NetworkDown,
        error.SystemResources, error.OutOfMemory => error.SystemResources,
        else => error.Unexpected,
    };
}

fn writeError(err: anyerror) Io.Operation.NetWrite.Error {
    return switch (err) {
        error.ConnectionRefused => error.ConnectionRefused,
        error.ConnectionResetByPeer => error.ConnectionResetByPeer,
        error.SocketUnconnected => error.SocketUnconnected,
        error.Timeout => error.ConnectionTimedOut,
        error.NetworkDown => error.NetworkDown,
        error.NetworkUnreachable => error.NetworkUnreachable,
        error.HostUnreachable => error.HostUnreachable,
        error.SystemResources, error.OutOfMemory => error.SystemResources,
        else => error.Unexpected,
    };
}
