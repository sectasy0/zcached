//! Small Zig-owned WinSock wrapper used by the Windows readiness reactor and
//! the evented TCP operations.

const std = @import("std");

pub const SOCKET = usize;
const IPPROTO_TCP = 6;
const TCP_NODELAY = 1;
pub const INVALID_SOCKET = std.math.maxInt(SOCKET);
pub const POLLIN = 0x0100;
pub const POLLOUT = 0x0010;
pub const POLLERR = 0x0001;
pub const POLLHUP = 0x0002;
pub const POLLNVAL = 0x0004;

pub const WSAOVERLAPPED = extern struct {
    Internal: usize = 0,
    InternalHigh: usize = 0,
    Offset: u64 = 0,
    hEvent: ?*anyopaque = null,
};

pub const WSABUF = extern struct { len: u32, buf: [*]u8 };
pub const WSABUF_CONST = extern struct { len: u32, buf: [*]const u8 };

const wsadata = extern struct { opaque_bytes: [408]u8 };

extern "ws2_32" fn WSAStartup(version: u16, data: *wsadata) callconv(.winapi) c_int;
extern "ws2_32" fn WSACleanup() callconv(.winapi) c_int;
extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
extern "ws2_32" fn socket(family: c_int, kind: c_int, protocol: c_int) callconv(.winapi) SOCKET;
extern "ws2_32" fn closesocket(value: SOCKET) callconv(.winapi) c_int;

extern "ws2_32" fn ioctlsocket(
    value: SOCKET,
    command: c_ulong,
    argument: *c_ulong,
) callconv(.winapi) c_int;

extern "ws2_32" fn bind(
    value: SOCKET,
    address: *const anyopaque,
    length: c_int,
) callconv(.winapi) c_int;

extern "ws2_32" fn listen(value: SOCKET, backlog: c_int) callconv(.winapi) c_int;

extern "ws2_32" fn accept(
    value: SOCKET,
    address: ?*anyopaque,
    length: ?*c_int,
) callconv(.winapi) SOCKET;

extern "ws2_32" fn connect(
    value: SOCKET,
    address: *const anyopaque,
    length: c_int,
) callconv(.winapi) c_int;

extern "ws2_32" fn getsockname(
    value: SOCKET,
    address: *anyopaque,
    length: *c_int,
) callconv(.winapi) c_int;

extern "ws2_32" fn getsockopt(
    value: SOCKET,
    level: c_int,
    option: c_int,
    result: *anyopaque,
    length: *c_int,
) callconv(.winapi) c_int;

extern "ws2_32" fn setsockopt(
    value: SOCKET,
    level: c_int,
    option: c_int,
    result: *const anyopaque,
    length: c_int,
) callconv(.winapi) c_int;

extern "ws2_32" fn recv(
    value: SOCKET,
    buffer: [*]u8,
    length: c_int,
    flags: c_int,
) callconv(.winapi) c_int;

extern "ws2_32" fn send(
    value: SOCKET,
    buffer: [*]const u8,
    length: c_int,
    flags: c_int,
) callconv(.winapi) c_int;

extern "ws2_32" fn WSARecv(
    value: SOCKET,
    buffers: [*]WSABUF,
    count: u32,
    bytes: *u32,
    flags: *u32,
    overlapped: *WSAOVERLAPPED,
    routine: ?*anyopaque,
) callconv(.winapi) c_int;

extern "ws2_32" fn WSASend(
    value: SOCKET,
    buffers: [*]WSABUF_CONST,
    count: u32,
    bytes: *u32,
    flags: u32,
    overlapped: *WSAOVERLAPPED,
    routine: ?*anyopaque,
) callconv(.winapi) c_int;

extern "mswsock" fn AcceptEx(
    listener: SOCKET,
    accepted: SOCKET,
    output: [*]u8,
    receive_length: u32,
    local_length: u32,
    remote_length: u32,
    received: *u32,
    overlapped: *WSAOVERLAPPED,
) callconv(.winapi) std.os.windows.BOOL;

extern "ws2_32" fn getpeername(
    value: SOCKET,
    address: *anyopaque,
    length: *c_int,
) callconv(.winapi) c_int;

extern "ws2_32" fn WSAIoctl(
    value: SOCKET,
    code: u32,
    input: ?*const anyopaque,
    input_length: u32,
    output: *anyopaque,
    output_length: u32,
    returned: *u32,
    overlapped: ?*WSAOVERLAPPED,
    completion: ?*anyopaque,
) callconv(.winapi) c_int;

pub const WSAEWOULDBLOCK = 10035;
pub const WSAEINPROGRESS = 10036;
pub const WSAEINTR = 10004;
pub const WSAEINVAL = 10022;
pub const WSAEISCONN = 10056;
pub const WSAEALREADY = 10037;
pub const SOL_SOCKET: c_int = 0xffff;
pub const SO_ERROR: c_int = 0x1007;
const FIONBIO: c_ulong = 0x8004667e;
const SIO_GET_EXTENSION_FUNCTION_POINTER: u32 = 0xc8000006;

pub fn startup() !void {
    var data: wsadata = undefined;
    if (WSAStartup(0x0202, &data) != 0) {
        return windowsError();
    }
}

pub fn cleanup() void {
    _ = WSACleanup();
}

pub fn errorCode() c_int {
    return WSAGetLastError();
}

pub fn makeSocket(family: c_int, kind: c_int, protocol: c_int) !SOCKET {
    var value = socket(family, kind, protocol);
    if (value == INVALID_SOCKET) {
        const code = errorCode();
        if (code == 10093) {
            try startup();

            value = socket(family, kind, protocol);
            if (value == INVALID_SOCKET) return windowsError();
        } else {
            std.log.err("WinSock socket creation failed with code {d}", .{code});
            return errorFromCode(code);
        }
    }

    return value;
}

pub fn close(value: SOCKET) void {
    _ = closesocket(value);
}

pub fn setNonblocking(value: SOCKET) !void {
    var enabled: c_ulong = 1;
    if (ioctlsocket(value, FIONBIO, &enabled) != 0) {
        return windowsError();
    }
}

/// Turns off Nagle's algorithm, see `sendImmediately` in `evented/posix.zig`.
pub fn sendImmediately(value: SOCKET) void {
    const enabled: c_int = 1;
    _ = setsockopt(value, IPPROTO_TCP, TCP_NODELAY, @ptrCast(&enabled), @sizeOf(c_int));
}

pub fn bindSocket(value: SOCKET, address: *const anyopaque, length: usize) !void {
    if (bind(value, address, @intCast(length)) != 0) {
        return windowsError();
    }
}

pub fn listenSocket(value: SOCKET, backlog: usize) !void {
    if (listen(value, @intCast(backlog)) != 0) {
        return windowsError();
    }
}

pub fn acceptSocket(value: SOCKET, address: ?*anyopaque, length: ?*c_int) !SOCKET {
    const result = accept(value, address, length);
    if (result == INVALID_SOCKET) return windowsError();

    return result;
}

pub fn connectSocket(value: SOCKET, address: *const anyopaque, length: usize) !void {
    while (true) {
        if (connect(value, address, @intCast(length)) != 0) {
            const code = errorCode();
            if (code == WSAEINTR) continue;

            if (code != WSAEWOULDBLOCK and
                code != WSAEINPROGRESS and
                code != WSAEALREADY and
                code != WSAEISCONN)
            {
                return windowsError();
            }
        }

        return;
    }
}

pub fn localAddress(value: SOCKET, address: *anyopaque, length: *c_int) !void {
    if (getsockname(value, address, length) != 0) {
        return windowsError();
    }
}

pub fn peerAddress(value: SOCKET, address: *anyopaque, length: *c_int) !void {
    if (getpeername(value, address, length) != 0) {
        return windowsError();
    }
}

pub fn socketError(value: SOCKET) !c_int {
    var result: c_int = 0;
    var length: c_int = @sizeOf(c_int);

    if (getsockopt(
        value,
        SOL_SOCKET,
        SO_ERROR,
        &result,
        &length,
    ) != 0) {
        return windowsError();
    }

    return result;
}

pub fn receive(value: SOCKET, buffer: []u8) !usize {
    if (buffer.len == 0) return 0;

    const result = recv(
        value,
        buffer.ptr,
        @intCast(@min(buffer.len, std.math.maxInt(c_int))),
        0,
    );

    if (result >= 0) return @intCast(result);

    return windowsError();
}

pub fn sendBytes(value: SOCKET, buffer: []const u8) !usize {
    if (buffer.len == 0) return 0;

    const result = send(
        value,
        buffer.ptr,
        @intCast(@min(buffer.len, std.math.maxInt(c_int))),
        0,
    );

    if (result >= 0) return @intCast(result);

    return windowsError();
}

pub fn recvPending(value: SOCKET, overlapped: *WSAOVERLAPPED, byte: *u8) !void {
    var buffer = WSABUF{ .len = 0, .buf = @ptrCast(byte) };
    var bytes: u32 = 0;
    var flags: u32 = 0;

    if (WSARecv(
        value,
        @ptrCast(&buffer),
        1,
        &bytes,
        &flags,
        overlapped,
        null,
    ) != 0 and errorCode() != 997) {
        return windowsError();
    }
}

pub fn sendPending(value: SOCKET, overlapped: *WSAOVERLAPPED) !void {
    var buffer = WSABUF_CONST{ .len = 0, .buf = &.{} };
    var bytes: u32 = 0;

    if (WSASend(
        value,
        @ptrCast(&buffer),
        1,
        &bytes,
        0,
        overlapped,
        null,
    ) != 0 and errorCode() != 997) {
        return windowsError();
    }
}

pub fn sendPendingBuffer(value: SOCKET, overlapped: *WSAOVERLAPPED, bytes: []const u8) !void {
    if (bytes.len == 0) return;

    var buffer = WSABUF_CONST{ .len = @intCast(bytes.len), .buf = bytes.ptr };
    var transferred: u32 = 0;
    if (WSASend(
        value,
        @ptrCast(&buffer),
        1,
        &transferred,
        0,
        overlapped,
        null,
    ) != 0 and errorCode() != 997) {
        return windowsError();
    }
}

pub fn acceptPending(
    listener: SOCKET,
    accepted: SOCKET,
    output: []u8,
    overlapped: *WSAOVERLAPPED,
) !void {
    var received: u32 = 0;

    if (AcceptEx(
        listener,
        accepted,
        output.ptr,
        0,
        64,
        64,
        &received,
        overlapped,
    ) == .FALSE and errorCode() != 997) {
        return windowsError();
    }
}

pub fn connectPending(
    value: SOCKET,
    address: *const anyopaque,
    length: usize,
    overlapped: *WSAOVERLAPPED,
) !void {
    const Guid = extern struct { part1: u32, part2: u16, part3: u16, part4: [8]u8 };

    const connect_ex_guid = Guid{
        .part1 = 0x25a207b9,
        .part2 = 0xddf3,
        .part3 = 0x4660,
        .part4 = .{ 0x8e, 0xe9, 0x76, 0xe5, 0x8c, 0x74, 0x06, 0x3e },
    };

    const ConnectEx = *const fn (
        SOCKET,
        *const anyopaque,
        c_int,
        ?*const anyopaque,
        u32,
        *u32,
        *WSAOVERLAPPED,
    ) callconv(.winapi) std.os.windows.BOOL;

    var connect_ex: ConnectEx = undefined;
    var returned: u32 = 0;
    if (WSAIoctl(
        value,
        SIO_GET_EXTENSION_FUNCTION_POINTER,
        &connect_ex_guid,
        @sizeOf(Guid),
        @ptrCast(&connect_ex),
        @sizeOf(ConnectEx),
        &returned,
        null,
        null,
    ) != 0) {
        return windowsError();
    }

    var bytes: u32 = 0;
    if (connect_ex(
        value,
        address,
        @intCast(length),
        null,
        0,
        &bytes,
        overlapped,
    ) == .FALSE and errorCode() != 997) {
        return windowsError();
    }
}

pub fn isListener(value: SOCKET) bool {
    var result: c_int = 0;
    var length: c_int = @sizeOf(c_int);

    return getsockopt(
        value,
        SOL_SOCKET,
        0x0002,
        &result,
        &length,
    ) == 0 and result != 0;
}

pub fn socketFamily(value: SOCKET) !c_int {
    var storage: AddressStorage = undefined;
    var length: c_int = @sizeOf(AddressStorage);

    try localAddress(value, &storage, &length);

    return storage.family;
}

pub fn updateAcceptContext(listener: SOCKET, accepted: SOCKET) !void {
    if (setsockopt(
        accepted,
        SOL_SOCKET,
        0x700B,
        @ptrCast(&listener),
        @sizeOf(SOCKET),
    ) != 0) {
        return windowsError();
    }
}

pub fn fromHandle(handle: std.Io.net.Socket.Handle) SOCKET {
    return @intFromPtr(handle);
}

pub fn toHandle(value: SOCKET) std.Io.net.Socket.Handle {
    return @ptrFromInt(value);
}

pub fn wakePair() ![2]SOCKET {
    const listener = try makeSocket(2, 1, 0);
    errdefer close(listener);

    var address = std.mem.zeroes(IoThreadedAddress);
    address.family = 2;

    const port_ptr: *align(1) u16 = @ptrCast(&address.data[0]);

    port_ptr.* = 0;
    address.data[2..6].* = .{ 127, 0, 0, 1 };

    try bindSocket(listener, &address, @sizeOf(IoThreadedAddress));
    try listenSocket(listener, 1);

    var length: c_int = @sizeOf(IoThreadedAddress);
    try localAddress(listener, &address, &length);

    const client = try makeSocket(2, 1, 0);
    errdefer close(client);

    try connectSocket(client, &address, @intCast(length));

    const server = try acceptSocket(listener, null, null);
    errdefer close(server);

    close(listener);

    try setNonblocking(client);
    try setNonblocking(server);

    return .{ server, client };
}

/// Large enough for every address family; `getsockname` fails if the address does not fit.
const AddressStorage = extern struct {
    family: u16 align(8),
    data: [126]u8,
};

const IoThreadedAddress = extern struct {
    family: u16,
    data: [14]u8,
};

pub fn errorFromCode(code: c_int) anyerror {
    return switch (code) {
        WSAEWOULDBLOCK, WSAEINPROGRESS => error.WouldBlock,
        10004 => error.Interrupted,
        10009 => error.FileDescriptorInvalid,
        10013 => error.AccessDenied,
        10014, 10022 => error.InvalidArgument,
        10038 => error.FileDescriptorInvalid,
        10041 => error.ProtocolUnsupportedBySystem,
        10042 => error.ProtocolUnsupportedByAddressFamily,
        10043 => error.ProtocolUnsupportedBySystem,
        10024, 10055, 10067 => error.SystemResources,
        10044 => error.SocketModeUnsupported,
        10047 => error.AddressFamilyUnsupported,
        10048 => error.AddressInUse,
        10049 => error.AddressUnavailable,
        10050 => error.NetworkDown,
        10051 => error.NetworkUnreachable,
        64, 10054, 10053 => error.ConnectionResetByPeer, // Win32 IOCP and WinSock, respectively.
        10057 => error.SocketUnconnected,
        10060 => error.Timeout,
        1225, 10061 => error.ConnectionRefused, // Win32 IOCP and WinSock, respectively.
        10064, 10065 => error.HostUnreachable,
        10056 => error.SocketConnected,
        10037 => error.ConnectionPending,
        10091 => error.Unexpected,
        10092 => error.SystemOutdated,
        10093 => error.SystemNotInitialized,
        else => error.Unexpected,
    };
}

pub fn windowsError() anyerror {
    const code = errorCode();
    if (code != WSAEWOULDBLOCK and code != WSAEINPROGRESS and code != WSAEINTR and
        code != 10053 and code != 10054 and code != 10048) // The caller reports a port in use.
    {
        std.log.err("WinSock operation failed with code {d}", .{code});
    }

    return errorFromCode(code);
}
